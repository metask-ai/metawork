//! A goal over canonical Core and Product Control against a local Anthropic
//! Messages provider: the turns the Task begins by itself once it heard that the
//! goal is not reached, what ends them, and that every other turn goes on as
//! before in a Session that had a goal. Whether it is reached a `Judge` says.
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

/// Stands in for the model that is asked whether the goal is reached.
const Judge = struct {
    /// One after the other; the last one stays.
    answers: []const []const u8 = &.{"CONTINUE"},
    asked: std.atomic.Value(usize) = .init(0),
    /// Keeps the answer until the question is cancelled.
    holds: bool = false,
    arrived: f.Reached = .{},
    cancelled: f.Reached = .{},
    told: [4096]u8 = undefined,
    told_len: usize = 0,

    fn create(context: ?*anyopaque, gpa: std.mem.Allocator, binding: f.lifecycle.ModelBinding) anyerror!*f.lifecycle.Completion {
        return f.lifecycle.Completion.init(gpa, .{ .context = context, .perform_fn = perform }, binding);
    }

    fn perform(context: ?*anyopaque, request: f.lifecycle.CompletionHttpRequest, cancellation: *const f.lifecycle.CompletionCancellation, buffer: []u8) f.lifecycle.CompletionTransportError!f.lifecycle.CompletionTransportResponse {
        const self: *Judge = @ptrCast(@alignCast(context.?));
        // The Task's title is asked for the same way.
        if (std.mem.indexOf(u8, request.body, "You check whether") == null) return f.completionAnswer(buffer, "Title");
        const index = self.asked.fetchAdd(1, .acq_rel);
        if (request.body.len <= self.told.len) {
            @memcpy(self.told[0..request.body.len], request.body);
            self.told_len = request.body.len;
        }
        if (self.holds) {
            self.arrived.mark();
            cancellation.wait(io);
            self.cancelled.mark();
            return error.Cancelled;
        }
        var text: [128]u8 = undefined;
        const answer = self.answers[@min(index, self.answers.len - 1)];
        return f.completionAnswer(buffer, std.fmt.bufPrint(&text, "Reason: two files are left.\nVerdict: {s}", .{answer}) catch unreachable);
    }
};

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
    judge: Judge = .{},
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
    needs_user: usize = 0,

    fn init(self: *Rig) !void {
        self.judge = .{};
        self.wakes = .{};
        self.done = 0;
        self.needs_user = 0;
        self.vault = .{};
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        for ([_][]const u8{ "home", "workspace", "automatic", "store" }) |name| try self.tmp.dir.createDirPath(io, name);
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(self.root);
        self.workspace = try self.tmp.dir.realPathFileAlloc(io, "workspace", allocator);
        errdefer allocator.free(self.workspace);
        self.provider = try Provider.start();
        errdefer self.provider.deinit();
        try self.open();
        errdefer self.close();
        try configureProvider(&self.control, self.provider.endpoint);
    }

    fn open(self: *Rig) !void {
        const home = try self.tmp.dir.realPathFileAlloc(io, "home", allocator);
        defer allocator.free(home);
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
        const saved = try self.history.loadAlloc(allocator);
        defer if (saved) |bytes| allocator.free(bytes);
        self.typed_history = .{ .file_store = &self.history, .fixture_restore = saved };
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
        configuration.completion_factory = .{ .context = &self.judge, .create_fn = Judge.create };
        self.control = try control_api.Runtime.init(allocator, io, self.runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 2,
            .max_runs_per_task = 32,
        }, configuration);
        errdefer self.control.deinit();
        self.typed_history.fixture_restore = null;
        self.configuration = .at(store);
        try self.control.startCustomProviders(f.models_ports.testing.files(self.configuration.path()), self.vault.capability());
    }

    /// Ends MetaWork, and begins it again.
    fn restart(self: *Rig) !void {
        self.close();
        try self.open();
    }

    fn close(self: *Rig) void {
        self.control.stopCustomProviders();
        self.control.shutdownExecutor();
        self.control.deinit();
        self.automatic_root.deinit();
        self.checkpoints.deinit();
        self.typed_history.deinit();
        self.history.deinit();
        self.runtime.shutdown() catch unreachable;
        self.runtime.deinit();
    }

    fn deinit(self: *Rig) void {
        self.close();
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
            .needs_approval => self.needs_user += 1,
            .failed => {},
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

    /// Waits until the goal goes on no further and nothing of the Task's does.
    fn stopped(self: *Rig, task_id: u64) !state.Goal.State {
        const task = self.control.testTask(task_id).?;
        var wait = self.wakes.begin();
        while (true) : (try wait.next()) {
            try self.turn();
            const goal = task.goal orelse continue;
            if (!goal.state.works() and self.quiet(task)) return goal.state;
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

    /// Whether a checkpoint holds AgentCore's record of a goal, by the bytes
    /// that begins with.
    fn checkpointHasGoal(self: *Rig) !bool {
        var store = try self.tmp.dir.openDir(io, "store", .{ .iterate = true });
        defer store.close(io);
        var walker = try store.walk(allocator);
        defer walker.deinit();
        var seen: usize = 0;
        while (try walker.next(io)) |entry| {
            if (!std.mem.endsWith(u8, entry.path, ".ckpt")) continue;
            const bytes = try store.readFileAlloc(io, entry.path, allocator, .limited(4 * 1024 * 1024));
            defer allocator.free(bytes);
            seen += 1;
            if (std.mem.indexOf(u8, bytes, "R23GOAL\x00") != null) return true;
        }
        try std.testing.expect(seen != 0);
        return false;
    }

    fn ran(self: *Rig) !usize {
        const written = self.tmp.dir.readFileAlloc(io, "workspace/count.txt", allocator, .limited(4096)) catch |err| return if (err == error.FileNotFound) 0 else err;
        defer allocator.free(written);
        return std.mem.count(u8, written, "r");
    }
};

test "a goal goes on by itself until it is reached, is told what was missing, and is gone with the next message" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // Done is asked about once more, and the second answer stands.
    rig.judge.answers = &.{ "CONTINUE", "DONE", "CONTINUE", "DONE", "DONE" };
    const task_id = try rig.create(.full_access);
    const task = rig.control.testTask(task_id).?;
    // First sight of the Task: from here on what ends is told.
    try rig.turn();
    try rig.provider.tell("tools 1\n");
    try rig.send(task_id, "set", "/goal Write one line per file & keep <b>");
    try std.testing.expectEqual(.done, try rig.stopped(task_id));
    // The round without a tool was no reason to stop.
    try std.testing.expectEqual(2, task.goal.?.rounds);
    try std.testing.expectEqual(5, rig.judge.asked.load(.acquire));
    try std.testing.expectEqual(1, try rig.ran());
    const report = try rig.provider.ask("report\n");
    defer report.deinit();
    // AgentCore was given the words after the command, and what was missing.
    try std.testing.expectEqualStrings("Write one line per file &amp; keep &lt;b&gt;\n\n(Automatic check, not the user: this still seems to be missing: two files are left. It adds no new request and gives no permission. If it is already done, show where.)", report.value.objective);
    try std.testing.expectEqual(2, report.value.rounds);
    const told = rig.judge.told[0..rig.judge.told_len];
    for ([_][]const u8{ "Write one line per file & keep <b>", "Your previous check: CONTINUE, two files are left" }) |text|
        if (std.mem.indexOf(u8, told, text) == null) return error.NotTold;
    // Three Runs ended and the user heard once, when the goal was reached.
    try std.testing.expectEqual(1, rig.done);
    try std.testing.expectEqual(0, rig.needs_user);
    try rig.expectNothingMore(task_id, 3);
    // What AgentCore was given for a round went with it.
    try std.testing.expect(!try rig.checkpointHasGoal());

    try rig.send(task_id, "next", "Next question.");
    const next = try rig.answered(task_id, "next");
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(next).?.outcome);
    try std.testing.expect(task.goal == null);
    try std.testing.expectEqual(2, rig.done);
    try rig.expectNothingMore(task_id, 4);
}

