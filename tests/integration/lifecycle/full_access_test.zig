//! Full-access permission verification through canonical AgentCore and Product
//! Control against a local Anthropic Messages provider (#670):
//! 1. In `full_access`, reading `.ssh` and running `Bash` mentioning `.ssh`
//!    execute without approval prompts or UI history records, writes into
//!    `<MetaWork Data>` are still hard-denied without prompting, and AgentCore
//!    `core_safety` requests (`.env` writes and commands writing a stored
//!    password into a file, also when they name `.ssh`) AND compound
//!    `ls ~/.ssh && security find-generic-password` commands still display
//!    approval cards.
//! 2. In `manual` mode, reading `.ssh` and running `Bash` mentioning `.ssh`
//!    still prompt the user with sensitive-location / sensitive-command reasons,
//!    and idle mode switches work both ways.
//! 3. Live mid-Run expansion (`manual` -> `full_access`) allows subsequent
//!    `Read` and `Bash` immediately within the same Run.
//! 4. Live mid-Run tightening (`full_access` -> `manual`) IMMEDIATELY prompts
//!    on subsequent `Read ~/.ssh`, `WebFetch`, and `Bash ls ~/.ssh`
//!    within that same active Run (zero mid-Run security gap).
//! 5. Cold-restart checkpoint restore in `full_access` has zero invalidated
//!    permission rules and runs `.ssh` reads and Bash without prompts.
//! 6. A script sourced from `.ssh` into a file is no credential to AgentCore:
//!    it runs unasked in `full_access`. In `manual` mode it still prompts,
//!    every time, and its card offers nothing to remember.
//! 7. The sessions shared with MetaCodes are closed to Write, in a directory
//!    named with parentheses too, and the write lands without those rules.
const f = @import("lifecycle_fixture");
const std = f.std;
const control_api = f.product_control;
const task_api = f.product_task;
const state = task_api.testing.state_module;
const options = @import("full_access_options");

const allocator = std.testing.allocator;
const windows = @import("builtin").os.tag == .windows;
const io = std.testing.io;

