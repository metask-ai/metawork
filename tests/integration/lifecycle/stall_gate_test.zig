//! Formal Sessions enable AgentCore's stall_gate (`enforce`) on open and
//! restore, through canonical Core and Product Control against a local
//! Anthropic Messages provider:
//! 1. Repeating the same Bash call with identical output stops the Run
//!    automatically as `stopped / tool_failure` (not 1000 turns), and a
//!    follow-up message on the same Session completes normally.
//! 2. A normal multi-step Run (>8 rounds with distinct tool outputs) completes
//!    normally without false triggering.
const f = @import("lifecycle_fixture");
const std = f.std;
const control_api = f.product_control;
const task_api = f.product_task;
const state = task_api.testing.state_module;
const options = @import("stall_gate_options");

const allocator = std.testing.allocator;
const io = std.testing.io;

const Provider = struct {
    child: std.process.Child,
    endpoint: []u8,

    fn start() !Provider {
        var child = try std.process.spawn(io, .{
            .argv = &.{ options.node_path, options.fixture_path },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .create_no_window = true,
        });
        errdefer child.kill(io);
        var storage: [1024]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(io, &storage);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        if (try reader.interface.takeByte() != '\n') return error.InvalidFixtureHandshake;
        const ready = try std.json.parseFromSlice(struct { endpoint: []const u8 }, allocator, line, .{});
        defer ready.deinit();
        return .{ .child = child, .endpoint = try allocator.dupe(u8, ready.value.endpoint) };
    }

    fn deinit(self: *Provider) void {
        self.child.kill(io);
        allocator.free(self.endpoint);
    }
};

const Vault = struct {
    key: [64]u8 = @splat(0),
    len: usize = 0,
    fn generate(_: *anyopaque, slot: *[f.models_ports.credential_slot_bytes]u8) anyerror!void {
        @memcpy(slot, f.models_ports.credential_slot_prefix ++ ("3" ** 32));
    }
    fn store(context: *anyopaque, _: []const u8, value: []const u8) anyerror!void {
        const self: *Vault = @ptrCast(@alignCast(context));
        if (value.len > self.key.len) return error.CapacityReached;
        @memcpy(self.key[0..value.len], value);
        self.len = value.len;
    }
    fn get(context: *anyopaque, _: []const u8, output: []u8) anyerror!?[]const u8 {
        const self: *Vault = @ptrCast(@alignCast(context));
        if (self.len == 0) return null;
        @memcpy(output[0..self.len], self.key[0..self.len]);
        return output[0..self.len];
    }
    fn delete(context: *anyopaque, _: []const u8) anyerror!void {
        const self: *Vault = @ptrCast(@alignCast(context));
        std.crypto.secureZero(u8, &self.key);
        self.len = 0;
    }
    fn capability(self: *Vault) f.models_ports.CredentialVault {
        return .{ .context = self, .generate_slot_fn = generate, .store_fn = store, .get_fn = get, .delete_fn = delete };
    }
};

fn configureProvider(control: *control_api.Runtime, endpoint: []const u8) !void {
    try std.testing.expect(control.createCustomProviderWithCredential("stall-gate-synthetic-key", .{
        .display_name = "Stall gate local provider fixture",
        .protocol = .anthropic_messages,
        .normalized_base_url = endpoint,
    }).accepted);
    const created = control.modelsView().custom_providers[0];
    const id = try allocator.dupe(u8, created.id);
    defer allocator.free(id);
    const model = "claude-sonnet-4-20250514";
    try std.testing.expect(control.submitCustomProviderCommand(.{ .add_custom_model = .{
        .source_id = id,
        .expected_provider_revision = created.provider_revision,
        .expected_catalog_generation = created.catalog_generation,
        .model = .{ .id = model },
    } }).accepted);
    const configured = control.modelsView().custom_providers[0];
    const command: f.models_contract.CustomModelTestCommand = .{
        .model = .{ .source_id = id, .model_id = model },
        .expected_provider_revision = configured.provider_revision,
        .expected_source_generation = configured.source_generation,
        .expected_catalog_generation = configured.catalog_generation,
    };
    var candidate = switch (control.beginCustomProviderProbe(command)) {
        .ready => |value| value,
        .rejected => return error.FixtureProviderRejected,
    };
    candidate.deinit();
    try std.testing.expect(control.completeCustomModelTest(command, .connected).accepted);
    try std.testing.expect(control.custom_providers.rememberPreference(.{ .source_id = id, .model_id = model }).accepted);
}

