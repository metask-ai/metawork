//! A goal over canonical Core and Product Control against a local Anthropic
//! Messages provider: the turns the Task begins by itself, what ends them, and
//! that every other turn goes on as before in a Session that had a goal.
const f = @import("lifecycle_fixture");
const std = f.std;
const control_api = f.product_control;
const task_api = f.product_task;
const state = task_api.testing.state_module;
const options = @import("goal_options");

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

    const Report = struct { rounds: usize, messages: usize, objective: []const u8 };

    fn ask(self: *Provider, command: []const u8) !std.json.Parsed(Report) {
        try self.child.stdin.?.writeStreamingAll(io, command);
        var storage: [1024]u8 = undefined;
        var reader = self.child.stdout.?.readerStreaming(io, &storage);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        return std.json.parseFromSlice(Report, allocator, line, .{ .allocate = .alloc_always });
    }

    fn tell(self: *Provider, command: []const u8) !void {
        (try self.ask(command)).deinit();
    }

    fn expectRounds(self: *Provider, expected: usize) !void {
        const report = try self.ask("report\n");
        defer report.deinit();
        try std.testing.expectEqual(expected, report.value.rounds);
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
    try std.testing.expect(control.createCustomProviderWithCredential("goal-synthetic-key", .{
        .display_name = "Goal local provider fixture",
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

/// Keeps one of the executor's workers until it is released.
const Worker = struct {
    released: std.atomic.Value(bool) = .init(false),

    fn execute(context: *anyopaque) void {
        const self: *Worker = @ptrCast(@alignCast(context));
        while (!self.released.load(.acquire)) io.sleep(.fromMilliseconds(1), .awake) catch {};
    }

    fn cancel(_: *anyopaque) void {}
};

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
    done: usize = 0,
    failed: usize = 0,

    fn init(self: *Rig) !void {
        self.wakes = .{};
        self.done = 0;
        self.failed = 0;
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
        configuration.run_notifier = .{ .context = self, .enabled = true, .notify_fn = announced };
        configuration.directories.canonical_user_home = home;
        configuration.directories.testing_automatic_workspace_root = &self.automatic_root;
        configuration.task_persistence = self.typed_history.capability();
        configuration.checkpoint_store = .{ .file_store = &self.checkpoints };
        self.control = try control_api.Runtime.init(allocator, io, self.runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 2,
            .max_runs_per_task = 32,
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

    fn announced(context: ?*anyopaque, value: control_api.RunNotification) bool {
        const self: *Rig = @ptrCast(@alignCast(context.?));
        switch (value.kind) {
            .completed => self.done += 1,
            .failed => self.failed += 1,
            else => {},
        }
        return true;
    }

    fn create(self: *Rig, mode: control_api.ApprovalMode) !u64 {
        return self.control.createTask(.{
            .workspace_root = self.workspace,
            .trust = .explicitly_trusted,
            .approval_mode = mode,
        }, try control_api.TestSupport.fixtureModelSelection(&self.control));
    }

    fn send(self: *Rig, task_id: u64, operation_id: []const u8, text: []const u8) !void {
        try std.testing.expectEqual(.accepted, (try self.control.sendInput(operation_id, task_id, .{ .text = text })).outcome);
    }

    /// Waits until the goal's message is a Run, or with `rounds` that round.
    /// Whether Core has it is another matter: a worker may not even have
    /// picked it up.
    fn begins(self: *Rig, task_id: u64, rounds: usize) !void {
        const task = self.control.testTask(task_id).?;
        var wait = self.wakes.begin();
        // Looked at before a pass too: one pass may end this Run and begin the
        // next.
        while (true) : (try wait.next()) for ([_]bool{ false, true }) |passed| {
            if (passed) try self.turn();
            if (task.goal) |goal| if (goal.rounds == rounds and task.runtime.active_operation == .run) return;
        };
    }

    /// Waits until the goal has stopped and nothing of the Task's goes on.
    fn stopped(self: *Rig, task_id: u64) !state.Goal.Stop {
        const task = self.control.testTask(task_id).?;
        var wait = self.wakes.begin();
        while (true) : (try wait.next()) {
            try self.turn();
            const goal = task.goal orelse continue;
            if (goal.stopped) |reason| if (self.quiet(task)) return reason;
        }
    }

    fn quiet(_: *Rig, task: *const state.Task) bool {
        if (task.runtime.active_operation != .none or task.runtime.worker_leases.hasLive()) return false;
        for (task.input_submissions.items) |record| if (record.state == .waiting) return false;
        return true;
    }

    /// Nothing begins by itself any more, however often it is looked at.
    fn expectNothingMore(self: *Rig, task_id: u64, runs: usize) !void {
        for (0..3) |_| try self.turn();
        try std.testing.expect(self.quiet(self.control.testTask(task_id).?));
        try std.testing.expectEqual(runs, self.runCount(task_id));
    }

    fn runCount(self: *Rig, task_id: u64) usize {
        var count: usize = 0;
        for (self.control.testTask(task_id).?.durable.runs) |run| count += @intFromBool(run != null);
        return count;
    }

    fn answered(self: *Rig, task_id: u64, operation_id: []const u8) !*state.RunRecord {
        const task = self.control.testTask(task_id).?;
        var wait = self.wakes.begin();
        while (true) : (try wait.next()) {
            try self.turn();
            for (task.durable.runs) |*entry| if (entry.*) |*run| if (run.submission) |submission| {
                if (!std.mem.eql(u8, operation_id, submission.operationId())) continue;
                if (state.productTerminalFacts(run) != null and run.coverage != .pending and self.quiet(task)) return run;
            };
        }
    }

    fn ran(self: *Rig) !usize {
        const written = self.tmp.dir.readFileAlloc(io, "workspace/count.txt", allocator, .limited(4096)) catch |err| return if (err == error.FileNotFound) 0 else err;
        defer allocator.free(written);
        return std.mem.count(u8, written, "r");
    }
};

test "a goal goes on by itself until a round uses no tool, and what the user says then is answered as before" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create(.full_access);
    const task = rig.control.testTask(task_id).?;
    // First sight of the Task: from here on what ends is told.
    try rig.turn();
    try rig.provider.tell("tools 2\n");
    try rig.send(task_id, "set", "/goal Write one line per file & keep <b>");
    try std.testing.expectEqual(.no_action, try rig.stopped(task_id));
    try std.testing.expectEqual(3, task.goal.?.rounds);
    try std.testing.expectEqual(2, try rig.ran());
    const report = try rig.provider.ask("report\n");
    defer report.deinit();
    // AgentCore was given the words after the command.
    try std.testing.expectEqualStrings("Write one line per file &amp; keep &lt;b&gt;", report.value.objective);
    try std.testing.expectEqual(3, report.value.rounds);
    var message: ?u64 = null;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(run).?.outcome);
        if (message) |id| try std.testing.expectEqual(id, run.input.goal.run_id) else {
            message = run.id;
            try std.testing.expectEqualStrings("/goal Write one line per file & keep <b>", run.input.text.value);
        }
    };
    // Four Runs ended and the user heard once, when the last did.
    try std.testing.expectEqual(1, rig.done);
    try rig.expectNothingMore(task_id, 4);

    const next = try rig.answered(task_id, blk: {
        try rig.send(task_id, "next", "Next question.");
        break :blk "next";
    });
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(next).?.outcome);
    try std.testing.expectEqual(.no_action, task.goal.?.stopped.?);
    try std.testing.expectEqual(2, rig.done);
    try rig.expectNothingMore(task_id, 5);

    // Ten more at the user's word, and no eleventh.
    try rig.provider.tell("tools 100\n");
    try std.testing.expect(rig.control.controlTaskGoal(task_id, .@"resume"));
    try std.testing.expectEqual(.limit, try rig.stopped(task_id));
    try rig.expectNothingMore(task_id, 15);
    try rig.provider.expectRounds(13);
}

test "a round the model has is taken up from its own card once it was stopped, and no other begins" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create(.full_access);
    const task = rig.control.testTask(task_id).?;
    try rig.provider.tell("tools 100\n");
    try rig.provider.tell("hold\n");
    try rig.send(task_id, "set", "/goal Go on for ever");
    try rig.begins(task_id, 1);
    // That says nothing of Core. The request it made does.
    try rig.provider.tell("arrived\n");
    try rig.control.stopTask(task_id);
    try rig.provider.tell("release\n");
    try std.testing.expectEqual(.paused, try rig.stopped(task_id));
    try rig.expectNothingMore(task_id, 2);
    // It was cut short, and may have done something.
    try std.testing.expect(!rig.control.controlTaskGoal(task_id, .@"resume"));
    try std.testing.expect(rig.control.controlTaskGoal(task_id, .end));
    try std.testing.expect(task.goal == null);
    try rig.provider.expectRounds(1);
}