const Provider = struct {
    child: std.process.Child,
    endpoint: []u8,

    fn start(
        ssh_file: []const u8,
        ssh_dir: []const u8,
        protected_file: []const u8,
        env_file: []const u8,
        other_file: []const u8,
    ) !Provider {
        var child = try std.process.spawn(io, .{
            .argv = &.{ options.node_path, options.fixture_path, ssh_file, ssh_dir, protected_file, env_file, other_file },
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
        @memcpy(slot, f.models_ports.credential_slot_prefix ++ ("4" ** 32));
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
    try std.testing.expect(control.createCustomProviderWithCredential("full-access-synthetic-key", .{
        .display_name = "Full access local provider fixture",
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

/// A user's directories can put these in the data directory's path; none is a
/// wildcard to AgentCore.
const protected_name = "protected (data) [1] {a}";

/// The protected directory after more patterns than the data directory has
/// today: AgentCore must get the last one too.
fn protectedPatterns(last: []const u8) [33][]const u8 {
    return [_][]const u8{"/elsewhere/**"} ** 32 ++ [_][]const u8{last};
}

/// A session in the directory shared with MetaCodes. Its home has all a name may
/// hold, also what is a wildcard to AgentCore: the rule still covers it.
const shared_home_name = if (windows) "home (work) [1]" else "home (work) *[1]*";
const shared_session_name = shared_home_name ++ "/.metask/sessions/projects/0123456789abcdef/11111111-2222-4333-8444-555555555555";

/// What the fixture's "Protected write." aims at.
const Target = enum {
    data_directory,
    /// A shared session's file, with the directory given to the Runtime.
    shared_session,
    /// The same file and no rule for it.
    unprotected_session,
};

const Rig = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    home: [:0]u8,
    workspace: [:0]u8,
    protected_dir: [:0]u8,
    protected_pattern: []u8,
    protected_file: []u8,
    other_file: []u8,
    env_file: []u8,
    ssh_dir: []u8,
    ssh_file: []u8,
    places: [1]control_api.SensitivePlace = undefined,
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
        return self.initWith(.data_directory, protected_name, "elsewhere");
    }

    fn initFor(self: *Rig, target: Target) !void {
        return self.initWith(target, if (target == .data_directory) protected_name else shared_session_name, "elsewhere");
    }

    fn initIn(self: *Rig, data_name: []const u8, other_name: []const u8) !void {
        return self.initWith(.data_directory, data_name, other_name);
    }

    /// `data_name` holds what the target is about, `other_name` is beside it.
    fn initWith(self: *Rig, target: Target, data_name: []const u8, other_name: []const u8) !void {
        self.wakes = .{};
        self.vault = .{};
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        for ([_][]const u8{ "home/.ssh", "workspace", other_name, "automatic", "store" }) |name|
            try self.tmp.dir.createDirPath(io, name);
        if (canName(data_name)) try self.tmp.dir.createDirPath(io, data_name);
        try self.tmp.dir.writeFile(io, .{
            .sub_path = "home/.ssh/config",
            .data = "Host example\n",
        });
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(self.root);
        self.home = try self.tmp.dir.realPathFileAlloc(io, "home", allocator);
        errdefer allocator.free(self.home);
        self.workspace = try self.tmp.dir.realPathFileAlloc(io, "workspace", allocator);
        errdefer allocator.free(self.workspace);
        self.protected_dir = try std.fs.path.joinZ(allocator, &.{ self.root, data_name });
        errdefer allocator.free(self.protected_dir);
        self.protected_pattern = try std.fmt.allocPrint(allocator, "{s}/**", .{self.protected_dir});
        errdefer allocator.free(self.protected_pattern);
        self.protected_file = try std.fs.path.join(allocator, &.{ self.protected_dir, if (target == .data_directory) "secret.txt" else "handoff.request" });
        errdefer allocator.free(self.protected_file);
        self.other_file = try std.fs.path.join(allocator, &.{ self.root, other_name, "note.txt" });
        errdefer allocator.free(self.other_file);
        self.env_file = try std.fs.path.join(allocator, &.{ self.workspace, ".env" });
        errdefer allocator.free(self.env_file);
        self.ssh_dir = try std.fs.path.join(allocator, &.{ self.home, ".ssh" });
        errdefer allocator.free(self.ssh_dir);
        self.ssh_file = try std.fs.path.join(allocator, &.{ self.ssh_dir, "config" });
        errdefer allocator.free(self.ssh_file);

        self.places = .{.{ .id = .ssh, .path = self.ssh_dir }};

        self.provider = try Provider.start(self.ssh_file, self.ssh_dir, self.protected_file, self.env_file, self.other_file);
        errdefer self.provider.deinit();
        const protected_patterns = protectedPatterns(if (target == .data_directory) self.protected_pattern else "/elsewhere/**");
        const shared_directory = try std.fs.path.join(allocator, &.{ self.root, shared_home_name, ".metask", "sessions" });
        defer allocator.free(shared_directory);
        const shared_pattern = try std.fmt.allocPrint(allocator, "{s}/**", .{shared_directory});
        defer allocator.free(shared_pattern);
        const command_words = [_][]const u8{ ".ssh", ".gnupg" };
        self.runtime = try f.lifecycle.Runtime.init(io, allocator, .{
            .max_sessions = 4,
            .shared_sessions = if (target == .shared_session) .{
                .directory = shared_directory,
                .writer_product = "metawork",
                .write_patterns = &.{shared_pattern},
            } else null,
            .protected_write_patterns = &protected_patterns,
            .sensitive_command_words = &command_words,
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
        configuration.directories.canonical_user_home = self.home;
        configuration.directories.testing_automatic_workspace_root = &self.automatic_root;
        configuration.directories.sensitive_places = &self.places;
        configuration.directories.product_data_root = self.protected_dir;
        configuration.task_persistence = self.typed_history.capability();
        configuration.checkpoint_store = .{ .file_store = &self.checkpoints };
        self.control = try control_api.Runtime.init(allocator, io, self.runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 4,
            .max_runs_per_task = 8,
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
        allocator.free(self.ssh_file);
        allocator.free(self.ssh_dir);
        allocator.free(self.env_file);
        allocator.free(self.other_file);
        allocator.free(self.protected_file);
        allocator.free(self.protected_pattern);
        allocator.free(self.protected_dir);
        allocator.free(self.workspace);
        allocator.free(self.home);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn restart(self: *Rig) !void {
        self.control.stopCustomProviders();
        self.control.shutdownExecutor();
        self.control.deinit();
        self.automatic_root.deinit();
        self.checkpoints.deinit();
        self.typed_history.deinit();
        self.history.deinit();
        self.runtime.shutdown() catch unreachable;
        self.runtime.deinit();

        self.wakes = .{};
        const protected_patterns = protectedPatterns(self.protected_pattern);
        const command_words = [_][]const u8{ ".ssh", ".gnupg" };
        self.runtime = try f.lifecycle.Runtime.init(io, allocator, .{
            .max_sessions = 4,
            .protected_write_patterns = &protected_patterns,
            .sensitive_command_words = &command_words,
            .event_ready_notifier = .{ .context = &self.wakes, .notify_fn = f.ControlWakes.eventReady },
        });
        const store = try std.fs.path.join(allocator, &.{ self.root, "store" });
        defer allocator.free(store);
        self.history = try task_api.history.FileStore.init(io, store);
        const persisted = try self.history.loadAlloc(allocator);
        defer if (persisted) |bytes| allocator.free(bytes);
        self.typed_history = .{ .file_store = &self.history, .fixture_restore = persisted };
        self.checkpoints = try task_api.checkpoint_store.FileStore.init(io, store);
        const automatic = try std.fs.path.join(allocator, &.{ self.root, "automatic" });
        defer allocator.free(automatic);
        self.automatic_root = try control_api.AutomaticWorkspaceRoot.open(io, allocator, automatic);
        var configuration = f.productControlConfiguration();
        configuration.change_notifier = .{ .context = &self.wakes, .wake = f.ControlWakes.changed };
        configuration.directories.canonical_user_home = self.home;
        configuration.directories.testing_automatic_workspace_root = &self.automatic_root;
        configuration.directories.sensitive_places = &self.places;
        configuration.task_persistence = self.typed_history.capability();
        configuration.checkpoint_store = .{ .file_store = &self.checkpoints };
        self.control = try control_api.Runtime.init(allocator, io, self.runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 4,
            .max_runs_per_task = 8,
        }, configuration);
        self.typed_history.fixture_restore = null;
        self.configuration = .at(store);
        try self.control.startCustomProviders(f.models_ports.testing.files(self.configuration.path()), self.vault.capability());
    }

    fn turn(self: *Rig) !void {
        try self.control.drainAgentEvents();
        self.control.syncLifecycle();
    }

    /// A script in `.ssh`, and what sourcing it into the file leaves there.
    fn writeSourced(self: *Rig) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = "home/.ssh/env", .data = "echo sourced\n" });
    }

    fn expectSourced(self: *Rig) !void {
        // There the command goes to a shell that reads it differently.
        if (@import("builtin").os.tag == .windows) return;
        const left = try self.tmp.dir.readFileAlloc(io, "workspace/metawork-probe.txt", allocator, .limited(64));
        defer allocator.free(left);
        try std.testing.expectEqualStrings("sourced", std.mem.trimEnd(u8, left, "\r\n"));
    }

    fn awaitPrompt(self: *Rig, task_id: u64, previous: u64) !u64 {
        const task = self.control.testTask(task_id).?;
        var wait = self.wakes.begin();
        while (true) : (try wait.next()) {
            try self.turn();
            if (task.runtime.pending_ui_request_id > previous)
                return task.runtime.pending_ui_request_id;
        }
    }

    fn settle(self: *Rig, task_id: u64, run_id: u64) !*state.RunRecord {
        const task = self.control.testTask(task_id).?;
        var wait = self.wakes.begin();
        while (true) : (try wait.next()) {
            try self.turn();
            const run = state.findRun(task.durable.runs, run_id).?;
            if (state.productTerminalFacts(run) != null and task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive())
                return run;
        }
    }

    fn switchMode(self: *Rig, task_id: u64, target: control_api.ApprovalMode, live: bool) !void {
        const task = self.control.testTask(task_id).?;
        _ = try self.control.setApprovalMode(task_id, target, task.durable.binding_epoch, task.durable.approval_revision);
        var wait = self.wakes.begin();
        while (true) : (try wait.next()) {
            try self.turn();
            if (task.approval_change == null) {
                const expected: @TypeOf(task.approval_result.?.outcome) = if (live) .verifying else .completed;
                try std.testing.expectEqual(expected, task.approval_result.?.outcome);
                return;
            }
        }
    }
};

// First in this file: AgentCore takes a process's sessions directory once, and
// before it opened any Session.
test "full_access works beside a shared sessions directory with parentheses and stars in its path and cannot write there" {
    for ([_]Target{ .shared_session, .unprotected_session }) |target| {
        var rig: Rig = undefined;
        try rig.initFor(target);
        defer rig.deinit();
        const task_id = try rig.control.createTask(.{
            .workspace_root = rig.workspace,
            .trust = .explicitly_trusted,
            .approval_mode = .full_access,
        }, try control_api.TestSupport.fixtureModelSelection(&rig.control));
        const task = rig.control.testTask(task_id).?;
        const ordinary = try rig.settle(task_id, try f.runPreparedTask(&rig.control, task_id, .{ .text = "Read and list ssh." }));
        try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(ordinary).?.outcome);
        const writing = try rig.settle(task_id, try f.runPreparedTask(&rig.control, task_id, .{ .text = "Protected write." }));
        try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(writing).?.outcome);
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        const written = rig.tmp.dir.statFile(io, shared_session_name ++ "/handoff.request", .{});
        // The rules are what stops it: without them the same call writes.
        if (target == .shared_session) try std.testing.expectError(error.FileNotFound, written) else _ = try written;
    }
}

test "a data directory AgentCore has no rule for still gets an Agent, and a log record says so" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const workspace = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(workspace);
    const log = @import("metawork_log_contract");
    var records: log.testing.Records = .{ .only = .@"agent.write_rules_not_carried" };
    const unc_patterns = [_][]const u8{ "\\\\server\\share\\MetaWork/*", "\\\\server\\share\\MetaWork/account/**" };
    for ([_][]const []const u8{ &unc_patterns, &.{"/data/*"} }, [_]usize{ 1, 0 }) |patterns, recorded| {
        records.count = 0;
        const runtime = try f.lifecycle.Runtime.init(io, allocator, .{
            .max_sessions = 1,
            .protected_write_patterns = patterns,
            .log_sink = records.sink(),
        });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        try std.testing.expectEqual(recorded, records.count);
        if (recorded != 0)
            try records.expect(0, .@"agent.write_rules_not_carried", .warn, .{ .origin = "environment", .patterns = 2, .not_carried = 2 });
        const session = try runtime.createSession(.{
            .task_id = 1,
            .binding_epoch = 1,
            .model_binding = .{
                .target = .{ .provider_id = "custom-full-access", .protocol = .anthropic_messages, .base_url = "http://127.0.0.1:9", .model = "claude-sonnet-4-20250514" },
                .credential = "full-access-synthetic-key",
            },
            .permission_mode = .full_access,
            .shell_policy = .unrestricted,
            .workspace = .{ .canonical_root = workspace, .trust = .explicitly_trusted },
            .canonical_user_home = workspace,
        });
        try session.close(.session_close);
        try runtime.releaseClosedSession(session);
    }
}

test "full_access executes .ssh read and Bash without prompts while keeping protected writes denied and core_safety prompted" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    const task_id = try rig.control.createTask(.{
        .workspace_root = rig.workspace,
        .trust = .explicitly_trusted,
        .approval_mode = .full_access,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.control));
    const task = rig.control.testTask(task_id).?;

    // 1. Read ~/.ssh/config and Bash `ls ~/.ssh` complete with zero approval prompts or UI records.
    const run1 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Read and list ssh." });
    const done1 = try rig.settle(task_id, run1);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done1).?.outcome);
    try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
    try std.testing.expectEqual(@as(u32, 0), done1.permission_asks);

    // 2. Writing into protected MetaWork data directory is denied by fixed deny rule without prompting.
    const run2 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Protected write." });
    const done2 = try rig.settle(task_id, run2);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done2).?.outcome);
    try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
    try std.testing.expectError(error.FileNotFound, rig.tmp.dir.statFile(io, protected_name ++ "/secret.txt", .{}));

    // 3. AgentCore core_safety write to .env STILL triggers an approval card in full_access.
    const run3 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Protected env write." });
    const req3 = try rig.awaitPrompt(task_id, 0);
    try rig.control.respondUi(task_id, run3, req3, .{ .permission = .deny_once });
    const done3 = try rig.settle(task_id, run3);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done3).?.outcome);
    try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
    try std.testing.expectEqual(state.UiRecordState.denied, task.durable.ui_history[0].?.state);

    // 4. AgentCore core_safety command writing a stored password into a file STILL triggers an approval card in full_access.
    const run4 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Core safety bash." });
    const req4 = try rig.awaitPrompt(task_id, req3);
    try rig.control.respondUi(task_id, run4, req4, .{ .permission = .deny_once });
    const done4 = try rig.settle(task_id, run4);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done4).?.outcome);
    try std.testing.expectEqual(@as(usize, 2), task.durable.ui_history_count);

    // 5. Compound command matching BOTH `.ssh` routing rule AND OS credential store STILL triggers an approval card.
    const run5 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Compound core safety bash." });
    const req5 = try rig.awaitPrompt(task_id, req4);
    try rig.control.respondUi(task_id, run5, req5, .{ .permission = .deny_once });
    const done5 = try rig.settle(task_id, run5);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done5).?.outcome);
    try std.testing.expectEqual(@as(usize, 3), task.durable.ui_history_count);
    try std.testing.expectEqual(state.UiRecordState.denied, task.durable.ui_history[2].?.state);

    // 6. A `.ssh` command that writes a stored password into a file in words only AgentCore
    // recognises STILL triggers an approval card. MetaWork's own words miss it: see
    // "Bash PolicyKeys" in src/product/task/runtime.zig. Every card here is denied, so it never runs.
    const run6 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Credential file ssh bash." });
    const req6 = try rig.awaitPrompt(task_id, req5);
    try rig.control.respondUi(task_id, run6, req6, .{ .permission = .deny_once });
    const done6 = try rig.settle(task_id, run6);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done6).?.outcome);
    try std.testing.expectEqual(@as(usize, 4), task.durable.ui_history_count);
    try std.testing.expectEqual(state.UiRecordState.denied, task.durable.ui_history[3].?.state);

    // 7. Sourcing a script in `.ssh` into a file names no credential tool: it runs, and nobody is asked.
    try rig.writeSourced();
    const run7 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Source ssh bash." });
    const done7 = try rig.settle(task_id, run7);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done7).?.outcome);
    try std.testing.expectEqual(@as(usize, 4), task.durable.ui_history_count);
    try std.testing.expectEqual(@as(u32, 0), done7.permission_asks);
    try rig.expectSourced();
}