test "what the user says while the goal is asked about goes out at once, and the question is stopped" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create(.full_access);
    const task = rig.control.testTask(task_id).?;
    rig.judge.holds = true;
    try rig.send(task_id, "set", "/goal Go on for ever with goal-synthetic-key");
    var wait = rig.wakes.begin();
    rig.judge.arrived.alsoEnds(&wait);
    while (!rig.judge.arrived.isMarked()) : (try wait.next()) try rig.turn();
    try std.testing.expectEqual(.active, task.goal.?.state);
    // No key the application knows is told.
    const told = rig.judge.told[0..rig.judge.told_len];
    try std.testing.expect(std.mem.indexOf(u8, told, "Go on for ever with ***") != null);
    try std.testing.expect(std.mem.indexOf(u8, told, "goal-synthetic-key") == null);
    try rig.send(task_id, "meanwhile", "Next question.");
    // Nobody ever answers: the message goes out all the same.
    _ = try rig.answered(task_id, "meanwhile");
    try rig.judge.cancelled.wait();
    // Its turn is asked about as well, until the user has it stop.
    try rig.control.stopTask(task_id);
    try std.testing.expectEqual(.paused, try rig.stopped(task_id));
    try rig.expectNothingMore(task_id, 2);
    try rig.provider.expectRounds(0);
}

test "a round that was stopped is taken up again, and the goal with it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create(.full_access);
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
    // It was cut short, and may have done something: its own card takes it up.
    try std.testing.expect(!rig.control.controlTaskGoal(task_id, .@"resume"));
    rig.judge.answers = &.{"ASK"};
    const last = rig.control.testTask(task_id).?.durable.runs[1].?.id;
    try std.testing.expectEqual(.accepted, (try rig.control.recoverTaskRun(task_id, last, "again", .{ .@"continue" = "Continue" })).outcome);
    try std.testing.expectEqual(.ask, try rig.stopped(task_id));
    try rig.expectNothingMore(task_id, 3);
    try std.testing.expect(rig.control.controlTaskGoal(task_id, .end));
    // The message goes to the model with the round it continues.
    try rig.provider.expectRounds(2);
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

    rig.judge.answers = &.{"BLOCKED"};
    try std.testing.expect(rig.control.controlTaskGoal(task_id, .@"resume"));
    try std.testing.expectEqual(.blocked, try rig.stopped(task_id));
    try rig.expectNothingMore(task_id, 3);
    try rig.provider.expectRounds(1);
}