const Rig = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    workspace: [:0]u8,
    provider: Provider,
    runtime: *f.lifecycle.Runtime,
    vault: Vault = .{},
    history: task_api.history.FileStore,
    configuration: f.config_file.testing.Directory,
    typed_history: f.TypedHistory,
    checkpoints: task_api.checkpoint_store.FileStore,
    automatic_root: control_api.AutomaticWorkspaceRoot,
    control: control_api.Runtime,
    wakes: f.ControlWakes = .{},

    fn init(self: *Rig) !void {
        self.wakes = .{};
        self.vault = .{};
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        for ([_][]const u8{ "home", "workspace", "automatic", "store" }) |name| try self.tmp.dir.createDirPath(io, name);
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(self.root);
        self.workspace = try self.tmp.dir.realPathFileAlloc(io, "workspace", allocator);
        errdefer allocator.free(self.workspace);
        const home = try self.tmp.dir.realPathFileAlloc(io, "home", allocator);
        defer allocator.free(home);
        self.provider = try Provider.start();
        errdefer self.provider.deinit();
        self.runtime = try f.lifecycle.Runtime.init(io, allocator, .{
            .max_sessions = 2,
            .event_ready_notifier = .{ .context = &self.wakes, .notify_fn = f.ControlWakes.eventReady },
        });
        errdefer {
            self.runtime.shutdown() catch unreachable;
            self.runtime.deinit();
        }
        const store = try std.fs.path.join(allocator, &.{ self.root, "store" });
        defer allocator.free(store);
        self.history = try task_api.history.FileStore.init(io, store);
        errdefer self.history.deinit();
        self.typed_history = .{ .file_store = &self.history };
        errdefer self.typed_history.deinit();
        self.checkpoints = try task_api.checkpoint_store.FileStore.init(io, store);
        errdefer self.checkpoints.deinit();
        const automatic = try std.fs.path.join(allocator, &.{ self.root, "automatic" });
        defer allocator.free(automatic);
        self.automatic_root = try control_api.AutomaticWorkspaceRoot.open(io, allocator, automatic);
        errdefer self.automatic_root.deinit();
        var configuration = f.productControlConfiguration();
        configuration.change_notifier = .{ .context = &self.wakes, .wake = f.ControlWakes.changed };
        configuration.directories.canonical_user_home = home;
        configuration.directories.testing_automatic_workspace_root = &self.automatic_root;
        configuration.task_persistence = self.typed_history.capability();
        configuration.checkpoint_store = .{ .file_store = &self.checkpoints };
        self.control = try control_api.Runtime.init(allocator, io, self.runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 2,
            .max_runs_per_task = 4,
        }, configuration);
        errdefer self.control.deinit();
        self.configuration = .at(store);
        try self.control.startCustomProviders(f.models_ports.testing.files(self.configuration.path()), self.vault.capability());
        errdefer self.control.stopCustomProviders();
        try configureProvider(&self.control, self.provider.endpoint);
    }

    fn deinit(self: *Rig) void {
        self.control.stopCustomProviders();
        self.control.shutdownExecutor();
        self.control.deinit();
        self.automatic_root.deinit();
        self.checkpoints.deinit();
        self.typed_history.deinit();
        self.history.deinit();
        self.runtime.shutdown() catch unreachable;
        self.runtime.deinit();
        std.crypto.secureZero(u8, &self.vault.key);
        self.provider.deinit();
        allocator.free(self.workspace);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn turn(self: *Rig) !void {
        try self.control.drainAgentEvents();
        self.control.syncLifecycle();
    }

    fn settle(self: *Rig, task_id: u64, run_id: u64) !*state.RunRecord {
        const task = self.control.testTask(task_id).?;
        var settled = self.wakes.begin();
        while (true) : (try settled.next()) {
            try self.turn();
            const run = state.findRun(task.durable.runs, run_id).?;
            if (state.productTerminalFacts(run) != null and task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive())
                return run;
        }
    }
};

fn countTools(run: *const state.RunRecord) usize {
    var count: usize = 0;
    for (run.tools) |tool| {
        if (tool != null) count += 1;
    }
    return count;
}

test "repeated identical Bash calls stop automatically via stall_gate and a follow-up message continues cleanly" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    const task_id = try rig.control.createTask(.{
        .workspace_root = rig.workspace,
        .trust = .explicitly_trusted,
        .approval_mode = .full_access,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.control));

    const stalled_run_id = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Stall probe." });
    const stalled = try rig.settle(task_id, stalled_run_id);
    const stalled_facts = state.productTerminalFacts(stalled).?;
    try std.testing.expectEqual(task_api.RunOutcome.stopped, stalled_facts.outcome);
    try std.testing.expectEqual(@as(?task_api.RunCause, .tool_failure), stalled_facts.cause);
    // Default stall_gate stops after repeat_rounds/repeat_calls (4), well below the 20-turn fixture cap.
    const stalled_tools = countTools(stalled);
    try std.testing.expect(stalled_tools >= 4);
    try std.testing.expect(stalled_tools <= 8);

    const followup_run_id = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Follow-up after stall." });
    const followup = try rig.settle(task_id, followup_run_id);
    const followup_facts = state.productTerminalFacts(followup).?;
    try std.testing.expectEqual(task_api.RunOutcome.completed, followup_facts.outcome);
    try std.testing.expect(followup_facts.cause == null);
    var output: [512 * 1024]u8 = undefined;
    const view = try rig.control.writeViewFixture(&output, .{ .task_id = task_id });
    try std.testing.expect(std.mem.indexOf(u8, view, "Recovered cleanly.") != null);
}

test "a multi-step task with distinct tool outputs across 10 rounds completes without false stall_gate triggers" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    const task_id = try rig.control.createTask(.{
        .workspace_root = rig.workspace,
        .trust = .explicitly_trusted,
        .approval_mode = .full_access,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.control));

    const run_id = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Progress probe 10." });
    const run = try rig.settle(task_id, run_id);
    const facts = state.productTerminalFacts(run).?;
    try std.testing.expectEqual(task_api.RunOutcome.completed, facts.outcome);
    try std.testing.expect(facts.cause == null);
    try std.testing.expectEqual(@as(usize, 10), countTools(run));
    var output: [512 * 1024]u8 = undefined;
    const view = try rig.control.writeViewFixture(&output, .{ .task_id = task_id });
    try std.testing.expect(std.mem.indexOf(u8, view, "Completed 10 steps.") != null);
}