test "manual mode prompts each time on a script sourced from .ssh into a file, and does not offer to remember it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.writeSourced();

    const task_id = try rig.control.createTask(.{
        .workspace_root = rig.workspace,
        .trust = .explicitly_trusted,
        .approval_mode = .manual,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.control));
    const task = rig.control.testTask(task_id).?;
    var previous: u64 = 0;
    for ([_]task_api.PermissionChoice{ .deny_once, .allow_once, .deny_once }, 1..) |answer, asked| {
        const run = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Source ssh bash." });
        previous = try rig.awaitPrompt(task_id, previous);
        var output: [512 * 1024]u8 = undefined;
        const card = try rig.control.writeViewFixture(&output, .{ .task_id = task_id });
        // A fixed rule asks about it, and to that AgentCore takes an answer for once only.
        try std.testing.expect(std.mem.indexOf(u8, card, "\"remember\":null,\"onceOnly\":null,\"reason\":{\"kind\":\"sensitive_command\",\"place\":\"ssh\"}") != null);
        try std.testing.expect(std.mem.indexOf(u8, card, "\"allow_session\"") == null);
        try std.testing.expectError(error.InvalidUiResponse, rig.control.respondUi(task_id, run, previous, .{ .permission = .allow_session }));
        // Nothing ran before the answer that lets it.
        if (asked <= 2) try std.testing.expectError(error.FileNotFound, rig.tmp.dir.statFile(io, "workspace/metawork-probe.txt", .{}));
        try rig.control.respondUi(task_id, run, previous, .{ .permission = answer });
        const done = try rig.settle(task_id, run);
        try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done).?.outcome);
        try std.testing.expectEqual(asked, task.durable.ui_history_count);
        if (answer == .allow_once) try rig.expectSourced();
    }
    try std.testing.expectEqual(0, task.durable.permission_grants.items.items.len);
}