test "after a declined step no round follows, the user hears of it once, and what waited went out first" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.create(.manual);
    const task = rig.control.testTask(task_id).?;
    try rig.turn();
    try rig.provider.tell("tools 100\n");
    try rig.send(task_id, "set", "/goal Deny me");
    var asked = rig.wakes.begin();
    while (true) : (try asked.next()) {
        try rig.turn();
        if (task.runtime.pending_ui_request_id != 0) break;
    }
    try rig.send(task_id, "later", "Next question.");
    const before = rig.needs_user;
    try rig.control.respondUi(task_id, task.runtime.active_run_id, task.runtime.pending_ui_request_id, .{ .permission = .deny_once });
    try std.testing.expectEqual(.declined, try rig.stopped(task_id));
    try rig.expectNothingMore(task_id, 2);
    try std.testing.expectEqual(before + 1, rig.needs_user);
    try std.testing.expect(std.mem.indexOf(u8, rig.judge.told[0..rig.judge.told_len], "The user declined a step: Bash") != null);
    try rig.provider.expectRounds(0);
    try std.testing.expectEqual(0, try rig.ran());
}

test "a round waits for a command left in the background" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.judge.answers = &.{ "CONTINUE", "ASK" };
    const task_id = try rig.create(.full_access);
    try rig.send(task_id, "set", "/goal Background");
    try std.testing.expectEqual(.ask, try rig.stopped(task_id));
    try rig.expectNothingMore(task_id, 2);
    const report = try rig.provider.ask("report\n");
    defer report.deinit();
    try std.testing.expectEqual(1, report.value.rounds);
    try std.testing.expect(std.mem.endsWith(u8, report.value.objective, "Wait for it instead of starting it again.)"));
}

test "after a restart the goal is there, paused, and goes on when the user says so" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.judge.answers = &.{ "CONTINUE", "ASK" };
    const task_id = try rig.create(.full_access);
    try rig.send(task_id, "set", "/goal Go on after that");
    try std.testing.expectEqual(.ask, try rig.stopped(task_id));
    try rig.restart();
    try std.testing.expectEqual(.restarted, try rig.stopped(task_id));
    try rig.expectNothingMore(task_id, 2);
    rig.judge.answers = &.{"DONE"};
    try std.testing.expect(rig.control.controlTaskGoal(task_id, .@"resume"));
    try std.testing.expectEqual(.done, try rig.stopped(task_id));
    try rig.expectNothingMore(task_id, 3);
    // Reached, it does not come back.
    try rig.restart();
    for (0..3) |_| try rig.turn();
    try std.testing.expect(rig.control.testTask(task_id).?.goal == null);
}

test "a goal's rounds and a separate Task's first turn are not the user's, and a restart keeps who started the Task" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.judge.answers = &.{ "CONTINUE", "DONE" };
    const by = try rig.create(.full_access);
    try rig.send(by, "set", "/goal Go on after that");
    for ([_]bool{ true, false }, 0..) |sent, rounds| {
        try rig.begins(by, rounds);
        const run = rig.control.testTask(by).?.runtime.active_run_id;
        try std.testing.expectEqual(sent, rig.control.task_runtime.scheduledTasksRun(by, run).?.sent_by_user);
    }
    try std.testing.expectEqual(.done, try rig.stopped(by));
    const id = try rig.control.createSeparateTask(try control_api.TestSupport.fixtureModelSelection(&rig.control), .manual, .{
        .by_task = by,
        .by_run = 1,
        .reasoning_effort = .unset,
        .title = "Venues",
        .first = .{ .quoted = &.{.{ .text = "Do what this brief says.", .quotes = &.{.{ .source = .brief, .text = "Say hello." }} }} },
    });
    _ = try rig.answered(id, "separate-start");
    const reply = try allocator.dupe(u8, rig.control.task_runtime.finalReplyBefore(id, null).?.text);
    defer allocator.free(reply);
    try rig.restart();
    const started = rig.control.task_runtime.startedTask(by, null).?;
    try std.testing.expectEqual(id, started.id);
    try std.testing.expectEqual(.completed, started.state.?);
    try std.testing.expectEqualStrings(reply, rig.control.task_runtime.finalReplyBefore(id, null).?.text);
    const task = rig.control.testTask(id).?;
    try std.testing.expectEqualStrings("Venues", task.durable.title);
    try std.testing.expectEqual(.brief, task.durable.runs[0].?.input.quoted()[0].source);
}