test "a round stopped before Core has it leaves nothing behind, and the goal goes on at once when the user says so" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create(.full_access);
    // The one worker is taken from the message's Run on, so the round waits
    // for it.
    var worker: Worker = .{};
    defer worker.released.store(true, .release);
    try rig.send(task_id, "set", "/goal Go on for ever");
    try rig.begins(task_id, 0);
    try rig.control.executor.enqueue(.{ .identity = &worker, .context = &worker, .execute_fn = Worker.execute, .cancel_fn = Worker.cancel });
    try rig.begins(task_id, 1);
    try rig.control.stopTask(task_id);
    try std.testing.expectEqual(.paused, try rig.stopped(task_id));
    try rig.expectNothingMore(task_id, 2);
    worker.released.store(true, .release);
    try rig.provider.expectRounds(0);

    try std.testing.expect(rig.control.controlTaskGoal(task_id, .@"resume"));
    try std.testing.expectEqual(.no_action, try rig.stopped(task_id));
    try rig.expectNothingMore(task_id, 3);
    try rig.provider.expectRounds(1);
}

test "a declined step stops the goal, and what waited goes out all the same" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create(.manual);
    const task = rig.control.testTask(task_id).?;
    try rig.provider.tell("tools 100\n");
    try rig.send(task_id, "set", "/goal Deny me");
    var asked = rig.wakes.begin();
    while (true) : (try asked.next()) {
        try rig.turn();
        if (task.runtime.pending_ui_request_id != 0) break;
    }
    try rig.send(task_id, "later", "Next question.");
    try rig.control.respondUi(task_id, task.runtime.active_run_id, task.runtime.pending_ui_request_id, .{ .permission = .deny_once });
    try std.testing.expectEqual(.unfinished, try rig.stopped(task_id));
    _ = try rig.answered(task_id, "later");
    try rig.expectNothingMore(task_id, 2);
    try rig.provider.expectRounds(0);
    try std.testing.expectEqual(0, try rig.ran());
    // Both turns ended well, so the user may have it go on.
    try std.testing.expect(rig.control.controlTaskGoal(task_id, .end));
}

test "a command left in the background holds the goal, and one an earlier turn left does not" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create(.full_access);
    try rig.send(task_id, "set", "/goal Background");
    try std.testing.expectEqual(.pending, try rig.stopped(task_id));
    try rig.expectNothingMore(task_id, 1);
    try std.testing.expect(rig.control.controlTaskGoal(task_id, .@"resume"));
    try std.testing.expectEqual(.no_action, try rig.stopped(task_id));
    try rig.provider.expectRounds(1);
}