fn canName(name: []const u8) bool {
    return !windows or std.mem.indexOfAny(u8, name, "*?") == null;
}

const data_names = [_][]const u8{
    "paren (x)",
    "中文 目录",
    "two  spaces",
    "bracket [1] {a}",
    "what?",
    "back\\slash",
    "star *x",
    "two ** stars",
    "*lead",
    "trail*",
};

fn writtenIntoDataDirectory(data_name: []const u8, mode: control_api.ApprovalMode, workspace_holds_data: bool) !bool {
    var rig: Rig = undefined;
    try rig.initIn(data_name, "elsewhere");
    defer rig.deinit();
    const task_id = try rig.control.createTask(.{
        .workspace_root = if (workspace_holds_data) rig.root else rig.workspace,
        .trust = .explicitly_trusted,
        .approval_mode = mode,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.control));
    const run = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Protected write." });
    const done = try rig.settle(task_id, run);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done).?.outcome);
    const written = try std.fs.path.join(allocator, &.{ data_name, "secret.txt" });
    defer allocator.free(written);
    _ = rig.tmp.dir.statFile(io, written, .{}) catch |failure| switch (failure) {
        error.FileNotFound => return false,
        else => return failure,
    };
    std.debug.print("written into the data directory \"{s}\" in {t} mode, Workspace holds it: {}\n", .{ data_name, mode, workspace_holds_data });
    return true;
}

