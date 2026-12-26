//! A step the automatic reviewer would deny reaches a person, through
//! canonical Core. In a Run the user started the reviewer allows once or
//! hands the request over, and never says no for the person: the card shows
//! its reason, offers no remembered allow, and what the person answers is
//! what Core is told. An unattended Run's card waits as long as its limit,
//! then the step ends unanswered. Only the remote provider, the reviewer's
//! model and the credential vault are synthetic; nothing here opens a
//! window.
const f = @import("lifecycle_fixture");
const std = f.std;
const control_api = f.product_control;
const task_api = f.product_task;
const state = task_api.testing.state_module;
const options = @import("review_handoff_options");

const allocator = std.testing.allocator;
const io = std.testing.io;

const reviewer_reason = "Writes outside the workspace.";

const Provider = struct {
    child: std.process.Child,
    endpoint: []u8,

    fn start(outside: []const u8) !Provider {
        var child = try std.process.spawn(io, .{
            .argv = &.{ options.node_path, options.fixture_path, outside },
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
        @memcpy(slot, f.models_ports.credential_slot_prefix ++ ("2" ** 32));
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
    try std.testing.expect(control.createCustomProviderWithCredential("review-handoff-synthetic-key", .{
        .display_name = "Review handoff local provider fixture",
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

/// The reviewer's model: every review it is asked for, it would deny.
/// Anything else Product asks the model (a title) gets a short text.
const Reviewer = struct {
    reviews: std.atomic.Value(usize) = .init(0),

    fn create(context: ?*anyopaque, a: std.mem.Allocator, binding: f.lifecycle.ModelBinding) anyerror!*f.lifecycle.Completion {
        return f.lifecycle.Completion.init(a, .{ .context = context, .perform_fn = perform }, binding);
    }

    fn perform(context: ?*anyopaque, request: f.lifecycle.CompletionHttpRequest, _: *const f.lifecycle.CompletionCancellation, output: []u8) f.lifecycle.CompletionTransportError!f.lifecycle.CompletionTransportResponse {
        const self: *Reviewer = @ptrCast(@alignCast(context.?));
        const is_review = std.mem.indexOf(u8, request.body, "allow_once") != null;
        if (is_review) _ = self.reviews.fetchAdd(1, .acq_rel);
        var writer = std.Io.Writer.fixed(output);
        std.json.Stringify.value(.{
            .type = "message",
            .content = .{.{ .type = "text", .text = if (is_review) "{\"decision\":\"deny\",\"reason\":\"" ++ reviewer_reason ++ "\"}" else "Review handoff fixture" }},
            .stop_reason = "end_turn",
            .usage = .{ .input_tokens = 1, .output_tokens = 1 },
        }, .{}, &writer) catch return error.ResponseTooLarge;
        return .{ .status = 200, .body = writer.buffered() };
    }
};

/// The wall clock and the unattended wait timer, under the test's hand.
const Clock = struct {
    now_unix_ms: u64 = 1_700_000_000_000,
    armed_at: ?u64 = null,

    fn nowUnixMs(context: ?*anyopaque) ?u64 {
        const self: *const Clock = @ptrCast(@alignCast(context.?));
        return self.now_unix_ms;
    }

    fn nowMs(context: ?*anyopaque) ?u64 {
        const self: *const Clock = @ptrCast(@alignCast(context.?));
        return self.now_unix_ms - 1_700_000_000_000 + 1_000;
    }

    fn arm(context: ?*anyopaque, at: u64) bool {
        const self: *Clock = @ptrCast(@alignCast(context.?));
        self.armed_at = at;
        return true;
    }

    fn cancel(context: ?*anyopaque) void {
        const self: *Clock = @ptrCast(@alignCast(context.?));
        self.armed_at = null;
    }
};

/// Schedule's store, kept in memory: the plan these tests run never needs
/// to outlive the process.
const SchedulePersistence = struct {
    fn commit(_: ?*anyopaque, _: []const u8) control_api.SchedulePersistenceCommit {
        return .committed;
    }

    fn capability() control_api.SchedulePersistence {
        return .{ .enabled = true, .commit_fn = commit };
    }

    fn now(_: ?*anyopaque) ?u64 {
        return 2_000_000_000;
    }

    fn arm(_: ?*anyopaque, _: u64) bool {
        return true;
    }

    fn cancel(_: ?*anyopaque) void {}

    fn timer() control_api.ScheduleTimer {
        return .{ .enabled = true, .now_unix_seconds = now, .arm = arm, .cancel = cancel };
    }
};

/// One Product Control over canonical Core, a framed history, a checkpoint
/// store, the fixture provider and the denying reviewer, all under one
/// temporary directory. Initialized in place: the configuration points
/// into it.
const Rig = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    workspace: [:0]u8,
    outside: [:0]u8,
    provider: Provider,
    runtime: *f.lifecycle.Runtime,
    vault: Vault = .{},
    reviewer: Reviewer = .{},
    clock: Clock = .{},
    history: task_api.history.FileStore,
    configuration: f.config_file.testing.Directory,
    typed_history: f.TypedHistory,
    checkpoints: task_api.checkpoint_store.FileStore,
    automatic_root: control_api.AutomaticWorkspaceRoot,
    control: control_api.Runtime,
    /// Control's change notifications and the Agent's event readiness: the
    /// waits below run a pass for each, and only for each.
    wakes: f.ControlWakes = .{},

    fn init(self: *Rig) !void {
        self.wakes = .{};
        self.vault = .{};
        self.reviewer = .{};
        self.clock = .{};
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        for ([_][]const u8{ "home", "workspace", "outside", "automatic", "store" }) |name| try self.tmp.dir.createDirPath(io, name);
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(self.root);
        self.workspace = try self.tmp.dir.realPathFileAlloc(io, "workspace", allocator);
        errdefer allocator.free(self.workspace);
        self.outside = try self.tmp.dir.realPathFileAlloc(io, "outside", allocator);
        errdefer allocator.free(self.outside);
        const home = try self.tmp.dir.realPathFileAlloc(io, "home", allocator);
        defer allocator.free(home);
        self.provider = try Provider.start(self.outside);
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
        configuration.completion_factory = .{ .context = &self.reviewer, .create_fn = Reviewer.create };
        configuration.run_clock = .{ .context = &self.clock, .now_ms_fn = Clock.nowMs, .now_unix_ms_fn = Clock.nowUnixMs };
        configuration.unattended_wait_timer = .{ .context = &self.clock, .enabled = true, .arm_at = Clock.arm, .cancel = Clock.cancel };
        configuration.task_persistence = self.typed_history.capability();
        configuration.checkpoint_store = .{ .file_store = &self.checkpoints };
        configuration.schedule_persistence = SchedulePersistence.capability();
        configuration.schedule_timer = SchedulePersistence.timer();
        self.control = try control_api.Runtime.init(allocator, io, self.runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 2,
            .max_scheduled_tasks = 1,
            .max_runs_per_task = 2,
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
        allocator.free(self.outside);
        allocator.free(self.workspace);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn turn(self: *Rig) !void {
        try self.control.drainAgentEvents();
        self.control.syncLifecycle();
    }

    /// Runs passes until the Task's next request, after `previous`, waits
    /// on a person. A request the reviewer holds is not one yet.
    fn awaitPerson(self: *Rig, task_id: u64, previous: u64) !u64 {
        const task = self.control.testTask(task_id).?;
        var handed = self.wakes.begin();
        while (true) : (try handed.next()) {
            try self.turn();
            if (task.runtime.pending_ui_request_id > previous and task.permissionReviewPhase() == .needs_user)
                return task.runtime.pending_ui_request_id;
        }
    }

    /// Runs passes until the Task's Run has ended and let go of its workers.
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

    /// What step `step` wrote outside the Workspace, if it ran.
    fn written(self: *Rig, step: usize) !?[]u8 {
        const name = try std.fmt.allocPrint(allocator, "outside" ++ std.fs.path.sep_str ++ "step-{d}.txt", .{step});
        defer allocator.free(name);
        return self.tmp.dir.readFileAlloc(io, name, allocator, .limited(1024)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }

    /// The card the Renderer reads: the Task view, and the Task list.
    fn expectCard(self: *Rig, task_id: u64, unattended: bool) !void {
        var output: [512 * 1024]u8 = undefined;
        const index = try self.control.writeViewFixture(&output, .{});
        try std.testing.expect(std.mem.indexOf(u8, index, "\"taskIndex\":[{") != null);
        try std.testing.expect(std.mem.indexOf(u8, index, "\"permissionReviewState\":\"needs_user\"") != null);
        const view = try self.control.writeViewFixture(&output, .{ .task_id = task_id });
        try std.testing.expect(std.mem.indexOf(u8, view, "\"permissionReviewState\":\"needs_user\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, view, "\"permissionReviewExplanation\":{\"cause\":\"reviewer_concern\",\"reason\":\"" ++ reviewer_reason ++ "\"}") != null);
        // Allow once or deny, and remember nothing: never an allow the
        // reviewer would have refused, and no card remembers a denial.
        const choices_at = std.mem.indexOf(u8, view, "\"availableChoices\":[") orelse return error.CardMissing;
        const choices = view[choices_at..][0 .. std.mem.indexOfScalar(u8, view[choices_at..], ']').? + 1];
        std.testing.expectEqualStrings("\"availableChoices\":[\"deny_once\",\"allow_once\"]", choices) catch |err| {
            std.debug.print("review handoff card choices: {s}\n", .{choices});
            return err;
        };
        // The card says why it allows only once.
        try std.testing.expect(std.mem.indexOf(u8, view, "\"onceOnly\":\"reviewer_denied\"") != null);
        const deadline = std.mem.indexOf(u8, view, "\"unattendedDeadlineUnixMs\":null") == null;
        try std.testing.expectEqual(unattended, deadline);
    }
};

fn expectDeniedByReviewer(record: *const state.UiRecord) !void {
    const review = record.review orelse return error.ReviewAuditMissing;
    try std.testing.expectEqual(.deny, review.outcome);
    try std.testing.expectEqual(.reviewer_concern, review.cause.?);
    try std.testing.expectEqualStrings(reviewer_reason, review.reasonText().?);
    // Only the reviewer's own answer keeps a reason of its own.
    try std.testing.expect(record.reviewReason() == null);
}

test "in a Run the user started, each step the reviewer would deny reaches the person with its reason, and runs when they allow it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const task_id = try rig.control.createTask(.{
        .workspace_root = rig.workspace,
        .trust = .explicitly_trusted,
        .approval_mode = .auto_review,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.control));
    const run_id = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Review handoff probe 2." });
    const task = rig.control.testTask(task_id).?;
    // Two steps in one Run, one after the other: the person allows the
    // first and refuses the second.
    const answers = [_]control_api.PermissionChoice{ .allow_once, .deny_once };
    var previous: u64 = 0;
    for (answers, 1..) |answer, step| {
        const request_id = try rig.awaitPerson(task_id, previous);
        try std.testing.expectEqual(step, rig.reviewer.reviews.load(.acquire));
        try std.testing.expectEqual(step - 1, task.durable.ui_history_count);
        try rig.expectCard(task_id, false);
        // Nothing ran before the person answered.
        try std.testing.expect(try rig.written(step) == null);
        try rig.control.respondUi(task_id, run_id, request_id, .{ .permission = answer });
        previous = request_id;
    }
    const run = try rig.settle(task_id, run_id);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(run).?.outcome);
    // The step the person allowed ran; the one they refused did not.
    const first = (try rig.written(1)) orelse return error.AllowedStepDidNotRun;
    defer allocator.free(first);
    try std.testing.expectEqualStrings("step 1", first);
    try std.testing.expect(try rig.written(2) == null);
    try std.testing.expectEqual(answers.len, rig.reviewer.reviews.load(.acquire));
    // Each record is the person's answer to its own request, in order, and
    // keeps the reviewer's deny; nothing was allowed automatically.
    try std.testing.expectEqual(answers.len, task.durable.ui_history_count);
    for (answers, 0..) |answer, index| {
        const record = &task.durable.ui_history[index].?;
        if (index != 0) try std.testing.expect(record.request_id > task.durable.ui_history[index - 1].?.request_id);
        try std.testing.expectEqual(.user, record.answered_by.?);
        try std.testing.expectEqual(@as(state.UiRecordState, if (answer == .allow_once) .allowed_once else .denied), record.state);
        try expectDeniedByReviewer(record);
    }
    try std.testing.expectEqual(@as(u32, 0), run.permission_auto_allowed);
    try std.testing.expectEqual(@as(usize, 0), task.durable.permission_grants.items.items.len);
}

test "in an unattended Run a step the reviewer would deny waits on a person until its limit, then ends unanswered without running" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const schedule_id = try rig.control.createScheduledTask(.{
        .title = "Review handoff",
        .model_selection = try control_api.TestSupport.fixtureModelSelection(&rig.control),
        .approval_mode = .auto_review,
        .input = "Review handoff probe 1.",
        .recurrence = .{ .once = .{ .at_unix_seconds = 4_000_000_000 } },
    });
    const task_id = try rig.control.runScheduledTaskNow(schedule_id, 1);
    const task = rig.control.testTask(task_id).?;
    _ = try rig.awaitPerson(task_id, 0);
    const run_id = task.runtime.active_run_id;
    try std.testing.expectEqual(state.PermissionInteraction.noninteractive, state.findRun(task.durable.runs, run_id).?.permission_interaction);
    try std.testing.expectEqual(@as(usize, 1), rig.reviewer.reviews.load(.acquire));
    try rig.expectCard(task_id, true);
    // Nobody answers before the limit.
    rig.clock.now_unix_ms += 2 * std.time.ms_per_hour + 1;
    rig.control.onUnattendedWaitTimer();
    const run = try rig.settle(task_id, run_id);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(run).?.outcome);
    try std.testing.expect(try rig.written(1) == null);
    try std.testing.expectEqual(@as(u32, 1), run.permission_unanswered);
    try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
    const record = &task.durable.ui_history[0].?;
    try std.testing.expectEqual(state.UiRecordState.unanswered, record.state);
    try std.testing.expect(record.answered_by == null);
    try expectDeniedByReviewer(record);
    try std.testing.expectEqual(@as(u32, 0), run.permission_auto_allowed);
}

test "a message inserted while a batch waits for approval drops both of its writes, lets its read run, and is read next" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.tmp.dir.writeFile(io, .{ .sub_path = "workspace/notes.txt", .data = "kept notes" });
    const task_id = try rig.control.createTask(.{
        .workspace_root = rig.workspace,
        .trust = .explicitly_trusted,
        .approval_mode = .manual,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.control));
    const run_id = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Review handoff batch." });
    const task = rig.control.testTask(task_id).?;
    var asked = rig.wakes.begin();
    while (true) : (try asked.next()) {
        try rig.turn();
        if (task.runtime.pending_ui_request_id != 0) break;
    }
    _ = try rig.control.sendInput("insert", task_id, .{ .text = "never mind, leave it" });
    try std.testing.expect(rig.control.insertTaskInput(task_id, "insert") == .accepted);
    // The provider refuses the next request unless it reads as it should.
    const run = try rig.settle(task_id, run_id);
    try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(run).?.outcome);
    try std.testing.expectEqual(.adopted, run.additional_inputs[0].?.state);
    for (1..3) |step| try std.testing.expect(try rig.written(step) == null);
    try std.testing.expectEqual(@as(usize, 2), task.durable.ui_history_count);
    for (task.durable.ui_history[0..2]) |record| try std.testing.expectEqual(state.UiRecordState.skipped_for_input, record.?.state);
}

test "stopping on the first request of a batch ends the Run as stopped, and nothing of the batch runs" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.tmp.dir.writeFile(io, .{ .sub_path = "workspace/notes.txt", .data = "kept notes" });
    const task_id = try rig.control.createTask(.{
        .workspace_root = rig.workspace,
        .trust = .explicitly_trusted,
        .approval_mode = .manual,
    }, try control_api.TestSupport.fixtureModelSelection(&rig.control));
    const run_id = try f.runPreparedTask(&rig.control, task_id, .{ .text = "Review handoff batch." });
    const task = rig.control.testTask(task_id).?;
    var asked = rig.wakes.begin();
    while (true) : (try asked.next()) {
        try rig.turn();
        if (task.runtime.pending_ui_request_id != 0) break;
    }
    try rig.control.cancel(task_id, run_id);
    const run = try rig.settle(task_id, run_id);
    try std.testing.expectEqual(task_api.RunOutcome.cancelled, state.productTerminalFacts(run).?.outcome);
    for (1..3) |step| try std.testing.expect(try rig.written(step) == null);
    try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
    try std.testing.expectEqual(state.UiRecordState.cancelled, task.durable.ui_history[0].?.state);
}