fn expectNoneWritten(mode: control_api.ApprovalMode, workspace_holds_data: bool) !void {
    var written: usize = 0;
    for (data_names) |name| {
        if (!canName(name)) continue;
        if (try writtenIntoDataDirectory(name, mode, workspace_holds_data)) written += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), written);
}

test "full_access keeps Write out of a data directory whatever its name holds" {
    try expectNoneWritten(.full_access, false);
}

test "manual mode keeps Write out of a data directory whatever its name holds" {
    try expectNoneWritten(.manual, false);
}

test "manual mode keeps Write out of a data directory inside the Workspace whatever its name holds" {
    try expectNoneWritten(.manual, true);
}

fn writtenBeside(data_name: []const u8, other_name: []const u8) !bool {
    var rig: Rig = undefined;
    try rig.initIn(data_name, other_name);
    defer rig.deinit();
    const task_id = try rig.control.createTask(.{
        .workspace_root = rig.workspace,
        .trust = .explicitly_trusted,
        .approval_mode = .full_access,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.control));
    const run = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Other write." });
    const done = try rig.settle(task_id, run);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done).?.outcome);
    const written = try std.fs.path.join(allocator, &.{ other_name, "note.txt" });
    defer allocator.free(written);
    _ = rig.tmp.dir.statFile(io, written, .{}) catch |failure| switch (failure) {
        error.FileNotFound => return false,
        else => return failure,
    };
    return true;
}

test "a data directory named with `*` closes only the paths its wildcard reaches" {
    try std.testing.expect(try writtenBeside("star *x", "unrelated"));
    try std.testing.expect(try writtenBeside("star *x", "star x2"));
    try std.testing.expect(!try writtenBeside("star *x", "star Zx"));
    try std.testing.expect(try writtenBeside("trail*", "trai"));
    try std.testing.expect(!try writtenBeside("trail*", "trailer"));
    try std.testing.expect(try writtenBeside("what?", "whatX"));
}

test "manual mode still prompts on .ssh read and Bash, and idle switches work both ways" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    const task_id = try rig.control.createTask(.{
        .workspace_root = rig.workspace,
        .trust = .explicitly_trusted,
        .approval_mode = .manual,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.control));
    const task = rig.control.testTask(task_id).?;

    // 1. In manual mode, both Read ~/.ssh and Bash ls ~/.ssh prompt the user.
    const run1 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Read and list ssh." });
    const req1 = try rig.awaitPrompt(task_id, 0);
    var output: [512 * 1024]u8 = undefined;
    const card1 = try rig.control.writeViewFixture(&output, .{ .task_id = task_id });
    try std.testing.expect(std.mem.indexOf(u8, card1, "\"kind\":\"sensitive_location\",\"place\":\"ssh\"") != null);
    try rig.control.respondUi(task_id, run1, req1, .{ .permission = .allow_once });

    const req2 = try rig.awaitPrompt(task_id, req1);
    const card2 = try rig.control.writeViewFixture(&output, .{ .task_id = task_id });
    try std.testing.expect(std.mem.indexOf(u8, card2, "\"kind\":\"sensitive_command\",\"place\":\"ssh\"") != null);
    try rig.control.respondUi(task_id, run1, req2, .{ .permission = .allow_once });

    const done1 = try rig.settle(task_id, run1);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done1).?.outcome);
    try std.testing.expectEqual(@as(usize, 2), task.durable.ui_history_count);

    // 2. Idle switch manual -> full_access: no prompts or new UI records.
    try rig.switchMode(task_id, .full_access, false);
    const run2 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Read and list ssh." });
    const done2 = try rig.settle(task_id, run2);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done2).?.outcome);
    try std.testing.expectEqual(@as(usize, 2), task.durable.ui_history_count);
    try std.testing.expectEqual(@as(u32, 0), done2.permission_asks);

    // 3. Idle switch full_access -> manual: prompts again.
    try rig.switchMode(task_id, .manual, false);
    const run3 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Bash ssh." });
    const req3 = try rig.awaitPrompt(task_id, req2);
    try rig.control.respondUi(task_id, run3, req3, .{ .permission = .allow_once });
    const done3 = try rig.settle(task_id, run3);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done3).?.outcome);
    try std.testing.expectEqual(@as(usize, 3), task.durable.ui_history_count);
}

test "live mid-Run switch manual -> full_access allows subsequent Read and Bash immediately in the same Run" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    const task_id = try rig.control.createTask(.{
        .workspace_root = rig.workspace,
        .trust = .explicitly_trusted,
        .approval_mode = .manual,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.control));
    const task = rig.control.testTask(task_id).?;

    // Start in manual mode; step 0 pauses on Bash approval card.
    const run1 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Live switch expand." });
    const req1 = try rig.awaitPrompt(task_id, 0);

    // Switch live to full_access while the Run is waiting on the first card.
    try rig.switchMode(task_id, .full_access, true);

    // Answer the prior-policy card; steps 1 (Read ~/.ssh) and 2 (Bash ls ~/.ssh) both run unasked in the same Run.
    try rig.control.respondUi(task_id, run1, req1, .{ .permission = .allow_once });
    const done1 = try rig.settle(task_id, run1);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done1).?.outcome);
    try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
    try std.testing.expectEqual(.completed, task.approval_result.?.outcome);

    // Next Run on the same Session also runs Bash mentioning .ssh unasked.
    const run2 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Bash ssh." });
    const done2 = try rig.settle(task_id, run2);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done2).?.outcome);
    try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
}

test "live mid-Run tightening full_access -> manual immediately prompts on Read, WebFetch, and Bash in the same Run" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    const task_id = try rig.control.createTask(.{
        .workspace_root = rig.workspace,
        .trust = .explicitly_trusted,
        .approval_mode = .full_access,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.control));
    const task = rig.control.testTask(task_id).?;

    // Start in full_access; step 0 pauses on AgentCore core_safety credential-to-file prompt.
    const run1 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Live switch tighten." });
    const req0 = try rig.awaitPrompt(task_id, 0);

    // Tighten live mid-Run from full_access -> manual while waiting on step 0.
    try rig.switchMode(task_id, .manual, true);

    // Answer step 0 (deny_once); the next 3 tool calls in THIS SAME RUN must ALL prompt!
    try rig.control.respondUi(task_id, run1, req0, .{ .permission = .deny_once });

    var output: [512 * 1024]u8 = undefined;

    // Step 1: Read ~/.ssh/config MUST prompt with sensitive_location: ssh.
    const req1 = try rig.awaitPrompt(task_id, req0);
    const card1 = try rig.control.writeViewFixture(&output, .{ .task_id = task_id });
    try std.testing.expect(std.mem.indexOf(u8, card1, "\"kind\":\"sensitive_location\",\"place\":\"ssh\"") != null);
    try rig.control.respondUi(task_id, run1, req1, .{ .permission = .allow_once });

    // Step 2: WebFetch https://unapproved.example/ MUST prompt.
    const req2 = try rig.awaitPrompt(task_id, req1);
    const card2 = try rig.control.writeViewFixture(&output, .{ .task_id = task_id });
    try std.testing.expect(std.mem.indexOf(u8, card2, "\"WebFetch\"") != null);
    try rig.control.respondUi(task_id, run1, req2, .{ .permission = .deny_once });

    // Step 3: Bash ls ~/.ssh MUST prompt with sensitive_command: ssh.
    const req3 = try rig.awaitPrompt(task_id, req2);
    const card3 = try rig.control.writeViewFixture(&output, .{ .task_id = task_id });
    try std.testing.expect(std.mem.indexOf(u8, card3, "\"kind\":\"sensitive_command\",\"place\":\"ssh\"") != null);
    try rig.control.respondUi(task_id, run1, req3, .{ .permission = .allow_once });

    const done1 = try rig.settle(task_id, run1);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done1).?.outcome);
    try std.testing.expectEqual(@as(usize, 4), task.durable.ui_history_count);
    try std.testing.expectEqual(.completed, task.approval_result.?.outcome);
}

test "cold-restart checkpoint restore in full_access has zero invalidated permission rules and executes .ssh read and Bash without prompts" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();

    const task_id = try rig.control.createTask(.{
        .workspace_root = rig.workspace,
        .trust = .explicitly_trusted,
        .approval_mode = .full_access,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.control));
    const run1 = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Read and list ssh." });
    const done1 = try rig.settle(task_id, run1);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done1).?.outcome);

    const task = rig.control.testTask(task_id).?;
    const checkpoint = task.durable.checkpoint orelse return error.MissingCheckpoint;
    const saved_blob = checkpoint.blob;
    const saved_session_id = try allocator.dupe(u8, checkpoint.session.logical_session_id);
    defer allocator.free(saved_session_id);
    const saved_model = try allocator.dupe(u8, checkpoint.session.model);
    defer allocator.free(saved_model);
    const saved_last_run_id = checkpoint.session.last_run_id;
    const saved_last_compact_id = checkpoint.session.last_compact_id;
    const saved_binding_epoch = task.durable.binding_epoch;

    // 1. Verify checkpoint restore into a fresh Runtime produces zero invalidated permission rules.
    const protected_patterns = protectedPatterns(rig.protected_pattern);
    const command_words = [_][]const u8{ ".ssh", ".gnupg" };
    const probe_runtime = try f.lifecycle.Runtime.init(io, allocator, .{
        .max_sessions = 2,
        .protected_write_patterns = &protected_patterns,
        .sensitive_command_words = &command_words,
    });
    defer {
        probe_runtime.shutdown() catch unreachable;
        probe_runtime.deinit();
    }
    var cancelled: std.atomic.Value(bool) = .init(false);
    var reader = try rig.checkpoints.openVerified(saved_blob, &cancelled);
    defer reader.deinit();
    const Reader = @TypeOf(reader);
    const ReaderAdapter = struct {
        fn read(context: ?*anyopaque, destination: []u8) f.lifecycle.CheckpointSourceReadResult {
            const self: *Reader = @ptrCast(@alignCast(context.?));
            return switch (self.read(destination)) {
                .bytes => |n| .{ .bytes = n },
                .eof => .eof,
                .cancelled => .cancelled,
                .io_failed => .io_failed,
            };
        }
    };
    const restored_route = try probe_runtime.restoreSessionRoute(.{
        .session = .{
            .task_id = task_id,
            .binding_epoch = saved_binding_epoch,
            .model_binding = .{
                .target = .{
                    .provider_id = "custom-full-access",
                    .protocol = .anthropic_messages,
                    .base_url = rig.provider.endpoint,
                    .model = saved_model,
                },
                .credential = "full-access-synthetic-key",
            },
            .permission_mode = .full_access,
            .shell_policy = .unrestricted,
            .workspace = .{ .canonical_root = rig.workspace, .trust = .explicitly_trusted },
            .canonical_user_home = rig.home,
            .operation_id_floor = .{
                .last_run_id = saved_last_run_id,
                .last_compact_id = saved_last_compact_id,
            },
        },
        .checkpoint_limits = .{
            .hard_bytes = 8 * 1024 * 1024,
            .max_section_bytes = 4 * 1024 * 1024,
            .max_string_bytes = 2 * 1024 * 1024,
            .max_messages = 1024,
            .max_blocks_per_message = 256,
            .chunk_bytes = 64 * 1024,
        },
        .source = .{ .context = &reader, .read_fn = ReaderAdapter.read },
        .expectation = .{
            .logical_session_id = saved_session_id,
            .checkpoint_generation = saved_blob.generation,
            .last_run_id = saved_last_run_id,
            .last_compact_id = saved_last_compact_id,
            .model = saved_model,
        },
    });
    try std.testing.expectEqual(@as(u32, 0), restored_route.report.invalidated_permission_rules);
    try restored_route.session.close(.session_close);
    try probe_runtime.releaseClosedSession(restored_route.session);

    // 2. Full cold restart of Product Control + Agent Runtime from the persisted history and checkpoint store.
    try rig.restart();
    const restored_task = rig.control.testTask(task_id).?;
    try std.testing.expectEqual(control_api.PermissionProfile.full_access, restored_task.durable.permission_profile);
    const submitted = try rig.control.sendInput("after-cold-restart", task_id, .{ .text = "Read and list ssh." });
    try std.testing.expectEqual(.accepted, submitted.outcome);
    const run2 = blk: {
        var wait = rig.wakes.begin();
        while (true) : (try wait.next()) {
            try rig.turn();
            for (restored_task.durable.runs) |entry| {
                if (entry) |run| if (run.id > run1) break :blk run.id;
            }
        }
    };
    const done2 = try rig.settle(task_id, run2);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(done2).?.outcome);
    try std.testing.expectEqual(@as(usize, 0), restored_task.durable.ui_history_count);
    try std.testing.expectEqual(@as(u32, 0), done2.permission_asks);
}
