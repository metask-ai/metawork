const fixture = @import("lifecycle_fixture");

/// A Session belongs to a Task, and these tests do not model one. The values
/// are therefore fixed and nonzero: zero is invalid by construction on the
/// acceptance path, so a test opening a Session at Task 0 would be exercising
/// a state Product never produces.
const test_task_id: u64 = 1;
const test_binding_epoch: u64 = 1;
const std = fixture.std;
const lifecycle = fixture.lifecycle;
const product_control = fixture.product_control;
const models_contract = fixture.models_contract;
const product_skill = fixture.product_skill;
const product_task = fixture.product_task;
const account_contract = fixture.account_contract;
const wire = fixture.wire;
const fake_core = &fixture.fake_core;
const openSession = fixture.openSession;
const submitSession = fixture.submitSession;
const closeSession = fixture.closeSession;
const shutdownTestComposition = fixture.shutdownTestComposition;
const deinitTestComposition = fixture.deinitTestComposition;
const createTestComposition = fixture.createTestComposition;
const productControlConfiguration = fixture.productControlConfiguration;
const productControlTaskInput = fixture.productControlTaskInput;
const waitControlSnapshot = fixture.waitProductControlSnapshot;
const ControlWakes = fixture.ControlWakes;
const beginControlWait = fixture.beginControlWait;
const default_change_notifier = fixture.default_change_notifier;
const installControlExecution = fixture.installProductControlExecution;
const installControlExecutionGeneration = fixture.installProductControlExecutionGeneration;
const task_state = product_task.testing.state_module;
const task_execution = product_task.testing.execution_module;
const task_policy = product_task.testing.policy_module;

test "Agent drain shares one event budget across both terminal observations" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .max_events_per_drain = 2,
        .max_event_drain_ns = std.math.maxInt(u64),
    }, productControlConfiguration());
    defer control.deinit();
    // Valid decoded events for an absent Task still exercise the complete
    // drain/catch path. No execution or producer can change these counts.
    for (0..5) |_| try runtime.events.enqueue(try fixture.pumpEnvelope(
        1,
        1,
        "{\"text_chunk\":\"queued\"}",
    ));
    try std.testing.expectError(error.UnknownTask, control.drainAgentEvents());
    try std.testing.expectEqual(@as(usize, 3), runtime.pendingEventCount(1));
    try std.testing.expectError(error.UnknownTask, control.drainAgentEvents());
    try std.testing.expectEqual(@as(usize, 1), runtime.pendingEventCount(1));
    try std.testing.expectError(error.UnknownTask, control.drainAgentEvents());
    try std.testing.expect(!runtime.hasPendingEvents());
}

test "approval is published at its preceding event sequence during continuous tool output" {
    const scenario = try ReviewScenario.initApproval(productControlConfiguration(), 2, .ui_wait_repeated, true, .manual, "\"pendingUi\":{\"requestId\":\"1\"");
    defer scenario.deinit();
    const control = &scenario.control;
    const task = control.testTask(scenario.task_id).?;
    const run_id = task.runtime.active_run_id;
    const session = scenario.runtime.sessions[0].?;
    const core = &fake_core.sessions[0];
    const route = task.runtime.routeId();
    control.limits.max_events_per_drain = 1;
    control.limits.max_event_drain_ns = std.math.maxInt(u64);
    try std.testing.expectEqual(0, scenario.runtime.pendingEventCount(route));

    const start = "{\"tool_start\":{\"id\":\"build\",\"name\":\"Bash\",\"input\":\"build\"}}";
    const before = "{\"tool_progress\":{\"id\":\"build\",\"text\":\"before approval\"}}";
    const after = "{\"tool_progress\":{\"id\":\"build\",\"text\":\"still building\"}}";
    try std.testing.expect(fixture.emitInputEvent(core, @ptrCast(core), run_id, start));
    try std.testing.expect(fixture.emitInputEvent(core, @ptrCast(core), run_id, before));
    try control.respondUi(scenario.task_id, run_id, 1, .{ .permission = .allow_once });
    // The fixture emits permission provenance and then requests its second
    // approval. Wait at admission without letting Product drain either event.
    session.lock();
    while (session.ui_request_id == 1) session.condition.waitUncancelable(std.testing.io, &session.mutex);
    session.unlock();
    const observed = session.pendingUiObservation().?;
    try std.testing.expectEqual(2, observed.request_id);
    try std.testing.expect(observed.preceding_event_sequence > 0);

    control.syncLifecycle();
    try std.testing.expectEqual(0, task.runtime.pending_ui_request_id);
    // Keep the queue nonempty. The third drain applies the provenance event,
    // the last predecessor of the second request.
    for (0..3) |index| {
        try std.testing.expect(fixture.emitInputEvent(core, @ptrCast(core), run_id, after));
        try std.testing.expectEqualDeep(observed, session.pendingUiObservation().?);
        try control.drainAgentEvents();
        try std.testing.expectEqual(3, scenario.runtime.pendingEventCount(route));
        try std.testing.expectEqual(if (index < 2) 0 else observed.request_id, task.runtime.pending_ui_request_id);
    }
    var buffer: [256 * 1024]u8 = undefined;
    const page = try control.writeViewFixture(&buffer, .{ .task_id = scenario.task_id });
    try std.testing.expect(std.mem.indexOf(u8, page, "\"pendingUi\":{\"requestId\":\"2\"") != null);
    const tool = task.durable.runs[0].?.tools[0].?;
    try std.testing.expectEqualStrings("before approval", tool.progress);
}

test "only confirmed interactive Task choices remember a preference without replacing execution" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 2 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 2 }, productControlConfiguration());
    defer control.deinit();
    var vault: TaskModelsVault = .{};
    try control.startCustomProviders(root, vault.port());
    defer control.stopCustomProviders();
    try installControlExecution(&control);
    installTwoModelCatalog(&control);
    product_control.TestSupport.clearModelPreference(&control);
    var input = productControlTaskInput();
    input.workspace_root = root;
    input.trust = .explicitly_trusted;
    const workspace = try control.openWorkspace(input);
    const epoch = try control.workspaceEpoch(workspace);
    const first = try control.createTaskInWorkspace(workspace, epoch, newTaskModelSelectionInput(&control, "fixture-model"), null, null, .{ .interactive = .manual });
    try std.testing.expectEqualStrings("fixture-model", control.modelsView().default_selection.?.model_id);
    const second = try control.createTaskInWorkspace(workspace, epoch, newTaskModelSelectionInput(&control, "fixture-model-2"), null, null, .{ .noninteractive = .manual });
    try std.testing.expectEqualStrings("fixture-model", control.modelsView().default_selection.?.model_id);
    const source = control.modelsView().providers[0].source_generation;
    const catalog = control.modelsView().providers[0].catalog_generation;
    const security = control.projectionSecurityEpoch();
    const execution = control.executionGeneration();
    _ = try control.selectTaskModel(first, taskModelSelectionInput(&control, 1, "fixture-model-2"));
    try std.testing.expectEqualStrings("fixture-model-2", control.modelsView().default_selection.?.model_id);
    try std.testing.expectEqualStrings("fixture-model", control.testTask(first).?.runtime.executionConst().?.model);
    try std.testing.expectEqualStrings("fixture-model-2", control.testTask(second).?.runtime.executionConst().?.model);
    try std.testing.expectEqual(source, control.modelsView().providers[0].source_generation);
    try std.testing.expectEqual(catalog, control.modelsView().providers[0].catalog_generation);
    try std.testing.expectEqual(security, control.projectionSecurityEpoch());
    try std.testing.expectEqual(execution, control.executionGeneration());
    // A pending refresh cannot veto memory of the already confirmed choice.
    _ = control.beginMetaskCatalogRequest(.user, .{ .ready = .{ .principal_ref = "account-1", .generation = 17 } }, 0);
    try std.testing.expect(control.custom_providers.rememberPreference(.{ .source_id = "metask", .model_id = "fixture-model" }).accepted);
    try std.testing.expectEqualStrings("fixture-model", control.modelsView().default_selection.?.model_id);
}

test "ordinary Task creation does not retry MCP errors on null Selection or generic Core failure" {
    for ([_]struct { status: u32, failure: anyerror }{
        .{ .status = wire.STATUS_MCP_NOT_REFRESHED, .failure = error.McpNotRefreshed },
        .{ .status = wire.STATUS_INVALID_MCP_SELECTION, .failure = error.InvalidMcpSelection },
        .{ .status = wire.STATUS_CORE_ERROR, .failure = error.CoreCallFailed },
    }) |case| {
        fake_core.reset();
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
        }, productControlConfiguration());
        defer control.deinit();
        try installControlExecution(&control);
        fake_core.forced_session_create_status = case.status;
        try std.testing.expectError(case.failure, control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control)));
        try std.testing.expectEqual(@as(usize, 0), fake_core.session_created);
        const task = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
        try std.testing.expectEqual(@as(u64, 1), task);
        try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
    }
}

test "recording gaps continue execution while later retention or Host failures remain fatal" {
    const Failure = enum { none, retention, receipt, allocation, usage, input_record };
    inline for (std.meta.tags(Failure)) |failure| {
        const scenario = try ReviewScenario.initForInput(.controlled);
        defer scenario.deinit();
        defer fake_core.releaseControlled();
        const control = &scenario.control;
        const task = control.testTask(scenario.task_id).?;
        const run = task_state.findRun(task.durable.runs, task.runtime.active_run_id).?;
        const route = task.runtime.routeId();
        for (0..3) |index| {
            var storage: [256]u8 = undefined;
            const encoded = try std.fmt.bufPrint(&storage, "{{\"tool_start\":{{\"id\":\"retained-{d}\",\"name\":\"Read\",\"input\":\"file\"}}}}", .{index});
            try scenario.runtime.events.enqueue(try fixture.pumpEnvelope(route, run.id, encoded));
            try control.drainAgentEvents();
        }
        try std.testing.expect(run.event_projection_failure == null);
        // A full global budget is what leaves a call without its record.
        const history_budget = control.limits.max_history_bytes;
        control.limits.max_history_bytes = control.projection_bytes;
        try scenario.runtime.events.enqueue(try fixture.pumpEnvelope(route, run.id, "{\"tool_start\":{\"id\":\"lost\",\"name\":\"Read\",\"input\":\"file\"}}"));
        try control.drainAgentEvents();
        control.limits.max_history_bytes = history_budget;
        try std.testing.expectEqual(.consumer_rejected, run.event_projection_failure.?);
        try std.testing.expect(!run.event_pipeline_failed);
        try std.testing.expect(run.first_event_rejection == null);
        try std.testing.expect(task_state.productTerminalFacts(run) == null);
        switch (failure) {
            .none => {},
            .retention => {
                try scenario.runtime.events.enqueue(try fixture.pumpEnvelope(route, run.id, "{\"output_segment_end\":{\"index\":999,\"turn\":999,\"group\":999,\"disposition\":\"final\",\"bytes\":1}}"));
                try control.drainAgentEvents();
                try std.testing.expect(run.first_event_rejection == null);
            },
            .usage => {
                run.usage = .{ .input_tokens = 10, .output_tokens = 20, .cache_read_input_tokens = 30, .cache_creation_input_tokens = std.math.maxInt(u64) };
                const before = run.usage;
                try scenario.runtime.events.enqueue(try fixture.pumpEnvelope(route, run.id, "{\"usage\":{\"input_tokens\":1,\"output_tokens\":1,\"cache_read_input_tokens\":1,\"cache_creation_input_tokens\":1}}"));
                try std.testing.expectError(error.InvalidUsage, control.drainAgentEvents());
                try std.testing.expectEqualDeep(before, run.usage);
            },
            .input_record => {
                try scenario.runtime.events.enqueue(try fixture.pumpEnvelope(route, run.id, "{\"input_adopted\":{\"input_id\":999,\"sequence\":1,\"turn\":1}}"));
                try std.testing.expectError(error.InvalidInputRecord, control.drainAgentEvents());
            },
            .receipt => {
                var envelope = try fixture.pumpEnvelope(route, run.id, "{\"tool_progress\":{\"id\":\"retained-0\",\"text\":\"not a delivery\"}}");
                envelope.delivered_file = std.mem.zeroes(lifecycle.FileDeliveryReceipt);
                try scenario.runtime.events.enqueue(envelope);
                try std.testing.expectError(error.InvalidDeliveryReceipt, control.drainAgentEvents());
                try std.testing.expectEqual(error.InvalidDeliveryReceipt, run.first_event_rejection.?.failure);
            },
            .allocation => {
                try scenario.runtime.events.enqueue(try fixture.pumpEnvelope(route, run.id, "{\"tool_progress\":{\"id\":\"retained-0\",\"text\":\"new progress text\"}}"));
                var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
                const allocator = control.allocator;
                control.allocator = failing.allocator();
                defer control.allocator = allocator;
                try std.testing.expectError(error.OutOfMemory, control.drainAgentEvents());
                try std.testing.expectEqual(error.OutOfMemory, run.first_event_rejection.?.failure);
            },
        }
        fake_core.releaseControlled();
        try settleInputScenario(scenario);
        const terminal = task_state.productTerminalFacts(run).?;
        switch (failure) {
            .none => try std.testing.expectEqual(.completed, terminal.outcome),
            .retention => {
                try std.testing.expectEqual(.completed, terminal.outcome);
                try std.testing.expectEqual(.consumer_rejected, run.event_projection_failure.?);
                try std.testing.expect(!run.event_pipeline_failed);
                try std.testing.expect(!task_state.recordEventProjectionFailure(run));
            },
            .receipt, .allocation, .usage, .input_record => {
                try std.testing.expect(run.event_pipeline_failed);
                try std.testing.expectEqual(.failed, terminal.outcome);
                try std.testing.expectEqual(.event_pipeline_failure, terminal.cause.?);
            },
        }
    }
}

test "history capacity executes more than sixteen Runs through worker retirement" {
    const scenario = try ReviewScenario.initForInput(.controlled);
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    const task = scenario.control.testTask(scenario.task_id).?;
    for (0..20) |_| {
        fake_core.rearmControlled();
        fake_core.setNextPlan(.controlled);
        _ = try runPreparedTask(&scenario.control, scenario.task_id, .{ .text = "continue the same history" });
        try waitControlSnapshot(&scenario.control, "\"inputReady\":true");
        fake_core.releaseControlled();
        try settleInputScenario(scenario);
        try std.testing.expectEqual(task, scenario.control.testTask(scenario.task_id).?);
    }
    // The final lease can retire after a drain pass has checked for Run effects.
    var final_lease = beginControlWait(&scenario.control);
    while (true) : (try final_lease.next()) {
        try scenario.control.drainAgentEvents();
        const retired = for (task.durable.runs) |entry| {
            if (entry) |run| if (run.execution != null) break false;
        } else true;
        if (retired) break;
    }
    var count: usize = 0;
    for (task.durable.runs) |entry| if (entry) |run| {
        count += 1;
        try std.testing.expect(run.execution == null);
        try std.testing.expect(run.terminal_publication.load(.acquire) == .published);
    };
    try std.testing.expectEqual(@as(usize, 21), count);
}

test "history capacity grows past the initial Task slots with one live Session" {
    const task_count = 5;
    for ([_]bool{ false, true }) |automatic| {
        fake_core.reset();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
        defer checkpoints.deinit();
        var automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, home);
        defer automatic_root.deinit();
        var history: TaskPersistenceProbe = .{};
        var configuration = productControlConfiguration();
        configuration.directories.canonical_user_home = home;
        configuration.directories.testing_automatic_workspace_root = if (automatic) &automatic_root else null;
        configuration.task_persistence = history.capability();
        configuration.checkpoint_store = .{ .file_store = &checkpoints };
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.workspace_root = home;
        input.trust = .explicitly_trusted;
        input.approval_mode = .manual;
        for (0..task_count) |_| {
            // A pass before each attempt takes a release that already woke
            // Control; a Session still releasing wakes it when it is done.
            var released = beginControlWait(&control);
            while (true) : (try released.next()) {
                control.syncLifecycle();
                const created = if (automatic)
                    control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = .manual })
                else
                    control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
                if (created) |id| {
                    try waitInitialTaskCatalog(&control, id);
                    break;
                } else |err| switch (err) {
                    error.SessionReleasing => {},
                    else => return err,
                }
            }
        }
        try std.testing.expectEqual(@as(usize, task_count), control.task_runtime.taskCount());
        var attached: usize = 0;
        for (control.testTaskSlots()) |entry| if (entry) |task| {
            if (task.runtime.hasAttachedSession()) attached += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), attached);
    }
}

test "deleting a Task created while history was unreadable leaves the directories of the history it replaced" {
    fake_core.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    const directory = struct {
        fn join(root: []const u8, name: []const u8) ![]u8 {
            return std.fs.path.join(std.testing.allocator, &.{ root, name });
        }
    };
    const checkpoint_root = try directory.join(home, "checkpoints");
    defer std.testing.allocator.free(checkpoint_root);
    const change_root = try directory.join(home, "file-change-blobs");
    defer std.testing.allocator.free(change_root);
    const attachment_root = try directory.join(home, "attachments");
    defer std.testing.allocator.free(attachment_root);
    var checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, checkpoint_root);
    defer checkpoints.deinit();
    var changes = try product_task.file_change_store.FileStore.init(std.testing.io, change_root);
    defer changes.deinit();
    var attachments = try product_control.AttachmentFileStore.init(std.testing.io, std.testing.allocator, attachment_root);
    defer attachments.deinit();

    // Task 1 of the history that could not be read wrote one blob of each kind.
    const checkpoint_bytes = "replaced history checkpoint";
    const checkpoint = checkpoint: {
        var writer = try checkpoints.begin(1, 64);
        defer writer.deinit();
        try writer.write(checkpoint_bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(checkpoint_bytes, &digest, .{});
        break :checkpoint try writer.commit(1, digest, checkpoint_bytes.len);
    };
    const change = try changes.put(1, 1, 1, "@@ -1 +1 @@\n-old\n+new\n", 1024);
    var attachment = try attachments.put("replaced history attachment");
    try attachments.move(&attachment, 1);

    const storage = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(storage);
    var history: TaskPersistenceProbe = .{ .storage = storage };
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = history.capability();
    configuration.task_persistence.restore_failed = true;
    configuration.checkpoint_store = .{ .file_store = &checkpoints };
    configuration.file_change_store = .{ .file_store = &changes };
    configuration.attachment_store = &attachments;
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, configuration);
    defer control.deinit();
    try std.testing.expectEqualStrings("read_failed", @tagName(control.history_writer.health));
    try installControlExecution(&control);
    var input = productControlTaskInput();
    input.workspace_root = home;
    input.trust = .explicitly_trusted;
    const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    // Number 1 still names the replaced history's directories.
    try std.testing.expectEqual(@as(u64, 2), task_id);
    const own = try changes.put(task_id, 1, 1, "@@ -1 +1 @@\n-a\n+b\n", 1024);
    try std.testing.expectEqual(product_control.PersistenceRecoveryOutcome.recovered, control.recoverTaskHistory(control.currentRevision()));
    try control.deleteTask(task_id);
    try waitTaskDeleted(&control, task_id);
    // The new Task's own directories still go with it.
    try std.testing.expectError(error.BlobMissing, changes.verify(own, 1024));

    const kept_checkpoint = if (checkpoints.verify(checkpoint)) |_| true else |_| false;
    const kept_change = if (changes.verify(change, 1024)) |_| true else |_| false;
    const kept_attachment = if (attachments.readAlloc(std.testing.allocator, attachment)) |bytes| kept: {
        defer std.testing.allocator.free(bytes);
        break :kept std.mem.eql(u8, bytes, "replaced history attachment");
    } else |_| false;
    try std.testing.expectEqual(
        [3]bool{ true, true, true },
        [3]bool{ kept_checkpoint, kept_change, kept_attachment },
    );
}

fn scheduledBinding(
    control: *product_control.Runtime,
) product_control.ScheduledTaskBindingInput {
    return product_control.TestSupport.scheduledBinding(control);
}

const ShutdownContext = struct {
    control: *product_control.Runtime,

    fn run(self: *@This()) void {
        self.control.shutdownExecutor();
    }
};

const ReviewScenario = struct {
    runtime: *lifecycle.Runtime,
    control: product_control.Runtime,
    task_id: u64,

    fn init() !*@This() {
        return initWithConfiguration(productControlConfiguration());
    }

    fn initWithConfiguration(configuration: product_control.Configuration) !*@This() {
        return initWithRunCapacity(configuration, 2);
    }

    fn initWithRunCapacity(configuration: product_control.Configuration, max_runs: usize) !*@This() {
        return initConfigured(configuration, max_runs, .ui_wait, false);
    }

    fn initForInput(plan: fixture.Plan) !*@This() {
        return initConfigured(productControlConfiguration(), 2, plan, true);
    }

    fn initConfigured(configuration: product_control.Configuration, max_runs: usize, plan: fixture.Plan, input_enabled: bool) !*@This() {
        return initApproval(configuration, max_runs, plan, input_enabled, .manual, null);
    }

    /// The permission request the fixture Core raises.
    const Permission = struct {
        tool_name: []const u8 = "Bash",
        tool_namespace: []const u8 = "builtin",
        arguments_json: []const u8 = "{}",
        hard_to_undo: bool = false,
        /// What the user writes for the Run that raises it.
        input: []const u8 = "Perform the bounded operation without disclosing fixture-secret",
        /// Counts the Agent's event wakes, for a wait on what Product takes
        /// next. Wire Control's change notifier to it in the configuration.
        wakes: ?*ControlWakes = null,
    };

    /// `ready` overrides the snapshot the fixture waits for before returning.
    fn initApproval(
        configuration: product_control.Configuration,
        max_runs: usize,
        plan: fixture.Plan,
        input_enabled: bool,
        approval_mode: product_control.ApprovalMode,
        ready: ?[]const u8,
    ) !*@This() {
        return initPermission(configuration, max_runs, plan, input_enabled, approval_mode, ready, .{});
    }

    fn initPermission(
        configuration: product_control.Configuration,
        max_runs: usize,
        plan: fixture.Plan,
        input_enabled: bool,
        approval_mode: product_control.ApprovalMode,
        ready: ?[]const u8,
        permission: Permission,
    ) !*@This() {
        fake_core.reset();
        fake_core.input_enabled = input_enabled;
        fake_core.permission_tool_name = permission.tool_name;
        fake_core.permission_tool_namespace = permission.tool_namespace;
        fake_core.permission_arguments_json = permission.arguments_json;
        fake_core.permission_hard_to_undo = permission.hard_to_undo;
        fake_core.setNextPlan(plan);
        const runtime = try createTestComposition(.{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_sessions = 1,
            .event_ready_notifier = if (permission.wakes) |wakes| .{ .context = wakes, .notify_fn = ControlWakes.eventReady } else fixture.default_event_ready_notifier,
        });
        errdefer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        const self = try std.testing.allocator.create(@This());
        errdefer std.testing.allocator.destroy(self);
        self.* = .{
            .runtime = runtime,
            .control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = max_runs }, configuration),
            .task_id = 0,
        };
        errdefer self.control.deinit();
        try installControlExecution(&self.control);
        var input = productControlTaskInput();
        input.approval_mode = approval_mode;
        self.task_id = try self.control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&self.control));
        // Task catalog readiness does not prove Workspace discovery has
        // vacated the one-slot executor queue. Finish both setup operations
        // before this fixture starts the Run whose approval it exercises.
        try waitInitialTaskCatalog(&self.control, self.task_id);
        try settleWorkspaceSkillQueries(&self.control, try self.control.taskWorkspaceId(self.task_id));
        _ = try runPreparedTask(&self.control, self.task_id, .{ .text = permission.input });
        try waitControlSnapshot(&self.control, ready orelse if (plan == .ui_wait)
            "\"currentRunPhase\":\"waiting_ui\""
        else
            "\"inputReady\":true");
        return self;
    }

    fn text(self: *@This()) product_task.TextProjection {
        return product_control.TestSupport.taskPermissionReviewText(&self.control);
    }

    fn prepare(self: *@This()) !product_task.PreparedPermissionReview {
        _ = try self.control.task_runtime.testSetPermissionReviewDelegation(self.task_id, true);
        return (try self.control.task_runtime.preparePermissionReview(self.task_id, self.text())).?;
    }

    fn deinit(self: *@This()) void {
        self.control.deinit();
        shutdownTestComposition(self.runtime) catch unreachable;
        deinitTestComposition(self.runtime);
        std.testing.allocator.destroy(self);
    }
};

test "approval modes start with automatic review and restore the global choice with original session facts" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 4 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const history = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(history);
    var persistence = TaskPersistenceProbe{ .storage = history };
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capability();
    const limits: product_control.Limits = .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 3 };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    try std.testing.expectEqual(.auto_review, control.defaultApprovalMode());
    var snapshot_buffer: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_buffer);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, snapshot, .{});
    defer parsed.deinit();
    const permissions = parsed.value.object.get("permissions").?.object;
    try std.testing.expectEqualStrings("auto_review", permissions.get("defaultMode").?.string);
    try std.testing.expectEqualStrings("approval_required", permissions.get("defaultProfile").?.string);
    var input = productControlTaskInput();
    const reviewed = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    try std.testing.expectEqual(.auto_review, try control.taskApprovalMode(reviewed));
    try std.testing.expectEqual(.approval_required, try control.taskPermissionProfile(reviewed));
    const inherited = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    try std.testing.expectEqual(.auto_review, try control.taskApprovalMode(inherited));
    input.approval_mode = .full_access;
    const full = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    try std.testing.expectEqual(.full_access, control.defaultApprovalMode());
    try std.testing.expectEqual(.auto_review, try control.taskApprovalMode(reviewed));
    var restart = productControlConfiguration();
    restart.task_persistence = persistence.capabilityRestored(history[0..persistence.len]);
    var restored = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, restart);
    defer restored.deinit();
    try std.testing.expectEqual(.full_access, restored.defaultApprovalMode());
    try std.testing.expectEqual(.auto_review, try restored.taskApprovalMode(reviewed));
    try std.testing.expectEqual(.auto_review, try restored.taskApprovalMode(inherited));
    try std.testing.expectEqual(.full_access, try restored.taskApprovalMode(full));
}

test "approval modes restore each saved choice instead of applying the fresh-install default" {
    for ([_]product_control.ApprovalMode{ .manual, .auto_review, .full_access }) |mode| {
        fake_core.reset();
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        const history = try std.testing.allocator.alloc(u8, 1024 * 1024);
        defer std.testing.allocator.free(history);
        var persistence = TaskPersistenceProbe{ .storage = history };
        var configuration = productControlConfiguration();
        configuration.task_persistence = persistence.capability();
        const limits: product_control.Limits = .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1 };
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.approval_mode = mode;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        try std.testing.expectEqual(mode, control.defaultApprovalMode());
        var restart = productControlConfiguration();
        restart.task_persistence = persistence.capabilityRestored(history[0..persistence.len]);
        var restored = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, restart);
        defer restored.deinit();
        try std.testing.expectEqual(mode, restored.defaultApprovalMode());
        try std.testing.expectEqual(mode, try restored.taskApprovalMode(task_id));
        try std.testing.expectEqual(mode.profile(), restored.defaultPermissionProfile());
    }
}

const ReviewCommit = struct {
    calls: usize = 0,
    outcome: product_task.DurableCommit = .committed,

    fn commit(context: *anyopaque) product_task.DurableCommit {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.calls += 1;
        return self.outcome;
    }

    fn effects(self: *@This(), scenario: *ReviewScenario) product_task.PermissionReviewEffects {
        return .{ .context = self, .commit_fn = commit, .text = scenario.text() };
    }
};

const ReviewerTransport = struct {
    released: std.atomic.Value(bool) = .init(false),
    entered: fixture.Reached = .{},
    exited: std.atomic.Value(bool) = .init(false),
    calls: std.atomic.Value(usize) = .init(0),
    invalid: std.atomic.Value(bool) = .init(false),
    hold_cancel_cleanup: bool = false,
    /// `held` is marked when this many review calls have entered.
    held_calls: usize = 0,
    held: fixture.Reached = .{},
    status: u16 = 200,
    result: []const u8 = "{\"decision\":\"allow_once\",\"reason\":\"Matches the user request\"}",

    fn create(context: ?*anyopaque, allocator: std.mem.Allocator, binding: lifecycle.ModelBinding) anyerror!*lifecycle.Completion {
        return lifecycle.Completion.init(allocator, .{ .context = context, .perform_fn = perform }, binding);
    }

    fn perform(context: ?*anyopaque, request: lifecycle.CompletionHttpRequest, cancellation: *const lifecycle.CompletionCancellation, buffer: []u8) lifecycle.CompletionTransportError!lifecycle.CompletionTransportResponse {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        const is_review = std.mem.indexOf(u8, request.body, "allow_once") != null;
        if (is_review) {
            const call = self.calls.fetchAdd(1, .acq_rel) + 1;
            if (std.mem.indexOf(u8, request.body, "fixture-secret") != null or
                std.mem.indexOf(u8, request.body, "unrelated-secret") != null or
                std.mem.indexOf(u8, request.body, "\\\"tools\\\"") != null)
                self.invalid.store(true, .release);
            self.entered.mark();
            if (call == self.held_calls) self.held.mark();
            defer self.exited.store(true, .release);
            while (!self.released.load(.acquire)) {
                if (cancellation.isRequested() and !self.hold_cancel_cleanup) return error.Cancelled;
                std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {
                    // A cancelled sleep is not a release. While holding, this
                    // worker must keep occupying reviewer capacity until the
                    // test lets it go, so `released` is the only way out of
                    // this loop: the cancellation the hold exists to outlive
                    // used to end the call here instead of at the check above,
                    // and then the worker was reaped, its capacity freed, and
                    // the assertion about capacity failed somewhere else with
                    // no hint of why.
                    if (!self.hold_cancel_cleanup) return error.Cancelled;
                    std.Thread.yield() catch {};
                };
            }
            if (cancellation.isRequested()) return error.Cancelled;
            if (self.status != 200) return .{ .status = self.status, .body = "private-log-sentinel" };
        }
        var writer = std.Io.Writer.fixed(buffer);
        std.json.Stringify.value(.{
            .type = "message",
            .content = .{.{ .type = "text", .text = if (is_review) self.result else "Task title" }},
            .stop_reason = "end_turn",
            .usage = .{ .input_tokens = 1, .output_tokens = 1 },
        }, .{}, &writer) catch return error.ResponseTooLarge;
        return .{ .status = 200, .body = writer.buffered() };
    }

    /// Control's passes start the review; the reviewer's call entering wakes
    /// nobody, so it ends the wait itself.
    fn awaitEntered(self: *@This(), control: *product_control.Runtime) !void {
        var wait = beginControlWait(control);
        self.entered.alsoEnds(&wait);
        while (true) : (try wait.next()) {
            try control.drainAgentEvents();
            if (self.entered.isMarked()) return;
        }
    }
};

fn waitReviewerJobDone(control: *product_control.Runtime) !void {
    // Deliberately do not synchronize Control: the finished result is still
    // queued when the manual command enters the Host. The job publishes it
    // before it wakes Control.
    var wait = beginControlWait(control);
    while (true) : (try wait.next()) {
        for (control.permission_jobs) |entry| if (entry) |job| {
            if (job.done.load(.acquire)) return;
        };
    }
}

test "Task recent order stays fixed from Stop through terminal publication" {
    const scenario = try ReviewScenario.initForInput(.controlled);
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    const task = scenario.control.testTask(scenario.task_id).?;
    const order = task.durable.recent_order;
    try scenario.control.stopTask(scenario.task_id);
    try std.testing.expect(task.runtime.cancel_requested);
    try std.testing.expectEqual(order, task.durable.recent_order);
    try waitControlSnapshot(&scenario.control, "\"activeOperation\":null");
    try std.testing.expectEqual(order, task.durable.recent_order);
}

test "Task recent order advances once for a completed or failed Run" {
    for ([_]fixture.Plan{ .controlled, .model_error_controlled }) |plan| {
        fake_core.reset();
        fake_core.setNextPlan(plan);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .max_tasks = 1, .max_runs_per_task = 1 }, productControlConfiguration());
        defer control.deinit();
        defer fake_core.releaseControlled();
        try installControlExecution(&control);

        const id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
        const task = control.testTaskConst(id).?;
        const created = task.durable.recent_order;
        try std.testing.expectEqual(@as(u64, 1), created);
        _ = try runPreparedTask(&control, id, .{ .text = "Run to completion" });
        try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");
        const running = task.durable.recent_order;
        try std.testing.expectEqual(created + 1, running);
        fake_core.releaseControlled();
        try waitControlSnapshot(&control, if (plan == .controlled) "\"terminal\":{\"outcome\":\"completed\"" else "\"terminal\":{\"outcome\":\"failed\"");
        const finished = task.durable.recent_order;
        try std.testing.expectEqual(running + 1, finished);
        try control.drainAgentEvents();
        try std.testing.expectEqual(finished, task.durable.recent_order);
    }
}

/// Records a wake a worker sends Control while the Run it watches is handed
/// to Core.
const RunHandoffWakeProbe = struct {
    const Handoff = @FieldType(task_state.RunRecord, "agent_handoff");

    control_thread: std.Thread.Id,
    handoff: std.atomic.Value(?*const Handoff) = .init(null),
    woke_running: std.atomic.Value(bool) = .init(false),

    fn wake(context: ?*anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (std.Thread.getCurrentId() == self.control_thread) return true;
        const handoff = self.handoff.load(.acquire) orelse return true;
        if (handoff.load(.acquire) == .running) self.woke_running.store(true, .release);
        return true;
    }
};

test "a Run whose Core reports nothing shows running: its worker wakes Control after the handoff" {
    // Control takes a Run's phase from its worker's handoff on a pass. The
    // Session wakes Control as the Run begins, before the worker hands the
    // Run to Core, and this Core says nothing until it is released. The
    // first Task's Run holds the one worker, so the second Task's Run is
    // watched from before its worker begins.
    fake_core.reset();
    var probe: RunHandoffWakeProbe = .{ .control_thread = std.Thread.getCurrentId() };
    var wakes: ControlWakes = .{ .also = .{ .context = &probe, .wake = RunHandoffWakeProbe.wake } };
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 2,
        .event_ready_notifier = .{ .context = &wakes, .notify_fn = ControlWakes.eventReady },
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var configuration = productControlConfiguration();
    configuration.change_notifier = .{ .context = &wakes, .wake = ControlWakes.changed };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 2,
        .max_runs_per_task = 1,
    }, configuration);
    defer control.deinit();
    defer fake_core.releaseControlled();
    try installControlExecution(&control);

    var gate = fixture.CallbackSignal{};
    gate.arm();
    fake_core.lock();
    fake_core.admission_gate = &gate;
    fake_core.unlock();
    defer {
        fake_core.lock();
        fake_core.admission_gate = null;
        fake_core.unlock();
        gate.markFinished();
    }
    const holder = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, holder, .{ .text = "hold the worker" });
    gate.waitUntilEntered();
    fake_core.lock();
    fake_core.admission_gate = null;
    fake_core.unlock();

    fake_core.setNextPlan(.controlled);
    const quiet = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const run_id = try runPreparedTask(&control, quiet, .{ .text = "Core stays quiet" });
    const task = control.testTask(quiet).?;
    probe.handoff.store(&task_state.findRun(task.durable.runs, run_id).?.agent_handoff, .release);
    gate.markFinished();

    var handed = wakes.begin();
    while (true) : (try handed.next()) {
        // Read before the pass, so the pass that ends the wait began after
        // the wake: it shows the Run running.
        const woke = probe.woke_running.load(.acquire);
        try control.drainAgentEvents();
        if (woke) break;
    }
    try std.testing.expectEqual(task_state.RunPhase.running, task_policy.currentRunPhase(task).?);

    fake_core.releaseControlled();
    var ended = wakes.begin();
    while (true) : (try ended.next()) {
        try control.drainAgentEvents();
        if (task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
    }
}

test "an environment fault without a tool or a code ends its Run as a tool failure and its history saves" {
    const Case = struct { event: []const u8, outcome: []const u8, cause: []const u8, guidance: []const u8, saved: []const u8 };
    for ([_]Case{
        .{
            .event = "{\"environment_fault\":{\"tool\":\"Bash\",\"code\":\"spawn_failed\",\"detail\":\"gone\",\"count\":3,\"limit\":3}}",
            .outcome = "failed",
            .cause = "environment_unavailable",
            .guidance = "prepare_retry",
            .saved = "\"cause\":\"environment_unavailable\"",
        },
        .{
            .event = "{\"environment_fault\":{\"tool\":\"\",\"code\":\"spawn_failed\",\"detail\":\"gone\",\"count\":3,\"limit\":3}}",
            .outcome = "stopped",
            .cause = "tool_failure",
            .guidance = "review_changes",
            .saved = "\"cause\":\"tool_failure\"",
        },
        .{
            .event = "{\"environment_fault\":{\"tool\":\"Bash\",\"code\":\"\",\"detail\":\"gone\",\"count\":3,\"limit\":3}}",
            .outcome = "stopped",
            .cause = "tool_failure",
            .guidance = "review_changes",
            .saved = "\"cause\":\"tool_failure\"",
        },
    }) |case| {
        fake_core.reset();
        fake_core.setNextPlan(.tool_loop);
        fake_core.tool_loop_fault = case.event;
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        const history = try std.testing.allocator.alloc(u8, 1024 * 1024);
        defer std.testing.allocator.free(history);
        var persistence = TaskPersistenceProbe{ .storage = history };
        var configuration = productControlConfiguration();
        configuration.task_persistence = persistence.capability();
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        const id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
        _ = try runPreparedTask(&control, id, .{ .text = "Run into the environment breaker" });
        try waitControlSnapshot(&control, "\"activeOperation\":null");

        var output: [128 * 1024]u8 = undefined;
        const snapshot = try control.writeAggregateFixture(&output);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, snapshot, .{});
        defer parsed.deinit();
        const terminal = parsed.value.object.get("tasks").?.array.items[0].object.get("runs").?.array.items[0].object.get("terminal").?.object;
        try std.testing.expectEqualStrings(case.outcome, terminal.get("outcome").?.string);
        try std.testing.expectEqualStrings(case.cause, terminal.get("cause").?.string);
        try std.testing.expectEqualStrings(case.guidance, terminal.get("feedback").?.object.get("guidance").?.string);
        const shown = terminal.get("environmentFault").?;
        if (std.mem.eql(u8, case.cause, "environment_unavailable")) {
            try std.testing.expectEqualStrings("Bash", shown.object.get("tool").?.string);
            try std.testing.expectEqualStrings("spawn_failed", shown.object.get("code").?.string);
        } else try std.testing.expect(shown == .null);

        // The terminal Run reaches history, and history keeps no fault
        // AgentCore did not name.
        try waitHistoryNeedle(&control, &persistence, case.saved);
        const saved = history[0..persistence.len];
        try std.testing.expectEqual(
            std.mem.eql(u8, case.cause, "environment_unavailable"),
            std.mem.indexOf(u8, saved, "\"environment_fault\":{") != null,
        );
        var restored = try product_task.history.decodeRecovering(std.testing.allocator, saved, product_control.persistenceLimits(.{}, 16));
        defer restored.deinit();
        try std.testing.expect(!restored.degraded);
        try std.testing.expectEqual(@as(usize, 0), restored.dropped_tasks);
        try std.testing.expectEqual(@as(usize, 1), restored.value.tasks.len);
    }
}

test "Task recent order counts a submitted message once through queued Run admission" {
    const scenario = try ReviewScenario.initApproval(productControlConfiguration(), 2, .immediate, false, .manual, "\"terminal\":{\"outcome\":\"completed\"");
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    try settleInputScenario(scenario);
    fake_core.setSessionPlan(.controlled);
    fake_core.rearmControlled();
    const task = scenario.control.testTask(scenario.task_id).?;
    const previous = task.durable.recent_order;
    const sent = try scenario.control.sendInput("second", scenario.task_id, .{ .text = "next turn" });
    try std.testing.expectEqual(.accepted, sent.outcome);
    try waitControlSnapshot(&scenario.control, "\"currentRunPhase\":\"running\"");
    try std.testing.expectEqual(previous + 1, task.durable.recent_order);
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    try std.testing.expectEqual(previous + 2, task.durable.recent_order);
}

test "Control permission reviewer keeps repeated manual and full-access requests idle" {
    for ([_]product_control.ApprovalMode{ .manual, .full_access }) |mode| {
        fake_core.reset();
        fake_core.setNextPlan(.ui_wait_repeated);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var transport: ReviewerTransport = .{};
        var configuration = productControlConfiguration();
        configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.approval_mode = mode;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        const created = control.testTask(task_id).?.durable.recent_order;
        try std.testing.expect(created > 0);
        const run_id = try runPreparedTask(&control, task_id, .{ .text = "Inspect two local operations" });
        const sent = control.testTask(task_id).?.durable.recent_order;
        try std.testing.expect(sent > created);
        try waitControlSnapshot(&control, "\"pendingUi\":{\"requestId\":\"1\"");
        const first_wait = control.testTask(task_id).?.durable.recent_order;
        try control.respondUi(task_id, run_id, 1, .{ .permission = .allow_once });
        try waitControlSnapshot(&control, "\"pendingUi\":{\"requestId\":\"2\"");
        var snapshot: [64 * 1024]u8 = undefined;
        const json = try control.writeAggregateFixture(&snapshot);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"permissionReviewState\":\"idle\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"permissionReviewState\":\"needs_user\"") == null);
        try std.testing.expectEqual(@as(usize, 0), transport.calls.load(.acquire));
        const wait_order = control.testTask(task_id).?.durable.recent_order;
        control.syncLifecycle();
        const before_answer = control.testTask(task_id).?.durable.recent_order;
        try control.respondUi(task_id, run_id, 2, .{ .permission = .deny_once });
        const after_answer = control.testTask(task_id).?.durable.recent_order;
        fake_core.releaseControlled();
        try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
        const task = control.testTask(task_id).?;
        try std.testing.expect(first_wait > sent);
        try std.testing.expect(wait_order > first_wait);
        try std.testing.expectEqual(wait_order, before_answer);
        try std.testing.expectEqual(before_answer, after_answer);
        try std.testing.expectEqual(@as(usize, 2), task.durable.ui_history_count);
        try std.testing.expectEqual(.user, task.durable.ui_history[0].?.answered_by.?);
        try std.testing.expectEqual(.user, task.durable.ui_history[1].?.answered_by.?);
    }
}

test "Control permission reviewer cannot preempt a valid manual command with a queued result" {
    for ([_]bool{ false, true }) |automatic_first| {
        fake_core.reset();
        fake_core.setNextPlan(.ui_wait);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var transport: ReviewerTransport = .{};
        var persistence: TaskPersistenceProbe = .{};
        var records: product_control.TestSupport.RunLog = .{ .only = .@"permission.review_finished" };
        var configuration = productControlConfiguration();
        configuration.log_sink = records.sink();
        configuration.task_persistence = persistence.capability();
        configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, configuration);
        defer control.deinit();
        defer transport.released.store(true, .release);
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.approval_mode = .auto_review;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        const run_id = try runPreparedTask(&control, task_id, .{ .text = "Perform the bounded operation" });
        try transport.awaitEntered(&control);
        const request_id = control.testTask(task_id).?.runtime.pending_ui_request_id;
        transport.released.store(true, .release);
        try waitReviewerJobDone(&control);
        if (automatic_first) {
            control.syncLifecycle();
            if (control.respondUi(task_id, run_id, request_id, .{ .permission = .deny_once })) |_| {
                return error.TestUnexpectedResult;
            } else |err| {
                try std.testing.expect(err == error.NoPendingUiRequest or err == error.StaleUiResponse);
            }
        } else {
            try control.respondUi(task_id, run_id, request_id, .{ .permission = .deny_once });
            control.syncLifecycle();
        }
        const task = control.testTask(task_id).?;
        try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
        try std.testing.expectEqual(if (automatic_first) @as(@TypeOf(task.durable.ui_history[0].?.answered_by.?), .reviewer) else .user, task.durable.ui_history[0].?.answered_by.?);
        try std.testing.expectEqual(if (automatic_first) @as(@TypeOf(task.durable.ui_history[0].?.state), .allowed_once) else .denied, task.durable.ui_history[0].?.state);
        // A person who answers first leaves the review superseded, not failed.
        try std.testing.expectEqualStrings(if (automatic_first) "allow_once" else "superseded", @tagName(task.durable.ui_history[0].?.review.?.outcome));
        try std.testing.expectEqual(@as(usize, 1), transport.calls.load(.acquire));
        try std.testing.expectEqual(1, records.count);
        if (automatic_first) {
            try records.expect(0, .@"permission.review_finished", .info, .{ .outcome = "allow_once", .tool_namespace = "builtin", .origin = null });
        } else {
            try records.expect(0, .@"permission.review_finished", .info, .{ .outcome = "abandoned", .cause = "state_changed", .tool_namespace = "builtin", .origin = null });
        }
    }
}

test "Control permission reviewer survives stale identities and unavailable manual choices" {
    fake_core.reset();
    fake_core.permission_session_choices = false;
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var transport: ReviewerTransport = .{};
    var persistence: TaskPersistenceProbe = .{};
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capability();
    configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, configuration);
    defer control.deinit();
    defer transport.released.store(true, .release);
    try installControlExecution(&control);
    var input = productControlTaskInput();
    input.approval_mode = .auto_review;
    const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    const run_id = try runPreparedTask(&control, task_id, .{ .text = "Perform the bounded operation" });
    try transport.awaitEntered(&control);
    const task = control.testTask(task_id).?;
    const identity = task.runtime.permission_review.identity.?;
    try std.testing.expectError(error.UnknownTask, control.respondUi(task_id + 1, run_id, identity.request_id, .{ .permission = .deny_once }));
    try std.testing.expectError(error.NoSuchRun, control.respondUi(task_id, run_id + 1, identity.request_id, .{ .permission = .deny_once }));
    try std.testing.expectError(error.StaleUiResponse, control.respondUi(task_id, run_id, identity.request_id + 1, .{ .permission = .deny_once }));
    try std.testing.expectError(error.InvalidUiResponse, control.respondUi(task_id, run_id, identity.request_id, .{ .permission = .allow_session }));
    try std.testing.expect(task.runtime.permission_review.matches(identity));
    try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
    transport.released.store(true, .release);
    try waitReviewerJobDone(&control);
    try std.testing.expectError(error.StaleUiResponse, control.respondUi(task_id, run_id, identity.request_id + 1, .{ .permission = .deny_once }));
    try std.testing.expect(task.runtime.permission_review.matches(identity));
    control.syncLifecycle();
    try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
    try std.testing.expectEqual(.reviewer, task.durable.ui_history[0].?.answered_by.?);
}

test "Control permission reviewer preserves cancelled timeout facts without accepting cancelled votes" {
    for ([_]bool{ false, true }) |timeout| {
        var transport: ReviewerTransport = .{};
        var records: product_control.TestSupport.RunLog = .{ .only = .@"permission.review_finished" };
        var configuration = productControlConfiguration();
        configuration.log_sink = records.sink();
        configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
        const scenario = try ReviewScenario.initWithConfiguration(configuration);
        defer scenario.deinit();
        _ = try scenario.control.task_runtime.testSetPermissionReviewDelegation(scenario.task_id, true);
        try transport.awaitEntered(&scenario.control);
        transport.released.store(true, .release);
        try waitReviewerJobDone(&scenario.control);
        for (scenario.control.permission_jobs) |entry| if (entry) |job| {
            job.cancellation.request();
            if (timeout) job.outcome = .{ .failure = .{ .timeout = null } };
        };
        scenario.control.syncLifecycle();
        const task = scenario.control.testTask(scenario.task_id).?;
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        const cause = task.runtime.permission_review.cause;
        try std.testing.expectEqual(@as(@TypeOf(cause), if (timeout) .timeout else .state_changed), cause);
        try std.testing.expectEqual(1, records.count);
        try records.expect(0, .@"permission.review_finished", if (timeout) .warn else .info, .{ .cause = @tagName(cause), .outcome = if (timeout) @as([]const u8, "failed") else "abandoned", .origin = if (timeout) @as(?[]const u8, "environment") else null, .tool_namespace = "builtin", .http_status = null });
        var buffer: [64 * 1024]u8 = undefined;
        const snapshot = try scenario.control.writeAggregateFixture(&buffer);
        try std.testing.expect(std.mem.indexOf(u8, snapshot, if (timeout) "\"cause\":\"timeout\"" else "\"cause\":\"state_changed\"") != null);
    }
}

test "Control permission reviewer commits only a once-only allow, hands a deny to a person, and projects audit" {
    for ([_][]const u8{
        "{\"decision\":\"allow_once\",\"reason\":\"Matches the user request\"}",
        "{\"decision\":\"deny\",\"reason\":\"Outside the user request\"}",
        "{\"decision\":\"needs_user\",\"reason\":\"Insufficient evidence\"}",
        "{\"decision\":0,\"reason\":\"invalid\"}",
        "", // HTTP 503
    }, 0..) |result, index| {
        fake_core.reset();
        fake_core.setNextPlan(.ui_wait);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var transport: ReviewerTransport = .{ .result = result, .status = if (index == 4) 503 else 200 };
        var persistence: TaskPersistenceProbe = .{};
        var records: product_control.TestSupport.RunLog = .{ .only = .@"permission.review_finished" };
        var configuration = productControlConfiguration();
        configuration.log_sink = records.sink();
        configuration.task_persistence = persistence.capability();
        configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 2 }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.approval_mode = .auto_review;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        _ = try runPreparedTask(&control, task_id, .{ .text = "Perform the bounded operation without disclosing fixture-secret" });
        const sent = control.testTask(task_id).?.durable.recent_order;
        try transport.awaitEntered(&control);
        try waitControlSnapshot(&control, "\"permissionReviewState\":\"reviewing\"");
        try std.testing.expectEqual(sent, control.testTask(task_id).?.durable.recent_order);
        const reviewing_signals = control.task_runtime.workspaceSignals(control.testTask(task_id).?.durable.workspace_id);
        try std.testing.expectEqual(@as(u32, 1), reviewing_signals.running);
        try std.testing.expectEqual(@as(u32, 0), reviewing_signals.attention);
        const before = persistence.commits;
        transport.released.store(true, .release);
        if (index == 0) {
            try waitControlSnapshot(&control, "\"answeredBy\":\"reviewer\"");
            const task = control.testTask(task_id).?;
            try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
            try std.testing.expectEqualStrings("allowed_once", @tagName(task.durable.ui_history[0].?.state));
            try std.testing.expect(persistence.commits > before);
        } else {
            // A deny is the reviewer's verdict, not its answer: the person
            // decides, as for every other result.
            try waitControlSnapshot(&control, "\"permissionReviewState\":\"needs_user\"");
            try std.testing.expect(control.testTask(task_id).?.durable.recent_order > sent);
            const manual_signals = control.task_runtime.workspaceSignals(control.testTask(task_id).?.durable.workspace_id);
            const cause = control.testTask(task_id).?.runtime.permission_review.cause;
            try std.testing.expectEqual(@as(@TypeOf(cause), switch (index) {
                1, 2 => .reviewer_concern,
                3 => .invalid_response,
                else => .call_failed,
            }), cause);
            if (index == 1) {
                try waitControlSnapshot(&control, "\"permissionReviewExplanation\":{\"cause\":\"reviewer_concern\",\"reason\":\"Outside the user request\"}");
                // The Task list and the Task view the Renderer reads both
                // say a person is needed, and the card is there.
                var output: [512 * 1024]u8 = undefined;
                const index_view = try control.writeViewFixture(&output, .{});
                try std.testing.expect(std.mem.indexOf(u8, index_view, "\"taskIndex\":[{") != null);
                try std.testing.expect(std.mem.indexOf(u8, index_view, "\"permissionReviewState\":\"needs_user\"") != null);
                const task_view = try control.writeViewFixture(&output, .{ .task_id = task_id });
                try std.testing.expect(std.mem.indexOf(u8, task_view, "\"permissionReviewState\":\"needs_user\"") != null);
                try std.testing.expect(std.mem.indexOf(u8, task_view, "\"pendingUi\":{") != null);
            }
            try std.testing.expectEqual(@as(u32, 0), manual_signals.running);
            try std.testing.expectEqual(@as(u32, 1), manual_signals.attention);
            try std.testing.expectEqual(@as(usize, 0), control.testTask(task_id).?.durable.ui_history_count);
            for (0..5) |_| control.syncLifecycle();
        }
        try std.testing.expectEqual(@as(usize, 1), transport.calls.load(.acquire));
        try std.testing.expect(!transport.invalid.load(.acquire));
        try std.testing.expectEqual(1, records.count);
        // The log keeps the reviewer's verdict; a deny went to a person.
        const outcomes = [_][]const u8{ "allow_once", "deny", "needs_user", "failed", "failed" };
        const causes = [_]?[]const u8{ null, "reviewer_concern", "reviewer_concern", "invalid_response", "call_failed" };
        try records.expect(0, .@"permission.review_finished", if (index < 3) .info else .warn, .{
            .task_id = task_id,
            .run_id = control.testTask(task_id).?.durable.runs[0].?.id,
            .outcome = outcomes[index],
            .cause = causes[index],
            .origin = if (index >= 3) @as(?[]const u8, "external_service") else null,
            .http_status = if (index == 4) @as(?u16, 503) else null,
            .sub_reason = null,
            .tool_namespace = "builtin",
        });
        if (index == 0) {
            const answered = control.testTask(task_id).?.durable.recent_order;
            records.only = .@"run.finished";
            fake_core.releaseControlled();
            try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
            try std.testing.expectEqual(sent, answered);
            try records.expect(1, .@"run.finished", .info, .{ .outcome = "completed", .interruption = "none", .permission_asks = 1, .permission_auto_allowed = 1 });
        }
    }
}

test "Control permission reviewer scrubs decoded arguments for builtin MCP and Host through the same reviewer" {
    for (0..3) |case| {
        fake_core.reset();
        fake_core.permission_arguments_json = "{\"api_key\":\"fixture\\u002dsecret\",\"nested\":[\"fixture-secret\"]}";
        fake_core.permission_tool_namespace = switch (case) {
            0 => "builtin",
            1 => "mcp",
            else => "host",
        };
        if (case == 2) {
            fake_core.permission_tool_name = "GenerateImage";
            fake_core.permission_session_choices = false;
        }
        fake_core.setNextPlan(.ui_wait);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var transport: ReviewerTransport = .{};
        var persistence: TaskPersistenceProbe = .{};
        var configuration = productControlConfiguration();
        configuration.task_persistence = persistence.capability();
        configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.approval_mode = .auto_review;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        _ = try runPreparedTask(&control, task_id, .{ .text = "Inspect the local operation" });
        try transport.awaitEntered(&control);
        try std.testing.expect(!transport.invalid.load(.acquire));
        transport.released.store(true, .release);
        try waitControlSnapshot(&control, "\"answeredBy\":\"reviewer\"");
        try std.testing.expectEqual(@as(usize, 1), transport.calls.load(.acquire));
    }
}

// S13 table (docs/product-architecture.md §2.2): a request
// whose arguments name a known credential where it cannot be redacted (a
// key) is never sent to the reviewer, and goes to the person. Since PR 6
// its review log tells it apart from an unavailable reviewer
// (`sub_reason`); the person sees the same cause.
test "Product ownership: a review whose arguments name a known credential is not sent (S13 table)" {
    fake_core.reset();
    // Escaped, so only the decoded key names it: the projection's text
    // redaction does not see it, and a key cannot be redacted in place.
    fake_core.permission_arguments_json = "{\"fixture\\u002dsecret\":1}";
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var transport: ReviewerTransport = .{};
    var records: product_control.TestSupport.RunLog = .{ .only = .@"permission.review_finished" };
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    var input = productControlTaskInput();
    input.approval_mode = .auto_review;
    const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, task_id, .{ .text = "Inspect the local operation" });
    try waitControlSnapshot(&control, "\"permissionReviewState\":\"needs_user\"");
    try std.testing.expectEqual(@as(usize, 0), transport.calls.load(.acquire));
    try records.expect(0, .@"permission.review_finished", .warn, .{
        .task_id = task_id,
        .run_id = control.testTask(task_id).?.durable.runs[0].?.id,
        .outcome = "failed",
        .cause = "unavailable",
        .origin = "unknown",
        .http_status = null,
        .sub_reason = "sensitive_arguments",
        .tool_namespace = "builtin",
    });
}

test "queued input skips permission review and keeps the request available for the user" {
    var records: product_control.TestSupport.RunLog = .{};
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    const scenario = try ReviewScenario.initConfigured(configuration, 2, .ui_wait, false);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const order_before = task.durable.recent_order;
    const result = try scenario.control.sendInput("follow-up", scenario.task_id, .{ .text = "wait for my answer" });
    try std.testing.expect(task.durable.recent_order > order_before);
    try std.testing.expectEqual(.accepted, result.outcome);
    try std.testing.expectEqual(.waiting, findSubmission(task, "follow-up").?.state);
    _ = try scenario.control.task_runtime.testSetPermissionReviewDelegation(scenario.task_id, true);
    scenario.control.syncLifecycle();
    scenario.control.syncLifecycle();
    try std.testing.expectEqual(.needs_user, task.permissionReviewPhase());
    try std.testing.expect(task.runtime.pending_ui_request_id != 0);
    var skipped: usize = 0;
    for (records.entries[0..records.count], 0..) |entry, i| {
        try std.testing.expectEqual(.info, entry.level);
        if (entry.event == .@"permission.review_finished") {
            try records.expect(i, entry.event, .info, .{ .outcome = "skipped", .cause = "input_changed", .origin = "user", .tool_namespace = "builtin" });
            skipped += 1;
        }
    }
    try std.testing.expectEqual(1, skipped);
}

test "Control stopping a Run during permission review abandons the review without warnings" {
    var records: product_control.TestSupport.RunLog = .{};
    var transport: ReviewerTransport = .{};
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
    const scenario = try ReviewScenario.initWithConfiguration(configuration);
    defer scenario.deinit();
    defer transport.released.store(true, .release);
    _ = try scenario.control.task_runtime.testSetPermissionReviewDelegation(scenario.task_id, true);
    try transport.awaitEntered(&scenario.control);
    try scenario.control.stopTask(scenario.task_id);
    var reaped = beginControlWait(&scenario.control);
    while (true) : (try reaped.next()) {
        scenario.control.syncLifecycle();
        if (scenario.control.permission_jobs[0] == null) break;
    }
    var abandoned: usize = 0;
    for (records.entries[0..records.count], 0..) |entry, index| {
        try std.testing.expectEqual(.info, entry.level);
        if (entry.event == .@"permission.review_finished") {
            try records.expect(index, entry.event, .info, .{ .outcome = "abandoned", .cause = "state_changed", .tool_namespace = "builtin", .origin = null });
            abandoned += 1;
        }
    }
    try std.testing.expectEqual(1, abandoned);
}

test "Control permission reviewer cancellation survives manual response delete and shutdown" {
    for (0..3) |case| {
        fake_core.reset();
        fake_core.setNextPlan(.ui_wait);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var transport: ReviewerTransport = .{};
        transport.hold_cancel_cleanup = case == 1;
        var configuration = productControlConfiguration();
        configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, configuration);
        defer control.deinit();
        defer transport.released.store(true, .release);
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.approval_mode = .auto_review;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        _ = try runPreparedTask(&control, task_id, .{ .text = "Perform the bounded operation" });
        try transport.awaitEntered(&control);
        switch (case) {
            0 => {
                const task = control.testTask(task_id).?;
                try control.respondUi(task_id, task.runtime.active_run_id, task.runtime.pending_ui_request_id, .{ .permission = .deny_once });
                control.syncLifecycle();
            },
            1 => {
                try control.cancel(task_id, control.testTask(task_id).?.runtime.active_run_id);
                try waitSetTaskArchived(&control, task_id);
                try control.deleteTask(task_id);
                try waitTaskDeleted(&control, task_id);
                try std.testing.expect(!transport.exited.load(.acquire));
                transport.released.store(true, .release);
            },
            2 => control.shutdownExecutor(),
            else => unreachable,
        }
        // The reviewer leaves its call before its job wakes Control.
        var exited = beginControlWait(&control);
        while (true) : (try exited.next()) {
            control.syncLifecycle();
            if (transport.exited.load(.acquire)) break;
        }
        try std.testing.expect(transport.exited.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), transport.calls.load(.acquire));
    }
}

test "Control permission reviewer requires confirmed persistence and never retries the request" {
    for ([_]product_task.history.Commit{ .failed, .outcome_unknown }) |failure| {
        fake_core.reset();
        fake_core.setNextPlan(.ui_wait);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var transport: ReviewerTransport = .{};
        var persistence: TaskPersistenceProbe = .{};
        var configuration = productControlConfiguration();
        configuration.task_persistence = persistence.capability();
        configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.approval_mode = .auto_review;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        _ = try runPreparedTask(&control, task_id, .{ .text = "Perform the bounded operation" });
        try transport.awaitEntered(&control);
        persistence.result = failure;
        transport.released.store(true, .release);
        try waitControlSnapshot(&control, "\"permissionReviewState\":\"needs_user\"");
        const task = control.testTask(task_id).?;
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        for (0..10) |_| control.syncLifecycle();
        try std.testing.expectEqual(@as(usize, 1), transport.calls.load(.acquire));
        try control.respondUi(task_id, task.runtime.active_run_id, task.runtime.pending_ui_request_id, .{ .permission = .deny_once });
        try std.testing.expectEqual(.user, task.durable.ui_history[0].?.answered_by.?);
    }
}

test "Control permission reviewer capacity includes cancelled workers until they are reaped" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 9, .queue_capacity = 9, .max_sessions = 9 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var transport: ReviewerTransport = .{ .hold_cancel_cleanup = true, .held_calls = 8 };
    var configuration = productControlConfiguration();
    configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 9, .queue_capacity = 9, .max_tasks = 9, .max_runs_per_task = 2 }, configuration);
    defer control.deinit();
    defer transport.released.store(true, .release);
    try installControlExecution(&control);
    var ids: [9]u64 = undefined;
    for (&ids, 0..) |*id, index| {
        fake_core.setNextPlan(.ui_wait);
        var input = productControlTaskInput();
        input.approval_mode = .auto_review;
        id.* = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        _ = try runPreparedTask(&control, id.*, .{ .text = "Perform the bounded operation" });
        var adopted = beginControlWait(&control);
        while (true) : (try adopted.next()) {
            try control.drainAgentEvents();
            const task = control.testTask(id.*).?;
            if (if (index < 8) task.runtime.permission_review.phase == .reviewing else task.runtime.permission_review.phase == .needs_user) break;
        }
    }
    // A Task is `.reviewing` once its review job starts, before the job's
    // call reaches the transport. A job cancelled before then ends without
    // a call and is reaped, which frees the capacity this test is about, so
    // the first Task's next review starts and never reaches `.needs_user`.
    // Every one of the eight calls is held before anything is cancelled.
    try transport.held.wait();
    const first = control.testTask(ids[0]).?;
    try control.cancel(ids[0], first.runtime.active_run_id);
    try waitSetTaskArchived(&control, ids[0]);
    try control.setTaskArchived(ids[0], false);
    fake_core.setNextPlan(.ui_wait);
    _ = try runPreparedTask(&control, ids[0], .{ .text = "A new bounded operation" });
    var adopted = beginControlWait(&control);
    while (true) : (try adopted.next()) {
        try control.drainAgentEvents();
        if (first.runtime.permission_review.phase == .needs_user) break;
    }
    // The precondition everything below rests on, so it is checked first: a
    // reviewer that exited has been reaped, which frees the capacity this test
    // is about. Asserted last, a lost hold showed up as a phase of `.reviewing`
    // and said nothing about the reason.
    try std.testing.expect(!transport.exited.load(.acquire));
    try std.testing.expectEqual(.needs_user, first.runtime.permission_review.phase);
    try std.testing.expectEqual(.needs_user, control.testTask(ids[8]).?.runtime.permission_review.phase);
    try std.testing.expectEqual(.capacity, control.testTask(ids[8]).?.runtime.permission_review.cause);
    try std.testing.expect(transport.calls.load(.acquire) <= 8);
}

fn reviewSuggestion(decision: enum { allow_once, needs_user, deny }, reason: []const u8) product_task.PermissionReviewOutcome {
    var outcome: product_task.PermissionReviewOutcome = .{ .suggestion = .{
        .decision = switch (decision) {
            .allow_once => .allow_once,
            .needs_user => .needs_user,
            .deny => .deny,
        },
        .reason = .{ .len = reason.len },
        .usage = .{},
    } };
    @memcpy(outcome.suggestion.reason.bytes[0..reason.len], reason);
    return outcome;
}

fn reviewPreparationAllocationFailure(allocator: std.mem.Allocator, scenario: *ReviewScenario) !void {
    const runtime = &scenario.control.task_runtime;
    _ = try runtime.testSetPermissionReviewDelegation(scenario.task_id, false);
    _ = try runtime.testSetPermissionReviewDelegation(scenario.task_id, true);
    const previous = runtime.allocator;
    runtime.allocator = allocator;
    defer runtime.allocator = previous;
    var preparation = (runtime.preparePermissionReview(scenario.task_id, scenario.text()) catch |err| {
        const task = scenario.control.testTask(scenario.task_id).?;
        try std.testing.expectEqual(.needs_user, task.runtime.permission_review.phase);
        try std.testing.expect((try runtime.preparePermissionReview(scenario.task_id, scenario.text())) == null);
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        return err;
    }).?;
    defer preparation.deinit();
    try std.testing.expect(runtime.finishPermissionReview(preparation.identity, .{}));
}

fn manualResponseAllocationFailure(allocator: std.mem.Allocator, scenario: *ReviewScenario) !void {
    const runtime = &scenario.control.task_runtime;
    _ = try runtime.testSetPermissionReviewDelegation(scenario.task_id, false);
    var review = try scenario.prepare();
    defer review.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const previous_allocator = runtime.allocator;
    runtime.allocator = allocator;
    defer runtime.allocator = previous_allocator;
    var response = runtime.respondUi(scenario.task_id, review.identity.run_id, review.identity.request_id, .{ .permission = .deny_once }, null) catch |err| {
        try std.testing.expect(task.runtime.permission_review.matches(review.identity));
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        return err;
    };
    // Do not deliver in the allocation harness; every iteration uses the same
    // still-pending request with a newly prepared review identity.
    response.rollback();
}

test "Task permission review survives every allocation failure before manual acceptance" {
    const scenario = try ReviewScenario.init();
    defer scenario.deinit();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, manualResponseAllocationFailure, .{scenario});
}

test "Task permission review preparation cleans up every allocation failure without expiring the request" {
    const scenario = try ReviewScenario.init();
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const request_id = task.runtime.pending_ui_request_id;
    const leases = task.runtime.worker_leases.liveCount();
    const projected_bytes = scenario.control.projection_bytes;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, reviewPreparationAllocationFailure, .{scenario});
    try std.testing.expectEqual(leases, task.runtime.worker_leases.liveCount());
    try std.testing.expectEqual(projected_bytes, scenario.control.projection_bytes);
    try std.testing.expectEqual(request_id, task.runtime.pending_ui_request_id);
    try scenario.control.respondUi(scenario.task_id, task.runtime.active_run_id, request_id, .{ .permission = .deny_once });
}

test "Task permission review prepares detached owned data using the Run model and no worker lease" {
    const scenario = try ReviewScenario.init();
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const lease_count = task.runtime.worker_leases.liveCount();
    const projection_bytes = scenario.control.projection_bytes;
    var preparation = try scenario.prepare();
    defer preparation.deinit();
    try std.testing.expectEqual(lease_count, task.runtime.worker_leases.liveCount());
    try std.testing.expectEqual(projection_bytes, scenario.control.projection_bytes);
    try std.testing.expect(std.mem.indexOf(u8, preparation.input.user_intent, "fixture-secret") == null);
    try std.testing.expectEqualStrings(task.durable.runs[0].?.execution_model, preparation.execution.model);
    try std.testing.expectEqualStrings("fixture-secret", preparation.execution.secret);
    try std.testing.expectEqual(task.durable.id, preparation.identity.task_id);
    try std.testing.expect(try scenario.control.task_runtime.testSetPermissionReviewDelegation(scenario.task_id, false));
    try std.testing.expect(std.mem.indexOf(u8, preparation.input.user_intent, "bounded operation") != null);
    var commit = ReviewCommit{};
    try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSuggestion(.allow_once, "ok"), commit.effects(scenario)));
    try std.testing.expectEqual(@as(usize, 0), commit.calls);
}

test "Task permission review carries earlier user authorization into a continuation without Tool output" {
    const scenario = try ReviewScenario.init();
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const previous_id = task.runtime.active_run_id;
    try scenario.control.respondUi(scenario.task_id, previous_id, task.runtime.pending_ui_request_id, .{ .permission = .allow_once });
    fake_core.releaseControlled();
    try waitControlSnapshot(&scenario.control, "\"terminal\":{\"outcome\":\"completed\"");
    fake_core.setNextPlan(.ui_wait);
    _ = try runPreparedTask(&scenario.control, scenario.task_id, .{ .text = "Start installing" });
    try waitControlSnapshot(&scenario.control, "\"currentRunPhase\":\"waiting_ui\"");
    var prepared = try scenario.prepare();
    defer prepared.deinit();
    try std.testing.expectEqualStrings("Start installing", prepared.input.user_intent);
    try std.testing.expect(std.mem.indexOf(u8, prepared.input.user_history_json, "bounded operation") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.input.user_history_json, "fixture-secret") == null);
    try std.testing.expectEqual(@as(usize, 0), prepared.input.omitted_user_messages);
    try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
}

test "Task permission review submits only a once-only allow and sanitizes reviewer attribution" {
    var records: product_control.TestSupport.RunLog = .{ .only = .@"permission.answered" };
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    configuration.run_clock.now_ms_fn = operationLogClock;
    const scenario = try ReviewScenario.initWithConfiguration(configuration);
    defer scenario.deinit();
    var preparation = try scenario.prepare();
    defer preparation.deinit();
    var commit = ReviewCommit{};
    try std.testing.expect(scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSuggestion(.allow_once, "bounded fixture-secret operation"), commit.effects(scenario)));
    try std.testing.expectEqual(@as(usize, 1), commit.calls);
    const task = scenario.control.testTask(scenario.task_id).?;
    const record = &task.durable.ui_history[0].?;
    try std.testing.expectEqual(.reviewer, record.answered_by.?);
    try std.testing.expectEqual(product_task.testing.state_module.UiRecordState.allowed_once, record.state);
    try std.testing.expectEqualStrings("bounded *** operation", record.reviewReason().?);
    try std.testing.expect(record.redacted);
    try records.expect(0, .@"permission.answered", .info, .{ .task_id = scenario.task_id, .run_id = preparation.identity.run_id, .answered_by = "reviewer", .choice = "allow_once", .tool_namespace = "builtin" });
    try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSuggestion(.allow_once, "late"), commit.effects(scenario)));
    try std.testing.expectEqual(@as(usize, 1), commit.calls);
}

test "the reviewer never denies: a step it would refuse goes to a person with its reason, who may allow it once but not for the Task" {
    const Answer = enum { allow_once, deny_once };
    for ([_]product_task.testing.state_module.PermissionInteraction{ .interactive, .noninteractive }) |interaction| for (std.enums.values(Answer)) |answer| {
        var records: product_control.TestSupport.RunLog = .{ .only = .@"permission.review_finished" };
        var configuration = productControlConfiguration();
        configuration.log_sink = records.sink();
        const scenario = try ReviewScenario.initWithConfiguration(configuration);
        defer scenario.deinit();
        const task = scenario.control.testTask(scenario.task_id).?;
        // What a scheduled occurrence's Run is; the Task's own value says a
        // schedule created it, as only such a Task holds an unattended Run.
        const run = product_task.testing.state_module.findRun(task.durable.runs, task.runtime.active_run_id).?;
        run.permission_interaction = interaction;
        task.durable.permission_interaction = interaction;
        const run_id = run.id;
        const request_id = task.runtime.pending_ui_request_id;
        // Without a review the card offers to remember the allow.
        var output: [512 * 1024]u8 = undefined;
        var view = try scenario.control.writeViewFixture(&output, .{ .task_id = scenario.task_id });
        try std.testing.expect(std.mem.indexOf(u8, view, "\"availableChoices\":[\"deny_once\",\"allow_once\",\"allow_session\"]") != null);
        var preparation = try scenario.prepare();
        defer preparation.deinit();
        var commit = ReviewCommit{};
        try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSuggestion(.deny, "Sends fixture-secret data out."), commit.effects(scenario)));
        try std.testing.expectEqual(@as(usize, 0), commit.calls);
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        try std.testing.expectEqual(.needs_user, task.permissionReviewPhase());
        try std.testing.expectEqual(request_id, task.runtime.pending_ui_request_id);
        // The card shows at once, with the reviewer's reason, and offers
        // nothing to remember.
        try waitControlSnapshot(&scenario.control, "\"permissionReviewExplanation\":{\"cause\":\"reviewer_concern\",\"reason\":\"Sends *** data out.\"}");
        view = try scenario.control.writeViewFixture(&output, .{ .task_id = scenario.task_id });
        try std.testing.expect(std.mem.indexOf(u8, view, "\"permissionReviewState\":\"needs_user\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, view, "\"availableChoices\":[\"deny_once\",\"allow_once\"]") != null);
        try std.testing.expect(std.mem.indexOf(u8, view, "\"onceOnly\":\"reviewer_denied\"") != null);
        try std.testing.expectEqual(@as(usize, 0), uiAnsweredCallbacks());
        // The same judgement refuses a remembered allow, however it arrives.
        try std.testing.expectError(error.InvalidUiResponse, scenario.control.respondUi(scenario.task_id, run_id, request_id, .{ .permission = .allow_session }));
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        try scenario.control.respondUi(scenario.task_id, run_id, request_id, .{ .permission = switch (answer) {
            .allow_once => .allow_once,
            .deny_once => .deny_once,
        } });
        const record = &task.durable.ui_history[0].?;
        try std.testing.expectEqual(.user, record.answered_by.?);
        try std.testing.expectEqual(@as(task_state.UiRecordState, switch (answer) {
            .allow_once => .allowed_once,
            .deny_once => .denied,
        }), record.state);
        try std.testing.expect(record.reviewReason() == null);
        // The audit keeps the reviewer's verdict; the person's answer is
        // the record's own, and no step was allowed automatically.
        const review = record.review.?;
        try std.testing.expectEqual(.deny, review.outcome);
        try std.testing.expectEqual(.reviewer_concern, review.cause.?);
        try std.testing.expectEqualStrings("Sends *** data out.", review.reasonText().?);
        try std.testing.expectEqual(@as(u32, 0), run.permission_auto_allowed);
        try std.testing.expectEqual(@as(usize, 0), task.durable.permission_grants.items.items.len);
        // Product's own history accepts it (the shared fixture's shape is
        // checked where a clock times the review).
        var scratch = try scenario.control.buildTaskStateWire();
        defer scratch.deinit();
        try std.testing.expect(product_task.history.validateCandidate(&scratch.state, scenario.control.taskPersistenceLimits()) == null);
        try std.testing.expectEqual(1, records.count);
        try records.expect(0, .@"permission.review_finished", .info, .{ .outcome = "deny", .cause = "reviewer_concern", .origin = null, .sub_reason = null, .tool_namespace = "builtin" });
        // Core takes the answer on its own thread, after `respondUi` has
        // returned: it counts the callback, then decodes the answer and
        // reports its provenance, which wakes Control.
        try waitPermissionAnswers(&scenario.control, 1);
        try std.testing.expectEqual(@as(usize, 1), uiAnsweredCallbacks());
    };
}

test "Task permission review failures and needs-user retain the original manual wait without retry" {
    const Case = struct {
        outcome: product_task.PermissionReviewOutcome,
        cause: product_task.testing.attachment_module.PermissionReviewState.Cause,
    };
    for ([_]Case{
        .{ .outcome = .{ .failure = .{ .timeout = null } }, .cause = .timeout },
        .{ .outcome = .{ .failure = .{ .completion = .malformed_response } }, .cause = .invalid_response },
        .{ .outcome = .{ .failure = .{ .completion = .unsupported_response } }, .cause = .invalid_response },
        .{ .outcome = .{ .failure = .{ .completion = .{ .provider_rejected = .{ .status = 503, .category = .provider_failure } } } }, .cause = .call_failed },
        .{ .outcome = reviewSuggestion(.needs_user, "Evidence fixture-secret is missing."), .cause = .reviewer_concern },
    }) |case| {
        const outcome = case.outcome;
        var records: product_control.TestSupport.RunLog = .{ .only = .@"permission.answered" };
        var configuration = productControlConfiguration();
        configuration.log_sink = records.sink();
        configuration.run_clock.now_ms_fn = operationLogClock;
        const scenario = try ReviewScenario.initWithConfiguration(configuration);
        defer scenario.deinit();
        var preparation = try scenario.prepare();
        defer preparation.deinit();
        var commit = ReviewCommit{};
        try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(preparation.identity, outcome, commit.effects(scenario)));
        try std.testing.expectEqual(@as(usize, 0), commit.calls);
        try std.testing.expect((try scenario.control.task_runtime.preparePermissionReview(scenario.task_id, scenario.text())) == null);
        const task = scenario.control.testTask(scenario.task_id).?;
        const review = &task.runtime.permission_review;
        try std.testing.expectEqual(case.cause, review.cause);
        try std.testing.expectEqualStrings(if (outcome == .failure) "" else "Evidence *** is missing.", review.reason[0..review.reason_len]);
        try std.testing.expect(!scenario.control.task_runtime.finishPermissionReview(preparation.identity, .{ .cause = .unavailable }));
        try std.testing.expectEqual(case.cause, review.cause);
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        try std.testing.expectEqual(preparation.identity.request_id, task.runtime.pending_ui_request_id);
        var tentative = try scenario.control.task_runtime.respondUi(scenario.task_id, preparation.identity.run_id, preparation.identity.request_id, .{ .permission = .deny_once }, null);
        tentative.rollback();
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        try std.testing.expectEqual(case.cause, task.runtime.permission_review.cause);
        try std.testing.expectEqual(preparation.identity.request_id, task.runtime.pending_ui_request_id);
        try scenario.control.respondUi(scenario.task_id, preparation.identity.run_id, preparation.identity.request_id, .{ .permission = .allow_once });
        const record = &task.durable.ui_history[0].?;
        try std.testing.expectEqual(.user, record.answered_by.?);
        try std.testing.expectEqual(1, records.count);
        try records.expect(0, .@"permission.answered", .info, .{ .answered_by = "user", .choice = "allow_once", .tool_namespace = "builtin" });
        try std.testing.expect(record.reviewReason() == null);
        try std.testing.expectEqual(case.cause, record.review.?.cause.?);
        try std.testing.expectEqualStrings(if (outcome == .failure) "failed" else "needs_user", @tagName(record.review.?.outcome));
        if (outcome != .failure) try std.testing.expectEqualStrings("Evidence *** is missing.", record.review.?.reasonText().?);
    }
}

/// A run clock the test moves: boot milliseconds and the wall clock.
const ReviewClock = struct {
    ms: u64 = 1_000,
    unix_ms: u64 = 1_765_000_000_000,

    fn now(context: ?*anyopaque) ?u64 {
        const self: *const ReviewClock = @ptrCast(@alignCast(context.?));
        return self.ms;
    }

    fn nowUnix(context: ?*anyopaque) ?u64 {
        const self: *const ReviewClock = @ptrCast(@alignCast(context.?));
        return self.unix_ms;
    }

    fn configuration(self: *ReviewClock) product_control.Configuration {
        var value = productControlConfiguration();
        value.run_clock = .{ .context = self, .now_ms_fn = now, .now_unix_ms_fn = nowUnix };
        return value;
    }
};

fn reviewSpending(decision: enum { allow_once, needs_user, deny }, reason: []const u8) product_task.PermissionReviewOutcome {
    var outcome = reviewSuggestion(switch (decision) {
        .allow_once => .allow_once,
        .needs_user => .needs_user,
        .deny => .deny,
    }, reason);
    outcome.suggestion.usage = .{ .input_tokens = 11, .output_tokens = 7, .cache_read_input_tokens = 3, .cache_creation_input_tokens = 2 };
    return outcome;
}

fn expectReviewSpent(review: product_task.testing.attachment_module.PermissionReviewState.Audit, duration_ms: u64) !void {
    try std.testing.expectEqual(@as(?u64, duration_ms), review.duration_ms);
    // The model replied, so what it reported using is kept.
    const usage = review.usage orelse return error.ReviewUsageMissing;
    try std.testing.expectEqual(@as(u64, 11), usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 7), usage.output_tokens);
    try std.testing.expectEqual(@as(u64, 3), usage.cache_read_input_tokens);
    try std.testing.expectEqual(@as(u64, 2), usage.cache_creation_input_tokens);
}

test "automatic review keeps how long each decision took and what its model reported, in the record and the view" {
    const Case = enum { allow_once, deny, needs_user, invalid_reply, timeout, late_timeout };
    for (std.enums.values(Case)) |case| {
        var clock: ReviewClock = .{};
        const scenario = try ReviewScenario.initWithConfiguration(clock.configuration());
        defer scenario.deinit();
        var preparation = try scenario.prepare();
        defer preparation.deinit();
        // Under review: the view says since when, on the wall clock.
        var output: [512 * 1024]u8 = undefined;
        var view = try scenario.control.writeViewFixture(&output, .{ .task_id = scenario.task_id });
        try std.testing.expect(std.mem.indexOf(u8, view, "\"permissionReviewState\":\"reviewing\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, view, "\"permissionReviewStartedAtUnixMs\":\"1765000000000\"") != null);
        clock.ms += 3_250;
        clock.unix_ms += 3_250;
        const outcome: product_task.PermissionReviewOutcome = switch (case) {
            .allow_once => reviewSpending(.allow_once, "Matches the request."),
            .deny => reviewSpending(.deny, "Sends data out."),
            .needs_user => reviewSpending(.needs_user, "Needs the user's word."),
            .invalid_reply => .{ .failure = .{ .invalid_output = .{ .input_tokens = 11, .output_tokens = 7, .cache_read_input_tokens = 3, .cache_creation_input_tokens = 2 } } },
            .timeout => .{ .failure = .{ .timeout = null } },
            // The reply had arrived when the deadline passed: it was paid for.
            .late_timeout => .{ .failure = .{ .timeout = .{ .input_tokens = 11, .output_tokens = 7, .cache_read_input_tokens = 3, .cache_creation_input_tokens = 2 } } },
        };
        var commit = ReviewCommit{};
        const answered = scenario.control.task_runtime.acceptPermissionReview(preparation.identity, outcome, commit.effects(scenario));
        try std.testing.expectEqual(case == .allow_once, answered);
        const task = scenario.control.testTask(scenario.task_id).?;
        if (!answered) {
            // Handed to a person; their answer carries what the review spent.
            try scenario.control.respondUi(scenario.task_id, preparation.identity.run_id, preparation.identity.request_id, .{ .permission = .allow_once });
        }
        const record = &task.durable.ui_history[0].?;
        const review = record.review.?;
        try std.testing.expectEqualStrings(switch (case) {
            .allow_once => "allow_once",
            .deny => "deny",
            .needs_user => "needs_user",
            .invalid_reply, .timeout, .late_timeout => "failed",
        }, @tagName(review.outcome));
        if (case == .timeout) {
            // No reply arrived: nothing was reported as used.
            try std.testing.expectEqual(@as(?u64, 3_250), review.duration_ms);
            try std.testing.expect(review.usage == null);
        } else try expectReviewSpent(review, 3_250);
        view = try scenario.control.writeViewFixture(&output, .{ .task_id = scenario.task_id });
        try std.testing.expect(std.mem.indexOf(u8, view, "\"permissionReviewStartedAtUnixMs\":null") != null);
        try std.testing.expect(std.mem.indexOf(u8, view, if (case == .timeout)
            "\"durationMs\":\"3250\",\"usage\":null}"
        else
            "\"durationMs\":\"3250\",\"usage\":{\"input\":\"11\",\"output\":\"7\",\"cacheRead\":\"3\",\"cacheCreation\":\"2\"}}") != null);
    }
}

test "a person answering while the reviewer holds the request supersedes the review, and its late result is dropped" {
    for ([_]product_control.PermissionChoice{ .allow_once, .deny_once }) |choice| {
        var clock: ReviewClock = .{};
        const scenario = try ReviewScenario.initWithConfiguration(clock.configuration());
        defer scenario.deinit();
        var preparation = try scenario.prepare();
        defer preparation.deinit();
        clock.ms += 1_500;
        const task = scenario.control.testTask(scenario.task_id).?;
        try std.testing.expectEqual(.reviewing, task.permissionReviewPhase());
        try scenario.control.respondUi(scenario.task_id, preparation.identity.run_id, preparation.identity.request_id, .{ .permission = choice });
        const record = &task.durable.ui_history[0].?;
        try std.testing.expectEqual(.user, record.answered_by.?);
        const review = record.review.?;
        // Not a failure of the review: someone answered first.
        try std.testing.expectEqualStrings("superseded", @tagName(review.outcome));
        try std.testing.expect(review.cause == null and review.reasonText() == null and review.usage == null);
        try std.testing.expectEqual(@as(?u64, 1_500), review.duration_ms);
        // The reviewer's result arrives after the answer and changes nothing.
        var commit = ReviewCommit{};
        try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSpending(.deny, "Too late."), commit.effects(scenario)));
        try std.testing.expectEqual(@as(usize, 0), commit.calls);
        try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
        try std.testing.expectEqualStrings("superseded", @tagName(task.durable.ui_history[0].?.review.?.outcome));
        var output: [512 * 1024]u8 = undefined;
        const view = try scenario.control.writeViewFixture(&output, .{ .task_id = scenario.task_id });
        try std.testing.expect(std.mem.indexOf(u8, view, "\"review\":{\"outcome\":\"superseded\",\"cause\":null,\"reason\":null,\"durationMs\":\"1500\",\"usage\":null}") != null);
    }
}

test "a card offers to remember an allow only when it can state everything that allow lets through" {
    const Case = struct { command: []const u8, allow: bool, once_only: []const u8 = "null" };
    for ([_]Case{
        .{ .command = "{\"command\":\"git status\"}", .allow = true },
        // The same text runs whatever build.py becomes.
        .{ .command = "{\"command\":\"python build.py\"}", .allow = false, .once_only = "\"runs_code\"" },
        .{ .command = "{\"command\":\"git pull && npm ci\"}", .allow = false, .once_only = "\"runs_code\"" },
        .{ .command = "{\"command\":\".\\\\deploy.ps1\"}", .allow = false, .once_only = "\"runs_code\"" },
        // A credential the card hides.
        .{ .command = "{\"command\":\"echo fixture-secret\"}", .allow = false, .once_only = "\"hidden_content\"" },
    }) |case| {
        const scenario = try ReviewScenario.initPermission(productControlConfiguration(), 2, .ui_wait, false, .manual, null, .{ .arguments_json = case.command });
        defer scenario.deinit();
        const task = scenario.control.testTask(scenario.task_id).?;
        const run_id = task.runtime.active_run_id;
        const request_id = task.runtime.pending_ui_request_id;
        var output: [512 * 1024]u8 = undefined;
        const view = try scenario.control.writeViewFixture(&output, .{ .task_id = scenario.task_id });
        try std.testing.expect(std.mem.indexOf(u8, view, if (case.allow)
            "\"availableChoices\":[\"deny_once\",\"allow_once\",\"allow_session\"]"
        else
            "\"availableChoices\":[\"deny_once\",\"allow_once\"]") != null);
        // The card says why it allows only once.
        var once_only: [64]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, view, try std.fmt.bufPrint(&once_only, "\"onceOnly\":{s}", .{case.once_only})) != null);
        if (case.allow) continue;
        // The same judgement refuses an allow the card never offered.
        try std.testing.expectError(error.InvalidUiResponse, scenario.control.respondUi(scenario.task_id, run_id, request_id, .{ .permission = .allow_session }));
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        // No card offers a remembered denial; one that still arrives is
        // accepted, as it only narrows.
        try scenario.control.respondUi(scenario.task_id, run_id, request_id, .{ .permission = .deny_session });
        try std.testing.expectEqual(task_state.PermissionGrant.Effect.deny, task.durable.permission_grants.items.items[0].effect);
    }
}

/// One way Product ends a request, at one review phase, as the shared
/// fixture names it. The Renderer's contract test decodes every entry.
const AuditShape = struct {
    path: []const u8,
    phase: []const u8,
    state: []const u8,
    answeredBy: ?[]const u8,
    policyBasis: ?[]const u8,
    review: ?ReviewShape,

    const ReviewShape = struct {
        outcome: []const u8,
        cause: ?[]const u8,
        reason: bool,
        durationMs: bool,
        usage: bool,
    };

    fn of(path: []const u8, phase: []const u8, record: *const task_state.UiRecord) AuditShape {
        return .{
            .path = path,
            .phase = phase,
            .state = @tagName(record.state),
            .answeredBy = if (record.answered_by) |source| @tagName(source) else null,
            .policyBasis = if (record.policy_basis) |basis| @tagName(basis) else null,
            .review = if (record.review) |*review| .{
                .outcome = @tagName(review.outcome),
                .cause = if (review.cause) |cause| @tagName(cause) else null,
                .reason = review.reasonText() != null,
                .durationMs = review.duration_ms != null,
                .usage = review.usage != null,
            } else null,
        };
    }
};

fn lastUiRecord(task: *const task_state.Task) *const task_state.UiRecord {
    const history = task.durable.ui_history;
    return &history[(task.durable.ui_history_next + history.len - 1) % history.len].?;
}

/// What Product just wrote must pass its own history validation, and have
/// the shape the shared fixture lists for this path and phase, which the
/// Renderer's decoder is tested to accept.
fn expectAuditAccepted(control: *product_control.Runtime, shape: AuditShape) !void {
    var scratch = try control.buildTaskStateWire();
    defer scratch.deinit();
    try std.testing.expect(product_task.history.validateCandidate(&scratch.state, control.taskPersistenceLimits()) == null);
    const expected = try std.json.parseFromSlice([]const AuditShape, std.testing.allocator, @import("review_audit_fixture").permission_review_audits, .{});
    defer expected.deinit();
    for (expected.value) |entry| {
        if (std.mem.eql(u8, entry.path, shape.path) and std.mem.eql(u8, entry.phase, shape.phase))
            return std.testing.expectEqualDeep(entry, shape);
    }
    return error.AuditShapeNotInFixture;
}

const AuditPath = enum { user_answer, reviewer_answer, stop, close };
const AuditPhase = enum { never, reviewing, handed_concern, handed_deny, handed_failure, not_started, decided_allow };

const sensitive_read_arguments = "{\"file_path\":\"" ++ (if (@import("builtin").os.tag == .windows) "C:/METAWORK-TEST-HOME/.ssh/config" else "/metawork-test-home/.ssh/config") ++ "\"}";

/// Brings an interactive Task's request to `phase`, ends it by `path`, and
/// checks what was written.
fn driveInteractiveAudit(path: AuditPath, phase: AuditPhase) !void {
    var clock: ReviewClock = .{};
    var configuration = clock.configuration();
    const scenario = if (phase == .not_started) blk: {
        configuration.directories.sensitive_places = &test_places;
        break :blk try ReviewScenario.initPermission(configuration, 2, .ui_wait, false, .manual, null, .{ .tool_name = "Read", .arguments_json = sensitive_read_arguments });
    } else try ReviewScenario.initWithConfiguration(configuration);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const run_id = task.runtime.active_run_id;
    const request_id = task.runtime.pending_ui_request_id;
    var commit = ReviewCommit{};
    switch (phase) {
        .never => {},
        // MetaWork's own policy hands it to a person; the reviewer never sees it.
        .not_started => {
            _ = try scenario.control.task_runtime.testSetPermissionReviewDelegation(scenario.task_id, true);
            try std.testing.expect((try scenario.control.task_runtime.preparePermissionReview(scenario.task_id, scenario.text())) == null);
        },
        .reviewing, .handed_concern, .handed_deny, .handed_failure, .decided_allow => {
            var preparation = try scenario.prepare();
            defer preparation.deinit();
            clock.ms += 1_500;
            const accepted = switch (phase) {
                .reviewing => false,
                .handed_concern => scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSpending(.needs_user, "Needs the user's word."), commit.effects(scenario)),
                // The reviewer's deny goes to a person, like its concern.
                .handed_deny => scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSpending(.deny, "Sends data out."), commit.effects(scenario)),
                .handed_failure => scenario.control.task_runtime.acceptPermissionReview(preparation.identity, .{ .failure = .{ .timeout = null } }, commit.effects(scenario)),
                .decided_allow => scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSpending(.allow_once, "Matches the request."), commit.effects(scenario)),
                .never, .not_started => unreachable,
            };
            try std.testing.expectEqual(phase == .decided_allow, accepted);
        },
    }
    switch (path) {
        .user_answer => try scenario.control.respondUi(scenario.task_id, run_id, request_id, .{ .permission = .allow_once }),
        .reviewer_answer => {},
        .stop => try scenario.control.stopTask(scenario.task_id),
        .close => try std.testing.expect(try product_control.TestSupport.retryTaskSessionClose(&scenario.control, scenario.task_id)),
    }
    try std.testing.expectEqual(request_id, lastUiRecord(task).request_id);
    try expectAuditAccepted(&scenario.control, AuditShape.of(@tagName(path), @tagName(phase), lastUiRecord(task)));
}

/// A Task in the automatic review mode whose request Control's reviewer
/// holds, or has handed to a person, 2 s after review began; then the mode
/// is switched to manual and, 5 s later, a person answers. The record. An
/// approval change needs what a real Task has: confirmed history, a trusted
/// Workspace and a checkpoint store.
fn driveModeSwitchAudit(phase: AuditPhase) !task_state.UiRecord {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    var wakes: ControlWakes = .{};
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
        .event_ready_notifier = .{ .context = &wakes, .notify_fn = ControlWakes.eventReady },
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer checkpoint_store.deinit();
    const bytes = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    var history = TaskPersistenceProbe{ .storage = bytes, .main_thread = std.Thread.getCurrentId() };
    var clock: ReviewClock = .{};
    var transport: ReviewerTransport = .{ .result = "{\"decision\":\"needs_user\",\"reason\":\"Needs the user's word.\"}" };
    var configuration = clock.configuration();
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = history.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
    configuration.change_notifier = .{ .context = &wakes, .wake = ControlWakes.changed };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1 }, configuration);
    defer control.deinit();
    defer transport.released.store(true, .release);
    try installControlExecution(&control);
    var input = productControlTaskInput();
    input.workspace_root = home;
    input.trust = .explicitly_trusted;
    input.approval_mode = .auto_review;
    const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, task_id, .{ .text = "Perform the bounded operation" });
    const task = control.testTask(task_id).?;
    // Control's reviewer takes the request.
    var reviewing = wakes.begin();
    while (true) : (try reviewing.next()) {
        try control.drainAgentEvents();
        if (task.runtime.pending_ui_request_id != 0 and task.permissionReviewPhase() == .reviewing) break;
    }
    const run_id = task.runtime.active_run_id;
    const request_id = task.runtime.pending_ui_request_id;
    clock.ms += 2_000;
    switch (phase) {
        .reviewing => {},
        .handed_concern => {
            transport.released.store(true, .release);
            var handed = wakes.begin();
            while (true) : (try handed.next()) {
                try control.drainAgentEvents();
                if (task.permissionReviewPhase() == .needs_user) break;
            }
        },
        else => unreachable,
    }
    _ = try control.setApprovalMode(task_id, .manual, task.durable.binding_epoch, task.durable.approval_revision);
    clock.ms += 5_000;
    try control.respondUi(task_id, run_id, request_id, .{ .permission = .allow_once });
    const record = lastUiRecord(task);
    try std.testing.expectEqual(request_id, record.request_id);
    try expectAuditAccepted(&control, AuditShape.of("mode_switch_answer", @tagName(phase), record));
    return record.*;
}

/// A scheduled Task in the auto-review mode whose occurrence Run's request
/// the reviewer holds, or has handed to a person; then nobody answers.
fn driveUnattendedAudit(phase: AuditPhase) !void {
    var transport: ReviewerTransport = .{ .result = if (phase == .handed_deny)
        "{\"decision\":\"deny\",\"reason\":\"Sends data out.\"}"
    else
        "{\"decision\":\"needs_user\",\"reason\":\"Needs the user's word.\"}" };
    var scenario: ScheduledApproval = undefined;
    try scenario.init(.{ .reviewer = &transport });
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    defer transport.released.store(true, .release);
    scenario.control.setScheduleBackgroundAvailableNoFail(true);
    const schedule_id = try scenario.control.createScheduledTask(.{
        .title = "Hourly",
        .model_selection = try product_control.TestSupport.fixtureModelSelection(&scenario.control),
        .approval_mode = .auto_review,
        .input = "Perform an operation requiring permission",
        .recurrence = .{ .interval = .{ .start_at_unix_seconds = 2_000, .every_seconds = 3_600 } },
    });
    scenario.schedule_support.now = 2_000;
    scenario.control.onScheduledTaskTimer();
    const task_id = scenario.control.schedule.store.find(schedule_id).?.last_occurrence.?.task_id;
    const task = scenario.control.testTask(task_id).?;
    // The occurrence's request reaches the reviewer: the pass that takes it
    // starts the review.
    var reviewing = scenario.wakes.begin();
    while (true) : (try reviewing.next()) {
        try scenario.control.drainAgentEvents();
        if (task.runtime.pending_ui_request_id != 0 and task.permissionReviewPhase() == .reviewing) break;
    }
    switch (phase) {
        // The plan is due again while the reviewer still holds the request.
        .reviewing => {
            try std.testing.expectEqual(.reviewing, task.permissionReviewPhase());
            scenario.schedule_support.now = 5_600;
            scenario.control.onScheduledTaskTimer();
        },
        // The reviewer hands it to a person, or would deny it and a person
        // decides all the same; nobody answers in time.
        .handed_concern, .handed_deny => {
            transport.released.store(true, .release);
            var handed = scenario.wakes.begin();
            while (true) : (try handed.next()) {
                try scenario.control.drainAgentEvents();
                if (task.permissionReviewPhase() == .needs_user and task.unattended_wait != null) break;
            }
            scenario.clock.now_unix_ms += 2 * std.time.ms_per_hour;
            scenario.control.onUnattendedWaitTimer();
        },
        else => unreachable,
    }
    try scenario.waitUnanswered(task_id, 1);
    const record = &task.durable.ui_history[0].?;
    try std.testing.expectEqual(task_state.UiRecordState.unanswered, record.state);
    // The writer committed it: no history commit refuses the record.
    try std.testing.expectEqual(.ready, scenario.control.history_writer.health);
    try expectAuditAccepted(&scenario.control, AuditShape.of("unattended_release", @tagName(phase), record));
}

test "every way Product ends a request writes a review audit its own history and the Renderer accept" {
    const interactive = [_]struct { AuditPath, AuditPhase }{
        .{ .user_answer, .never },
        .{ .user_answer, .reviewing },
        .{ .user_answer, .handed_concern },
        .{ .user_answer, .handed_deny },
        .{ .user_answer, .handed_failure },
        .{ .user_answer, .not_started },
        .{ .reviewer_answer, .decided_allow },
        .{ .stop, .never },
        .{ .stop, .reviewing },
        .{ .stop, .handed_concern },
        .{ .stop, .handed_deny },
        .{ .close, .reviewing },
    };
    for (interactive) |entry| driveInteractiveAudit(entry[0], entry[1]) catch |err| {
        std.debug.print("review audit path {t} at phase {t}\n", .{ entry[0], entry[1] });
        return err;
    };
    for ([_]AuditPhase{ .reviewing, .handed_concern }) |phase| {
        _ = driveModeSwitchAudit(phase) catch |err| {
            std.debug.print("review audit path mode_switch_answer at phase {t}\n", .{phase});
            return err;
        };
    }
    for ([_]AuditPhase{ .reviewing, .handed_concern, .handed_deny }) |phase| {
        driveUnattendedAudit(phase) catch |err| {
            std.debug.print("review audit path unattended_release at phase {t}\n", .{phase});
            return err;
        };
    }
    // A policy answer carries no review: a remembered allow answers the
    // Run's second identical request when it arrives.
    var wakes: ControlWakes = .{};
    var configuration = productControlConfiguration();
    configuration.change_notifier = .{ .context = &wakes, .wake = ControlWakes.changed };
    const scenario = try ReviewScenario.initPermission(configuration, 2, .ui_wait_repeated, false, .manual, "\"currentRunPhase\":\"waiting_ui\"", .{ .arguments_json = "{\"command\":\"git status\"}", .wakes = &wakes });
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    const task = scenario.control.testTask(scenario.task_id).?;
    try scenario.control.respondUi(scenario.task_id, task.runtime.active_run_id, task.runtime.pending_ui_request_id, .{ .permission = .allow_session });
    var answered = wakes.begin();
    while (true) : (try answered.next()) {
        try scenario.control.drainAgentEvents();
        if (task.durable.ui_history_count == 2) break;
    }
    try expectAuditAccepted(&scenario.control, AuditShape.of("policy_answer", "never", lastUiRecord(task)));
    // Every entry of the fixture was produced above.
    const expected = try std.json.parseFromSlice([]const AuditShape, std.testing.allocator, @import("review_audit_fixture").permission_review_audits, .{});
    defer expected.deinit();
    try std.testing.expectEqual(interactive.len + 2 + 3 + 1, expected.value.len);
}

test "a request handed straight to a person never shows an earlier request's review" {
    var wakes: ControlWakes = .{};
    var clock: ReviewClock = .{};
    var configuration = clock.configuration();
    configuration.directories.sensitive_places = &test_places;
    configuration.change_notifier = .{ .context = &wakes, .wake = ControlWakes.changed };
    const scenario = try ReviewScenario.initPermission(configuration, 2, .ui_wait_repeated, false, .manual, "\"currentRunPhase\":\"waiting_ui\"", .{ .wakes = &wakes });
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    const task = scenario.control.testTask(scenario.task_id).?;
    // The first request is reviewed, handed over with a reason, and answered.
    {
        var preparation = try scenario.prepare();
        defer preparation.deinit();
        clock.ms += 3_000;
        var commit = ReviewCommit{};
        try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSpending(.needs_user, "Needs the user's word."), commit.effects(scenario)));
    }
    // The second asks to read a sensitive place: no review, straight to a person.
    fake_core.lock();
    fake_core.permission_tool_name = "Read";
    fake_core.permission_arguments_json = sensitive_read_arguments;
    fake_core.unlock();
    try scenario.control.respondUi(scenario.task_id, task.runtime.active_run_id, task.runtime.pending_ui_request_id, .{ .permission = .allow_once });
    try std.testing.expectEqualStrings("needs_user", @tagName(task.durable.ui_history[0].?.review.?.outcome));
    var second = wakes.begin();
    while (true) : (try second.next()) {
        try scenario.control.drainAgentEvents();
        if (task.runtime.pending_ui_request_id != 0 and task.permissionReviewPhase() == .needs_user) break;
    }
    try scenario.control.respondUi(scenario.task_id, task.runtime.active_run_id, task.runtime.pending_ui_request_id, .{ .permission = .allow_once });
    const review = lastUiRecord(task).review.?;
    try std.testing.expectEqualStrings("not_started", @tagName(review.outcome));
    try std.testing.expectEqualStrings("sensitive_location", @tagName(review.cause.?));
    try std.testing.expect(review.reasonText() == null and review.duration_ms == null and review.usage == null);
}

/// An Account token Control knows and the Run's execution does not carry.
const ControlOnlyCredential = struct {
    const value = "account-token-only-control-knows";

    fn visit(_: *anyopaque, context: *anyopaque, visitor: *const fn (*anyopaque, []const u8) std.mem.Allocator.Error!void) std.mem.Allocator.Error!void {
        try visitor(context, value);
    }
};

test "a remembered allow refused by the card is refused when answered, for a credential only Control knows" {
    var token_context: u8 = 0;
    for ([_]struct { arguments: []const u8, account: bool }{
        // Not the Run's credential: Control knows it from the Account.
        .{ .arguments = "{\"command\":\"echo account-token-only-control-knows\"}", .account = true },
        // A credential only an escape in the arguments hides.
        .{ .arguments = "{\"command\":\"echo fixture\\u002dsecret\"}", .account = false },
    }) |case| {
        const scenario = try ReviewScenario.initPermission(productControlConfiguration(), 2, .ui_wait, false, .manual, null, .{ .arguments_json = case.arguments });
        defer scenario.deinit();
        if (case.account) scenario.control.setAccountProjectionCredentials(.{ .context = &token_context, .visit_fn = ControlOnlyCredential.visit });
        defer if (case.account) scenario.control.clearAccountProjectionCredentials();
        const task = scenario.control.testTask(scenario.task_id).?;
        if (case.account) {
            try std.testing.expect(product_control.TestSupport.knowsCredentialText(&scenario.control, ControlOnlyCredential.value));
            for (task.durable.runs[0].?.redactionSecrets()) |secret| try std.testing.expect(!std.mem.eql(u8, secret, ControlOnlyCredential.value));
        }
        const run_id = task.runtime.active_run_id;
        const request_id = task.runtime.pending_ui_request_id;
        var output: [512 * 1024]u8 = undefined;
        const view = try scenario.control.writeViewFixture(&output, .{ .task_id = scenario.task_id });
        try std.testing.expect(std.mem.indexOf(u8, view, "\"availableChoices\":[\"deny_once\",\"allow_once\"]") != null);
        try std.testing.expect(std.mem.indexOf(u8, view, "\"onceOnly\":\"hidden_content\"") != null);
        try std.testing.expectError(error.InvalidUiResponse, scenario.control.respondUi(scenario.task_id, run_id, request_id, .{ .permission = .allow_session }));
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        // A remembered denial is no longer offered, and still accepted.
        try scenario.control.respondUi(scenario.task_id, run_id, request_id, .{ .permission = .deny_session });
    }
}

test "switching the approval mode away mid-review supersedes the review, and keeps a handover's audit" {
    // The switch ended the review after 2 s; the answer came 5 s later.
    const superseded = (try driveModeSwitchAudit(.reviewing)).review.?;
    try std.testing.expectEqualStrings("superseded", @tagName(superseded.outcome));
    try std.testing.expectEqual(@as(?u64, 2_000), superseded.duration_ms);
    try std.testing.expect(superseded.cause == null and superseded.usage == null);
    // A request already handed to a person keeps what the review said.
    const handed = (try driveModeSwitchAudit(.handed_concern)).review.?;
    try std.testing.expectEqualStrings("needs_user", @tagName(handed.outcome));
    try std.testing.expectEqualStrings("Needs the user's word.", handed.reasonText().?);
    try std.testing.expectEqual(@as(?u64, 2_000), handed.duration_ms);
    try std.testing.expectEqual(@as(u64, 1), handed.usage.?.input_tokens);
}

test "Task permission review rejects persistence failure before delivering and preserves manual authority" {
    for ([_]product_task.DurableCommit{ .failed, .outcome_unknown }) |failure| {
        var records: product_control.TestSupport.RunLog = .{ .only = .@"permission.review_finished" };
        var configuration = productControlConfiguration();
        configuration.log_sink = records.sink();
        const scenario = try ReviewScenario.initWithConfiguration(configuration);
        defer scenario.deinit();
        var preparation = try scenario.prepare();
        defer preparation.deinit();
        var commit = ReviewCommit{ .outcome = failure };
        try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSuggestion(.allow_once, "ok"), commit.effects(scenario)));
        try std.testing.expectEqual(1, records.count);
        try records.expect(0, .@"permission.review_finished", .@"error", .{ .outcome = "failed", .cause = "unavailable", .origin = "internal", .sub_reason = if (failure == .failed) @as([]const u8, "commit_failed") else "commit_outcome_unknown", .tool_namespace = "builtin" });
        const task = scenario.control.testTask(scenario.task_id).?;
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        try std.testing.expectEqual(preparation.identity.request_id, task.runtime.pending_ui_request_id);
        try std.testing.expect((try scenario.control.task_runtime.preparePermissionReview(scenario.task_id, scenario.text())) == null);
        try scenario.control.respondUi(scenario.task_id, preparation.identity.run_id, preparation.identity.request_id, .{ .permission = .deny_once });
        try std.testing.expectEqual(.user, task.durable.ui_history[0].?.answered_by.?);
    }
}

test "Task permission review preserves the first Host-accepted decision" {
    for ([_]bool{ false, true }) |automatic_first| {
        const scenario = try ReviewScenario.init();
        defer scenario.deinit();
        var preparation = try scenario.prepare();
        defer preparation.deinit();
        var commit = ReviewCommit{};
        if (automatic_first) {
            try std.testing.expect(scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSuggestion(.allow_once, "ok"), commit.effects(scenario)));
            if (scenario.control.respondUi(scenario.task_id, preparation.identity.run_id, preparation.identity.request_id, .{ .permission = .deny_once })) |_| {
                return error.TestUnexpectedResult;
            } else |err| {
                try std.testing.expect(err == error.NoPendingUiRequest or err == error.StaleUiResponse);
            }
        } else {
            try scenario.control.respondUi(scenario.task_id, preparation.identity.run_id, preparation.identity.request_id, .{ .permission = .deny_session });
            try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSuggestion(.allow_once, "late"), commit.effects(scenario)));
        }
        const task = scenario.control.testTask(scenario.task_id).?;
        try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
        try std.testing.expectEqual(if (automatic_first) @as(usize, 1) else 0, commit.calls);
        try std.testing.expectEqual(@as(@TypeOf(task.durable.ui_history[0].?.answered_by.?), if (automatic_first) .reviewer else .user), task.durable.ui_history[0].?.answered_by.?);
    }
}

/// Drains Agent events until the fixture Core has decoded `count` permission
/// answers, then settles Product once more.
fn waitPermissionAnswers(control: *product_control.Runtime, count: usize) !void {
    var wait = beginControlWait(control);
    while (true) : (try wait.next()) {
        try control.drainAgentEvents();
        fake_core.lock();
        const answered = fake_core.decoded_permission_answers;
        fake_core.unlock();
        if (answered >= count) return control.drainAgentEvents();
    }
}

test "a remembered answer stays with the Task: Core answers once and the next identical request needs no card" {
    // A remembered denial is what a card offered before it stopped doing so:
    // it still answers the next identical request.
    for ([_]product_control.PermissionChoice{ .allow_session, .deny_session }) |choice| {
        var records: product_control.TestSupport.RunLog = .{ .only = .@"permission.answered" };
        var configuration = productControlConfiguration();
        configuration.log_sink = records.sink();
        const scenario = try ReviewScenario.initApproval(configuration, 2, .ui_wait_repeated, false, .manual, "\"currentRunPhase\":\"waiting_ui\"");
        defer scenario.deinit();
        const task = scenario.control.testTask(scenario.task_id).?;
        const run_id = task.runtime.active_run_id;
        try scenario.control.respondUi(scenario.task_id, run_id, task.runtime.pending_ui_request_id, .{ .permission = choice });
        // Core only ever hears about the one call, so a rule update or mode
        // switch in Core cannot clear what the user chose.
        try waitPermissionAnswers(&scenario.control, 2);
        fake_core.lock();
        const last = fake_core.last_permission_choice;
        const session_answers = fake_core.session_choice_answers;
        fake_core.unlock();
        try std.testing.expectEqual(@as(usize, 0), session_answers);
        try std.testing.expectEqual(if (choice == .allow_session) fixture.sdk.protocol.PermissionChoice.allow_once else .deny_once, last.?);

        try std.testing.expectEqual(@as(usize, 1), task.durable.permission_grants.items.items.len);
        const grant = task.durable.permission_grants.items.items[0];
        try std.testing.expectEqual(if (choice == .allow_session) task_state.PermissionGrant.Effect.allow else .deny, grant.effect);
        try std.testing.expectEqual(task_state.PermissionGrant.Kind.exact_call, grant.kind);
        try std.testing.expectEqualStrings("Bash", grant.toolName());
        try std.testing.expectEqualStrings("3333333333333333333333333333333333333333333333333333333333333333", grant.key);
        try std.testing.expectEqual(@as(usize, 2), task.durable.ui_history_count);
        const remembered = task.durable.ui_history[0].?;
        try std.testing.expectEqual(.user, remembered.answered_by.?);
        try std.testing.expectEqual(grant.id, remembered.grant_id.?);
        const answered = task.durable.ui_history[1].?;
        try std.testing.expectEqual(.policy, answered.answered_by.?);
        try std.testing.expectEqual(grant.id, answered.grant_id.?);
        try std.testing.expectEqual(if (choice == .allow_session) task_state.UiRecordState.allowed_once else .denied, answered.state);
        // No card was raised for the second request.
        try std.testing.expectEqual(@as(u64, 0), task.runtime.pending_ui_request_id);
        try records.expect(1, .@"permission.answered", .info, .{ .answered_by = "policy", .choice = if (choice == .allow_session) @as([]const u8, "allow_once") else "deny_once", .tool_namespace = "builtin", .policy_basis = "grant", .grant_id = grant.id });
    }
}

test "a hard-to-undo request offers no remembered answer and no grant answers it" {
    const scenario = try ReviewScenario.initPermission(productControlConfiguration(), 2, .ui_wait, false, .manual, null, .{ .hard_to_undo = true });
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const run_id = task.runtime.active_run_id;
    const request_id = task.runtime.pending_ui_request_id;
    var output: [512 * 1024]u8 = undefined;
    const snapshot = try scenario.control.writeAggregateFixture(&output);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"availableChoices\":[\"deny_once\",\"allow_once\"]") != null);
    for ([_]product_control.PermissionChoice{ .allow_session, .deny_session }) |choice|
        try std.testing.expectError(error.InvalidUiResponse, scenario.control.respondUi(scenario.task_id, run_id, request_id, .{ .permission = choice }));
    try std.testing.expectEqual(@as(usize, 0), task.durable.permission_grants.items.items.len);
    try scenario.control.respondUi(scenario.task_id, run_id, request_id, .{ .permission = .allow_once });
    try std.testing.expectEqual(.user, task.durable.ui_history[0].?.answered_by.?);
}

test "a built-in write into MetaWork data is denied without a card; its automatic Workspaces stay open" {
    const data_root = if (@import("builtin").os.tag == .windows) "C:\\metawork-test-data" else "/metawork-test-data";
    for ([_]bool{ true, false }) |protected| {
        var configuration = productControlConfiguration();
        configuration.directories.product_data_root = data_root;
        configuration.directories.automatic_workspace_system_root = data_root ++ (if (@import("builtin").os.tag == .windows) "\\workspaces" else "/workspaces");
        const arguments = if (protected)
            "{\"file_path\":\"" ++ (if (@import("builtin").os.tag == .windows) "C:/METAWORK-TEST-DATA/./workbench/x.txt" else "/metawork-test-data/./workbench/x.txt") ++ "\",\"content\":\"x\"}"
        else
            "{\"file_path\":\"" ++ (if (@import("builtin").os.tag == .windows) "C:/metawork-test-data/workspaces/w/x.txt" else "/metawork-test-data/workspaces/w/x.txt") ++ "\",\"content\":\"x\"}";
        const scenario = try ReviewScenario.initPermission(configuration, 2, .ui_wait, false, .manual, "\"currentRunPhase\"", .{ .tool_name = "Write", .arguments_json = arguments });
        defer scenario.deinit();
        const task = scenario.control.testTask(scenario.task_id).?;
        if (protected) {
            try waitPermissionAnswers(&scenario.control, 1);
            fake_core.lock();
            const answered = fake_core.last_permission_choice;
            fake_core.unlock();
            try std.testing.expectEqual(fixture.sdk.protocol.PermissionChoice.deny_once, answered.?);
            const record = task.durable.ui_history[0].?;
            try std.testing.expectEqual(.policy, record.answered_by.?);
            try std.testing.expectEqual(task_state.UiRecordState.denied, record.state);
            try std.testing.expectEqual(@as(?u64, null), record.grant_id);
            try std.testing.expectEqual(@as(u64, 0), task.runtime.pending_ui_request_id);
        } else {
            try waitControlSnapshot(&scenario.control, "\"currentRunPhase\":\"waiting_ui\"");
            try std.testing.expect(task.runtime.pending_ui_request_id != 0);
            try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        }
    }
}

const test_home = if (@import("builtin").os.tag == .windows) "C:\\metawork-test-home" else "/metawork-test-home";
const test_ssh = test_home ++ (if (@import("builtin").os.tag == .windows) "\\.ssh" else "/.ssh");
const test_places = [_]product_control.SensitivePlace{.{ .id = .ssh, .path = test_ssh }};

fn configurationWithPlaces() product_control.Configuration {
    var configuration = productControlConfiguration();
    configuration.directories.sensitive_places = &test_places;
    return configuration;
}

fn lastPermissionAnswer() ?fixture.sdk.protocol.PermissionChoice {
    fake_core.lock();
    defer fake_core.unlock();
    return fake_core.last_permission_choice;
}

/// Read under the fixture Core's lock and asserted after it is released. An
/// assertion that fails while holding the lock leaves Core's thread blocked
/// on it, and the cleanup that waits for that thread never returns.
fn uiAnsweredCallbacks() usize {
    fake_core.lock();
    defer fake_core.unlock();
    return fake_core.ui_answered_callbacks;
}

test "a routine read is answered at adoption with no card and no record" {
    var records: product_control.TestSupport.RunLog = .{ .only = .@"permission.answered" };
    var configuration = configurationWithPlaces();
    configuration.log_sink = records.sink();
    const scenario = try ReviewScenario.initPermission(configuration, 2, .ui_wait, false, .manual, "\"currentRunPhase\"", .{ .tool_name = "Read", .arguments_json = "{\"file_path\":\"notes/plan.md\"}" });
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    try waitPermissionAnswers(&scenario.control, 1);
    try std.testing.expectEqual(fixture.sdk.protocol.PermissionChoice.allow_once, lastPermissionAnswer().?);
    try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
    try std.testing.expectEqual(@as(u64, 0), task.runtime.pending_ui_request_id);
    try std.testing.expectEqual(@as(u32, 0), task.durable.runs[0].?.permission_asks);
}

test "a sensitive read goes to a person with its place, and a remembered location answers the next read" {
    const arguments = "{\"file_path\":\"" ++ (if (@import("builtin").os.tag == .windows) "C:/METAWORK-TEST-HOME/.ssh/config" else "/metawork-test-home/.ssh/config") ++ "\"}";
    const scenario = try ReviewScenario.initPermission(configurationWithPlaces(), 2, .ui_wait_repeated, false, .manual, "\"currentRunPhase\":\"waiting_ui\"", .{ .tool_name = "Read", .arguments_json = arguments });
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const run_id = task.runtime.active_run_id;
    const request_id = task.runtime.pending_ui_request_id;
    try std.testing.expect(request_id != 0);
    var output: [512 * 1024]u8 = undefined;
    const snapshot = try scenario.control.writeAggregateFixture(&output);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"reason\":{\"kind\":\"sensitive_location\",\"place\":\"ssh\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"remember\":{\"kind\":\"sensitive_read\",\"place\":\"ssh\"") != null);
    // MetaWork offers its own scope; Core is answered once.
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"availableChoices\":[\"deny_once\",\"allow_once\",\"allow_session\"]") != null);
    try scenario.control.respondUi(scenario.task_id, run_id, request_id, .{ .permission = .allow_session });
    try waitPermissionAnswers(&scenario.control, 2);
    try std.testing.expectEqual(fixture.sdk.protocol.PermissionChoice.allow_once, lastPermissionAnswer().?);
    try std.testing.expectEqual(@as(usize, 1), task.durable.permission_grants.items.items.len);
    const grant = task.durable.permission_grants.items.items[0];
    try std.testing.expectEqual(task_state.PermissionGrant.Kind.sensitive_read, grant.kind);
    try std.testing.expectEqual(task_state.PermissionGrant.Place.ssh, grant.place.?);
    const answered = task.durable.ui_history[1].?;
    try std.testing.expectEqual(.policy, answered.answered_by.?);
    try std.testing.expectEqual(.grant, answered.policy_basis.?);
    try std.testing.expectEqual(grant.id, answered.grant_id.?);
}

test "a fetch of a host the user wrote is allowed and recorded; another host asks and can be remembered for the Task" {
    for ([_]bool{ true, false }) |written| {
        const arguments = if (written)
            "{\"url\":\"https://Docs.Example.com/guide?x=1\",\"prompt\":\"p\"}"
        else
            "{\"url\":\"https://other.example.org/x\",\"prompt\":\"p\"}";
        const scenario = try ReviewScenario.initPermission(configurationWithPlaces(), 2, if (written) .ui_wait else .ui_wait_repeated, false, .manual, "\"currentRunPhase\"", .{
            .tool_name = "WebFetch",
            .arguments_json = arguments,
            .input = "Summarize https://docs.example.com/guide, then compare.\n> quoted https://other.example.org/x",
        });
        defer scenario.deinit();
        const task = scenario.control.testTask(scenario.task_id).?;
        if (written) {
            try waitPermissionAnswers(&scenario.control, 1);
            try std.testing.expectEqual(fixture.sdk.protocol.PermissionChoice.allow_once, lastPermissionAnswer().?);
            const record = task.durable.ui_history[0].?;
            try std.testing.expectEqual(.policy, record.answered_by.?);
            try std.testing.expectEqual(.user_named_host, record.policy_basis.?);
            try std.testing.expectEqual(@as(?u64, null), record.grant_id);
            continue;
        }
        // A host only quoted from another message does not count.
        try waitControlSnapshot(&scenario.control, "\"currentRunPhase\":\"waiting_ui\"");
        var output: [512 * 1024]u8 = undefined;
        const snapshot = try scenario.control.writeAggregateFixture(&output);
        try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"remember\":{\"kind\":\"domain\",\"host\":\"other.example.org\"}") != null);
        try scenario.control.respondUi(scenario.task_id, task.runtime.active_run_id, task.runtime.pending_ui_request_id, .{ .permission = .allow_session });
        try waitPermissionAnswers(&scenario.control, 2);
        const grant = task.durable.permission_grants.items.items[0];
        try std.testing.expectEqual(task_state.PermissionGrant.Kind.domain, grant.kind);
        try std.testing.expectEqualStrings("other.example.org", grant.key);
        try std.testing.expectEqual(.grant, task.durable.ui_history[1].?.policy_basis.?);
    }
}

test "full access still asks for a sensitive read" {
    const read = "{\"file_path\":\"" ++ (if (@import("builtin").os.tag == .windows) "C:/metawork-test-home/.ssh/id_rsa" else "/metawork-test-home/.ssh/id_rsa") ++ "\"}";
    const sensitive = try ReviewScenario.initPermission(configurationWithPlaces(), 2, .ui_wait, false, .full_access, "\"currentRunPhase\":\"waiting_ui\"", .{ .tool_name = "Read", .arguments_json = read });
    defer sensitive.deinit();
    try std.testing.expect(sensitive.control.testTask(sensitive.task_id).?.runtime.pending_ui_request_id != 0);
}

test "full access allows a fetch of any host without a record" {
    const fetch = try ReviewScenario.initPermission(configurationWithPlaces(), 2, .ui_wait, false, .full_access, "\"currentRunPhase\"", .{ .tool_name = "WebFetch", .arguments_json = "{\"url\":\"https://unknown.example.net/\",\"prompt\":\"p\"}" });
    defer fetch.deinit();
    try waitPermissionAnswers(&fetch.control, 1);
    try std.testing.expectEqual(fixture.sdk.protocol.PermissionChoice.allow_once, lastPermissionAnswer().?);
    try std.testing.expectEqual(@as(usize, 0), fetch.control.testTask(fetch.task_id).?.durable.ui_history_count);
}

test "automatic review hands a sensitive read straight to a person without asking the reviewer" {
    const read = "{\"file_path\":\"" ++ (if (@import("builtin").os.tag == .windows) "C:/metawork-test-home/.ssh/id_rsa" else "/metawork-test-home/.ssh/id_rsa") ++ "\"}";
    const scenario = try ReviewScenario.initPermission(configurationWithPlaces(), 2, .ui_wait, false, .auto_review, "\"currentRunPhase\":\"waiting_ui\"", .{ .tool_name = "Read", .arguments_json = read });
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const review = &task.runtime.permission_review;
    try std.testing.expect(review.phase == .needs_user);
    try std.testing.expect(review.cause == .sensitive_location);
    try std.testing.expect((try scenario.control.task_runtime.preparePermissionReview(scenario.task_id, scenario.text())) == null);
}

test "a sensitive read adopted before the Task became reviewable is never sent to the reviewer" {
    const read = "{\"file_path\":\"" ++ (if (@import("builtin").os.tag == .windows) "C:/metawork-test-home/.ssh/id_rsa" else "/metawork-test-home/.ssh/id_rsa") ++ "\"}";
    // Adopted under manual approval: nothing settles it for the reviewer then.
    const scenario = try ReviewScenario.initPermission(configurationWithPlaces(), 2, .ui_wait, false, .manual, "\"currentRunPhase\":\"waiting_ui\"", .{ .tool_name = "Read", .arguments_json = read });
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    try std.testing.expect(task.runtime.permission_review.phase == .idle);
    // The Task becomes reviewable while the request waits.
    _ = try scenario.control.task_runtime.testSetPermissionReviewDelegation(scenario.task_id, true);
    try std.testing.expect((try scenario.control.task_runtime.preparePermissionReview(scenario.task_id, scenario.text())) == null);
    try std.testing.expect(task.runtime.permission_review.phase == .needs_user);
    try std.testing.expect(task.runtime.permission_review.cause == .sensitive_location);
}

test "Task permission review redelegation never reuses an earlier result" {
    const scenario = try ReviewScenario.init();
    defer scenario.deinit();
    var previous = try scenario.prepare();
    defer previous.deinit();
    _ = try scenario.control.task_runtime.testSetPermissionReviewDelegation(scenario.task_id, false);
    var current = try scenario.prepare();
    defer current.deinit();
    try std.testing.expect(current.identity.delegation_generation > previous.identity.delegation_generation);
    var commit = ReviewCommit{};
    try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(previous.identity, reviewSuggestion(.allow_once, "old"), commit.effects(scenario)));
    try std.testing.expect(scenario.control.task_runtime.acceptPermissionReview(current.identity, reviewSuggestion(.allow_once, "new"), commit.effects(scenario)));
    try std.testing.expectEqual(@as(usize, 1), commit.calls);
}

test "Task permission review rejects every mismatched identity field without disturbing the live review" {
    const scenario = try ReviewScenario.init();
    defer scenario.deinit();
    var preparation = try scenario.prepare();
    defer preparation.deinit();
    var commit = ReviewCommit{};
    inline for (std.meta.fields(product_task.PermissionReviewIdentity)) |field| {
        var stale = preparation.identity;
        @field(stale, field.name) += 1;
        try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(stale, reviewSuggestion(.allow_once, "stale"), commit.effects(scenario)));
    }
    try std.testing.expectEqual(@as(usize, 0), commit.calls);
    try std.testing.expect(scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSuggestion(.allow_once, "current"), commit.effects(scenario)));
}

test "Task permission review capacity rejection and invalid reasons leave a manual wait" {
    for ([_]?[]const u8{ null, "", " ", "bad\nreason", "\xff" }) |reason| {
        var records: product_control.TestSupport.RunLog = .{ .only = .@"permission.review_finished" };
        var configuration = productControlConfiguration();
        configuration.log_sink = records.sink();
        const scenario = try ReviewScenario.initWithConfiguration(configuration);
        defer scenario.deinit();
        var preparation = try scenario.prepare();
        defer preparation.deinit();
        var commit = ReviewCommit{};
        if (reason) |value| {
            try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSuggestion(.allow_once, value), commit.effects(scenario)));
            try records.expect(0, .@"permission.review_finished", .@"error", .{ .outcome = "failed", .cause = "unavailable", .origin = "internal", .sub_reason = "invalid_reason", .tool_namespace = "builtin" });
        } else {
            try std.testing.expect(scenario.control.task_runtime.finishPermissionReview(preparation.identity, .{}));
        }
        try std.testing.expect((try scenario.control.task_runtime.preparePermissionReview(scenario.task_id, scenario.text())) == null);
        try std.testing.expectEqual(@as(usize, 0), commit.calls);
        try scenario.control.respondUi(scenario.task_id, preparation.identity.run_id, preparation.identity.request_id, .{ .permission = .deny_once });
    }
}

test "Task permission review logs an expired SDK request once with its elapsed time" {
    var ms: u64 = 1000;
    var records: product_control.TestSupport.RunLog = .{ .only = .@"permission.review_finished" };
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    configuration.run_clock = .{ .context = &ms, .now_ms_fn = readOperationClock };
    const scenario = try ReviewScenario.initWithConfiguration(configuration);
    defer scenario.deinit();
    var prepared = try scenario.prepare();
    defer prepared.deinit();
    // The SDK request expires before Product receives the review result.
    const task = scenario.control.testTask(scenario.task_id).?;
    var access = try task.runtime.acquireAccess();
    defer access.deinit();
    try access.respondPermission(prepared.identity.run_id, prepared.identity.request_id, .deny_once);
    try std.testing.expect(access.pendingUiObservation() == null);
    ms += 37;
    var commit: ReviewCommit = .{};
    try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(prepared.identity, reviewSuggestion(.allow_once, "private-log-sentinel"), commit.effects(scenario)));
    try std.testing.expectEqual(0, commit.calls);
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"permission.review_finished", .@"error", .{ .task_id = scenario.task_id, .run_id = prepared.identity.run_id, .outcome = "failed", .cause = "unavailable", .origin = "internal", .sub_reason = "stale_request", .tool_namespace = "builtin", .duration_ms = 37 });
}

test "Task permission review prepared data survives cancellation deletion and shutdown" {
    for ([_]enum { cancel, delete, shutdown }{ .cancel, .delete, .shutdown }) |operation| {
        const scenario = try ReviewScenario.init();
        defer scenario.deinit();
        var preparation = try scenario.prepare();
        defer preparation.deinit();
        switch (operation) {
            .cancel => try scenario.control.cancel(scenario.task_id, preparation.identity.run_id),
            .delete => {
                try scenario.control.cancel(scenario.task_id, preparation.identity.run_id);
                try waitSetTaskArchived(&scenario.control, scenario.task_id);
                try scenario.control.deleteTask(scenario.task_id);
                try waitTaskDeleted(&scenario.control, scenario.task_id);
            },
            .shutdown => scenario.control.shutdownExecutor(),
        }
        try std.testing.expectEqualStrings("fixture-secret", preparation.execution.secret);
        try std.testing.expect(std.mem.indexOf(u8, preparation.input.user_intent, "bounded operation") != null);
        var commit = ReviewCommit{};
        try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSuggestion(.allow_once, "late"), commit.effects(scenario)));
        try std.testing.expectEqual(@as(usize, 0), commit.calls);
    }
}

const BindingCloseContext = struct {
    binding: *product_task.testing.SessionBinding,
    finished: std.atomic.Value(bool) = .init(false),

    fn run(self: *@This()) void {
        _ = self.binding.closeOutcome(.session_close);
        self.finished.store(true, .release);
    }
};

fn taskSessionOpenOptions() lifecycle.SessionOpenOptions {
    const workspace_root = if (std.fs.path.sep == '\\')
        "C:\\tmp\\metawork-task-session-gateway"
    else
        "/tmp/metawork-task-session-gateway";
    const temporary_root = if (std.fs.path.sep == '\\') "C:\\tmp" else "/tmp";
    return .{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = .{
            .target = .{
                .provider_id = "fixture-provider",
                .protocol = .anthropic_messages,
                .base_url = "",
                .model = "fixture-model",
            },
            .credential = "fixture-secret",
        },
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{
            .canonical_root = workspace_root,
            .trust = .{ .temporary = temporary_root },
        },
    };
}

test "Task Session Binding close waits for Access quiescence and returns its Runtime slot" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }

    var binding = try product_task.testing.SessionBinding.open(
        runtime.runtimePort(),
        taskSessionOpenOptions(),
    );
    var access = try binding.acquireAccess();
    var access_live = true;
    defer if (access_live) access.deinit();

    var context = BindingCloseContext{ .binding = &binding };
    const close_thread = try std.Thread.spawn(.{}, BindingCloseContext.run, .{&context});
    var close_thread_live = true;
    defer if (close_thread_live) {
        if (access_live) {
            access.deinit();
            access_live = false;
        }
        close_thread.join();
    };

    for (0..10_000) |_| {
        if (binding.acquireAccess()) |probe_value| {
            var probe = probe_value;
            probe.deinit();
            std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
            continue;
        } else |err| {
            try std.testing.expectEqual(error.SessionClosing, err);
            break;
        }
    } else return error.TestUnexpectedResult;
    try std.testing.expect(!context.finished.load(.acquire));

    access.deinit();
    access_live = false;
    close_thread.join();
    close_thread_live = false;
    try std.testing.expect(context.finished.load(.acquire));
    try std.testing.expectEqual(
        product_task.testing.SessionBindingState.closed,
        binding.state(),
    );
    try binding.releaseClosed();

    var replacement = try product_task.testing.SessionBinding.open(
        runtime.runtimePort(),
        taskSessionOpenOptions(),
    );
    switch (replacement.closeOutcome(.session_close)) {
        .closed => {},
        .failure => return error.TestUnexpectedResult,
    }
    try replacement.releaseClosed();
}

test "Task Session Binding is terminal after Runtime shutdown relinquish" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    var shutdown_complete = false;
    defer {
        if (!shutdown_complete) shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }

    var binding = try product_task.testing.SessionBinding.open(
        runtime.runtimePort(),
        taskSessionOpenOptions(),
    );
    try shutdownTestComposition(runtime);
    shutdown_complete = true;
    binding.relinquishAfterRuntimeShutdown();

    try std.testing.expectEqual(
        product_task.testing.SessionBindingState.relinquished,
        binding.state(),
    );
    try std.testing.expectEqual(@as(u64, 0), binding.routeId());
    try std.testing.expectError(error.RuntimeShuttingDown, binding.acquireAccess());
}

const TaskPersistenceProbe = struct {
    fixture_restore: ?[]const u8 = null,
    result: product_task.history.Commit = .committed,
    store_on_outcome_unknown: bool = false,
    /// Readbacks that reached the store, from any thread.
    readbacks: std.atomic.Value(usize) = .init(0),
    storage: ?[]u8 = null,
    len: usize = 0,
    commits: usize = 0,
    main_thread: ?std.Thread.Id = null,
    main_commits: usize = 0,

    fn resolve(context: ?*anyopaque, token: product_task.history.CommitToken) product_task.history.Commit {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        _ = self.readbacks.fetchAdd(1, .acq_rel);
        if (!std.mem.eql(u8, &token, &(@as(product_task.history.CommitToken, @splat(23))))) return .outcome_unknown;
        if (self.result == .outcome_unknown) return .outcome_unknown;
        return if (self.store_on_outcome_unknown) .committed else .failed;
    }

    fn commit(context: ?*anyopaque, input: *product_task.history.Candidate) product_task.history.Commit {
        input.token = @splat(23);
        const bytes = product_task.history.encodeAlloc(std.testing.allocator, input.value, input.preserved, product_control.persistenceLimits(.{}, 16)) catch return .failed;
        defer std.testing.allocator.free(bytes);
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.commits += 1;
        if (self.main_thread) |thread| if (std.Thread.getCurrentId() == thread) {
            self.main_commits += 1;
        };
        if (self.result == .committed or
            (self.result == .outcome_unknown and self.store_on_outcome_unknown)) if (self.storage) |storage|
        {
            if (bytes.len > storage.len) return .failed;
            @memcpy(storage[0..bytes.len], bytes);
            self.len = bytes.len;
        };
        return self.result;
    }

    fn capability(self: *@This()) product_task.history.Capability {
        return .{
            .context = self,
            .enabled = true,
            .commit_fn = commit,
            .confirmed_commit_fn = commit,
            .resolve_commit_fn = resolve,
            .recover_fn = commit,
        };
    }

    fn restoreFixture(context: ?*anyopaque) anyerror!?product_task.history.RecoveredState {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        const bytes = self.fixture_restore orelse return null;
        return try product_task.history.decodeRecovering(std.testing.allocator, bytes, product_control.persistenceLimits(.{}, 16));
    }
    fn capabilityRestored(
        self: *@This(),
        restored_bytes: []const u8,
    ) product_task.history.Capability {
        var result = self.capability();
        self.fixture_restore = restored_bytes;
        result.restore_fn = restoreFixture;
        return result;
    }
};

/// Captures each actual writer call, including the candidate before lifecycle
/// reconciliation. A later successful save cannot hide an earlier rejection.
const CoverageCommitProbe = struct {
    const Observation = struct {
        phase: []const u8,
        coverage: task_state.ConversationCoverage,
        healthy: bool,
        bytes_match: bool,
    };
    control: ?*product_control.Runtime = null,
    task_id: u64 = 0,
    record_id: u64 = 0,
    compact: bool = false,
    observations: [16]Observation = undefined,
    count: usize = 0,

    fn capability(self: *@This()) product_task.history.Capability {
        return .{ .context = self, .enabled = true, .commit_fn = commit };
    }

    fn watch(self: *@This(), control: *product_control.Runtime, task_id: u64, record_id: u64, compact: bool) void {
        self.control = control;
        self.task_id = task_id;
        self.record_id = record_id;
        self.compact = compact;
        self.count = 0;
    }

    fn commit(context: ?*anyopaque, input: *product_task.history.Candidate) product_task.history.Commit {
        input.token = @splat(23);
        const bytes = product_task.history.encodeAlloc(std.testing.allocator, input.value, input.preserved, product_control.persistenceLimits(.{}, 16)) catch return .failed;
        defer std.testing.allocator.free(bytes);
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (self.record_id == 0) return .committed;
        if (self.count == self.observations.len) return .failed;
        const control = self.control.?;
        const task = control.testTask(self.task_id).?;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const projected = product_task.history.projectTask(arena.allocator(), task, null) catch return .failed;
        const json = std.json.Stringify.valueAlloc(arena.allocator(), projected, .{}) catch return .failed;
        const phase, const coverage = if (self.compact) facts: {
            const compact = task_state.findCompact(task.durable.compacts, self.record_id).?;
            break :facts .{ @tagName(task_state.compactProjectionFacts(compact).phase), compact.coverage };
        } else facts: {
            const run = task_state.findRun(task.durable.runs, self.record_id).?;
            break :facts .{ @tagName(task_state.runPhase(run)), run.coverage };
        };
        self.observations[self.count] = .{
            .phase = phase,
            .coverage = coverage,
            .healthy = control.history_writer.health == .ready,
            .bytes_match = std.mem.indexOf(u8, bytes, json) != null and
                std.mem.indexOf(u8, bytes, "exclude_on_product_terminal") == null,
        };
        self.count += 1;
        return .committed;
    }

    fn expect(self: *const @This(), index: usize, phase: []const u8, coverage: task_state.ConversationCoverage) !void {
        try std.testing.expect(index < self.count);
        const observation = self.observations[index];
        try std.testing.expectEqualStrings(phase, observation.phase);
        try std.testing.expectEqual(coverage, observation.coverage);
        for (self.observations[0..self.count]) |value| {
            try std.testing.expect(value.healthy);
            try std.testing.expect(value.bytes_match);
        }
    }
};

/// Uses the existing Product worker notifier after publication, rather than a
/// Core return or automatic-title Completion as a terminal barrier.
const TerminalPublicationGate = struct {
    target: union(enum) { none, run: *task_state.RunRecord, compact: *task_state.CompactRecord } = .none,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    entered: fixture.Reached = .{},
    released: bool = false,

    fn wake(context: ?*anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        const published = switch (self.target) {
            .none => false,
            .run => |run| run.terminal_publication.load(.acquire) == .published,
            .compact => |compact| compact.terminal_publication.load(.acquire) == .published,
        };
        // Compact also notifies before execution; that wake must pass through.
        if (!published or self.entered.isMarked()) return true;
        self.entered.mark();
        while (!self.released) self.condition.waitUncancelable(std.testing.io, &self.mutex);
        return true;
    }

    fn arm(self: *@This(), target: @FieldType(@This(), "target")) void {
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        self.target = target;
    }

    fn wait(self: *@This()) !void {
        try self.entered.wait();
    }

    fn release(self: *@This()) void {
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        self.target = .none;
        self.released = true;
        self.condition.broadcast(std.testing.io);
    }
};

// Observe both effect boundaries: a null projection alone cannot prove that
// an unauthorized root was never inspected or handed to AgentCore.
const WorkspaceSkillQueryProbe = struct {
    catalog: product_skill.ports.Catalog = undefined,
    root_checks: std.atomic.Value(usize) = .init(0),
    queries: std.atomic.Value(usize) = .init(0),
    /// A Workspace query reached this probe.
    queried: fixture.Reached = .{},
    hold_queries: std.atomic.Value(bool) = .init(false),

    fn attach(self: *@This(), control: *product_control.Runtime) void {
        self.catalog = control.skill.ports.catalog;
        control.skill.ports.catalog = .{ .context = self, .query_fn = query, .release_fn = release };
        control.skill.ports.source_roots = .{ .context = self, .discover_fn = discover };
    }

    fn discover(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, home: []const u8, workspace: ?[]const u8) anyerror!product_skill.sources.Discovery {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (workspace != null) _ = self.root_checks.fetchAdd(1, .release);
        return product_skill.sources.discover(io, allocator, home, workspace);
    }

    fn query(context: *anyopaque, input: lifecycle.CatalogQuery) anyerror!lifecycle.CatalogAcquisition {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (input.target == .workspace) {
            _ = self.queries.fetchAdd(1, .release);
            self.queried.mark();
            while (self.hold_queries.load(.acquire))
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return self.catalog.query(input);
    }

    fn release(context: *anyopaque, lease: *lifecycle.CatalogLease) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.catalog.release(lease);
    }

    fn expectQueries(self: *const @This(), count: usize) !void {
        try std.testing.expectEqual(count, self.root_checks.load(.acquire));
        try std.testing.expectEqual(count, self.queries.load(.acquire));
    }
};

fn chooseWorkspaceSkills(control: *product_control.Runtime, id: u64) !void {
    _ = (try control.selectSkillScope(.composer, .{ .project = .{ .workspace_id = id, .workspace_epoch = try control.workspaceEpoch(id) } })).?.available;
}

fn settleWorkspaceSkillQueries(control: *product_control.Runtime, id: u64) !void {
    var wait = beginControlWait(control);
    while (true) : (try wait.next()) {
        control.syncLifecycle();
        const discovery = control.skill.workspaceSourceDiscovery(id, try control.workspaceEpoch(id));
        if (!control.skill.hasWorkspaceJob(id) and control.skill.personal_job == null and
            (discovery == null or !discovery.?.checking)) return;
    }
}

fn waitInitialTaskCatalog(control: *product_control.Runtime, task_id: u64) !void {
    var wait = beginControlWait(control);
    while (true) : (try wait.next()) {
        try control.drainAgentEvents();
        if ((try control.taskCatalog(task_id)).availability != .loading) return;
    }
}

fn expectWorkspaceSkillProjection(control: *product_control.Runtime, id: u64, present: bool) !void {
    var storage: [256 * 1024]u8 = undefined;
    const bytes = try control.writeAggregateFixture(&storage);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    for (parsed.value.object.get("workspaces").?.array.items) |workspace| {
        if (try std.fmt.parseInt(u64, workspace.object.get("id").?.string, 10) != id) continue;
        try std.testing.expect(!workspace.object.contains("skillSourceDiscovery"));
        try std.testing.expect(!workspace.object.contains("skillCatalog"));
        const automatic = std.mem.eql(u8, "automatic", workspace.object.get("kind").?.string);
        const scope: product_control.Runtime.SkillReadScope = .{ .project = .{ .workspace_id = id, .workspace_epoch = try control.workspaceEpoch(id) } };
        if (present) {
            var scoped_storage: [128 * 1024]u8 = undefined;
            const result = try control.readSkillScope(.management, scope, &scoped_storage);
            var scoped = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, result, .{});
            defer scoped.deinit();
            try std.testing.expect(scoped.value.object.get("sourceDiscovery").? != .null);
        } else {
            try std.testing.expect((try control.selectSkillScope(.management, scope)).? == .unavailable);
        }
        if (automatic) {
            try std.testing.expect(!present);
            try std.testing.expectEqualStrings("0", workspace.object.get("recentOrder").?.string);
            try std.testing.expectEqualStrings("available", workspace.object.get("authorization").?.string);
            try std.testing.expect(workspace.object.get("lastRemovalFailure").? == .null);
        }
        return;
    }
    return error.TestUnexpectedResult;
}

test "Saved Workspace selection restores usable Manual roots without a picker" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);

    const history = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
    defer std.testing.allocator.free(history);
    var persistence: TaskPersistenceProbe = .{ .storage = history };
    const input: product_control.TaskCreateInput = .{ .workspace_root = home, .trust = .explicitly_trusted };
    const limits: product_control.Limits = .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1, .max_runs_per_task = 1 };
    var workspace_id: u64 = undefined;
    {
        var original = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, .{
            .change_notifier = default_change_notifier,
            .directories = .{ .canonical_user_home = home },
            .task_persistence = persistence.capability(),
        });
        defer original.deinit();
        try installControlExecution(&original);
        workspace_id = try original.openWorkspace(input);
    }
    const restored_bytes = try std.testing.allocator.dupe(u8, history[0..persistence.len]);
    defer std.testing.allocator.free(restored_bytes);

    var probe: WorkspaceSkillQueryProbe = .{};
    var restored = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, .{
        .change_notifier = default_change_notifier,
        .directories = .{ .canonical_user_home = home },
        .task_persistence = persistence.capabilityRestored(restored_bytes),
    });
    defer restored.deinit();
    probe.attach(&restored);
    try installControlExecution(&restored);
    const authority = try restored.workspace.taskCreateAuthority(workspace_id, try restored.workspaceEpoch(workspace_id), false);
    try std.testing.expectEqualStrings(home, authority.canonical_root);
    try settleWorkspaceSkillQueries(&restored, workspace_id);
    try probe.expectQueries(0);
    try std.testing.expectEqual(@as(usize, 0), fake_core.catalog_queries);
    try chooseWorkspaceSkills(&restored, workspace_id);
    try settleWorkspaceSkillQueries(&restored, workspace_id);
    try std.testing.expect(probe.root_checks.load(.acquire) > 0);
    try std.testing.expect(probe.queries.load(.acquire) > 0);
    try expectWorkspaceSkillProjection(&restored, workspace_id, true);
    const task_id = try restored.createTaskInWorkspace(workspace_id, authority.epoch, try product_control.TestSupport.fixtureModelSelection(&restored), null, null, .{ .interactive = .manual });
    try std.testing.expectEqual(workspace_id, try restored.taskWorkspaceId(task_id));
}

test "Saved Workspace selection rejects missing and non-directory roots after restart" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "saved", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, "saved", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const history = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
    defer std.testing.allocator.free(history);
    var persistence: TaskPersistenceProbe = .{ .storage = history };
    const limits: product_control.Limits = .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 };
    var workspace_id: u64 = undefined;
    {
        var original = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, .{ .change_notifier = default_change_notifier, .task_persistence = persistence.capability() });
        defer original.deinit();
        workspace_id = try original.openWorkspace(.{ .workspace_root = root, .trust = .explicitly_trusted });
    }
    const saved = try std.testing.allocator.dupe(u8, history[0..persistence.len]);
    defer std.testing.allocator.free(saved);
    try tmp.dir.deleteDir(std.testing.io, "saved");
    for ([_]bool{ false, true }) |as_file| {
        if (as_file) {
            var file = try tmp.dir.createFile(std.testing.io, "saved", .{});
            file.close(std.testing.io);
        }
        var restored = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, .{ .change_notifier = default_change_notifier, .task_persistence = persistence.capabilityRestored(saved) });
        defer restored.deinit();
        try std.testing.expectError(error.WorkspaceUnavailable, restored.workspace.taskCreateAuthority(workspace_id, try restored.workspaceEpoch(workspace_id), false));
        try expectWorkspaceSkillProjection(&restored, workspace_id, false);
    }
}

test "Automatic catalog refresh uses personal discovery before and after restart" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);

    const history = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
    defer std.testing.allocator.free(history);
    var persistence: TaskPersistenceProbe = .{ .storage = history };
    var restored_bytes: ?[]u8 = null;
    defer if (restored_bytes) |bytes| std.testing.allocator.free(bytes);
    var task_id: u64 = undefined;
    for ([_]bool{ false, true }) |restore_workspace| {
        var automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, home);
        defer automatic_root.deinit();

        var enablement_store = try product_skill.enablement.FileStore.init(std.testing.io, home);
        defer enablement_store.deinit();
        var probe: WorkspaceSkillQueryProbe = .{};
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        }, .{
            .change_notifier = default_change_notifier,
            .directories = .{ .canonical_user_home = home, .testing_automatic_workspace_root = if (restore_workspace) null else &automatic_root },
            .task_persistence = if (restore_workspace) persistence.capabilityRestored(restored_bytes.?) else persistence.capability(),
            .skill_enablement = .{ .file_store = &enablement_store },
        });
        defer control.deinit();
        probe.attach(&control);
        defer probe.hold_queries.store(false, .release);
        if (!restore_workspace) probe.hold_queries.store(true, .release);
        try installControlExecution(&control);
        if (!restore_workspace) {
            task_id = try control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
            try probe.queried.wait();
            try std.testing.expect(probe.queries.load(.acquire) > 0);
            try std.testing.expectEqual(product_control.CatalogAvailability.loading, (try control.taskCatalog(task_id)).availability);
            try std.testing.expectError(error.CatalogLoading, control.runTask(task_id, .{ .text = "wait before first Run" }));
            probe.hold_queries.store(false, .release);
            try waitInitialTaskCatalog(&control, task_id);
            restored_bytes = try std.testing.allocator.dupe(u8, history[0..persistence.len]);
        }
        const workspace_id = try control.taskWorkspaceId(task_id);
        try expectWorkspaceSkillProjection(&control, workspace_id, false);
        try settleWorkspaceSkillQueries(&control, workspace_id);
        try expectWorkspaceSkillProjection(&control, workspace_id, false);
        try std.testing.expectEqual(@as(usize, 0), probe.root_checks.load(.acquire));
        if (restore_workspace) {
            try std.testing.expectEqual(@as(usize, 0), probe.queries.load(.acquire));
        } else {
            try std.testing.expect(probe.queries.load(.acquire) > 0);
            try control.refreshTaskCatalog(task_id, try control.taskBindingEpoch(task_id));
            const pinned = try control.taskCatalog(task_id);
            try std.testing.expect(pinned.availability == .ready or pinned.availability == .degraded);
            // The fixture winner is workspace-local data and must not be granted.
            try std.testing.expectEqual(@as(usize, 1), pinned.skills.len);
            try std.testing.expect(!pinned.skills[0].enabled);
        }
        const epoch = try control.workspaceEpoch(workspace_id);
        try control.refreshWorkspaceCatalog(workspace_id, epoch);
        try chooseWorkspaceSkills(&control, workspace_id);
        try settleWorkspaceSkillQueries(&control, workspace_id);
        try expectReadyComposerSkills(&control, .{ .project = .{ .workspace_id = workspace_id, .workspace_epoch = epoch } });
        try std.testing.expectEqual(@as(usize, 0), probe.root_checks.load(.acquire));
        if (restore_workspace) {
            try control.setTaskArchived(task_id, true);
            // Hold deletion at its catalog-worker barrier so both commands address
            // the still-registered Workspace and cannot pass by mere absence.
            probe.hold_queries.store(true, .release);
            try control.refreshWorkspaceCatalog(workspace_id, epoch);
            const subscribed = try composerSkillVersion(&control);
            try control.deleteTask(task_id);
            try std.testing.expectEqual(workspace_id, try control.taskWorkspaceId(task_id));
            try std.testing.expect(try composerSkillVersion(&control) != subscribed);
            const scope: product_control.Runtime.SkillReadScope = .{ .project = .{ .workspace_id = workspace_id, .workspace_epoch = epoch } };
            var out: [1024]u8 = undefined;
            try std.testing.expectEqualStrings("{\"available\":false,\"catalog\":null,\"sourceDiscovery\":null,\"management\":null}", try control.readSkillScope(.composer, scope, &out));
            try std.testing.expectError(error.WorkspaceUnavailable, control.refreshWorkspaceCatalog(workspace_id, epoch));
            try std.testing.expectEqual(.unavailable, (try control.workspaceCatalog(workspace_id)).availability);
        }
    }
}

// What an Automatic Task's first Skill catalog comes to, by what Product
// Control has for it: no user home, the Workspace query still running, and
// the query done. Pinned before PR 6 (S12) makes the first catalog a unit
// of Task's protocol.
test "Product ownership: what an Automatic Task's first catalog comes to (S12 table)" {
    const Row = struct { home: bool, hold: bool, first: product_control.CatalogAvailability, settled: product_control.CatalogAvailability };
    const rows = [_]Row{
        .{ .home = false, .hold = false, .first = .unavailable, .settled = .unavailable },
        .{ .home = true, .hold = true, .first = .loading, .settled = .ready },
        .{ .home = true, .hold = false, .first = .loading, .settled = .ready },
    };
    for (rows) |row| {
        errdefer std.debug.print("first catalog row home={} hold={}\n", .{ row.home, row.hold });
        fake_core.reset();
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, home);
        defer automatic_root.deinit();
        var enablement_store = try product_skill.enablement.FileStore.init(std.testing.io, home);
        defer enablement_store.deinit();
        var probe: WorkspaceSkillQueryProbe = .{};
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        }, .{
            .change_notifier = default_change_notifier,
            .directories = .{ .canonical_user_home = if (row.home) home else null, .testing_automatic_workspace_root = &automatic_root },
            .skill_enablement = .{ .file_store = &enablement_store },
        });
        defer control.deinit();
        probe.attach(&control);
        defer probe.hold_queries.store(false, .release);
        probe.hold_queries.store(row.hold, .release);
        try installControlExecution(&control);
        const task_id = try control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
        if (row.hold) try probe.queried.wait();
        const first = (try control.taskCatalog(task_id)).availability;
        if (row.first == .loading) {
            try std.testing.expect(first == .loading or first == row.settled);
        } else try std.testing.expectEqual(row.first, first);
        if (first == .loading) try std.testing.expectError(error.CatalogLoading, control.runTask(task_id, .{ .text = "wait for the first catalog" }));
        probe.hold_queries.store(false, .release);
        try waitInitialTaskCatalog(&control, task_id);
        const settled = (try control.taskCatalog(task_id)).availability;
        if (row.settled == .ready) {
            try std.testing.expect(settled == .ready or settled == .degraded);
        } else try std.testing.expectEqual(row.settled, settled);
    }
}

test "Automatic deletion retains Workspace authority until the catalog worker drains" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, home);
    defer automatic_root.deinit();
    var enablement_store = try product_skill.enablement.FileStore.init(std.testing.io, home);
    defer enablement_store.deinit();
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 1,
    }, .{
        .change_notifier = default_change_notifier,
        .directories = .{ .canonical_user_home = home, .testing_automatic_workspace_root = &automatic_root },
        .skill_enablement = .{ .file_store = &enablement_store },
    });
    defer control.deinit();
    var probe: WorkspaceSkillQueryProbe = .{};
    probe.attach(&control);
    probe.hold_queries.store(true, .release);
    defer probe.hold_queries.store(false, .release);
    try installControlExecution(&control);
    const id = try control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = .full_access });
    try probe.queried.wait();
    try std.testing.expect(probe.queries.load(.acquire) > 0);
    const workspace_id = try control.taskWorkspaceId(id);
    const root = try std.testing.allocator.dupe(u8, control.workspace.facts(workspace_id).?.canonical_root);
    defer std.testing.allocator.free(root);
    try control.setTaskArchived(id, true);
    try control.deleteTask(id);
    try std.testing.expectEqual(workspace_id, try control.taskWorkspaceId(id));
    var retained = try std.Io.Dir.openDirAbsolute(std.testing.io, root, .{});
    retained.close(std.testing.io);
    probe.hold_queries.store(false, .release);
    var drained = beginControlWait(&control);
    while (true) : (try drained.next()) {
        control.syncLifecycle();
        if (control.task_runtime.taskWorkspaceId(id) == null) break;
    }
    try std.testing.expect(control.task_runtime.taskWorkspaceId(id) == null);
    try std.testing.expect(!control.skill.hasWorkspaceJob(workspace_id));
    try std.testing.expect(control.workspace.facts(workspace_id) == null);
    // Product deletion retires records; the actual Automatic work directory is retained.
    var preserved = try std.Io.Dir.openDirAbsolute(std.testing.io, root, .{});
    preserved.close(std.testing.io);
}

test "Skill source authorization returns after close failures and checkpoint interleaving" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);

    for ([_]bool{ true, false }) |immediate_failure| {
        var checkpoint_store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
        defer checkpoint_store.deinit();
        var persistence: TaskPersistenceProbe = .{};
        var probe: WorkspaceSkillQueryProbe = .{};
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        }, .{
            .change_notifier = default_change_notifier,
            .directories = .{ .canonical_user_home = home },
            .task_persistence = persistence.capability(),
            .checkpoint_store = .{ .file_store = &checkpoint_store },
        });
        defer {
            fake_core.releaseCheckpointExport();
            control.deinit();
        }
        probe.attach(&control);
        try installControlExecution(&control);
        const workspace_id = try control.openWorkspace(.{ .workspace_root = home, .trust = .explicitly_trusted });
        try chooseWorkspaceSkills(&control, workspace_id);
        try settleWorkspaceSkillQueries(&control, workspace_id);
        try probe.expectQueries(1);
        const epoch = try control.workspaceEpoch(workspace_id);
        const task_id = try control.createTaskInWorkspace(workspace_id, epoch, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
        if (immediate_failure) {
            // Close admission succeeds, but Session close must not start until
            // the exporting checkpoint has settled and released its lease.
            fake_core.controlNextCheckpointExport();
            _ = try runPreparedTask(&control, task_id, .{ .text = "hold checkpoint during removal" });
            fake_core.waitCheckpointExportEntered();
            try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
            fake_core.failNextSessionDestroy();
            try control.removeWorkspaceAtEpoch(workspace_id, epoch);
            fake_core.releaseCheckpointExport();
        } else {
            fake_core.failNextSessionDestroy();
            try control.removeWorkspaceAtEpoch(workspace_id, epoch);
        }
        try waitControlSnapshot(&control, "\"lastRemovalFailure\":\"task_close_failed\"");
        if (immediate_failure) try std.testing.expectEqual(
            product_task.testing.state_module.ConversationCoverage.covered,
            control.testTaskSlots()[0].?.durable.runs[0].?.coverage,
        );
        try chooseWorkspaceSkills(&control, workspace_id);
        try settleWorkspaceSkillQueries(&control, workspace_id);
        try probe.expectQueries(if (immediate_failure) 3 else 2);
        try expectWorkspaceSkillProjection(&control, workspace_id, true);
        // The restored grant remains usable, rather than only displaying ready.
        try control.refreshWorkspaceCatalog(workspace_id, try control.workspaceEpoch(workspace_id));
        try settleWorkspaceSkillQueries(&control, workspace_id);
        try probe.expectQueries(if (immediate_failure) 4 else 3);
    }
}

fn expectFakeSessionModel(index: usize, expected: []const u8) !void {
    const session = &fake_core.sessions[index];
    session.lock();
    defer session.unlock();
    try std.testing.expectEqualStrings(expected, session.model[0..session.model_len]);
}

fn installTwoModelCatalog(control: *product_control.Runtime) void {
    const models = [_]models_contract.ModelView{
        .{ .id = "fixture-model", .display_name = "Fixture model", .metadata = .{ .capabilities = .{ .image_input = false } } },
        .{ .id = "fixture-model-2", .display_name = "Fixture model 2" },
    };
    product_control.TestSupport.replaceMetaskCatalog(
        control,
        &models,
        "fixture-model",
    ) catch unreachable;
}

fn taskModelSelectionInput(
    control: *product_control.Runtime,
    expected_revision: u64,
    target_model: []const u8,
) product_control.TaskModelSelectionInput {
    const models = control.modelsView();
    return .{
        .expected_selection_revision = expected_revision,
        .target = .{
            .source_id = models_contract.metask_source_id,
            .model_id = target_model,
        },
        .expected_source_generation = models.providers[0].source_generation,
        .expected_catalog_generation = models.providers[0].catalog_generation,
    };
}

fn newTaskModelSelectionInput(
    control: *product_control.Runtime,
    target_model: []const u8,
) product_control.NewTaskModelSelectionInput {
    const models = control.modelsView();
    return .{
        .target = .{
            .source_id = models_contract.metask_source_id,
            .model_id = target_model,
        },
        .expected_source_generation = models.providers[0].source_generation,
        .expected_catalog_generation = models.providers[0].catalog_generation,
    };
}

test "new Task model selection binds only the created Task and rejects stale authority" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        },
        productControlConfiguration(),
    );
    defer control.deinit();
    try installControlExecution(&control);
    installTwoModelCatalog(&control);
    const workspace_id = try control.openWorkspace(productControlTaskInput());
    const workspace_epoch = try control.workspaceEpoch(workspace_id);
    var stale = newTaskModelSelectionInput(&control, "fixture-model-2");
    stale.expected_catalog_generation += 1;
    try std.testing.expectError(
        error.ModelSelectionChanged,
        control.createTaskInWorkspace(workspace_id, workspace_epoch, stale, null, null, .{ .interactive = null }),
    );
    var stale_source = newTaskModelSelectionInput(&control, "fixture-model-2");
    stale_source.expected_source_generation += 1;
    try std.testing.expectError(
        error.ModelSelectionChanged,
        control.createTaskInWorkspace(workspace_id, workspace_epoch, stale_source, null, null, .{ .interactive = null }),
    );
    try std.testing.expectError(
        error.ModelSelectionChanged,
        control.createTaskInWorkspace(workspace_id, workspace_epoch, newTaskModelSelectionInput(&control, "missing-model"), null, null, .{ .interactive = null }),
    );

    const task_id = try control.createTaskInWorkspace(workspace_id, workspace_epoch, newTaskModelSelectionInput(&control, "fixture-model-2"), null, null, .{ .interactive = null });
    const identity = try control.taskExecutionIdentity(task_id);
    try std.testing.expectEqualStrings("fixture-model-2", identity.model);
    const intent = control.testTaskConst(task_id).?.durable.model_intent.?;
    try std.testing.expectEqualStrings("metask", intent.source_id);
    try std.testing.expectEqualStrings("fixture-model-2", intent.model_id);
    try std.testing.expectEqual(@as(u64, 1), intent.revision);
    try expectFakeSessionModel(0, "fixture-model-2");
    try std.testing.expectEqualStrings(
        "fixture-model",
        control.modelsView().default_selection.?.model_id,
    );
    const run_id = try runPreparedTask(&control, task_id, .{ .text = "Use the model selected before the first send" });
    try waitControlSnapshot(&control, "\"phase\":\"completed\"");
    const task = control.testTaskConst(task_id).?;
    try std.testing.expectEqual(run_id, task.durable.runs[0].?.id);
    try std.testing.expectEqualStrings("fixture-model-2", task.durable.runs[0].?.execution_model);
    try std.testing.expectEqual(intent.revision, task.runtime.executionConst().?.model_intent_revision);
}

test "new Task model selection is independent of default execution admission" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_tasks = 1,
        .max_runs_per_task = 1,
    }, productControlConfiguration());
    defer control.deinit();
    try installControlExecution(&control);
    installTwoModelCatalog(&control);
    const workspace_id = try control.openWorkspace(productControlTaskInput());
    const epoch = try control.workspaceEpoch(workspace_id);
    const selection = newTaskModelSelectionInput(&control, "fixture-model-2");
    product_control.TestSupport.clearModelPreference(&control);
    try std.testing.expect(control.newTaskAdmissionView().available);
    const task_id = try control.createTaskInWorkspace(workspace_id, epoch, selection, null, null, .{ .interactive = null });
    const identity = try control.taskExecutionIdentity(task_id);
    try std.testing.expectEqualStrings("fixture-model-2", identity.model);
    try std.testing.expect(identity.generation != 0);
    try expectFakeSessionModel(0, "fixture-model-2");
    try std.testing.expect(control.modelsView().default_selection == null);
    try std.testing.expectEqual(models_contract.ModelsError.none, control.modelsView().error_code);
    const execution = control.testTaskConst(task_id).?.runtime.executionConst().?;
    try std.testing.expectEqual(models_contract.Protocol.anthropic_messages, execution.protocol);
    try std.testing.expectEqualStrings(models_contract.metask_anthropic_messages_url, execution.base_url);
    const intent = control.testTaskConst(task_id).?.durable.model_intent.?;
    try std.testing.expectEqualStrings("metask", intent.source_id);
    try std.testing.expectEqualStrings("fixture-model-2", intent.model_id);
}

const TaskModelsVault = struct {
    const slot = "custom-provider-" ++ "0" ** 32;
    secret: [models_contract.Limits.credential_bytes]u8 = undefined,
    len: usize = 0,
    fn generate(_: *anyopaque, output: *[fixture.models_ports.credential_slot_bytes]u8) anyerror!void {
        @memcpy(output, slot);
    }
    fn store(ctx: *anyopaque, _: []const u8, value: []const u8) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        @memcpy(self.secret[0..value.len], value);
        self.len = value.len;
    }
    fn get(ctx: *anyopaque, _: []const u8, output: []u8) anyerror!?[]const u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.len == 0) return null;
        @memcpy(output[0..self.len], self.secret[0..self.len]);
        return output[0..self.len];
    }
    fn delete(ctx: *anyopaque, _: []const u8) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, self.secret[0..self.len]);
        self.len = 0;
    }
    fn port(self: *@This()) fixture.models_ports.CredentialVault {
        return .{ .context = self, .generate_slot_fn = generate, .store_fn = store, .get_fn = get, .delete_fn = delete };
    }
};

test "run.started omits credential-shaped model IDs and keeps qualified model IDs" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 2 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var records: product_control.TestSupport.RunLog = .{ .only = .@"run.started" };
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 2 }, configuration);
    defer control.deinit();
    var vault: TaskModelsVault = .{};
    try control.startCustomProviders(root, vault.port());
    defer control.stopCustomProviders();
    try installControlExecution(&control);
    try std.testing.expect(control.createCustomProviderWithCredential("fixture-key", .{
        .display_name = "Fixture",
        .protocol = .openai_responses,
        .normalized_base_url = "https://fixture.example.com/v1/responses",
    }).accepted);
    const workspace = try control.openWorkspace(productControlTaskInput());
    const epoch = try control.workspaceEpoch(workspace);
    const secret = "sk-private-log-sentinel";
    const safe_model = "openai/gpt-4.1";
    for ([_][]const u8{ "vendor/" ++ secret, safe_model }, 0..) |model_id, i| {
        const probe = try configureTaskRebindModel(&control, model_id);
        const ready = control.modelsView().custom_providers[0];
        const task_id = try control.createTaskInWorkspace(workspace, epoch, .{
            .target = probe.model,
            .expected_source_generation = ready.source_generation,
            .expected_catalog_generation = ready.catalog_generation,
        }, null, null, .{ .interactive = .manual });
        const run_id = try runPreparedTask(&control, task_id, .{ .text = "private-log-sentinel input" });
        try std.testing.expectEqualStrings(model_id, control.testTaskConst(task_id).?.durable.runs[0].?.execution_model);
        try std.testing.expectEqual(i + 1, records.count);
        const expected_model: ?struct { id: []const u8, protocol: []const u8 } = if (std.mem.eql(u8, model_id, safe_model))
            .{ .id = safe_model, .protocol = "openai_responses" }
        else
            null;
        try std.testing.expect(std.mem.indexOf(u8, records.entries[i].fields.json(), secret) == null);
        try records.expect(i, .@"run.started", .info, .{ .task_id = task_id, .run_id = run_id, .model = expected_model, .source = "custom_provider", .entry = "text", .permission_profile = "approval_required" });
    }
}

test "new Task model selection uses the full custom connection with or without a default" {
    fake_core.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const Vault = TaskModelsVault;
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 2 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_tasks = 2,
        .max_runs_per_task = 1,
    }, productControlConfiguration());
    defer control.deinit();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    var vault: Vault = .{};
    defer Vault.delete(&vault, Vault.slot) catch unreachable;
    try control.startCustomProviders(path[0..length], vault.port());
    defer control.stopCustomProviders();
    try installControlExecution(&control);
    try std.testing.expect(control.createCustomProviderWithCredential("other-secret", .{
        .display_name = "Other",
        .protocol = .openai_responses,
        .normalized_base_url = "https://other.example.com/v1/responses",
    }).accepted);
    const created = control.modelsView().custom_providers[0];
    try std.testing.expect(control.submitCustomProviderCommand(.{ .add_custom_model = .{
        .source_id = Vault.slot,
        .expected_provider_revision = created.provider_revision,
        .expected_catalog_generation = created.catalog_generation,
        .model = .{ .id = "other-model" },
    } }).accepted);
    const configured = control.modelsView().custom_providers[0];
    const probe_command: models_contract.CustomModelTestCommand = .{
        .model = .{ .source_id = Vault.slot, .model_id = "other-model" },
        .expected_provider_revision = configured.provider_revision,
        .expected_source_generation = configured.source_generation,
        .expected_catalog_generation = configured.catalog_generation,
    };
    var probe = switch (control.beginCustomProviderProbe(probe_command)) {
        .ready => |value| value,
        .rejected => return error.TestUnexpectedResult,
    };
    probe.deinit();
    try std.testing.expect(control.completeCustomModelTest(probe_command, true).accepted);
    const ready = control.modelsView().custom_providers[0];
    const selection: product_control.NewTaskModelSelectionInput = .{ .target = probe_command.model, .expected_source_generation = ready.source_generation, .expected_catalog_generation = ready.catalog_generation };
    const workspace_id = try control.openWorkspace(productControlTaskInput());
    const epoch = try control.workspaceEpoch(workspace_id);
    for ([_]bool{ true, false }) |has_default| {
        if (!has_default) {
            try product_control.TestSupport.clearStoredModelPreference(&control);
            try std.testing.expect(control.modelsView().default_selection == null);
            try std.testing.expect(control.newTaskAdmissionView().available);
        }
        const task_id = try control.createTaskInWorkspace(workspace_id, epoch, selection, null, null, .{ .interactive = null });
        const task = control.testTaskConst(task_id).?;
        const execution = task.runtime.executionConst().?;
        try std.testing.expectEqualStrings("custom_provider:" ++ Vault.slot, execution.provider_id);
        try std.testing.expectEqual(models_contract.Protocol.openai_responses, execution.protocol);
        try std.testing.expectEqualStrings("https://other.example.com/v1/responses", execution.base_url);
        try std.testing.expectEqualStrings("other-secret", execution.input().api_key);
        try std.testing.expectEqualStrings(Vault.slot, task.durable.model_intent.?.source_id);
        try std.testing.expectEqualStrings("other-model", task.durable.execution_model);
        try std.testing.expectEqual(@as(?u32, wire.PROVIDER_OPENAI), fake_core.last_created_provider_kind_code);
        try std.testing.expectEqual(@as(?u32, wire.OPENAI_PROTOCOL_RESPONSES), fake_core.last_created_protocol_kind_code);
        try std.testing.expectEqualStrings(TaskModelsVault.slot, control.modelsView().default_selection.?.source_id);
    }
}

test "a Custom Provider placeholder key is sent but never masked, refused or scrubbed" {
    fake_core.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 2 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_tasks = 2,
        .max_runs_per_task = 1,
    }, productControlConfiguration());
    defer control.deinit();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    var vault: TaskModelsVault = .{};
    defer TaskModelsVault.delete(&vault, TaskModelsVault.slot) catch unreachable;
    try control.startCustomProviders(path[0..length], vault.port());
    defer control.stopCustomProviders();
    try installControlExecution(&control);
    const workspace_id = try control.openWorkspace(productControlTaskInput());
    const epoch = try control.workspaceEpoch(workspace_id);
    // Another Task names the word before the provider exists.
    const other = try control.createTaskInWorkspace(workspace_id, epoch, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    try control.renameTask(other, "ollama notes");
    const security = control.projectionSecurityEpoch();
    try std.testing.expect(control.createCustomProviderWithCredential("ollama", .{
        .display_name = "Local",
        .protocol = .openai_chat_completions,
        .normalized_base_url = "http://127.0.0.1:11434/v1/chat/completions",
    }).accepted);
    const created = control.modelsView().custom_providers[0];
    try std.testing.expect(control.submitCustomProviderCommand(.{ .add_custom_model = .{
        .source_id = TaskModelsVault.slot,
        .expected_provider_revision = created.provider_revision,
        .expected_catalog_generation = created.catalog_generation,
        .model = .{ .id = "local-model" },
    } }).accepted);
    const configured = control.modelsView().custom_providers[0];
    const probe: models_contract.CustomModelTestCommand = .{
        .model = .{ .source_id = TaskModelsVault.slot, .model_id = "local-model" },
        .expected_provider_revision = configured.provider_revision,
        .expected_source_generation = configured.source_generation,
        .expected_catalog_generation = configured.catalog_generation,
    };
    var preparation = switch (control.beginCustomProviderProbe(probe)) {
        .ready => |value| value,
        .rejected => return error.TestUnexpectedResult,
    };
    preparation.deinit();
    try std.testing.expect(control.completeCustomModelTest(probe, true).accepted);
    const ready = control.modelsView().custom_providers[0];
    const task_id = try control.createTaskInWorkspace(workspace_id, epoch, .{ .target = probe.model, .expected_source_generation = ready.source_generation, .expected_catalog_generation = ready.catalog_generation }, null, null, .{ .interactive = null });
    const task = control.testTask(task_id).?;
    // The request sends it; nothing else treats it as a secret.
    try std.testing.expectEqualStrings("ollama", task.runtime.executionConst().?.input().api_key);
    try std.testing.expect(!product_control.TestSupport.knowsCredentialText(&control, "notes/ollama.md"));
    _ = try runPreparedTask(&control, task_id, .{ .text = "Check the ollama setup" });
    try waitControlSnapshot(&control, "Check the ollama setup");
    var settled = beginControlWait(&control);
    while (true) : (try settled.next()) {
        try control.drainAgentEvents();
        control.syncLifecycle();
        if (task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
    }
    // Releasing it with the Task scrubs nothing either.
    try control.setTaskArchived(task_id, true);
    try control.deleteTask(task_id);
    var released = beginControlWait(&control);
    while (true) : (try released.next()) {
        control.syncLifecycle();
        if (control.task_runtime.taskWorkspaceId(task_id) == null) break;
    }
    try std.testing.expectEqual(security, control.projectionSecurityEpoch());
    try std.testing.expectEqualStrings("ollama notes", control.testTaskConst(other).?.durable.title);
    try std.testing.expect(!product_control.TestSupport.knowsCredentialText(&control, "notes/ollama.md"));
}

fn configureTaskRebindTarget(control: *product_control.Runtime) !models_contract.CustomModelTestCommand {
    if (control.modelsView().custom_providers.len == 0) {
        try std.testing.expect(control.createCustomProviderWithCredential("other-secret", .{
            .display_name = "Other",
            .protocol = .openai_responses,
            .normalized_base_url = "https://other.example.com/v1/responses",
        }).accepted);
        const created = control.modelsView().custom_providers[0];
        try std.testing.expect(control.submitCustomProviderCommand(.{ .add_custom_model = .{
            .source_id = TaskModelsVault.slot,
            .expected_provider_revision = created.provider_revision,
            .expected_catalog_generation = created.catalog_generation,
            .model = .{ .id = "other-model" },
        } }).accepted);
    }
    const configured = control.modelsView().custom_providers[0];
    const probe: models_contract.CustomModelTestCommand = .{
        .model = .{ .source_id = TaskModelsVault.slot, .model_id = "other-model" },
        .expected_provider_revision = configured.provider_revision,
        .expected_source_generation = configured.source_generation,
        .expected_catalog_generation = configured.catalog_generation,
    };
    var preparation = switch (control.beginCustomProviderProbe(probe)) {
        .ready => |value| value,
        .rejected => return error.TestUnexpectedResult,
    };
    preparation.deinit();
    try std.testing.expect(control.completeCustomModelTest(probe, true).accepted);
    return probe;
}

/// Adds another ready model to the rebind target connection created above.
fn configureTaskRebindModel(control: *product_control.Runtime, model_id: []const u8) !models_contract.CustomModelTestCommand {
    const current = control.modelsView().custom_providers[0];
    const present = for (current.models) |model| {
        if (std.mem.eql(u8, model.id, model_id)) break true;
    } else false;
    if (!present) try std.testing.expect(control.submitCustomProviderCommand(.{ .add_custom_model = .{
        .source_id = TaskModelsVault.slot,
        .expected_provider_revision = current.provider_revision,
        .expected_catalog_generation = current.catalog_generation,
        .model = .{ .id = model_id },
    } }).accepted);
    const configured = control.modelsView().custom_providers[0];
    const probe: models_contract.CustomModelTestCommand = .{
        .model = .{ .source_id = TaskModelsVault.slot, .model_id = model_id },
        .expected_provider_revision = configured.provider_revision,
        .expected_source_generation = configured.source_generation,
        .expected_catalog_generation = configured.catalog_generation,
    };
    var preparation = switch (control.beginCustomProviderProbe(probe)) {
        .ready => |value| value,
        .rejected => return error.TestUnexpectedResult,
    };
    preparation.deinit();
    try std.testing.expect(control.completeCustomModelTest(probe, true).accepted);
    return probe;
}

test "Task source settings stay pinned until an explicit same-model selection installs new authority" {
    for ([_]bool{ false, true }) |replace_credential| {
        fake_core.reset();
        fake_core.setCheckpointGeneration(1);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
        defer checkpoints.deinit();
        const bytes = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
        defer std.testing.allocator.free(bytes);
        var history = TaskPersistenceProbe{ .storage = bytes };
        var configuration = productControlConfiguration();
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = history.capability();
        configuration.checkpoint_store = .{ .file_store = &checkpoints };
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 3,
        }, configuration);
        defer control.deinit();
        defer fake_core.releaseControlled();
        var vault: TaskModelsVault = .{};
        defer TaskModelsVault.delete(&vault, TaskModelsVault.slot) catch unreachable;
        try control.startCustomProviders(home, vault.port());
        defer control.stopCustomProviders();
        try installControlExecution(&control);
        installTwoModelCatalog(&control);
        const initial = try configureTaskRebindTarget(&control);
        var workspace_input = productControlTaskInput();
        workspace_input.workspace_root = home;
        workspace_input.trust = .explicitly_trusted;
        const workspace = try control.openWorkspace(workspace_input);
        fake_core.setNextPlan(.controlled);
        const task_id = try control.createTaskInWorkspace(workspace, try control.workspaceEpoch(workspace), .{
            .target = initial.model,
            .expected_source_generation = initial.expected_source_generation,
            .expected_catalog_generation = initial.expected_catalog_generation,
        }, null, null, .{ .interactive = .manual });
        const task = control.testTask(task_id).?;
        const installed_source_generation = task.runtime.executionConst().?.source_generation;
        const old_execution_generation = task.durable.execution_generation;
        const old_revision = task.durable.model_intent.?.revision;
        const old_epoch = task.durable.binding_epoch;
        const first_run = try runPreparedTask(&control, task_id, .{ .text = "stay on the already installed source" });
        try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");
        const current = control.modelsView().custom_providers[0];
        if (replace_credential) {
            try std.testing.expect(control.replaceCustomProviderCredential("replacement-secret", .{ .source_id = TaskModelsVault.slot, .expected_provider_revision = current.provider_revision }).accepted);
        } else {
            try std.testing.expect(control.submitCustomProviderCommand(.{ .update = .{
                .selection = .{ .source_id = TaskModelsVault.slot, .expected_provider_revision = current.provider_revision },
                .spec = .{ .display_name = "Updated connection", .protocol = .gemini_native, .normalized_base_url = "https://updated.example.com" },
            } }).accepted);
        }
        const changed = control.modelsView().custom_providers[0];
        try std.testing.expect(changed.source_generation != installed_source_generation);
        try std.testing.expectError(error.ModelSelectionChanged, control.selectTaskModel(task_id, .{
            .expected_selection_revision = old_revision,
            .target = initial.model,
            .expected_source_generation = changed.source_generation,
            .expected_catalog_generation = changed.catalog_generation,
        }));
        try std.testing.expectEqual(old_revision, task.durable.model_intent.?.revision);
        try std.testing.expectEqual(old_execution_generation, task.durable.execution_generation);
        try std.testing.expectEqualStrings("other-secret", task.runtime.executionConst().?.secret);
        try std.testing.expectEqualStrings("https://other.example.com/v1/responses", task.runtime.executionConst().?.base_url);
        try std.testing.expectEqual(models_contract.Protocol.openai_responses, task.runtime.executionConst().?.protocol);
        // Resolving the same public model under the new source authority and
        // explicitly selecting it is a new Task intent, even during a Run.
        const validated = try configureTaskRebindTarget(&control);
        const revision = try control.selectTaskModel(task_id, .{
            .expected_selection_revision = old_revision,
            .target = validated.model,
            .expected_source_generation = validated.expected_source_generation,
            .expected_catalog_generation = validated.expected_catalog_generation,
        });
        try std.testing.expectEqual(old_revision + 1, revision);
        try std.testing.expectEqual(first_run, task.runtime.active_operation.run);
        try std.testing.expectEqual(old_execution_generation, task.durable.runs[0].?.execution_generation);
        try std.testing.expectEqual(models_contract.Protocol.openai_responses, task.durable.runs[0].?.execution_protocol);
        try std.testing.expectEqual(installed_source_generation, task.runtime.executionConst().?.source_generation);
        fake_core.releaseControlled();
        try waitCheckpointRecord(&control, &history);
        var settled = beginControlWait(&control);
        while (true) : (try settled.next()) {
            control.syncLifecycle();
            if (task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
        }
        fake_core.setRestoredLogicalId(task.durable.checkpoint.?.session.logical_session_id);
        fake_core.setRestoredModel("other-model");
        fake_core.lock();
        fake_core.restore_last_run_id = first_run;
        fake_core.unlock();
        try std.testing.expectError(error.RestoreBusy, control.runTask(task_id, .{ .text = "apply the explicitly selected new authority" }));
        try std.testing.expect(task.durable.runs[1] == null);
        var restored = beginControlWait(&control);
        while (true) : (try restored.next()) {
            try control.drainAgentEvents();
            control.syncLifecycle();
            if (task.runtime.restore_job == null and !task.runtime.worker_leases.hasLive()) break;
        }
        if (task.runtime.last_restore_failure) |failure| std.debug.print("source reselect failed: {s}\n", .{@tagName(failure)});
        try std.testing.expect(task.runtime.last_restore_failure == null);
        const execution = task.runtime.executionConst().?;
        try std.testing.expectEqual(validated.expected_source_generation, execution.source_generation);
        try std.testing.expectEqual(revision, execution.model_intent_revision);
        try std.testing.expectEqualStrings(if (replace_credential) "replacement-secret" else "other-secret", execution.secret);
        try std.testing.expectEqualStrings(if (replace_credential) "https://other.example.com/v1/responses" else "https://updated.example.com", execution.base_url);
        try std.testing.expectEqual(if (replace_credential) models_contract.Protocol.openai_responses else models_contract.Protocol.gemini_native, execution.protocol);
        try std.testing.expectEqual(old_epoch + 1, task.durable.binding_epoch);
        try std.testing.expectEqualStrings("other-model", task.durable.execution_model);
        try std.testing.expectEqualStrings(TaskModelsVault.slot, control.modelsView().default_selection.?.source_id);
        try std.testing.expectEqual(@as(u64, 2), try runPreparedTask(&control, task_id, .{ .text = "apply the explicitly selected new authority" }));
        try std.testing.expectEqual(execution.protocol, task.durable.runs[1].?.execution_protocol);
    }
}

test "a Custom model's own image declaration rebuilds its Task Session once" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(1);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer checkpoints.deinit();
    const bytes = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
    defer std.testing.allocator.free(bytes);
    var history = TaskPersistenceProbe{ .storage = bytes };
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = history.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoints };
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 3,
    }, configuration);
    defer control.deinit();
    defer fake_core.releaseControlled();
    var vault: TaskModelsVault = .{};
    defer TaskModelsVault.delete(&vault, TaskModelsVault.slot) catch unreachable;
    try control.startCustomProviders(home, vault.port());
    defer control.stopCustomProviders();
    try installControlExecution(&control);
    installTwoModelCatalog(&control);
    const initial = try configureTaskRebindTarget(&control);
    var workspace_input = productControlTaskInput();
    workspace_input.workspace_root = home;
    workspace_input.trust = .explicitly_trusted;
    const workspace = try control.openWorkspace(workspace_input);
    const task_id = try control.createTaskInWorkspace(workspace, try control.workspaceEpoch(workspace), .{
        .target = initial.model,
        .expected_source_generation = initial.expected_source_generation,
        .expected_catalog_generation = initial.expected_catalog_generation,
    }, null, null, .{ .interactive = .manual });
    const task = control.testTask(task_id).?;
    // Nothing declared: the installed table leaves the model to AgentCore.
    try std.testing.expectEqual(@as(usize, 0), task.runtime.executionConst().?.model_declarations.entries.len);
    const old_revision = task.durable.model_intent.?.revision;
    const old_epoch = task.durable.binding_epoch;
    const first_run = try runPreparedTask(&control, task_id, .{ .text = "before the declaration" });
    try waitCheckpointRecord(&control, &history);
    var settled = beginControlWait(&control);
    while (true) : (try settled.next()) {
        control.syncLifecycle();
        if (task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
    }

    // The same model on the same connection now says it takes images.
    const current = control.modelsView().custom_providers[0];
    try std.testing.expect(control.submitCustomProviderCommand(.{ .replace_custom_model = .{
        .selection = .{ .source_id = TaskModelsVault.slot, .model_id = "other-model" },
        .expected_provider_revision = current.provider_revision,
        .expected_catalog_generation = current.catalog_generation,
        .replacement = .{ .id = "other-model", .metadata = .{ .capabilities = .{ .image_input = true } } },
    } }).accepted);
    try std.testing.expect(control.modelsView().custom_providers[0].models[0].ready);
    fake_core.setRestoredLogicalId(task.durable.checkpoint.?.session.logical_session_id);
    fake_core.setRestoredModel("other-model");
    fake_core.lock();
    fake_core.restore_last_run_id = first_run;
    fake_core.unlock();
    try std.testing.expectError(error.RestoreBusy, control.runTask(task_id, .{ .text = "with the new declaration" }));
    var restored = beginControlWait(&control);
    while (true) : (try restored.next()) {
        try control.drainAgentEvents();
        control.syncLifecycle();
        if (task.runtime.restore_job == null and !task.runtime.worker_leases.hasLive()) break;
    }
    if (task.runtime.last_restore_failure) |failure| std.debug.print("declaration rebuild failed: {s}\n", .{@tagName(failure)});
    try std.testing.expect(task.runtime.last_restore_failure == null);
    const execution = task.runtime.executionConst().?;
    inline for (std.meta.fields(@TypeOf(product_control.durable_budget))) |field| {
        try std.testing.expectEqual(@field(product_control.durable_budget, field.name), @field(fake_core.created_budget.?, field.name));
        try std.testing.expectEqual(@field(product_control.durable_budget, field.name), @field(fake_core.restored_budget.?, field.name));
    }
    // The table Product installs for the new Session as this model's capability.
    const declared = execution.model_declarations.entries;
    try std.testing.expectEqual(@as(usize, 1), declared.len);
    try std.testing.expectEqualStrings("other-model", declared[0].model);
    try std.testing.expectEqual(@as(?bool, true), declared[0].facts.image_input);
    // The connection, its key and the user's choice are as they were.
    try std.testing.expectEqualStrings("other-secret", execution.secret);
    try std.testing.expectEqualStrings("https://other.example.com/v1/responses", execution.base_url);
    try std.testing.expectEqual(initial.expected_source_generation, execution.source_generation);
    try std.testing.expectEqual(old_revision, execution.model_intent_revision);
    try std.testing.expectEqual(old_epoch + 1, task.durable.binding_epoch);
    // Once is enough: the next message runs on the rebuilt Session.
    try std.testing.expectEqual(@as(u64, 2), try runPreparedTask(&control, task_id, .{ .text = "with the new declaration" }));
    try std.testing.expectEqual(old_epoch + 1, task.durable.binding_epoch);
}

test "Task model rebind confirms a full target connection and restores the original once on failure" {
    const Failure = enum { none, restore, set_model, target_export, stale_intent, baseline_unavailable, baseline_export, baseline_history, original_close, original_close_start, target_queue, candidate_close, candidate_close_start, rollback, rollback_queue, baseline_unknown_old, baseline_unknown_new, baseline_unknown_shutdown, shutdown };
    const Blocker = struct {
        entered: fixture.Reached = .{},
        released: std.atomic.Value(bool) = .init(false),
        fn execute(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.entered.mark();
            while (!self.released.load(.acquire))
                std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
        }
        fn noop(_: *anyopaque) void {}
    };
    for (std.enums.values(Failure)) |failure| {
        const unknown = failure == .baseline_unknown_old or failure == .baseline_unknown_new or failure == .baseline_unknown_shutdown;
        const reject_target = failure != .none and failure != .baseline_unknown_new;
        fake_core.reset();
        fake_core.setCheckpointGeneration(1);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var checkpoint_store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
        defer checkpoint_store.deinit();
        const storage = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
        defer std.testing.allocator.free(storage);
        var persistence = TaskPersistenceProbe{ .storage = storage };
        var wake_loop: fixture.LifecycleWakeLoop = .{};
        var configuration = productControlConfiguration();
        var skill_store = if (failure == .baseline_unavailable) try product_skill.enablement.FileStore.init(std.testing.io, home) else null;
        defer if (skill_store) |*store| store.deinit();
        if (skill_store) |*store| configuration.skill_enablement = .{ .file_store = store };
        var records: product_control.TestSupport.RunLog = .{ .only = .@"task.recovery_finished" };
        configuration.log_sink = records.sink();
        configuration.change_notifier = .{ .context = &wake_loop, .wake = fixture.LifecycleWakeLoop.wake };
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = persistence.capability();
        if (unknown) configuration.task_persistence.resolve_commit_fn = struct {
            fn resolve(context: ?*anyopaque, token: product_task.history.CommitToken) product_task.history.Commit {
                std.debug.assert(std.mem.eql(u8, &token, &(@as(product_task.history.CommitToken, @splat(23)))));
                const probe: *TaskPersistenceProbe = @ptrCast(@alignCast(context.?));
                _ = probe.readbacks.fetchAdd(1, .acq_rel);
                if (probe.result == .outcome_unknown) return .outcome_unknown;
                return if (probe.store_on_outcome_unknown) .committed else .failed;
            }
        }.resolve;
        configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1, .event_ready_notifier = .{ .context = &wake_loop, .notify_fn = fixture.LifecycleWakeLoop.agentWake } });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 3,
        }, configuration);
        defer control.deinit();
        var blocker: Blocker = .{};
        defer blocker.released.store(true, .release);
        var close_blocker: Blocker = .{};
        defer {
            close_blocker.released.store(true, .release);
            fake_core.lock();
            fake_core.session_destroy_probe = null;
            fake_core.unlock();
        }
        defer fake_core.releaseControlled();
        defer fake_core.releaseControlledRestore();
        var vault: TaskModelsVault = .{};
        defer TaskModelsVault.delete(&vault, TaskModelsVault.slot) catch unreachable;
        try control.startCustomProviders(home, vault.port());
        defer control.stopCustomProviders();
        try installControlExecution(&control);
        installTwoModelCatalog(&control);
        const probe = try configureTaskRebindTarget(&control);
        const ready = control.modelsView().custom_providers[0];
        var input = productControlTaskInput();
        input.workspace_root = home;
        input.trust = .explicitly_trusted;
        input.approval_mode = .manual;
        if (failure == .baseline_unavailable) _ = try waitCatalogReady(&control, try control.openWorkspace(input));
        const id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        const task = control.testTask(id).?;
        const old_epoch = task.durable.binding_epoch;
        const old_generation = task.durable.execution_generation;
        _ = try runPreparedTask(&control, id, .{ .text = "keep this original context" });
        var revision: u64 = undefined;

        try waitCheckpointRecord(&control, &persistence);
        var settled = wake_loop.begin();
        while (true) : (try settled.next()) {
            try wake_loop.drain(&control);
            if (!task.runtime.worker_leases.hasLive() and task.runtime.active_operation == .none) break;
        }
        {
            try std.testing.expect(!task.runtime.worker_leases.hasLive());
            fake_core.setRestoredLogicalId(task.durable.checkpoint.?.session.logical_session_id);
            fake_core.lock();
            fake_core.restore_last_run_id = 1;
            fake_core.unlock();
            revision = try control.selectTaskModel(id, .{
                .expected_selection_revision = task.durable.model_intent.?.revision,
                .target = probe.model,
                .expected_source_generation = ready.source_generation,
                .expected_catalog_generation = ready.catalog_generation,
            });
            switch (failure) {
                .none => {},
                .restore => fake_core.forceNextCheckpointRestoreStatus(wire.STATUS_CHECKPOINT_CORRUPT),
                .set_model => {
                    fake_core.lock();
                    fake_core.forced_set_model_status = wire.STATUS_CORE_ERROR;
                    fake_core.unlock();
                },
                .target_export, .stale_intent => fake_core.armControlledRestore(),
                .shutdown => fake_core.armControlledRestoreAfterCreate(),
                .baseline_unavailable => {},
                .baseline_export => fake_core.forceNextCheckpointExportStatus(wire.STATUS_RESOURCE_LIMIT),
                .baseline_history => persistence.result = .failed,
                .baseline_unknown_old, .baseline_unknown_new, .baseline_unknown_shutdown => {
                    fake_core.setCheckpointGeneration(2);
                    fake_core.lock();
                    fake_core.checkpoint_payload = "distinct-baseline-witness";
                    fake_core.unlock();
                    persistence.store_on_outcome_unknown = failure != .baseline_unknown_old;
                    persistence.result = .outcome_unknown;
                },
                .original_close => fake_core.forceNextSessionDestroyStatus(wire.STATUS_CORE_ERROR),
                .original_close_start => control.task_runtime.test_rebind_close_start_failure = error.SystemResources,
                .target_queue => {
                    fake_core.lock();
                    fake_core.session_destroy_probe = .{ .context = &close_blocker, .observe_fn = Blocker.execute };
                    fake_core.unlock();
                },
                .candidate_close, .candidate_close_start => {
                    fake_core.lock();
                    fake_core.forced_set_model_status = wire.STATUS_CORE_ERROR;
                    fake_core.unlock();
                    fake_core.armControlledRestore();
                },
                .rollback, .rollback_queue => {
                    fake_core.forceNextCheckpointRestoreStatus(wire.STATUS_CHECKPOINT_CORRUPT);
                    fake_core.armControlledRestore();
                },
            }
            const attempt = try control.restoreTaskConversation(id, old_epoch);
            try std.testing.expect(attempt != 0);
            try std.testing.expectEqual(.restore, std.meta.activeTag(task.runtime.active_operation));
        }
        var unavailable_vtable: lifecycle.RuntimePort.VTable = undefined;
        if (failure == .baseline_unavailable) {
            const job = task.runtime.restore_job.?;
            var baseline_exported = wake_loop.beginWithoutPasses();
            while (true) : (try baseline_exported.next()) {
                if (job.completionReady()) break;
            }
            try std.testing.expect(job.outcome == .baseline);
            const capabilities = &job.rebind.?.capabilities.?;
            try std.testing.expect(capabilities.skill != null);
            unavailable_vtable = capabilities.original.agent.vtable.*;
            unavailable_vtable.borrow_skill_restore_inputs = lifecycle.RuntimePort.testUnreachableBorrow().vtable.borrow_skill_restore_inputs;
            capabilities.original.agent.vtable = &unavailable_vtable;
        }
        if (failure == .target_queue) {
            // Passes reach the original's close; its worker entering the
            // blocked destroy wakes nobody, so it ends this wait itself.
            var close_started = wake_loop.begin();
            close_blocker.entered.alsoEnds(&close_started);
            while (true) : (try close_started.next()) {
                try wake_loop.drain(&control);
                if (close_blocker.entered.isMarked()) break;
            }
            try control.executor.enqueue(.{ .identity = &blocker, .context = &blocker, .execute_fn = Blocker.execute, .cancel_fn = Blocker.noop });
            try blocker.entered.wait();
            try control.executor.enqueue(.{ .identity = &configuration, .context = &blocker, .execute_fn = Blocker.noop, .cancel_fn = Blocker.noop });
            try control.executor.enqueue(.{ .identity = &persistence, .context = &blocker, .execute_fn = Blocker.noop, .cancel_fn = Blocker.noop });
            close_blocker.released.store(true, .release);
            var close_finished = wake_loop.beginWithoutPasses();
            while (true) : (try close_finished.next()) {
                if (task.runtime.close_completion.load(.acquire) != .running and wake_loop.pending.load(.acquire) != 0) break;
            }
            // The close wake must consume both immediate enqueue failures:
            // target restore and the one permitted original restore attempt.
            try wake_loop.drain(&control);
            try std.testing.expect(task.runtime.restore_job == null);
            try std.testing.expect(!task.runtime.worker_leases.hasLive());
            try std.testing.expectEqual(.none, task.runtime.active_operation);
            try std.testing.expectEqual(.runtime_busy, task.runtime.last_restore_failure.?);
        }
        var rejected_unknown_blob: ?product_task.checkpoint_store.Identity = null;
        if (unknown) {
            const original_blob = task.durable.checkpoint.?.blob;
            var commit_unknown = wake_loop.begin();
            while (true) : (try commit_unknown.next()) {
                try wake_loop.drain(&control);
                if (task.runtime.restore_job.?.binding_commit == .outcome_unknown) break;
            }
            const baseline_blob = task.runtime.restore_job.?.rebind.?.baseline.?.blob;
            if (failure == .baseline_unknown_old) rejected_unknown_blob = baseline_blob;
            try std.testing.expect(!std.meta.eql(original_blob, baseline_blob));
            // The writer reads the unknown binding back once by itself, on
            // the approval lane. Wait until that readback is reaped, so no
            // finished job is left for a later pass to change the revision
            // with: it stays unknown, and nothing it froze moves.
            var read_back = wake_loop.begin();
            while (true) : (try read_back.next()) {
                try wake_loop.drain(&control);
                if (persistence.readbacks.load(.acquire) == 1 and !control.task_runtime.approvalHistoryWorkerActive()) break;
            }
            while (wake_loop.pending.load(.acquire) != 0) try wake_loop.drain(&control);
            try std.testing.expectEqual(@as(usize, 1), persistence.readbacks.load(.acquire));
            try std.testing.expectEqual(.outcome_unknown, task.runtime.restore_job.?.binding_commit);
            try checkpoint_store.verify(original_blob);
            try checkpoint_store.verify(baseline_blob);
            try std.testing.expectEqual(old_epoch, task.durable.binding_epoch);
            try std.testing.expect(task.runtime.hasAttachedSession());
            fake_core.lock();
            const before_readback_restores = fake_core.checkpoint_restores;
            const before_readback_destroyed = fake_core.session_destroyed;
            fake_core.unlock();
            try std.testing.expectEqual(@as(usize, 0), before_readback_restores);
            try std.testing.expectEqual(@as(usize, 0), before_readback_destroyed);
            if (failure == .baseline_unknown_shutdown) {
                control.shutdownExecutor();
                try std.testing.expect(task.runtime.restore_job == null);
                try std.testing.expect(!task.runtime.worker_leases.hasLive());
                try std.testing.expectEqual(old_epoch, task.durable.binding_epoch);
                try std.testing.expectEqual(.outcome_unknown, control.history_writer.health);
                try checkpoint_store.verify(original_blob);
                try checkpoint_store.verify(baseline_blob);
                continue;
            }
            // Only a readback of the exact candidate may settle the result.
            persistence.result = .committed;
            try std.testing.expectEqual(.outcome_unknown, control.recoverTaskHistory(control.currentRevision()));
        }
        if (failure == .target_export or failure == .stale_intent or failure == .candidate_close or failure == .candidate_close_start or failure == .rollback or failure == .rollback_queue or failure == .shutdown) {
            // Passes take the restore to its target; entering the controlled
            // restore wakes nobody, so it ends this wait itself.
            var restore_started = wake_loop.begin();
            fake_core.restoreEnteredAlsoEnds(&restore_started);
            while (true) : (try restore_started.next()) {
                try wake_loop.drain(&control);
                fake_core.lock();
                const entered = fake_core.restore_entered;
                fake_core.unlock();
                if (entered) break;
            }
            // Baseline export is already confirmed and the original route
            // released. Refuse only the target's new checkpoint export.
            if (failure == .shutdown) {
                const Release = struct {
                    cancellation: *const std.atomic.Value(bool),
                    observed: bool = false,
                    fn run(self: *@This()) void {
                        for (0..5000) |_| {
                            if (self.cancellation.load(.acquire)) {
                                self.observed = true;
                                break;
                            }
                            std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
                        }
                        fake_core.releaseControlledRestore();
                    }
                };
                var context = Release{ .cancellation = &task.runtime.restore_job.?.cancellation };
                const thread = try std.Thread.spawn(.{}, Release.run, .{&context});
                // Composition and Models stay on Main. The helper only releases
                // the synthetic Core barrier after observing cancellation.
                control.shutdownExecutor();
                thread.join();
                try std.testing.expect(context.observed);
                try std.testing.expect(task.runtime.restore_job == null);
                try std.testing.expect(!task.runtime.worker_leases.hasLive());
                try std.testing.expectEqual(old_epoch, task.durable.binding_epoch);
                try std.testing.expectEqual(old_generation, task.durable.execution_generation);
                try std.testing.expect(task.durable.runs[1] == null);
                try checkpoint_store.verify(task.durable.checkpoint.?.blob);
                fake_core.lock();
                const shutdown_restores = fake_core.checkpoint_restores;
                const shutdown_runs = fake_core.run_calls;
                fake_core.unlock();
                try std.testing.expectEqual(@as(usize, 1), shutdown_restores);
                try std.testing.expectEqual(@as(usize, 1), shutdown_runs);
                continue;
            }
            switch (failure) {
                .target_export => fake_core.forceNextCheckpointExportStatus(wire.STATUS_RESOURCE_LIMIT),
                .stale_intent => revision = try control.selectTaskModel(id, .{
                    .expected_selection_revision = revision,
                    .target = probe.model,
                    .expected_source_generation = ready.source_generation,
                    .expected_catalog_generation = ready.catalog_generation,
                }),
                .candidate_close => fake_core.forceNextSessionDestroyStatus(wire.STATUS_CORE_ERROR),
                .candidate_close_start => control.task_runtime.test_rebind_close_start_failure = error.SystemResources,
                .rollback => fake_core.forceNextCheckpointRestoreStatus(wire.STATUS_CORE_ERROR),
                .rollback_queue => {
                    try control.executor.enqueue(.{ .identity = &blocker, .context = &blocker, .execute_fn = Blocker.execute, .cancel_fn = Blocker.noop });
                    try control.executor.enqueue(.{ .identity = &persistence, .context = &blocker, .execute_fn = Blocker.noop, .cancel_fn = Blocker.noop });
                },
                else => unreachable,
            }
            fake_core.releaseControlledRestore();
            if (failure == .rollback_queue) {
                // The target worker finishes and the blocker takes its slot.
                // Fill the freed queue slot before consuming the target result,
                // so the original-configuration enqueue fails synchronously.
                try blocker.entered.wait();
                try control.executor.enqueue(.{ .identity = &configuration, .context = &blocker, .execute_fn = Blocker.noop, .cancel_fn = Blocker.noop });
                // The target has completed and the fallback cannot enqueue.
                // One actual wake must settle both results; later queued wakes
                // must not conceal a falsely reported finished transition.
                try std.testing.expect(wake_loop.pending.load(.acquire) != 0);
                try wake_loop.drain(&control);
                try std.testing.expect(task.runtime.restore_job == null);
                try std.testing.expect(!task.runtime.worker_leases.hasLive());
            }
        }
        var restore_ended = wake_loop.begin();
        while (true) : (try restore_ended.next()) {
            try wake_loop.drain(&control);
            if (task.runtime.restore_job == null) break;
        }
        if (task.runtime.restore_job) |job| std.debug.print("rebind phase={s} state={s} commit={s} outcome={s}\n", .{ @tagName(job.rebind.?.phase), @tagName(job.state.load(.acquire)), @tagName(job.binding_commit), @tagName(job.outcome) });
        try std.testing.expect(task.runtime.restore_job == null);
        if (rejected_unknown_blob) |blob| {
            var retired_blob = wake_loop.begin();
            while (true) : (try retired_blob.next()) {
                try wake_loop.drain(&control);
                checkpoint_store.verify(blob) catch |err| {
                    try std.testing.expectEqual(error.BlobMissing, err);
                    break;
                };
            }
        }
        if (failure == .baseline_unavailable or failure == .baseline_export or failure == .baseline_history or failure == .baseline_unknown_old or failure == .original_close or failure == .original_close_start or failure == .target_queue or failure == .candidate_close or failure == .candidate_close_start or failure == .rollback or failure == .rollback_queue) {
            try std.testing.expectEqual(old_epoch, task.durable.binding_epoch);
            try std.testing.expectEqual(old_generation, task.durable.execution_generation);
            try std.testing.expectEqualStrings("fixture-model", task.durable.execution_model);
            try std.testing.expect(task.durable.runs[1] == null);
            try std.testing.expect(task.runtime.last_restore_failure != null);
            try std.testing.expect(!task.runtime.worker_leases.hasLive());
            try checkpoint_store.verify(task.durable.checkpoint.?.blob);
            fake_core.lock();
            const restores = fake_core.checkpoint_restores;
            const runs = fake_core.run_calls;
            fake_core.unlock();
            try std.testing.expectEqual(@as(usize, if (failure == .rollback) 2 else if (failure == .candidate_close or failure == .candidate_close_start or failure == .rollback_queue) 1 else 0), restores);
            try std.testing.expectEqual(@as(usize, 1), runs);
            if (failure == .original_close or failure == .candidate_close or failure == .candidate_close_start) {
                try std.testing.expect(task.runtime.close_failed);
            } else if (failure == .rollback or failure == .rollback_queue or failure == .target_queue) {
                try std.testing.expect(!task.runtime.hasAttachedSession());
            } else {
                try std.testing.expect(task.runtime.hasAttachedSession());
                try std.testing.expectEqualStrings("fixture-secret", task.runtime.executionConst().?.secret);
            }
            if (failure == .baseline_unavailable or failure == .baseline_export or failure == .original_close_start) {
                const reason: []const u8 = switch (failure) {
                    .baseline_unavailable => "restore_rejected",
                    .baseline_export => "checkpoint_io",
                    .original_close_start => "runtime_busy",
                    else => unreachable,
                };
                try std.testing.expectEqual(.available, task.runtime.attached().?.health);
                try std.testing.expect(!control.task_runtime.recovery_poisoned);
                try std.testing.expectEqualStrings(reason, @tagName(task.runtime.last_restore_failure.?));
                try std.testing.expectEqual(1, records.count);
                try records.expect(0, .@"task.recovery_finished", .warn, .{
                    .task_id = id,
                    .mode = "checkpoint",
                    .session_state = "existing",
                    .outcome = "failed",
                    .failure = reason,
                    .origin = if (failure == .baseline_export) @as([]const u8, "environment") else "internal",
                });
            }
            // Settling again cannot restart a failed switch or replay input.
            for (0..10) |_| try wake_loop.drain(&control);
            fake_core.lock();
            const settled_restores = fake_core.checkpoint_restores;
            fake_core.unlock();
            try std.testing.expectEqual(restores, settled_restores);
            persistence.result = .committed;
            continue;
        }
        try std.testing.expect(task.runtime.hasAttachedSession());
        try std.testing.expect(!task.runtime.worker_leases.hasLive());
        try std.testing.expectEqualStrings("fixture-model", task.durable.runs[0].?.execution_model);
        try std.testing.expectEqualStrings("other-model", task.durable.model_intent.?.model_id);
        try std.testing.expectEqual(revision, task.durable.model_intent.?.revision);
        try std.testing.expectEqualStrings(TaskModelsVault.slot, control.modelsView().default_selection.?.source_id);
        const execution = task.runtime.executionConst().?;
        if (!reject_target and task.durable.binding_epoch == old_epoch) std.debug.print("unexpected rollback: failure={s} model={s} exports={d} restores={d}\n", .{
            if (task.runtime.last_restore_failure) |reason| @tagName(reason) else "none", task.durable.execution_model, fake_core.checkpoint_exports, fake_core.checkpoint_restores,
        });
        try std.testing.expectEqual(old_epoch + @as(u64, if (reject_target) 0 else 1), task.durable.binding_epoch);
        try std.testing.expectEqual(task.durable.binding_epoch, task.durable.checkpoint.?.anchor.binding_epoch);
        try std.testing.expectEqualStrings(if (reject_target) "fixture-model" else "other-model", task.durable.execution_model);
        try std.testing.expectEqualStrings(task.durable.execution_model, task.durable.checkpoint.?.session.model);
        try std.testing.expectEqual(if (reject_target) models_contract.Protocol.anthropic_messages else models_contract.Protocol.openai_responses, execution.protocol);
        try std.testing.expectEqualStrings(if (reject_target) "fixture-secret" else "other-secret", execution.secret);
        try std.testing.expectEqualStrings(if (reject_target) models_contract.metask_anthropic_messages_url else "https://other.example.com/v1/responses", execution.base_url);
        fake_core.lock();
        const run_calls = fake_core.run_calls;
        const restore_calls = fake_core.checkpoint_restores;
        const destroyed = fake_core.session_destroyed;
        fake_core.unlock();
        try std.testing.expectEqual(@as(usize, 1), run_calls);
        try std.testing.expectEqual(@as(usize, if (reject_target) 2 else 1), restore_calls);
        try std.testing.expectEqual(@as(usize, if (failure == .set_model or failure == .target_export or failure == .stale_intent) 2 else 1), destroyed);
        if (failure == .set_model or failure == .stale_intent) {
            try std.testing.expectEqual(1, records.count);
            const stale = failure == .stale_intent;
            try records.expect(0, .@"task.recovery_finished", if (stale) .info else .warn, .{
                .mode = "checkpoint",
                .outcome = if (stale) @as([]const u8, "invalidated") else "rolled_back",
                .session_state = "original_restored",
                .authority_changed = stale,
                .failure = if (stale) @as(?[]const u8, null) else "restore_rejected",
                .origin = if (stale) @as([]const u8, "user") else "internal",
            });
        }
        if (reject_target) {
            try std.testing.expectEqual(old_generation, task.durable.execution_generation);
            try std.testing.expect(execution.model_intent_revision != revision);
            try std.testing.expect(task.runtime.last_restore_failure != null);
        } else {
            try std.testing.expect(task.durable.execution_generation != old_generation);
            try std.testing.expectEqual(revision, execution.model_intent_revision);
            try std.testing.expect(task.runtime.last_restore_failure == null);
            try std.testing.expectEqualStrings("custom_provider:" ++ TaskModelsVault.slot, execution.provider_id);
            {
                const next_run = try runPreparedTask(&control, id, .{ .text = "continue on the selected connection" });
                try std.testing.expectEqual(@as(u64, 2), next_run);
            }
            var terminal_finalized = wake_loop.begin();
            while (true) : (try terminal_finalized.next()) {
                try wake_loop.drain(&control);
                if (task.durable.runs[1]) |*run| if (task_state.productTerminalFacts(run) != null and run.event_stream_finalized) break;
            }
            try std.testing.expectEqualStrings("other-model", task.durable.runs[1].?.execution_model);
        }
    }
}

test "Task model rebind candidate close releases an earlier shared writer waiter in the same wake" {
    const Barrier = struct {
        persistence: TaskPersistenceProbe,
        hold_writer: std.atomic.Value(bool) = .init(false),
        writer_entered: fixture.Reached = .{},
        writer_released: std.atomic.Value(bool) = .init(false),
        hold_close: std.atomic.Value(bool) = .init(false),
        close_entered: fixture.Reached = .{},
        close_released: std.atomic.Value(bool) = .init(false),

        fn save(context: ?*anyopaque, input: *product_task.history.Candidate) product_task.history.Commit {
            input.token = @splat(23);
            const bytes = product_task.history.encodeAlloc(std.testing.allocator, input.value, input.preserved, product_control.persistenceLimits(.{}, 16)) catch return .failed;
            defer std.testing.allocator.free(bytes);
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.hold_writer.swap(false, .acq_rel)) {
                self.writer_entered.mark();
                while (!self.writer_released.load(.acquire))
                    std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
            }
            return TaskPersistenceProbe.commit(&self.persistence, input);
        }

        fn close(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (!self.hold_close.load(.acquire)) return;
            self.close_entered.mark();
            while (!self.close_released.load(.acquire))
                std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
        }
    };
    fake_core.reset();
    fake_core.setCheckpointGeneration(1);
    var wake_loop: fixture.LifecycleWakeLoop = .{};
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 2, .event_ready_notifier = .{ .context = &wake_loop, .notify_fn = fixture.LifecycleWakeLoop.agentWake } });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer checkpoints.deinit();
    const bytes = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
    defer std.testing.allocator.free(bytes);
    var barrier = Barrier{ .persistence = .{ .storage = bytes } };
    var configuration = productControlConfiguration();
    configuration.change_notifier = .{ .context = &wake_loop, .wake = fixture.LifecycleWakeLoop.wake };
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = .{ .context = &barrier, .enabled = true, .commit_fn = Barrier.save, .confirmed_commit_fn = Barrier.save };
    configuration.checkpoint_store = .{ .file_store = &checkpoints };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 2, .max_runs_per_task = 2 }, configuration);
    defer control.deinit();
    defer {
        barrier.writer_released.store(true, .release);
        barrier.close_released.store(true, .release);
        fake_core.releaseControlledRestore();
        fake_core.lock();
        fake_core.session_destroy_probe = null;
        fake_core.unlock();
    }
    var vault: TaskModelsVault = .{};
    defer TaskModelsVault.delete(&vault, TaskModelsVault.slot) catch unreachable;
    try control.startCustomProviders(home, vault.port());
    defer control.stopCustomProviders();
    try installControlExecution(&control);
    installTwoModelCatalog(&control);
    const target = try configureTaskRebindTarget(&control);
    const ready = control.modelsView().custom_providers[0];
    var input = productControlTaskInput();
    input.workspace_root = home;
    input.trust = .explicitly_trusted;
    input.approval_mode = .manual;
    const waiter_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    const waiter = control.testTask(waiter_id).?;
    try std.testing.expect(try product_control.TestSupport.retryTaskSessionClose(&control, waiter_id));
    var waiter_detached = wake_loop.begin();
    while (true) : (try waiter_detached.next()) {
        try wake_loop.drain(&control);
        if (waiter.runtime.attachment == .detached and waiter.runtime.close_thread == null) break;
    }
    const id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    const task = control.testTask(id).?;
    _ = try runPreparedTask(&control, id, .{ .text = "Preserve this context while changing connection." });
    try waitCheckpointRecord(&control, &barrier.persistence);
    var baseline_settled = wake_loop.begin();
    while (true) : (try baseline_settled.next()) {
        try wake_loop.drain(&control);
        if (task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
    }
    fake_core.setRestoredLogicalId(task.durable.checkpoint.?.session.logical_session_id);
    fake_core.setRestoreHistory(1, 0);
    _ = try control.selectTaskModel(id, .{
        .expected_selection_revision = task.durable.model_intent.?.revision,
        .target = target.model,
        .expected_source_generation = ready.source_generation,
        .expected_catalog_generation = ready.catalog_generation,
    });
    fake_core.armControlledRestore();
    _ = try control.restoreTaskConversation(id, task.durable.binding_epoch);
    // Passes take the restore to its target; entering the controlled
    // restore wakes nobody, so it ends this wait itself.
    var restore_started = wake_loop.begin();
    fake_core.restoreEnteredAlsoEnds(&restore_started);
    while (true) : (try restore_started.next()) {
        try wake_loop.drain(&control);
        fake_core.lock();
        const entered = fake_core.restore_entered;
        fake_core.unlock();
        if (entered) break;
    }
    barrier.hold_writer.store(true, .release);
    fake_core.releaseControlledRestore();
    var writer_started = wake_loop.begin();
    barrier.writer_entered.alsoEnds(&writer_started);
    while (true) : (try writer_started.next()) {
        try wake_loop.drain(&control);
        if (barrier.writer_entered.isMarked()) break;
    }
    try std.testing.expectEqual(.pending, task.runtime.restore_job.?.binding_commit);
    _ = try control.restoreTaskConversation(waiter_id, waiter.durable.binding_epoch);
    var waiter_completed = wake_loop.begin();
    while (true) : (try waiter_completed.next()) {
        try wake_loop.drain(&control);
        if (waiter.runtime.restore_job.?.completionReady() and wake_loop.pending.load(.acquire) == 0) break;
    }
    try std.testing.expectEqual(.not_started, waiter.runtime.restore_job.?.binding_commit);
    // Cancellation during the confirmed write must adopt durable truth and
    // reject the Session. Its failed close is the final barrier release.
    try control.stopTask(id);
    barrier.hold_close.store(true, .release);
    fake_core.lock();
    fake_core.session_destroy_probe = .{ .context = &barrier, .observe_fn = Barrier.close };
    fake_core.unlock();
    fake_core.failNextSessionDestroy();
    barrier.writer_released.store(true, .release);
    var close_started = wake_loop.begin();
    barrier.close_entered.alsoEnds(&close_started);
    while (true) : (try close_started.next()) {
        try wake_loop.drain(&control);
        if (barrier.close_entered.isMarked() and wake_loop.pending.load(.acquire) == 0) break;
    }
    try std.testing.expectEqual(.closing_candidate, task.runtime.restore_job.?.rebind.?.phase);
    try std.testing.expectEqual(.committed, task.runtime.restore_job.?.binding_commit);
    barrier.close_released.store(true, .release);
    var candidate_closed = wake_loop.beginWithoutPasses();
    while (true) : (try candidate_closed.next()) {
        if (task.runtime.close_completion.load(.acquire) != .running and wake_loop.pending.load(.acquire) != 0) break;
    }
    try wake_loop.drain(&control);
    try std.testing.expect(task.runtime.restore_job == null);
    try std.testing.expectEqual(.none, task.runtime.active_operation);
    try std.testing.expect(!task.runtime.worker_leases.hasLive());
    try std.testing.expect(task.runtime.close_failed);
    try std.testing.expectEqual(.session_poisoned, task.runtime.liveConst().?.health);
    try std.testing.expectEqual(@as(usize, 0), task.runtime.executionConst().?.secret.len);
    try std.testing.expectEqual(@as(u64, 2), task.durable.binding_epoch);
    if (waiter.runtime.restore_job) |job|
        try std.testing.expect(job.binding_commit != .not_started);
    var waiter_settled = wake_loop.begin();
    while (true) : (try waiter_settled.next()) {
        try wake_loop.drain(&control);
        if (waiter.runtime.restore_job == null and !waiter.runtime.worker_leases.hasLive()) break;
    }
    try std.testing.expect(waiter.runtime.hasAttachedSession());
    try std.testing.expectEqual(.none, waiter.runtime.active_operation);
    fake_core.lock();
    const runs = fake_core.run_calls;
    const restores = fake_core.checkpoint_restores;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), runs);
    try std.testing.expectEqual(@as(usize, 1), restores);
}

test "Task model rebind settles closing workers on shutdown, cancellation and authority loss" {
    const CloseBarrier = struct {
        stop_at: usize,
        calls: std.atomic.Value(usize) = .init(0),
        entered: fixture.Reached = .{},
        join_entered: fixture.Reached = .{},
        released: std.atomic.Value(bool) = .init(false),

        fn observeJoin(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.join_entered.mark();
        }

        fn observe(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.calls.fetchAdd(1, .acq_rel) + 1 != self.stop_at) return;
            self.entered.mark();
            while (!self.released.load(.acquire))
                std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
        }
    };
    const ShutdownRelease = struct {
        barrier: *CloseBarrier,
        cancellation: *const std.atomic.Value(bool),
        observed: bool = false,

        fn run(self: *@This()) void {
            if (self.barrier.join_entered.wait()) |_| {
                self.observed = self.cancellation.load(.acquire);
            } else |_| {}
            self.barrier.released.store(true, .release);
        }
    };
    const Exit = enum { shutdown_running, shutdown_completed, authority_lost, stopped_after_authority_loss, stopped_with_authority, rollback_authority_lost, rollback_shutdown, rollback_cleanup };
    for ([_]bool{ false, true }) |candidate| for (std.meta.tags(Exit)) |exit| {
        const authority_lost = exit == .authority_lost or exit == .stopped_after_authority_loss;
        const during_rollback = exit == .rollback_authority_lost or exit == .rollback_shutdown or exit == .rollback_cleanup;
        if ((candidate and authority_lost) or (!candidate and during_rollback)) continue;
        fake_core.reset();
        fake_core.setCheckpointGeneration(1);
        var wake_loop: fixture.LifecycleWakeLoop = .{};
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1, .event_ready_notifier = .{ .context = &wake_loop, .notify_fn = fixture.LifecycleWakeLoop.agentWake } });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
        defer checkpoints.deinit();
        const bytes = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
        defer std.testing.allocator.free(bytes);
        var persistence = TaskPersistenceProbe{ .storage = bytes };
        var configuration = productControlConfiguration();
        var records: product_control.TestSupport.RunLog = .{ .only = .@"task.recovery_finished" };
        configuration.log_sink = records.sink();
        configuration.change_notifier = .{ .context = &wake_loop, .wake = fixture.LifecycleWakeLoop.wake };
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = persistence.capability();
        configuration.checkpoint_store = .{ .file_store = &checkpoints };
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1, .max_runs_per_task = 3 }, configuration);
        defer control.deinit();
        var barrier = CloseBarrier{ .stop_at = if (candidate) 2 else 1 };
        control.task_runtime.test_rebind_close_join_observer = .{ .context = &barrier, .observe_fn = CloseBarrier.observeJoin };
        defer {
            barrier.released.store(true, .release);
            fake_core.lock();
            fake_core.session_destroy_probe = null;
            fake_core.unlock();
        }
        var vault: TaskModelsVault = .{};
        defer TaskModelsVault.delete(&vault, TaskModelsVault.slot) catch unreachable;
        try control.startCustomProviders(home, vault.port());
        defer control.stopCustomProviders();
        try installControlExecution(&control);
        installTwoModelCatalog(&control);
        const target = try configureTaskRebindTarget(&control);
        const ready = control.modelsView().custom_providers[0];
        var input = productControlTaskInput();
        input.workspace_root = home;
        input.trust = .explicitly_trusted;
        input.approval_mode = .manual;
        const id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        const task = control.testTask(id).?;
        const epoch = task.durable.binding_epoch;
        _ = try runPreparedTask(&control, id, .{ .text = "Keep this original context." });
        try waitCheckpointRecord(&control, &persistence);
        var baseline_settled = wake_loop.begin();
        while (true) : (try baseline_settled.next()) {
            try wake_loop.drain(&control);
            if (task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
        }
        fake_core.setRestoredLogicalId(task.durable.checkpoint.?.session.logical_session_id);
        fake_core.setRestoreHistory(1, 0);
        _ = try control.selectTaskModel(id, .{
            .expected_selection_revision = task.durable.model_intent.?.revision,
            .target = target.model,
            .expected_source_generation = ready.source_generation,
            .expected_catalog_generation = ready.catalog_generation,
        });
        fake_core.lock();
        fake_core.session_destroy_probe = .{ .context = &barrier, .observe_fn = CloseBarrier.observe };
        if (candidate) fake_core.forced_set_model_status = wire.STATUS_CORE_ERROR;
        fake_core.unlock();
        _ = try control.restoreTaskConversation(id, epoch);
        var close_started = wake_loop.begin();
        barrier.entered.alsoEnds(&close_started);
        while (true) : (try close_started.next()) {
            try wake_loop.drain(&control);
            if (barrier.entered.isMarked()) break;
        }
        try std.testing.expectEqual(@as(@TypeOf(task.runtime.restore_job.?.rebind.?.phase), if (candidate) .closing_candidate else .closing_original), task.runtime.restore_job.?.rebind.?.phase);
        try std.testing.expectEqual(@as(usize, 1), task.runtime.worker_leases.liveCount());
        try std.testing.expectEqual(.running, task.runtime.close_completion.load(.acquire));
        if (candidate) {
            try std.testing.expectEqual(.restore_rejected, task.runtime.restore_job.?.rebind.?.failure.?);
            try std.testing.expectEqual(0, records.count);
        }
        if (during_rollback) {
            // Pause the original restore after the target's setModel failed.
            // Let the original candidate finish before Control decides publication.
            fake_core.armControlledRestoreAfterCreate();
            defer fake_core.releaseControlledRestore();
            barrier.released.store(true, .release);
            // Passes take the restore to its target; entering the controlled
            // restore wakes nobody, so it ends this wait itself.
            var rollback_started = wake_loop.begin();
            fake_core.restoreEnteredAlsoEnds(&rollback_started);
            while (true) : (try rollback_started.next()) {
                try wake_loop.drain(&control);
                fake_core.lock();
                const entered = fake_core.restore_entered;
                fake_core.unlock();
                if (entered) break;
            }
            const job = task.runtime.restore_job.?;
            try std.testing.expectEqual(.restoring_original, job.rebind.?.phase);
            fake_core.releaseControlledRestore();
            var original_finished = wake_loop.beginWithoutPasses();
            while (true) : (try original_finished.next()) {
                if (job.completionReady()) break;
            }
            try std.testing.expect(job.outcome == .candidate and job.outcome.candidate.rejection == null);
            const wid = task.durable.workspace_id;
            var cleanup_vtable: lifecycle.RuntimePort.VTable = undefined;
            switch (exit) {
                .rollback_shutdown => control.shutdownExecutor(),
                .rollback_authority_lost => fixture.product_workspace.testing.setAuthorization(&control.workspace, wid, .removing),
                .rollback_cleanup => {
                    const original = &job.rebind.?.capabilities.?.original;
                    cleanup_vtable = original.agent.vtable.*;
                    cleanup_vtable.release_restore_inputs = struct {
                        fn release(ctx: ?*anyopaque, inputs: *@TypeOf(original.*)) lifecycle.Error!void {
                            const rt: *lifecycle.Runtime = @ptrCast(@alignCast(ctx.?));
                            try rt.runtimePort().releaseRestoreInputs(inputs);
                            return error.RuntimeShuttingDown;
                        }
                    }.release;
                    original.agent.vtable = &cleanup_vtable;
                },
                else => unreachable,
            }
            defer if (exit == .rollback_authority_lost) fixture.product_workspace.testing.setAuthorization(&control.workspace, wid, .available);
            var rollback_settled = wake_loop.begin();
            while (true) : (try rollback_settled.next()) {
                try wake_loop.drain(&control);
                if (task.runtime.restore_job == null and !task.runtime.hasClosingSession()) break;
            }
            const poisoned = exit == .rollback_cleanup;
            try std.testing.expectEqual(.none, std.meta.activeTag(task.runtime.active_operation));
            try std.testing.expectEqual(poisoned, control.task_runtime.recovery_poisoned);
            try std.testing.expectEqual(poisoned, task.runtime.hasAttachedSession());
            const retained: @TypeOf(task.runtime.last_restore_failure.?) = switch (exit) {
                .rollback_cleanup => .candidate_cleanup_failed,
                .rollback_shutdown => .cancelled,
                .rollback_authority_lost => .restore_rejected,
                else => unreachable,
            };
            try std.testing.expectEqual(retained, task.runtime.last_restore_failure.?);
            try std.testing.expectEqualStrings("fixture-model", task.durable.execution_model);
            try std.testing.expectEqual(epoch, task.durable.binding_epoch);
            try std.testing.expectEqual(1, records.count);
            try records.expect(0, .@"task.recovery_finished", .@"error", .{
                .mode = "checkpoint",
                .outcome = "failed",
                .recovery_poisoned = poisoned,
                .session_state = if (poisoned) @as([]const u8, "original_restored") else "detached",
                .failure = if (poisoned) @as([]const u8, "candidate_cleanup_failed") else "restore_rejected",
                .origin = "internal",
            });
            continue;
        }
        if (authority_lost or exit == .stopped_with_authority) {
            const wid = task.durable.workspace_id;
            if (authority_lost) fixture.product_workspace.testing.setAuthorization(&control.workspace, wid, .removing);
            defer if (authority_lost) fixture.product_workspace.testing.setAuthorization(&control.workspace, wid, .available);
            const stopped = exit != .authority_lost;
            if (stopped) try control.stopTask(id);
            barrier.released.store(true, .release);
            var restore_finished = wake_loop.begin();
            while (true) : (try restore_finished.next()) {
                try wake_loop.drain(&control);
                if (task.runtime.restore_job == null) break;
            }
            try std.testing.expectEqual(!authority_lost, task.runtime.hasAttachedSession());
            if (!authority_lost) {
                try std.testing.expectEqual(.none, std.meta.activeTag(task.runtime.active_operation));
                try std.testing.expectEqual(.restore_rejected, task.runtime.last_restore_failure.?);
                try std.testing.expectEqualStrings("fixture-model", task.durable.execution_model);
                try std.testing.expectEqual(epoch, task.durable.binding_epoch);
                var access = try task.runtime.acquireAccess();
                access.deinit();
            }
            try std.testing.expectEqual(1, records.count);
            try records.expect(0, .@"task.recovery_finished", if (candidate) .warn else .info, .{
                .task_id = id,
                .mode = "checkpoint",
                .session_state = if (authority_lost) @as([]const u8, "detached") else "original_restored",
                .outcome = if (candidate) @as([]const u8, "rolled_back") else if (stopped) @as([]const u8, "cancelled") else "recovery_required",
                .failure = if (candidate) @as(?[]const u8, "restore_rejected") else if (stopped) @as(?[]const u8, "cancelled") else null,
                .origin = if (candidate) @as([]const u8, "internal") else "user",
            });
            continue;
        }
        if (exit == .shutdown_completed) {
            barrier.released.store(true, .release);
            // Observe completion without consuming its queued wake.
            var close_finished = wake_loop.beginWithoutPasses();
            while (true) : (try close_finished.next()) {
                if (task.runtime.close_completion.load(.acquire) != .running) break;
            }
            control.shutdownExecutor();
        } else {
            var release = ShutdownRelease{ .barrier = &barrier, .cancellation = &task.runtime.restore_job.?.cancellation };
            const thread = try std.Thread.spawn(.{}, ShutdownRelease.run, .{&release});
            control.shutdownExecutor();
            thread.join();
            try std.testing.expect(release.observed);
        }
        // No event-loop turn follows shutdownExecutor before these assertions.
        try std.testing.expect(task.runtime.restore_job == null);
        try std.testing.expectEqual(.none, task.runtime.active_operation);
        try std.testing.expect(!task.runtime.worker_leases.hasLive());
        try std.testing.expect(task.runtime.close_thread == null);
        try std.testing.expectEqual(epoch, task.durable.binding_epoch);
        try std.testing.expect(task.durable.runs[1] == null);
        fake_core.lock();
        const restores = fake_core.checkpoint_restores;
        const runs = fake_core.run_calls;
        const destroyed = fake_core.session_destroyed;
        fake_core.unlock();
        try std.testing.expectEqual(@as(usize, if (candidate) 1 else 0), restores);
        try std.testing.expectEqual(@as(usize, 1), runs);
        try std.testing.expectEqual(@as(usize, if (candidate) 2 else 1), destroyed);
    };
}

test "detached Task restores its committed target across restart without a global default" {
    for ([_]bool{ false, true }) |has_history| for ([_]bool{ false, true }) |target_available| {
        fake_core.reset();
        fake_core.setCheckpointGeneration(1);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
        defer store.deinit();
        const storage = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
        defer std.testing.allocator.free(storage);
        var persistence = TaskPersistenceProbe{ .storage = storage };
        var configuration = productControlConfiguration();
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = persistence.capability();
        configuration.checkpoint_store = .{ .file_store = &store };
        const limits: product_control.Limits = .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1, .max_runs_per_task = 3 };
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var vault: TaskModelsVault = .{};
        defer TaskModelsVault.delete(&vault, TaskModelsVault.slot) catch unreachable;
        var first = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, configuration);
        var first_live = true;
        defer if (first_live) {
            first.stopCustomProviders();
            first.deinit();
        };
        try first.startCustomProviders(home, vault.port());
        try installControlExecution(&first);
        installTwoModelCatalog(&first);
        const probe = try configureTaskRebindTarget(&first);
        const ready = first.modelsView().custom_providers[0];
        var input = productControlTaskInput();
        input.workspace_root = home;
        input.trust = .explicitly_trusted;
        input.approval_mode = .manual;
        const id = try first.createTask(input, try product_control.TestSupport.fixtureModelSelection(&first));
        if (has_history) {
            _ = try runPreparedTask(&first, id, .{ .text = "original context survives a different protocol" });
            try waitCheckpointRecord(&first, &persistence);
        }
        const task = first.testTaskConst(id).?;
        const old_epoch = task.durable.binding_epoch;
        const workspace_id = task.durable.workspace_id;
        const selected_revision = try first.selectTaskModel(id, .{
            .target = probe.model,
            .expected_selection_revision = task.durable.model_intent.?.revision,
            .expected_source_generation = ready.source_generation,
            .expected_catalog_generation = ready.catalog_generation,
        });
        if (has_history) {
            fake_core.setRestoredLogicalId(task.durable.checkpoint.?.session.logical_session_id);
            fake_core.lock();
            fake_core.restore_last_run_id = 1;
            fake_core.unlock();
        }
        const history = try std.testing.allocator.dupe(u8, storage[0..persistence.len]);
        defer std.testing.allocator.free(history);
        first.shutdownExecutor();
        first.stopCustomProviders();
        first.deinit();
        first_live = false;
        configuration.task_persistence = persistence.capabilityRestored(history);
        var restored = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, configuration);
        defer restored.deinit();
        try restored.startCustomProviders(home, vault.port());
        defer restored.stopCustomProviders();
        _ = try configureTaskRebindTarget(&restored);
        try product_control.TestSupport.clearStoredModelPreference(&restored);
        try std.testing.expect(restored.modelsView().default_selection == null);
        try std.testing.expect(restored.newTaskAdmissionView().available);
        try std.testing.expectEqual(workspace_id, try restored.openWorkspace(input));
        try settleWorkspaceSkillQueries(&restored, workspace_id);
        const recovered = restored.testTaskConst(id).?;
        try std.testing.expectEqual(selected_revision, recovered.durable.model_intent.?.revision);
        try std.testing.expectEqual(.detached, std.meta.activeTag(recovered.runtime.attachment));
        if (!target_available) {
            const current = restored.modelsView().custom_providers[0];
            try std.testing.expect(restored.submitCustomProviderCommand(.{ .remove_custom_model = .{
                .selection = probe.model,
                .expected_provider_revision = current.provider_revision,
                .expected_catalog_generation = current.catalog_generation,
            } }).accepted);
            try std.testing.expectError(error.ExecutionUnavailable, restored.restoreTaskConversation(id, old_epoch));
            try std.testing.expectEqual(old_epoch, recovered.durable.binding_epoch);
            try std.testing.expectEqual(.detached, std.meta.activeTag(recovered.runtime.attachment));
            try std.testing.expectEqualStrings("other-model", recovered.durable.model_intent.?.model_id);
            continue;
        }
        _ = try restored.restoreTaskConversation(id, old_epoch);
        var recovered_settled = beginControlWait(&restored);
        while (true) : (try recovered_settled.next()) {
            try restored.drainAgentEvents();
            restored.syncLifecycle();
            if (recovered.runtime.restore_job == null and !recovered.runtime.worker_leases.hasLive()) break;
        }
        if (recovered.runtime.last_restore_failure) |failure| std.debug.print("detached target failed: {s}\n", .{@tagName(failure)});
        try std.testing.expect(recovered.runtime.hasAttachedSession());
        try std.testing.expectEqual(old_epoch + 1, recovered.durable.binding_epoch);
        try std.testing.expectEqualStrings("other-model", recovered.durable.execution_model);
        if (has_history) {
            try std.testing.expectEqualStrings("other-model", recovered.durable.checkpoint.?.session.model);
        } else try std.testing.expect(recovered.durable.checkpoint == null);
        const execution = recovered.runtime.executionConst().?;
        try std.testing.expectEqual(selected_revision, execution.model_intent_revision);
        try std.testing.expectEqualStrings("other-secret", execution.secret);
        try std.testing.expectEqualStrings("https://other.example.com/v1/responses", execution.base_url);
        try std.testing.expectEqual(models_contract.Protocol.openai_responses, execution.protocol);
        if (has_history) try std.testing.expectEqual(models_contract.Protocol.anthropic_messages, recovered.durable.runs[0].?.execution_protocol);
        const run_id = try runPreparedTask(&restored, id, .{ .text = "continue using my selected target" });
        try std.testing.expectEqual(@as(u64, if (has_history) 2 else 1), run_id);
        try std.testing.expect(restored.modelsView().default_selection == null);
    };
}

test "rebind approval checkpoint survives a crash after the next same-connection model Run is admitted" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(1);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer store.deinit();
    const storage = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
    defer std.testing.allocator.free(storage);
    var persistence = TaskPersistenceProbe{ .storage = storage };
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = persistence.capability();
    configuration.checkpoint_store = .{ .file_store = &store };
    const limits: product_control.Limits = .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1, .max_runs_per_task = 3 };
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var vault: TaskModelsVault = .{};
    defer TaskModelsVault.delete(&vault, TaskModelsVault.slot) catch unreachable;
    var first = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, configuration);
    var first_live = true;
    defer if (first_live) {
        fake_core.releaseControlled();
        first.stopCustomProviders();
        first.deinit();
    };
    try first.startCustomProviders(home, vault.port());
    try installControlExecution(&first);
    installTwoModelCatalog(&first);
    const target = try configureTaskRebindTarget(&first);
    const next = try configureTaskRebindModel(&first, "next-model");
    var input = productControlTaskInput();
    input.workspace_root = home;
    input.trust = .explicitly_trusted;
    input.approval_mode = .manual;
    const id = try first.createTask(input, try product_control.TestSupport.fixtureModelSelection(&first));
    const task = first.testTask(id).?;
    const workspace_id = task.durable.workspace_id;
    _ = try runPreparedTask(&first, id, .{ .text = "original context survives the crash" });
    try waitCheckpointRecord(&first, &persistence);
    var settled = beginControlWait(&first);
    while (true) : (try settled.next()) {
        first.syncLifecycle();
        if (!task.runtime.worker_leases.hasLive() and task.runtime.active_operation == .none) break;
    }

    // Switching connection exports an approval-anchored target checkpoint.
    var ready = first.modelsView().custom_providers[0];
    _ = try first.selectTaskModel(id, .{
        .expected_selection_revision = task.durable.model_intent.?.revision,
        .target = target.model,
        .expected_source_generation = ready.source_generation,
        .expected_catalog_generation = ready.catalog_generation,
    });
    fake_core.setRestoredLogicalId(task.durable.checkpoint.?.session.logical_session_id);
    fake_core.lock();
    fake_core.restore_last_run_id = 1;
    fake_core.unlock();
    const old_epoch = task.durable.binding_epoch;
    _ = try first.restoreTaskConversation(id, old_epoch);
    var rebound = beginControlWait(&first);
    while (true) : (try rebound.next()) {
        try first.drainAgentEvents();
        first.syncLifecycle();
        if (task.runtime.restore_job == null and !task.runtime.worker_leases.hasLive()) break;
    }
    if (task.runtime.last_restore_failure) |failure| std.debug.print("rebind failed: {s}\n", .{@tagName(failure)});
    try std.testing.expect(task.runtime.hasAttachedSession());
    try std.testing.expectEqual(old_epoch + 1, task.durable.binding_epoch);
    try std.testing.expectEqualStrings("other-model", task.durable.execution_model);
    try std.testing.expect(task.durable.checkpoint.?.anchor.terminal == .approval);
    try std.testing.expectEqualStrings("other-model", task.durable.checkpoint.?.session.model);

    // A same-connection selection is installed by Run admission, which
    // persists the new Task model before that Run can export a checkpoint.
    ready = first.modelsView().custom_providers[0];
    _ = try first.selectTaskModel(id, .{
        .expected_selection_revision = task.durable.model_intent.?.revision,
        .target = next.model,
        .expected_source_generation = ready.source_generation,
        .expected_catalog_generation = ready.catalog_generation,
    });
    fake_core.setSessionPlan(.controlled);
    fake_core.rearmControlled();
    try std.testing.expectEqual(@as(u64, 2), try runPreparedTask(&first, id, .{ .text = "interrupted by a crash" }));
    try waitControlSnapshot(&first, "\"currentRunPhase\":\"running\"");
    try std.testing.expectEqualStrings("next-model", task.durable.execution_model);
    try std.testing.expect(task.durable.checkpoint.?.anchor.terminal == .approval);
    try std.testing.expectEqualStrings("other-model", task.durable.checkpoint.?.session.model);
    // Restart from the admission commit, as after a crash during the Run.
    const history = try std.testing.allocator.dupe(u8, storage[0..persistence.len]);
    defer std.testing.allocator.free(history);
    try std.testing.expect(std.mem.indexOf(u8, history, "\"kind\":\"approval\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, history, "interrupted by a crash") != null);
    fake_core.releaseControlled();
    first.shutdownExecutor();
    first.stopCustomProviders();
    first.deinit();
    first_live = false;

    configuration.task_persistence = persistence.capabilityRestored(history);
    var restored = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, configuration);
    defer restored.deinit();
    try std.testing.expect(restored.history_writer.health != .degraded);
    try std.testing.expect(restored.testTaskConst(id) != null);
    try restored.startCustomProviders(home, vault.port());
    defer restored.stopCustomProviders();
    _ = try configureTaskRebindTarget(&restored);
    _ = try configureTaskRebindModel(&restored, "next-model");
    try std.testing.expectEqual(workspace_id, try restored.openWorkspace(input));
    try settleWorkspaceSkillQueries(&restored, workspace_id);
    const recovered = restored.testTaskConst(id) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.detached, std.meta.activeTag(recovered.runtime.attachment));
    try std.testing.expectEqualStrings("next-model", recovered.durable.execution_model);
    const checkpoint = recovered.durable.checkpoint.?;
    try std.testing.expect(checkpoint.anchor.terminal == .approval);
    try std.testing.expectEqualStrings("other-model", checkpoint.session.model);
    try std.testing.expectEqual(task_state.ConversationCoverage.excluded, recovered.durable.runs[1].?.coverage);

    // Core restores the recorded model before Product installs the Task model.
    fake_core.setRestoredLogicalId(checkpoint.session.logical_session_id);
    fake_core.setRestoredModel("other-model");
    fake_core.lock();
    fake_core.restore_last_run_id = 1;
    fake_core.unlock();
    _ = try restored.restoreTaskConversation(id, recovered.durable.binding_epoch);
    var recovered_settled = beginControlWait(&restored);
    while (true) : (try recovered_settled.next()) {
        try restored.drainAgentEvents();
        restored.syncLifecycle();
        if (recovered.runtime.restore_job == null and !recovered.runtime.worker_leases.hasLive()) break;
    }
    if (recovered.runtime.last_restore_failure) |failure| std.debug.print("crash recovery failed: {s}\n", .{@tagName(failure)});
    try std.testing.expect(recovered.runtime.hasAttachedSession());
    try std.testing.expectEqualStrings("next-model", recovered.durable.execution_model);
    try std.testing.expectEqualStrings("next-model", recovered.durable.checkpoint.?.session.model);
    try std.testing.expectEqualStrings("next-model", recovered.runtime.executionConst().?.model);
    try std.testing.expectEqual(@as(u64, 3), try runPreparedTask(&restored, id, .{ .text = "continue after the crash" }));
}

const runPreparedTask = fixture.runPreparedTask;

fn waitCatalogReady(
    control: *product_control.Runtime,
    workspace_id: u64,
) !product_control.CatalogProjection {
    try chooseWorkspaceSkills(control, workspace_id);
    var wait = beginControlWait(control);
    while (true) : (try wait.next()) {
        try control.drainAgentEvents();
        const projection = try control.workspaceCatalog(workspace_id);
        switch (projection.availability) {
            .ready, .degraded => return projection,
            .unavailable => return error.TestUnexpectedResult,
            .uninitialized, .loading => {},
        }
    }
}

fn waitTaskSnapshot(
    control: *product_control.Runtime,
    task_marker: []const u8,
    needle: []const u8,
) !void {
    var output: [128 * 1024]u8 = undefined;
    var wait = beginControlWait(control);
    while (true) : (try wait.next()) {
        try control.drainAgentEvents();
        const snapshot = try control.writeAggregateFixture(&output);
        if (std.mem.indexOf(u8, snapshot, task_marker)) |start| {
            if (std.mem.indexOf(u8, snapshot[start..], needle) != null) return;
        }
    }
}

fn waitSetTaskArchived(control: *product_control.Runtime, task_id: u64) !void {
    control.setTaskArchived(task_id, true) catch |err| switch (err) {
        error.TaskBusy => {
            var wait = beginControlWait(control);
            while (true) : (try wait.next()) {
                try control.drainAgentEvents();
                control.setTaskArchived(task_id, true) catch |retry| switch (retry) {
                    error.TaskBusy => continue,
                    else => return retry,
                };
                return;
            }
        },
        else => return err,
    };
}

fn waitTaskDeleted(control: *product_control.Runtime, task_id: u64) !void {
    var wait = beginControlWait(control);
    while (true) : (try wait.next()) {
        try control.drainAgentEvents();
        _ = control.taskBindingEpoch(task_id) catch |err| switch (err) {
            error.UnknownTask => return,
            else => return err,
        };
    }
}

fn waitCheckpointRecord(
    control: *product_control.Runtime,
    persistence: *TaskPersistenceProbe,
) !void {
    var output: [128 * 1024]u8 = undefined;
    var wait = beginControlWait(control);
    while (true) : (try wait.next()) {
        try control.drainAgentEvents();
        _ = try control.writeAggregateFixture(&output);
        if (persistence.len != 0 and
            std.mem.indexOf(u8, persistence.storage.?[0..persistence.len], "\"checkpoint_anchor\":\"available\"") != null)
            return;
    }
}

fn waitHistoryNeedle(
    control: *product_control.Runtime,
    persistence: *TaskPersistenceProbe,
    needle: []const u8,
) !void {
    var output: [128 * 1024]u8 = undefined;
    var wait = beginControlWait(control);
    while (true) : (try wait.next()) {
        try control.drainAgentEvents();
        _ = try control.writeAggregateFixture(&output);
        if (persistence.len != 0 and
            std.mem.indexOf(u8, persistence.storage.?[0..persistence.len], needle) != null)
            return;
    }
}

test "Product Control Task admission consumes the fixed MetaWork Agent tool surface" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        },
        productControlConfiguration(),
    );
    defer control.deinit();
    try installControlExecution(&control);
    _ = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));

    try std.testing.expect(fake_core.product_allowlist_seen);
}

test "Task permission profile is immutable and successful interactive create remembers it" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 5,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var task_persistence: TaskPersistenceProbe = .{};
    var configuration = productControlConfiguration();
    configuration.task_persistence = task_persistence.capability();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 5,
            .max_runs_per_task = 1,
        },
        configuration,
    );
    defer control.deinit();
    try installControlExecution(&control);

    const default_task = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    try std.testing.expectEqual(
        product_control.PermissionProfile.approval_required,
        try control.taskPermissionProfile(default_task),
    );
    try std.testing.expectEqual(
        product_control.PermissionInteraction.interactive,
        try control.taskPermissionInteraction(default_task),
    );
    fake_core.lock();
    const default_mode = fake_core.last_permission_mode_code;
    const default_shell = fake_core.last_shell_policy_code;
    fake_core.unlock();
    try std.testing.expectEqual(@as(?u32, wire.PERMISSION_ACCEPT_EDITS), default_mode);
    try std.testing.expectEqual(@as(?u32, wire.SHELL_UNRESTRICTED), default_shell);

    var full_access_input = productControlTaskInput();
    full_access_input.approval_mode = .full_access;
    const explicit_full_access = try control.createTask(full_access_input, try product_control.TestSupport.fixtureModelSelection(&control));
    try std.testing.expectEqual(
        product_control.PermissionProfile.full_access,
        try control.taskPermissionProfile(explicit_full_access),
    );
    try std.testing.expectEqual(
        product_control.PermissionProfile.approval_required,
        try control.taskPermissionProfile(default_task),
    );
    try std.testing.expectEqual(
        product_control.PermissionProfile.full_access,
        control.defaultPermissionProfile(),
    );
    const inherited_full_access = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    try std.testing.expectEqual(
        product_control.PermissionProfile.full_access,
        try control.taskPermissionProfile(inherited_full_access),
    );
    fake_core.lock();
    const full_access_mode = fake_core.last_permission_mode_code;
    const full_access_shell = fake_core.last_shell_policy_code;
    fake_core.unlock();
    try std.testing.expectEqual(@as(?u32, wire.PERMISSION_FULL_ACCESS), full_access_mode);
    try std.testing.expectEqual(@as(?u32, wire.SHELL_UNRESTRICTED), full_access_shell);

    var explicit_input = productControlTaskInput();
    explicit_input.approval_mode = .manual;
    const explicit_task = try control.createTask(explicit_input, try product_control.TestSupport.fixtureModelSelection(&control));
    try std.testing.expectEqual(
        product_control.PermissionProfile.approval_required,
        try control.taskPermissionProfile(explicit_task),
    );
    try std.testing.expectEqual(
        product_control.PermissionProfile.approval_required,
        control.defaultPermissionProfile(),
    );
    fake_core.lock();
    const explicit_mode = fake_core.last_permission_mode_code;
    const explicit_shell = fake_core.last_shell_policy_code;
    fake_core.unlock();
    try std.testing.expectEqual(@as(?u32, wire.PERMISSION_ACCEPT_EDITS), explicit_mode);
    try std.testing.expectEqual(@as(?u32, wire.SHELL_UNRESTRICTED), explicit_shell);

    var rejected_input = productControlTaskInput();
    rejected_input.approval_mode = .full_access;
    task_persistence.result = .failed;
    const degraded_task = try control.createTask(rejected_input, try product_control.TestSupport.fixtureModelSelection(&control));
    try std.testing.expectEqual(
        product_control.PermissionProfile.full_access,
        try control.taskPermissionProfile(degraded_task),
    );
    try std.testing.expectEqual(
        product_control.PermissionProfile.full_access,
        control.defaultPermissionProfile(),
    );

    var capacity_rejected_input = productControlTaskInput();
    capacity_rejected_input.approval_mode = .manual;
    try std.testing.expectError(
        error.SessionCapacity,
        control.createTask(capacity_rejected_input, try product_control.TestSupport.fixtureModelSelection(&control)),
    );
    try std.testing.expectEqual(
        product_control.PermissionProfile.full_access,
        control.defaultPermissionProfile(),
    );
}

test "Run checkpoint commits immutable blob before durable descriptor" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(
        std.testing.io,
        root_storage[0..root_len],
    );
    defer checkpoint_store.deinit();
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        configuration,
    );
    var control_initialized = true;
    defer if (control_initialized) control.deinit();
    try installControlExecution(&control);
    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, task_id, .{ .text = "persist checkpoint" });
    try waitCheckpointRecord(&control, &persistence);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("fixture-checkpoint", &digest, .{});
    const identity: product_task.checkpoint_store.Identity = .{
        .task_id = task_id,
        .generation = 0,
        .digest = digest,
        .byte_size = "fixture-checkpoint".len,
    };
    try checkpoint_store.verify(identity);
    const history = persistence_storage[0..persistence.len];
    try std.testing.expect(std.mem.indexOf(u8, history, "\"generation\":0") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        history,
        "\"logical_session_id\":\"000000000000000000000001\"",
    ) != null);

    // The checkpoint is committed while the Run's worker still holds the
    // Task's leases; with a checkpoint store, compaction waits for them.
    // Compact once the Task offers it.
    try waitControlSnapshot(&control, "\"compactBlocker\":null");
    fake_core.setCheckpointGeneration(1);
    _ = try control.compactTaskAtBinding(
        task_id,
        try control.taskBindingEpoch(task_id),
    );
    try waitHistoryNeedle(
        &control,
        &persistence,
        "\"terminal\":{\"kind\":\"compact\",\"id\":1}",
    );
    const compact_identity: product_task.checkpoint_store.Identity = .{
        .task_id = task_id,
        .generation = 1,
        .digest = digest,
        .byte_size = "fixture-checkpoint".len,
    };
    try checkpoint_store.verify(compact_identity);
    try std.testing.expectError(error.BlobMissing, checkpoint_store.verify(identity));

    // So is the compaction's terminal, and a Run waits for the same leases
    // (a pending checkpoint mutation).
    const task = control.testTask(task_id).?;
    var released = beginControlWait(&control);
    while (true) : (try released.next()) {
        try control.drainAgentEvents();
        if (!task.runtime.worker_leases.hasLive()) break;
    }
    fake_core.setCheckpointGeneration(2);
    _ = try runPreparedTask(&control, task_id, .{ .text = "checkpoint after compact" });
    try waitHistoryNeedle(
        &control,
        &persistence,
        "\"terminal\":{\"kind\":\"run\",\"id\":2}",
    );
    const post_compact_run_identity: product_task.checkpoint_store.Identity = .{
        .task_id = task_id,
        .generation = 2,
        .digest = digest,
        .byte_size = "fixture-checkpoint".len,
    };
    try checkpoint_store.verify(post_compact_run_identity);
    try std.testing.expectError(error.BlobMissing, checkpoint_store.verify(compact_identity));
    const post_compact_history = persistence_storage[0..persistence.len];
    try std.testing.expect(std.mem.indexOf(
        u8,
        post_compact_history,
        "\"coverage\":\"pending\"",
    ) == null);
    try std.testing.expectEqual(
        @as(usize, 3),
        std.mem.count(u8, post_compact_history, "\"coverage\":\"covered\""),
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        post_compact_history,
        "\"last_run_id\":2,\"last_compact_id\":1",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        post_compact_history,
        "\"terminal\":{\"kind\":\"run\",\"id\":2}",
    ) != null);

    control.deinit();
    control_initialized = false;
    const restart_history = try std.testing.allocator.dupe(
        u8,
        persistence_storage[0..persistence.len],
    );
    defer std.testing.allocator.free(restart_history);
    const digest_hex = std.fmt.bytesToHex(digest, .lower);
    var blob_path_storage: [160]u8 = undefined;
    const blob_path = try std.fmt.bufPrint(
        &blob_path_storage,
        "{d}/2-{s}.ckpt",
        .{ task_id, digest_hex },
    );
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = blob_path,
        .data = "corrupt-checkpoint",
    });
    var restart_configuration = productControlConfiguration();
    restart_configuration.task_persistence = persistence.capabilityRestored(restart_history);
    restart_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var restored = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        restart_configuration,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        persistence_storage[0..persistence.len],
        "\"checkpoint\":null,\"checkpoint_anchor\":\"blob_mismatch\"",
    ) != null);
    try std.testing.expectError(error.BlobMissing, checkpoint_store.verify(post_compact_run_identity));
    restored.deinit();

    {
        var replacement_writer = try checkpoint_store.begin(task_id, 1024);
        defer replacement_writer.deinit();
        try replacement_writer.write("fixture-checkpoint");
        _ = try replacement_writer.commit(2, digest, "fixture-checkpoint".len);
    }
    checkpoint_store.delete(post_compact_run_identity);
    var missing_configuration = productControlConfiguration();
    missing_configuration.task_persistence = persistence.capabilityRestored(restart_history);
    missing_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var missing_restored = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        missing_configuration,
    );
    defer missing_restored.deinit();
    try std.testing.expect(std.mem.indexOf(
        u8,
        persistence_storage[0..persistence.len],
        "\"checkpoint\":null,\"checkpoint_anchor\":\"blob_missing\"",
    ) != null);
    fake_core.lock();
    const session_count = fake_core.session_created;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), session_count);
}

test "restart recovery revalidates live authority and continues the same Conversation" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(1);
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(
        std.testing.io,
        root_storage[0..root_len],
    );
    defer checkpoint_store.deinit();
    var skill_enablement_tmp = std.testing.tmpDir(.{});
    defer skill_enablement_tmp.cleanup();
    var skill_enablement_root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const skill_enablement_root_len = try skill_enablement_tmp.dir.realPath(
        std.testing.io,
        &skill_enablement_root_storage,
    );
    var skill_enablement_store = try product_skill.enablement.FileStore.init(
        std.testing.io,
        skill_enablement_root_storage[0..skill_enablement_root_len],
    );
    defer skill_enablement_store.deinit();
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };

    var runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    var runtime_live = true;
    defer if (runtime_live) {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    };
    var first_configuration = productControlConfiguration();
    first_configuration.directories.canonical_user_home = home;
    first_configuration.task_persistence = persistence.capability();
    first_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    first_configuration.skill_enablement = .{ .file_store = &skill_enablement_store };
    var first = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 3,
        },
        first_configuration,
    );
    var first_control_live = true;
    defer if (first_control_live) first.deinit();
    try installControlExecutionGeneration(&first, 1);
    const workspace_id = try first.openWorkspace(productControlTaskInput());
    var catalog = try waitCatalogReady(&first, workspace_id);
    _ = try first.setSkillEnabled(.{
        .scope = .{ .project = .{
            .workspace_id = workspace_id,
            .expected_workspace_epoch = try first.workspaceEpoch(workspace_id),
        } },
        .skill_policy_key = "review",
        .state = .disabled,
        .expected_catalog_revision = catalog.revision,
        .expected_selection_revision = catalog.selection_revision.?,
    });
    catalog = try first.workspaceCatalog(workspace_id);
    const task_id = try first.createTaskInWorkspace(workspace_id, try first.workspaceEpoch(workspace_id), try product_control.TestSupport.fixtureModelSelection(&first), catalog.revision, catalog.selection_revision, .{ .interactive = .full_access });
    try std.testing.expectEqual(
        product_control.PermissionProfile.full_access,
        try first.taskPermissionProfile(task_id),
    );
    fake_core.lock();
    const fresh_permission_mode = fake_core.last_permission_mode_code;
    const fresh_shell_policy = fake_core.last_shell_policy_code;
    fake_core.unlock();
    try std.testing.expectEqual(@as(?u32, wire.PERMISSION_FULL_ACCESS), fresh_permission_mode);
    try std.testing.expectEqual(@as(?u32, wire.SHELL_UNRESTRICTED), fresh_shell_policy);
    _ = try runPreparedTask(&first, task_id, .{ .text = "remember restart nonce" });
    try waitCheckpointRecord(&first, &persistence);
    const restart_history = try std.testing.allocator.dupe(
        u8,
        persistence_storage[0..persistence.len],
    );
    defer std.testing.allocator.free(restart_history);
    first.shutdownExecutor();
    first.deinit();
    first_control_live = false;
    try shutdownTestComposition(runtime);
    deinitTestComposition(runtime);
    runtime_live = false;
    fake_core.lock();
    fake_core.session_created = 0;
    fake_core.checkpoint_restores = 0;
    fake_core.run_calls = 0;
    fake_core.credential_seen = false;
    fake_core.restore_last_run_id = 1;
    fake_core.restore_last_compact_id = 0;
    fake_core.unlock();
    const restored_enablement = (try skill_enablement_store.loadAlloc(
        std.testing.allocator,
    )) orelse return error.TestExpectedEqual;
    defer std.testing.allocator.free(restored_enablement);
    runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    runtime_live = true;
    var records: product_control.TestSupport.RunLog = .{ .only = .@"task.recovery_finished" };
    var second_configuration = productControlConfiguration();
    second_configuration.log_sink = records.sink();
    var clock_ms: u64 = 1000;
    second_configuration.run_clock = .{ .context = &clock_ms, .now_ms_fn = readOperationClock };
    second_configuration.directories.canonical_user_home = home;
    second_configuration.task_persistence = persistence.capabilityRestored(restart_history);
    second_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    second_configuration.skill_enablement = .{
        .file_store = &skill_enablement_store,
        .restored_bytes = restored_enablement,
    };
    var restored = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 3,
        },
        second_configuration,
    );
    var restored_live = true;
    defer if (restored_live) restored.deinit();
    try installControlExecutionGeneration(&restored, 2);
    // A persisted manual Workspace deliberately restarts without authority.
    // Reopening it models the user's explicit reauthorization action.
    try std.testing.expectEqual(
        workspace_id,
        try restored.openWorkspace(productControlTaskInput()),
    );
    _ = try waitCatalogReady(&restored, workspace_id);
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"continuationRecoveryAvailable\":true",
    );
    fake_core.forceNextCheckpointRestoreStatus(wire.STATUS_CHECKPOINT_CORRUPT);
    _ = try restored.restoreTaskConversation(
        task_id,
        try restored.taskBindingEpoch(task_id),
    );
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"continuationUnavailableReason\":\"session_recovery_failed\"",
    );
    try std.testing.expectEqual(1, records.count);
    try std.testing.expect(!restored.testTask(task_id).?.runtime.hasAttachedSession());
    try records.expect(0, .@"task.recovery_finished", .@"error", .{ .task_id = task_id, .attempt_seq = 1, .mode = "checkpoint", .session_state = "detached", .outcome = "failed", .failure = "restore_rejected", .origin = "internal" });
    fake_core.armControlledRestoreAfterCreate();
    defer fake_core.releaseControlledRestore();
    fake_core.lock();
    const restores_before_execution_replacement = fake_core.checkpoint_restores;
    const sessions_destroyed_before_execution_replacement = fake_core.session_destroyed;
    fake_core.unlock();
    records.only = .@"task.recovery_started";
    _ = try restored.restoreTaskConversation(
        task_id,
        try restored.taskBindingEpoch(task_id),
    );
    fake_core.waitUntilRestoreEntered();
    // While the restore has not returned, its start is already on record.
    try std.testing.expectEqual(2, records.count);
    try records.expect(1, .@"task.recovery_started", .info, .{ .task_id = task_id, .attempt_seq = 2, .mode = "checkpoint" });
    records.count = 1;
    records.only = .@"task.recovery_finished";
    installTwoModelCatalog(&restored);
    fake_core.releaseControlledRestore();
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"activeOperation\":null",
    );
    // Rejected publication hands a real candidate to the ordinary close
    // worker. Restore completion alone does not prove that worker finished.
    try waitTaskSnapshot(&restored, "\"id\":\"1\"", "\"unavailableReason\":\"runtime_detached\"");
    fake_core.lock();
    const restores_after_execution_replacement = fake_core.checkpoint_restores;
    const sessions_destroyed_after_execution_replacement = fake_core.session_destroyed;
    // FakeCore synthesizes the restored logical Session identity from this
    // counter. The stale candidate consumed and released identity 1; reset the
    // fixture generator so the next independent attempt still models the same
    // checkpoint-owned logical identity.
    fake_core.session_created = 0;
    fake_core.unlock();
    try std.testing.expectEqual(
        restores_before_execution_replacement + 1,
        restores_after_execution_replacement,
    );
    try std.testing.expectEqual(
        sessions_destroyed_before_execution_replacement + 1,
        sessions_destroyed_after_execution_replacement,
    );
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"continuationRecoveryAvailable\":true",
    );

    try std.testing.expectEqual(2, records.count);
    try std.testing.expect(!restored.testTask(task_id).?.runtime.hasAttachedSession());
    try records.expect(1, .@"task.recovery_finished", .info, .{ .task_id = task_id, .attempt_seq = 2, .mode = "checkpoint", .session_state = "detached", .outcome = "recovery_required", .authority_changed = true, .failure = null, .origin = "user" });

    fake_core.lock();
    const catalog_queries_before_restore = fake_core.catalog_queries;
    fake_core.unlock();
    fake_core.forceNextCheckpointRestoreDegraded();
    fake_core.armControlledRestore();
    _ = try restored.restoreTaskConversation(
        task_id,
        try restored.taskBindingEpoch(task_id),
    );
    fake_core.waitUntilRestoreEntered();
    try std.testing.expectError(
        error.RecoveryUnavailable,
        restored.restoreTaskConversation(
            task_id,
            try restored.taskBindingEpoch(task_id),
        ),
    );
    clock_ms += 79;
    fake_core.releaseControlledRestore();
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"activeOperation\":null",
    );
    try std.testing.expectEqual(3, records.count);
    try records.expect(2, .@"task.recovery_finished", .info, .{ .task_id = task_id, .attempt_seq = 3, .mode = "checkpoint", .session_state = "target", .outcome = "recovered", .failure = null, .origin = null, .duration_ms = 79 });
    try std.testing.expectEqual(@as(u64, 2), try restored.taskBindingEpoch(task_id));
    try std.testing.expectEqual(@as(u64, 2), restored.testTask(task_id).?.durable.checkpoint.?.anchor.binding_epoch);
    try std.testing.expectEqual(
        product_control.PermissionProfile.full_access,
        try restored.taskPermissionProfile(task_id),
    );
    fake_core.lock();
    const restored_permission_mode = fake_core.last_permission_mode_code;
    const restored_shell_policy = fake_core.last_shell_policy_code;
    fake_core.unlock();
    try std.testing.expectEqual(@as(?u32, wire.PERMISSION_FULL_ACCESS), restored_permission_mode);
    try std.testing.expectEqual(@as(?u32, wire.SHELL_UNRESTRICTED), restored_shell_policy);
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"restorePermission\":{\"restoredRules\":\"0\",\"invalidatedRules\":\"1\"}",
    );
    const restore_report = restored.testTaskSlots()[0].?.runtime.last_restore_report.?;
    try std.testing.expectEqual(@as(@TypeOf(restore_report.health), .degraded), restore_report.health);
    try std.testing.expectEqual(@as(u32, 1), restore_report.invalidated_skill_authority);
    try std.testing.expectEqual(@as(u32, 1), restore_report.invalidated_permission_rules);
    try std.testing.expectEqual(@as(u32, 1), restore_report.invalidated_mcp_bindings);
    const unbound_catalog = try restored.taskCatalog(task_id);
    try std.testing.expectEqual(
        product_control.CatalogAvailability.uninitialized,
        unbound_catalog.availability,
    );
    fake_core.lock();
    const catalog_queries_after_restore = fake_core.catalog_queries;
    fake_core.unlock();
    try std.testing.expectEqual(catalog_queries_before_restore, catalog_queries_after_restore);
    try restored.refreshTaskCatalog(
        task_id,
        try restored.taskBindingEpoch(task_id),
    );
    const restored_catalog = try restored.taskCatalog(task_id);
    try std.testing.expectEqual(@as(?u64, 2), restored_catalog.selection_revision);
    try std.testing.expect(!restored_catalog.skills[0].enabled);
    try std.testing.expectError(
        error.SkillUnavailable,
        restored.runTask(task_id, .{ .skill = .{
            .skill_id = fixture.fixture_skill_id,
            .catalog_revision = restored_catalog.revision,
            .selection_revision = restored_catalog.selection_revision.?,
            .argument_values = &.{},
        } }),
    );
    try std.testing.expectEqual(@as(usize, 17), fake_core.last_restored_allowed_tool_count);
    const restored_tools = fake_core.last_restored_allowed_tool_names[0..fake_core.last_restored_allowed_tool_count];
    for ([_][]const u8{ "ViewImage", "LoadOfficeDependencies" }) |expected| for (restored_tools) |name| {
        if (std.mem.eql(u8, std.mem.sliceTo(&name, 0), expected)) break;
    } else return error.TestExpectedEqual;

    _ = try runPreparedTask(&restored, task_id, .{ .text = "continue after restart" });
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"2\",\"conversationCoverage\":\"included\",\"phase\":\"completed\"",
        "\"outcome\":\"completed\"",
    );
    fake_core.lock();
    const restore_calls = fake_core.checkpoint_restores;
    const run_calls = fake_core.run_calls;
    const credential_seen = fake_core.credential_seen;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 3), restore_calls);
    try std.testing.expectEqual(@as(usize, 1), run_calls);
    try std.testing.expect(credential_seen);

    restored.shutdownExecutor();
    restored.deinit();
    restored_live = false;
    try shutdownTestComposition(runtime);
    deinitTestComposition(runtime);
    runtime_live = false;

    runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    runtime_live = true;

    var third_configuration = productControlConfiguration();
    third_configuration.directories.canonical_user_home = home;
    third_configuration.task_persistence = persistence.capabilityRestored(restart_history);
    third_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    third_configuration.skill_enablement = .{
        .file_store = &skill_enablement_store,
        .restored_bytes = restored_enablement,
    };
    var shutdown_restore = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 3,
        },
        third_configuration,
    );
    var shutdown_restore_live = true;
    defer if (shutdown_restore_live) shutdown_restore.deinit();
    try installControlExecutionGeneration(&shutdown_restore, 2);
    try std.testing.expectEqual(
        workspace_id,
        try shutdown_restore.openWorkspace(productControlTaskInput()),
    );
    _ = try waitCatalogReady(&shutdown_restore, workspace_id);
    try waitTaskSnapshot(
        &shutdown_restore,
        "\"id\":\"1\"",
        "\"continuationRecoveryAvailable\":true",
    );

    fake_core.armControlledRestore();
    _ = try shutdown_restore.restoreTaskConversation(
        task_id,
        try shutdown_restore.taskBindingEpoch(task_id),
    );
    fake_core.waitUntilRestoreEntered();
    var shutdown_context = ShutdownContext{ .control = &shutdown_restore };
    const shutdown_thread = try std.Thread.spawn(
        .{},
        ShutdownContext.run,
        .{&shutdown_context},
    );
    var shutdown_joined = false;
    defer if (!shutdown_joined) {
        fake_core.releaseControlledRestore();
        shutdown_thread.join();
    };
    for (0..10_000) |_| {
        if (shutdown_restore.testRestoreCancellationRequested(task_id)) break;
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    } else return error.TestUnexpectedResult;
    fake_core.releaseControlledRestore();
    shutdown_thread.join();
    shutdown_joined = true;
    var shutdown_snapshot_storage: [128 * 1024]u8 = undefined;
    const shutdown_snapshot = try shutdown_restore.writeAggregateFixture(
        &shutdown_snapshot_storage,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, shutdown_snapshot, "\"kind\":\"restore\"") == null,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            shutdown_snapshot,
            "\"continuationRecoveryAvailable\":false",
        ) != null,
    );

    shutdown_restore.deinit();
    shutdown_restore_live = false;
    try shutdownTestComposition(runtime);
    deinitTestComposition(runtime);
    runtime_live = false;

    runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    runtime_live = true;
    var invalidation_configuration = productControlConfiguration();
    invalidation_configuration.directories.canonical_user_home = home;
    invalidation_configuration.task_persistence =
        persistence.capabilityRestored(restart_history);
    invalidation_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    invalidation_configuration.skill_enablement = .{
        .file_store = &skill_enablement_store,
        .restored_bytes = restored_enablement,
    };
    var workspace_invalidation = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 3,
        },
        invalidation_configuration,
    );
    defer workspace_invalidation.deinit();
    try installControlExecutionGeneration(&workspace_invalidation, 2);
    try std.testing.expectEqual(
        workspace_id,
        try workspace_invalidation.openWorkspace(productControlTaskInput()),
    );
    _ = try waitCatalogReady(&workspace_invalidation, workspace_id);
    try waitTaskSnapshot(
        &workspace_invalidation,
        "\"id\":\"1\"",
        "\"continuationRecoveryAvailable\":true",
    );

    fake_core.armControlledRestoreAfterCreate();
    fake_core.lock();
    const restores_before_workspace_removal = fake_core.checkpoint_restores;
    const sessions_destroyed_before_workspace_removal = fake_core.session_destroyed;
    fake_core.unlock();
    _ = try workspace_invalidation.restoreTaskConversation(
        task_id,
        try workspace_invalidation.taskBindingEpoch(task_id),
    );
    fake_core.waitUntilRestoreEntered();
    try workspace_invalidation.removeWorkspace(workspace_id);
    fake_core.releaseControlledRestore();
    try waitTaskSnapshot(
        &workspace_invalidation,
        "\"id\":\"1\"",
        "\"activeOperation\":null",
    );
    try waitControlSnapshot(&workspace_invalidation, "\"workspaces\":[]");
    var invalidation_snapshot_storage: [128 * 1024]u8 = undefined;
    const invalidation_snapshot = try workspace_invalidation.writeAggregateFixture(
        &invalidation_snapshot_storage,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        invalidation_snapshot,
        "\"continuationAvailable\":true",
    ) == null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        invalidation_snapshot,
        "\"continuationRecoveryAvailable\":false",
    ) != null);
    fake_core.lock();
    const restores_after_workspace_removal = fake_core.checkpoint_restores;
    const sessions_destroyed_after_workspace_removal = fake_core.session_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(
        restores_before_workspace_removal + 1,
        restores_after_workspace_removal,
    );
    try std.testing.expectEqual(
        sessions_destroyed_before_workspace_removal + 1,
        sessions_destroyed_after_workspace_removal,
    );
}

test "automatic Task binding adoption survives another restart and admits a second Text Run" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(1);
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer automatic_root.deinit();
    var checkpoint_tmp = std.testing.tmpDir(.{});
    defer checkpoint_tmp.cleanup();
    var checkpoint_root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const checkpoint_root_len = try checkpoint_tmp.dir.realPath(
        std.testing.io,
        &checkpoint_root_storage,
    );
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(
        std.testing.io,
        checkpoint_root_storage[0..checkpoint_root_len],
    );
    defer checkpoint_store.deinit();
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };

    var runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    var runtime_live = true;
    defer if (runtime_live) {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    };
    var first_configuration = productControlConfiguration();
    first_configuration.directories.canonical_user_home = home;
    first_configuration.directories.testing_automatic_workspace_root = &automatic_root;
    first_configuration.task_persistence = persistence.capability();
    first_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var first = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        first_configuration,
    );
    var first_live = true;
    defer if (first_live) first.deinit();
    try installControlExecutionGeneration(&first, 1);
    const task_id = try first.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&first), null, null, .{ .interactive = null });
    try waitInitialTaskCatalog(&first, task_id);
    _ = try runPreparedTask(&first, task_id, .{ .text = "automatic first run" });
    try waitCheckpointRecord(&first, &persistence);
    const restart_history = try std.testing.allocator.dupe(
        u8,
        persistence_storage[0..persistence.len],
    );
    defer std.testing.allocator.free(restart_history);
    first.shutdownExecutor();
    first.deinit();
    first_live = false;
    try shutdownTestComposition(runtime);
    deinitTestComposition(runtime);
    runtime_live = false;

    fake_core.lock();
    fake_core.session_created = 0;
    fake_core.checkpoint_restores = 0;
    fake_core.run_calls = 0;
    fake_core.restore_last_run_id = 1;
    fake_core.restore_last_compact_id = 0;
    fake_core.unlock();
    runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    runtime_live = true;
    var restored_automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer restored_automatic_root.deinit();
    var second_configuration = productControlConfiguration();
    second_configuration.directories.canonical_user_home = home;
    second_configuration.directories.testing_automatic_workspace_root = &restored_automatic_root;
    second_configuration.task_persistence = persistence.capabilityRestored(restart_history);
    second_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var restored = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        second_configuration,
    );
    var restored_live = true;
    defer if (restored_live) restored.deinit();
    try installControlExecutionGeneration(&restored, 2);
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"continuationRecoveryAvailable\":true",
    );
    _ = try restored.restoreTaskConversation(
        task_id,
        try restored.taskBindingEpoch(task_id),
    );
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"continuationAvailable\":true",
    );
    try std.testing.expectEqual(@as(u64, 2), try restored.taskBindingEpoch(task_id));
    const adopted_history = try std.testing.allocator.dupe(
        u8,
        persistence_storage[0..persistence.len],
    );
    defer std.testing.allocator.free(adopted_history);
    restored.shutdownExecutor();
    restored.deinit();
    restored_live = false;
    try shutdownTestComposition(runtime);
    deinitTestComposition(runtime);
    runtime_live = false;

    fake_core.lock();
    fake_core.session_created = 0;
    fake_core.checkpoint_restores = 0;
    fake_core.run_calls = 0;
    fake_core.restore_last_run_id = 1;
    fake_core.restore_last_compact_id = 0;
    fake_core.unlock();
    runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    runtime_live = true;
    var continued_automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer continued_automatic_root.deinit();
    var third_configuration = productControlConfiguration();
    third_configuration.directories.canonical_user_home = home;
    third_configuration.directories.testing_automatic_workspace_root = &continued_automatic_root;
    third_configuration.task_persistence = persistence.capabilityRestored(adopted_history);
    third_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var continued = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        third_configuration,
    );
    var continued_live = true;
    defer if (continued_live) continued.deinit();
    try installControlExecutionGeneration(&continued, 2);
    try waitTaskSnapshot(
        &continued,
        "\"id\":\"1\"",
        "\"continuationRecoveryAvailable\":true",
    );
    _ = try continued.restoreTaskConversation(
        task_id,
        try continued.taskBindingEpoch(task_id),
    );
    try waitTaskSnapshot(
        &continued,
        "\"id\":\"1\"",
        "\"continuationAvailable\":true",
    );
    try std.testing.expectEqual(@as(u64, 3), try continued.taskBindingEpoch(task_id));
    try waitInitialTaskCatalog(&continued, task_id);
    try std.testing.expectEqual(
        product_control.CatalogAvailability.unavailable,
        (try continued.taskCatalog(task_id)).availability,
    );
    _ = try runPreparedTask(&continued, task_id, .{ .text = "automatic second run" });
    try waitTaskSnapshot(
        &continued,
        "\"id\":\"2\",\"conversationCoverage\":\"included\",\"phase\":\"completed\"",
        "\"outcome\":\"completed\"",
    );
    fake_core.lock();
    const restores = fake_core.checkpoint_restores;
    const runs = fake_core.run_calls;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), restores);
    try std.testing.expectEqual(@as(usize, 1), runs);

    continued.shutdownExecutor();
    continued.deinit();
    continued_live = false;
    try shutdownTestComposition(runtime);
    deinitTestComposition(runtime);
    runtime_live = false;
}

fn composerSkillVersion(control: *product_control.Runtime) !u64 {
    var output: [256 * 1024]u8 = undefined;
    const bytes = try control.writeViewFixture(&output, .{});
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    const capabilities = parsed.value.object.get("context").?.object.get("capabilities").?;
    return std.fmt.parseInt(u64, capabilities.object.get("composerSkillVersion").?.string, 10);
}

fn expectReadyComposerSkills(control: *product_control.Runtime, scope: product_control.Runtime.SkillReadScope) !void {
    var output: [128 * 1024]u8 = undefined;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, try control.readSkillScope(.composer, scope, &output), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("available").?.bool);
    const availability = parsed.value.object.get("catalog").?.object.get("availability").?.string;
    try std.testing.expect(std.mem.eql(u8, availability, "ready") or std.mem.eql(u8, availability, "degraded"));
}

fn skillTestUnixMs(_: ?*anyopaque) ?u64 {
    return 1_800_000_000_000;
}

fn installReviewSkill(control: *product_control.Runtime) !product_skill.management.InstallId {
    var source = std.testing.tmpDir(.{});
    defer source.cleanup();
    try source.dir.writeFile(std.testing.io, .{ .sub_path = "SKILL.md", .data = "---\nname: review\ndescription: Review one target\n---\nReview the target.\n" });
    const path = try source.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const prepared = try control.prepareSkillImport(path, .local_directory, .{ .scope = .personal });
    try control.preflightSkillImport(prepared.id, prepared.revision, prepared.effect);
    return (try control.commitSkillImport(prepared.id, prepared.revision, prepared.effect)).install_id;
}

fn selectedCatalog(control: *product_control.Runtime, scope: product_control.Runtime.SkillReadScope) !product_control.CatalogProjection {
    return switch ((try control.selectSkillScope(.composer, scope)).?) {
        .unavailable => error.UnavailableComposerScope,
        .available => |catalog| catalog,
    };
}

test "personal Skill installation and removal refresh the subscribed Composer catalog" {
    const runtime = try lifecycle.Runtime.init(std.testing.io, std.testing.allocator, .{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    var home_dir = std.testing.tmpDir(.{});
    defer home_dir.cleanup();
    const home = try home_dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, home);
    defer automatic_root.deinit();
    var management: product_skill.management.FileStore = .{ .io = std.testing.io, .dir = home_dir.dir };
    var enablement: product_skill.enablement.FileStore = .{ .io = std.testing.io, .dir = home_dir.dir };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{}, .{
        .change_notifier = default_change_notifier,
        .directories = .{ .canonical_user_home = home, .testing_automatic_workspace_root = &automatic_root },
        .skill_enablement = .{ .file_store = &enablement },
        .skill_management = .{ .file_store = &management, .staging_root = home },
        .run_clock = .{ .now_unix_ms_fn = skillTestUnixMs },
    });
    defer control.deinit();
    var probe: WorkspaceSkillQueryProbe = .{};
    probe.attach(&control);
    try installControlExecution(&control);
    var manual_dir = std.testing.tmpDir(.{});
    defer manual_dir.cleanup();
    const manual_path = try manual_dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(manual_path);
    const manual = try control.openWorkspace(.{ .workspace_root = manual_path, .trust = .explicitly_trusted });
    const task = try control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    try waitInitialTaskCatalog(&control, task);
    const automatic = try control.taskWorkspaceId(task);
    var work = try std.Io.Dir.openDirAbsolute(std.testing.io, control.workspace.facts(automatic).?.canonical_root, .{});
    defer work.close(std.testing.io);
    try work.createDirPath(std.testing.io, ".agents/skills/local-only");
    try work.writeFile(std.testing.io, .{ .sub_path = ".agents/skills/local-only/SKILL.md", .data = "---\nname: local-only\ndescription: Workspace file\n---\nLocal only.\n" });
    const Scope = product_control.Runtime.SkillReadScope;
    const manual_scope: Scope = .{ .project = .{ .workspace_id = manual, .workspace_epoch = try control.workspaceEpoch(manual) } };
    const automatic_scope: Scope = .{ .project = .{ .workspace_id = automatic, .workspace_epoch = try control.workspaceEpoch(automatic) } };
    for ([_]Scope{ .personal, manual_scope, automatic_scope }) |scope| {
        const id = if (scope == .project) scope.project.workspace_id else manual;
        _ = try selectedCatalog(&control, scope);
        try settleWorkspaceSkillQueries(&control, id);
        const before = try composerSkillVersion(&control);
        const installed = try installReviewSkill(&control);
        try settleWorkspaceSkillQueries(&control, id);
        const after = try composerSkillVersion(&control);
        try std.testing.expect(before != after);
        const added = try selectedCatalog(&control, scope);
        var found = false;
        for (added.skills) |skill| {
            if (skill.enabled and std.mem.eql(u8, skill.invocation_name, "review")) found = true;
            try std.testing.expect(!skill.enabled or !std.mem.eql(u8, skill.invocation_name, "local-only"));
        }
        try std.testing.expect(found);
        // Updating the next-turn candidates leaves the Session's binding alone.
        for ((try control.taskCatalog(task)).skills) |pinned|
            try std.testing.expect(!std.mem.eql(u8, pinned.invocation_name, "review"));
        _ = try control.uninstallSkill(installed);
        try settleWorkspaceSkillQueries(&control, id);
        try std.testing.expect(try composerSkillVersion(&control) != after);
        const removed = try selectedCatalog(&control, scope);
        for (removed.skills) |skill| try std.testing.expect(!std.mem.eql(u8, skill.invocation_name, "review"));
    }
    // The management reader holds the old Manual result while the Composer is closed.
    _ = try control.selectSkillScope(.management, manual_scope);
    try settleWorkspaceSkillQueries(&control, manual);
    _ = try control.selectSkillScope(.composer, null);
    const queries = probe.queries.load(.acquire);
    _ = try installReviewSkill(&control);
    try settleWorkspaceSkillQueries(&control, manual);
    try std.testing.expectEqual(queries, probe.queries.load(.acquire));
    _ = try selectedCatalog(&control, manual_scope);
    try settleWorkspaceSkillQueries(&control, manual);
    const reopened = try selectedCatalog(&control, manual_scope);
    for (reopened.skills) |skill| {
        if (skill.enabled and std.mem.eql(u8, skill.invocation_name, "review")) break;
    } else return error.MissingInstalledSkill;
}

test "Automatic catalog read of a restarted Task precedes Session recovery" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(1);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var checkpoint_tmp = std.testing.tmpDir(.{});
    defer checkpoint_tmp.cleanup();
    const checkpoint_root = try checkpoint_tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(checkpoint_root);
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(std.testing.io, checkpoint_root);
    defer checkpoint_store.deinit();
    const history = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
    defer std.testing.allocator.free(history);
    var persistence: TaskPersistenceProbe = .{ .storage = history };
    const limits: product_control.Limits = .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1, .max_runs_per_task = 2 };

    var task_id: u64 = undefined;
    var restart_history: []u8 = &.{};
    defer std.testing.allocator.free(restart_history);
    {
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, home);
        defer automatic_root.deinit();
        var configuration = productControlConfiguration();
        configuration.directories.canonical_user_home = home;
        configuration.directories.testing_automatic_workspace_root = &automatic_root;
        configuration.task_persistence = persistence.capability();
        configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
        var first = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, configuration);
        defer first.deinit();
        try installControlExecutionGeneration(&first, 1);
        task_id = try first.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&first), null, null, .{ .interactive = null });
        try waitInitialTaskCatalog(&first, task_id);
        _ = try runPreparedTask(&first, task_id, .{ .text = "automatic first run" });
        try waitCheckpointRecord(&first, &persistence);
        restart_history = try std.testing.allocator.dupe(u8, history[0..persistence.len]);
        first.shutdownExecutor();
    }

    fake_core.lock();
    fake_core.session_created = 0;
    fake_core.checkpoint_restores = 0;
    fake_core.run_calls = 0;
    fake_core.restore_last_run_id = 1;
    fake_core.restore_last_compact_id = 0;
    fake_core.unlock();
    const restarted = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(restarted) catch unreachable;
        deinitTestComposition(restarted);
    }
    var restored_automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, home);
    defer restored_automatic_root.deinit();
    var enablement_store = try product_skill.enablement.FileStore.init(std.testing.io, home);
    defer enablement_store.deinit();
    var management: product_skill.management.FileStore = .{ .io = std.testing.io, .dir = tmp.dir };
    fake_core.setCatalogPlan(.empty);
    var restored_configuration = productControlConfiguration();
    restored_configuration.directories.canonical_user_home = home;
    restored_configuration.directories.testing_automatic_workspace_root = &restored_automatic_root;
    restored_configuration.task_persistence = persistence.capabilityRestored(restart_history);
    restored_configuration.skill_management = .{ .file_store = &management, .staging_root = home };
    restored_configuration.run_clock = .{ .now_unix_ms_fn = skillTestUnixMs };
    restored_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    restored_configuration.skill_enablement = .{ .file_store = &enablement_store };
    var restored = try product_control.Runtime.init(std.testing.allocator, std.testing.io, restarted.runtimePort(), limits, restored_configuration);
    defer restored.deinit();
    try installControlExecutionGeneration(&restored, 2);
    try waitTaskSnapshot(&restored, "\"id\":\"1\"", "\"continuationRecoveryAvailable\":true");

    const workspace_id = try restored.taskWorkspaceId(task_id);
    const scope: product_control.Runtime.SkillReadScope = .{ .project = .{ .workspace_id = workspace_id, .workspace_epoch = try restored.workspaceEpoch(workspace_id) } };
    try std.testing.expect((try restored.selectSkillScope(.composer, scope)).? == .available);
    try settleWorkspaceSkillQueries(&restored, workspace_id);
    try expectReadyComposerSkills(&restored, scope);
    try std.testing.expectEqual(0, fake_core.checkpoint_restores);
    try std.testing.expectEqual(0, fake_core.session_created);
    const version = try composerSkillVersion(&restored);
    fake_core.setCatalogPlan(.personal_review);
    const installed = try installReviewSkill(&restored);
    try settleWorkspaceSkillQueries(&restored, workspace_id);
    const added = try composerSkillVersion(&restored);
    try std.testing.expect(added != version);
    try std.testing.expectEqual(1, (try selectedCatalog(&restored, scope)).skills.len);
    fake_core.setCatalogPlan(.empty);
    _ = try restored.uninstallSkill(installed);
    try settleWorkspaceSkillQueries(&restored, workspace_id);
    try std.testing.expect(try composerSkillVersion(&restored) != added);
    try std.testing.expectEqual(0, (try selectedCatalog(&restored, scope)).skills.len);
    fake_core.setCatalogPlan(.personal_review);
    _ = try installReviewSkill(&restored);
    try settleWorkspaceSkillQueries(&restored, workspace_id);
    const catalog = try selectedCatalog(&restored, scope);
    try std.testing.expectEqual(1, catalog.skills.len);
    try std.testing.expect(catalog.skills[0].enabled);
    try std.testing.expectEqualStrings("review", catalog.skills[0].invocation_name);
    try std.testing.expectEqual(0, fake_core.checkpoint_restores);
    const sent = try restored.sendInput("restored-skill", task_id, .{ .skill = .{
        .skill_id = catalog.skills[0].skill_id,
        .catalog_revision = catalog.revision,
        .selection_revision = catalog.selection_revision.?,
        .argument_values = &.{ "src/main.zig", "correctness" },
    } });
    try std.testing.expectEqual(.accepted, sent.outcome);
    try waitTaskSnapshot(&restored, "\"id\":\"2\",\"conversationCoverage\":\"included\",\"phase\":\"completed\"", "\"outcome\":\"completed\"");
    try std.testing.expectEqual(1, fake_core.checkpoint_restores);
    try std.testing.expect(fake_core.skill_input_matches);
    restored.shutdownExecutor();
}

test "accepted Task deletion advances after checkpoint quiescence without a second command" {
    fake_core.reset();
    fake_core.controlNextCheckpointExport();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(
        std.testing.io,
        root_storage[0..root_len],
    );
    defer checkpoint_store.deinit();
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        configuration,
    );
    defer control.deinit();
    try installControlExecution(&control);
    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, task_id, .{ .text = "cancel checkpoint export" });
    fake_core.waitCheckpointExportEntered();
    // Product terminal publication must not wait for the same executor job's
    // controlled checkpoint export to be released.
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    const exporting_run = &control.testTask(task_id).?.durable.runs[0].?;
    try std.testing.expect(exporting_run.execution != null);
    try control.setTaskArchived(task_id, true);
    try control.deleteTask(task_id);
    try waitControlSnapshot(&control, "\"deletionStatus\":\"deleting\"");
    fake_core.releaseCheckpointExport();
    try waitTaskDeleted(&control, task_id);
}

test "definite descriptor failure preserves terminal history and leaves a recoverable orphan" {
    fake_core.reset();
    fake_core.controlNextCheckpointExport();
    var wakes: ControlWakes = .{};
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .event_ready_notifier = .{ .context = &wakes, .notify_fn = ControlWakes.eventReady },
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(
        std.testing.io,
        root_storage[0..root_len],
    );
    defer checkpoint_store.deinit();
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    configuration.change_notifier = .{ .context = &wakes, .wake = ControlWakes.changed };
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 },
        configuration,
    );
    var initialized = true;
    defer if (initialized) control.deinit();
    try installControlExecution(&control);
    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, task_id, .{ .text = "descriptor commit fails" });
    fake_core.waitCheckpointExportEntered();
    try control.drainAgentEvents();
    var snapshot: [128 * 1024]u8 = undefined;
    _ = try control.writeAggregateFixture(&snapshot);
    const terminal_commits = persistence.commits;
    persistence.result = .failed;
    fake_core.releaseCheckpointExport();
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("fixture-checkpoint", &digest, .{});
    const identity: product_task.checkpoint_store.Identity = .{
        .task_id = task_id,
        .generation = 0,
        .digest = digest,
        .byte_size = "fixture-checkpoint".len,
    };
    // The Run's worker writes the blob, publishes the descriptor and wakes
    // Control; the pass that takes it commits, and the commit fails. Nothing
    // is drained before the blob is there.
    var committed = wakes.begin();
    while (true) : (try committed.next()) {
        checkpoint_store.verify(identity) catch continue;
        try control.drainAgentEvents();
        _ = try control.writeAggregateFixture(&snapshot);
        if (persistence.commits > terminal_commits) break;
    }
    try checkpoint_store.verify(identity);
    try std.testing.expectEqual(
        product_task.testing.state_module.ConversationCoverage.pending,
        control.testTaskSlots()[0].?.durable.runs[0].?.coverage,
    );
    const durable_terminal = persistence_storage[0..persistence.len];
    try std.testing.expect(std.mem.indexOf(u8, durable_terminal, "\"phase\":\"completed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, durable_terminal, "\"checkpoint\":null") != null);

    control.deinit();
    initialized = false;
    persistence.result = .committed;
    var restart_configuration = productControlConfiguration();
    restart_configuration.task_persistence = persistence.capabilityRestored(durable_terminal);
    restart_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var restored = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 },
        restart_configuration,
    );
    defer restored.deinit();
    try std.testing.expectEqual(
        product_task.checkpoint_store.Health.ready,
        restored.checkpointStoreHealth(),
    );
    var restored_snapshot: [128 * 1024]u8 = undefined;
    const restored_json = try restored.writeAggregateFixture(&restored_snapshot);
    try std.testing.expect(std.mem.indexOf(
        u8,
        restored_json,
        "\"taskHistoryPersistenceHealth\":\"ready\"",
    ) != null);
    try std.testing.expectError(error.BlobMissing, checkpoint_store.verify(identity));
}

test "unknown descriptor commit remains retryable without freezing Product Task" {
    fake_core.reset();
    fake_core.controlNextCheckpointExport();
    var wakes: ControlWakes = .{};
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .event_ready_notifier = .{ .context = &wakes, .notify_fn = ControlWakes.eventReady },
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(
        std.testing.io,
        root_storage[0..root_len],
    );
    defer checkpoint_store.deinit();
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    configuration.change_notifier = .{ .context = &wakes, .wake = ControlWakes.changed };
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 2, .max_compacts_per_task = 1 },
        configuration,
    );
    var initialized = true;
    defer if (initialized) control.deinit();
    try installControlExecution(&control);
    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, task_id, .{ .text = "descriptor outcome is unknown" });
    fake_core.waitCheckpointExportEntered();
    try control.drainAgentEvents();
    var snapshot: [128 * 1024]u8 = undefined;
    _ = try control.writeAggregateFixture(&snapshot);
    persistence.result = .outcome_unknown;
    fake_core.releaseCheckpointExport();

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("fixture-checkpoint", &digest, .{});
    const identity: product_task.checkpoint_store.Identity = .{
        .task_id = task_id,
        .generation = 0,
        .digest = digest,
        .byte_size = "fixture-checkpoint".len,
    };
    // The Run's worker writes the blob, publishes the descriptor and wakes
    // Control; the pass that takes it commits, and the outcome is unknown.
    var exported = wakes.begin();
    while (true) : (try exported.next()) {
        try control.drainAgentEvents();
        const snapshot_json = try control.writeAggregateFixture(&snapshot);
        if (std.mem.indexOf(u8, snapshot_json, "\"taskHistoryPersistenceHealth\":\"outcome_unknown\"") != null) break;
    }
    try checkpoint_store.verify(identity);
    try std.testing.expectEqual(
        product_task.testing.state_module.ConversationCoverage.pending,
        control.testTaskSlots()[0].?.durable.runs[0].?.coverage,
    );
    try control.setTaskArchived(task_id, true);
    try control.setTaskArchived(task_id, false);
    try control.renameTask(task_id, "Still usable");
    // The writer reads the unknown write back once by itself, at once, on
    // the approval lane, and the store still answers unknown. Wait until a
    // pass has reaped that readback, so the writer waits on its timer: one
    // reaped after the timer below would back off again, and with no run
    // clock or timer here nothing would read back until the user asked.
    var first_read_back = wakes.begin();
    while (true) : (try first_read_back.next()) {
        control.syncLifecycle();
        if (persistence.readbacks.load(.acquire) != 0 and !control.task_runtime.approvalHistoryWorkerActive()) break;
    }
    try std.testing.expectEqual(@as(usize, 1), persistence.readbacks.load(.acquire));
    try std.testing.expect(control.history_writer.blocked());
    persistence.result = .committed;
    // The writer's timer comes due, and its readback decides the unknown
    // write; no command reads it back. The readback runs on the approval
    // lane and wakes Control when it is done; the writer is free once a
    // pass has reaped it.
    control.onHistoryReadbackTimer();
    var read_back = wakes.begin();
    while (true) : (try read_back.next()) {
        control.syncLifecycle();
        if (!control.history_writer.blocked()) break;
    }
    try control.renameTask(task_id, "Saved after retry");
    // The first Run's worker still has work after its descriptor, the
    // automatic title, and holds the Task's leases until it is done; a new
    // Run is refused until then. Its last wake comes after it lets them go.
    var first_run_done = wakes.begin();
    while (true) : (try first_run_done.next()) {
        try control.drainAgentEvents();
        if (!control.testTask(task_id).?.runtime.worker_leases.hasLive()) break;
    }
    fake_core.setCheckpointGeneration(1);
    const continuation_id = try runPreparedTask(&control, task_id, .{
        .text = "continue after unknown descriptor",
    });
    try std.testing.expectEqual(@as(u64, 2), continuation_id);
    try waitSetTaskArchived(&control, task_id);
    try control.setTaskArchived(task_id, false);
    // Terminal publication precedes the checkpoint worker releasing its
    // lease. Wait for that independently observable completion before asking
    // compact to mutate the same Session: the worker wakes Control once it
    // has released its leases.
    var released = wakes.begin();
    while (true) : (try released.next()) {
        try control.drainAgentEvents();
        if (!control.testTask(task_id).?.runtime.worker_leases.hasLive()) break;
    }
    const compact_id = try control.compactTaskAtBinding(task_id, 1);
    try std.testing.expectEqual(@as(u64, 1), compact_id);
    try waitTaskSnapshot(
        &control,
        "\"operationId\":\"1\"",
        "\"phase\":\"compacted\"",
    );
    const healed_snapshot = try control.writeAggregateFixture(&snapshot);
    try std.testing.expect(std.mem.indexOf(
        u8,
        healed_snapshot,
        "\"taskHistoryPersistenceHealth\":\"ready\"",
    ) != null);

    try control.setTaskArchived(task_id, true);
    try control.deleteTask(task_id);
    try waitControlSnapshot(&control, "\"tasks\":[]");

    control.deinit();
    initialized = false;
    try std.testing.expectError(error.BlobMissing, checkpoint_store.verify(identity));
}

test "recovery enqueue failure releases the job lease and remains retryable" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(1);
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    var checkpoint_tmp = std.testing.tmpDir(.{});
    defer checkpoint_tmp.cleanup();
    var checkpoint_root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const checkpoint_root_len = try checkpoint_tmp.dir.realPath(
        std.testing.io,
        &checkpoint_root_storage,
    );
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(
        std.testing.io,
        checkpoint_root_storage[0..checkpoint_root_len],
    );
    defer checkpoint_store.deinit();
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };

    var runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    var runtime_live = true;
    defer if (runtime_live) {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    };
    var first_configuration = productControlConfiguration();
    first_configuration.directories.canonical_user_home = home;
    first_configuration.task_persistence = persistence.capability();
    first_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var first = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        },
        first_configuration,
    );
    var first_live = true;
    defer if (first_live) first.deinit();
    try installControlExecution(&first);
    const task_id = try first.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&first));
    _ = try runPreparedTask(&first, task_id, .{ .text = "prepare recovery queue failure" });
    try waitCheckpointRecord(&first, &persistence);
    const restart_history = try std.testing.allocator.dupe(
        u8,
        persistence_storage[0..persistence.len],
    );
    defer std.testing.allocator.free(restart_history);
    first.shutdownExecutor();
    first.deinit();
    first_live = false;
    try shutdownTestComposition(runtime);
    deinitTestComposition(runtime);
    runtime_live = false;

    fake_core.lock();
    fake_core.session_created = 0;
    fake_core.checkpoint_restores = 0;
    fake_core.restore_last_run_id = 1;
    fake_core.restore_last_compact_id = 0;
    fake_core.unlock();
    runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 3,
    });
    runtime_live = true;
    var restart_configuration = productControlConfiguration();
    restart_configuration.directories.canonical_user_home = home;
    restart_configuration.task_persistence = persistence.capabilityRestored(restart_history);
    restart_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var restored = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 3,
            .max_runs_per_task = 1,
        },
        restart_configuration,
    );
    defer restored.deinit();
    try installControlExecution(&restored);
    const workspace_id = try restored.openWorkspace(productControlTaskInput());
    const blocker_one = try restored.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&restored));
    const blocker_two = try restored.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&restored));
    try restored.renameTask(blocker_one, "restore blocker one");
    try restored.renameTask(blocker_two, "restore blocker two");
    // Begin the second command's catalog preparation while the worker is free.
    try std.testing.expectError(error.CatalogLoading, restored.runTask(blocker_two, .{ .text = "fill recovery queue" }));
    try settleWorkspaceSkillQueries(&restored, workspace_id);
    fake_core.setSessionPlan(.controlled);
    fake_core.rearmControlled();
    var blockers_released = false;
    defer if (!blockers_released) fake_core.releaseControlled();
    _ = try runPreparedTask(&restored, blocker_one, .{ .text = "occupy recovery worker" });
    try waitTaskSnapshot(
        &restored,
        "\"title\":\"restore blocker one\"",
        "\"currentRunPhase\":\"running\"",
    );
    _ = try runPreparedTask(&restored, blocker_two, .{ .text = "fill recovery queue" });

    const revision_before_rejection = restored.currentRevision();
    try std.testing.expectError(
        error.QueueFull,
        restored.restoreTaskConversation(
            task_id,
            try restored.taskBindingEpoch(task_id),
        ),
    );
    try std.testing.expectEqual(revision_before_rejection, restored.currentRevision());
    const recovered_task = restored.testTaskSlots()[0].?;
    try std.testing.expectEqual(task_id, recovered_task.durable.id);
    try std.testing.expect(recovered_task.runtime.active_operation == .none);
    try std.testing.expect(recovered_task.runtime.restore_job == null);
    try std.testing.expectEqual(
        @as(usize, 0),
        recovered_task.runtime.worker_leases.liveCount(),
    );

    fake_core.releaseControlled();
    blockers_released = true;
    try waitTaskSnapshot(
        &restored,
        "\"title\":\"restore blocker two\"",
        "\"terminal\":{\"outcome\":\"completed\"",
    );
    try std.testing.expectEqual(
        workspace_id,
        try restored.taskWorkspaceId(task_id),
    );
    _ = try restored.restoreTaskConversation(
        task_id,
        try restored.taskBindingEpoch(task_id),
    );
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"continuationAvailable\":true",
    );
}

test "terminal drain candidate restarts without a stale active operation" {
    fake_core.reset();
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };
    var runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    var runtime_live = true;
    defer if (runtime_live) {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    };
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = persistence.capability();
    var first = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        configuration,
    );
    var first_live = true;
    defer if (first_live) first.deinit();
    try installControlExecution(&first);
    const task_id = try first.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&first));
    _ = try runPreparedTask(&first, task_id, .{ .text = "persist terminal boundary" });
    const run = &first.testTaskSlots()[0].?.durable.runs[0].?;
    var terminal_published = beginControlWait(&first);
    while (true) : (try terminal_published.next()) {
        if (product_task.testing.state_module.terminalPayload(run) != null) break;
    }
    try std.testing.expect(!run.event_stream_finalized);
    try first.drainAgentEvents();
    try std.testing.expect(run.event_stream_finalized);
    try std.testing.expect(first.testTaskSlots()[0].?.runtime.active_operation == .none);
    try std.testing.expect(std.mem.indexOf(
        u8,
        persistence_storage[0..persistence.len],
        "\"phase\":\"completed\"",
    ) != null);
    const terminal_history = try std.testing.allocator.dupe(
        u8,
        persistence_storage[0..persistence.len],
    );
    defer std.testing.allocator.free(terminal_history);

    first.shutdownExecutor();
    first.deinit();
    first_live = false;
    try shutdownTestComposition(runtime);
    deinitTestComposition(runtime);
    runtime_live = false;
    runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    runtime_live = true;
    var restart_configuration = productControlConfiguration();
    restart_configuration.directories.canonical_user_home = home;
    restart_configuration.task_persistence = persistence.capabilityRestored(terminal_history);
    var restarted = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        restart_configuration,
    );
    defer restarted.deinit();
    var snapshot_storage: [128 * 1024]u8 = undefined;
    const snapshot = try restarted.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"tasks\":[]") == null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"phase\":\"completed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"activeOperation\":null") != null);
}

test "untrusted Task history preserves checkpoint orphans without blocking a new interactive Task" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(
        std.testing.io,
        root_storage[0..root_len],
    );
    defer checkpoint_store.deinit();
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("untrusted-history-orphan", &digest, .{});
    const identity = block: {
        var writer = try checkpoint_store.begin(91, 1024);
        defer writer.deinit();
        try writer.write("untrusted-history-orphan");
        break :block try writer.commit(
            7,
            digest,
            "untrusted-history-orphan".len,
        );
    };
    var persistence = TaskPersistenceProbe{};
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capabilityRestored("{");
    configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        },
        configuration,
    );
    defer control.deinit();
    var snapshot_storage: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"taskHistoryPersistenceHealth\":\"corrupt\"",
    ) != null);
    try checkpoint_store.verify(identity);
    try installControlExecution(&control);
    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, task_id, .{ .text = "Continue without saved history" });
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    const continued = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        continued,
        "\"taskHistoryPersistenceHealth\":\"corrupt\"",
    ) != null);
    try checkpoint_store.verify(identity);
}

test "unavailable checkpoint store does not close Task admission" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var configuration = productControlConfiguration();
    configuration.checkpoint_store = .{ .open_failed = true };
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        },
        configuration,
    );
    defer control.deinit();
    try std.testing.expectEqual(
        product_task.checkpoint_store.Health.unavailable,
        control.checkpointStoreHealth(),
    );
    try installControlExecution(&control);
    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, task_id, .{ .text = "checkpoint store unavailable" });
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
    try std.testing.expectEqual(@as(usize, 0), fake_core.checkpoint_exports);
}

fn waitCatalogUnavailable(
    control: *product_control.Runtime,
    workspace_id: u64,
) !void {
    try chooseWorkspaceSkills(control, workspace_id);
    var wait = beginControlWait(control);
    while (true) : (try wait.next()) {
        try control.drainAgentEvents();
        const projection = try control.workspaceCatalog(workspace_id);
        switch (projection.availability) {
            .unavailable => return,
            .uninitialized, .loading => {},
            .ready, .degraded => return error.TestUnexpectedResult,
        }
    }
}

fn directoryEntryCount(dir: std.Io.Dir) !usize {
    const iterable = try dir.openDir(
        std.testing.io,
        ".",
        .{ .iterate = true, .follow_symlinks = false },
    );
    defer iterable.close(std.testing.io);
    var iterator = iterable.iterate();
    var count: usize = 0;
    while (try iterator.next(std.testing.io) != null) count += 1;
    return count;
}

const TestScheduleSupport = struct {
    now: u64 = 1_000,
    commit_result: product_control.SchedulePersistenceCommit = .committed,
    commits: usize = 0,
    recoveries: usize = 0,
    notification_kind: ?product_control.ScheduleNotificationKind = null,
    notification_task_id: u64 = 0,

    fn nowUnixSeconds(context: ?*anyopaque) ?u64 {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        return self.now;
    }

    fn arm(_: ?*anyopaque, _: u64) bool {
        return true;
    }

    fn cancel(_: ?*anyopaque) void {}

    fn commit(
        context: ?*anyopaque,
        bytes: []const u8,
    ) product_control.SchedulePersistenceCommit {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        std.debug.assert(bytes.len != 0);
        self.commits += 1;
        return self.commit_result;
    }

    fn recover(
        context: ?*anyopaque,
        bytes: []const u8,
    ) product_control.SchedulePersistenceCommit {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.recoveries += 1;
        return commit(context, bytes);
    }

    fn timer(self: *@This()) product_control.ScheduleTimer {
        return .{
            .context = self,
            .enabled = true,
            .now_unix_seconds = nowUnixSeconds,
            .arm = arm,
            .cancel = cancel,
        };
    }

    fn persistence(self: *@This()) product_control.SchedulePersistence {
        return .{
            .context = self,
            .enabled = true,
            .commit_fn = commit,
            .recover_fn = recover,
        };
    }

    fn persistenceRestored(
        self: *@This(),
        restored_bytes: []const u8,
    ) product_control.SchedulePersistence {
        var result = self.persistence();
        result.restored_bytes = restored_bytes;
        return result;
    }

    fn notify(
        context: ?*anyopaque,
        notification: product_control.ScheduleNotification,
    ) bool {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.notification_kind = notification.kind;
        self.notification_task_id = notification.task_id;
        return true;
    }

    fn notifier(self: *@This()) product_control.ScheduleNotifier {
        return .{
            .context = self,
            .enabled = true,
            .notify_fn = notify,
        };
    }
};

test "retired Schedule data starts empty without locking interactive Task creation" {
    for ([_]product_control.SchedulePersistenceCommit{ .committed, .failed, .environment_failed, .outcome_unknown }) |recovery| {
        fake_core.reset();
        const runtime = try createTestComposition(.{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_sessions = 1,
        });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var schedule_support: TestScheduleSupport = .{ .commit_result = recovery };
        const retired_schedule =
            "{\"schema_version\":1,\"next_id\":2,\"items\":[{\"id\":1,\"epoch\":1,\"title\":\"retired provider\",\"execution_generation\":1,\"execution_provider\":\"openai\",\"execution_model\":\"gpt-test\",\"permission_profile\":\"approval_required\",\"input\":{\"kind\":\"text\",\"text\":\"inspect\"},\"recurrence\":{\"kind\":\"once\",\"at_unix_seconds\":2},\"enabled\":true,\"health\":\"ready\",\"failure_reason\":null,\"next_run_at_unix_seconds\":2,\"occurrences\":[]}]}";
        var configuration = productControlConfiguration();
        configuration.schedule_persistence = schedule_support.persistenceRestored(retired_schedule);
        var control = try product_control.Runtime.init(
            std.testing.allocator,
            std.testing.io,
            runtime.runtimePort(),
            .{
                .worker_count = 1,
                .queue_capacity = 1,
                .max_tasks = 1,
                .max_scheduled_tasks = 1,
                .max_runs_per_task = 1,
            },
            configuration,
        );
        defer control.deinit();

        try installControlExecution(&control);
        try account_contract.validateView(control.accountView());
        try std.testing.expect(control.newTaskAdmissionView().available);
        try std.testing.expectEqual(switch (recovery) {
            .committed => product_control.SchedulePersistenceHealth.ready,
            .failed, .environment_failed => .write_failed,
            .outcome_unknown => .outcome_unknown,
        }, control.schedule.persistenceHealth());
        try std.testing.expectEqual(@as(usize, 1), schedule_support.recoveries);
        const commits_before = schedule_support.commits;
        const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
        try std.testing.expect(task_id != 0);
        try std.testing.expectEqual(commits_before, schedule_support.commits);
        for (control.schedule.store.items) |item| try std.testing.expect(item == null);
    }
}

/// The wall clock and the unattended wait timer, both under the test's hand.
const UnattendedClock = struct {
    now_unix_ms: u64 = 1_700_000_000_000,
    armed_at: ?u64 = null,
    arm_count: usize = 0,
    /// How many next arms the platform refuses.
    refuse: usize = 0,

    fn nowUnixMs(context: ?*anyopaque) ?u64 {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        return self.now_unix_ms;
    }

    /// The same clock read as boot milliseconds, for what Product times.
    fn nowMs(context: ?*anyopaque) ?u64 {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        return self.now_unix_ms - 1_700_000_000_000 + 1_000;
    }

    fn arm(context: ?*anyopaque, at: u64) bool {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.arm_count += 1;
        if (self.refuse != 0) {
            self.refuse -= 1;
            return false;
        }
        self.armed_at = at;
        return true;
    }

    fn cancel(context: ?*anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.armed_at = null;
    }

    fn timer(self: *@This()) product_control.UnattendedWaitTimer {
        return .{ .context = self, .enabled = true, .arm_at = arm, .cancel = cancel };
    }
};

/// A Control with one scheduled plan, a fixture Core raising permission
/// requests, and the wall clock and wait timer under the test's hand.
/// Initialized in place: the configuration points into it.
const ScheduledApproval = struct {
    runtime: *lifecycle.Runtime,
    tmp: std.testing.TmpDir,
    automatic_root: product_control.AutomaticWorkspaceRoot,
    schedule_support: TestScheduleSupport = .{},
    task_persistence: TaskPersistenceProbe = .{},
    clock: UnattendedClock = .{},
    approvals_announced: usize = 0,
    wakes: ControlWakes = .{},
    control: product_control.Runtime,

    const Options = struct {
        plan: fixture.Plan = .ui_wait,
        approval_mode: product_control.ApprovalMode = .manual,
        sensitive_places: []const product_control.SensitivePlace = &.{},
        /// The reviewer an auto-review plan asks, and a boot clock to time it.
        reviewer: ?*ReviewerTransport = null,
    };

    fn announce(context: ?*anyopaque, value: product_control.RunNotification) bool {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (value.kind == .needs_approval) self.approvals_announced += 1;
        return true;
    }

    fn init(self: *@This(), options: Options) !void {
        fake_core.reset();
        fake_core.setNextPlan(options.plan);
        self.wakes = .{};
        self.runtime = try createTestComposition(.{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_sessions = 2,
            .event_ready_notifier = .{ .context = &self.wakes, .notify_fn = ControlWakes.eventReady },
        });
        errdefer {
            shutdownTestComposition(self.runtime) catch unreachable;
            deinitTestComposition(self.runtime);
        }
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_len = try self.tmp.dir.realPath(std.testing.io, &root_storage);
        self.automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, root_storage[0..root_len]);
        errdefer self.automatic_root.deinit();
        self.schedule_support = .{};
        self.task_persistence = .{};
        self.clock = .{};
        self.approvals_announced = 0;
        var configuration = productControlConfiguration();
        configuration.directories.testing_automatic_workspace_root = &self.automatic_root;
        configuration.directories.sensitive_places = options.sensitive_places;
        configuration.schedule_timer = self.schedule_support.timer();
        configuration.schedule_persistence = self.schedule_support.persistence();
        configuration.schedule_notifier = self.schedule_support.notifier();
        configuration.task_persistence = self.task_persistence.capability();
        configuration.run_clock = .{ .context = &self.clock, .now_unix_ms_fn = UnattendedClock.nowUnixMs };
        if (options.reviewer) |reviewer| {
            configuration.completion_factory = .{ .context = reviewer, .create_fn = ReviewerTransport.create };
            configuration.run_clock.now_ms_fn = UnattendedClock.nowMs;
        }
        configuration.unattended_wait_timer = self.clock.timer();
        configuration.run_notifier = .{ .context = self, .enabled = true, .notify_fn = announce };
        configuration.change_notifier = .{ .context = &self.wakes, .wake = ControlWakes.changed };
        self.control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, self.runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 2,
            .max_scheduled_tasks = 1,
            .max_runs_per_task = 2,
        }, configuration);
        errdefer self.control.deinit();
        try installControlExecution(&self.control);
    }

    fn deinit(self: *@This()) void {
        self.control.deinit();
        self.automatic_root.deinit();
        self.tmp.cleanup();
        shutdownTestComposition(self.runtime) catch unreachable;
        deinitTestComposition(self.runtime);
    }

    /// Creates a one-time plan in `mode` and runs it now; the occurrence's Task.
    fn runNow(self: *@This(), mode: product_control.ApprovalMode) !u64 {
        const id = try self.control.createScheduledTask(.{
            .title = "Unattended approval",
            .model_selection = try product_control.TestSupport.fixtureModelSelection(&self.control),
            .approval_mode = mode,
            .input = "Perform an operation requiring permission",
            .recurrence = .{ .once = .{ .at_unix_seconds = 2_000 } },
        });
        return self.control.runScheduledTaskNow(id, 1);
    }

    fn unavailableCallbacks() usize {
        fake_core.lock();
        defer fake_core.unlock();
        return fake_core.ui_unavailable_callbacks;
    }

    /// Runs passes until Product has ended `count` of the Task's first
    /// Run's requests unanswered. A pass ends a request; a request the Run
    /// raises later reaches Product with the Agent's event wake.
    fn waitUnanswered(self: *@This(), task_id: u64, count: u32) !void {
        var ended = self.wakes.begin();
        while (true) : (try ended.next()) {
            try self.control.drainAgentEvents();
            if (self.control.testTask(task_id).?.durable.runs[0].?.permission_unanswered >= count) return;
        }
    }
};

// What a scheduled occurrence's trigger answers and records for each launch
// outcome, run by hand and by the timer. Pinned before PR 5 (S10) makes the
// trigger two steps: Schedule claims and registers the launch, Control
// launches once Schedule has returned and settles the result back.
test "Product ownership: what a scheduled trigger answers and records for each launch outcome (S10 table)" {
    const Setup = enum { none, sessions_full, history_fails, previous_running };
    const Row = struct {
        timer: bool,
        setup: Setup,
        expect: ?anyerror = null,
        result: []const u8,
        reason: ?[]const u8 = null,
        /// The occurrence's Task: the one this trigger started, the one still
        /// running before it, or none.
        task: enum { started, previous, none },
        health: []const u8 = "ready",
    };
    const rows = [_]Row{
        .{ .timer = false, .setup = .none, .result = "submitted", .task = .started },
        .{ .timer = false, .setup = .sessions_full, .expect = error.SessionCapacity, .result = "rejected", .reason = "task_start_failed", .task = .none, .health = "needs_attention" },
        .{ .timer = false, .setup = .history_fails, .expect = error.TaskPersistenceFailed, .result = "rejected", .reason = "task_start_failed", .task = .none, .health = "needs_attention" },
        .{ .timer = false, .setup = .previous_running, .expect = error.TaskBusy, .result = "submitted", .task = .previous },
        .{ .timer = true, .setup = .none, .result = "submitted", .task = .started },
        .{ .timer = true, .setup = .sessions_full, .result = "rejected", .reason = "task_start_failed", .task = .none, .health = "needs_attention" },
        .{ .timer = true, .setup = .history_fails, .result = "rejected", .reason = "task_start_failed", .task = .none, .health = "needs_attention" },
        .{ .timer = true, .setup = .previous_running, .result = "skipped", .reason = "previous_task_running", .task = .previous },
    };
    for (rows) |row| {
        var scenario: ScheduledApproval = undefined;
        try scenario.init(.{ .plan = .controlled });
        defer scenario.deinit();
        defer fake_core.releaseControlled();
        scenario.control.setScheduleBackgroundAvailableNoFail(true);
        const schedule_id = try scenario.control.createScheduledTask(.{
            .title = "Hourly",
            .model_selection = try product_control.TestSupport.fixtureModelSelection(&scenario.control),
            .approval_mode = .manual,
            .input = "Summarize current work",
            .recurrence = .{ .interval = .{ .start_at_unix_seconds = 2_000, .every_seconds = 3_600 } },
        });
        var previous_task: u64 = 0;
        switch (row.setup) {
            .none => {},
            // Two Tasks hold both Sessions the composition has.
            .sessions_full => for (0..2) |_| {
                _ = try scenario.control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&scenario.control), null, null, .{ .interactive = null });
            },
            .history_fails => scenario.task_persistence.result = .failed,
            .previous_running => {
                if (row.timer) {
                    scenario.schedule_support.now = 2_000;
                    scenario.control.onScheduledTaskTimer();
                    previous_task = scenario.control.schedule.store.find(schedule_id).?.last_occurrence.?.task_id;
                } else previous_task = try scenario.control.runScheduledTaskNow(schedule_id, 1);
                try waitControlSnapshot(&scenario.control, "\"currentRunPhase\":\"running\"");
            },
        }
        var started: u64 = 0;
        if (row.timer) {
            scenario.schedule_support.now = if (row.setup == .previous_running) 5_600 else 2_000;
            scenario.control.onScheduledTaskTimer();
            started = scenario.control.schedule.store.find(schedule_id).?.last_occurrence.?.task_id;
        } else if (row.expect) |expected| {
            try std.testing.expectError(expected, scenario.control.runScheduledTaskNow(schedule_id, 1));
        } else started = try scenario.control.runScheduledTaskNow(schedule_id, 1);
        const item = scenario.control.schedule.store.find(schedule_id).?;
        const occurrence = item.last_occurrence.?;
        try std.testing.expectEqualStrings(if (row.timer) "timer" else "manual", @tagName(occurrence.source));
        try std.testing.expectEqualStrings(row.result, @tagName(occurrence.result));
        if (row.reason) |reason| try std.testing.expectEqualStrings(reason, @tagName(occurrence.reason.?)) else try std.testing.expect(occurrence.reason == null);
        switch (row.task) {
            .started => {
                try std.testing.expect(started != 0);
                try std.testing.expectEqual(started, occurrence.task_id);
                try std.testing.expect(scenario.control.testTask(started) != null);
            },
            .previous => try std.testing.expectEqual(previous_task, occurrence.task_id),
            .none => try std.testing.expectEqual(@as(u64, 0), occurrence.task_id),
        }
        try std.testing.expectEqualStrings(row.health, @tagName(item.health));
    }
}

test "a person who answers before the limit decides the step, and nothing ends it unanswered later" {
    var scenario: ScheduledApproval = undefined;
    try scenario.init(.{});
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    const task_id = try scenario.runNow(.manual);
    try waitControlSnapshot(&scenario.control, "\"awaitingApproval\":true");
    const task = scenario.control.testTask(task_id).?;
    const run_id = task.runtime.active_run_id;
    const request_id = task.runtime.pending_ui_request_id;
    scenario.clock.now_unix_ms += std.time.ms_per_hour;
    try scenario.control.respondUi(task_id, run_id, request_id, .{ .permission = .deny_once });
    try scenario.control.drainAgentEvents();
    try std.testing.expect(task.unattended_wait == null);
    try std.testing.expectEqual(@as(?u64, null), scenario.clock.armed_at);
    scenario.clock.now_unix_ms += 3 * std.time.ms_per_hour;
    scenario.control.onUnattendedWaitTimer();
    fake_core.releaseControlled();
    try waitControlSnapshot(&scenario.control, "\"terminal\":{\"outcome\":\"completed\"");
    try std.testing.expectEqual(@as(usize, 0), ScheduledApproval.unavailableCallbacks());
    try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
    const record = task.durable.ui_history[0].?;
    try std.testing.expectEqual(task_state.UiRecordState.denied, record.state);
    try std.testing.expectEqual(.user, record.answered_by.?);
    try waitControlSnapshot(&scenario.control, "\"taskOutcome\":\"completed\"");
    var storage: [256 * 1024]u8 = undefined;
    const snapshot = try scenario.control.writeAggregateFixture(&storage);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"unapprovedSteps\":true") == null);
}

test "once its plan is due again, an unattended Run's later request ends unanswered when it arrives: no card, no notice, not counted" {
    var scenario: ScheduledApproval = undefined;
    try scenario.init(.{ .plan = .ui_wait_repeated });
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    fake_core.repeated_permission_count = 2;
    scenario.control.setScheduleBackgroundAvailableNoFail(true);
    const schedule_id = try scenario.control.createScheduledTask(.{
        .title = "Hourly",
        .model_selection = try product_control.TestSupport.fixtureModelSelection(&scenario.control),
        .approval_mode = .manual,
        .input = "Perform two operations requiring permission",
        .recurrence = .{ .interval = .{ .start_at_unix_seconds = 2_000, .every_seconds = 3_600 } },
    });
    scenario.schedule_support.now = 2_000;
    scenario.control.onScheduledTaskTimer();
    const task_id = scenario.control.schedule.store.find(schedule_id).?.last_occurrence.?.task_id;
    try waitControlSnapshot(&scenario.control, "\"awaitingApproval\":true");
    // A Task first seen with its request already waiting announces nothing,
    // so count from here.
    const announced = scenario.approvals_announced;
    scenario.schedule_support.now = 5_600;
    scenario.control.onScheduledTaskTimer();
    // The first request ends at the next pass; the second, raised after it,
    // ends as soon as Product takes it.
    try scenario.waitUnanswered(task_id, 2);
    for (0..100) |_| try scenario.control.drainAgentEvents();
    const task = scenario.control.testTask(task_id).?;
    const run = task.durable.runs[0].?;
    try std.testing.expectEqual(@as(u32, 1), run.permission_asks);
    try std.testing.expectEqual(@as(u32, 2), run.permission_unanswered);
    try std.testing.expectEqual(announced, scenario.approvals_announced);
    try std.testing.expectEqual(@as(u64, 0), task.runtime.pending_ui_request_id);
    try std.testing.expectEqual(@as(usize, 2), task.durable.ui_history_count);
    for (task.durable.ui_history[0..2]) |entry| try std.testing.expectEqual(task_state.UiRecordState.unanswered, entry.?.state);
    // The records split the Run's process groups like a person's denial.
    try std.testing.expect(task.durable.ui_history[0].?.splitsProcessGroup());
    // Both answers reached the Core: its callbacks return before the Run can
    // end, and the Run's end wakes Control.
    fake_core.releaseControlled();
    var ended = scenario.wakes.begin();
    while (true) : (try ended.next()) {
        try scenario.control.drainAgentEvents();
        if (task_state.productTerminalFacts(&task.durable.runs[0].?) != null) break;
    }
    try std.testing.expectEqual(@as(usize, 2), ScheduledApproval.unavailableCallbacks());
}

test "a full-access scheduled run waits on a person before reading a sensitive location" {
    var scenario: ScheduledApproval = undefined;
    try scenario.init(.{ .sensitive_places = &test_places });
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    fake_core.permission_tool_name = "Read";
    fake_core.permission_arguments_json = "{\"file_path\":\"" ++ (if (@import("builtin").os.tag == .windows) "C:/METAWORK-TEST-HOME/.ssh/config" else "/metawork-test-home/.ssh/config") ++ "\"}";
    const task_id = try scenario.runNow(.full_access);
    try waitControlSnapshot(&scenario.control, "\"awaitingApproval\":true");
    var storage: [512 * 1024]u8 = undefined;
    const snapshot = try scenario.control.writeAggregateFixture(&storage);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"reason\":{\"kind\":\"sensitive_location\",\"place\":\"ssh\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"unattendedDeadlineUnixMs\":null") == null);
    try std.testing.expectEqual(product_control.PermissionProfile.full_access, try scenario.control.taskPermissionProfile(task_id));
    fake_core.lock();
    try std.testing.expectEqual(@as(usize, 0), fake_core.ui_answered_callbacks);
    fake_core.unlock();
    try std.testing.expect(scenario.control.testTask(task_id).?.unattended_wait != null);
}

test "quitting while a scheduled run waits interrupts it and records nobody's answer" {
    var scenario: ScheduledApproval = undefined;
    try scenario.init(.{});
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    const task_id = try scenario.runNow(.manual);
    try waitControlSnapshot(&scenario.control, "\"awaitingApproval\":true");
    scenario.control.shutdownExecutor();
    const task = scenario.control.testTask(task_id).?;
    const terminal = task_state.productTerminalFacts(&task.durable.runs[0].?).?;
    try std.testing.expectEqual(task_state.RunOutcome.interrupted, terminal.outcome);
    try std.testing.expectEqual(@as(?task_state.RunCause, .app_shutdown), terminal.cause);
    // Past the limit, the stopped Product does nothing more. (Closing the
    // Session ended the callback's wait as it does for any card.)
    scenario.clock.now_unix_ms += 3 * std.time.ms_per_hour;
    scenario.control.onUnattendedWaitTimer();
    try std.testing.expectEqual(@as(u32, 0), task.durable.runs[0].?.permission_unanswered);
    for (task.durable.ui_history) |entry| if (entry) |record|
        try std.testing.expect(record.state != .unanswered);
}

test "an unattended wait timer the platform refused is armed again on the next pass" {
    var scenario: ScheduledApproval = undefined;
    try scenario.init(.{});
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    scenario.clock.refuse = 1;
    _ = try scenario.runNow(.manual);
    try waitControlSnapshot(&scenario.control, "\"awaitingApproval\":true");
    for (0..20) |_| try scenario.control.drainAgentEvents();
    scenario.control.syncLifecycle();
    try std.testing.expectEqual(@as(?u64, scenario.clock.now_unix_ms + 2 * std.time.ms_per_hour), scenario.clock.armed_at);
    try std.testing.expect(scenario.clock.arm_count >= 2);
}

test "a scheduled run waits on its approval, ends it unanswered at the limit, and completes with that step not done" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    var wakes: ControlWakes = .{};
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .event_ready_notifier = .{ .context = &wakes, .notify_fn = ControlWakes.eventReady },
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer automatic_root.deinit();
    var schedule_support: TestScheduleSupport = .{};
    var task_persistence: TaskPersistenceProbe = .{};
    var clock: UnattendedClock = .{};
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_scheduled_tasks = 1,
            .max_runs_per_task = 2,
        },
        .{
            .directories = .{ .testing_automatic_workspace_root = &automatic_root },
            .schedule_timer = schedule_support.timer(),
            .schedule_persistence = schedule_support.persistence(),
            .schedule_notifier = schedule_support.notifier(),
            .task_persistence = task_persistence.capability(),
            .run_clock = .{ .context = &clock, .now_unix_ms_fn = UnattendedClock.nowUnixMs },
            .unattended_wait_timer = clock.timer(),
            .change_notifier = .{ .context = &wakes, .wake = ControlWakes.changed },
        },
    );
    defer control.deinit();
    var image: ImageAdmissionProbe = .{};
    control.setImageRunPreparation(.{ .context = &image, .prepare_fn = ImageAdmissionProbe.prepare });
    defer control.setImageRunPreparation(null);
    try installControlExecution(&control);

    const schedule_id = try control.createScheduledTask(.{
        .title = "Permission boundary",
        .model_selection = try product_control.TestSupport.fixtureModelSelection(&control),
        .approval_mode = .manual,
        .input = "Perform an operation requiring permission",
        .recurrence = .{ .once = .{ .at_unix_seconds = 2_000 } },
    });
    const task_id = try control.runScheduledTaskNow(schedule_id, 1);

    // The request waits on a person: a card, a wait timed from now, the
    // timer armed for its limit, and the list saying the run waits.
    try waitControlSnapshot(&control, "\"awaitingApproval\":true");
    const limit = 2 * std.time.ms_per_hour;
    try std.testing.expectEqual(@as(?u64, clock.now_unix_ms + limit), clock.armed_at);
    var snapshot_storage: [256 * 1024]u8 = undefined;
    var snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"permissionInteraction\":\"noninteractive\"") != null);
    fake_core.lock();
    try std.testing.expectEqual(@as(usize, 0), fake_core.ui_unavailable_callbacks);
    try std.testing.expectEqual(@as(usize, 0), fake_core.abort_calls);
    fake_core.unlock();

    // One millisecond short of the limit nothing happens.
    clock.now_unix_ms += limit - 1;
    control.onUnattendedWaitTimer();
    fake_core.lock();
    try std.testing.expectEqual(@as(usize, 0), fake_core.ui_unavailable_callbacks);
    fake_core.unlock();
    // At the limit the request ends unanswered and the Run goes on: the
    // timer's own pass ends it.
    clock.now_unix_ms += 1;
    control.onUnattendedWaitTimer();
    try std.testing.expectEqual(@as(u32, 1), control.testTask(task_id).?.durable.runs[0].?.permission_unanswered);
    // The timer that just fired is not armed again: nothing waits now.
    const arms = clock.arm_count;
    try control.drainAgentEvents();
    try std.testing.expectEqual(arms, clock.arm_count);
    fake_core.releaseControlled();
    // The Run ends on its worker; its events and its end each wake Control.
    var completed = wakes.begin();
    while (true) : (try completed.next()) {
        try control.drainAgentEvents();
        const terminal = task_state.productTerminalFacts(&control.testTask(task_id).?.durable.runs[0].?) orelse continue;
        try std.testing.expectEqual(task_state.RunOutcome.completed, terminal.outcome);
        break;
    }
    fake_core.lock();
    // The Core had its callback back, unanswered, before the Run could end.
    try std.testing.expectEqual(@as(usize, 1), fake_core.ui_unavailable_callbacks);
    try std.testing.expectEqual(@as(usize, 0), fake_core.abort_calls);
    fake_core.unlock();
    try waitControlSnapshot(&control, "\"unapprovedSteps\":true");
    snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"state\":\"unanswered\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"health\":\"needs_attention\"") == null);
    try std.testing.expectEqual(
        @as(?product_control.ScheduleNotificationKind, .completed_unapproved),
        schedule_support.notification_kind,
    );
    try std.testing.expectEqual(task_id, schedule_support.notification_task_id);
    var released = beginControlWait(&control);
    while (true) : (try released.next()) {
        try control.drainAgentEvents();
        if (image.released == 1) break;
    }
    const task = control.testTask(task_id).?;
    try std.testing.expectEqual(@as(usize, 1), image.calls);
    try std.testing.expectEqual(@as(usize, 1), image.released);
    try std.testing.expect(task.durable.runs[0].?.image_execution == null);

    // The user goes on in the same Task: that Run is attended. Its request
    // waits with no limit and its card shows none.
    fake_core.setSessionPlan(.ui_wait);
    fake_core.rearmControlled();
    defer fake_core.releaseControlled();
    const arms_before_user_run = clock.arm_count;
    const sent = try control.sendInput("follow-up", task_id, .{ .text = "Go on" });
    try std.testing.expectEqual(.accepted, sent.outcome);
    try waitControlSnapshot(&control, "\"unattendedDeadlineUnixMs\":null");
    var user_run: ?*const task_state.RunRecord = null;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.id != task.durable.runs[0].?.id) user_run = run;
    };
    try std.testing.expectEqual(task_state.PermissionInteraction.interactive, user_run.?.permission_interaction);
    try std.testing.expect(task.unattended_wait == null);
    try std.testing.expectEqual(arms_before_user_run, clock.arm_count);
    clock.now_unix_ms += 3 * std.time.ms_per_hour;
    control.onUnattendedWaitTimer();
    fake_core.lock();
    try std.testing.expectEqual(@as(usize, 1), fake_core.ui_unavailable_callbacks);
    fake_core.unlock();
}

test "a plan due again while its previous run waits on an approval ends that wait and runs once the previous run ends" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    defer fake_core.releaseControlled();
    var wakes: ControlWakes = .{};
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 2,
        .event_ready_notifier = .{ .context = &wakes, .notify_fn = ControlWakes.eventReady },
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer automatic_root.deinit();
    var schedule_support: TestScheduleSupport = .{};
    var task_persistence: TaskPersistenceProbe = .{};
    var clock: UnattendedClock = .{};
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 2,
            .max_scheduled_tasks = 1,
            .max_runs_per_task = 1,
        },
        .{
            .directories = .{ .testing_automatic_workspace_root = &automatic_root },
            .schedule_timer = schedule_support.timer(),
            .schedule_persistence = schedule_support.persistence(),
            .schedule_notifier = schedule_support.notifier(),
            .task_persistence = task_persistence.capability(),
            .run_clock = .{ .context = &clock, .now_unix_ms_fn = UnattendedClock.nowUnixMs },
            .unattended_wait_timer = clock.timer(),
            .change_notifier = .{ .context = &wakes, .wake = ControlWakes.changed },
        },
    );
    defer control.deinit();
    try installControlExecution(&control);
    control.setScheduleBackgroundAvailableNoFail(true);
    const schedule_id = try control.createScheduledTask(.{
        .title = "Hourly",
        .model_selection = try product_control.TestSupport.fixtureModelSelection(&control),
        .approval_mode = .manual,
        .input = "Perform an operation requiring permission",
        .recurrence = .{ .interval = .{ .start_at_unix_seconds = 2_000, .every_seconds = 3_600 } },
    });
    schedule_support.now = 2_000;
    control.onScheduledTaskTimer();
    const first = control.schedule.store.find(schedule_id).?.last_occurrence.?.task_id;
    try std.testing.expect(first != 0);
    // The card says the step is skipped at the next due point, which comes
    // before the two-hour limit.
    try waitControlSnapshot(&control, "\"awaitingApproval\":true");
    try waitControlSnapshot(&control, "\"unattendedDeadlineUnixMs\":\"5600000\"");

    // Due again: the wait is registered as over and the point waits.
    schedule_support.now = 5_600;
    control.onScheduledTaskTimer();
    try std.testing.expectEqual(@as(usize, 1), control.schedule.store.find(schedule_id).?.occurrence_count);
    try std.testing.expect(schedule_support.notification_kind == null);
    // The next pass ends it: denied as nobody's decision, and the Run goes on.
    var ended = wakes.begin();
    while (true) : (try ended.next()) {
        try control.drainAgentEvents();
        if (control.testTask(first).?.durable.runs[0].?.permission_unanswered != 0) break;
    }
    fake_core.lock();
    try std.testing.expectEqual(@as(usize, 0), fake_core.abort_calls);
    fake_core.unlock();
    fake_core.setNextPlan(.controlled);
    fake_core.releaseControlled();
    // The Run ends on its worker; its events and its end each wake Control.
    var completed = wakes.begin();
    while (true) : (try completed.next()) {
        try control.drainAgentEvents();
        if (control.schedule.store.find(schedule_id).?.occurrences()[0].task_outcome == .completed) break;
    }
    // The Core had its callback back, unanswered, before the Run could end.
    try std.testing.expectEqual(@as(usize, 1), ScheduledApproval.unavailableCallbacks());
    try std.testing.expectEqual(
        @as(?product_control.ScheduleNotificationKind, .completed_unapproved),
        schedule_support.notification_kind,
    );
    // The retry, a minute later, runs the point that waited, late.
    schedule_support.now = 5_660;
    control.onScheduledTaskTimer();
    const second = control.schedule.store.find(schedule_id).?.last_occurrence.?;
    try std.testing.expect(second.task_id != 0 and second.task_id != first);
    try std.testing.expectEqual(@as(u64, 5_600), second.planned_at_unix_seconds);
    try std.testing.expectEqual(@as(u64, 5_660), second.triggered_at_unix_seconds);
    try std.testing.expectEqualStrings("submitted", @tagName(second.result));
}

test "scheduled admission rejects an unconfigured Task persistence capability" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer automatic_root.deinit();
    var schedule_support: TestScheduleSupport = .{};
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_scheduled_tasks = 1,
            .max_runs_per_task = 1,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{ .testing_automatic_workspace_root = &automatic_root },
            .schedule_timer = schedule_support.timer(),
            .schedule_persistence = schedule_support.persistence(),
        },
    );
    defer control.deinit();
    try installControlExecution(&control);

    const schedule_id = try control.createScheduledTask(.{
        .title = "Required durability",
        .model_selection = try product_control.TestSupport.fixtureModelSelection(&control),
        .approval_mode = .manual,
        .input = "Do not run without durable Task history",
        .recurrence = .{ .once = .{ .at_unix_seconds = 2_000 } },
    });
    try std.testing.expectError(
        error.TaskPersistenceFailed,
        control.runScheduledTaskNow(schedule_id, 1),
    );

    fake_core.lock();
    const run_calls = fake_core.run_calls;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), run_calls);
    try std.testing.expectEqual(@as(usize, 0), try directoryEntryCount(tmp.dir));
    var snapshot_storage: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"health\":\"needs_attention\",\"failureReason\":\"task_start_failed\"",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"tasks\":[]") != null);
}

test "scheduled durable admission failure does not block an interactive Product Task" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 2,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer automatic_root.deinit();
    var schedule_support: TestScheduleSupport = .{};
    var task_persistence: TaskPersistenceProbe = .{ .result = .failed };
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 2,
            .max_scheduled_tasks = 1,
            .max_runs_per_task = 1,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{ .testing_automatic_workspace_root = &automatic_root },
            .schedule_timer = schedule_support.timer(),
            .schedule_persistence = schedule_support.persistence(),
            .schedule_notifier = schedule_support.notifier(),
            .task_persistence = task_persistence.capability(),
        },
    );
    defer control.deinit();
    try installControlExecution(&control);

    const schedule_id = try control.createScheduledTask(.{
        .title = "Durable automatic run",
        .model_selection = try product_control.TestSupport.fixtureModelSelection(&control),
        .approval_mode = .manual,
        .input = "Run only after durable admission",
        .recurrence = .{ .once = .{ .at_unix_seconds = 2_000 } },
    });
    try std.testing.expectError(
        error.TaskPersistenceFailed,
        control.runScheduledTaskNow(schedule_id, 1),
    );

    var snapshot_storage: [128 * 1024]u8 = undefined;
    const rejected = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        rejected,
        "\"health\":\"needs_attention\",\"failureReason\":\"task_start_failed\"",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, rejected, "\"tasks\":[]") != null);

    const task_id = try control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    _ = try runPreparedTask(&control, task_id, .{ .text = "Continue interactively" });
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    const continued = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        continued,
        "\"taskHistoryPersistenceHealth\":\"write_failed\"",
    ) != null);
}

fn expectScheduledAdmissionOutcomeUnknownRecovery(store_candidate: bool) !void {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer automatic_root.deinit();
    var schedule_support: TestScheduleSupport = .{};
    const persisted_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persisted_storage);
    var task_persistence: TaskPersistenceProbe = .{
        .result = .outcome_unknown,
        .store_on_outcome_unknown = store_candidate,
        .storage = persisted_storage,
    };
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_scheduled_tasks = 1,
            .max_runs_per_task = 1,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{ .testing_automatic_workspace_root = &automatic_root },
            .schedule_timer = schedule_support.timer(),
            .schedule_persistence = schedule_support.persistence(),
            .task_persistence = task_persistence.capability(),
        },
    );
    var control_live = true;
    defer if (control_live) control.deinit();
    try installControlExecution(&control);

    const schedule_id = try control.createScheduledTask(.{
        .title = "Unknown durable admission",
        .model_selection = try product_control.TestSupport.fixtureModelSelection(&control),
        .approval_mode = .manual,
        .input = "Do not enqueue an uncertain admission",
        .recurrence = .{ .once = .{ .at_unix_seconds = 2_000 } },
    });
    try std.testing.expectError(
        error.TaskPersistenceOutcomeUnknown,
        control.runScheduledTaskNow(schedule_id, 1),
    );

    fake_core.lock();
    const run_calls = fake_core.run_calls;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), run_calls);
    try std.testing.expectEqual(@as(usize, 1), try directoryEntryCount(tmp.dir));
    var snapshot_storage: [128 * 1024]u8 = undefined;
    const unknown_snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        unknown_snapshot,
        "\"taskHistoryPersistenceHealth\":\"outcome_unknown\"",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, unknown_snapshot, "\"tasks\":[]") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        unknown_snapshot,
        "\"result\":\"rejected\",\"taskId\":null,\"reason\":\"task_start_failed\"",
    ) != null);
    if (store_candidate) {
        try std.testing.expect(task_persistence.len > 0);
        try std.testing.expect(std.mem.indexOf(
            u8,
            persisted_storage[0..task_persistence.len],
            "Unknown durable admission",
        ) != null);
    } else {
        try std.testing.expectEqual(@as(usize, 0), task_persistence.len);
    }
    const landed_history = if (store_candidate)
        try std.testing.allocator.dupe(
            u8,
            persisted_storage[0..task_persistence.len],
        )
    else
        null;
    defer if (landed_history) |bytes| std.testing.allocator.free(bytes);

    control.deinit();
    control_live = false;

    task_persistence.result = .committed;
    var restored_automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer restored_automatic_root.deinit();
    var restart_configuration = productControlConfiguration();
    restart_configuration.directories.testing_automatic_workspace_root = &restored_automatic_root;
    restart_configuration.task_persistence = if (store_candidate)
        task_persistence.capabilityRestored(landed_history.?)
    else
        task_persistence.capability();
    var restarted = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_scheduled_tasks = 1,
            .max_runs_per_task = 1,
        },
        restart_configuration,
    );
    defer restarted.deinit();
    const restarted_snapshot = try restarted.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        restarted_snapshot,
        "\"taskHistoryPersistenceHealth\":\"ready\"",
    ) != null);
    if (store_candidate) {
        try std.testing.expect(std.mem.indexOf(
            u8,
            restarted_snapshot,
            "Unknown durable admission",
        ) != null);
        try std.testing.expect(std.mem.indexOf(u8, restarted_snapshot, "\"tasks\":[]") == null);
    } else {
        try std.testing.expect(std.mem.indexOf(u8, restarted_snapshot, "\"tasks\":[]") != null);
    }
    try std.testing.expectEqual(@as(usize, 1), try directoryEntryCount(tmp.dir));
}

test "scheduled admission outcome unknown preserves its root across landed and not-landed restarts" {
    try expectScheduledAdmissionOutcomeUnknownRecovery(false);
    try expectScheduledAdmissionOutcomeUnknownRecovery(true);
}

test "interactive Product Task remains accepted when history commit outcome is unknown" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer automatic_root.deinit();
    var task_persistence: TaskPersistenceProbe = .{ .result = .outcome_unknown };
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{ .testing_automatic_workspace_root = &automatic_root },
            .task_persistence = task_persistence.capability(),
        },
    );
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    _ = try runPreparedTask(&control, task_id, .{ .text = "Remain accepted" });
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");

    fake_core.lock();
    const run_calls = fake_core.run_calls;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), run_calls);
    var snapshot_storage: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"taskHistoryPersistenceHealth\":\"outcome_unknown\"",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"tasks\":[]") == null);
}

test "a message queued behind an unknown history write starts once the writer reads it back, with no other command (W2)" {
    const Timer = struct {
        armed: usize = 0,
        last_delay_ms: u64 = 0,
        fn arm(context: ?*anyopaque, delay_ms: u64) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.armed += 1;
            self.last_delay_ms = delay_ms;
            return true;
        }
        fn cancel(_: ?*anyopaque) void {}
    };
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer automatic_root.deinit();
    var task_persistence: TaskPersistenceProbe = .{ .result = .outcome_unknown };
    var timer: Timer = .{};
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{ .testing_automatic_workspace_root = &automatic_root },
            .task_persistence = task_persistence.capability(),
            .history_readback_timer = .{ .context = &timer, .enabled = true, .arm_after = Timer.arm, .cancel = Timer.cancel },
        },
    );
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    _ = try runPreparedTask(&control, task_id, .{ .text = "First" });
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    // The history write's outcome is unknown, and the writer's readbacks
    // stay unknown while the store does.
    var timer_armed = beginControlWait(&control);
    while (true) : (try timer_armed.next()) {
        control.syncLifecycle();
        if (timer.armed != 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), timer.armed);
    try std.testing.expectEqual(@as(u64, 1_000), timer.last_delay_ms);
    try std.testing.expect(control.history_writer.blocked());

    const sent = try control.sendInput("queued", task_id, .{ .text = "Go on" });
    try std.testing.expectEqual(.accepted, sent.outcome);
    for (0..20) |_| control.syncLifecycle();
    fake_core.lock();
    try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
    fake_core.unlock();

    // The store recovers. Application runs the writer's timer out; nothing
    // else writes history, and plain wakes carry the message into its Run.
    task_persistence.result = .committed;
    control.onHistoryReadbackTimer();
    var run_calls: usize = 1;
    var next_run = beginControlWait(&control);
    while (true) : (try next_run.next()) {
        control.syncLifecycle();
        fake_core.lock();
        run_calls = fake_core.run_calls;
        fake_core.unlock();
        if (run_calls == 2) break;
    }
    try std.testing.expectEqual(@as(usize, 2), run_calls);
    try std.testing.expect(!control.history_writer.blocked());
}

test "Product multimodal admission consumes staging and publishes metadata-only history" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer automatic_root.deinit();
    var attachment_store = try product_control.AttachmentFileStore.init(std.testing.io, std.testing.allocator, root_storage[0..root_len]);
    defer attachment_store.deinit();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 3,
        },
        .{ .change_notifier = default_change_notifier, .attachment_store = &attachment_store, .attachment_images = .{ .decode_fn = fixture.decodeTestAttachmentImage }, .directories = .{ .testing_automatic_workspace_root = &automatic_root } },
    );
    defer control.deinit();
    try installControlExecution(&control);

    const candidates = [_]product_control.AttachmentCandidate{
        .{ .display_name = "diagram.png", .bytes = product_control.TestSupport.attachment_images.png },
        .{ .display_name = "brief.webp", .bytes = product_control.TestSupport.attachment_images.webp },
    };
    var descriptor_storage: [2]product_control.AttachmentDescriptor = undefined;
    const descriptors = try control.stageAttachments(&candidates, &descriptor_storage);
    const ids = [_]u64{ descriptors[0].id, descriptors[1].id };
    const Acceptance = struct {
        count: usize = 0,
        fn accept(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.count += 1;
        }
    };
    var acceptance = Acceptance{};
    const task_id = try control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    const blank = try control.sendInput("blank", task_id, .{ .text = " \r\n" });
    try std.testing.expectEqual(.rejected, blank.outcome);
    try std.testing.expectEqual(.missing_instruction, blank.reason.?);

    _ = try runPreparedTask(&control, task_id, .{ .multimodal = .{
        .text = "Compare these",
        .attachment_ids = &ids,
        .acceptance = .{ .context = &acceptance, .accept_fn = Acceptance.accept },
    } });
    try std.testing.expectEqual(@as(usize, 1), acceptance.count);
    try std.testing.expect(!control.releaseAttachment(ids[0]));
    try std.testing.expect(!control.releaseAttachment(ids[1]));
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");

    // The fixture model takes the user's text and one file reference per image.
    try std.testing.expectEqual(@as(usize, 3), fake_core.multimodal_part_count);
    try std.testing.expectEqual(@as(usize, 2), fake_core.multimodal_reference_count);
    var snapshot_storage: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"input\":{\"kind\":\"multimodal\",\"text\":\"Compare these\",\"attachments\":[{\"kind\":\"image\",\"format\":\"png\",\"displayName\":\"diagram.png\",\"sizeBytes\":\"69\",\"canReference\":true,\"media\":true,\"redacted\":false},{\"kind\":\"image\",\"format\":\"webp\",\"displayName\":\"brief.webp\",\"sizeBytes\":\"26\",\"canReference\":true,\"media\":true,\"redacted\":false}],\"skill\":null,\"redacted\":false}",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "attachmentTokens") == null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "PNG\\r\\n") == null);

    const pure_media = [_]product_control.AttachmentCandidate{.{
        .display_name = "photo.jpg",
        .bytes = product_control.TestSupport.attachment_images.jpeg,
    }};
    var pure_descriptor_storage: [1]product_control.AttachmentDescriptor = undefined;
    const pure_descriptors = try control.stageAttachments(
        &pure_media,
        &pure_descriptor_storage,
    );
    const pure_ids = [_]u64{pure_descriptors[0].id};
    const pure_run_id = try runPreparedTask(&control, task_id, .{ .multimodal = .{
        .text = "",
        .attachment_ids = &pure_ids,
    } });
    var terminal_needle: [96]u8 = undefined;
    const terminal = try std.fmt.bufPrint(
        &terminal_needle,
        "\"id\":\"{d}\",\"conversationCoverage\":\"included\",\"phase\":\"completed\"",
        .{pure_run_id},
    );
    try waitControlSnapshot(&control, terminal);
    try std.testing.expectEqual(@as(usize, 1), fake_core.multimodal_part_count);
    try std.testing.expectEqual(@as(usize, 1), fake_core.multimodal_reference_count);
    const pure_snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        pure_snapshot,
        "\"input\":{\"kind\":\"multimodal\",\"text\":null,\"attachments\":[{\"kind\":\"image\",\"format\":\"jpeg\",\"displayName\":\"photo.jpg\",\"sizeBytes\":\"28\",\"canReference\":true,\"media\":true,\"redacted\":false}],\"skill\":null,\"redacted\":false}",
    ) != null);

    const text_files = [_]product_control.AttachmentCandidate{.{
        .display_name = "report.docx",
        .bytes = "PK\x03\x04\x00\xffbinary",
    }};
    var text_descriptor_storage: [1]product_control.AttachmentDescriptor = undefined;
    const text_descriptors = try control.stageAttachments(
        &text_files,
        &text_descriptor_storage,
    );
    const text_ids = [_]u64{text_descriptors[0].id};
    const text_run_id = try runPreparedTask(&control, task_id, .{ .multimodal = .{
        .text = "",
        .attachment_ids = &text_ids,
    } });
    const text_terminal = try std.fmt.bufPrint(
        &terminal_needle,
        "\"id\":\"{d}\",\"conversationCoverage\":\"included\",\"phase\":\"completed\"",
        .{text_run_id},
    );
    try waitControlSnapshot(&control, text_terminal);
    const text_snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        text_snapshot,
        "\"input\":{\"kind\":\"multimodal\",\"text\":null,\"attachments\":[{\"kind\":\"file\",\"displayName\":\"report.docx\",\"sizeBytes\":\"12\",\"canReference\":true,\"redacted\":false}],\"skill\":null,\"redacted\":false}",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, text_snapshot, "PK\x03\x04\x00\xffbinary") == null);
    try std.testing.expect(!control.releaseAttachment(text_ids[0]));
    try std.testing.expectEqual(@as(usize, 1), fake_core.multimodal_part_count);
    try std.testing.expectEqual(@as(usize, 1), fake_core.multimodal_reference_count);
}

test "bounded executor rejects overflow and close cancels a queued Run" {
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 3 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const running = try openSession(runtime);
    const queued = try openSession(runtime);
    const rejected = try openSession(runtime);

    const running_id = try submitSession(running, "hold worker");
    try running.waitForState(.running);
    while (true) {
        fake_core.lock();
        const entered_agent = fake_core.run_calls == 1;
        fake_core.unlock();
        if (entered_agent) break;
        std.Thread.yield() catch {};
    }
    _ = try submitSession(queued, "stay queued");
    try std.testing.expectError(error.SessionNotIdle, submitSession(queued, "second in-flight"));
    try std.testing.expectError(error.QueueFull, submitSession(rejected, "overflow"));
    try std.testing.expectEqual(lifecycle.SessionState.idle, rejected.snapshot().state);

    try closeSession(queued, .session_close);
    const queued_snapshot = queued.snapshot();
    try std.testing.expectEqual(lifecycle.SessionState.closed, queued_snapshot.state);
    fake_core.lock();
    const calls_before_release = fake_core.run_calls;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), calls_before_release);

    fake_core.releaseControlled();
    try running.waitRun(running_id);
    try closeSession(running, .session_close);
    try closeSession(rejected, .session_close);
}

test "scoped Skill readers share a cold query and release the last catalog lease" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var enablement_store = try product_skill.enablement.FileStore.init(std.testing.io, home);
    defer enablement_store.deinit();
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.skill_enablement = .{ .file_store = &enablement_store };
    var control_runtime = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 1,
    }, configuration);
    defer control_runtime.deinit();
    try installControlExecution(&control_runtime);
    var probe: WorkspaceSkillQueryProbe = .{};
    probe.attach(&control_runtime);
    const workspace_id = try control_runtime.openWorkspace(productControlTaskInput());
    const epoch = try control_runtime.workspaceEpoch(workspace_id);
    const scope: product_control.Runtime.SkillReadScope = .{ .project = .{ .workspace_id = workspace_id, .workspace_epoch = epoch } };
    try settleWorkspaceSkillQueries(&control_runtime, workspace_id);
    try probe.expectQueries(0);
    try std.testing.expectEqual(@as(usize, 0), fake_core.catalog_queries);
    var out: [256 * 1024]u8 = undefined;
    probe.hold_queries.store(true, .release);
    defer probe.hold_queries.store(false, .release);
    const cold = try control_runtime.readSkillScope(.composer, scope, &out);
    try std.testing.expect(std.mem.indexOf(u8, cold, "\"availability\":\"loading\"") != null);
    _ = try control_runtime.readSkillScope(.management, scope, &out);
    _ = try control_runtime.readSkillScope(.composer, scope, &out);
    const Version = struct {
        fn read(control: *product_control.Runtime, storage: []u8) !u64 {
            const bytes = try control.writeViewFixture(storage, .{});
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer parsed.deinit();
            const capabilities = parsed.value.object.get("context").?.object.get("capabilities").?;
            return std.fmt.parseInt(u64, capabilities.object.get("composerSkillVersion").?.string, 10);
        }
    };
    const loading_version = try Version.read(&control_runtime, &out);
    probe.hold_queries.store(false, .release);
    try settleWorkspaceSkillQueries(&control_runtime, workspace_id);
    try probe.expectQueries(1);
    try std.testing.expectEqual(loading_version + 1, try Version.read(&control_runtime, &out));
    try std.testing.expectEqual(loading_version + 1, try Version.read(&control_runtime, &out));
    const ready = (try control_runtime.selectSkillScope(.composer, scope)).?.available;
    try std.testing.expect(ready.skills.len > 0);
    _ = try control_runtime.selectSkillScope(.composer, null);
    try std.testing.expect((try control_runtime.workspaceCatalog(workspace_id)).skills.len > 0);
    _ = try control_runtime.selectSkillScope(.management, null);
    try std.testing.expectEqual(.uninitialized, (try control_runtime.workspaceCatalog(workspace_id)).availability);
    try std.testing.expectEqual(@as(usize, 1), fake_core.catalog_releases);
    try std.testing.expectEqual(.loading, (try control_runtime.selectSkillScope(.composer, scope)).?.available.availability);
    try settleWorkspaceSkillQueries(&control_runtime, workspace_id);
    try probe.expectQueries(2);
    try std.testing.expect((try control_runtime.workspaceCatalog(workspace_id)).skills.len > 0);

    // Leave while an acquisition is still in flight. A later visit must not
    // install that abandoned generation even when the root and epoch match.
    _ = try control_runtime.selectSkillScope(.composer, null);
    probe.hold_queries.store(true, .release);
    _ = try control_runtime.selectSkillScope(.composer, scope);
    _ = try control_runtime.selectSkillScope(.composer, null);
    _ = try control_runtime.selectSkillScope(.composer, scope);
    probe.hold_queries.store(false, .release);
    try settleWorkspaceSkillQueries(&control_runtime, workspace_id);
    try probe.expectQueries(4);
    try std.testing.expect((try control_runtime.workspaceCatalog(workspace_id)).skills.len > 0);
}

test "new accepted input does not inherit an abandoned direct Run preparation" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var enablement_store = try product_skill.enablement.FileStore.init(std.testing.io, home);
    defer enablement_store.deinit();
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.skill_enablement = .{ .file_store = &enablement_store };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 1,
    }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    const workspace_id = try control.openWorkspace(productControlTaskInput());
    _ = try waitCatalogReady(&control, workspace_id);
    const task_id = try control.createTaskInWorkspace(workspace_id, try control.workspaceEpoch(workspace_id), try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    var probe: WorkspaceSkillQueryProbe = .{};
    probe.attach(&control);
    defer probe.hold_queries.store(false, .release);

    // A synchronous caller can leave after catalog_loading without retrying.
    try std.testing.expectError(error.CatalogLoading, control.runTask(task_id, .{ .text = "abandoned request" }));
    try settleWorkspaceSkillQueries(&control, workspace_id);
    try probe.expectQueries(1);
    try std.testing.expect(control.testTask(task_id).?.skill_preparation != null);

    // The later message is a separate intent, possibly after files changed.
    // Hold its fresh query to prove admission cannot use the earlier result.
    probe.hold_queries.store(true, .release);
    const result = try control.sendInput("independent-message", task_id, .{ .text = "new request" });
    try std.testing.expectEqual(.accepted, result.outcome);
    const task = control.testTask(task_id).?;
    try std.testing.expect(task.durable.runs[0] == null);
    try std.testing.expectEqual(.waiting, task.input_submissions.items[0].state);
    probe.hold_queries.store(false, .release);
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    try settleWorkspaceSkillQueries(&control, workspace_id);
    try probe.expectQueries(2);
    try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
}

test "a Skill selected with attachments runs as one multimodal Run carrying its Host block" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const home = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var skill_enablement_store = try product_skill.enablement.FileStore.init(std.testing.io, home);
    defer skill_enablement_store.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var attachment_store = try product_control.AttachmentFileStore.init(std.testing.io, std.testing.allocator, root_storage[0..root_len]);
    defer attachment_store.deinit();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 3,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{ .canonical_user_home = home },
            .skill_enablement = .{ .file_store = &skill_enablement_store },
            .attachment_store = &attachment_store,
            .attachment_images = .{ .decode_fn = fixture.decodeTestAttachmentImage },
        },
    );
    defer control.deinit();
    try installControlExecution(&control);

    const workspace_id = try control.openWorkspace(productControlTaskInput());
    const catalog = try waitCatalogReady(&control, workspace_id);
    const task_id = try control.createTaskInWorkspace(workspace_id, try control.workspaceEpoch(workspace_id), try product_control.TestSupport.fixtureModelSelection(&control), catalog.revision, catalog.selection_revision, .{ .interactive = null });
    const files = [_]product_control.AttachmentCandidate{.{ .display_name = "sales.xlsx", .bytes = "PK\x03\x04sheet" }};
    var descriptor_storage: [1]product_control.AttachmentDescriptor = undefined;

    // A selection the user saw against another catalog is refused before
    // anything reaches Core, and the attachments stay with the draft.
    var descriptors = try control.stageAttachments(&files, &descriptor_storage);
    var ids = [_]u64{descriptors[0].id};
    try std.testing.expectError(error.StaleCatalog, runPreparedTask(&control, task_id, .{ .multimodal = .{
        .text = "Summarize by month",
        .attachment_ids = &ids,
        .skill = .{ .skill_id = fixture.fixture_skill_id, .catalog_revision = "stale-revision", .selection_revision = catalog.selection_revision.? },
    } }));
    fake_core.lock();
    try std.testing.expectEqual(@as(usize, 0), fake_core.run_calls);
    fake_core.unlock();
    try std.testing.expect(control.releaseAttachment(ids[0]));

    descriptors = try control.stageAttachments(&files, &descriptor_storage);
    ids = .{descriptors[0].id};
    const sent = try control.sendInput("skill-with-file", task_id, .{ .multimodal = .{
        .text = "",
        .attachment_ids = &ids,
        .skill = .{ .skill_id = fixture.fixture_skill_id, .catalog_revision = catalog.revision, .selection_revision = catalog.selection_revision.? },
    } });
    try std.testing.expectEqual(.accepted, sent.outcome);
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    fake_core.lock();
    const block = fake_core.selected_skill_block;
    const part_count = fake_core.multimodal_part_count;
    const references = fake_core.multimodal_reference_count;
    fake_core.unlock();
    // Core receives the attachment reference and the selected Skill's Host block.
    try std.testing.expectEqualStrings(
        "For this message the user explicitly selected the Skill \"review\" (skill_id " ++ fixture.fixture_skill_id ++
            ") in the composer. Invoke the Skill \"review\" first, then apply it to the user's request and the attached files.",
        block.?,
    );
    try std.testing.expectEqual(@as(usize, 1), part_count);
    try std.testing.expectEqual(@as(usize, 1), references);
    var snapshot_storage: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"input\":{\"kind\":\"multimodal\",\"text\":null,\"attachments\":[{\"kind\":\"file\",\"displayName\":\"sales.xlsx\",\"sizeBytes\":\"9\",\"canReference\":true,\"redacted\":false}],\"skill\":{\"skillId\":\"" ++
            fixture.fixture_skill_id ++ "\",\"catalogRevision\":\"" ++ fixture.fixture_catalog_revision ++
            "\",\"invocationName\":\"review\",\"displayName\":\"Review\"},\"redacted\":false}",
    ) != null);

    // The next attachment message without a selection carries no block.
    descriptors = try control.stageAttachments(&files, &descriptor_storage);
    ids = .{descriptors[0].id};
    const plain_run_id = try runPreparedTask(&control, task_id, .{ .multimodal = .{ .text = "Again", .attachment_ids = &ids } });
    var terminal_needle: [96]u8 = undefined;
    try waitControlSnapshot(&control, try std.fmt.bufPrint(&terminal_needle, "\"id\":\"{d}\",\"conversationCoverage\":\"included\",\"phase\":\"completed\"", .{plain_run_id}));
    fake_core.lock();
    defer fake_core.unlock();
    try std.testing.expect(fake_core.selected_skill_block == null);
}

test "an explicit Run behind a waiting message reports what its own admission meets first" {
    // A message waits for the Workspace's Skill catalog. An explicit Run
    // asked for meanwhile meets that same catalog first and reports it, as
    // before the protocol; it never overtakes the message.
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const home = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var skill_enablement_store = try product_skill.enablement.FileStore.init(std.testing.io, home);
    defer skill_enablement_store.deinit();
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 3,
    }, .{
        .change_notifier = default_change_notifier,
        .directories = .{ .canonical_user_home = home },
        .skill_enablement = .{ .file_store = &skill_enablement_store },
    });
    defer control.deinit();
    try installControlExecution(&control);
    const workspace_id = try control.openWorkspace(productControlTaskInput());
    const catalog = try waitCatalogReady(&control, workspace_id);
    const task_id = try control.createTaskInWorkspace(workspace_id, try control.workspaceEpoch(workspace_id), try product_control.TestSupport.fixtureModelSelection(&control), catalog.revision, catalog.selection_revision, .{ .interactive = null });
    var probe: WorkspaceSkillQueryProbe = .{};
    probe.attach(&control);
    probe.hold_queries.store(true, .release);
    defer probe.hold_queries.store(false, .release);
    const accepted = try control.sendInput("behind-the-catalog", task_id, .{ .text = "waits for the catalog" });
    try std.testing.expectEqual(.accepted, accepted.outcome);
    const task = control.testTask(task_id).?;
    try std.testing.expectEqual(.waiting, task.input_submissions.items[0].state);
    try std.testing.expectEqual(task_state.InputWaitReason.catalog_loading, task.input_submissions.items[0].waiting_reason.?);
    try std.testing.expectError(error.CatalogLoading, control.runTask(task_id, .{ .text = "explicit Run" }));
    try std.testing.expectEqual(@as(usize, 0), fake_core.run_calls);
    probe.hold_queries.store(false, .release);
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    // The message ran; the explicit Run did not.
    try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
}

test "Skill input is accepted once while fresh preparation waits and failed freshness withdraws grants" {
    fake_core.reset();
    fake_core.setCatalogPlan(.degraded);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    var skill_enablement_store = try product_skill.enablement.FileStore.init(
        std.testing.io,
        home,
    );
    defer skill_enablement_store.deinit();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 3,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{ .canonical_user_home = home },
            .skill_enablement = .{ .file_store = &skill_enablement_store },
        },
    );
    defer control.deinit();
    try installControlExecution(&control);

    const workspace_id = try control.openWorkspace(productControlTaskInput());
    const catalog = try waitCatalogReady(&control, workspace_id);
    try std.testing.expectEqual(product_control.CatalogAvailability.degraded, catalog.availability);
    try std.testing.expectEqual(@as(usize, 1), catalog.issues.len);
    try std.testing.expectEqualStrings(
        fixture.fixture_catalog_revision,
        catalog.revision,
    );
    try std.testing.expectEqualStrings(
        "review",
        catalog.skills[0].invocation_name,
    );
    const task_id = try control.createTaskInWorkspace(workspace_id, try control.workspaceEpoch(workspace_id), try product_control.TestSupport.fixtureModelSelection(&control), catalog.revision, catalog.selection_revision, .{ .interactive = null });
    const task_catalog = try control.taskCatalog(task_id);
    try std.testing.expectEqualStrings(catalog.revision, task_catalog.revision);
    var probe: WorkspaceSkillQueryProbe = .{};
    probe.attach(&control);
    probe.hold_queries.store(true, .release);
    defer probe.hold_queries.store(false, .release);
    const accepted = try control.sendInput("fresh-skill", task_id, .{ .skill = .{
        .skill_id = fixture.fixture_skill_id,
        .catalog_revision = catalog.revision,
        .selection_revision = catalog.selection_revision.?,
        .argument_values = &.{ "src/main.zig", "correctness" },
    } });
    try std.testing.expectEqual(.accepted, accepted.outcome);
    const task = control.testTask(task_id).?;
    try std.testing.expectEqual(@as(usize, 1), task.input_submissions.items.len);
    try std.testing.expectEqual(.waiting, task.input_submissions.items[0].state);
    try std.testing.expectEqual(@as(usize, 0), fake_core.run_calls);
    probe.hold_queries.store(false, .release);
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    try waitControlSnapshot(
        &control,
        "\"skillCatalog\":{\"availability\":\"degraded\"",
    );
    try waitControlSnapshot(
        &control,
        "\"input\":{\"kind\":\"skill\"",
    );
    try waitControlSnapshot(&control, "\"title\":\"Review\"");
    var skill_title_snapshot: [128 * 1024]u8 = undefined;
    const skill_title_snapshot_bytes = try control.writeAggregateFixture(&skill_title_snapshot);
    try std.testing.expect(
        std.mem.indexOf(u8, skill_title_snapshot_bytes, "\"title\":\"Review\"") != null,
    );
    fake_core.lock();
    const skill_seen = fake_core.skill_run_seen;
    const input_matches = fake_core.skill_input_matches;
    fake_core.unlock();
    try std.testing.expect(skill_seen);
    try std.testing.expect(input_matches);
    // The query failure retains a useful chooser view, but grants no execution.
    try settleWorkspaceSkillQueries(&control, workspace_id);
    try probe.expectQueries(1);
    try std.testing.expectEqual(@as(usize, 0), fake_core.catalog_refreshes);
    fake_core.setCatalogPlan(.query_failure);
    const visible = try control.workspaceCatalog(workspace_id);
    const failed = try control.sendInput("unavailable-skill", task_id, .{ .skill = .{
        .skill_id = fixture.fixture_skill_id,
        .catalog_revision = visible.revision,
        .selection_revision = visible.selection_revision.?,
        .argument_values = &.{},
    } });
    try std.testing.expectEqual(.accepted, failed.outcome);
    var refused = beginControlWait(&control);
    while (true) : (try refused.next()) {
        try control.drainAgentEvents();
        if (task.input_submissions.items.len != 0 and task.input_submissions.items[0].state == .failed) break;
    }
    try std.testing.expectEqual(.catalog_unavailable, task.input_submissions.items[0].reason.?);
    var access = try task.runtime.acquireAccess();
    var restore_inputs = try access.captureRestoreInputs();
    access.deinit();
    defer restore_inputs.release() catch unreachable;
    // In process the borrow is always made, so a null here is a test
    // failure rather than a case to handle.
    const borrowed = restore_inputs.agent.borrowSkillRestoreInputs(restore_inputs.skill.?) orelse
        return error.BorrowUnavailable;
    try std.testing.expectEqual(@as(usize, 0), borrowed.policy.granted_skill_ids.len);
    const withdrawn_refreshes = fake_core.catalog_refreshes;
    try std.testing.expectEqual(@as(usize, 1), withdrawn_refreshes);
    const ordinary = try control.sendInput("text-without-skills", task_id, .{ .text = "Continue without Skill grants" });
    try std.testing.expectEqual(.accepted, ordinary.outcome);
    var next_ended = beginControlWait(&control);
    while (true) : (try next_ended.next()) {
        try control.drainAgentEvents();
        if (task.durable.runs[1] != null and product_task.testing.state_module.productTerminalFacts(&task.durable.runs[1].?) != null) break;
    }
    try std.testing.expectEqual(@as(usize, 2), fake_core.run_calls);
    // A second failed query still permits text, without rebinding an already
    // empty policy (or adding a second opportunity for Core mutation failure).
    try std.testing.expectEqual(withdrawn_refreshes, fake_core.catalog_refreshes);
}

test "Workspace incomplete catalog refresh preserves the committed last-good authority" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    var skill_enablement_store = try product_skill.enablement.FileStore.init(
        std.testing.io,
        home,
    );
    defer skill_enablement_store.deinit();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{ .canonical_user_home = home },
            .skill_enablement = .{ .file_store = &skill_enablement_store },
        },
    );
    defer control.deinit();
    try installControlExecution(&control);

    const workspace_id = try control.openWorkspace(productControlTaskInput());
    const before = try waitCatalogReady(&control, workspace_id);
    fake_core.setCatalogPlan(.controlled);
    defer fake_core.releaseCatalogQuery();
    const workspace_epoch = try control.workspaceEpoch(workspace_id);
    try control.refreshWorkspaceCatalog(workspace_id, workspace_epoch);
    fake_core.waitCatalogQueryEntered();
    const refresh_revision = control.currentRevision();
    const refreshing = try control.workspaceCatalog(workspace_id);
    try std.testing.expectEqual(product_control.CatalogAvailability.ready, refreshing.availability);
    try std.testing.expectEqualStrings(before.revision, refreshing.revision);
    try std.testing.expectEqual(before.selection_revision, refreshing.selection_revision);

    fake_core.setCatalogPlan(.query_incomplete);
    fake_core.releaseCatalogQuery();
    var refreshed = beginControlWait(&control);
    while (true) : (try refreshed.next()) {
        try control.drainAgentEvents();
        if (control.currentRevision() > refresh_revision) break;
    }

    const after = try control.workspaceCatalog(workspace_id);
    try std.testing.expectEqual(product_control.CatalogAvailability.ready, after.availability);
    try std.testing.expectEqualStrings(before.revision, after.revision);
    try std.testing.expectEqual(before.selection_revision, after.selection_revision);
    try std.testing.expectEqual(before.skills.len, after.skills.len);
    try std.testing.expectEqualStrings(before.skills[0].skill_id, after.skills[0].skill_id);
}

test "handoff uses the persisted create receipt and only confirmed task headers across retries" {
    const a = std.testing.allocator;
    const bytes = try a.alloc(u8, 1024 * 1024);
    defer a.free(bytes);
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 3 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var persistence: TaskPersistenceProbe = .{ .storage = bytes };
    var wakes: ControlWakes = .{};
    var configuration = productControlConfiguration();
    var records: product_control.TestSupport.RunLog = .{ .only = .@"task.create_rejected" };
    configuration.log_sink = records.sink();
    configuration.task_persistence = persistence.capability();
    configuration.change_notifier = .{ .context = &wakes, .wake = ControlWakes.changed };
    var control = try product_control.Runtime.init(a, std.testing.io, runtime.runtimePort(), .{ .max_tasks = 3 }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    const wid = try control.openWorkspace(productControlTaskInput());
    const epoch = try control.workspaceEpoch(wid);
    const model = try product_control.TestSupport.fixtureModelSelection(&control);
    const prior = try control.createTaskInWorkspace(wid, epoch, model, null, null, .{ .interactive = .manual });
    const Identity = struct {
        fn get(_: ?*anyopaque) ?[32]u8 {
            return @splat('c');
        }
    };
    control.task_persistence.instance_fn = Identity.get;
    control.history_writer.health = .ready;
    control.inbox.start(true);
    _ = try control.inbox.bind(0, .{ .server_id = "s", .service = @splat(3), .fingerprint = @splat('a') });
    const binding = control.inbox.binding;
    _ = try control.inbox.confirmMember(binding, try .init("member"));
    var source: product_control.HandoffSource = .{ .binding = binding, .account = &control.inbox.account_scope.?, .referenced = "101", .canonical = "104" };
    try std.testing.expect(control.inbox.recordDetail(binding, try .init(source.referenced), try .init(source.canonical)));
    try control.changeHandoff(source, .link, prior);
    try std.testing.expect(control.testTask(prior).?.durable.handoff.?.preferred);
    const workspace: product_control.TaskWorkspaceRequest = .{ .manual = .{ .workspace_id = wid, .expected_epoch = epoch } };
    const instance = try control.handoffInstance();
    // A background history write awaiting readback prevents handoff creation.
    control.history_writer.background_unknown = @splat(23);
    try std.testing.expectError(error.TaskBusy, control.createHandoffTask(source, &instance, "busy", workspace, null, model, null, null, .manual));
    control.history_writer.background_unknown = null;
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"task.create_rejected", .info, .{ .workspace_kind = "manual", .reason = "TaskBusy", .origin = "internal" });
    persistence.result = .failed;
    try std.testing.expectError(error.TaskPersistenceFailed, control.createHandoffTask(source, &instance, "create-1", workspace, null, model, null, null, .manual));
    try std.testing.expect(try control.lookupHandoffReceipt(binding, source.account, &instance, "create-1") == null);
    persistence.store_on_outcome_unknown = true;
    persistence.result = .outcome_unknown;
    try std.testing.expectError(error.TaskPersistenceOutcomeUnknown, control.createHandoffTask(source, &instance, "create-1", workspace, null, model, null, null, .manual));
    try std.testing.expect(control.history_writer.pending_handoff != null);
    try std.testing.expectError(error.TaskPersistenceOutcomeUnknown, control.lookupHandoffReceipt(binding, source.account, &instance, "create-1"));
    persistence.result = .committed;
    // The writer reads the handoff's write back by itself and the handoff
    // completes then; no command reads it back. The readback runs on the
    // approval lane and wakes Control when it is done.
    var read_back = wakes.begin();
    while (true) : (try read_back.next()) {
        control.syncLifecycle();
        if (control.history_writer.pending_handoff == null) break;
    }
    const id = (try control.lookupHandoffReceipt(binding, source.account, &instance, "create-1")).?;
    persistence.result = .committed;
    const replay = try control.createHandoffTask(source, &instance, "create-1", workspace, null, model, null, null, .manual);
    try std.testing.expect(replay.existing and replay.id == id);
    source.referenced = "104";
    source.canonical = "109";
    try std.testing.expect(control.inboxManagement().record_detail_fn(&control, binding, try .init("104"), try .init("109")));
    const links = try control.listHandoff(a, binding, source.account, "101");
    defer a.free(links);
    try std.testing.expectEqual(@as(usize, 2), links.len);
    try control.changeHandoff(source, .prefer, id);
    try control.changeHandoff(source, .unlink, prior);
    const restored = try product_task.history.decode(a, bytes[0..persistence.len], product_control.persistenceLimits(.{}, 16));
    defer {
        var owned = restored;
        owned.deinit();
    }
    for (restored.value.tasks) |record| {
        if (record.id == prior) try std.testing.expect(record.handoff == null);
        if (record.id == id) try std.testing.expect(record.handoff.?.preferred and record.handoff.?.contains("101") and record.handoff.?.contains("109"));
    }
    try std.testing.expectError(error.TaskPersistenceUnavailable, control.lookupHandoffReceipt(binding, source.account, "another-store", "create-1"));

    // Link the released session to a separate task, then observe a redirect
    // joining two previously independent defaults.
    source.referenced = "207";
    source.canonical = "207";
    const port = control.inboxManagement();
    try std.testing.expect(port.record_detail_fn(port.context, binding, try .init("207"), try .init("207")));
    try control.changeHandoff(source, .link, prior);
    try std.testing.expect(port.record_detail_fn(port.context, binding, try .init("207"), try .init("109")));
    const merged = try control.listHandoff(a, binding, source.account, "207");
    defer a.free(merged);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
    for (merged) |session| try std.testing.expect(!session.preferred);
    source.canonical = "109";
    persistence.result = .failed;
    try std.testing.expectError(error.TaskPersistenceFailed, control.changeHandoff(source, .prefer, id));
    try std.testing.expect(!control.testTask(id).?.durable.handoff.?.preferred);
    persistence.result = .committed;
    try control.changeHandoff(source, .prefer, id);

    const previous_account = control.inbox.account_scope.?;
    _ = try control.inbox.confirmMember(binding, try .init("another-member"));
    try std.testing.expectError(error.HandoffConflict, control.listHandoff(a, binding, &previous_account, "109"));
    const other = try control.listHandoff(a, binding, &control.inbox.account_scope.?, "109");
    defer a.free(other);
    try std.testing.expectEqual(@as(usize, 0), other.len);
    try std.testing.expect(try control.lookupHandoffReceipt(binding, &control.inbox.account_scope.?, &instance, "create-1") == null);
}

test "adding projects and first Task creation beyond sixteen project entries" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .max_tasks = 1 }, productControlConfiguration());
    defer control.deinit();
    try installControlExecution(&control);
    for (0..20) |index| {
        var buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "project-{d}", .{index});
        try tmp.dir.createDir(std.testing.io, name, .default_dir);
        const path = try tmp.dir.realPathFileAlloc(std.testing.io, name, std.testing.allocator);
        defer std.testing.allocator.free(path);
        const project = try control.openWorkspace(.{ .workspace_root = path, .intent = .project, .trust = .explicitly_trusted });
        try std.testing.expect(control.workspace.facts(project).?.project_entry);
    }

    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const directory = try control.openWorkspace(.{ .workspace_root = root, .intent = .directory, .trust = .explicitly_trusted });
    const facts = control.workspace.facts(directory).?;
    try std.testing.expect(!facts.project_entry);
    const task = try control.createTaskForWorkspace(.{ .manual = .{
        .workspace_id = directory,
        .expected_epoch = facts.epoch,
        .ensure_project_entry = true,
    } }, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    try std.testing.expect(control.workspace.facts(directory).?.project_entry);
    try std.testing.expectEqual(directory, control.testTask(task).?.durable.workspace_id);
    try std.testing.expectEqual(@as(?u64, directory), try control.taskProjectId(task));

    try control.removeProjectAtEpoch(directory, facts.epoch);
    try std.testing.expectEqual(directory, try control.openWorkspace(.{ .workspace_root = root, .intent = .project, .trust = .explicitly_trusted }));
    try std.testing.expect(control.workspace.facts(directory).?.project_entry);
}

test "Manual Task persistence failure keeps Product Task usable in memory" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var persistence: TaskPersistenceProbe = .{};
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capability();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        },
        configuration,
    );
    defer control.deinit();
    try installControlExecution(&control);
    const workspace_id = try control.openWorkspace(productControlTaskInput());
    var projection_storage: [1]product_control.WorkspaceProjection = undefined;
    const before = try control.copyWorkspaceProjections(&projection_storage);
    const recent_order = before[0].recent_order;
    const epoch = before[0].epoch;

    persistence.result = .failed;
    const task_id = try control.createTaskForWorkspace(.{ .manual = .{
        .workspace_id = workspace_id,
        .expected_epoch = epoch,
    } }, workspace_id, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    const after = try control.copyWorkspaceProjections(&projection_storage);
    try std.testing.expect(after[0].recent_order > recent_order);
    var snapshot_storage: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_storage);
    var task_id_storage: [32]u8 = undefined;
    const task_id_json = try std.fmt.bufPrint(&task_id_storage, "\"id\":\"{d}\"", .{task_id});
    try std.testing.expect(std.mem.indexOf(u8, snapshot, task_id_json) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"taskHistoryPersistenceHealth\":\"write_failed\"",
    ) != null);
}

test "Task model selection during a Run persists intent for the next explicit admission" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 3,
    }, productControlConfiguration());
    defer control.deinit();
    try installControlExecution(&control);
    installTwoModelCatalog(&control);
    const id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const task = control.testTask(id).?;
    const epoch = task.durable.binding_epoch;
    const profile = task.durable.permission_profile;
    fake_core.setSessionPlan(.controlled);
    var released = false;
    defer if (!released) fake_core.releaseControlled();
    const first = try runPreparedTask(&control, id, .{ .text = "first frozen model" });
    try std.testing.expect(first != 0);
    try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");
    try std.testing.expectEqual(@as(u64, 2), try control.selectTaskModel(id, taskModelSelectionInput(&control, 1, "fixture-model-2")));
    try std.testing.expectError(error.TaskModelMismatch, control.selectTaskModel(id, taskModelSelectionInput(&control, 1, "fixture-model")));
    try expectFakeSessionModel(0, "fixture-model");
    try std.testing.expectEqualStrings("fixture-model", task.durable.runs[0].?.execution_model);
    fake_core.releaseControlled();
    released = true;
    var settled = beginControlWait(&control);
    while (true) : (try settled.next()) {
        try control.drainAgentEvents();
        control.syncLifecycle();
        if (task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
    }
    _ = try control.runTaskAtBinding(id, epoch, .{ .text = "explicit latest intent" });
    var completed = false;
    var ended = beginControlWait(&control);
    while (true) : (try ended.next()) {
        try control.drainAgentEvents();
        control.syncLifecycle();
        if (task.durable.runs[1]) |*run| if (task_state.terminalPayload(run) != null) {
            completed = true;
            break;
        };
    }
    try std.testing.expect(completed);
    try std.testing.expectEqualStrings("fixture-model", task.durable.runs[0].?.execution_model);
    try std.testing.expectEqualStrings("fixture-model-2", task.durable.runs[1].?.execution_model);
    try std.testing.expectEqualStrings("fixture-model-2", (try control.task_runtime.testExecutionInput(id)).target.model);
    try expectFakeSessionModel(0, "fixture-model-2");
    try std.testing.expectEqual(epoch, task.durable.binding_epoch);
    try std.testing.expectEqual(profile, task.durable.permission_profile);
    const order_before = task.durable.recent_order;
    _ = try product_control.TestSupport.retryTaskSessionClose(&control, id);
    try std.testing.expectEqual(order_before, task.durable.recent_order);
    var detached = false;
    var detaching = beginControlWait(&control);
    while (true) : (try detaching.next()) {
        try control.drainAgentEvents();
        control.syncLifecycle();
        if (task.runtime.attachment == .detached) {
            detached = true;
            break;
        }
    }
    try std.testing.expect(detached);
    try std.testing.expectEqual(@as(u64, 3), try control.selectTaskModel(id, taskModelSelectionInput(&control, 2, "fixture-model")));
    try std.testing.expectEqualStrings("fixture-model-2", task.durable.execution_model);
    try std.testing.expectEqualStrings("fixture-model", task.durable.model_intent.?.model_id);
    try std.testing.expect(task.runtime.attachment == .detached);
}

/// fixture-model offers three efforts and defaults to max; fixture-model-2
/// offers none.
fn installReasoningCatalog(control: *product_control.Runtime) !void {
    const models = [_]models_contract.ModelView{
        .{
            .id = "fixture-model",
            .display_name = "Fixture model",
            .metadata = .{ .capabilities = .{ .image_input = false } },
            .reasoning_effort = .{ .efforts = &.{ .low, .high, .max }, .selected = .max },
        },
        .{ .id = "fixture-model-2", .display_name = "Fixture model 2" },
    };
    try product_control.TestSupport.replaceMetaskCatalog(control, &models, "fixture-model");
}

fn waitTaskRunSettled(control: *product_control.Runtime, task_id: u64, index: usize) !void {
    const task = control.testTask(task_id).?;
    var wait = beginControlWait(control);
    while (true) : (try wait.next()) {
        try control.drainAgentEvents();
        control.syncLifecycle();
        if (task.durable.runs[index]) |*run| if (task_state.terminalPayload(run) != null and
            task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) return;
    }
}

fn fakeSessionEffort(index: usize) ?[]const u8 {
    return fake_core.sessions[index].reasoningEffort();
}

fn reasoningEffortUpdates() usize {
    fake_core.lock();
    defer fake_core.unlock();
    return fake_core.reasoning_effort_updates;
}

test "a model's remembered reasoning effort reaches every Task's next Run on it" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 2 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var records: product_control.TestSupport.RunLog = .{ .only = .@"task.reasoning_effort_update_failed" };
    var config = productControlConfiguration();
    config.log_sink = records.sink();
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 2,
        .max_runs_per_task = 3,
    }, config);
    defer control.deinit();
    var vault: TaskModelsVault = .{};
    try control.startCustomProviders(root, vault.port());
    defer control.stopCustomProviders();
    try installControlExecution(&control);
    try installReasoningCatalog(&control);
    const model: models_contract.ModelRef = .{ .source_id = models_contract.metask_source_id, .model_id = "fixture-model" };
    const first = try control.createTask(productControlTaskInput(), newTaskModelSelectionInput(&control, "fixture-model"));
    const second = try control.createTask(productControlTaskInput(), newTaskModelSelectionInput(&control, "fixture-model"));

    // Never chosen: the Run still sets the effort, and asks for the default.
    _ = try runPreparedTask(&control, first, .{ .text = "never chosen" });
    try waitTaskRunSettled(&control, first, 0);
    try std.testing.expectEqual(@as(usize, 1), reasoningEffortUpdates());
    try std.testing.expectEqual(@as(?[]const u8, null), fakeSessionEffort(0));

    // Chosen while working in the first Task, it reaches the second Task's next Run.
    try std.testing.expectEqual(models_contract.ReasoningEffortResult.accepted, control.setModelReasoningEffort(model, .low));
    _ = try runPreparedTask(&control, second, .{ .text = "after the choice" });
    try waitTaskRunSettled(&control, second, 0);
    try std.testing.expectEqualStrings("low", fakeSessionEffort(1).?);
    // Every Run sets it, the same value included.
    _ = try runPreparedTask(&control, first, .{ .text = "same choice" });
    try waitTaskRunSettled(&control, first, 1);
    _ = try runPreparedTask(&control, second, .{ .text = "same choice again" });
    try waitTaskRunSettled(&control, second, 1);
    try std.testing.expectEqual(@as(usize, 4), reasoningEffortUpdates());
    try std.testing.expectEqualStrings("low", fakeSessionEffort(0).?);
    try std.testing.expectEqualStrings("low", fakeSessionEffort(1).?);

    // A model that offers no choice asks for its default.
    _ = try control.selectTaskModel(second, taskModelSelectionInput(&control, 1, "fixture-model-2"));
    _ = try runPreparedTask(&control, second, .{ .text = "other model" });
    try waitTaskRunSettled(&control, second, 2);
    try std.testing.expectEqual(@as(?[]const u8, null), fakeSessionEffort(1));

    // A Session refusing the effort does not keep the message from running.
    try std.testing.expectEqual(@as(usize, 0), records.count);
    fake_core.lock();
    fake_core.forced_reasoning_effort_status = wire.STATUS_INVALID_ARGUMENT;
    fake_core.unlock();
    _ = try runPreparedTask(&control, first, .{ .text = "refused effort" });
    try waitTaskRunSettled(&control, first, 2);
    try std.testing.expect(task_state.terminalPayload(&control.testTask(first).?.durable.runs[2].?).?.outcome == .completed);
    try std.testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"task.reasoning_effort_update_failed", .warn, .{ .task_id = first, .origin = "internal", .@"error" = "CoreCallFailed" });
}

test "a scheduled Task's Run uses the effort remembered for its model" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, root);
    defer automatic_root.deinit();
    var schedule_support: TestScheduleSupport = .{};
    var task_persistence: TaskPersistenceProbe = .{};
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_tasks = 1,
        .max_scheduled_tasks = 1,
        .max_runs_per_task = 1,
    }, .{
        .change_notifier = default_change_notifier,
        .directories = .{ .testing_automatic_workspace_root = &automatic_root },
        .schedule_timer = schedule_support.timer(),
        .schedule_persistence = schedule_support.persistence(),
        .schedule_notifier = schedule_support.notifier(),
        .task_persistence = task_persistence.capability(),
    });
    defer control.deinit();
    var vault: TaskModelsVault = .{};
    try control.startCustomProviders(root, vault.port());
    defer control.stopCustomProviders();
    try installControlExecution(&control);
    try installReasoningCatalog(&control);
    try std.testing.expectEqual(models_contract.ReasoningEffortResult.accepted, control.setModelReasoningEffort(
        .{ .source_id = models_contract.metask_source_id, .model_id = "fixture-model" },
        .high,
    ));
    const schedule_id = try control.createScheduledTask(.{
        .title = "Morning summary",
        .model_selection = newTaskModelSelectionInput(&control, "fixture-model"),
        .approval_mode = .manual,
        .input = "Summarize",
        .recurrence = .{ .once = .{ .at_unix_seconds = 2_000 } },
    });
    const task_id = try control.runScheduledTaskNow(schedule_id, 1);
    try waitTaskRunSettled(&control, task_id, 0);
    try std.testing.expectEqual(@as(usize, 1), reasoningEffortUpdates());
    try std.testing.expectEqualStrings("high", fakeSessionEffort(0).?);
}

test "Task model selection save failure preserves installed execution and unknown blocks new admission" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };
    {
        var configuration = productControlConfiguration();
        configuration.task_persistence = persistence.capability();
        var control = try product_control.Runtime.init(
            std.testing.allocator,
            std.testing.io,
            runtime.runtimePort(),
            .{
                .worker_count = 1,
                .queue_capacity = 1,
                .max_tasks = 2,
                .max_runs_per_task = 1,
            },
            configuration,
        );
        defer control.deinit();
        try installControlExecution(&control);
        installTwoModelCatalog(&control);
        const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
        const projection_before = control.projectionBytesForTest();
        try expectFakeSessionModel(0, "fixture-model");
        persistence.result = .failed;
        try std.testing.expectError(error.TaskPersistenceFailed, control.selectTaskModel(
            task_id,
            taskModelSelectionInput(&control, 1, "fixture-model-2"),
        ));
        const after = try control.taskExecutionIdentity(task_id);
        try std.testing.expectEqualStrings("fixture-model", after.model);
        try expectFakeSessionModel(0, "fixture-model");
        try std.testing.expectEqualStrings("fixture-model", control.testTaskConst(task_id).?.durable.model_intent.?.model_id);
        try std.testing.expect(control.projectionBytesForTest() >= projection_before);
    }

    persistence.result = .committed;
    {
        var configuration = productControlConfiguration();
        configuration.task_persistence = persistence.capability();
        var control = try product_control.Runtime.init(
            std.testing.allocator,
            std.testing.io,
            runtime.runtimePort(),
            .{
                .worker_count = 1,
                .queue_capacity = 1,
                .max_tasks = 2,
                .max_runs_per_task = 1,
            },
            configuration,
        );
        defer control.deinit();
        try installControlExecution(&control);
        installTwoModelCatalog(&control);
        const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
        const projection_before = control.projectionBytesForTest();
        persistence.result = .outcome_unknown;
        try std.testing.expectError(error.TaskPersistenceOutcomeUnknown, control.selectTaskModel(
            task_id,
            taskModelSelectionInput(&control, 1, "fixture-model-2"),
        ));
        const after = try control.taskExecutionIdentity(task_id);
        try std.testing.expectEqualStrings("fixture-model", after.model);
        try expectFakeSessionModel(0, "fixture-model");
        try std.testing.expectEqualStrings("fixture-model-2", control.testTaskConst(task_id).?.durable.model_intent.?.model_id);
        try std.testing.expect(control.projectionBytesForTest() >= projection_before);
        try std.testing.expectError(error.TaskPersistenceOutcomeUnknown, control.runTask(task_id, .{ .text = "must wait for canonical history" }));
    }
}

test "automatic Workspace admission is Task-owned with explicit Skill unavailability" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 2,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer automatic_root.deinit();
    var checkpoint_tmp = std.testing.tmpDir(.{});
    defer checkpoint_tmp.cleanup();
    var checkpoint_root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const checkpoint_root_len = try checkpoint_tmp.dir.realPath(
        std.testing.io,
        &checkpoint_root_storage,
    );
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(
        std.testing.io,
        checkpoint_root_storage[0..checkpoint_root_len],
    );
    defer checkpoint_store.deinit();
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 2,
            .max_runs_per_task = 2,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{ .testing_automatic_workspace_root = &automatic_root },
            .completion_factory = .{ .create_fn = fixture.createCompletion },
            .task_persistence = persistence.capability(),
            .checkpoint_store = .{ .file_store = &checkpoint_store },
        },
    );
    defer control.deinit();
    try installControlExecution(&control);

    _ = try control.openWorkspace(productControlTaskInput());
    var user_projection_storage: [3]product_control.WorkspaceProjection = undefined;
    const before = try control.copyWorkspaceProjections(&user_projection_storage);
    const manual_recent_order = before[0].recent_order;

    const first_task = try control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    const first_workspace = try control.taskWorkspaceId(first_task);
    try std.testing.expectEqual(
        product_control.WorkspaceKind.automatic,
        try control.workspaceKind(first_workspace),
    );
    try std.testing.expectEqual(
        product_control.CatalogAvailability.unavailable,
        (try control.taskCatalog(first_task)).availability,
    );
    const after_first = try control.copyWorkspaceProjections(&user_projection_storage);
    try std.testing.expectEqual(@as(usize, 2), after_first.len);
    const projected_manual = for (after_first) |workspace| {
        if (workspace.kind == .manual) break workspace;
    } else return error.TestUnexpectedResult;
    const projected_automatic = for (after_first) |workspace| {
        if (workspace.kind == .automatic) break workspace;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(manual_recent_order, projected_manual.recent_order);
    try std.testing.expectEqual(first_workspace, projected_automatic.id);
    var automatic_snapshot_storage: [128 * 1024]u8 = undefined;
    const automatic_snapshot = try control.writeAggregateFixture(
        &automatic_snapshot_storage,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        automatic_snapshot,
        "\"automaticWorkspaces\":true",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        automatic_snapshot,
        "\"kind\":\"automatic\"",
    ) != null);
    try std.testing.expectEqual(@as(usize, 1), try directoryEntryCount(tmp.dir));
    try std.testing.expectError(
        error.WorkspaceUnavailable,
        control.createTaskInWorkspace(first_workspace, try control.workspaceEpoch(first_workspace), try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null }),
    );
    try std.testing.expectError(
        error.CatalogUnavailable,
        control.runTask(first_task, .{ .skill = .{
            .skill_id = fixture.fixture_skill_id,
            .catalog_revision = fixture.fixture_catalog_revision,
            .selection_revision = 1,
            .argument_values = &.{},
        } }),
    );

    const second_task = try control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    const second_workspace = try control.taskWorkspaceId(second_task);
    try std.testing.expect(first_workspace != second_workspace);
    try std.testing.expectEqual(@as(usize, 2), try directoryEntryCount(tmp.dir));

    try control.renameTask(second_task, "Preset title");
    _ = try runPreparedTask(&control, second_task, .{ .text = "must not replace preset" });
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    var preset_title_snapshot: [128 * 1024]u8 = undefined;
    const preset_title_snapshot_bytes = try control.writeAggregateFixture(&preset_title_snapshot);
    try std.testing.expect(
        std.mem.indexOf(u8, preset_title_snapshot_bytes, "\"title\":\"Preset title\"") != null,
    );

    fake_core.setCompletionTitle("Generated task title");
    fake_core.controlNextCompletion();
    var completion_released = false;
    defer if (!completion_released) fake_core.releaseCompletion();
    fake_core.setSessionPlan(.controlled);
    _ = try runPreparedTask(&control, first_task, .{ .text = "automatic text run" });
    try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");
    var provisional_title_snapshot: [128 * 1024]u8 = undefined;
    const provisional_title_snapshot_bytes = try control.writeAggregateFixture(
        &provisional_title_snapshot,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            provisional_title_snapshot_bytes,
            "\"title\":\"automatic text run\"",
        ) != null,
    );
    fake_core.releaseControlled();
    fake_core.waitCompletionEntered();
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    try waitHistoryNeedle(
        &control,
        &persistence,
        "\"checkpoint_anchor\":\"available\"",
    );
    fake_core.lock();
    const completion_requests = fake_core.completion_requests;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), completion_requests);
    try waitSetTaskArchived(&control, first_task);
    try control.deleteTask(first_task);
    var deleting_snapshot_storage: [128 * 1024]u8 = undefined;
    const deleting_snapshot = try control.writeAggregateFixture(&deleting_snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        deleting_snapshot,
        "\"deletionStatus\":\"deleting\"",
    ) != null);
    try std.testing.expectEqual(first_workspace, try control.taskWorkspaceId(first_task));
    fake_core.releaseCompletion();
    completion_released = true;
    try waitTaskDeleted(&control, first_task);
    try std.testing.expectError(
        error.UnknownWorkspace,
        control.workspaceEpoch(first_workspace),
    );
    try std.testing.expectEqual(@as(usize, 2), try directoryEntryCount(tmp.dir));
    try std.testing.expectEqual(
        product_control.WorkspaceKind.automatic,
        try control.workspaceKind(second_workspace),
    );
    try std.testing.expectEqual(
        product_control.CatalogAvailability.unavailable,
        (try control.taskCatalog(second_task)).availability,
    );
}

test "automatic Workspace creation rolls back record and empty directory on Session failure" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer automatic_root.deinit();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 2,
            .max_runs_per_task = 1,
        },
        .{ .change_notifier = default_change_notifier, .directories = .{ .testing_automatic_workspace_root = &automatic_root } },
    );
    defer control.deinit();
    try installControlExecution(&control);
    _ = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const revision = control.currentRevision();

    try std.testing.expectError(
        error.SessionCapacity,
        control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null }),
    );
    try std.testing.expectEqual(revision, control.currentRevision());
    try std.testing.expectEqual(@as(usize, 0), try directoryEntryCount(tmp.dir));
}

test "custom schedule creates updates and launches manual and timed Tasks through source authority" {
    try testScheduledSourceAuthority(.{ .interval = .{ .start_at_unix_seconds = 2_000, .every_seconds = 300 } }, .completed);
}

test "calendar schedule launches manual and timed Tasks through the same durable source authority" {
    try testScheduledSourceAuthority(.{ .calendar = .{ .start_at_unix_seconds = 2_000, .timezone = .@"Asia/Shanghai", .frequency = .daily } }, .failed);
}

fn testScheduledSourceAuthority(recurrence: product_control.ScheduledTaskRecurrence, timed_outcome: enum { completed, failed }) !void {
    fake_core.reset();
    var wakes: ControlWakes = .{};
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 2,
        .event_ready_notifier = .{ .context = &wakes, .notify_fn = ControlWakes.eventReady },
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, root_storage[0..root_len]);
    defer automatic_root.deinit();
    var schedule: TestScheduleSupport = .{};
    var history: TaskPersistenceProbe = .{};
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 2,
        .max_scheduled_tasks = 1,
        .max_runs_per_task = 1,
    }, .{
        .directories = .{ .testing_automatic_workspace_root = &automatic_root },
        .schedule_timer = schedule.timer(),
        .schedule_persistence = schedule.persistence(),
        .task_persistence = history.capability(),
        .change_notifier = .{ .context = &wakes, .wake = ControlWakes.changed },
    });
    defer control.deinit();
    var vault: TaskModelsVault = .{};
    defer TaskModelsVault.delete(&vault, TaskModelsVault.slot) catch unreachable;
    try control.startCustomProviders(root_storage[0..root_len], vault.port());
    defer control.stopCustomProviders();
    const probe = try configureTaskRebindTarget(&control);
    try std.testing.expect(control.custom_providers.rememberPreference(probe.model).accepted);
    control.setScheduleBackgroundAvailableNoFail(true);
    const id = try control.createScheduledTask(.{
        .title = "Custom schedule",
        .model_selection = try product_control.TestSupport.fixtureModelSelection(&control),
        .approval_mode = .manual,
        .input = "Review work",
        .recurrence = .{ .once = .{ .at_unix_seconds = 2_000 } },
    });
    try control.updateScheduledTask(id, 1, .{
        .title = "Updated custom schedule",
        .model_selection = try product_control.TestSupport.fixtureModelSelection(&control),
        .approval_mode = .manual,
        .input = "Review work",
        .recurrence = recurrence,
    });
    const first = try control.runScheduledTaskNow(id, 2);
    // The Run ends on its worker; its events and its end each wake Control.
    var first_completed = wakes.begin();
    while (true) : (try first_completed.next()) {
        try control.drainAgentEvents();
        if (control.schedule.store.find(id).?.occurrences()[0].task_outcome == .completed) break;
    }
    if (recurrence == .calendar) {
        var snapshot_storage: [512 * 1024]u8 = undefined;
        const snapshot = try control.writeAggregateFixture(&snapshot_storage);
        try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"kind\":\"calendar\"") != null);
        try std.testing.expectEqual(@as(u64, 2), try control.scheduledTaskEpoch(id));
    }
    const previous_order = control.testTaskConst(first).?.durable.recent_order;
    fake_core.setNextPlan(switch (timed_outcome) {
        .completed => .controlled,
        .failed => .model_error_controlled,
    });
    defer fake_core.releaseControlled();
    schedule.now = 2_000;
    control.onScheduledTaskTimer();
    const occurrence = control.schedule.store.find(id).?.last_occurrence.?;
    try std.testing.expectEqual(@as(u64, 2_000), occurrence.planned_at_unix_seconds);
    try std.testing.expectEqual(@as(u64, 2), occurrence.task_id);
    try std.testing.expect(first != occurrence.task_id);
    const timed = control.testTaskConst(occurrence.task_id).?;
    try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");
    const running_order = timed.durable.recent_order;
    fake_core.releaseControlled();
    var timed_ended = wakes.begin();
    while (true) : (try timed_ended.next()) {
        try control.drainAgentEvents();
        if (task_state.productTerminalFacts(&timed.durable.runs[0].?)) |terminal| {
            try std.testing.expectEqual(switch (timed_outcome) {
                .completed => task_state.RunOutcome.completed,
                .failed => task_state.RunOutcome.failed,
            }, terminal.outcome);
            break;
        }
    }
    try std.testing.expectEqual(running_order + 1, timed.durable.recent_order);
    try std.testing.expectEqual(previous_order + 1, running_order);
    // The first Task was created, explicitly started with Run now, and completed.
    try std.testing.expectEqual(@as(u64, 3), previous_order);
    for ([_]u64{ first, occurrence.task_id }) |task_id| {
        const execution = control.testTaskConst(task_id).?.runtime.executionConst().?;
        try std.testing.expectEqualStrings("custom_provider:" ++ TaskModelsVault.slot, execution.provider_id);
        try std.testing.expectEqualStrings("other-model", execution.model);
        try std.testing.expectEqual(models_contract.Protocol.openai_responses, execution.protocol);
    }
}

test "Text schedule updates preserve historical Task profiles and create fresh automatic Workspaces" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 2,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "automatic-a", .default_dir);
    try tmp.dir.createDir(std.testing.io, "automatic-b", .default_dir);
    try tmp.dir.createDir(std.testing.io, "configuration", .default_dir);
    var root_a_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var root_b_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var configuration_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_a_len = try tmp.dir.realPathFile(
        std.testing.io,
        "automatic-a",
        &root_a_storage,
    );
    const root_b_len = try tmp.dir.realPathFile(
        std.testing.io,
        "automatic-b",
        &root_b_storage,
    );
    const configuration_len = try tmp.dir.realPathFile(
        std.testing.io,
        "configuration",
        &configuration_storage,
    );
    var automatic_configuration = try product_control.AutomaticWorkspaceRootConfigurationFileStore.init(
        std.testing.io,
        configuration_storage[0..configuration_len],
    );
    defer automatic_configuration.deinit();
    var schedule_support: TestScheduleSupport = .{};
    var task_persistence: TaskPersistenceProbe = .{};
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 2,
            .max_scheduled_tasks = 1,
            .max_runs_per_task = 1,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{
                .automatic_workspace_system_root = root_a_storage[0..root_a_len],
                .automatic_workspace_configuration_store = &automatic_configuration,
            },
            .schedule_timer = schedule_support.timer(),
            .schedule_persistence = schedule_support.persistence(),
            .task_persistence = task_persistence.capability(),
        },
    );
    defer control.deinit();
    try installControlExecution(&control);

    const default_schedule = try control.createScheduledTask(.{
        .title = "Independent brief",
        .model_selection = try product_control.TestSupport.fixtureModelSelection(&control),
        .approval_mode = .full_access,
        .input = "Summarize current work",
        .recurrence = .{ .interval = .{
            .start_at_unix_seconds = 2_000,
            .every_seconds = 3_600,
        } },
    });
    const commits_before_rejection = schedule_support.commits;
    try std.testing.expectError(
        error.InvalidScheduledTaskInput,
        control.createScheduledTask(.{
            .title = "Empty schedule input",
            .model_selection = try product_control.TestSupport.fixtureModelSelection(&control),
            .approval_mode = .manual,
            .input = "",
            .recurrence = .{ .once = .{ .at_unix_seconds = 2_000 } },
        }),
    );
    try std.testing.expectEqual(commits_before_rejection, schedule_support.commits);

    const first_task = try control.runScheduledTaskNow(default_schedule, 1);
    const first_workspace = try control.taskWorkspaceId(first_task);
    try std.testing.expectEqual(
        product_control.WorkspaceKind.automatic,
        try control.workspaceKind(first_workspace),
    );
    try waitControlSnapshot(&control, "\"taskOutcome\":\"completed\"");
    try std.testing.expectEqual(
        product_control.PermissionProfile.full_access,
        try control.taskPermissionProfile(first_task),
    );
    const root_generation = control.automaticWorkspaceRootConfiguration().generation;
    try control.chooseAutomaticWorkspaceRoot(
        root_generation,
        root_b_storage[0..root_b_len],
    );

    try control.updateScheduledTask(default_schedule, 1, .{
        .title = "Independent brief",
        .model_selection = try product_control.TestSupport.fixtureModelSelection(&control),
        .approval_mode = .manual,
        .input = "Summarize current work",
        .recurrence = .{ .interval = .{
            .start_at_unix_seconds = 2_000,
            .every_seconds = 3_600,
        } },
    });
    try std.testing.expectEqual(
        @as(u64, 2),
        try control.scheduledTaskEpoch(default_schedule),
    );
    var updated_snapshot_storage: [128 * 1024]u8 = undefined;
    const updated_snapshot = try control.writeAggregateFixture(&updated_snapshot_storage);
    const schedules_offset = std.mem.indexOf(
        u8,
        updated_snapshot,
        "\"scheduledTasks\":[",
    ) orelse return error.TestUnexpectedResult;
    const tasks_relative_offset = std.mem.indexOf(
        u8,
        updated_snapshot[schedules_offset..],
        "],\"tasks\":[",
    ) orelse return error.TestUnexpectedResult;
    const tasks_offset = schedules_offset + tasks_relative_offset;
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            updated_snapshot[schedules_offset..tasks_offset],
            "\"approvalMode\":\"manual\"",
        ) != null,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            updated_snapshot[tasks_offset..],
            "\"permissionProfile\":\"full_access\"",
        ) != null,
    );

    const second_task = try control.runScheduledTaskNow(default_schedule, 2);
    const second_workspace = try control.taskWorkspaceId(second_task);
    try std.testing.expect(first_task != second_task);
    try std.testing.expect(first_workspace != second_workspace);
    try std.testing.expectEqual(
        product_control.PermissionProfile.full_access,
        try control.taskPermissionProfile(first_task),
    );
    try std.testing.expectEqual(
        product_control.PermissionProfile.approval_required,
        try control.taskPermissionProfile(second_task),
    );
    try std.testing.expectEqual(
        product_control.WorkspaceKind.automatic,
        try control.workspaceKind(second_workspace),
    );
    var projection_storage: [2]product_control.WorkspaceProjection = undefined;
    const projections = try control.copyWorkspaceProjections(
        &projection_storage,
    );
    try std.testing.expectEqual(@as(usize, 2), projections.len);
    for (projections) |workspace| {
        try std.testing.expectEqual(
            product_control.WorkspaceKind.automatic,
            workspace.kind,
        );
        try std.testing.expectEqual(@as(u64, 0), workspace.recent_order);
        if (workspace.id == first_workspace) {
            try std.testing.expect(std.mem.startsWith(
                u8,
                workspace.canonical_root,
                root_a_storage[0..root_a_len],
            ));
        } else if (workspace.id == second_workspace) {
            try std.testing.expect(std.mem.startsWith(
                u8,
                workspace.canonical_root,
                root_b_storage[0..root_b_len],
            ));
        } else return error.TestUnexpectedResult;
    }

    const root_a = try tmp.dir.openDir(std.testing.io, "automatic-a", .{ .iterate = true });
    defer root_a.close(std.testing.io);
    const root_b = try tmp.dir.openDir(std.testing.io, "automatic-b", .{ .iterate = true });
    defer root_b.close(std.testing.io);
    try std.testing.expectEqual(@as(usize, 1), try directoryEntryCount(root_a));
    try std.testing.expectEqual(@as(usize, 1), try directoryEntryCount(root_b));
    var snapshot_storage: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"target\"") == null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"permissionProfile\":\"full_access\",\"permissionInteraction\":\"noninteractive\"",
    ) != null);
}

test "schedule rejection retains the automatic Task created before a full Run queue" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 3,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer automatic_root.deinit();
    var schedule_support: TestScheduleSupport = .{};
    var task_persistence: TaskPersistenceProbe = .{};
    var records: product_control.TestSupport.RunLog = .{};
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 3,
            .max_scheduled_tasks = 1,
            .max_runs_per_task = 1,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{ .testing_automatic_workspace_root = &automatic_root },
            .log_sink = records.sink(),
            .schedule_timer = schedule_support.timer(),
            .schedule_persistence = schedule_support.persistence(),
            .task_persistence = task_persistence.capability(),
        },
    );
    defer control.deinit();
    try installControlExecution(&control);

    const schedule_id = try control.createScheduledTask(.{
        .title = "Queued brief",
        .model_selection = try product_control.TestSupport.fixtureModelSelection(&control),
        .approval_mode = .manual,
        .input = "Summarize current work",
        .recurrence = .{ .once = .{ .at_unix_seconds = 2_000 } },
    });
    fake_core.setNextPlan(.controlled);
    defer fake_core.releaseControlled();
    const running_task = try control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    const queued_task = try control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    _ = try runPreparedTask(&control, running_task, .{ .text = "hold worker" });
    try waitControlSnapshot(
        &control,
        "\"currentRunPhase\":\"running\"",
    );
    _ = try runPreparedTask(&control, queued_task, .{ .text = "fill queue" });

    try std.testing.expectError(
        error.QueueFull,
        control.runScheduledTaskNow(schedule_id, 1),
    );
    try std.testing.expectEqual(7, records.count);
    try records.expect(0, .@"storage.opened", .info, .{ .store = "schedules", .migrations_applied = 0 });
    for ([_]u64{ running_task, queued_task, 3 }, 0..) |id, i| {
        const run = &control.testTask(id).?.durable.runs[0].?;
        try records.expect(i + 1, .@"run.started", .info, .{ .task_id = id, .run_id = run.id, .entry = "text", .run_generation = 1, .execution_generation = run.execution_generation, .model = .{ .id = run.execution_model, .protocol = @tagName(run.execution_protocol) }, .source = @tagName(run.model_error_source.?), .process_number = null, .permission_profile = @tagName(run.permission_profile), .attachment_count = 0 });
    }
    try records.expect(4, .@"run.finished", .@"error", .{ .task_id = 3, .outcome = "interrupted", .cause = "queue_capacity_failure", .interruption = "none", .origin = "internal" });
    try records.expect(5, .@"schedule.occurrence", .@"error", .{ .schedule_id = schedule_id, .source = "manual", .result = "rejected", .reason = "capacity_reached", .late_s = 0, .missed_points = 0, .task_id = 3, .origin = "internal" });
    try records.expect(6, .@"schedule.needs_attention", .@"error", .{ .schedule_id = schedule_id, .reason = "capacity_reached", .origin = "internal" });
    try std.testing.expectEqual(@as(usize, 3), try directoryEntryCount(tmp.dir));
    var snapshot_storage: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"result\":\"rejected\",\"taskId\":\"3\",\"reason\":\"capacity_reached\"",
    ) != null);
}

test "Workspace reauthorization reschedules the latest catalog query" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    var skill_enablement_store = try product_skill.enablement.FileStore.init(
        std.testing.io,
        home,
    );
    defer skill_enablement_store.deinit();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{ .canonical_user_home = home },
            .skill_enablement = .{ .file_store = &skill_enablement_store },
        },
    );
    defer control.deinit();
    defer fake_core.releaseCatalogQuery();
    try installControlExecution(&control);

    _ = try control.selectSkillScope(.management, .personal);
    var personal_ready = beginControlWait(&control);
    while (true) : (try personal_ready.next()) {
        try control.drainAgentEvents();
        const personal = control.skillCatalog();
        if (personal.availability == .ready or personal.availability == .degraded)
            break;
    }
    fake_core.setCatalogPlan(.controlled);

    const workspace_id = try control.openWorkspace(productControlTaskInput());
    try chooseWorkspaceSkills(&control, workspace_id);
    fake_core.waitCatalogQueryEntered();
    try control.removeWorkspace(workspace_id);
    const reauthorized_id = try control.openWorkspace(productControlTaskInput());
    try std.testing.expectEqual(workspace_id, reauthorized_id);
    try chooseWorkspaceSkills(&control, workspace_id);
    try std.testing.expectEqual(
        product_control.CatalogAvailability.loading,
        (try control.workspaceCatalog(workspace_id)).availability,
    );

    fake_core.setCatalogPlan(.healthy);
    fake_core.releaseCatalogQuery();
    _ = try waitCatalogReady(&control, workspace_id);
    fake_core.lock();
    const catalog_queries = fake_core.catalog_queries;
    const catalog_releases = fake_core.catalog_releases;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 3), catalog_queries);
    try std.testing.expectEqual(@as(usize, 1), catalog_releases);
}

test "Product Control rejects stale Skill identity before Session or Run mutation and releases catalog on shutdown" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    var skill_enablement_store = try product_skill.enablement.FileStore.init(
        std.testing.io,
        home,
    );
    defer skill_enablement_store.deinit();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{ .canonical_user_home = home },
            .skill_enablement = .{ .file_store = &skill_enablement_store },
        },
    );
    defer control.deinit();
    try installControlExecution(&control);

    const workspace_id = try control.openWorkspace(productControlTaskInput());
    const catalog = try waitCatalogReady(&control, workspace_id);
    try std.testing.expectError(
        error.StaleCatalog,
        control.createTaskInWorkspace(workspace_id, try control.workspaceEpoch(workspace_id), try product_control.TestSupport.fixtureModelSelection(&control), "stale-revision", catalog.selection_revision, .{ .interactive = null }),
    );
    fake_core.lock();
    const sessions_before = fake_core.session_created;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), sessions_before);

    fake_core.setNextPlan(.stale_catalog);
    const task_id = try control.createTaskInWorkspace(workspace_id, try control.workspaceEpoch(workspace_id), try product_control.TestSupport.fixtureModelSelection(&control), catalog.revision, catalog.selection_revision, .{ .interactive = null });
    try std.testing.expectError(
        error.StaleCatalog,
        control.runTask(task_id, .{ .skill = .{
            .skill_id = fixture.fixture_skill_id,
            .catalog_revision = "stale-revision",
            .selection_revision = catalog.selection_revision.?,
            .argument_values = &.{},
        } }),
    );
    fake_core.lock();
    const runs_before = fake_core.run_calls;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), runs_before);

    _ = try runPreparedTask(&control, task_id, .{ .skill = .{
        .skill_id = fixture.fixture_skill_id,
        .catalog_revision = catalog.revision,
        .selection_revision = catalog.selection_revision.?,
        .argument_values = &.{},
    } });
    try waitControlSnapshot(
        &control,
        "\"cause\":\"stale_catalog\"",
    );

    control.shutdownExecutor();
    try runtime.shutdown();
    fake_core.lock();
    const catalog_releases = fake_core.catalog_releases;
    fake_core.unlock();
    // The chooser and the new Run each acquired a workspace catalog.
    try std.testing.expectEqual(@as(usize, 2), fake_core.catalog_queries);
    try std.testing.expectEqual(fake_core.catalog_queries, catalog_releases);
}

test "Product Control refreshes an idle Task from committed policy after an enablement write failure" {
    fake_core.reset();
    fake_core.setCatalogPlan(.query_failure);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    var skill_enablement_store = try product_skill.enablement.FileStore.init(
        std.testing.io,
        home,
    );
    defer skill_enablement_store.deinit();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        },
        .{
            .change_notifier = default_change_notifier,
            .directories = .{ .canonical_user_home = home },
            .skill_enablement = .{ .file_store = &skill_enablement_store },
        },
    );
    defer control.deinit();
    try installControlExecution(&control);

    const workspace_id = try control.openWorkspace(productControlTaskInput());
    try waitCatalogUnavailable(&control, workspace_id);
    fake_core.setNextPlan(.controlled);
    const task_id = try control.createTaskInWorkspace(workspace_id, try control.workspaceEpoch(workspace_id), try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    _ = try runPreparedTask(&control, task_id, .{ .text = "hold refresh" });
    try waitControlSnapshot(
        &control,
        "\"currentRunPhase\":\"running\"",
    );
    try std.testing.expectError(
        error.TaskBusy,
        control.refreshTaskCatalog(
            task_id,
            try control.taskBindingEpoch(task_id),
        ),
    );
    fake_core.releaseControlled();
    try waitControlSnapshot(
        &control,
        "\"terminal\":{\"outcome\":\"completed\"",
    );

    fake_core.setCatalogPlan(.healthy);
    const workspace_epoch = try control.workspaceEpoch(workspace_id);
    try control.refreshWorkspaceCatalog(workspace_id, workspace_epoch);
    _ = try waitCatalogReady(&control, workspace_id);
    var persistence_dir = std.testing.tmpDir(.{});
    defer persistence_dir.cleanup();
    var blocked_dir = std.testing.tmpDir(.{});
    defer blocked_dir.cleanup();
    try blocked_dir.dir.createDir(std.testing.io, product_skill.enablement.file_name, .default_dir);
    // Keep all new persistence effects in test-owned directories. The store
    // capability is borrowed only inside this scope and restored before close.
    const original_dir = skill_enablement_store.dir;
    defer skill_enablement_store.dir = original_dir;
    skill_enablement_store.dir = persistence_dir.dir;
    const selection = try control.setSkillEnabled(.{
        .scope = .{ .project = .{ .workspace_id = workspace_id, .expected_workspace_epoch = workspace_epoch } },
        .skill_policy_key = "review",
        .state = .disabled,
        .expected_catalog_revision = fixture.fixture_catalog_revision,
        .expected_selection_revision = 1,
    });
    const enable: product_control.SkillEnablementMutation = .{
        .scope = .{ .project = .{ .workspace_id = workspace_id, .expected_workspace_epoch = workspace_epoch } },
        .skill_policy_key = "review",
        .state = .enabled,
        .expected_catalog_revision = fixture.fixture_catalog_revision,
        .expected_selection_revision = selection,
    };
    skill_enablement_store.dir = blocked_dir.dir;
    try std.testing.expectError(error.WriteFailed, control.setSkillEnabled(enable));
    skill_enablement_store.dir = persistence_dir.dir;
    try control.refreshWorkspaceCatalog(workspace_id, workspace_epoch);
    const refreshed = try waitCatalogReady(&control, workspace_id);
    try std.testing.expectEqual(selection, refreshed.selection_revision.?);
    try std.testing.expect(!refreshed.skills[0].enabled);
    try control.refreshTaskCatalog(
        task_id,
        try control.taskBindingEpoch(task_id),
    );
    try std.testing.expect(!(try control.taskCatalog(task_id)).skills[0].enabled);
    try std.testing.expectEqual(selection + 1, try control.setSkillEnabled(enable));
    try std.testing.expect(!(try control.taskCatalog(task_id)).skills[0].enabled);
    fake_core.lock();
    const refreshes = fake_core.catalog_refreshes;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), refreshes);
}

test "Task deletion waits for a requested Session close before its worker starts" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .max_tasks = 1,
        .max_runs_per_task = 1,
    }, productControlConfiguration());
    defer control.deinit();
    try installControlExecution(&control);
    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    try control.setTaskArchived(task_id, true);
    const task = control.testTask(task_id).?;
    var lease = try task.runtime.worker_leases.acquire();
    defer if (lease.isActive()) lease.deinit();

    try control.deleteTask(task_id);
    try std.testing.expect(task.runtime.close_requested);
    try std.testing.expect(task.runtime.hasAttachedSession());
    try std.testing.expect(task.runtime.close_thread == null);
    control.syncLifecycle();
    control.syncLifecycle();
    try std.testing.expectEqual(.deleting, task.deletion);
    try std.testing.expect(task.runtime.close_requested);
    try std.testing.expect(task.runtime.close_thread == null);

    lease.deinit();
    try waitTaskDeleted(&control, task_id);
    fake_core.lock();
    const destroyed = fake_core.session_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), destroyed);
}

test "Task deletion retries an off-thread Session release failure" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 2 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .max_tasks = 2,
        .max_runs_per_task = 2,
    }, productControlConfiguration());
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    try control.setTaskArchived(task_id, true);
    fake_core.failNextSessionDestroy();
    try control.deleteTask(task_id);
    try waitControlSnapshot(&control, "\"deletionStatus\":\"failed\"");

    try control.deleteTask(task_id);
    try waitTaskDeleted(&control, task_id);
    fake_core.lock();
    const destroyed = fake_core.session_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), destroyed);
}

test "asynchronous Task deletion commit failure retains an unarchived record" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capability();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        },
        configuration,
    );
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    persistence.result = .failed;
    try control.deleteTask(task_id);
    try waitControlSnapshot(&control, "\"deletionStatus\":\"failed\"");
    try std.testing.expect(!control.testTask(task_id).?.durable.archived);
    try std.testing.expectEqual(
        @as(u64, 1),
        try control.taskBindingEpoch(task_id),
    );
}

test "run.stop_requested is absent when deleting a Task whose last Run completed" {
    var records: product_control.TestSupport.RunLog = .{ .only = .@"run.finished" };
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    const scenario = try ReviewScenario.initConfigured(configuration, 1, .controlled, true);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const run_id = task.runtime.active_run_id;
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"run.finished", .info, .{ .task_id = scenario.task_id, .run_id = run_id, .outcome = "completed", .interruption = "none" });

    records.only = .@"run.stop_requested";
    records.count = 0;
    try scenario.control.deleteTask(scenario.task_id);
    try waitTaskDeleted(&scenario.control, scenario.task_id);
    try std.testing.expectEqual(0, records.count);
}

test "run.stop_requested records the first reason once for a running Run" {
    var records: product_control.TestSupport.RunLog = .{ .only = .@"run.stop_requested" };
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    const scenario = try ReviewScenario.initApproval(configuration, 1, .controlled, true, .manual, "\"currentRunPhase\":\"running\"");
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    const task = scenario.control.testTask(scenario.task_id).?;
    const run_id = task.runtime.active_run_id;
    try std.testing.expectEqual(.running, task_state.runPhase(&task.durable.runs[0].?));
    try scenario.control.cancel(scenario.task_id, run_id);
    try scenario.control.cancel(scenario.task_id, run_id);
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"run.stop_requested", .info, .{ .task_id = scenario.task_id, .run_id = run_id, .reason = "user_cancel" });
    try std.testing.expect(std.mem.indexOf(u8, records.entries[0].fields.json(), "\"origin\"") == null);
}

test "Task deletion releases an idle Session without blocking the caller" {
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .max_tasks = 1,
        .max_runs_per_task = 1,
    }, productControlConfiguration());
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const run_id = try runPreparedTask(&control, task_id, .{ .text = "finish before deletion" });
    fake_core.waitRunEntered();
    _ = run_id;
    try control.deleteTask(task_id);
    try waitTaskDeleted(&control, task_id);
    fake_core.lock();
    const abort_calls = fake_core.abort_calls;
    const destroyed = fake_core.session_destroyed;
    fake_core.unlock();
    try std.testing.expect(abort_calls <= 1);
    try std.testing.expectEqual(@as(usize, 1), destroyed);
}

test "Run terminal classification follows each waiting message when retiring the batch" {
    for ([_]fixture.Plan{ .controlled_callback_failed, .model_error_controlled, .controlled }) |plan| {
        var records: product_control.TestSupport.RunLog = .{};
        var configuration = productControlConfiguration();
        configuration.log_sink = records.sink();
        const scenario = try ReviewScenario.initApproval(configuration, 2, plan, false, .manual, "\"currentRunPhase\":\"running\"");
        defer scenario.deinit();
        defer fake_core.releaseControlled();
        // Keep both messages queued even if Core opens live input while
        // Control is observing the active Run.
        fake_core.forced_input_status = wire.STATUS_TOO_LATE;
        defer fake_core.forced_input_status = null;
        const id = scenario.task_id;
        const task = scenario.control.testTask(id).?;
        const run = &task.durable.runs[0].?;
        const messages = [_][]const u8{ "first", "second" };
        for (messages) |message| {
            try std.testing.expectEqual(.accepted, (try scenario.control.sendInput(message, id, .{ .text = message })).outcome);
            try std.testing.expectEqual(.waiting, findSubmission(task, message).?.state);
        }
        records.count = 0;
        if (plan == .controlled) try scenario.control.cancel(id, run.id);
        fake_core.releaseControlled();
        try waitControlSnapshot(&scenario.control, "\"activeOperation\":null");
        scenario.control.syncLifecycle();
        const terminal = task_state.productTerminalFacts(run).?;
        for (messages) |message| {
            const record = findSubmission(task, message).?;
            try std.testing.expectEqual(.failed, record.state);
            try std.testing.expectEqual(.admission_failed, record.reason.?);
        }
        const level: @TypeOf(records.entries[0].level) = if (plan == .controlled) .info else .@"error";
        const origin: []const u8 = switch (plan) {
            .controlled => "user",
            .model_error_controlled => "external_service",
            .controlled_callback_failed => "internal",
            else => unreachable,
        };
        var runs: usize = 0;
        var failures: usize = 0;
        for (records.entries[0..records.count], 0..) |entry, index| switch (entry.event) {
            .@"run.finished" => {
                try records.expect(index, entry.event, level, .{ .task_id = id, .run_id = run.id, .origin = origin, .cause = @tagName(terminal.cause.?), .outcome = @tagName(terminal.outcome), .interruption = "none" });
                runs += 1;
            },
            .@"input.failed" => {
                try records.expect(index, entry.event, level, .{ .task_id = id, .run_id = run.id, .reason = "admission_failed", .origin = origin });
                failures += 1;
            },
            else => {},
        };
        try std.testing.expectEqual(1, runs);
        try std.testing.expectEqual(messages.len, failures);
    }
}

test "workspace removal reports the same user result for queued and newly submitted messages" {
    var records: product_control.TestSupport.RunLog = .{ .only = .@"input.failed" };
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    const scenario = try ReviewScenario.initConfigured(configuration, 2, .ui_wait, false);
    defer scenario.deinit();
    const control = &scenario.control;
    const id = scenario.task_id;
    const task = control.testTask(id).?;
    const messages = [_][]const u8{ "first", "second" };
    for (messages) |message| {
        try std.testing.expectEqual(.accepted, (try control.sendInput(message, id, .{ .text = message })).outcome);
        try std.testing.expectEqual(.waiting, findSubmission(task, message).?.state);
    }
    // Keep the Workspace in its removing state across both Control calls.
    var close_released: std.Io.Event = .unset;
    fake_core.lock();
    fake_core.session_destroy_probe = .{ .context = &close_released, .observe_fn = struct {
        fn wait(context: *anyopaque) void {
            const event: *std.Io.Event = @ptrCast(@alignCast(context));
            event.waitUncancelable(std.testing.io);
        }
    }.wait };
    fake_core.unlock();
    defer {
        close_released.set(std.testing.io);
        fake_core.lock();
        fake_core.session_destroy_probe = null;
        fake_core.unlock();
    }
    try control.removeWorkspace(task.durable.workspace_id);
    for (messages, 0..) |message, index| {
        const record = findSubmission(task, message).?;
        try std.testing.expectEqual(.failed, record.state);
        try std.testing.expectEqual(.workspace_removing, record.reason.?);
        try records.expect(index, .@"input.failed", .info, .{ .task_id = id, .reason = "workspace_removing", .origin = "user" });
    }
    control.syncLifecycle();
    try std.testing.expectEqual(2, records.count);
    records.only = .@"input.rejected";
    const rejected = try control.sendInput("late", id, .{ .text = "after removal started" });
    try std.testing.expectEqual(.rejected, rejected.outcome);
    try std.testing.expectEqual(.workspace_removing, rejected.reason.?);
    try std.testing.expectEqual(3, records.count);
    try records.expect(2, .@"input.rejected", .info, .{ .task_id = id, .action = "send", .reason = "workspace_removing", .origin = "user" });
}

test "Workspace removal interrupts live Runs without deleting Task history" {
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var records: product_control.TestSupport.RunLog = .{ .only = .@"run.stop_requested" };
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 1,
    }, configuration);
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const workspace_id = try control.taskWorkspaceId(task_id);
    const run_id = try runPreparedTask(
        &control,
        task_id,
        .{ .text = "stop when the workspace is removed" },
    );
    try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");

    try control.removeWorkspace(workspace_id);
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"interrupted\"");
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"run.stop_requested", .info, .{ .task_id = task_id, .run_id = run_id, .reason = "session_close" });
    try waitControlSnapshot(&control, "\"lifecycle\":\"open\"");

    var snapshot_storage: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"tasks\":[{") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"workspaceRoot\":") == null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"workspaces\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"workspaceId\":") != null);
}

test "Workspace removal failure remains a retryable Workspace fact" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_tasks = 1,
        .max_runs_per_task = 1,
    }, productControlConfiguration());
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const workspace_id = try control.taskWorkspaceId(task_id);
    fake_core.failNextSessionDestroy();
    try control.removeWorkspace(workspace_id);
    try waitControlSnapshot(
        &control,
        "\"lastRemovalFailure\":\"task_close_failed\"",
    );

    var snapshot_storage: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"authorization\":\"available\"",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"workspaces\":[{") != null);
}

test "Product Control cancel of a completed Run is an idempotent no-op" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_tasks = 1,
        .max_runs_per_task = 1,
    }, productControlConfiguration());
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const run_id = try runPreparedTask(
        &control,
        task_id,
        .{ .text = "finish before cancel arrives" },
    );
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    // Terminal publication precedes automatic-title completion and lease release.
    // Observe quiescence before attributing any revision change to cancellation.
    // The worker releases its leases last and then wakes Control, which
    // publishes the release on its next lifecycle pass. Seen here only after
    // the last drain, that pass would be the one inside `cancel`, and its
    // revision not the cancellation's: the release is seen before a drain.
    const task = control.testTask(task_id).?;
    var retired = beginControlWait(&control);
    while (true) : (try retired.next()) {
        const released = !task.runtime.worker_leases.hasLive();
        try control.drainAgentEvents();
        if (released and
            (task.durable.runs[0].?.execution == null or task.durable.runs[0].?.execution.?.automatic_title.state.load(.acquire) == .settled)) break;
    }
    const revision = control.currentRevision();
    try control.cancel(task_id, run_id);
    try std.testing.expectEqual(revision, control.currentRevision());
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
}

fn readOperationClock(context: ?*anyopaque) ?u64 {
    const ms: *const u64 = @ptrCast(@alignCast(context.?));
    return ms.*;
}

fn operationLogClock(_: ?*anyopaque) ?u64 {
    return 1000;
}

test "Product Control manual compact uses the active operation lane and appends history" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var records: product_control.TestSupport.RunLog = .{ .only = .@"task.compact_finished" };
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    var clock_ms: u64 = 2000;
    configuration.run_clock = .{ .context = &clock_ms, .now_ms_fn = readOperationClock };
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 1,
            .max_compacts_per_task = 2,
        },
        configuration,
    );
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    try std.testing.expectError(
        error.NoSuchRun,
        control.compactTaskAtBinding(task_id, 1),
    );
    _ = try runPreparedTask(&control, task_id, .{ .text = "establish conversation" });
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");

    // A compaction publishes `compacted` before its worker releases its
    // leases, and the third one has to grow the two-slot history, which waits
    // for every lease. Compact when the Task offers it, as a user would.
    const compact_offered = "\"compactBlocker\":null";
    try waitControlSnapshot(&control, compact_offered);
    const before_compact = control.testTask(task_id).?.durable.recent_order;
    _ = try control.compactTaskAtBinding(task_id, 1);
    try std.testing.expectEqual(before_compact, control.testTask(task_id).?.durable.recent_order);
    clock_ms += 37;
    try waitControlSnapshot(&control, "\"phase\":\"compacted\"");
    try waitControlSnapshot(&control, compact_offered);
    _ = try control.compactTaskAtBinding(task_id, 1);
    try waitTaskSnapshot(
        &control,
        "\"operationId\":\"2\"",
        "\"phase\":\"compacted\"",
    );
    try waitControlSnapshot(&control, compact_offered);
    _ = try control.compactTaskAtBinding(task_id, 1);
    try waitTaskSnapshot(&control, "\"operationId\":\"3\"", "\"phase\":\"compacted\"");

    try std.testing.expectEqual(3, records.count);
    try records.expect(0, .@"task.compact_finished", .info, .{ .task_id = task_id, .compact_seq = 1, .phase = "compacted", .origin = null, .cause = null, .before_tokens = 100, .after_tokens = 40, .duration_ms = 37 });
    var storage: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"activeOperation\":null",
    ) != null);
    try std.testing.expectEqual(
        @as(usize, 3),
        std.mem.count(u8, snapshot, "\"afterRunId\":\"1\""),
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"beforeContextTokens\":\"100\",\"afterContextTokens\":\"40\"",
    ) != null);
}

/// Records whether a worker woke Control once a Task's leases, taken after
/// arming, were all released. Wakes from the thread driving Control are not
/// a worker's and do not count.
const LeaseQuiescenceWakeProbe = struct {
    const LeaseSet = @FieldType(@FieldType(task_state.Task, "runtime"), "worker_leases");

    control_thread: std.Thread.Id,
    leases: std.atomic.Value(?*const LeaseSet) = .init(null),
    saw_live: std.atomic.Value(bool) = .init(false),
    woke_quiescent: std.atomic.Value(bool) = .init(false),

    fn wake(context: ?*anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (std.Thread.getCurrentId() == self.control_thread) return true;
        const leases = self.leases.load(.acquire) orelse return true;
        if (leases.hasLive()) {
            self.saw_live.store(true, .release);
        } else if (self.saw_live.load(.acquire)) {
            self.woke_quiescent.store(true, .release);
        }
        return true;
    }
};

test "Product Control manual compact wakes Control after releasing its last worker lease" {
    fake_core.reset();
    var probe: LeaseQuiescenceWakeProbe = .{ .control_thread = std.Thread.getCurrentId() };
    var wakes: ControlWakes = .{ .also = .{ .context = &probe, .wake = LeaseQuiescenceWakeProbe.wake } };
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
        .event_ready_notifier = .{ .context = &wakes, .notify_fn = ControlWakes.eventReady },
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var configuration = productControlConfiguration();
    configuration.change_notifier = .{ .context = &wakes, .wake = ControlWakes.changed };
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        },
        configuration,
    );
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, task_id, .{ .text = "establish conversation" });
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    const task = control.testTask(task_id).?;
    var settled = wakes.begin();
    while (true) : (try settled.next()) {
        try control.drainAgentEvents();
        if (!task.runtime.worker_leases.hasLive()) break;
    }

    probe.leases.store(&task.runtime.worker_leases, .release);
    _ = try control.compactTaskAtBinding(task_id, 1);
    try waitControlSnapshot(&control, "\"phase\":\"compacted\"");
    // The compaction publishes `compacted` while it still holds its leases.
    // What waits for them to go -- compacting into a full history, a queued
    // message, a poisoned close -- is decided on a lifecycle pass, and only
    // the worker knows when the last one goes.
    var quiescent = wakes.begin();
    while (true) : (try quiescent.next()) {
        try control.drainAgentEvents();
        if (probe.woke_quiescent.load(.acquire)) break;
    }
    try std.testing.expect(!task.runtime.worker_leases.hasLive());
}

test "compact queue rejection persists a legal terminal record and returns its operation id" {
    fake_core.reset();
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };
    var records: product_control.TestSupport.RunLog = .{ .only = .@"task.compact_finished" };
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    configuration.run_clock.now_ms_fn = operationLogClock;
    configuration.task_persistence = persistence.capability();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 3,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 3,
            .max_runs_per_task = 1,
            .max_compacts_per_task = 1,
        },
        configuration,
    );
    defer control.deinit();
    try installControlExecution(&control);

    const compact_task = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const blocking_task = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const queued_task = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, compact_task, .{ .text = "establish conversation" });
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");

    fake_core.setSessionPlan(.controlled);
    fake_core.rearmControlled();
    defer fake_core.releaseControlled();
    _ = try runPreparedTask(&control, blocking_task, .{ .text = "hold worker" });
    try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");
    _ = try runPreparedTask(&control, queued_task, .{ .text = "fill queue" });

    const operation_id = try control.compactTaskAtBinding(compact_task, 1);
    try std.testing.expectEqual(@as(u64, 1), operation_id);
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"task.compact_finished", .@"error", .{ .task_id = compact_task, .compact_seq = operation_id, .phase = "failed", .cause = "resource_limit", .origin = "internal", .duration_ms = 0 });
    var snapshot_storage: [128 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"operationId\":\"1\",\"afterRunId\":\"1\",\"conversationCoverage\":\"excluded\",\"phase\":\"failed\"",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"cause\":\"resource_limit\"",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"activeOperation\":null",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        snapshot,
        "\"taskHistoryPersistenceHealth\":\"ready\"",
    ) != null);
    try std.testing.expect(persistence.len != 0);
}

test "manual compact records a Core abort and a closing Session at their causal levels" {
    for ([_]bool{ false, true }) |closing| {
        var records: product_control.TestSupport.RunLog = .{ .only = .@"task.compact_finished" };
        var configuration = productControlConfiguration();
        configuration.log_sink = records.sink();
        const scenario = try ReviewScenario.initApproval(configuration, 1, .immediate, false, .manual, "\"terminal\":{\"outcome\":\"completed\"");
        defer scenario.deinit();
        try waitControlSnapshot(&scenario.control, "\"compactBlocker\":null");
        const task = scenario.control.testTask(scenario.task_id).?;
        if (closing) {
            fake_core.setSessionPlan(.controlled);
            fake_core.rearmControlled();
        } else fake_core.forceNextCompactOutcome(wire.COMPACT_ABORTED);
        const id = try scenario.control.compactTaskAtBinding(scenario.task_id, task.durable.binding_epoch);
        if (closing) {
            try waitControlSnapshot(&scenario.control, "\"phase\":\"compacting\"");
            try scenario.control.removeWorkspace(task.durable.workspace_id);
        }
        try waitControlSnapshot(&scenario.control, "\"phase\":\"aborted\"");
        try std.testing.expectEqual(1, records.count);
        try records.expect(0, .@"task.compact_finished", if (closing) .info else .@"error", .{
            .task_id = scenario.task_id,
            .compact_seq = id,
            .phase = "aborted",
            .cause = if (closing) @as([]const u8, "session_close") else "agent_failure",
            .origin = if (closing) @as([]const u8, "user") else "internal",
        });
    }
}

test "manual compact records a Session closing between admission and Core execution" {
    var records: product_control.TestSupport.RunLog = .{ .only = .@"task.compact_finished" };
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    var vtable: lifecycle.SessionPort.VTable = undefined;
    const scenario = try ReviewScenario.initApproval(configuration, 1, .immediate, false, .manual, "\"terminal\":{\"outcome\":\"completed\"");
    defer scenario.deinit();
    try waitControlSnapshot(&scenario.control, "\"compactBlocker\":null");
    const task = scenario.control.testTask(scenario.task_id).?;
    const port = &task.runtime.live().?.binding.owner.?.session;
    vtable = port.vtable.*;
    vtable.execute_prepared_compact = struct {
        fn execute(context: ?*anyopaque, id: u64) lifecycle.Error!lifecycle.CompactTerminalResult {
            const session: *lifecycle.Session = @ptrCast(@alignCast(context.?));
            try session.cancelPreparedCompact(id);
            return error.SessionClosing;
        }
    }.execute;
    port.vtable = &vtable;
    const id = try scenario.control.compactTaskAtBinding(scenario.task_id, task.durable.binding_epoch);
    try waitControlSnapshot(&scenario.control, "\"phase\":\"failed\"");
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"task.compact_finished", .info, .{ .task_id = scenario.task_id, .compact_seq = id, .phase = "failed", .cause = "session_close", .origin = "user" });
}

test "Product Control compact cancellation and Task deletion wait for the Agent terminal result" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var records: product_control.TestSupport.RunLog = .{ .only = .@"task.compact_finished" };
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 1,
            .max_compacts_per_task = 2,
        },
        configuration,
    );
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, task_id, .{ .text = "establish conversation" });
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    fake_core.setSessionPlan(.controlled);
    fake_core.rearmControlled();
    const operation_id = try control.compactTaskAtBinding(task_id, 1);
    try waitControlSnapshot(&control, "\"phase\":\"compacting\"");
    try std.testing.expectError(
        error.TaskBusy,
        control.runTask(task_id, .{ .text = "must wait" }),
    );
    try control.deleteTask(task_id);
    try waitTaskDeleted(&control, task_id);
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"task.compact_finished", .info, .{ .task_id = task_id, .compact_seq = operation_id, .phase = "aborted", .cause = "user_cancel", .origin = "user" });
    fake_core.lock();
    const abort_calls = fake_core.compact_abort_calls;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), abort_calls);
}

test "Product Control terminal compact result wins a too-late cancellation race" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 1,
            .max_compacts_per_task = 1,
        },
        productControlConfiguration(),
    );
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, task_id, .{ .text = "establish conversation" });
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    fake_core.setSessionPlan(.controlled);
    fake_core.rearmControlled();
    fake_core.forceNextCompactAbortStatus(wire.STATUS_TOO_LATE);
    const operation_id = try control.compactTaskAtBinding(task_id, 1);
    try waitControlSnapshot(&control, "\"phase\":\"compacting\"");
    try control.cancelCompact(task_id, operation_id);
    try waitControlSnapshot(&control, "\"phase\":\"stopping\"");
    fake_core.releaseControlled();
    try waitControlSnapshot(&control, "\"phase\":\"compacted\"");
    try waitControlSnapshot(&control, "\"activeOperation\":null");
    try std.testing.expectError(
        error.NoSuchCompact,
        control.cancelCompact(task_id, operation_id),
    );
}

test "Product Control coverage saves queued Run cancellation before and after the event drain" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 2 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var persistence: CoverageCommitProbe = .{};
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capability();
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 2,
        .max_runs_per_task = 2,
    }, configuration);
    defer control.deinit();
    defer persistence.record_id = 0;
    defer fake_core.releaseControlled();
    try installControlExecution(&control);
    const blocker_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const target_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const order_before = control.testTask(target_id).?.durable.recent_order;
    try control.renameTask(target_id, "queued cancellation target");
    try std.testing.expectEqual(order_before, control.testTask(target_id).?.durable.recent_order);
    fake_core.setSessionPlan(.controlled);
    _ = try runPreparedTask(&control, blocker_id, .{ .text = "occupy the worker" });
    try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");
    const run_id = try runPreparedTask(&control, target_id, .{ .text = "cancel while queued" });
    const task = control.testTask(target_id).?;
    const run = task_state.findRun(task.durable.runs, run_id).?;
    persistence.watch(&control, target_id, run_id, false);
    const queued_order = task.durable.recent_order;
    try control.cancel(target_id, run_id);
    try std.testing.expectEqual(queued_order, task.durable.recent_order);
    try persistence.expect(0, "running", .pending);
    try std.testing.expect(run.terminal_observed);
    try std.testing.expect(!run.event_stream_finalized);
    try std.testing.expect(task_state.terminalPayload(run).?.exclude_on_product_terminal);
    try std.testing.expect(control.history_writer.health == .ready);
    const commits_after_cancel = persistence.count;
    try control.cancel(target_id, run_id);
    try std.testing.expectEqual(commits_after_cancel, persistence.count);
    try control.drainAgentEvents();
    try std.testing.expect(persistence.count > commits_after_cancel);
    try persistence.expect(persistence.count - 1, "cancelled", .excluded);
    try std.testing.expectEqual(queued_order, task.durable.recent_order);
    try std.testing.expect(run.event_stream_finalized);
    const commits_after_drain = persistence.count;
    try control.drainAgentEvents();
    try std.testing.expectEqual(commits_after_drain, persistence.count);
}

test "Product Control coverage saves queued compact cancellation without entering AgentCore" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 2,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var persistence: CoverageCommitProbe = .{};
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capability();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 2,
            .max_runs_per_task = 2,
            .max_compacts_per_task = 1,
        },
        configuration,
    );
    defer control.deinit();
    defer persistence.record_id = 0;
    try installControlExecution(&control);

    const blocking_task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const compact_task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    try control.renameTask(blocking_task_id, "blocking target");
    try control.renameTask(compact_task_id, "compact target");
    _ = try runPreparedTask(&control, blocking_task_id, .{ .text = "first conversation" });
    try waitTaskSnapshot(
        &control,
        "\"title\":\"blocking target\"",
        "\"terminal\":{\"outcome\":\"completed\"",
    );
    _ = try runPreparedTask(&control, compact_task_id, .{ .text = "second conversation" });
    try waitTaskSnapshot(
        &control,
        "\"title\":\"compact target\"",
        "\"terminal\":{\"outcome\":\"completed\"",
    );

    fake_core.setSessionPlan(.controlled);
    fake_core.rearmControlled();
    const blocking_run_id = try runPreparedTask(
        &control,
        blocking_task_id,
        .{ .text = "occupy the only worker" },
    );
    try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");
    const operation_id = try control.compactTaskAtBinding(compact_task_id, 1);
    try waitControlSnapshot(&control, "\"phase\":\"queued\"");
    persistence.watch(&control, compact_task_id, operation_id, true);
    try control.cancelCompact(compact_task_id, operation_id);
    try persistence.expect(0, "stopping", .pending);
    try std.testing.expect(persistence.count >= 2);
    try persistence.expect(persistence.count - 1, "aborted", .excluded);
    try std.testing.expect(control.history_writer.health == .ready);
    try waitControlSnapshot(&control, "\"phase\":\"aborted\"");
    fake_core.lock();
    const compact_calls = fake_core.compact_calls;
    const compact_abort_calls = fake_core.compact_abort_calls;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), compact_calls);
    try std.testing.expectEqual(@as(usize, 0), compact_abort_calls);

    try control.cancel(blocking_task_id, blocking_run_id);
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"cancelled\"");
}

fn expectWorkerFailureCoverage(compact_operation: bool) !void {
    fake_core.reset();
    var gate: TerminalPublicationGate = .{};
    var wakes: ControlWakes = .{ .also = .{ .context = &gate, .wake = TerminalPublicationGate.wake } };
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 2, .event_ready_notifier = .{ .context = &wakes, .notify_fn = ControlWakes.eventReady } });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var persistence: CoverageCommitProbe = .{};
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capability();
    configuration.change_notifier = .{ .context = &wakes, .wake = ControlWakes.changed };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 2,
        .max_runs_per_task = 2,
        .max_compacts_per_task = 1,
    }, configuration);
    defer control.deinit();
    defer persistence.record_id = 0;
    defer gate.release();
    defer fake_core.releaseControlled();
    try installControlExecution(&control);
    const blocker_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const target_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    try control.renameTask(target_id, "worker failure target");
    if (compact_operation) {
        _ = try runPreparedTask(&control, target_id, .{ .text = "establish Conversation" });
        try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    }
    fake_core.setSessionPlan(.controlled);
    fake_core.rearmControlled();
    _ = try runPreparedTask(&control, blocker_id, .{ .text = "occupy the worker" });
    try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");
    const operation_id = if (compact_operation)
        try control.compactTaskAtBinding(target_id, 1)
    else
        try runPreparedTask(&control, target_id, .{ .text = "fail the worker handoff" });
    const task = control.testTask(target_id).?;
    // Invalidate the Agent reservation before Executor claims the job. This
    // exercises the actual beginRunOutcome failure / executePreparedCompact
    // error branches, rather than a failed Core terminal result.
    var access = try task.runtime.acquireAccess();
    if (compact_operation) {
        try access.cancelPreparedCompact(operation_id);
        gate.arm(.{ .compact = task_state.findCompact(task.durable.compacts, operation_id).? });
    } else {
        try access.cancelPreparedRun(operation_id);
        gate.arm(.{ .run = task_state.findRun(task.durable.runs, operation_id).? });
    }
    access.deinit();
    fake_core.lock();
    const run_calls_before = fake_core.run_calls;
    const compact_calls_before = fake_core.compact_calls;
    fake_core.unlock();
    fake_core.releaseControlled();
    try gate.wait();

    if (compact_operation) {
        const compact = task_state.findCompact(task.durable.compacts, operation_id).?;
        const terminal = task_state.compactTerminalPayload(compact).?;
        try std.testing.expect(terminal.exclude_on_product_terminal);
        try std.testing.expectEqual(task_state.CompactCause.dependency_contract_failure, terminal.cause.?);
        try std.testing.expect(!compact.terminal_observed);
        try std.testing.expect(!task_execution.commitCompactProductTerminal(
            .{ .project_fn = task_execution.projectSanitized },
            compact,
            .compacted,
            null,
            .reusable,
            .{},
            0,
            0,
            "",
            false,
            false,
        ));
        try std.testing.expect(terminal.exclude_on_product_terminal);
    } else {
        const run = task_state.findRun(task.durable.runs, operation_id).?;
        const terminal = task_state.terminalPayload(run).?;
        try std.testing.expect(terminal.exclude_on_product_terminal);
        try std.testing.expectEqual(task_state.RunOutcome.dependency_contract_failure, terminal.outcome);
        try std.testing.expect(!run.event_stream_finalized);
        try std.testing.expect(!task_execution.commitRunTerminal(
            .{ .project_fn = task_execution.projectSanitized },
            run,
            .completed,
            .completed,
            null,
            .reusable,
            "",
            false,
            false,
            null,
            null,
            false,
        ));
        try std.testing.expect(terminal.exclude_on_product_terminal);
    }
    persistence.watch(&control, target_id, operation_id, compact_operation);
    // Deliberately save before any lifecycle reconciliation. Production
    // publication and the real writer gate are both exercised here.
    try product_control.TestSupport.commitTaskHistory(&control);
    try persistence.expect(0, if (compact_operation) "compacting" else "running", .pending);
    try control.drainAgentEvents();
    try std.testing.expect(persistence.count >= 2);
    try persistence.expect(persistence.count - 1, "failed", .excluded);
    try std.testing.expect(control.history_writer.health == .ready);
    fake_core.lock();
    const run_calls_after = fake_core.run_calls;
    const compact_calls_after = fake_core.compact_calls;
    fake_core.unlock();
    try std.testing.expectEqual(run_calls_before, run_calls_after);
    try std.testing.expectEqual(compact_calls_before, compact_calls_after);
}

test "Product Control coverage saves a worker begin failure before its terminal event drain" {
    try expectWorkerFailureCoverage(false);
}

test "Product Control coverage saves a worker compact call error before terminal observation" {
    try expectWorkerFailureCoverage(true);
}

test "a terminal diagnostic Core cut or encoded badly never stops history" {
    // The Host keeps 512 diagnostic bytes. The first two texts end inside a
    // character there; the last one is not UTF-8 at all.
    for ([_][]const u8{ "诊" ** 200, "a" ** 511 ++ "断", "not text \xA5\xE8\xAF" }) |text| for ([_]bool{ false, true }) |compact_operation| {
        fake_core.reset();
        if (!compact_operation) fake_core.setNextPlan(.resource_limit);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var persistence: TaskPersistenceProbe = .{};
        var configuration = productControlConfiguration();
        configuration.task_persistence = persistence.capability();
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 2,
            .max_compacts_per_task = 1,
        }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
        const task = control.testTask(task_id).?;
        var diagnostic: []const u8 = undefined;
        var truncated: bool = undefined;
        if (compact_operation) {
            _ = try runPreparedTask(&control, task_id, .{ .text = "establish Conversation" });
            try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
            fake_core.diagnostic_text = text;
            fake_core.forceNextCompactStatus(wire.STATUS_CHECKPOINT_BUDGET_REQUIRED);
            const operation_id = try control.compactTaskAtBinding(task_id, 1);
            try waitControlSnapshot(&control, "\"phase\":\"failed\"");
            const compact = task_state.findCompact(task.durable.compacts, operation_id).?;
            const terminal = task_state.compactTerminalPayload(compact).?;
            diagnostic = compact.terminal_diagnostic[0..terminal.diagnostic_len];
            truncated = terminal.diagnostic_truncated;
        } else {
            fake_core.diagnostic_text = text;
            const run_id = try runPreparedTask(&control, task_id, .{ .text = "fail with a diagnostic" });
            try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"failed\"");
            const run = task_state.findRun(task.durable.runs, run_id).?;
            const terminal = task_state.terminalPayload(run).?;
            diagnostic = run.terminal_diagnostic[0..terminal.diagnostic_len];
            truncated = terminal.diagnostic_truncated;
        }
        try product_control.TestSupport.commitTaskHistory(&control);
        try std.testing.expect(control.history_writer.health == .ready);
        try std.testing.expect(diagnostic.len != 0);
        try std.testing.expect(std.unicode.utf8ValidateSlice(diagnostic));
        try std.testing.expectEqual(text.len > 512, truncated);
    };
}

test "Product Control shutdown terminates a waiting UI Run before joining workers" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 1,
    }, productControlConfiguration());
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try runPreparedTask(&control, task_id, .{ .text = "wait for shutdown" });
    try waitControlSnapshot(&control, "\"currentRunPhase\":\"waiting_ui\"");
    control.shutdownExecutor();
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"interrupted\"");
    try waitControlSnapshot(&control, "\"continuationAvailable\":false");
}

test "graceful shutdown checkpoints an interrupted Run and restart continues with the next id" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(1);
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    var checkpoint_tmp = std.testing.tmpDir(.{});
    defer checkpoint_tmp.cleanup();
    var checkpoint_root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const checkpoint_root_len = try checkpoint_tmp.dir.realPath(
        std.testing.io,
        &checkpoint_root_storage,
    );
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(
        std.testing.io,
        checkpoint_root_storage[0..checkpoint_root_len],
    );
    defer checkpoint_store.deinit();
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };

    var runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    var runtime_live = true;
    defer if (runtime_live) {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    };
    var first_configuration = productControlConfiguration();
    first_configuration.directories.canonical_user_home = home;
    first_configuration.task_persistence = persistence.capability();
    first_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var first = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 3,
        },
        first_configuration,
    );
    var first_live = true;
    defer if (first_live) first.deinit();
    try installControlExecution(&first);
    const task_id = try first.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&first));
    try std.testing.expectEqual(
        @as(u64, 1),
        try runPreparedTask(&first, task_id, .{ .text = "checkpoint before shutdown" }),
    );
    try waitCheckpointRecord(&first, &persistence);

    fake_core.setCheckpointGeneration(2);
    fake_core.setSessionPlan(.controlled);
    fake_core.rearmControlled();
    try std.testing.expectEqual(
        @as(u64, 2),
        try runPreparedTask(&first, task_id, .{ .text = "interrupt this Run during shutdown" }),
    );
    try waitControlSnapshot(&first, "\"currentRunPhase\":\"running\"");
    first.shutdownExecutor();
    const shutdown_history = persistence_storage[0..persistence.len];
    try std.testing.expect(std.mem.indexOf(
        u8,
        shutdown_history,
        "\"last_run_id\":2,\"last_compact_id\":0",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        shutdown_history,
        "\"id\":2,\"coverage\":\"covered\"",
    ) != null);
    const restart_history = try std.testing.allocator.dupe(u8, shutdown_history);
    defer std.testing.allocator.free(restart_history);
    first.deinit();
    first_live = false;
    try shutdownTestComposition(runtime);
    deinitTestComposition(runtime);
    runtime_live = false;

    fake_core.reset();
    fake_core.setRestoreHistory(2, 0);
    fake_core.setCheckpointGeneration(2);
    runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    runtime_live = true;
    var restored_configuration = productControlConfiguration();
    restored_configuration.directories.canonical_user_home = home;
    restored_configuration.task_persistence = persistence.capabilityRestored(restart_history);
    restored_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var restored = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 3,
        },
        restored_configuration,
    );
    defer restored.deinit();
    try installControlExecution(&restored);
    const restored_workspace = try restored.openWorkspace(productControlTaskInput());
    try settleWorkspaceSkillQueries(&restored, restored_workspace);
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"continuationRecoveryAvailable\":true",
    );
    _ = try restored.restoreTaskConversation(
        task_id,
        try restored.taskBindingEpoch(task_id),
    );
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"continuationAvailable\":true",
    );
    fake_core.setCheckpointGeneration(3);
    try std.testing.expectEqual(
        @as(u64, 3),
        try runPreparedTask(&restored, task_id, .{ .text = "continue after restart" }),
    );
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"3\",\"conversationCoverage\":\"included\",\"phase\":\"completed\"",
        "\"outcome\":\"completed\"",
    );
}

test "checkpoint restore preserves Product Run and UI request allocation floors" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(1);
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    var checkpoint_tmp = std.testing.tmpDir(.{});
    defer checkpoint_tmp.cleanup();
    var checkpoint_root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const checkpoint_root_len = try checkpoint_tmp.dir.realPath(
        std.testing.io,
        &checkpoint_root_storage,
    );
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(
        std.testing.io,
        checkpoint_root_storage[0..checkpoint_root_len],
    );
    defer checkpoint_store.deinit();
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };

    var runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    var runtime_live = true;
    defer if (runtime_live) {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    };
    var first_configuration = productControlConfiguration();
    first_configuration.directories.canonical_user_home = home;
    first_configuration.task_persistence = persistence.capability();
    first_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var first = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 3,
        },
        first_configuration,
    );
    var first_live = true;
    defer if (first_live) first.deinit();
    try installControlExecution(&first);
    const task_id = try first.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&first));
    fake_core.setSessionPlan(.ui_wait);
    fake_core.rearmControlled();
    try std.testing.expectEqual(
        @as(u64, 1),
        try runPreparedTask(&first, task_id, .{ .text = "resolve permission before checkpoint" }),
    );
    try waitTaskSnapshot(
        &first,
        "\"currentRunPhase\":\"waiting_ui\"",
        "\"pendingUi\":{\"requestId\":\"1\",\"runId\":\"1\"",
    );
    try first.respondUi(task_id, 1, 1, .{ .permission = .allow_once });
    try waitTaskSnapshot(
        &first,
        "\"currentRunPhase\":\"running\"",
        "\"uiHistory\":[{\"requestId\":\"1\",\"runId\":\"1\"",
    );
    fake_core.releaseControlled();
    try waitCheckpointRecord(&first, &persistence);

    fake_core.setSessionPlan(.controlled);
    fake_core.rearmControlled();
    try std.testing.expectEqual(
        @as(u64, 2),
        try runPreparedTask(&first, task_id, .{ .text = "killed before terminal" }),
    );
    try waitControlSnapshot(&first, "\"currentRunPhase\":\"running\"");
    const killed_history = try std.testing.allocator.dupe(
        u8,
        persistence_storage[0..persistence.len],
    );
    defer std.testing.allocator.free(killed_history);
    try std.testing.expect(std.mem.indexOf(
        u8,
        killed_history,
        "\"id\":2,\"coverage\":\"pending\"",
    ) != null);

    // Cleanup must retain checkpoint 1; the copied bytes above are the exact
    // crash image used by the second Product Runtime.
    fake_core.forceNextCheckpointExportStatus(wire.STATUS_RESOURCE_LIMIT);
    first.shutdownExecutor();
    first.deinit();
    first_live = false;
    try shutdownTestComposition(runtime);
    deinitTestComposition(runtime);
    runtime_live = false;

    fake_core.reset();
    fake_core.setRestoreHistory(1, 0);
    fake_core.setCheckpointGeneration(1);
    runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    runtime_live = true;
    var restored_configuration = productControlConfiguration();
    restored_configuration.directories.canonical_user_home = home;
    restored_configuration.task_persistence = persistence.capabilityRestored(killed_history);
    restored_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var restored = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 3,
        },
        restored_configuration,
    );
    defer restored.deinit();
    try installControlExecution(&restored);
    const restored_workspace = try restored.openWorkspace(productControlTaskInput());
    try settleWorkspaceSkillQueries(&restored, restored_workspace);
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"continuationRecoveryAvailable\":true",
    );
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"id\":\"2\",\"conversationCoverage\":\"excluded\",\"phase\":\"interrupted\"",
    );
    _ = try restored.restoreTaskConversation(
        task_id,
        try restored.taskBindingEpoch(task_id),
    );
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"continuationAvailable\":true",
    );
    fake_core.setSessionPlan(.ui_wait);
    fake_core.rearmControlled();
    fake_core.setCheckpointGeneration(2);
    try std.testing.expectEqual(
        @as(u64, 3),
        try runPreparedTask(&restored, task_id, .{ .text = "request permission after checkpoint restore" }),
    );
    try waitTaskSnapshot(
        &restored,
        "\"pendingUi\":{\"requestId\":\"2\",\"runId\":\"3\"",
        "\"uiHistory\":[{\"requestId\":\"1\",\"runId\":\"1\"",
    );
    try restored.respondUi(task_id, 3, 2, .{ .permission = .allow_once });
    fake_core.releaseControlled();
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"3\",\"conversationCoverage\":\"included\",\"phase\":\"completed\"",
        "\"outcome\":\"completed\"",
    );
}

test "fresh attach preserves Product Run and UI request allocation floors" {
    fake_core.reset();
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };

    var runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    var runtime_live = true;
    defer if (runtime_live) {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    };
    var first_configuration = productControlConfiguration();
    first_configuration.directories.canonical_user_home = home;
    first_configuration.task_persistence = persistence.capability();
    var first = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        first_configuration,
    );
    var first_live = true;
    defer if (first_live) first.deinit();
    try installControlExecution(&first);
    const task_id = try first.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&first));
    fake_core.setSessionPlan(.ui_wait);
    fake_core.rearmControlled();
    try std.testing.expectEqual(
        @as(u64, 1),
        try runPreparedTask(&first, task_id, .{ .text = "resolve permission before first checkpoint" }),
    );
    try waitTaskSnapshot(
        &first,
        "\"currentRunPhase\":\"waiting_ui\"",
        "\"pendingUi\":{\"requestId\":\"1\",\"runId\":\"1\"",
    );
    try first.respondUi(task_id, 1, 1, .{ .permission = .allow_once });
    try waitTaskSnapshot(
        &first,
        "\"currentRunPhase\":\"running\"",
        "\"uiHistory\":[{\"requestId\":\"1\",\"runId\":\"1\"",
    );
    const killed_history = try std.testing.allocator.dupe(
        u8,
        persistence_storage[0..persistence.len],
    );
    defer std.testing.allocator.free(killed_history);
    {
        var saved = try product_task.history.decode(std.testing.allocator, killed_history, product_control.persistenceLimits(.{}, 16));
        defer saved.deinit();
        const task = saved.value.tasks[0];
        try std.testing.expectEqual(@as(u64, 1), task.runs[0].id);
        try std.testing.expectEqualStrings("pending", task.runs[0].coverage);
        try std.testing.expectEqual(@as(usize, 1), task.ui_history.len);
        const receipt = task.ui_history[0];
        try std.testing.expectEqual(@as(u64, 1), receipt.request_id);
        try std.testing.expectEqual(task.runs[0].id, receipt.run_id);
        try std.testing.expect(receipt.after_output_count != null);
    }
    first.shutdownExecutor();
    first.deinit();
    first_live = false;
    try shutdownTestComposition(runtime);
    deinitTestComposition(runtime);
    runtime_live = false;

    fake_core.reset();
    runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    runtime_live = true;
    var restored_configuration = productControlConfiguration();
    restored_configuration.directories.canonical_user_home = home;
    restored_configuration.task_persistence = persistence.capabilityRestored(killed_history);
    var restored = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        restored_configuration,
    );
    defer restored.deinit();
    try installControlExecutionGeneration(&restored, 2);
    const restored_workspace = try restored.openWorkspace(productControlTaskInput());
    try settleWorkspaceSkillQueries(&restored, restored_workspace);
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"continuationRecoveryAvailable\":true",
    );
    _ = try restored.restoreTaskConversation(
        task_id,
        try restored.taskBindingEpoch(task_id),
    );
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"1\"",
        "\"continuationAvailable\":true",
    );
    const attached = restored.testTask(task_id).?;
    try std.testing.expectEqual(@as(u64, 2), attached.durable.binding_epoch);
    try std.testing.expectEqual(@as(u64, 3), attached.durable.execution_generation);
    try std.testing.expect(attached.durable.checkpoint == null);
    // The attachment is published only after the new binding is canonical.
    var canonical = try product_task.history.decode(std.testing.allocator, persistence_storage[0..persistence.len], .{
        .max_workspaces = 1,
        .max_tasks = 1,
        .max_runs_per_task = 2,
        .max_compacts_per_task = 8,
        .max_commentary_segments_per_run = 64,
        .max_file_refs_per_tool = 8,
        .max_ui_history_per_task = 8,
        .max_workspace_bytes = 4096,
        .max_task_title_bytes = 512,
        .max_user_message_bytes = 4096,
        .max_assistant_message_bytes = 4096,
        .max_tool_field_bytes = 4096,
        .max_file_ref_field_bytes = 4096,
        .max_execution_model_bytes = 512,
        .max_terminal_diagnostic_bytes = 512,
    });
    defer canonical.deinit();
    const binding = canonical.value.tasks[0].binding;
    try std.testing.expectEqual(@as(u64, 2), binding.epoch);
    try std.testing.expectEqual(@as(u64, 3), binding.execution_generation);
    fake_core.lock();
    const restore_calls = fake_core.checkpoint_restores;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), restore_calls);
    fake_core.setSessionPlan(.ui_wait);
    fake_core.rearmControlled();
    try std.testing.expectEqual(
        @as(u64, 2),
        try runPreparedTask(&restored, task_id, .{ .text = "request permission after fresh attach" }),
    );
    try waitTaskSnapshot(
        &restored,
        "\"pendingUi\":{\"requestId\":\"2\",\"runId\":\"2\"",
        "\"uiHistory\":[{\"requestId\":\"1\",\"runId\":\"1\"",
    );
    try restored.respondUi(task_id, 2, 2, .{ .permission = .allow_once });
    fake_core.releaseControlled();
    try waitTaskSnapshot(
        &restored,
        "\"id\":\"2\",\"conversationCoverage\":\"included\",\"phase\":\"completed\"",
        "\"outcome\":\"completed\"",
    );
}

test "poisoned Session closes and the same Task continues with a fresh Conversation" {
    fake_core.reset();
    fake_core.setNextPlan(.invalid_result_layout);
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = persistence.capability();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        configuration,
    );
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    try std.testing.expectEqual(
        @as(u64, 1),
        try runPreparedTask(&control, task_id, .{ .text = "poison this Session" }),
    );
    try waitTaskSnapshot(
        &control,
        "\"id\":\"1\"",
        "\"conversationCoverage\":\"excluded\",\"phase\":\"failed\"",
    );
    try waitTaskSnapshot(
        &control,
        "\"id\":\"1\"",
        "\"continuationRecoveryAvailable\":true",
    );
    fake_core.lock();
    const destroyed_after_poison = fake_core.session_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), destroyed_after_poison);

    _ = try control.restoreTaskConversation(
        task_id,
        try control.taskBindingEpoch(task_id),
    );
    try waitTaskSnapshot(
        &control,
        "\"id\":\"1\"",
        "\"continuationAvailable\":true",
    );
    try std.testing.expectEqual(
        @as(u64, 2),
        try runPreparedTask(&control, task_id, .{ .text = "continue the same Task" }),
    );
    try waitTaskSnapshot(
        &control,
        "\"id\":\"2\",\"conversationCoverage\":\"included\",\"phase\":\"completed\"",
        "\"outcome\":\"completed\"",
    );
}

test "queued pre-Core shutdown tail stays visible but does not invalidate its checkpoint" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(1);
    const home = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(home);
    var checkpoint_tmp = std.testing.tmpDir(.{});
    defer checkpoint_tmp.cleanup();
    var checkpoint_root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const checkpoint_root_len = try checkpoint_tmp.dir.realPath(
        std.testing.io,
        &checkpoint_root_storage,
    );
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(
        std.testing.io,
        checkpoint_root_storage[0..checkpoint_root_len],
    );
    defer checkpoint_store.deinit();
    const persistence_storage = try std.testing.allocator.alloc(
        u8,
        product_task.history.max_store_bytes,
    );
    defer std.testing.allocator.free(persistence_storage);
    var persistence = TaskPersistenceProbe{ .storage = persistence_storage };

    var runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 2,
    });
    var runtime_live = true;
    defer if (runtime_live) {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    };
    var first_configuration = productControlConfiguration();
    first_configuration.directories.canonical_user_home = home;
    first_configuration.task_persistence = persistence.capability();
    first_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var first = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 2,
            .max_runs_per_task = 3,
        },
        first_configuration,
    );
    var first_live = true;
    defer if (first_live) first.deinit();
    try installControlExecution(&first);
    const continuation_task = try first.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&first));
    try first.renameTask(continuation_task, "continuation target");
    try std.testing.expectEqual(
        @as(u64, 1),
        try runPreparedTask(&first, continuation_task, .{ .text = "durable checkpoint" }),
    );
    try waitCheckpointRecord(&first, &persistence);

    const blocker_task = try first.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&first));
    try first.renameTask(blocker_task, "executor blocker");
    // A Run can occupy the executor queue only after its Skill query completes.
    try std.testing.expectError(error.CatalogLoading, first.runTask(continuation_task, .{ .text = "never entered AgentCore" }));
    try settleWorkspaceSkillQueries(&first, try first.taskWorkspaceId(continuation_task));
    fake_core.setSessionPlan(.controlled);
    fake_core.rearmControlled();
    _ = try runPreparedTask(&first, blocker_task, .{ .text = "occupy executor" });
    try waitTaskSnapshot(
        &first,
        "\"title\":\"executor blocker\"",
        "\"currentRunPhase\":\"running\"",
    );
    try std.testing.expectEqual(
        @as(u64, 2),
        try runPreparedTask(&first, continuation_task, .{ .text = "never entered AgentCore" }),
    );
    try waitTaskSnapshot(
        &first,
        "\"title\":\"continuation target\"",
        "\"currentRunPhase\":\"queued\"",
    );
    first.shutdownExecutor();
    fake_core.lock();
    const run_calls_before_restart = fake_core.run_calls;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 2), run_calls_before_restart);
    const shutdown_history = persistence_storage[0..persistence.len];
    try std.testing.expect(std.mem.indexOf(
        u8,
        shutdown_history,
        "\"id\":2,\"coverage\":\"excluded\"",
    ) != null);
    const restart_history = try std.testing.allocator.dupe(u8, shutdown_history);
    defer std.testing.allocator.free(restart_history);
    first.deinit();
    first_live = false;
    try shutdownTestComposition(runtime);
    deinitTestComposition(runtime);
    runtime_live = false;

    fake_core.reset();
    fake_core.setRestoreHistory(1, 0);
    fake_core.setCheckpointGeneration(1);
    runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 2,
    });
    runtime_live = true;
    var restored_configuration = productControlConfiguration();
    restored_configuration.directories.canonical_user_home = home;
    restored_configuration.task_persistence = persistence.capabilityRestored(restart_history);
    restored_configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var restored = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 2,
            .max_runs_per_task = 3,
        },
        restored_configuration,
    );
    defer restored.deinit();
    try installControlExecution(&restored);
    const restored_workspace = try restored.openWorkspace(productControlTaskInput());
    try settleWorkspaceSkillQueries(&restored, restored_workspace);
    try waitTaskSnapshot(
        &restored,
        "\"title\":\"continuation target\"",
        "\"continuationRecoveryAvailable\":true",
    );
    _ = try restored.restoreTaskConversation(
        continuation_task,
        try restored.taskBindingEpoch(continuation_task),
    );
    try waitTaskSnapshot(
        &restored,
        "\"title\":\"continuation target\"",
        "\"continuationAvailable\":true",
    );
    fake_core.setCheckpointGeneration(2);
    try std.testing.expectEqual(
        @as(u64, 3),
        try runPreparedTask(
            &restored,
            continuation_task,
            .{ .text = "continue after queued tail" },
        ),
    );
    try waitTaskSnapshot(
        &restored,
        "\"title\":\"continuation target\"",
        "\"id\":\"3\",\"conversationCoverage\":\"included\",\"phase\":\"completed\"",
    );
}

test "Product Control shutdown rejects new Task admission without creating product state" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_tasks = 1,
        .max_runs_per_task = 1,
    }, productControlConfiguration());
    defer control.deinit();

    control.shutdownExecutor();
    try std.testing.expectError(
        error.ExecutorShuttingDown,
        control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control)),
    );
    try std.testing.expectEqual(@as(u64, 0), control.currentRevision());

    var snapshot_storage: [8192]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"tasks\":[]") != null);
}

test "late event from a finalized Run is dropped and newer active work continues" {
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_tasks = 1,
        .max_runs_per_task = 2,
    }, productControlConfiguration());
    defer control.deinit();
    try installControlExecution(&control);

    const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
    const first_run_id = try runPreparedTask(
        &control,
        task_id,
        .{ .text = "finish first" },
    );
    try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");
    fake_core.releaseControlled();
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");

    fake_core.rearmControlled();
    _ = try runPreparedTask(&control, task_id, .{ .text = "new active work" });
    try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");

    const encoded = "{\"text_chunk\":\"late\"}";
    var late_event = lifecycle.OwnedCoreEvent{
        .session_id = task_id,
        .run_id = first_run_id,
        .encoded_bytes = encoded.len,
        .json = try std.testing.allocator.dupe(u8, encoded),
        .event = try lifecycle.decodeCoreEvent(std.testing.allocator, encoded),
        .allocator = std.testing.allocator,
    };
    defer late_event.deinit();
    try control.applyEvent(&late_event);
    try std.testing.expectEqual(@as(u64, 1), control.testLateTerminalEventCount());

    var snapshot_storage: [128 * 1024]u8 = undefined;
    const open_snapshot = try control.writeAggregateFixture(&snapshot_storage);
    try std.testing.expect(std.mem.indexOf(u8, open_snapshot, "\"lifecycle\":\"open\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, open_snapshot, "\"currentRunPhase\":\"running\"") != null);
    fake_core.releaseControlled();
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
}

test "expanded text and file limits reach AgentCore intact and reject overflow before consumption" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(
        std.testing.io,
        std.testing.allocator,
        root_storage[0..root_len],
    );
    defer automatic_root.deinit();
    var attachment_store = try product_control.AttachmentFileStore.init(std.testing.io, std.testing.allocator, root_storage[0..root_len]);
    defer attachment_store.deinit();
    var control = try product_control.Runtime.init(
        std.testing.allocator,
        std.testing.io,
        runtime.runtimePort(),
        .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
            .max_runs_per_task = 2,
        },
        .{ .change_notifier = default_change_notifier, .attachment_store = &attachment_store, .attachment_images = .{ .decode_fn = fixture.decodeTestAttachmentImage }, .directories = .{ .testing_automatic_workspace_root = &automatic_root } },
    );
    defer control.deinit();
    try installControlExecution(&control);

    const limits = product_control.Limits{};
    const text = try std.testing.allocator.alloc(u8, limits.max_user_message_bytes + 1);
    defer std.testing.allocator.free(text);
    @memset(text, 'x');
    const file = try std.testing.allocator.alloc(u8, limits.max_attachment_file_bytes + 1);
    defer std.testing.allocator.free(file);
    @memset(file, 'f');
    var descriptors: [8]product_control.AttachmentDescriptor = undefined;
    try std.testing.expectError(error.FileTooLarge, control.stageAttachments(
        &.{.{ .display_name = "build.log", .bytes = file }},
        &descriptors,
    ));
    const candidates = [_]product_control.AttachmentCandidate{
        .{ .display_name = "build.log", .bytes = file[0 .. file.len - 1] },
    } ** 8;
    const staged = try control.stageAttachments(&candidates, &descriptors);
    var ids: [8]u64 = undefined;
    for (staged, &ids) |descriptor, *id| {
        try std.testing.expect(descriptor.kind == .file);
        try std.testing.expectEqual(limits.max_attachment_file_bytes, descriptor.size_bytes);
        id.* = descriptor.id;
    }
    const task_id = try control.createTaskForWorkspace(.automatic, null, try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = null });
    try std.testing.expectError(error.ProjectionCapacity, control.runTask(task_id, .{ .text = text }));
    try std.testing.expectError(error.ProjectionCapacity, control.runTask(task_id, .{
        .multimodal = .{ .text = text, .attachment_ids = &ids },
    }));
    // The Core receives bounded references, never the 800 MB of file bodies.
    fake_core.expected_multimodal_parts = null;
    fake_core.expected_multimodal_text = text[0 .. text.len - 1];
    const run_id = try runPreparedTask(&control, task_id, .{ .multimodal = .{
        .text = text[0 .. text.len - 1],
        .attachment_ids = &ids,
    } });
    var needle: [192]u8 = undefined;
    try waitControlSnapshot(&control, try std.fmt.bufPrint(
        &needle,
        "\"id\":\"{d}\",\"conversationCoverage\":\"included\",\"phase\":\"completed\"",
        .{run_id},
    ));
    try std.testing.expect(fake_core.multimodal_text_matches);
    try std.testing.expectEqual(@as(usize, 9), fake_core.multimodal_part_count);
    try std.testing.expectEqual(@as(usize, 8), fake_core.multimodal_reference_count);
    try std.testing.expect(fake_core.multimodal_prompt_bytes < limits.max_user_message_bytes + 8 * 8192);
    for (ids) |id| try std.testing.expect(!control.releaseAttachment(id));
}

test "approval mutation workers retain the same Session and historical Run permission facts" {
    for ([_]bool{ true, false }) |answer_before_full| {
        fake_core.reset();
        fake_core.setNextPlan(.ui_wait);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var checkpoint_store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
        defer checkpoint_store.deinit();
        const bytes = try std.testing.allocator.alloc(u8, 1024 * 1024);
        defer std.testing.allocator.free(bytes);
        var history = TaskPersistenceProbe{ .storage = bytes, .main_thread = std.Thread.getCurrentId() };
        var configuration = productControlConfiguration();
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = history.capability();
        configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1 }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.workspace_root = home;
        input.trust = .explicitly_trusted;
        input.approval_mode = .manual;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        const task = control.testTask(task_id).?;
        const epoch = task.durable.binding_epoch;
        const route = task.runtime.routeId();
        var original = try task.runtime.acquireAccess();
        const session_pointer = original.session;
        original.deinit();
        var expected_generation: u64 = 1;
        for ([_]product_control.ApprovalMode{ .full_access, .manual, .auto_review, .manual }) |target| {
            const prior_revision = task.durable.approval_revision;
            const prior_profile = task.durable.permission_profile;
            const ack = try control.setApprovalMode(task_id, target, epoch, prior_revision);
            try std.testing.expectEqual(prior_revision + 1, ack);
            try std.testing.expectEqual(prior_profile, task.durable.permission_profile);
            var settled = beginControlWait(&control);
            while (true) : (try settled.next()) {
                control.syncLifecycle();
                if (task.approval_change == null) break;
            }
            try std.testing.expect(task.approval_change == null);
            try std.testing.expectEqual(.completed, task.approval_result.?.outcome);
            try std.testing.expectEqual(target, try control.taskApprovalMode(task_id));
            try std.testing.expectEqual(ack, task.durable.approval_revision);
            try std.testing.expectEqual(epoch, task.durable.binding_epoch);
            try std.testing.expectEqual(route, task.runtime.routeId());
            try std.testing.expectEqual(@as(u64, 0), task.durable.next_run_generation);
            var access = try task.runtime.acquireAccess();
            defer access.deinit();
            try std.testing.expectEqual(session_pointer, access.session);
            const mode: lifecycle.PermissionMode = if (target == .full_access) .full_access else .accept_edits;
            if (prior_profile != target.profile()) expected_generation += 1;
            const observed = try access.updatePermissionMode(mode, mode);
            try std.testing.expect(!observed.changed);
            try std.testing.expectEqual(expected_generation, observed.policy_generation);
            const checkpoint = task.durable.checkpoint orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(u64, 0), checkpoint.session.last_run_id);
            var cancel: std.atomic.Value(bool) = .init(false);
            var verified = try checkpoint_store.openVerified(checkpoint.blob, &cancel);
            verified.deinit();
            var canonical = try product_task.history.decode(std.testing.allocator, bytes[0..history.len], .{
                .max_workspaces = 1,
                .max_tasks = 1,
                .max_runs_per_task = 8,
                .max_compacts_per_task = 8,
                .max_file_changes_per_run = 8,
                .max_commentary_segments_per_run = 64,
                .max_file_refs_per_tool = 8,
                .max_ui_history_per_task = 8,
                .max_workspace_bytes = 4096,
                .max_task_title_bytes = 512,
                .max_user_message_bytes = 4096,
                .max_assistant_message_bytes = 4096,
                .max_tool_field_bytes = 4096,
                .max_file_ref_field_bytes = 4096,
                .max_execution_model_bytes = 512,
                .max_terminal_diagnostic_bytes = 512,
            });
            defer canonical.deinit();
            try std.testing.expectEqual(ack, canonical.value.tasks[0].approval_revision);
            try std.testing.expectEqualStrings(@tagName(target.profile()), canonical.value.tasks[0].permission_profile);
            try std.testing.expectEqual(target == .auto_review, canonical.value.tasks[0].permission_review_delegated);
        }
        // A permission request after two Core mutations carries generation three.
        // Its audit keeps the creating Run profile when the Task later changes.
        const manual_run = try runPreparedTask(&control, task_id, .{ .text = "ask at the current policy generation" });
        try waitControlSnapshot(&control, "\"currentRunPhase\":\"waiting_ui\"");
        const request_id = task.runtime.pending_ui_request_id;
        {
            var access = try task.runtime.acquireAccess();
            defer access.deinit();
            var pending = try access.copyPendingUiRequest(std.testing.allocator);
            defer pending.deinit();
            var parsed = try lifecycle.decodePermissionRequest(std.testing.allocator, pending.json);
            defer parsed.deinit();
            try std.testing.expectEqual(expected_generation, parsed.value().policy_generation);
        }
        if (answer_before_full) {
            try control.respondUi(task_id, manual_run, request_id, .{ .permission = .deny_once });
            try std.testing.expectEqual(.user, task.durable.ui_history[0].?.answered_by.?);
            // The summary arrives asynchronously via Core's provenance event; wait
            // for Product to consume that event before inspecting the durable audit.
            var recorded = beginControlWait(&control);
            while (true) : (try recorded.next()) {
                try control.drainAgentEvents();
                if (task.durable.ui_history[0].?.permission != null) break;
            }
            try std.testing.expect(task.durable.ui_history[0].?.permission != null);
            try std.testing.expectEqual(expected_generation, task.durable.ui_history[0].?.permission.?.policy_generation);
        }
        const old_checkpoint = task.durable.checkpoint.?.blob;
        const full_revision = try control.setApprovalMode(task_id, .full_access, epoch, task.durable.approval_revision);
        var changed = beginControlWait(&control);
        while (true) : (try changed.next()) {
            try control.drainAgentEvents();
            if (task.approval_change == null) break;
        }
        try std.testing.expectEqual(.verifying, task.approval_result.?.outcome);
        try std.testing.expectEqual(full_revision, task.durable.approval_revision);
        try std.testing.expectEqual(.full_access, task.durable.permission_profile);
        try std.testing.expectEqual(.approval_required, task.durable.runs[0].?.permission_profile);
        try std.testing.expectEqual(manual_run, task.runtime.active_operation.run);
        try std.testing.expectEqual(route, task.runtime.routeId());
        try std.testing.expectEqualDeep(old_checkpoint, task.durable.checkpoint.?.blob);
        if (!answer_before_full) {
            var buffer: [128 * 1024]u8 = undefined;
            const snapshot = try control.writeAggregateFixture(&buffer);
            try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"previousPolicy\":true") != null);
            try std.testing.expectError(error.InvalidUiResponse, control.respondUi(task_id, manual_run, request_id, .{ .permission = .allow_session }));
            try control.respondUi(task_id, manual_run, request_id, .{ .permission = .deny_once });
        }
        fake_core.releaseControlled();
        var completed = beginControlWait(&control);
        while (true) : (try completed.next()) {
            try control.drainAgentEvents();
            if (task.approval_result.?.outcome == .completed and !task.runtime.worker_leases.hasLive()) break;
        }
        try std.testing.expectEqual(.completed, task.approval_result.?.outcome);
        try std.testing.expectEqual(.completed, task_state.runPhase(&task.durable.runs[0].?));
        try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
        fake_core.rearmControlled();
        for (&fake_core.sessions) |*session| {
            session.lock();
            if (session.in_use and !session.destroyed) session.plan = .immediate;
            session.unlock();
        }
        const full_run = try runPreparedTask(&control, task_id, .{ .text = "execute under the committed full access mode" });
        // currentRunPhase projects active Runs only; completion is a durable
        // terminal fact on the creating Run, not an active snapshot phase.
        var next_completed = beginControlWait(&control);
        while (true) : (try next_completed.next()) {
            try control.drainAgentEvents();
            if (task_state.runPhase(&task.durable.runs[1].?) == .completed) break;
        }
        try std.testing.expectEqual(.completed, task_state.runPhase(&task.durable.runs[1].?));
        try std.testing.expect(full_run != manual_run);
        try std.testing.expectEqual(.full_access, task.durable.runs[1].?.permission_profile);
        try std.testing.expectEqual(.approval_required, task.durable.runs[0].?.permission_profile);
        try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
        var restart_configuration = configuration;
        restart_configuration.task_persistence = history.capabilityRestored(bytes[0..history.len]);
        var restarted = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1 }, restart_configuration);
        defer restarted.deinit();
        const saved = restarted.testTask(task_id).?;
        try std.testing.expectEqual(.full_access, try restarted.taskApprovalMode(task_id));
        try std.testing.expectEqual(full_revision, saved.durable.approval_revision);
        try std.testing.expectEqual(.approval_required, saved.durable.runs[0].?.permission_profile);
        try std.testing.expectEqual(.full_access, saved.durable.runs[1].?.permission_profile);
        try std.testing.expectEqual(.user, saved.durable.ui_history[0].?.answered_by.?);
        try std.testing.expectEqual(expected_generation, saved.durable.ui_history[0].?.permission.?.policy_generation);
        fake_core.lock();
        const runs = fake_core.run_calls;
        const mutations = fake_core.permission_mode_updates;
        const unavailable = fake_core.ui_unavailable_callbacks;
        fake_core.unlock();
        try std.testing.expectEqual(@as(usize, 2), runs);
        try std.testing.expectEqual(@as(usize, 0), unavailable);
        // Three real mutations plus the four no-op observations above. Neither
        // Host delegation change invokes the official Core mutation function.
        try std.testing.expectEqual(@as(usize, 7), mutations);
    }
}

test "approval Core refusal and export failure keep the old mode or restore its baseline" {
    const SyncFault = struct {
        var remaining: std.atomic.Value(u32) = .init(0);
        fn fileSync(context: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
            const count = remaining.load(.acquire);
            if (count != 0 and remaining.fetchSub(1, .acq_rel) == 1) return error.InputOutput;
            return std.testing.io.vtable.fileSync(context, file);
        }
    };
    const Case = struct {
        mode_status: ?u32 = null,
        close_fails: bool = false,
        artifact_unknown: bool = false,
        restore_required: bool = true,
        reason: product_task.ApprovalFailureReason = .checkpoint_failed,
    };
    for ([_]Case{
        .{},
        .{ .close_fails = true },
        .{ .mode_status = wire.STATUS_BUSY, .restore_required = false, .reason = .busy },
        .{ .mode_status = wire.STATUS_CHECKPOINT_BUDGET_REQUIRED, .restore_required = false, .reason = .budget_required },
        .{ .mode_status = wire.STATUS_RESOURCE_LIMIT, .restore_required = false, .reason = .mode_update_failed },
        .{ .mode_status = wire.STATUS_CORE_ERROR, .reason = .mode_update_failed },
        .{ .artifact_unknown = true, .reason = .recovery_failed },
    }) |case| {
        fake_core.reset();
        // Official Core starts exported checkpoint generations at one.
        fake_core.setCheckpointGeneration(1);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        SyncFault.remaining.store(0, .release);
        defer SyncFault.remaining.store(0, .release);
        var store_vtable = std.testing.io.vtable.*;
        store_vtable.fileSync = SyncFault.fileSync;
        const store_io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &store_vtable };
        var checkpoint_store = try product_task.checkpoint_store.FileStore.init(store_io, home);
        defer checkpoint_store.deinit();
        const bytes = try std.testing.allocator.alloc(u8, 1024 * 1024);
        defer std.testing.allocator.free(bytes);
        var history = TaskPersistenceProbe{ .storage = bytes };
        var configuration = productControlConfiguration();
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = history.capability();
        configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1 }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.workspace_root = home;
        input.trust = .explicitly_trusted;
        input.approval_mode = .manual;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        const task = control.testTask(task_id).?;
        const epoch = task.durable.binding_epoch;
        const route = task.runtime.routeId();
        _ = try control.setApprovalMode(task_id, .full_access, epoch, 1);
        try std.testing.expectEqual(.baseline_export, task.approval_change.?.phase);
        const baseline = pending: {
            for (control.task_runtime.approval_jobs) |entry| if (entry) |slot| {
                if (slot.recipient.taskId() == task_id) break :pending slot.job;
            };
            return error.TestUnexpectedResult;
        };
        var baseline_ready = beginControlWait(&control);
        while (true) : (try baseline_ready.next()) {
            if (baseline.completionReady()) break;
        }
        try std.testing.expect(baseline.completionReady());
        try std.testing.expect(baseline.outcome == .checkpoint);
        // Baseline export is finished; configure only the following mutation
        // or export before its job starts. No in-flight fixture field changes.
        fake_core.lock();
        if (case.restore_required) fake_core.session_created = 0;
        fake_core.unlock();
        if (case.mode_status) |status| {
            for (&fake_core.sessions) |*session| {
                session.lock();
                if (session.in_use and !session.destroyed) {
                    session.forced_permission_mode_status = status;
                    session.permission_session_granted = true;
                }
                session.unlock();
            }
        } else if (case.artifact_unknown) {
            fake_core.lock();
            fake_core.checkpoint_payload = "unconfirmed-mode-artifact";
            fake_core.unlock();
            // Temp file sync succeeds; only the final, post-rename durability
            // sync fails. POSIX also syncs the parent in begin(). Every other
            // I/O operation keeps the actual filesystem implementation.
            SyncFault.remaining.store(if (@import("builtin").os.tag == .windows) 2 else 3, .release);
        } else fake_core.forceNextCheckpointExportStatus(wire.STATUS_RESOURCE_LIMIT);
        if (case.close_fails) fake_core.forceNextSessionDestroyStatus(wire.STATUS_CORE_ERROR);
        var changed = beginControlWait(&control);
        while (true) : (try changed.next()) {
            control.syncLifecycle();
            if (task.approval_change == null) break;
        }
        try std.testing.expect(task.approval_change == null);
        try std.testing.expectEqual(.failed, task.approval_result.?.outcome);
        try std.testing.expectEqual(@as(@TypeOf(task.runtime.last_restore_failure), null), task.runtime.last_restore_failure);
        if (case.close_fails) {
            try std.testing.expectEqual(.recovery_failed, task.approval_result.?.reason.?);
            try std.testing.expect(task.runtime.close_failed);
            try std.testing.expect(task.runtime.last_restore_report == null);
            for (0..10) |_| control.syncLifecycle();
            try std.testing.expectError(error.TaskClosing, control.runTask(task_id, .{ .text = "uncommitted mode cannot execute" }));
            try std.testing.expectEqual(.manual, try control.taskApprovalMode(task_id));
            try std.testing.expectEqual(@as(u64, 1), task.durable.approval_revision);
            try std.testing.expectEqual(epoch, task.durable.binding_epoch);
            try std.testing.expectEqual(@as(u64, 1), task.durable.checkpoint.?.anchor.terminal.approval);
            fake_core.lock();
            const restores = fake_core.checkpoint_restores;
            fake_core.unlock();
            try std.testing.expectEqual(@as(usize, 0), restores);
            continue;
        }
        try std.testing.expectEqual(case.reason, task.approval_result.?.reason.?);
        try std.testing.expectEqual(.manual, try control.taskApprovalMode(task_id));
        try std.testing.expectEqual(@as(u64, 1), task.durable.approval_revision);
        try std.testing.expectEqual(epoch + @as(u64, if (case.restore_required and !case.artifact_unknown) 1 else 0), task.durable.binding_epoch);
        try std.testing.expectEqual(case.restore_required, route != task.runtime.routeId());
        try std.testing.expectEqual(case.restore_required and !case.artifact_unknown, task.runtime.last_restore_report != null);
        try std.testing.expect(!task.runtime.worker_leases.hasLive());
        for (0..10) |_| control.syncLifecycle();
        fake_core.lock();
        const updates_before_observation = fake_core.permission_mode_updates;
        const runs = fake_core.run_calls;
        fake_core.unlock();
        try std.testing.expectEqual(@as(usize, 1), updates_before_observation);
        try std.testing.expectEqual(@as(usize, 0), runs);
        if (!case.restore_required) {
            for (&fake_core.sessions) |*session| {
                session.lock();
                const active = session.in_use and !session.destroyed;
                const granted = session.permission_session_granted;
                session.unlock();
                if (active) try std.testing.expect(granted);
            }
        }
        const checkpoint = task.durable.checkpoint orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u64, 1), checkpoint.anchor.terminal.approval);
        if (case.artifact_unknown) {
            try std.testing.expectEqual(@as(u32, 0), SyncFault.remaining.load(.acquire));
            try std.testing.expectEqual(.outcome_unknown, control.checkpointStoreHealth());
            var cancelled: std.atomic.Value(bool) = .init(false);
            var old_source = try checkpoint_store.openVerified(checkpoint.blob, &cancelled);
            old_source.deinit();
            const payload = "unconfirmed-mode-artifact";
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(payload, &digest, .{});
            const uncertain: product_task.checkpoint_store.Identity = .{
                .task_id = task_id,
                .generation = 1,
                .digest = digest,
                .byte_size = payload.len,
            };
            var candidate_source = try checkpoint_store.openVerified(uncertain, &cancelled);
            candidate_source.deinit();
            try std.testing.expectError(error.ApprovalUnavailable, control.setApprovalMode(task_id, .full_access, epoch, 1));
            for (0..10) |_| control.syncLifecycle();
            try std.testing.expectEqual(.outcome_unknown, control.checkpointStoreHealth());
            // A readable file alone cannot turn an unknown durability result
            // into a committed mode, or trigger cleanup of either recovery point.
            var retained_source = try checkpoint_store.openVerified(uncertain, &cancelled);
            retained_source.deinit();
            // The existing recovery Gate requires a ready checkpoint store.
            // Unknown durability keeps that Gate closed; do not weaken it just
            // because its old recovery point is presently readable.
            try std.testing.expect(!task.runtime.hasAttachedSession());
            try std.testing.expectEqual(.none, task.runtime.active_operation);
            try std.testing.expectError(error.TaskClosing, control.runTask(task_id, .{ .text = "unknown checkpoint store cannot execute" }));
            try std.testing.expectError(error.RecoveryUnavailable, control.restoreTaskConversation(task_id, epoch));
            fake_core.lock();
            const restores = fake_core.checkpoint_restores;
            const creates = fake_core.session_created;
            const destroys = fake_core.session_destroyed;
            const runs_after = fake_core.run_calls;
            const updates_after = fake_core.permission_mode_updates;
            fake_core.unlock();
            try std.testing.expectEqual(@as(usize, 0), restores);
            try std.testing.expectEqual(@as(usize, 0), creates);
            try std.testing.expectEqual(@as(usize, 1), destroys);
            try std.testing.expectEqual(@as(usize, 0), runs_after);
            try std.testing.expectEqual(@as(usize, 1), updates_after);
            continue;
        }
        var access = try task.runtime.acquireAccess();
        defer access.deinit();
        const observed = try access.updatePermissionMode(.accept_edits, .accept_edits);
        try std.testing.expect(!observed.changed);
        try std.testing.expectEqual(@as(u64, 1), observed.policy_generation);
        fake_core.lock();
        const restores = fake_core.checkpoint_restores;
        fake_core.unlock();
        try std.testing.expectEqual(@as(usize, if (case.restore_required) 1 else 0), restores);
    }
}

test "approval recovery owns restore before waiting input" {
    const Gate = struct {
        claimed: std.atomic.Value(bool) = .init(false),
        entered: fixture.Reached = .{},
        released: std.atomic.Value(bool) = .init(false),

        fn wait(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.claimed.swap(true, .acq_rel)) return;
            self.entered.mark();
            while (!self.released.load(.acquire))
                std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
        }

        fn cancel(_: *anyopaque) void {}
    };
    for ([_]enum { waiting, recovering }{ .waiting, .recovering }) |phase| {
        fake_core.reset();
        fake_core.setCheckpointGeneration(1);
        if (phase == .waiting) {
            fake_core.setNextPlan(.controlled);
            fake_core.makeNextCheckpointResultMalformed();
        }
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var checkpoint_store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
        defer checkpoint_store.deinit();
        const bytes = try std.testing.allocator.alloc(u8, 1024 * 1024);
        defer std.testing.allocator.free(bytes);
        var history = TaskPersistenceProbe{ .storage = bytes };
        var configuration = productControlConfiguration();
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = history.capability();
        configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1 }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.workspace_root = home;
        input.trust = .explicitly_trusted;
        input.approval_mode = .manual;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        try waitInitialTaskCatalog(&control, task_id);
        const task = control.testTask(task_id).?;
        var close_gate: Gate = .{};
        var restore_gate: Gate = .{};
        fake_core.lock();
        fake_core.session_destroy_probe = .{ .context = &close_gate, .observe_fn = Gate.wait };
        fake_core.unlock();
        defer {
            restore_gate.released.store(true, .release);
            close_gate.released.store(true, .release);
            fake_core.releaseControlled();
            fake_core.lock();
            fake_core.session_destroy_probe = null;
            fake_core.unlock();
        }
        const old_run_id = if (phase == .waiting) running: {
            const id = try runPreparedTask(&control, task_id, .{ .text = "run before approval change" });
            fake_core.waitRunEntered();
            try std.testing.expectEqual(.attached, std.meta.activeTag(task.runtime.attachment));
            try std.testing.expectEqual(id, task.runtime.active_operation.run);
            try control.stopTask(task_id);
            break :running id;
        } else null;

        const attempt_before = control.task_runtime.next_restore_attempt_id;
        const revision = try control.setApprovalMode(task_id, .full_access, task.durable.binding_epoch, 1);
        if (old_run_id) |id| {
            const old_run = task_state.findRun(task.durable.runs, id).?;
            // The last lease belongs to checkpoint postprocessing. Task folds
            // the poisoned disposition and starts close on the same turn that
            // releases it, while approval is still waiting.
            var poisoned = beginControlWait(&control);
            while (true) : (try poisoned.next()) {
                if (old_run.checkpoint.state.load(.acquire) == .failure_ready and
                    task.runtime.worker_leases.liveCount() == 1) break;
            }
            // The close worker entering the gate wakes nobody.
            var closing = beginControlWait(&control);
            close_gate.entered.alsoEnds(&closing);
            while (true) : (try closing.next()) {
                try control.drainAgentEvents();
                if (close_gate.entered.isMarked()) break;
            }
            try std.testing.expectEqual(.cancelled, task_state.productTerminalFacts(old_run).?.outcome);
            try std.testing.expectEqual(.poisoned, old_run.checkpoint.session_disposition.?);
            try std.testing.expectEqual(.closing, std.meta.activeTag(task.runtime.attachment));
        } else {
            const baseline = for (control.task_runtime.approval_jobs) |entry| {
                if (entry) |slot| if (slot.recipient.taskId() == task_id) break slot.job;
            } else return error.TestUnexpectedResult;
            var baseline_ready = beginControlWait(&control);
            while (true) : (try baseline_ready.next()) {
                if (baseline.completionReady()) break;
            }
            try std.testing.expect(baseline.completionReady() and baseline.outcome == .checkpoint);
            fake_core.forceNextCheckpointExportStatus(wire.STATUS_RESOURCE_LIMIT);
            var closing = beginControlWait(&control);
            close_gate.entered.alsoEnds(&closing);
            while (true) : (try closing.next()) {
                control.syncLifecycle();
                if (close_gate.entered.isMarked()) break;
            }
            try std.testing.expect(close_gate.entered.isMarked());
            fake_core.setRestoredLogicalId(task.durable.checkpoint.?.session.logical_session_id);
        }
        try std.testing.expectEqualStrings(@tagName(phase), @tagName(task.approval_change.?.phase));

        const operation_id = "approval-queued-input";
        const accepted = try control.sendInput(operation_id, task_id, .{ .text = "run after approval recovery" });
        try std.testing.expectEqual(.accepted, accepted.outcome);
        try std.testing.expectEqual(.waiting, task.input_submissions.items[0].state);
        try std.testing.expectEqual(attempt_before, control.task_runtime.next_restore_attempt_id);
        if (phase == .waiting) {
            // A queued history write would mask the input admission window.
            var history_settled = beginControlWait(&control);
            while (true) : (try history_settled.next()) {
                control.syncLifecycle();
                if (!control.task_runtime.approvalHistoryWorkerActive() and !control.history_writer.dirty) break;
            }
            // Keep the admitted restore queued while checking who acquired it.
            try control.executor.enqueue(.{ .identity = &restore_gate, .context = &restore_gate, .execute_fn = Gate.wait, .cancel_fn = Gate.cancel });
            try restore_gate.entered.wait();
        }
        close_gate.released.store(true, .release);
        var restoring = beginControlWait(&control);
        while (true) : (try restoring.next()) {
            control.syncLifecycle();
            if (task.runtime.active_operation == .restore or task.approval_change == null) break;
        }
        try std.testing.expectEqual(.restore, std.meta.activeTag(task.runtime.active_operation));
        try std.testing.expectEqual(.detached, std.meta.activeTag(task.runtime.attachment));
        try std.testing.expectEqual(false, task.input_submissions.items[0].preparation_attempted);
        try std.testing.expectEqual(@as(?u64, attempt_before), task.approval_change.?.recovery_attempt_id);
        try std.testing.expectEqual(attempt_before, task.runtime.active_operation.restore.id);
        restore_gate.released.store(true, .release);

        const queued_run = completed: {
            var queued_completed = beginControlWait(&control);
            while (true) : (try queued_completed.next()) {
                try control.drainAgentEvents();
                control.syncLifecycle();
                for (task.durable.runs) |*entry| if (entry.*) |*run| {
                    const submission = run.submission orelse continue;
                    if (!std.mem.eql(u8, submission.operationId(), operation_id)) continue;
                    try std.testing.expect(task.approval_change == null);
                    if (task_state.productTerminalFacts(run)) |terminal| {
                        try std.testing.expectEqual(.completed, terminal.outcome);
                        break :completed run;
                    }
                };
            }
        };
        try std.testing.expectEqual(attempt_before + 1, control.task_runtime.next_restore_attempt_id);
        try std.testing.expectEqual(revision, task.approval_result.?.revision);
        if (phase == .recovering) {
            try std.testing.expectEqual(.failed, task.approval_result.?.outcome);
            try std.testing.expectEqual(.checkpoint_failed, task.approval_result.?.reason.?);
            try std.testing.expectEqual(.approval_required, queued_run.permission_profile);
        } else {
            try std.testing.expectEqual(.completed, task.approval_result.?.outcome);
            try std.testing.expectEqual(.full_access, queued_run.permission_profile);
            for (&fake_core.sessions) |*session| {
                session.lock();
                defer session.unlock();
                if (!session.in_use or session.destroyed) continue;
                try std.testing.expectEqual(wire.PERMISSION_FULL_ACCESS, session.permission_mode_code);
                break;
            } else return error.ExpectedLiveSession;
        }
    }
}

test "approval fresh recovery stays queued and one failure never starts an implicit retry" {
    const Blocker = struct {
        entered: fixture.Reached = .{},
        released: std.atomic.Value(bool) = .init(false),
        fn execute(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.entered.mark();
            while (!self.released.load(.acquire)) std.Thread.yield() catch {};
        }
        fn cancel(_: *anyopaque) void {}
    };
    fake_core.reset();
    fake_core.setNextPlan(.invalid_result_layout);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var checkpoint_store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer checkpoint_store.deinit();
    const bytes = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    var history = TaskPersistenceProbe{ .storage = bytes };
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = history.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1, .max_runs_per_task = 2 }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    var input = productControlTaskInput();
    input.workspace_root = home;
    input.trust = .explicitly_trusted;
    input.approval_mode = .manual;
    const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    try waitInitialTaskCatalog(&control, task_id);
    _ = try runPreparedTask(&control, task_id, .{ .text = "fail without covering Conversation history" });
    try waitTaskSnapshot(&control, "\"id\":\"1\"", "\"continuationRecoveryAvailable\":true");
    const task = control.testTask(task_id).?;
    try std.testing.expect(task.durable.checkpoint == null);
    try std.testing.expectEqual(.excluded, task.durable.runs[0].?.coverage);
    const epoch = task.durable.binding_epoch;
    const attempts_before = control.task_runtime.next_restore_attempt_id;
    var blocker = Blocker{};
    defer blocker.released.store(true, .release);
    try control.executor.enqueue(.{ .identity = &blocker, .context = &blocker, .execute_fn = Blocker.execute, .cancel_fn = Blocker.cancel });
    try blocker.entered.wait();
    _ = try control.setApprovalMode(task_id, .auto_review, epoch, 1);
    try std.testing.expectEqual(.restore, std.meta.activeTag(task.runtime.active_operation));
    const queued = task.runtime.restore_job orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.queued, queued.state.load(.acquire));
    fake_core.lock();
    const created_while_queued = fake_core.session_created;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), created_while_queued);
    try std.testing.expect(control.executor.cancel(queued));
    control.syncLifecycle();
    try std.testing.expect(task.approval_change == null);
    try std.testing.expectEqual(.failed, task.approval_result.?.outcome);
    try std.testing.expectEqual(.recovery_failed, task.approval_result.?.reason.?);
    try std.testing.expectEqual(attempts_before + 1, control.task_runtime.next_restore_attempt_id);
    for (0..10) |_| control.syncLifecycle();
    try std.testing.expectEqual(attempts_before + 1, control.task_runtime.next_restore_attempt_id);
    try std.testing.expect(!task.runtime.worker_leases.hasLive());
    try std.testing.expectEqual(.manual, try control.taskApprovalMode(task_id));
    blocker.released.store(true, .release);

    // A distinct explicit request may try again. A real create failure is
    // terminal for this request, even though the next create would succeed.
    fake_core.failNextSessionCreate();
    _ = try control.setApprovalMode(task_id, .auto_review, epoch, 1);
    var changed = beginControlWait(&control);
    while (true) : (try changed.next()) {
        control.syncLifecycle();
        if (task.approval_change == null) break;
    }
    try std.testing.expect(task.approval_change == null);
    try std.testing.expectEqual(.failed, task.approval_result.?.outcome);
    try std.testing.expectEqual(.restore_rejected, task.runtime.last_restore_failure.?);
    for (0..10) |_| control.syncLifecycle();
    try std.testing.expectEqual(attempts_before + 2, control.task_runtime.next_restore_attempt_id);
    try std.testing.expect(!task.runtime.hasAttachedSession());
    try std.testing.expectEqual(@as(u64, 1), task.durable.approval_revision);

    fake_core.setNextPlan(.immediate);
    _ = try control.setApprovalMode(task_id, .auto_review, epoch, 1);
    var changed_again = beginControlWait(&control);
    while (true) : (try changed_again.next()) {
        control.syncLifecycle();
        if (task.approval_change == null) break;
    }
    try std.testing.expect(task.approval_change == null);
    try std.testing.expectEqual(.completed, task.approval_result.?.outcome);
    try std.testing.expectEqual(.auto_review, try control.taskApprovalMode(task_id));
    try std.testing.expectEqual(@as(u64, 2), task.durable.approval_revision);
    try std.testing.expectEqual(epoch + 1, task.durable.binding_epoch);
    try std.testing.expectEqual(@as(u64, 1), task.durable.next_run_generation);
    try std.testing.expectEqual(.excluded, task.durable.runs[0].?.coverage);
    try std.testing.expect(task.runtime.last_restore_report == null);
    try std.testing.expect(task.runtime.last_restore_permission == null);
    try std.testing.expect(!task.runtime.worker_leases.hasLive());
    fake_core.lock();
    const created = fake_core.session_created;
    const restored = fake_core.checkpoint_restores;
    const runs = fake_core.run_calls;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 2), created);
    try std.testing.expectEqual(@as(usize, 0), restored);
    try std.testing.expectEqual(@as(usize, 1), runs);
}

test "recovery binding confirmation retains candidates and never writes on the main thread" {
    const Commit = product_task.DurableCommit;
    const Blocker = struct {
        entered: fixture.Reached = .{},
        released: std.atomic.Value(bool) = .init(false),
        fn execute(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.entered.mark();
            while (!self.released.load(.acquire)) std.Thread.yield() catch {};
        }
        fn cancel(_: *anyopaque) void {}
    };
    const Harness = struct {
        fixture_restore: ?[]const u8 = null,
        storage: []u8,
        candidate: []u8,
        main_thread: std.Thread.Id,
        len: usize = 0,
        candidate_len: usize = 0,
        main_commits: usize = 0,
        worker_commits: usize = 0,
        resolutions: usize = 0,
        recoveries: usize = 0,
        result: Commit,
        resolved: Commit,
        entered: fixture.Reached = .{},
        released: std.atomic.Value(bool) = .init(false),
        close_entered: fixture.Reached = .{},
        close_released: std.atomic.Value(bool) = .init(false),
        main_closes: std.atomic.Value(usize) = .init(0),
        close_calls: std.atomic.Value(usize) = .init(0),
        hold_close: bool = false,
        fn observeClose(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.close_calls.fetchAdd(1, .acq_rel);
            if (std.Thread.getCurrentId() == self.main_thread) {
                _ = self.main_closes.fetchAdd(1, .acq_rel);
                return;
            }
            self.close_entered.mark();
            while (self.hold_close and !self.close_released.load(.acquire)) std.Thread.yield() catch {};
        }
        fn save(context: ?*anyopaque, input: *product_task.history.Candidate) Commit {
            input.token = @splat(23);
            const bytes = product_task.history.encodeAlloc(std.testing.allocator, input.value, input.preserved, product_control.persistenceLimits(.{}, 16)) catch return .failed;
            defer std.testing.allocator.free(bytes);
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (std.Thread.getCurrentId() == self.main_thread) {
                self.main_commits += 1;
            } else {
                self.worker_commits += 1;
                if (self.worker_commits == 1) {
                    @memcpy(self.candidate[0..bytes.len], bytes);
                    self.candidate_len = bytes.len;
                    self.entered.mark();
                    while (!self.released.load(.acquire)) std.Thread.yield() catch {};
                    if (self.result == .failed or (self.result == .outcome_unknown and self.resolved == .failed)) return self.result;
                    @memcpy(self.storage[0..bytes.len], bytes);
                    self.len = bytes.len;
                    return self.result;
                }
            }
            @memcpy(self.storage[0..bytes.len], bytes);
            self.len = bytes.len;
            return .committed;
        }
        fn resolve(context: ?*anyopaque, token: product_task.history.CommitToken) Commit {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            std.debug.assert(std.mem.eql(u8, &token, &(@as(product_task.history.CommitToken, @splat(23)))));
            const bytes = self.candidate[0..self.candidate_len];
            std.debug.assert(std.Thread.getCurrentId() != self.main_thread);
            std.debug.assert(std.mem.eql(u8, bytes, self.candidate[0..self.candidate_len]));
            self.resolutions += 1;
            if (self.resolutions == 1) return .outcome_unknown;
            std.debug.assert((self.resolved == .committed) == std.mem.eql(u8, bytes, self.storage[0..self.len]));
            return self.resolved;
        }
        fn recover(context: ?*anyopaque, _: *product_task.history.Candidate) Commit {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.recoveries += 1;
            return .failed;
        }
        fn restoreFixture(context: ?*anyopaque) anyerror!?product_task.history.RecoveredState {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            const bytes = self.fixture_restore orelse return null;
            return try product_task.history.decodeRecovering(std.testing.allocator, bytes, product_control.persistenceLimits(.{}, 16));
        }
        fn capability(self: *@This(), restored: ?[]const u8) product_task.history.Capability {
            self.fixture_restore = restored;
            return .{ .context = self, .enabled = true, .restore_fn = restoreFixture, .commit_fn = save, .confirmed_commit_fn = save, .resolve_commit_fn = resolve, .recover_fn = recover };
        }
        fn wake(_: ?*anyopaque) bool {
            return true;
        }
    };
    const HeldExecutor = struct {
        context: ?*anyopaque = null,
        cancel_fn: ?*const fn (*anyopaque) void = null,
        fn enqueue(context: *anyopaque, _: *anyopaque, job: *anyopaque, _: *const fn (*anyopaque) void, cancellation: *const fn (*anyopaque) void) error{ ExecutorShuttingDown, QueueFull }!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.context = job;
            self.cancel_fn = cancellation;
        }
        fn cancel(context: *anyopaque, _: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.cancel_fn.?(self.context.?);
            self.context = null;
            return true;
        }
    };
    const cases = [_]struct { result: Commit, resolved: Commit = .committed, stale: bool = false, shutdown: bool = false, hold_close: bool = false, close_failure: bool = false, cancel_binding: bool = false, reject_model: bool = false, cancel_candidate: bool = false, single_wake: bool = false, writer_waiter: bool = false }{
        .{ .result = .committed, .single_wake = true },
        .{ .result = .committed, .writer_waiter = true },
        .{ .result = .failed, .writer_waiter = true },
        .{ .result = .committed, .reject_model = true },
        .{ .result = .committed, .cancel_candidate = true },
        .{ .result = .committed, .cancel_binding = true },
        .{ .result = .committed, .stale = true, .hold_close = true },
        .{ .result = .committed, .stale = true, .hold_close = true, .close_failure = true },
        .{ .result = .failed },
        .{ .result = .outcome_unknown },
        .{ .result = .outcome_unknown, .resolved = .failed },
        .{ .result = .committed, .shutdown = true },
        .{ .result = .outcome_unknown, .shutdown = true },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    const storage = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(storage);
    const candidate_bytes = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(candidate_bytes);
    for (cases) |case| {
        fake_core.reset();
        var wake_loop: fixture.LifecycleWakeLoop = .{};
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = if (case.writer_waiter) 2 else 1, .event_ready_notifier = .{ .context = &wake_loop, .notify_fn = fixture.LifecycleWakeLoop.agentWake } });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var history = Harness{ .storage = storage, .candidate = candidate_bytes, .main_thread = std.Thread.getCurrentId(), .result = case.result, .resolved = case.resolved, .hold_close = case.hold_close };
        var checkpoint_store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
        defer checkpoint_store.deinit();
        var configuration = productControlConfiguration();
        configuration.change_notifier = .{ .context = &wake_loop, .wake = fixture.LifecycleWakeLoop.wake };
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = history.capability(null);
        configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
        const limits: product_control.Limits = .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = if (case.writer_waiter) 2 else 1 };
        var input = productControlTaskInput();
        input.workspace_root = home;
        input.trust = .explicitly_trusted;
        input.approval_mode = .manual;
        var task_id: u64 = undefined;
        var waiter_id: ?u64 = null;
        {
            var seed = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, configuration);
            defer seed.deinit();
            try installControlExecution(&seed);
            if (case.writer_waiter) waiter_id = try seed.createTask(input, try product_control.TestSupport.fixtureModelSelection(&seed));
            task_id = try seed.createTask(input, try product_control.TestSupport.fixtureModelSelection(&seed));
        }
        const old_frame = try std.testing.allocator.dupe(u8, storage[0..history.len]);
        defer std.testing.allocator.free(old_frame);
        configuration.task_persistence = history.capability(old_frame);
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, configuration);
        defer control.deinit();
        defer history.released.store(true, .release);
        defer {
            fake_core.lock();
            fake_core.session_destroy_probe = null;
            fake_core.unlock();
        }
        defer history.close_released.store(true, .release);
        try installControlExecutionGeneration(&control, 2);
        const restored_workspace = try control.openWorkspace(input);
        // This scenario owns a one-slot executor. Finish unrelated catalog
        // preparation before testing recovery's controlled history writer.
        try settleWorkspaceSkillQueries(&control, restored_workspace);
        const task = control.testTask(task_id).?;
        const original_execution_generation = task.durable.execution_generation;
        const main_commits = history.main_commits;
        fake_core.lock();
        fake_core.session_destroy_probe = .{ .context = &history, .observe_fn = Harness.observeClose };
        if (case.reject_model) fake_core.forced_set_model_status = wire.STATUS_CORE_ERROR;
        fake_core.unlock();
        if (case.reject_model or case.cancel_candidate) fake_core.failNextSessionDestroy();
        const attempt_id = if (case.close_failure) approval: {
            _ = try control.setApprovalMode(task_id, .auto_review, 1, 1);
            break :approval task.runtime.restore_job.?.attempt.attempt_id;
        } else try control.restoreTaskConversation(task_id, 1);
        const target_execution_generation = task.runtime.restore_job.?.attempt.target_execution_generation;
        try std.testing.expect(target_execution_generation > original_execution_generation);
        if (case.reject_model or case.cancel_candidate) {
            const restore = task.runtime.restore_job.?;
            var restore_ready = beginControlWait(&control);
            while (true) : (try restore_ready.next()) {
                if (restore.completionReady()) break;
            }
            try std.testing.expect(restore.completionReady());
            if (case.reject_model) {
                try std.testing.expectEqual(.restore_rejected, restore.outcome.candidate.rejection.?);
            } else {
                try std.testing.expect(restore.outcome.candidate.rejection == null);
                // Cancellation after worker completion still forbids publication.
                restore.requestCancellation();
            }
            try std.testing.expectEqual(.owned, restore.outcome.candidate.binding.state());
            // The restore worker returns its owner without attempting destroy.
            try std.testing.expectEqual(@as(usize, 0), history.close_calls.load(.acquire));
            var close_failed = beginControlWait(&control);
            while (true) : (try close_failed.next()) {
                control.syncLifecycle();
                if (task.runtime.close_failed) break;
            }
            try std.testing.expect(task.runtime.restore_job == null);
            try std.testing.expect(task.runtime.close_failed);
            try std.testing.expect(task.runtime.discarding_restore);
            try std.testing.expectEqual(.session_poisoned, task.runtime.liveConst().?.health);
            try std.testing.expectEqual(@as(usize, 0), task.runtime.executionConst().?.secret.len);
            try std.testing.expectEqual(.candidate_cleanup_failed, task.runtime.last_restore_failure.?);
            try std.testing.expectEqual(@as(u64, 1), task.durable.binding_epoch);
            try std.testing.expectEqual(original_execution_generation, task.durable.execution_generation);
            try std.testing.expect(!task.runtime.worker_leases.hasLive());
            try std.testing.expectError(error.TaskClosing, control.runTask(task_id, .{ .text = "rejected model cannot run" }));
            for (0..10) |_| control.syncLifecycle();
            try std.testing.expectEqual(@as(usize, 1), history.close_calls.load(.acquire));
            try std.testing.expectEqual(@as(usize, 0), history.main_closes.load(.acquire));
            try std.testing.expectEqual(@as(usize, 0), history.worker_commits);
            try std.testing.expectEqual(main_commits, history.main_commits);
            try std.testing.expect(try product_control.TestSupport.retryTaskSessionClose(&control, task_id));
            var detached = beginControlWait(&control);
            while (true) : (try detached.next()) {
                control.syncLifecycle();
                if (task.runtime.attachment == .detached and task.runtime.close_thread == null) break;
            }
            try std.testing.expectEqual(.detached, std.meta.activeTag(task.runtime.attachment));
            try std.testing.expectEqual(@as(usize, 2), history.close_calls.load(.acquire));
            fake_core.lock();
            const runs = fake_core.run_calls;
            const destroyed = fake_core.session_destroyed;
            fake_core.unlock();
            try std.testing.expectEqual(@as(usize, 0), runs);
            try std.testing.expectEqual(@as(usize, 2), destroyed); // seed plus rejected candidate
            continue;
        }
        if (case.cancel_binding) {
            const restore = task.runtime.restore_job.?;
            var restore_ready = beginControlWait(&control);
            while (true) : (try restore_ready.next()) {
                if (restore.completionReady()) break;
            }
            try std.testing.expect(restore.completionReady());
            try std.testing.expectEqual(.candidate, std.meta.activeTag(restore.outcome));
            var blocker = Blocker{};
            defer blocker.released.store(true, .release);
            try control.approval_executor.enqueue(.{ .identity = &blocker, .context = &blocker, .execute_fn = Blocker.execute, .cancel_fn = Blocker.cancel });
            try blocker.entered.wait();
            control.syncLifecycle();
            const writer = queued: {
                for (control.task_runtime.approval_jobs) |entry| if (entry) |slot| if (slot.recipient == .recovery and slot.recipient.recovery.attempt_id == attempt_id) break :queued slot.job;
                return error.TestUnexpectedResult;
            };
            try std.testing.expectEqual(.queued, writer.state.load(.acquire));
            try std.testing.expect(control.approval_executor.cancel(writer));
            try std.testing.expectEqual(.cancelled, writer.outcome.failure.reason);
            var closed = beginControlWait(&control);
            while (true) : (try closed.next()) {
                control.syncLifecycle();
                if (task.runtime.restore_job == null and task.runtime.close_thread == null and !task.runtime.hasClosingSession()) break;
            }
            try std.testing.expect(task.runtime.restore_job == null);
            try std.testing.expect(task.runtime.attachment == .detached);
            try std.testing.expect(!task.runtime.worker_leases.hasLive());
            try std.testing.expectEqual(.cancelled, task.runtime.last_restore_failure.?);
            try std.testing.expectEqual(.ready, control.history_writer.health);
            try std.testing.expectEqual(@as(u64, 1), task.durable.binding_epoch);
            try std.testing.expectEqual(original_execution_generation, task.durable.execution_generation);
            for (0..10) |_| control.syncLifecycle();
            try std.testing.expectEqual(@as(usize, 0), history.worker_commits);
            try std.testing.expectEqual(main_commits, history.main_commits);
            try std.testing.expectEqual(@as(usize, 0), history.main_closes.load(.acquire));
            try std.testing.expectEqual(@as(usize, 1), history.close_calls.load(.acquire));
            continue;
        }
        // The approval lane's writer entering the store wakes nobody.
        var writer_started = beginControlWait(&control);
        history.entered.alsoEnds(&writer_started);
        while (true) : (try writer_started.next()) {
            control.syncLifecycle();
            if (history.entered.isMarked()) break;
        }
        try std.testing.expect(history.entered.isMarked());
        const restore = task.runtime.restore_job orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(attempt_id, restore.attempt.attempt_id);
        try std.testing.expectEqual(.pending, restore.binding_commit);
        try std.testing.expectEqual(.candidate, std.meta.activeTag(restore.outcome));
        try std.testing.expect(task.runtime.attachment == .detached);
        try std.testing.expectEqual(@as(u64, 1), task.durable.binding_epoch);
        try std.testing.expectEqual(original_execution_generation, task.durable.execution_generation);
        try std.testing.expect(task.runtime.worker_leases.hasLive());
        try std.testing.expect(control.task_runtime.approvalHistoryBlocked());
        if (waiter_id) |id| {
            // The earlier Task waits on the later Task's shared writer. When
            // that writer finishes, its one wake must also release the waiter.
            _ = try control.restoreTaskConversation(id, 1);
            const waiter = control.testTask(id).?;
            var waiter_ready = beginControlWait(&control);
            while (true) : (try waiter_ready.next()) {
                if (waiter.runtime.restore_job.?.completionReady()) break;
            }
            for (0..2000) |_| {
                if (wake_loop.pending.load(.acquire) == 0) break;
                try wake_loop.drain(&control);
            } else return error.WakesDidNotSettle;
            try std.testing.expectEqual(.not_started, waiter.runtime.restore_job.?.binding_commit);
            history.released.store(true, .release);
            var writer_notified = wake_loop.beginWithoutPasses();
            while (true) : (try writer_notified.next()) {
                if (wake_loop.pending.load(.acquire) != 0) break;
            }
            try wake_loop.drain(&control);
            try std.testing.expect(task.runtime.restore_job == null);
            try std.testing.expect(!task.runtime.worker_leases.hasLive());
            if (waiter.runtime.restore_job) |waiting|
                try std.testing.expect(waiting.binding_commit != .not_started);
            var waiter_settled = wake_loop.begin();
            while (true) : (try waiter_settled.next()) {
                try wake_loop.drain(&control);
                if (waiter.runtime.restore_job == null and waiter.runtime.close_thread == null) break;
            }
            try std.testing.expect(!waiter.runtime.worker_leases.hasLive());
            try std.testing.expectEqual(.none, waiter.runtime.active_operation);
            try std.testing.expectEqual(@as(u64, if (case.result == .committed) 2 else 1), waiter.durable.binding_epoch);
            continue;
        }
        if (!case.shutdown) try control.renameTask(task_id, "changed during binding confirmation");
        if (case.stale) try installControlExecutionGeneration(&control, 3);
        try std.testing.expectEqual(main_commits, history.main_commits);
        if (case.close_failure) fake_core.failNextSessionDestroy();
        history.released.store(true, .release);
        if (case.single_wake) {
            const writer = pending: {
                for (control.task_runtime.approval_jobs) |entry| if (entry) |slot|
                    if (slot.recipient == .recovery and slot.recipient.recovery.attempt_id == attempt_id) break :pending slot.job;
                return error.TestUnexpectedResult;
            };
            var writer_ready = beginControlWait(&control);
            while (true) : (try writer_ready.next()) {
                if (writer.completionReady()) break;
            }
            try std.testing.expect(writer.completionReady());
            // Application consumes the writer's one completion wake. No
            // Renderer read or extra lifecycle poll may be needed to install.
            try control.drainAgentEvents();
            try std.testing.expect(task.runtime.restore_job == null);
            try std.testing.expect(task.runtime.hasAttachedSession());
            try std.testing.expectEqual(@as(u64, 2), task.durable.binding_epoch);
            try std.testing.expectEqual(.none, task.runtime.active_operation);
        }
        if (case.hold_close) {
            var close_started = beginControlWait(&control);
            history.close_entered.alsoEnds(&close_started);
            while (true) : (try close_started.next()) {
                control.syncLifecycle();
                if (history.close_entered.isMarked()) break;
            }
            try std.testing.expect(history.close_entered.isMarked());
            try std.testing.expectEqual(@as(usize, 0), history.main_closes.load(.acquire));
            try std.testing.expect(task.runtime.close_thread != null);
            try std.testing.expect(task.runtime.hasClosingSession());
            try std.testing.expect(task.runtime.discarding_restore);
            try std.testing.expectEqual(@as(usize, 0), task.runtime.live().?.execution.secret.len);
            try std.testing.expect(task.runtime.restore_job == null);
            try std.testing.expect(!task.runtime.worker_leases.hasLive());
            try std.testing.expectEqual(@as(u64, 2), task.durable.binding_epoch);
            try std.testing.expectError(error.TaskClosing, control.runTask(task_id, .{ .text = "a rejected candidate cannot run" }));
            history.close_released.store(true, .release);
        }
        if (case.shutdown) {
            const history_job = pending: {
                for (control.task_runtime.approval_jobs) |entry| if (entry) |slot|
                    if (slot.recipient == .recovery and slot.recipient.recovery.attempt_id == attempt_id) break :pending slot.job;
                return error.TestUnexpectedResult;
            };
            var history_ready = beginControlWait(&control);
            while (true) : (try history_ready.next()) {
                if (history_job.completionReady()) break;
            }
            try std.testing.expect(history_job.completionReady());
            // Skip normal publication; shutdown must consume a completed writer.
            control.shutdownExecutor();
            var close_joined = beginControlWait(&control);
            while (true) : (try close_joined.next()) {
                control.syncLifecycle();
                if (task.runtime.close_thread == null) break;
            }
            try std.testing.expect(task.runtime.restore_job == null);
            try std.testing.expect(!task.runtime.worker_leases.hasLive());
            try std.testing.expect(task.runtime.attachment == .detached);
            try std.testing.expectEqual(@as(u64, if (case.result == .committed) 2 else 1), task.durable.binding_epoch);
            if (case.result == .outcome_unknown) {
                try std.testing.expectEqual(.outcome_unknown, control.history_writer.health);
                try std.testing.expectEqual(main_commits, history.main_commits);
                try std.testing.expectEqual(@as(usize, 1), history.worker_commits);
                try std.testing.expectEqual(@as(usize, 0), history.resolutions);
            }
            continue;
        }
        if (case.result == .outcome_unknown) {
            var commit_unknown = beginControlWait(&control);
            while (true) : (try commit_unknown.next()) {
                control.syncLifecycle();
                if (restore.binding_commit == .outcome_unknown) break;
            }
            try std.testing.expectEqual(.outcome_unknown, restore.binding_commit);
            const retained = restore.unknown_history orelse return error.TestUnexpectedResult;
            // The writer reads the binding back once by itself. The readback
            // stays unknown, the candidate stays, and the next readback waits
            // for the writer's timer or the user.
            var first_resolution = beginControlWait(&control);
            while (true) : (try first_resolution.next()) {
                control.syncLifecycle();
                if (history.resolutions == 1 and !control.task_runtime.approvalHistoryWorkerActive()) break;
            }
            for (0..10) |_| control.syncLifecycle();
            try std.testing.expectEqual(@as(usize, 1), history.worker_commits);
            try std.testing.expectEqual(@as(usize, 1), history.resolutions);
            try std.testing.expectEqualSlices(u8, &retained, &restore.unknown_history.?);
            try std.testing.expectEqual(.outcome_unknown, restore.binding_commit);
            var held = HeldExecutor{};
            const copy = retained;
            try control.task_runtime.queueRecoveryHistory(task_id, .{ .resolution = copy }, history.capability(null), .{ .context = &held, .enqueue_fn = HeldExecutor.enqueue, .cancel_fn = HeldExecutor.cancel }, .{ .notify_fn = Harness.wake });
            try std.testing.expect(HeldExecutor.cancel(&held, held.context.?));
            control.syncLifecycle();
            try std.testing.expectEqualSlices(u8, &retained, &restore.unknown_history.?);
            try std.testing.expectEqual(.outcome_unknown, restore.binding_commit);
            // The user's "recover history" reads back at once; this readback
            // decides.
            try std.testing.expectEqual(.outcome_unknown, control.recoverTaskHistory(control.currentRevision()));
            var second_resolution = beginControlWait(&control);
            while (true) : (try second_resolution.next()) {
                control.syncLifecycle();
                if (history.resolutions == 2 and !control.task_runtime.approvalHistoryWorkerActive()) break;
            }
            try std.testing.expectEqual(@as(usize, 2), history.resolutions);
        }
        var settled = beginControlWait(&control);
        while (true) : (try settled.next()) {
            control.syncLifecycle();
            if (task.runtime.restore_job == null and task.runtime.close_thread == null and (!task.runtime.hasClosingSession() or task.runtime.close_failed) and !control.task_runtime.approvalHistoryBlocked()) break;
        }
        try std.testing.expect(task.runtime.restore_job == null);
        try std.testing.expect(!task.runtime.worker_leases.hasLive());
        const committed = case.result == .committed or (case.result == .outcome_unknown and case.resolved == .committed);
        try std.testing.expectEqual(@as(u64, if (committed) 2 else 1), task.durable.binding_epoch);
        try std.testing.expectEqual(if (committed) target_execution_generation else original_execution_generation, task.durable.execution_generation);
        if (case.close_failure) {
            try std.testing.expect(task.runtime.close_failed);
            try std.testing.expect(task.runtime.discarding_restore);
            try std.testing.expectEqual(.session_poisoned, task.runtime.liveConst().?.health);
            try std.testing.expectEqual(@as(usize, 0), task.runtime.executionConst().?.secret.len);
            try std.testing.expectEqual(.candidate_cleanup_failed, task.runtime.last_restore_failure.?);
            try std.testing.expect(task.approval_change == null);
            try std.testing.expectEqual(.failed, task.approval_result.?.outcome);
            try std.testing.expectEqual(.recovery_failed, task.approval_result.?.reason.?);
            try std.testing.expectEqual(.manual, try control.taskApprovalMode(task_id));
            try std.testing.expectEqual(@as(u64, 1), task.durable.approval_revision);
            try std.testing.expectError(error.TaskClosing, control.runTask(task_id, .{ .text = "a close failure cannot install a rejected candidate" }));
        } else try std.testing.expectEqual(committed and !case.stale, task.runtime.hasAttachedSession());
        try std.testing.expectEqual(@as(usize, 0), history.main_closes.load(.acquire));
        if (!committed) try std.testing.expectEqual(.binding_persistence_failed, task.runtime.last_restore_failure.?);
        try std.testing.expectEqual(main_commits, history.main_commits);
        try std.testing.expectEqual(@as(usize, 0), history.recoveries);
        for (0..10) |_| control.syncLifecycle();
        if (case.close_failure) try std.testing.expectEqual(@as(usize, 1), history.close_calls.load(.acquire));
        const commits_after = history.worker_commits;
        try std.testing.expectEqual(@as(usize, if (case.result == .failed) 1 else 2), commits_after);
        fake_core.lock();
        const created = fake_core.session_created;
        const runs = fake_core.run_calls;
        fake_core.unlock();
        try std.testing.expectEqual(@as(usize, 2), created);
        try std.testing.expectEqual(@as(usize, 0), runs);
        // Read canonical facts through the normal startup codec, not string
        // matching. A stale Session must not roll back its confirmed binding.
        configuration.task_persistence = history.capability(storage[0..history.len]);
        var restarted = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, configuration);
        defer restarted.deinit();
        const durable = restarted.testTask(task_id).?;
        try std.testing.expectEqual(task.durable.binding_epoch, durable.durable.binding_epoch);
        try std.testing.expectEqual(task.durable.execution_generation, durable.durable.execution_generation);
        if (case.result != .failed) try std.testing.expectEqualStrings("changed during binding confirmation", durable.durable.title);
        if (case.close_failure) {
            // The ordinary Host close action can retry; polling cannot.
            try std.testing.expect(try product_control.TestSupport.retryTaskSessionClose(&control, task_id));
            var closed = beginControlWait(&control);
            while (true) : (try closed.next()) {
                control.syncLifecycle();
                if (!task.runtime.hasClosingSession() and task.runtime.close_thread == null) break;
            }
            try std.testing.expect(task.runtime.attachment == .detached);
            try std.testing.expect(!task.runtime.discarding_restore);
            try std.testing.expectEqual(@as(usize, 2), history.close_calls.load(.acquire));
            try std.testing.expectEqual(@as(usize, 0), history.main_closes.load(.acquire));
        }
    }
}

test "approval delegation can change while the only Run worker waits for permission" {
    for ([_]bool{ false, true }) |completed_before_manual| {
        fake_core.reset();
        fake_core.setNextPlan(.ui_wait);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        const bytes = try std.testing.allocator.alloc(u8, 1024 * 1024);
        defer std.testing.allocator.free(bytes);
        var history = TaskPersistenceProbe{ .storage = bytes };
        var transport = ReviewerTransport{ .hold_cancel_cleanup = true };
        var configuration = productControlConfiguration();
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = history.capability();
        configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1 }, configuration);
        defer control.deinit();
        defer transport.released.store(true, .release);
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.workspace_root = home;
        input.trust = .explicitly_trusted;
        input.approval_mode = .manual;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        const task = control.testTask(task_id).?;
        const route = task.runtime.routeId();
        const run_id = try runPreparedTask(&control, task_id, .{ .text = "review this pending operation explicitly" });
        try waitControlSnapshot(&control, "\"currentRunPhase\":\"waiting_ui\"");
        const request_id = task.runtime.pending_ui_request_id;
        try std.testing.expect(request_id != 0);
        try std.testing.expectEqual(@as(u64, 2), try control.setApprovalMode(task_id, .auto_review, 1, 1));
        var changed = beginControlWait(&control);
        while (true) : (try changed.next()) {
            control.syncLifecycle();
            if (task.approval_change == null) break;
        }
        try std.testing.expect(task.approval_change == null);
        try std.testing.expectEqual(.auto_review, try control.taskApprovalMode(task_id));
        try transport.awaitEntered(&control);
        const old_review = task.runtime.permission_review.identity.?;
        if (completed_before_manual) {
            transport.released.store(true, .release);
            try waitReviewerJobDone(&control);
            try std.testing.expect(transport.exited.load(.acquire));
        }
        // Switching back must invalidate the result immediately. A transport
        // deliberately holding cancellation cleanup cannot make this call join.
        try std.testing.expectEqual(@as(u64, 3), try control.setApprovalMode(task_id, .manual, 1, 2));
        try std.testing.expect(!task.runtime.permission_review.matches(old_review));
        try std.testing.expectEqual(.needs_user, task.permissionReviewPhase());
        try std.testing.expectEqual(completed_before_manual, transport.exited.load(.acquire));
        var changed_again = beginControlWait(&control);
        while (true) : (try changed_again.next()) {
            control.syncLifecycle();
            if (task.approval_change == null) break;
        }
        try std.testing.expect(task.approval_change == null);
        try std.testing.expectEqual(.manual, try control.taskApprovalMode(task_id));
        try std.testing.expectEqual(route, task.runtime.routeId());
        try std.testing.expectEqual(run_id, task.runtime.active_operation.run);
        try std.testing.expectEqual(request_id, task.runtime.pending_ui_request_id);
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        transport.released.store(true, .release);
        if (!completed_before_manual) try waitReviewerJobDone(&control);
        control.syncLifecycle();
        try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
        try std.testing.expectEqual(request_id, task.runtime.pending_ui_request_id);
        try std.testing.expectEqual(@as(usize, 1), transport.calls.load(.acquire));
        try control.respondUi(task_id, run_id, request_id, .{ .permission = .deny_once });
        try std.testing.expectEqual(.user, task.durable.ui_history[0].?.answered_by.?);
        fake_core.lock();
        const creates = fake_core.session_created;
        const mutations = fake_core.permission_mode_updates;
        fake_core.unlock();
        try std.testing.expectEqual(@as(usize, 1), creates);
        try std.testing.expectEqual(@as(usize, 0), mutations);
    }
}
test "approval metadata outcomes retain both checkpoints until canonical readback decides" {
    const Commit = product_task.history.Commit;
    const Harness = struct {
        fixture_restore: ?[]const u8 = null,
        storage: []u8,
        candidate: []u8,
        main_thread: std.Thread.Id,
        result: Commit,
        candidate_is_canonical: bool,
        fault_baseline: bool,
        injected: bool = false,
        len: usize = 0,
        candidate_len: usize = 0,
        main_writes: usize = 0,
        mode_writes: usize = 0,
        resolutions: usize = 0,
        recoveries: usize = 0,

        fn commit(context: ?*anyopaque, input: *product_task.history.Candidate) Commit {
            input.token = @splat(23);
            const bytes = product_task.history.encodeAlloc(std.testing.allocator, input.value, input.preserved, product_control.persistenceLimits(.{}, 16)) catch return .failed;
            defer std.testing.allocator.free(bytes);
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (std.Thread.getCurrentId() == self.main_thread) self.main_writes += 1;
            var parsed = product_task.history.decode(std.testing.allocator, bytes, .{
                .max_workspaces = 1,
                .max_tasks = 1,
                .max_runs_per_task = 8,
                .max_compacts_per_task = 8,
                .max_commentary_segments_per_run = 64,
                .max_file_refs_per_tool = 8,
                .max_ui_history_per_task = 8,
                .max_workspace_bytes = 4096,
                .max_task_title_bytes = 512,
                .max_user_message_bytes = 4096,
                .max_assistant_message_bytes = 4096,
                .max_tool_field_bytes = 4096,
                .max_file_ref_field_bytes = 4096,
                .max_execution_model_bytes = 512,
                .max_terminal_diagnostic_bytes = 512,
            }) catch return .failed;
            defer parsed.deinit();
            const tasks = parsed.value.tasks;
            const full = tasks.len != 0 and std.mem.eql(u8, tasks[0].permission_profile, "full_access");
            const baseline = self.fault_baseline and tasks.len != 0 and tasks[0].checkpoint != null;
            if (full or baseline) {
                self.mode_writes += 1;
                if (bytes.len > self.candidate.len) return .failed;
                @memcpy(self.candidate[0..bytes.len], bytes);
                self.candidate_len = bytes.len;
                if (self.result != .committed and !self.injected) {
                    self.injected = true;
                    if (self.candidate_is_canonical) {
                        if (bytes.len > self.storage.len) return .failed;
                        @memcpy(self.storage[0..bytes.len], bytes);
                        self.len = bytes.len;
                    }
                    return self.result;
                }
            }
            if (bytes.len > self.storage.len) return .failed;
            @memcpy(self.storage[0..bytes.len], bytes);
            self.len = bytes.len;
            return .committed;
        }

        fn resolve(context: ?*anyopaque, token: product_task.history.CommitToken) Commit {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            std.debug.assert(std.Thread.getCurrentId() != self.main_thread);
            std.debug.assert(std.mem.eql(u8, &token, &(@as(product_task.history.CommitToken, @splat(23)))));
            const expected = self.candidate[0..self.candidate_len];
            self.resolutions += 1;
            if (self.resolutions == 1) return .outcome_unknown;
            return if (std.mem.eql(u8, self.storage[0..self.len], expected)) .committed else .failed;
        }

        fn recover(context: ?*anyopaque, _: *product_task.history.Candidate) Commit {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.recoveries += 1;
            return .failed;
        }

        fn restoreFixture(context: ?*anyopaque) anyerror!?product_task.history.RecoveredState {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            const bytes = self.fixture_restore orelse return null;
            return try product_task.history.decodeRecovering(std.testing.allocator, bytes, product_control.persistenceLimits(.{}, 16));
        }
        fn capability(self: *@This(), restored: ?[]const u8) product_task.history.Capability {
            self.fixture_restore = restored;
            return .{ .context = self, .enabled = true, .restore_fn = restoreFixture, .commit_fn = commit, .confirmed_commit_fn = commit, .resolve_commit_fn = resolve, .recover_fn = recover };
        }
    };
    const Case = struct { result: Commit, candidate_is_canonical: bool, fault_baseline: bool = false };
    for ([_]Case{
        .{ .result = .failed, .candidate_is_canonical = false },
        .{ .result = .outcome_unknown, .candidate_is_canonical = false },
        .{ .result = .outcome_unknown, .candidate_is_canonical = true },
        .{ .result = .failed, .candidate_is_canonical = false, .fault_baseline = true },
        .{ .result = .outcome_unknown, .candidate_is_canonical = false, .fault_baseline = true },
        .{ .result = .outcome_unknown, .candidate_is_canonical = true, .fault_baseline = true },
    }) |case| {
        fake_core.reset();
        fake_core.setCheckpointGeneration(1);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
        defer store.deinit();
        const storage = try std.testing.allocator.alloc(u8, 1024 * 1024);
        defer std.testing.allocator.free(storage);
        const candidate = try std.testing.allocator.alloc(u8, 1024 * 1024);
        defer std.testing.allocator.free(candidate);
        var history = Harness{ .storage = storage, .candidate = candidate, .main_thread = std.Thread.getCurrentId(), .result = case.result, .candidate_is_canonical = case.candidate_is_canonical, .fault_baseline = case.fault_baseline };
        var configuration = productControlConfiguration();
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = history.capability(null);
        configuration.checkpoint_store = .{ .file_store = &store };
        const limits: product_control.Limits = .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1 };
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.workspace_root = home;
        input.trust = .explicitly_trusted;
        input.approval_mode = .manual;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        const task = control.testTask(task_id).?;
        const route = task.runtime.routeId();
        const main_writes = history.main_writes;
        _ = try control.setApprovalMode(task_id, .full_access, 1, 1);
        try std.testing.expectEqual(.baseline_export, task.approval_change.?.phase);
        const baseline_job = pending: {
            for (control.task_runtime.approval_jobs) |entry| if (entry) |slot| if (slot.recipient.taskId() == task_id) break :pending slot.job;
            return error.TestUnexpectedResult;
        };
        var baseline_ready = beginControlWait(&control);
        while (true) : (try baseline_ready.next()) {
            if (baseline_job.completionReady()) break;
        }
        try std.testing.expect(baseline_job.completionReady());
        try std.testing.expect(baseline_job.outcome == .checkpoint);
        const baseline = baseline_job.outcome.checkpoint.blob;
        // The fake exporter uses explicit fixture payload/generation and its
        // restore derives the logical ID from the creation counter. Configure
        // these before the next job starts; official Core reads them from blob.
        fake_core.lock();
        fake_core.checkpoint_payload = "mode-candidate-checkpoint";
        if (!case.candidate_is_canonical) fake_core.session_created = 0;
        fake_core.unlock();
        if (case.fault_baseline) {
            var decided = beginControlWait(&control);
            while (true) : (try decided.next()) {
                control.syncLifecycle();
                if (task.approval_change == null or task.approval_change.?.phase == .outcome_unknown) break;
            }
            // Core cannot change until canonical metadata confirms the old
            // recovery point. Unknown readback is an explicit, read-only step.
            try std.testing.expectEqual(.manual, try control.taskApprovalMode(task_id));
            try std.testing.expectEqual(@as(u64, 1), task.durable.approval_revision);
            try std.testing.expect(task.durable.checkpoint == null);
            try std.testing.expectEqual(route, task.runtime.routeId());
            fake_core.lock();
            const premature_updates = fake_core.permission_mode_updates;
            const premature_restores = fake_core.checkpoint_restores;
            fake_core.unlock();
            try std.testing.expectEqual(@as(usize, 0), premature_updates);
            try std.testing.expectEqual(@as(usize, 0), premature_restores);
            if (case.result == .outcome_unknown) {
                try std.testing.expectEqual(.outcome_unknown, task.approval_change.?.phase);
                const retained = task.approval_change.?.unknown_history.?.token;
                var cancelled: std.atomic.Value(bool) = .init(false);
                var source = try store.openVerified(baseline, &cancelled);
                source.deinit();
                try std.testing.expectError(error.TaskBusy, control.runTask(task_id, .{ .text = "unconfirmed baseline cannot execute" }));
                // The writer reads the baseline back once by itself. It stays
                // unknown, and the next readback waits for the writer's timer
                // or the user.
                var resolved = beginControlWait(&control);
                while (true) : (try resolved.next()) {
                    control.syncLifecycle();
                    if (history.resolutions == 1 and !control.task_runtime.approvalJobFor(task_id)) break;
                }
                for (0..10) |_| control.syncLifecycle();
                try std.testing.expectEqual(@as(usize, 1), history.mode_writes);
                try std.testing.expectEqual(@as(usize, 1), history.resolutions);
                try std.testing.expectEqualSlices(u8, &retained, &task.approval_change.?.unknown_history.?.token);
                try std.testing.expectEqual(.outcome_unknown, task.approval_change.?.phase);
                fake_core.lock();
                const still_no_updates = fake_core.permission_mode_updates;
                fake_core.unlock();
                try std.testing.expectEqual(@as(usize, 0), still_no_updates);
                try std.testing.expectEqual(.outcome_unknown, control.recoverTaskHistory(control.currentRevision()));
                var changed = beginControlWait(&control);
                while (true) : (try changed.next()) {
                    control.syncLifecycle();
                    if (task.approval_change == null) break;
                }
                try std.testing.expectEqual(@as(usize, 2), history.resolutions);
            }
            try std.testing.expect(task.approval_change == null);
            try std.testing.expectEqual(@as(@TypeOf(task.approval_result.?.outcome), if (case.candidate_is_canonical) .completed else .failed), task.approval_result.?.outcome);
            if (!case.candidate_is_canonical) try std.testing.expectEqual(.persistence_failed, task.approval_result.?.reason.?);
            try std.testing.expectEqual(@as(product_control.ApprovalMode, if (case.candidate_is_canonical) .full_access else .manual), try control.taskApprovalMode(task_id));
            try std.testing.expectEqual(@as(u64, if (case.candidate_is_canonical) 2 else 1), task.durable.approval_revision);
            try std.testing.expectEqual(@as(u64, if (!case.fault_baseline and !case.candidate_is_canonical) 2 else 1), task.durable.binding_epoch);
            try std.testing.expectEqual(route, task.runtime.routeId());
            try std.testing.expect(!task.runtime.worker_leases.hasLive());
            try std.testing.expectEqual(@as(usize, if (case.candidate_is_canonical) 2 else 1), history.mode_writes);
            try std.testing.expectEqual(@as(usize, 0), history.recoveries);
            try std.testing.expectEqual(main_writes, history.main_writes);
            var cleaned = beginControlWait(&control);
            while (true) : (try cleaned.next()) {
                control.syncLifecycle();
                if (!control.task_runtime.approval_cleanup_leases.hasLive()) break;
            }
            try std.testing.expect(!control.task_runtime.approval_cleanup_leases.hasLive());
            if (!case.candidate_is_canonical) {
                var cancelled: std.atomic.Value(bool) = .init(false);
                try std.testing.expectError(error.BlobMissing, store.openVerified(baseline, &cancelled));
                try std.testing.expect(task.durable.checkpoint == null);
            } else try std.testing.expectEqual(@as(u64, 2), task.durable.checkpoint.?.anchor.terminal.approval);
            for (0..10) |_| control.syncLifecycle();
            fake_core.lock();
            const updates = fake_core.permission_mode_updates;
            const restores = fake_core.checkpoint_restores;
            const runs = fake_core.run_calls;
            fake_core.unlock();
            try std.testing.expectEqual(@as(usize, if (case.candidate_is_canonical) 1 else 0), updates);
            try std.testing.expectEqual(@as(usize, 0), restores);
            try std.testing.expectEqual(@as(usize, 0), runs);
            continue;
        }
        var decided = beginControlWait(&control);
        while (true) : (try decided.next()) {
            control.syncLifecycle();
            if (task.approval_change == null or task.approval_change.?.phase == .outcome_unknown) break;
        }
        if (case.result == .outcome_unknown) {
            try std.testing.expect(task.approval_change != null);
            try std.testing.expectEqual(.outcome_unknown, task.approval_change.?.phase);
            const retained = task.approval_change.?.unknown_history.?.token;
            const pending_blob = task.approval_change.?.candidate.?.blob;
            try std.testing.expect(!std.meta.eql(baseline, pending_blob));
            try std.testing.expectEqual(.manual, try control.taskApprovalMode(task_id));
            try std.testing.expectEqual(@as(u64, 1), task.durable.approval_revision);
            try std.testing.expectEqual(baseline, task.durable.checkpoint.?.blob);
            var cancelled: std.atomic.Value(bool) = .init(false);
            var old_source = try store.openVerified(baseline, &cancelled);
            old_source.deinit();
            var new_source = try store.openVerified(pending_blob, &cancelled);
            new_source.deinit();
            try std.testing.expectError(error.TaskBusy, control.runTask(task_id, .{ .text = "unknown mode cannot execute" }));
            const writes = history.mode_writes;
            // The writer reads the mode back once by itself; it stays unknown.
            var resolved = beginControlWait(&control);
            while (true) : (try resolved.next()) {
                control.syncLifecycle();
                if (history.resolutions == 1 and !control.task_runtime.approvalJobFor(task_id)) break;
            }
            for (0..10) |_| control.syncLifecycle();
            try std.testing.expectEqual(writes, history.mode_writes);
            try std.testing.expectEqual(@as(usize, 1), history.resolutions);
            try std.testing.expectEqualSlices(u8, &retained, &task.approval_change.?.unknown_history.?.token);
            fake_core.lock();
            const premature_restores = fake_core.checkpoint_restores;
            fake_core.unlock();
            try std.testing.expectEqual(@as(usize, 0), premature_restores);
            {
                var access = try task.runtime.acquireAccess();
                defer access.deinit();
                const actual = try access.updatePermissionMode(.full_access, .full_access);
                try std.testing.expect(!actual.changed);
                try std.testing.expectEqual(@as(u64, 2), actual.policy_generation);
            }
            // Restart reads canonical disk facts while the old process still
            // keeps both recovery points. It must not invent the old memory mode.
            {
                // Observe a frozen canonical snapshot through an independent
                // store. A second Host writer cannot share the live unknown
                // transaction's capability or alter its retained witness.
                const restart_storage = try std.testing.allocator.alloc(u8, 1024 * 1024);
                defer std.testing.allocator.free(restart_storage);
                var restart_history = TaskPersistenceProbe{ .storage = restart_storage };
                var restarted_configuration = configuration;
                restarted_configuration.task_persistence = restart_history.capabilityRestored(storage[0..history.len]);
                var restarted = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), limits, restarted_configuration);
                defer restarted.deinit();
                try std.testing.expectEqual(@as(product_control.ApprovalMode, if (case.candidate_is_canonical) .full_access else .manual), try restarted.taskApprovalMode(task_id));
                const saved = restarted.testTask(task_id).?;
                try std.testing.expectEqual(@as(u64, if (case.candidate_is_canonical) 2 else 1), saved.durable.approval_revision);
                try std.testing.expect(!saved.runtime.hasAttachedSession());
            }
            try std.testing.expectEqualSlices(u8, &retained, &task.approval_change.?.unknown_history.?.token);
            try std.testing.expectEqual(.outcome_unknown, task.approval_change.?.phase);
            try std.testing.expectEqual(writes, history.mode_writes);
            // The user's "recover history" reads back at once; it decides.
            try std.testing.expectEqual(.outcome_unknown, control.recoverTaskHistory(control.currentRevision()));
            var changed = beginControlWait(&control);
            while (true) : (try changed.next()) {
                control.syncLifecycle();
                if (task.approval_change == null) break;
            }
            try std.testing.expectEqual(@as(usize, 2), history.resolutions);
        }
        try std.testing.expect(task.approval_change == null);
        try std.testing.expectEqual(@as(@TypeOf(task.approval_result.?.outcome), if (case.candidate_is_canonical) .completed else .failed), task.approval_result.?.outcome);
        try std.testing.expectEqual(@as(product_control.ApprovalMode, if (case.candidate_is_canonical) .full_access else .manual), try control.taskApprovalMode(task_id));
        try std.testing.expectEqual(@as(u64, if (case.candidate_is_canonical) 2 else 1), task.durable.approval_revision);
        try std.testing.expectEqual(@as(u64, if (!case.fault_baseline and !case.candidate_is_canonical) 2 else 1), task.durable.binding_epoch);
        try std.testing.expect(task.runtime.hasAttachedSession());
        try std.testing.expectEqual(case.candidate_is_canonical, route == task.runtime.routeId());
        try std.testing.expect(!task.runtime.worker_leases.hasLive());
        try std.testing.expectEqual(@as(usize, 1), history.mode_writes);
        try std.testing.expectEqual(@as(usize, 0), history.recoveries);
        try std.testing.expectEqual(main_writes, history.main_writes);
        var cleaned = beginControlWait(&control);
        while (true) : (try cleaned.next()) {
            control.syncLifecycle();
            if (!control.task_runtime.approval_cleanup_leases.hasLive()) break;
        }
        try std.testing.expect(!control.task_runtime.approval_cleanup_leases.hasLive());
        if (!case.candidate_is_canonical) {
            // A definitively rejected candidate has no canonical reference.
            // Its immutable file needs the same retirement owner as an old
            // checkpoint after a successful mode commit.
            var rejected = try product_task.history.decode(std.testing.allocator, candidate[0..history.candidate_len], .{
                .max_workspaces = 1,
                .max_tasks = 1,
                .max_runs_per_task = 8,
                .max_compacts_per_task = 8,
                .max_commentary_segments_per_run = 64,
                .max_file_refs_per_tool = 8,
                .max_ui_history_per_task = 8,
                .max_workspace_bytes = 4096,
                .max_task_title_bytes = 512,
                .max_user_message_bytes = 4096,
                .max_assistant_message_bytes = 4096,
                .max_tool_field_bytes = 4096,
                .max_file_ref_field_bytes = 4096,
                .max_execution_model_bytes = 512,
                .max_terminal_diagnostic_bytes = 512,
            });
            defer rejected.deinit();
            const blob = rejected.value.tasks[0].checkpoint.?.blob;
            var digest: [32]u8 = undefined;
            _ = try std.fmt.hexToBytes(&digest, blob.digest);
            const identity: product_task.checkpoint_store.Identity = .{ .task_id = task_id, .generation = blob.generation, .digest = digest, .byte_size = blob.byte_size };
            var cancelled: std.atomic.Value(bool) = .init(false);
            try std.testing.expectError(error.BlobMissing, store.openVerified(identity, &cancelled));
            var old_source = try store.openVerified(baseline, &cancelled);
            old_source.deinit();
        }
        fake_core.lock();
        const restores = fake_core.checkpoint_restores;
        const runs = fake_core.run_calls;
        const updates = fake_core.permission_mode_updates;
        fake_core.unlock();
        try std.testing.expectEqual(@as(usize, if (case.candidate_is_canonical) 0 else 1), restores);
        try std.testing.expectEqual(@as(usize, 0), runs);
        // Only the original mutation and the unknown-state no-op observation:
        // rollback must restore the old baseline, never reverse-mutate grants.
        try std.testing.expectEqual(@as(usize, if (case.result == .outcome_unknown) 2 else 1), updates);
        var access = try task.runtime.acquireAccess();
        defer access.deinit();
        const mode: lifecycle.PermissionMode = if (case.candidate_is_canonical) .full_access else .accept_edits;
        const actual = try access.updatePermissionMode(mode, mode);
        try std.testing.expect(!actual.changed);
        try std.testing.expectEqual(@as(u64, if (case.candidate_is_canonical) 2 else 1), actual.policy_generation);
    }
}

fn settleInputScenario(scenario: *ReviewScenario) !void {
    var wait = beginControlWait(&scenario.control);
    while (true) : (try wait.next()) {
        try scenario.control.drainAgentEvents();
        const task = scenario.control.testTask(scenario.task_id).?;
        // Retiring the source worker can precede event/checkpoint finalization.
        // A continuation or accepted waiting message is still work while idle.
        if (!task.runtime.worker_leases.hasLive() and task.runtime.active_operation == .none and
            !scenario.control.task_runtime.hasInputContinuation(scenario.task_id) and
            scenario.control.task_runtime.inputAction(scenario.task_id) == .none) return;
    }
}

fn findSubmission(task: *task_state.Task, operation_id: []const u8) ?*task_state.InputSubmission {
    for (task.input_submissions.items) |*record| {
        if (std.mem.eql(u8, record.submission.operationId(), operation_id)) return record;
    }
    return null;
}

fn expectFakeConversation(index: usize, message_count: usize) !void {
    const session = &fake_core.sessions[index];
    session.lock();
    defer session.unlock();
    try std.testing.expectEqual(message_count, session.message_count);
}

test "a refused edit logs the recorded rewind position without the edited text" {
    var records: product_control.TestSupport.RunLog = .{ .only = .@"task.rewind_position_rejected" };
    var config = productControlConfiguration();
    config.log_sink = records.sink();
    const scenario = try ReviewScenario.initConfigured(config, 2, .controlled, true);
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    const task = scenario.control.testTask(scenario.task_id).?;
    const run_id = task.runtime.active_run_id;
    fake_core.releaseControlled();
    try settleInputScenario(scenario);

    fake_core.forceNextRewindStatus(wire.STATUS_NOT_USER_MESSAGE);
    const result = try scenario.control.editTaskInput("edit-refused", scenario.task_id, run_id, .{ .text = "private-log-sentinel" });
    try std.testing.expectEqual(.accepted, result.outcome);
    try std.testing.expectEqual(.rewind_position_rejected, findSubmission(task, "edit-refused").?.reason.?);
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"task.rewind_position_rejected", .@"error", .{ .task_id = scenario.task_id, .position = 1, .refusal = "not_user_message", .source = "core", .origin = "internal", .message_count = 2, .compact_boundary = 0 });
}

test "an edited message rewinds the Conversation and reruns in its place" {
    const scenario = try ReviewScenario.initForInput(.controlled);
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    fake_core.rearmControlled();
    fake_core.setNextPlan(.controlled);
    _ = try runPreparedTask(&scenario.control, scenario.task_id, .{ .text = "second turn" });
    try waitControlSnapshot(&scenario.control, "\"inputReady\":true");
    fake_core.releaseControlled();
    try settleInputScenario(scenario);

    const task = scenario.control.testTask(scenario.task_id).?;
    const first = task.durable.runs[0].?.id;
    // Two plain turns: each one took a user position and left a reply after
    // it. The positions were read from describe at submission, never counted
    // from these records.
    try std.testing.expectEqual(@as(?u64, 1), task.durable.runs[0].?.conversation_position);
    try std.testing.expectEqual(@as(?u64, 3), task.durable.runs[1].?.conversation_position);
    try expectFakeConversation(0, 4);

    // One more ordinary turn, which the Task starts at once because it is
    // idle. The edit below has to take this one out of the Conversation too.
    const third = try scenario.control.sendInput("third-turn", scenario.task_id, .{ .text = "third turn" });
    try std.testing.expectEqual(.accepted, third.outcome);
    try settleInputScenario(scenario);
    try expectFakeConversation(0, 6);

    const accepted = try scenario.control.editTaskInput(
        "edit-first-turn",
        scenario.task_id,
        first,
        .{ .text = "edited first turn" },
    );
    try std.testing.expectEqual(.accepted, accepted.outcome);
    try settleInputScenario(scenario);

    // The rerun took the edited turn's own position, and all three later
    // turns left the Conversation while staying in Product history.
    const rerun = for (task.durable.runs) |entry| {
        const run = entry orelse continue;
        if (run.id != first and run.superseded_by_run_id == null) break run.id;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u64, 1), task_state.findRun(task.durable.runs, rerun).?.conversation_position);
    try std.testing.expectEqual(@as(u64, 1), fake_core.rewind_calls);
    // The rerun is the only turn the Renderer still sees. The three it
    // replaced are projected nowhere, which is how the edited message takes
    // their place with nothing standing in for them.
    var projected: u32 = 0;
    for (task.durable.runs) |entry| if (entry) |run| {
        if (run.id == rerun) {
            try std.testing.expect(task_policy.runProjected(task, &run));
            projected += 1;
            continue;
        }
        try std.testing.expect(task_policy.runSuperseded(task, &run));
        try std.testing.expect(!task_policy.runProjected(task, &run));
    };
    try std.testing.expectEqual(@as(u32, 1), projected);

    // Rendered the way the Renderer receives it: the replaced turns are in no
    // projection at all -- not the page, not the manifest that keeps a file
    // change panel open -- so the edited message simply stands where the
    // original one did, with nothing marking the turns it replaced.
    var snapshot_buffer: [128 * 1024]u8 = undefined;
    const page_json = try scenario.control.writeViewFixture(&snapshot_buffer, .{ .task_id = scenario.task_id });
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, page_json, .{});
    defer parsed.deinit();
    const page = parsed.value.object.get("taskPage").?.object;
    var rerun_text: [24]u8 = undefined;
    const rerun_id = std.fmt.bufPrint(&rerun_text, "{d}", .{rerun}) catch unreachable;
    const manifest = page.get("runManifest").?.array;
    try std.testing.expectEqual(@as(usize, 1), manifest.items.len);
    try std.testing.expectEqualStrings(rerun_id, manifest.items[0].object.get("id").?.string);
    const page_runs = page.get("task").?.object.get("runs").?.array;
    try std.testing.expectEqual(@as(usize, 1), page_runs.items.len);
    try std.testing.expectEqualStrings(rerun_id, page_runs.items[0].object.get("id").?.string);
    // Nothing older is left to page to, because the only turns before this one
    // are the ones it replaced.
    try std.testing.expect(page.get("nextBeforeRunId").? == .null);
    // One turn after the rewind: the Conversation the next Run extends is the
    // context before the edited message plus the rerun itself.
    try expectFakeConversation(0, 2);
    // The turn that was replaced can no longer be named a second time.
    try std.testing.expectError(
        error.RunChanged,
        scenario.control.taskEditablePosition(scenario.task_id, first),
    );
}

test "editing a running Task is rejected until the current reply completes" {
    const scenario = try ReviewScenario.initForInput(.controlled);
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    const task = scenario.control.testTask(scenario.task_id).?;
    const running = task.runtime.active_run_id;
    const original = task_state.findRun(task.durable.runs, running).?;
    try std.testing.expectEqual(@as(?u64, 1), original.conversation_position);

    const rejected = try scenario.control.editTaskInput(
        "edit-the-running-turn",
        scenario.task_id,
        running,
        .{ .text = "edited while running" },
    );
    try std.testing.expectEqual(.rejected, rejected.outcome);
    try std.testing.expectEqual(.task_busy, rejected.reason.?);
    var response: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&response);
    try scenario.control.writeSendInputResult(&writer, rejected);
    try std.testing.expectEqualStrings(
        std.mem.trimEnd(u8, @embedFile("edit_input_busy.fixture"), "\r\n"),
        writer.buffered(),
    );
    try std.testing.expect(findSubmission(task, "edit-the-running-turn") == null);
    try std.testing.expectEqual(.none, original.pending_termination.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), fake_core.rewind_calls);
    try std.testing.expectEqual(running, task.runtime.active_run_id);

    fake_core.setNextPlan(.immediate);
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    const completed = task_state.findRun(task.durable.runs, running).?;
    try std.testing.expectEqual(.completed, task_state.productTerminalFacts(completed).?.outcome);

    const accepted = try scenario.control.editTaskInput(
        "edit-after-reply",
        scenario.task_id,
        running,
        .{ .text = "edited after completion" },
    );
    try std.testing.expectEqual(.accepted, accepted.outcome);
    try settleInputScenario(scenario);

    const rerun = for (task.durable.runs) |entry| {
        const run = entry orelse continue;
        if (run.id != running) break run.id;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 1), fake_core.rewind_calls);
    try std.testing.expectEqual(@as(?u64, 1), task_state.findRun(task.durable.runs, rerun).?.conversation_position);
    try std.testing.expect(task_policy.runSuperseded(task, completed));
    try std.testing.expect(!task_policy.runProjected(task, completed));
    try std.testing.expect(task_policy.runProjected(task, task_state.findRun(task.durable.runs, rerun).?));
    // The Conversation is the context before the edited message plus the
    // rerun's own turn.
    try expectFakeConversation(0, 2);
}

test "an edit drops the messages still waiting for a Run of their own" {
    const scenario = try ReviewScenario.initForInput(.controlled);
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    const task = scenario.control.testTask(scenario.task_id).?;
    const running = task.runtime.active_run_id;
    fake_core.releaseControlled();
    try settleInputScenario(scenario);

    {
        // A worker can still be cleaning up (for example, generating a
        // title) after the operation has completed. Its lease holds pending
        // inputs even though the Task has no active operation.
        var cleanup = try task.runtime.worker_leases.acquire();
        defer cleanup.deinit();
        const waiting = try scenario.control.sendInput("waiting", scenario.task_id, .{ .text = "queued follow-up" });
        try std.testing.expectEqual(.accepted, waiting.outcome);
        try std.testing.expectEqual(.waiting, findSubmission(task, "waiting").?.state);

        const edited = try scenario.control.editTaskInput(
            "edit-previous",
            scenario.task_id,
            running,
            .{ .text = "edited earlier turn" },
        );
        try std.testing.expectEqual(.accepted, edited.outcome);
        try std.testing.expect(findSubmission(task, "waiting") == null);
        try std.testing.expectEqual(.waiting, findSubmission(task, "edit-previous").?.state);
        try std.testing.expectEqual(@as(u64, 0), fake_core.rewind_calls);
    }
    try settleInputScenario(scenario);

    // One rewind, one rerun, and it is the message that survived.
    try std.testing.expectEqual(@as(u64, 1), fake_core.rewind_calls);
    const rerun = for (task.durable.runs) |entry| {
        const run = entry orelse continue;
        if (run.id != running) break run.id;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "edited earlier turn",
        task_state.findRun(task.durable.runs, rerun).?.input.text.value,
    );
    try expectFakeConversation(0, 2);
}

test "active input continues exactly once after normal completion and never repeats adopted input" {
    for ([_]bool{ false, true }) |gap| {
        for ([_]bool{ false, true }) |adopt| {
            const scenario = try ReviewScenario.initForInput(.controlled);
            defer scenario.deinit();
            fake_core.adopt_input_before_receipt = adopt;
            fake_core.expected_run_text = "new constraint fixture-secret";
            const task = scenario.control.testTask(scenario.task_id).?;
            const id = task.runtime.active_run_id;
            const epoch = task.durable.binding_epoch;
            const response = try scenario.control.testSendInput("input-1", scenario.task_id, epoch, .{ .run = id }, .{ .text = "new constraint fixture-secret" });
            try std.testing.expectEqual(.submitted, response.outcome);
            try std.testing.expectEqual(@as(?u64, id), response.run_id);
            try std.testing.expectEqual(@as(?u32, 1), response.sequence);
            try std.testing.expectEqualStrings("new constraint fixture-secret", task.durable.runs[0].?.additional_inputs[0].?.raw_text.?);
            try std.testing.expectEqual(@as(usize, "new constraint fixture-secret".len), scenario.control.task_runtime.pending_input_bytes);
            try std.testing.expect(std.mem.indexOf(u8, task.durable.runs[0].?.additional_inputs[0].?.text, "fixture-secret") == null);
            if (gap) _ = task_state.recordEventProjectionFailure(&task.durable.runs[0].?);
            fake_core.releaseControlled();
            try settleInputScenario(scenario);
            const history = &task.durable.runs[0].?.additional_inputs[0].?;
            try std.testing.expect(history.raw_text == null);
            try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.pending_input_bytes);
            try std.testing.expectEqual(@as(u32, 0), history.after_output_count);
            try std.testing.expectEqual(if (adopt) task_state.AdditionalInputState.adopted else .transferred, history.state);
            try std.testing.expectEqual(adopt, history.order != null);
            try std.testing.expectEqual(if (adopt) @as(?u64, null) else task.durable.runs[1].?.id, history.transferred_to_run_id);
            if (!adopt) try std.testing.expect(fake_core.run_text_matches);
            const late = try scenario.control.testSendInput("input-late", scenario.task_id, epoch, .{ .run = id }, .{ .text = "do not launch again" });
            try std.testing.expectEqual(.rejected, late.outcome);
            for (0..5) |_| scenario.control.syncLifecycle();
            try std.testing.expectEqual(@as(usize, if (adopt) 1 else 2), fake_core.run_calls);
        }
    }
}

test "active input accepted during review prevents automatic allow but not manual response" {
    const scenario = try ReviewScenario.initForInput(.ui_wait);
    defer scenario.deinit();
    var review = try scenario.prepare();
    defer review.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const result = try scenario.control.testSendInput("review-interjection", scenario.task_id, task.durable.binding_epoch, .{ .run = task.runtime.active_run_id }, .{ .text = "do not delete that directory" });
    try std.testing.expectEqual(.submitted, result.outcome);
    var commit: ReviewCommit = .{};
    try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(review.identity, reviewSuggestion(.allow_once, "bounded operation"), commit.effects(scenario)));
    try std.testing.expectEqual(@as(usize, 0), commit.calls);
    try std.testing.expectEqual(.needs_user, task.permissionReviewPhase());
    _ = try scenario.control.respondUi(scenario.task_id, task.runtime.active_run_id, review.identity.request_id, .{ .permission = .deny_once });
    fake_core.releaseControlled();
    // Observe the successor's permission request before cancelling it: this
    // fake Core does not suppress a new callback after a pre-callback abort.
    var requested = beginControlWait(&scenario.control);
    while (true) : (try requested.next()) {
        try scenario.control.drainAgentEvents();
        if (task.durable.runs[1]) |next| {
            if (task.runtime.pending_ui_request_id != 0) {
                try scenario.control.cancel(scenario.task_id, next.id);
                break;
            }
        }
    }
    try settleInputScenario(scenario);
    try std.testing.expectEqual(.transferred, task.durable.runs[0].?.additional_inputs[0].?.state);
    try std.testing.expectEqual(@as(usize, 2), fake_core.run_calls);
}

test "active input before review preparation stays manual, and a reviewer's deny still goes to a person" {
    for ([_]bool{ false, true }) |review_started| {
        const scenario = try ReviewScenario.initForInput(.ui_wait);
        defer scenario.deinit();
        const task = scenario.control.testTask(scenario.task_id).?;
        var prepared: ?product_task.PreparedPermissionReview = if (review_started) try scenario.prepare() else null;
        defer if (prepared) |*value| value.deinit();
        _ = try scenario.control.testSendInput("constraint", scenario.task_id, task.durable.binding_epoch, .{ .run = task.runtime.active_run_id }, .{ .text = "do not delete" });
        if (prepared) |review| {
            var commit: ReviewCommit = .{};
            try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(review.identity, reviewSuggestion(.deny, "forbidden operation"), commit.effects(scenario)));
            try std.testing.expectEqual(@as(usize, 0), commit.calls);
            try std.testing.expectEqual(.needs_user, task.permissionReviewPhase());
            try std.testing.expectEqual(.deny, task.runtime.permission_review.audit.?.outcome);
        } else {
            _ = try scenario.control.task_runtime.testSetPermissionReviewDelegation(scenario.task_id, true);
            try std.testing.expect(try scenario.control.task_runtime.preparePermissionReview(scenario.task_id, scenario.text()) == null);
            try std.testing.expectEqual(.needs_user, task.permissionReviewPhase());
            try std.testing.expect(try scenario.control.task_runtime.preparePermissionReview(scenario.task_id, scenario.text()) == null);
        }
    }
}

test "active input adopted before the next permission request enters its complete review intent" {
    const scenario = try ReviewScenario.initForInput(.ui_wait_repeated);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    var access = try task.runtime.acquireAccess();
    defer access.deinit();
    try waitControlSnapshot(&scenario.control, "\"pendingUi\":{\"requestId\":\"1\"");
    fake_core.adopt_input_before_receipt = true;
    _ = try scenario.control.testSendInput("adopted-constraint", scenario.task_id, task.durable.binding_epoch, .{ .run = task.runtime.active_run_id }, .{ .text = "Preserve the exact directory constraint" });
    try scenario.control.respondUi(scenario.task_id, task.runtime.active_run_id, 1, .{ .permission = .deny_once });
    try waitControlSnapshot(&scenario.control, "\"pendingUi\":{\"requestId\":\"2\"");
    const pending = access.pendingUiObservation().?;
    try std.testing.expectEqual(2, pending.request_id);
    try std.testing.expectEqual(@as(u32, 1), pending.input_adopted_count);
    var review = try scenario.prepare();
    defer review.deinit();
    try std.testing.expect(std.mem.indexOf(u8, review.input.user_intent, "Perform the bounded operation") != null);
    try std.testing.expect(std.mem.indexOf(u8, review.input.user_intent, "Preserve the exact directory constraint") != null);
}

test "active input persisted before adoption restores as unknown without execution" {
    const bytes = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    var history = TaskPersistenceProbe{ .storage = bytes };
    var configuration = productControlConfiguration();
    configuration.task_persistence = history.capability();
    const scenario = try ReviewScenario.initConfigured(configuration, 2, .controlled, true);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    _ = try scenario.control.testSendInput("persist-pending", scenario.task_id, task.durable.binding_epoch, .{ .run = task.runtime.active_run_id }, .{ .text = "Keep this constraint in history only" });
    _ = try scenario.control.testSendInput("persist-pending-second", scenario.task_id, task.durable.binding_epoch, .{ .run = task.runtime.active_run_id }, .{ .text = "Second independent constraint" });
    const saved = try std.testing.allocator.dupe(u8, bytes[0..history.len]);
    defer std.testing.allocator.free(saved);
    var restart = productControlConfiguration();
    restart.task_persistence = history.capabilityRestored(saved);
    var restored = try product_control.Runtime.init(std.testing.allocator, std.testing.io, scenario.runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 2 }, restart);
    defer restored.deinit();
    const recovered = restored.testTask(scenario.task_id).?;
    try std.testing.expectEqual(.unknown, recovered.durable.runs[0].?.additional_inputs[0].?.state);
    try std.testing.expectEqualStrings("Keep this constraint in history only", recovered.durable.runs[0].?.additional_inputs[0].?.text);
    try std.testing.expectEqualStrings("persist-pending", recovered.durable.runs[0].?.additional_inputs[0].?.operationId());
    try std.testing.expectEqual(@as(u32, 0), recovered.durable.runs[0].?.additional_inputs[0].?.after_output_count);
    const second = recovered.durable.runs[0].?.additional_inputs[1] orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.unknown, second.state);
    try std.testing.expectEqualStrings("persist-pending-second", second.operationId());
    try std.testing.expectEqualStrings("Second independent constraint", second.text);
    try std.testing.expect(recovered.runtime.active_operation == .none);
    try std.testing.expect(!recovered.runtime.hasAttachedSession());
    restored.syncLifecycle();
    try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
}

test "active input terminal counts do not invent an adoption anchor or certainty" {
    for ([_]bool{ false, true }) |invalid_terminal| {
        const scenario = try ReviewScenario.initForInput(.controlled);
        defer scenario.deinit();
        fake_core.adopt_input_before_receipt = !invalid_terminal;
        fake_core.omit_input_adopted_event = true;
        if (invalid_terminal) fake_core.forced_input_run_status = std.math.maxInt(u32);
        const task = scenario.control.testTask(scenario.task_id).?;
        _ = try scenario.control.testSendInput("no-event", scenario.task_id, task.durable.binding_epoch, .{ .run = task.runtime.active_run_id }, .{ .text = "Do not infer a false position" });
        fake_core.releaseControlled();
        try settleInputScenario(scenario);
        const message = task.durable.runs[0].?.additional_inputs[0].?;
        try std.testing.expectEqual(if (invalid_terminal) task_state.AdditionalInputState.unknown else .adopted, message.state);
        try std.testing.expect(message.order == null and message.adopted_turn == null);
        try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
        try std.testing.expect(task.runtime.active_operation == .none);
    }
}

test "active input merges the unadopted suffix in order and preserves submitted anchors" {
    const scenario = try ReviewScenario.initForInput(.controlled);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const source = &task.durable.runs[0].?;
    fake_core.adopt_input_before_receipt = true;
    _ = try scenario.control.testSendInput("adopt-first", scenario.task_id, task.durable.binding_epoch, .{ .run = source.id }, .{ .text = "already handled" });
    fake_core.adopt_input_before_receipt = false;
    _ = try scenario.control.testSendInput("next-one", scenario.task_id, task.durable.binding_epoch, .{ .run = source.id }, .{ .text = "first fixture-secret" });
    _ = try scenario.control.testSendInput("next-two", scenario.task_id, task.durable.binding_epoch, .{ .run = source.id }, .{ .text = "second" });
    fake_core.expected_run_text = "first fixture-secret\n\nsecond";
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    try std.testing.expect(fake_core.run_text_matches);
    try std.testing.expectEqual(.adopted, source.additional_inputs[0].?.state);
    for (source.additional_inputs[1..3]) |entry| {
        try std.testing.expectEqual(.transferred, entry.?.state);
        try std.testing.expectEqual(@as(?u64, task.durable.runs[1].?.id), entry.?.transferred_to_run_id);
        try std.testing.expectEqual(@as(u32, 0), entry.?.after_output_count);
        try std.testing.expect(entry.?.raw_text == null);
    }
    try std.testing.expectEqual(@as(usize, 2), fake_core.run_calls);
    try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.pending_input_bytes);
}

test "active input terminal reservation rejects competing sends and a late Stop cancels it" {
    const scenario = try ReviewScenario.initForInput(.controlled);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const source = &task.durable.runs[0].?;
    _ = try scenario.control.testSendInput("late", scenario.task_id, task.durable.binding_epoch, .{ .run = source.id }, .{ .text = "follow up" });
    var lease = try task.runtime.worker_leases.acquire();
    defer if (lease.isActive()) lease.deinit();
    fake_core.releaseControlled();
    var continuation = beginControlWait(&scenario.control);
    while (true) : (try continuation.next()) {
        try scenario.control.drainAgentEvents();
        if (source.input_continuation_pending) break;
    }
    try std.testing.expect(source.input_continuation_pending);
    try std.testing.expect(task.runtime.active_operation == .none);
    try std.testing.expectError(error.TaskBusy, scenario.control.runTask(scenario.task_id, .{ .text = "new draft" }));
    try scenario.control.cancel(scenario.task_id, source.id);
    try std.testing.expect(source.input_continuation_cancelled);
    try std.testing.expect(!task.runtime.cancel_requested);
    try std.testing.expectEqual(.continuation_cancelled, source.input_continuation_failure.?);
    lease.deinit();
    try settleInputScenario(scenario);
    try std.testing.expectEqual(.unadopted, source.additional_inputs[0].?.state);
    try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.pending_input_bytes);
    try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
}

test "active input Stop before terminal never continues and releases the payload" {
    const scenario = try ReviewScenario.initForInput(.controlled);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const source = &task.durable.runs[0].?;
    _ = try scenario.control.testSendInput("stop", scenario.task_id, task.durable.binding_epoch, .{ .run = source.id }, .{ .text = "do not repeat" });
    try scenario.control.cancel(scenario.task_id, source.id);
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    try std.testing.expectEqual(.unadopted, source.additional_inputs[0].?.state);
    try std.testing.expect(source.additional_inputs[0].?.raw_text == null);
    try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
}

test "active input continuation grows history and oversized input failure is final" {
    for ([_]bool{ false, true }) |too_large| {
        const scenario = try ReviewScenario.initConfigured(productControlConfiguration(), if (too_large) 2 else 1, .controlled, true);
        defer scenario.deinit();
        const task = scenario.control.testTask(scenario.task_id).?;
        const source_id = task.durable.runs[0].?.id;
        const source = &task.durable.runs[0].?;
        _ = try scenario.control.testSendInput("one", scenario.task_id, task.durable.binding_epoch, .{ .run = source.id }, .{ .text = "12345" });
        _ = try scenario.control.testSendInput("two", scenario.task_id, task.durable.binding_epoch, .{ .run = source.id }, .{ .text = "67890" });
        if (too_large) scenario.control.limits.max_user_message_bytes = 11;
        fake_core.releaseControlled();
        try settleInputScenario(scenario);
        const settled_source = task_state.findRun(task.durable.runs, source_id).?;
        try std.testing.expect(settled_source.input_continuation_attempted);
        if (too_large) try std.testing.expectEqual(task_state.SendInputReason.combined_input_too_large, settled_source.input_continuation_failure.?) else try std.testing.expect(settled_source.input_continuation_failure == null);
        for (settled_source.additional_inputs[0..2]) |entry| {
            try std.testing.expectEqual(if (too_large) task_state.AdditionalInputState.unadopted else .transferred, entry.?.state);
            try std.testing.expect((entry.?.transferred_to_run_id == null) == too_large and entry.?.raw_text == null);
        }
        scenario.control.limits.max_user_message_bytes = 256 * 1024;
        for (0..5) |_| scenario.control.syncLifecycle();
        try std.testing.expectEqual(@as(usize, if (too_large) 1 else 2), fake_core.run_calls);
    }
}

test "active input Schedule confirmation precedes transfer and failed confirmation never revives" {
    for ([_]bool{ false, true }) |fail_confirmation| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
        var root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, path_buffer[0..path_len]);
        defer root.deinit();
        var schedule: TestScheduleSupport = .{};
        var configuration = productControlConfiguration();
        configuration.directories.testing_automatic_workspace_root = &root;
        configuration.schedule_timer = schedule.timer();
        configuration.schedule_persistence = schedule.persistence();
        const scenario = try ReviewScenario.initConfigured(configuration, 2, .controlled, true);
        defer scenario.deinit();
        const task = scenario.control.testTask(scenario.task_id).?;
        const source = &task.durable.runs[0].?;
        const schedule_id = try scenario.control.createScheduledTask(.{
            .title = "source occurrence",
            .model_selection = try product_control.TestSupport.fixtureModelSelection(&scenario.control),
            .approval_mode = .manual,
            .input = "source input",
            .recurrence = .{ .once = .{ .at_unix_seconds = 2000 } },
        });
        // Model the durable submitted occurrence pointing at this live Task.
        const store = &scenario.control.schedule.store;
        const item = store.find(schedule_id).?;
        try store.claim(item, 1000, 1000, .manual);
        try store.finalizeClaimSubmitted(item, 1000, .manual, scenario.task_id);
        _ = try scenario.control.testSendInput("schedule-late", scenario.task_id, task.durable.binding_epoch, .{ .run = source.id }, .{ .text = "next input" });
        if (fail_confirmation) schedule.commit_result = .failed;
        fake_core.releaseControlled();
        try settleInputScenario(scenario);
        const message = source.additional_inputs[0].?;
        if (fail_confirmation) {
            try std.testing.expectEqual(.unadopted, message.state);
            try std.testing.expectEqual(.schedule_failed, source.input_continuation_failure.?);
            try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
            schedule.commit_result = .committed;
            _ = scenario.control.recoverScheduledTaskStore(scenario.control.currentRevision());
            for (0..5) |_| scenario.control.syncLifecycle();
            try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
        } else {
            try std.testing.expectEqual(.transferred, message.state);
            try std.testing.expectEqual(@as(usize, 2), fake_core.run_calls);
            try std.testing.expect(!scenario.control.schedule.hasPendingSubmittedOccurrence(scenario.task_id));
            const recorded = store.find(schedule_id).?.last_occurrence.?;
            try std.testing.expectEqual(.completed, recorded.task_outcome.?);
        }
        try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.pending_input_bytes);
    }
}

test "active input terminal reservation obeys accepted archive approval and workspace cancellation" {
    const Action = enum { archive_task, approval, workspace };
    for (std.enums.values(Action)) |action| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var history: TaskPersistenceProbe = .{};
        var configuration = productControlConfiguration();
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = history.capability();
        const scenario = try ReviewScenario.initConfigured(configuration, 2, .controlled, true);
        defer scenario.deinit();
        const task = scenario.control.testTask(scenario.task_id).?;
        const source = &task.durable.runs[0].?;
        _ = try scenario.control.testSendInput("cancel-intent", scenario.task_id, task.durable.binding_epoch, .{ .run = source.id }, .{ .text = "follow up" });
        var lease = try task.runtime.worker_leases.acquire();
        defer if (lease.isActive()) lease.deinit();
        fake_core.releaseControlled();
        var continuation = beginControlWait(&scenario.control);
        while (true) : (try continuation.next()) {
            try scenario.control.drainAgentEvents();
            if (source.input_continuation_pending) break;
        }
        try std.testing.expect(source.input_continuation_pending);
        switch (action) {
            .archive_task => try scenario.control.setTaskArchived(scenario.task_id, true),
            .approval => _ = try scenario.control.setApprovalMode(scenario.task_id, .auto_review, task.durable.binding_epoch, task.durable.approval_revision),
            .workspace => try scenario.control.removeWorkspace(task.durable.workspace_id),
        }
        // Archive and Workspace removal still retire the batch. An approval
        // change inside one Core profile declares it held.
        const retires = action != .approval;
        try std.testing.expectEqual(retires, source.input_continuation_cancelled);
        try std.testing.expectEqual(!retires, source.input_continuation_pending);
        lease.deinit();
        if (!retires) {
            try settleApprovalChange(scenario);
            fake_core.expected_run_text = "follow up";
        }
        try settleInputScenario(scenario);
        try std.testing.expectEqual(@as(usize, if (retires) 1 else 2), fake_core.run_calls);
        try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.pending_input_bytes);
    }
}

/// The Run states an approval mode change can land on.
const ApprovalRunState = enum { generating, executing_tools, waiting_ui, reviewing, queued_input };

fn approvalStateApplies(state: ApprovalRunState, from: product_control.ApprovalMode) bool {
    return switch (state) {
        .generating, .executing_tools, .queued_input => true,
        // Core can also ask about a protected operation under full access.
        .waiting_ui => from != .auto_review,
        // Only automatic review has a reviewer in flight.
        .reviewing => from == .auto_review,
    };
}

fn settleApprovalChange(scenario: *ReviewScenario) !void {
    const task = scenario.control.testTask(scenario.task_id).?;
    var wait = beginControlWait(&scenario.control);
    while (true) : (try wait.next()) {
        try scenario.control.drainAgentEvents();
        scenario.control.syncLifecycle();
        if (task.approval_change == null) return;
    }
}

/// Drains Agent events and Control lifecycle until the Task has no work left.
fn settleApprovalScenario(scenario: *ReviewScenario) !void {
    const task = scenario.control.testTask(scenario.task_id).?;
    var wait = beginControlWait(&scenario.control);
    while (true) : (try wait.next()) {
        try scenario.control.drainAgentEvents();
        scenario.control.syncLifecycle();
        if (!task.runtime.worker_leases.hasLive() and task.runtime.active_operation == .none and
            task.approval_change == null and
            !scenario.control.task_runtime.hasInputContinuation(scenario.task_id) and
            scenario.control.task_runtime.inputAction(scenario.task_id) == .none) return;
    }
}

test "an approval mode change acts on its declared impact in every Run state" {
    const Transition = struct { from: product_control.ApprovalMode, to: product_control.ApprovalMode };
    const transitions = [_]Transition{
        .{ .from = .manual, .to = .auto_review },
        .{ .from = .auto_review, .to = .manual },
        .{ .from = .manual, .to = .full_access },
        .{ .from = .full_access, .to = .manual },
        .{ .from = .auto_review, .to = .full_access },
        .{ .from = .full_access, .to = .auto_review },
    };
    for (transitions) |transition| {
        for (std.enums.values(ApprovalRunState)) |state| {
            if (!approvalStateApplies(state, transition.from)) continue;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
            defer std.testing.allocator.free(home);
            var checkpoint_store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
            defer checkpoint_store.deinit();
            var transport: ReviewerTransport = .{};
            var history: TaskPersistenceProbe = .{};
            var configuration = productControlConfiguration();
            configuration.directories.canonical_user_home = home;
            configuration.task_persistence = history.capability();
            configuration.checkpoint_store = .{ .file_store = &checkpoint_store };
            configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
            const plan: fixture.Plan = switch (state) {
                .generating, .queued_input => .controlled,
                .executing_tools => .controlled_executing_tools,
                .waiting_ui, .reviewing => .ui_wait,
            };
            const ready: ?[]const u8 = if (state == .reviewing) "\"inputReady\":true" else null;
            const scenario = try ReviewScenario.initApproval(configuration, 2, plan, true, transition.from, ready);
            defer scenario.deinit();
            defer transport.released.store(true, .release);
            if (state == .reviewing) try transport.awaitEntered(&scenario.control);
            const task = scenario.control.testTask(scenario.task_id).?;
            const source = &task.durable.runs[0].?;
            const epoch = task.durable.binding_epoch;
            if (state == .queued_input) {
                const queued = try scenario.control.testSendInput("queued-before-change", scenario.task_id, epoch, .{ .run = source.id }, .{ .text = "queued follow-up" });
                try std.testing.expectEqual(.submitted, queued.outcome);
            }
            const prior_revision = task.durable.approval_revision;
            const ack = try scenario.control.setApprovalMode(scenario.task_id, transition.to, epoch, prior_revision);
            try std.testing.expectEqual(prior_revision + 1, ack);
            {
                try std.testing.expectEqual(.run, std.meta.activeTag(task.runtime.active_operation));
                try std.testing.expectEqual(source.id, task.runtime.active_operation.run);
                try std.testing.expectEqual(.none, source.pending_termination.load(.acquire));
                if (state == .queued_input) {
                    try std.testing.expect(!source.input_continuation_cancelled);
                    try std.testing.expectEqualStrings("queued follow-up", source.additional_inputs[0].?.raw_text.?);
                    try std.testing.expect(source.additional_inputs[0].?.continuation_cancel_reason == null);
                    try std.testing.expect(source.additional_inputs[0].?.retry_text == null);
                }
            }
            try settleApprovalChange(scenario);
            try std.testing.expectEqual(transition.to, try scenario.control.taskApprovalMode(scenario.task_id));
            // The Run was never interrupted, so releasing it finishes the same
            // Run; a held batch then drives exactly one continuation.
            try std.testing.expectEqual(.run, std.meta.activeTag(task.runtime.active_operation));
            try std.testing.expectEqual(source.id, task.runtime.active_operation.run);
            if (state == .waiting_ui and transition.from == .full_access and transition.to == .auto_review) {
                try std.testing.expectEqual(.needs_user, task.permissionReviewPhase());
                try std.testing.expect(source.prior_policy_request_id == task.runtime.pending_ui_request_id);
                try std.testing.expect(!transport.entered.isMarked());
            }
            transport.released.store(true, .release);
            // A request the change handed back to the user keeps the untouched
            // Run waiting; answer it so the Run can finish.
            if (task.runtime.pending_ui_request_id != 0) {
                var answered = false;
                var answer = beginControlWait(&scenario.control);
                while (true) : (try answer.next()) {
                    try scenario.control.drainAgentEvents();
                    scenario.control.syncLifecycle();
                    const request_id = task.runtime.pending_ui_request_id;
                    if (request_id == 0) {
                        answered = true;
                        break;
                    }
                    if (scenario.control.respondUi(scenario.task_id, source.id, request_id, .{ .permission = .allow_once })) {
                        answered = true;
                        break;
                    } else |_| {}
                }
                try std.testing.expect(answered);
            }
            if (state == .queued_input) fake_core.expected_run_text = "queued follow-up";
            fake_core.releaseControlled();
            try settleApprovalScenario(scenario);
            try std.testing.expectEqual(@as(usize, if (state == .queued_input) 2 else 1), fake_core.run_calls);
            if (state == .queued_input) {
                try std.testing.expect(fake_core.run_text_matches);
                try std.testing.expectEqual(.transferred, source.additional_inputs[0].?.state);
                try std.testing.expectEqual(@as(?u64, task.durable.runs[1].?.id), source.additional_inputs[0].?.transferred_to_run_id);
            }
            try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.pending_input_bytes);
            try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.retry_input_bytes);
        }
    }
}

test "live approval restores the committed profile from the preceding checkpoint after a crash" {
    try checkLiveApprovalCrash(.single_switch);
}

test "live approval recovery fences a published round trip and fails closed on refresh failure" {
    for ([_]CrashProfileCase{ .round_trip, .refresh_failure, .no_switch }) |case| try checkLiveApprovalCrash(case);
}

const CrashProfileCase = enum { single_switch, round_trip, refresh_failure, no_switch };

fn checkLiveApprovalCrash(case: CrashProfileCase) !void {
    fake_core.reset();
    fake_core.persist_synthetic_session_rule = true;
    fake_core.setCheckpointGeneration(1);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer store.deinit();
    const storage = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
    defer std.testing.allocator.free(storage);
    var history: TaskPersistenceProbe = .{ .storage = storage };
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = history.capability();
    configuration.checkpoint_store = .{ .file_store = &store };
    const composition = try createTestComposition(.{ .worker_count = 2, .queue_capacity = 2, .max_sessions = 2 });
    defer {
        shutdownTestComposition(composition) catch unreachable;
        deinitTestComposition(composition);
    }
    const limits: product_control.Limits = .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1, .max_runs_per_task = 3 };
    var first = try product_control.Runtime.init(std.testing.allocator, std.testing.io, composition.runtimePort(), limits, configuration);
    defer first.deinit();
    defer fake_core.releaseControlled();
    try installControlExecution(&first);
    var input = productControlTaskInput();
    input.workspace_root = home;
    input.trust = .explicitly_trusted;
    input.approval_mode = if (case == .single_switch) .full_access else .manual;
    const id = try first.createTask(input, try product_control.TestSupport.fixtureModelSelection(&first));
    const task = first.testTask(id).?;
    fake_core.setSessionPlan(.controlled);
    fake_core.rearmControlled();
    _ = try runPreparedTask(&first, id, .{ .text = "covered context" });
    try waitControlSnapshot(&first, "\"currentRunPhase\":\"running\"");
    for (&fake_core.sessions) |*session| {
        session.lock();
        defer session.unlock();
        if (session.in_use) session.permission_session_granted = case != .single_switch;
    }
    fake_core.releaseControlled();
    try waitCheckpointRecord(&first, &history);
    const baseline = task.durable.checkpoint.?.blob;
    fake_core.setSessionPlan(.controlled);
    fake_core.rearmControlled();
    const active = try runPreparedTask(&first, id, .{ .text = "still running at restart" });
    try waitControlSnapshot(&first, "\"currentRunPhase\":\"running\"");
    var revision = task.durable.approval_revision;
    const changes: []const task_state.ApprovalMode = switch (case) {
        .no_switch => &.{},
        .single_switch => &.{.auto_review},
        .round_trip, .refresh_failure => &.{ .full_access, .manual },
    };
    for (changes, 0..) |mode, index| {
        revision = try first.setApprovalMode(id, mode, task.durable.binding_epoch, revision);
        var verifying = beginControlWait(&first);
        while (true) : (try verifying.next()) {
            try first.drainAgentEvents();
            first.syncLifecycle();
            if (task.durable.approval_revision == revision and task.approval_result != null and task.approval_result.?.outcome == .verifying) break;
        }
        try std.testing.expectEqual(revision, task.durable.approval_revision);
        if (case == .single_switch) continue;
        var published = false;
        for (&fake_core.sessions) |*session| {
            session.lock();
            defer session.unlock();
            if (!session.running) continue;
            try std.testing.expectEqual(if (mode == .full_access) wire.PERMISSION_FULL_ACCESS else wire.PERMISSION_ACCEPT_EDITS, session.pending_permission_mode_code.?);
            try std.testing.expectEqual(index == 0, session.permission_session_granted);
            session.publishPendingPermissionMode();
            try std.testing.expect(!session.permission_session_granted);
            try std.testing.expectEqual(index + 2, session.policy_generation);
            published = true;
        }
        try std.testing.expect(published);
    }
    try std.testing.expectEqual(active, task.runtime.active_operation.run);
    try std.testing.expectEqualDeep(baseline, task.durable.checkpoint.?.blob);
    // Freeze exactly the confirmed history packet with the older immutable
    // blob. A fresh Product has only those two inputs, as after process loss.
    const crash = try std.testing.allocator.dupe(u8, storage[0..history.len]);
    defer std.testing.allocator.free(crash);
    var restart_store: TaskPersistenceProbe = .{};
    configuration.task_persistence = restart_store.capabilityRestored(crash);
    var restored = try product_control.Runtime.init(std.testing.allocator, std.testing.io, composition.runtimePort(), limits, configuration);
    defer restored.deinit();
    const saved = restored.testTask(id).?;
    try std.testing.expectEqual(revision, saved.durable.approval_revision);
    try std.testing.expectEqual(if (case == .single_switch) task_state.ApprovalMode.auto_review else .manual, try restored.taskApprovalMode(id));
    try std.testing.expectEqual(if (case == .no_switch) @as(u64, 0) else active, saved.durable.last_live_profile_run_id);
    try std.testing.expectEqualDeep(baseline, saved.durable.checkpoint.?.blob);
    try std.testing.expectEqual(.excluded, saved.durable.runs[1].?.coverage);
    try installControlExecutionGeneration(&restored, 2);
    const workspace = try restored.openWorkspace(input);
    try settleWorkspaceSkillQueries(&restored, workspace);
    fake_core.setRestoredLogicalId(saved.durable.checkpoint.?.session.logical_session_id);
    fake_core.lock();
    fake_core.restore_last_run_id = 1;
    fake_core.reject_restore_rule_refresh = case == .refresh_failure;
    fake_core.unlock();
    _ = try restored.restoreTaskConversation(id, saved.durable.binding_epoch);
    var saved_settled = beginControlWait(&restored);
    while (true) : (try saved_settled.next()) {
        try restored.drainAgentEvents();
        restored.syncLifecycle();
        if (saved.runtime.restore_job == null and !saved.runtime.worker_leases.hasLive()) break;
    }
    if (case == .refresh_failure) {
        try std.testing.expect(!saved.runtime.hasAttachedSession());
        try std.testing.expectEqual(@as(usize, 2), fake_core.run_calls);
        return;
    }
    try std.testing.expect(saved.runtime.hasAttachedSession());
    const counts = saved.runtime.last_restore_permission.?;
    try std.testing.expectEqual(@intFromBool(case == .no_switch), counts.restored_rules);
    try std.testing.expectEqual(@intFromBool(case == .round_trip), counts.invalidated_rules);
    var checked_grant = false;
    for (&fake_core.sessions) |*session| {
        session.lock();
        defer session.unlock();
        if (!session.in_use or !session.restored) continue;
        try std.testing.expectEqual(case == .no_switch, session.permission_session_granted);
        checked_grant = true;
    }
    try std.testing.expect(checked_grant);
    var observed = try saved.runtime.acquireAccess();
    defer observed.deinit();
    try std.testing.expect(!(try observed.updatePermissionMode(.accept_edits, .accept_edits)).changed);
    try std.testing.expectEqual(if (case == .single_switch) task_state.PermissionProfile.full_access else .approval_required, saved.durable.runs[1].?.permission_profile);
}

test "live approval can switch back before publication without advancing Core generation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer store.deinit();
    var history: TaskPersistenceProbe = .{};
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = history.capability();
    configuration.checkpoint_store = .{ .file_store = &store };
    const scenario = try ReviewScenario.initConfigured(configuration, 1, .controlled, true);
    defer scenario.deinit();
    defer fake_core.releaseControlled();
    const task = scenario.control.testTask(scenario.task_id).?;
    const epoch = task.durable.binding_epoch;
    const initial = task.durable.approval_revision;
    const full = try scenario.control.setApprovalMode(scenario.task_id, .full_access, epoch, initial);
    try settleApprovalChange(scenario);
    try std.testing.expectEqual(.verifying, task.approval_result.?.outcome);
    try std.testing.expectEqual(full, try scenario.control.setApprovalMode(scenario.task_id, .full_access, epoch, full));
    const manual = try scenario.control.setApprovalMode(scenario.task_id, .manual, epoch, full);
    try settleApprovalChange(scenario);
    try std.testing.expectEqual(manual, task.durable.approval_revision);
    try std.testing.expectEqual(.verifying, task.approval_result.?.outcome);
    try std.testing.expectError(error.ApprovalRevisionMismatch, scenario.control.setApprovalMode(scenario.task_id, .full_access, epoch, initial));
    fake_core.releaseControlled();
    try settleApprovalScenario(scenario);
    try std.testing.expectEqual(.completed, task.approval_result.?.outcome);
    try std.testing.expectEqual(@as(usize, 2), fake_core.permission_mode_updates);
    var access = try task.runtime.acquireAccess();
    defer access.deinit();
    const observed = try access.updatePermissionMode(.accept_edits, .accept_edits);
    try std.testing.expectEqual(@as(u64, 1), observed.policy_generation);
}

test "live approval verifies terminal publication and retries a silent rollback exactly once" {
    for ([_]bool{ false, true }) |retry_fails| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
        defer store.deinit();
        var history: TaskPersistenceProbe = .{};
        var configuration = productControlConfiguration();
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = history.capability();
        configuration.checkpoint_store = .{ .file_store = &store };
        const scenario = try ReviewScenario.initConfigured(configuration, 2, .controlled, true);
        defer scenario.deinit();
        defer fake_core.releaseControlled();
        const task = scenario.control.testTask(scenario.task_id).?;
        fake_core.setCheckpointGeneration(1);
        const revision = try scenario.control.setApprovalMode(scenario.task_id, .full_access, task.durable.binding_epoch, task.durable.approval_revision);
        try settleApprovalChange(scenario);
        try std.testing.expectEqual(.verifying, task.approval_result.?.outcome);
        for (&fake_core.sessions) |*session| {
            session.lock();
            defer session.unlock();
            if (!session.in_use) continue;
            try std.testing.expectEqual(wire.PERMISSION_FULL_ACCESS, session.pending_permission_mode_code.?);
            session.reject_terminal_permission_publication = true;
            if (retry_fails) session.forced_permission_mode_status = wire.STATUS_CHECKPOINT_BUDGET_REQUIRED;
        }
        fake_core.releaseControlled();
        try settleApprovalScenario(scenario);
        try std.testing.expectEqual(@as(usize, 2), fake_core.permission_mode_updates);
        try std.testing.expectEqual(.completed, task_state.runPhase(&task.durable.runs[0].?));
        const checkpoint = task.durable.checkpoint orelse return error.MissingTerminalCheckpoint;
        try std.testing.expectEqual(task.durable.runs[0].?.id, checkpoint.anchor.terminal.run);
        if (retry_fails) {
            try std.testing.expectEqual(revision + 1, task.durable.approval_revision);
            try std.testing.expectEqual(.failed, task.approval_result.?.outcome);
            try std.testing.expectEqual(.mode_update_failed, task.approval_result.?.reason.?);
            try std.testing.expectEqual(.manual, try scenario.control.taskApprovalMode(scenario.task_id));
        } else {
            try std.testing.expectEqual(.completed, task.approval_result.?.outcome);
            try std.testing.expectEqual(.full_access, try scenario.control.taskApprovalMode(scenario.task_id));
        }
    }
}

test "active input joins one batch across an approval change in the same Core profile and a Stop retires it" {
    const Next = enum { none, rejected, accepted, accepted_then_stop };
    for (std.enums.values(Next)) |next| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var history: TaskPersistenceProbe = .{};
        var configuration = productControlConfiguration();
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = history.capability();
        const scenario = try ReviewScenario.initConfigured(configuration, 2, .controlled, true);
        defer scenario.deinit();
        const task = scenario.control.testTask(scenario.task_id).?;
        const source = &task.durable.runs[0].?;
        const epoch = task.durable.binding_epoch;
        _ = try scenario.control.testSendInput("before-mode-change", scenario.task_id, epoch, .{ .run = source.id }, .{ .text = "queued before the change" });
        _ = try scenario.control.setApprovalMode(scenario.task_id, .auto_review, epoch, task.durable.approval_revision);
        try settleApprovalChange(scenario);
        try std.testing.expectEqual(.auto_review, try scenario.control.taskApprovalMode(scenario.task_id));
        // The queued batch keeps its original text and continuation authority.
        try std.testing.expect(!source.input_continuation_cancelled);
        try std.testing.expectEqualStrings("queued before the change", source.additional_inputs[0].?.raw_text.?);
        try std.testing.expect(source.additional_inputs[0].?.continuation_cancel_reason == null);

        fake_core.expected_run_text = "queued before the change";
        if (next == .rejected) {
            fake_core.forced_input_status = wire.STATUS_TOO_LATE;
            const response = try scenario.control.testSendInput("rejected-after-change", scenario.task_id, epoch, .{ .run = source.id }, .{ .text = "rejected message" });
            try std.testing.expectEqual(.rejected, response.outcome);
            try std.testing.expect(!source.input_continuation_cancelled);
            fake_core.forced_input_status = null;
        } else if (next == .accepted or next == .accepted_then_stop) {
            for ([_][]const u8{ "new first message", "new second message" }, 0..) |text, i| {
                const response = try scenario.control.testSendInput(if (i == 0) "new-1" else "new-2", scenario.task_id, epoch, .{ .run = source.id }, .{ .text = text });
                try std.testing.expectEqual(.submitted, response.outcome);
            }
            try std.testing.expect(!source.input_continuation_cancelled);
            try std.testing.expect(source.input_continuation_failure == null);
            fake_core.expected_run_text = "queued before the change\n\nnew first message\n\nnew second message";
            if (next == .accepted_then_stop) try scenario.control.cancel(scenario.task_id, source.id);
        }
        fake_core.releaseControlled();
        try settleInputScenario(scenario);
        // A user Stop retires the batch; nothing else interrupts it.
        const retired = next == .accepted_then_stop;
        try std.testing.expectEqual(@as(usize, if (retired) 1 else 2), fake_core.run_calls);
        const expected_state: task_state.AdditionalInputState = if (retired) .unadopted else .transferred;
        try std.testing.expectEqual(expected_state, source.additional_inputs[0].?.state);
        try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.pending_input_bytes);
        try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.retry_input_bytes);
        if (retired) {
            try std.testing.expect(source.additional_inputs[0].?.transferred_to_run_id == null);
            try std.testing.expect(source.additional_inputs[0].?.retry_text == null);
        } else {
            try std.testing.expect(fake_core.run_text_matches);
            const target = @as(?u64, task.durable.runs[1].?.id);
            try std.testing.expectEqual(target, source.additional_inputs[0].?.transferred_to_run_id);
            if (next == .accepted) for (source.additional_inputs[1..3]) |entry| {
                try std.testing.expectEqual(.transferred, entry.?.state);
                try std.testing.expectEqual(target, entry.?.transferred_to_run_id);
            };
        }
        var snapshot_storage: [512 * 1024]u8 = undefined;
        const snapshot = try scenario.control.writeAggregateFixture(&snapshot_storage);
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, snapshot, .{});
        defer parsed.deinit();
        const inputs = parsed.value.object.get("tasks").?.array.items[0].object.get("runs").?.array.items[0].object.get("additionalInputs").?.array.items;
        if (retired)
            try std.testing.expectEqualStrings("continuation_cancelled", inputs[0].object.get("continuationReason").?.string)
        else
            try std.testing.expect(inputs[0].object.get("continuationReason").? == .null);
    }
}

test "active input accepted target remains transferred when Executor enqueue fails" {
    const scenario = try ReviewScenario.initForInput(.controlled);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const source = &task.durable.runs[0].?;
    _ = try scenario.control.testSendInput("enqueue", scenario.task_id, task.durable.binding_epoch, .{ .run = source.id }, .{ .text = "real failed target" });
    var lease = try task.runtime.worker_leases.acquire();
    defer if (lease.isActive()) lease.deinit();
    fake_core.releaseControlled();
    var continuation = beginControlWait(&scenario.control);
    while (true) : (try continuation.next()) {
        try scenario.control.drainAgentEvents();
        if (source.input_continuation_pending) break;
    }
    try std.testing.expect(source.input_continuation_pending);
    scenario.control.executor.shutdown();
    lease.deinit();
    try settleInputScenario(scenario);
    const target = &task.durable.runs[1].?;
    try std.testing.expect(task_state.productTerminalFacts(target) != null);
    try std.testing.expectEqual(.transferred, source.additional_inputs[0].?.state);
    try std.testing.expectEqual(@as(?u64, target.id), source.additional_inputs[0].?.transferred_to_run_id);
    try std.testing.expect(source.input_continuation_failure == null);
    try scenario.control.cancel(scenario.task_id, source.id);
    for (0..5) |_| scenario.control.syncLifecycle();
    try std.testing.expectEqual(.transferred, source.additional_inputs[0].?.state);
    try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.pending_input_bytes);
    try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
}

test "active input ordinary continuation ignores unrelated Schedule persistence failure" {
    const scenario = try ReviewScenario.initForInput(.controlled);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    _ = try scenario.control.testSendInput("unrelated-schedule", scenario.task_id, task.durable.binding_epoch, .{ .run = task.runtime.active_run_id }, .{ .text = "continue ordinary input" });
    scenario.control.schedule.persistence_health = .write_failed;
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    try std.testing.expectEqual(.transferred, task.durable.runs[0].?.additional_inputs[0].?.state);
    try std.testing.expectEqual(@as(usize, 2), fake_core.run_calls);
}

test "checkpoint health follows execution terminal in either completion order" {
    for ([_]bool{ false, true }) |terminal_first| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
        defer store.deinit();
        var history: TaskPersistenceProbe = .{};
        var configuration = productControlConfiguration();
        configuration.task_persistence = history.capability();
        configuration.checkpoint_store = .{ .file_store = &store };
        const scenario = try ReviewScenario.initConfigured(configuration, 2, .controlled, true);
        defer scenario.deinit();
        const task = scenario.control.testTask(scenario.task_id).?;
        const run = &task.durable.runs[0].?;
        fake_core.forceNextCheckpointExportStatus(wire.STATUS_CORE_ERROR);
        fake_core.controlNextCheckpointExport();
        defer fake_core.releaseCheckpointExport();
        fake_core.releaseControlled();
        fake_core.waitCheckpointExportEntered();
        if (terminal_first) {
            try scenario.control.drainAgentEvents();
            try std.testing.expect(run.terminal_observed);
            try std.testing.expectEqual(.available, task.runtime.attached().?.health);
        }
        fake_core.releaseCheckpointExport();
        if (!terminal_first) {
            var checkpoint_failed = beginControlWait(&scenario.control);
            while (true) : (try checkpoint_failed.next()) {
                if (run.checkpoint.state.load(.acquire) == .failure_ready) break;
            }
            try std.testing.expectEqual(.failure_ready, run.checkpoint.state.load(.acquire));
            try std.testing.expect(!run.terminal_observed);
        }
        try settleInputScenario(scenario);
        try std.testing.expectEqual(.completed, task_state.productTerminalFacts(run).?.outcome);
        try std.testing.expectEqual(.reusable, task_state.productTerminalFacts(run).?.session_disposition_at_completion);
        try std.testing.expectEqual(.settled, run.checkpoint.state.load(.acquire));
        if (task.runtime.attached()) |attached| {
            try std.testing.expectEqual(.session_poisoned, attached.health);
        } else try std.testing.expect(task.runtime.attachment == .detached or task.runtime.attachment == .closing);
    }
}

test "checkpoint size refusal preserves the prior blob and terminal cause across a restart" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer store.deinit();
    const bytes = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    var history: TaskPersistenceProbe = .{ .storage = bytes };
    var configuration = productControlConfiguration();
    configuration.task_persistence = history.capability();
    configuration.checkpoint_store = .{ .file_store = &store };
    const scenario = try ReviewScenario.initApproval(configuration, 2, .immediate, false, .manual, "\"terminal\":{\"outcome\":\"completed\"");
    defer scenario.deinit();
    try settleInputScenario(scenario);
    const task = scenario.control.testTask(scenario.task_id).?;
    const previous = task.durable.checkpoint.?.blob;
    fake_core.setSessionPlan(.checkpoint_resource_limit);
    fake_core.forceNextCheckpointExportStatus(wire.STATUS_RESOURCE_LIMIT);
    _ = try runPreparedTask(&scenario.control, scenario.task_id, .{ .text = "another turn" });
    try waitControlSnapshot(&scenario.control, "\"checkpointLimitAtRun\":\"1\"");
    try settleInputScenario(scenario);
    const saved = try std.testing.allocator.dupe(u8, bytes[0..history.len]);
    defer std.testing.allocator.free(saved);
    configuration.task_persistence = history.capabilityRestored(saved);
    var restarted = try product_control.Runtime.init(std.testing.allocator, std.testing.io, scenario.runtime.runtimePort(), .{ .max_tasks = 1, .max_runs_per_task = 2 }, configuration);
    defer restarted.deinit();
    const recovered = restarted.testTask(scenario.task_id).?;
    try std.testing.expectEqual(.export_size_limit, recovered.durable.checkpoint_attempt);
    try std.testing.expectEqual(previous, recovered.durable.checkpoint.?.blob);
    try std.testing.expectEqual(.checkpoint_item_too_large, task_state.productTerminalFacts(&recovered.durable.runs[1].?).?.cause.?);
    var cancelled = std.atomic.Value(bool).init(false);
    var source = try store.openVerified(previous, &cancelled);
    source.deinit();
}

test "budget refusal of active additional input leaves the Run active" {
    const scenario = try ReviewScenario.initConfigured(productControlConfiguration(), 2, .controlled, true);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const run = &task.durable.runs[0].?;
    run.host_input_bytes = run.durable_budget.?.input_cap_bytes - 1;
    const first = try scenario.control.testSendInput("fits", scenario.task_id, task.durable.binding_epoch, .{ .run = run.id }, .{ .text = "a" });
    try std.testing.expectEqual(.submitted, first.outcome);
    const second = try scenario.control.testSendInput("too-large", scenario.task_id, task.durable.binding_epoch, .{ .run = run.id }, .{ .text = "b" });
    try std.testing.expectEqual(.combined_input_too_large, second.reason.?);
    try std.testing.expectEqual(run.id, task.runtime.active_operation.run);
    try std.testing.expectEqual(@as(u64, 1), run.accepted_additional_bytes);
}

test "budget refusal preserves the original for one explicit resend using only supported observations" {
    const profile = product_control.durable_budget;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var store = try product_control.AttachmentFileStore.init(std.testing.io, std.testing.allocator, home);
    defer store.deinit();
    var configuration = productControlConfiguration();
    configuration.attachment_store = &store;
    configuration.attachment_images = .{ .decode_fn = fixture.decodeTestAttachmentImage };
    for ([_]u64{ 4096, profile.hard_bytes - profile.provider_result_cap_bytes }, [_]task_state.RunCause{ .admission_budget_unknown, .conversation_too_large }) |usage, expected| {
        fake_core.reset();
        fake_core.setNextPlan(.checkpoint_budget_required);
        fake_core.refused_usage = usage;
        fake_core.refused_required = profile.hard_bytes + 1;
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .max_tasks = 1, .max_runs_per_task = 3 }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
        const original = "  keep the original exactly  ";
        try waitInitialTaskCatalog(&control, task_id);
        try settleWorkspaceSkillQueries(&control, try control.taskWorkspaceId(task_id));
        const with_files = expected == .conversation_too_large;
        var ids: [2]u64 = undefined;
        if (with_files) {
            var descriptors: [2]product_control.AttachmentDescriptor = undefined;
            const ready = try control.stageAttachments(&.{ .{ .display_name = "a.png", .bytes = product_control.TestSupport.attachment_images.png }, .{ .display_name = "b.pdf", .bytes = "two" } }, &descriptors);
            ids = .{ ready[0].id, ready[1].id };
        }
        const accepted = try control.sendInput("original", task_id, if (with_files) .{ .multimodal = .{ .text = original, .attachment_ids = &ids } } else .{ .text = original });
        try std.testing.expectEqual(.accepted, accepted.outcome);
        try waitControlSnapshot(&control, "\"retryUnsent\":true");
        const task = control.testTask(task_id).?;
        const refused = &task.durable.runs[0].?;
        try std.testing.expectEqual(expected, task_state.productTerminalFacts(refused).?.cause.?);
        const payload = refused.unsent_input.?.input;
        try std.testing.expectEqualStrings(original, if (with_files) payload.multimodal.text else payload.text);
        if (with_files) for (payload.multimodal.attachments) |attachment| {
            try std.testing.expectEqual(0, attachment.resource_id);
            if (attachment.kind == .image) {
                try std.testing.expectEqualSlices(u8, product_control.TestSupport.attachment_images.png, attachment.bytes);
                try std.testing.expect(std.mem.indexOf(u8, attachment.reference, "file_path=") != null);
            } else try std.testing.expect(std.mem.indexOf(u8, attachment.bytes, "file_path=") != null);
        };
        try std.testing.expectEqual(usage, refused.observed_budget.?.durable_usage_bytes);
        if (with_files) try std.testing.expect(refused.host_input_bytes.? > original.len) else try std.testing.expectEqual(original.len, refused.host_input_bytes.?);
        try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
        fake_core.setSessionPlan(.immediate);
        try std.testing.expectEqual(.accepted, (try control.retryTaskInput(task_id, "original", "resent")).outcome);
        try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
        try std.testing.expect(task.durable.runs[0].?.unsent_input == null);
        if (with_files) {
            const first = task.durable.runs[0].?.input.multimodal.attachments;
            const second = task.durable.runs[1].?.input.multimodal.attachments;
            try std.testing.expectEqual(first.len, second.len);
            for (first, second) |a, b| {
                try std.testing.expectEqualStrings(a.display_name, b.display_name);
                try std.testing.expectEqual(a.retainedOriginal().?, b.retainedOriginal().?);
            }
        }
        const duplicate = try control.retryTaskInput(task_id, "original", "duplicate");
        try std.testing.expectEqualStrings("resent", duplicate.operationId());
        try std.testing.expectEqual(@as(usize, 2), fake_core.run_calls);
    }
}

test "active input checkpoint export failure ends continuation without retry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var store = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer store.deinit();
    var history: TaskPersistenceProbe = .{};
    var configuration = productControlConfiguration();
    configuration.task_persistence = history.capability();
    configuration.checkpoint_store = .{ .file_store = &store };
    const scenario = try ReviewScenario.initConfigured(configuration, 2, .controlled, true);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const source = &task.durable.runs[0].?;
    _ = try scenario.control.testSendInput("checkpoint-failure", scenario.task_id, task.durable.binding_epoch, .{ .run = source.id }, .{ .text = "do not lose the boundary" });
    fake_core.forceNextCheckpointExportStatus(wire.STATUS_RESOURCE_LIMIT);
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    try std.testing.expectEqual(.unadopted, source.additional_inputs[0].?.state);
    try std.testing.expectEqual(.checkpoint_failed, source.input_continuation_failure.?);
    try std.testing.expectEqual(.export_size_limit, task.durable.checkpoint_attempt);
    try std.testing.expectEqual(.completed, task_state.productTerminalFacts(source).?.outcome);
    try std.testing.expect(source.additional_inputs[0].?.raw_text == null);
    for (0..5) |_| scenario.control.syncLifecycle();
    try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
    try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.pending_input_bytes);
}

test "Product view scopes exclude history from navigation and bound selected Run pages" {
    const scenario = try ReviewScenario.initConfigured(productControlConfiguration(), 2, .controlled, true);
    defer scenario.deinit();
    fake_core.releaseControlled();
    try waitControlSnapshot(&scenario.control, "\"terminal\":{\"outcome\":\"completed\"");
    _ = try runPreparedTask(&scenario.control, scenario.task_id, .{ .text = "second-page-only-input" });
    try waitTaskSnapshot(&scenario.control, "\"id\":\"2\",\"conversationCoverage\"", "\"phase\":\"completed\"");
    var storage: [512 * 1024]u8 = undefined;
    const index_bytes = try scenario.control.writeViewFixture(&storage, .{});
    var index = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, index_bytes, .{});
    defer index.deinit();
    try std.testing.expect(index.value.object.get("taskPage").? == .null);
    const summary = index.value.object.get("taskIndex").?.array.items[0].object;
    try std.testing.expect(!summary.contains("runs"));
    try std.testing.expect(!summary.contains("skillCatalog"));
    try std.testing.expect(std.mem.indexOf(u8, index_bytes, "second-page-only-input") == null);
    const page_bytes = try scenario.control.writeViewFixture(&storage, .{ .task_id = scenario.task_id, .run_limit = 1 });
    var page = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, page_bytes, .{});
    defer page.deinit();
    const task_page = page.value.object.get("taskPage").?.object;
    try std.testing.expectEqualStrings("2", task_page.get("nextBeforeRunId").?.string);
    const runs = task_page.get("task").?.object.get("runs").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), runs.len);
    try std.testing.expectEqualStrings("2", runs[0].object.get("id").?.string);
    const older_bytes = try scenario.control.writeViewFixture(&storage, .{ .task_id = scenario.task_id, .before_run_id = 2, .run_limit = 1 });
    var older = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, older_bytes, .{});
    defer older.deinit();
    const older_page = older.value.object.get("historyPage").?.object;
    try std.testing.expectEqualStrings("2", older.value.object.get("taskPage").?.object.get("task").?.object.get("runs").?.array.items[0].object.get("id").?.string);
    try std.testing.expect(older_page.get("nextBeforeRunId").? == .null);
    try std.testing.expectEqualStrings("1", older_page.get("runs").?.array.items[0].object.get("id").?.string);
    try std.testing.expectError(error.InvalidViewRequest, scenario.control.writeViewFixture(&storage, .{ .task_id = scenario.task_id, .before_run_id = 999 }));
}

test "ProductDelivery reads do not advance worker lifecycle" {
    const Read = enum { revision, snapshot, view, workspace_catalog, personal_catalog, task_catalog, workspace_epoch, workspace_kind, task_workspace, permission_profile, permission_interaction, binding_epoch, mcp_authority, workspace_projections, schedule_epoch };
    for (std.meta.tags(Read)) |read| {
        var history: TaskPersistenceProbe = .{};
        var configuration = productControlConfiguration();
        configuration.task_persistence = history.capability();
        const scenario = try ReviewScenario.initConfigured(configuration, 2, .controlled, true);
        defer scenario.deinit();
        const control = &scenario.control;
        const task = control.testTask(scenario.task_id).?;
        const run = &task.durable.runs[0].?;
        fake_core.releaseControlled();
        var published = beginControlWait(&scenario.control);
        while (true) : (try published.next()) {
            if (run.terminal_publication.load(.acquire) == .published) break;
        }
        try std.testing.expectEqual(.published, run.terminal_publication.load(.acquire));
        const before_revision = control.revision;
        const before_phase = task_state.runPhase(run);
        const before_commits = history.commits;
        var snapshot: [512 * 1024]u8 = undefined;
        var workspaces: [1]product_control.WorkspaceProjection = undefined;
        switch (read) {
            .revision => _ = control.currentRevision(),
            .snapshot => _ = try control.writeAggregateFixture(&snapshot),
            .view => _ = try control.writeViewFixture(&snapshot, .{ .task_id = task.durable.id, .search = true, .search_query = "bounded" }),
            .workspace_catalog => _ = try control.workspaceCatalog(task.durable.workspace_id),
            .personal_catalog => _ = control.skillCatalog(),
            .task_catalog => _ = try control.taskCatalog(task.durable.id),
            .workspace_epoch => _ = try control.workspaceEpoch(task.durable.workspace_id),
            .workspace_kind => _ = try control.workspaceKind(task.durable.workspace_id),
            .task_workspace => _ = try control.taskWorkspaceId(task.durable.id),
            .permission_profile => _ = try control.taskPermissionProfile(task.durable.id),
            .permission_interaction => _ = try control.taskPermissionInteraction(task.durable.id),
            .binding_epoch => _ = try control.taskBindingEpoch(task.durable.id),
            .mcp_authority => _ = try control.taskMcpAuthority(task.durable.id),
            .workspace_projections => _ = try control.copyWorkspaceProjections(&workspaces),
            .schedule_epoch => _ = control.scheduledTaskEpoch(0) catch 0,
        }
        try std.testing.expectEqual(before_revision, control.revision);
        try std.testing.expectEqual(before_phase, task_state.runPhase(run));
        try std.testing.expectEqual(before_commits, history.commits);
        if (read == .view) try std.testing.expect(control.encoded_views.get(.{ .kind = .searchIndex, .limit = 1, .search_query = "bounded" }) != null);
        // Worker completion advances without a Renderer once Application
        // consumes its wake through the explicit Product event boundary.
        try control.drainAgentEvents();
        try std.testing.expect(run.event_stream_finalized);
        try std.testing.expectEqual(.completed, task_state.runPhase(run));
        if (read == .view) {
            try std.testing.expect(control.encoded_views.get(.{ .kind = .searchIndex, .limit = 1, .search_query = "bounded" }) == null);
            const finalized = try control.writeViewFixture(&snapshot, .{ .task_id = task.durable.id, .search = true, .search_query = "bounded" });
            var decoded = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, finalized, .{});
            defer decoded.deinit();
            const hits = decoded.value.object.get("searchIndex").?.object.get("results").?.array.items;
            try std.testing.expect(hits.len > 0);
            try std.testing.expect(for (hits) |hit| {
                if (std.mem.eql(u8, hit.object.get("kind").?.string, "instruction")) break true;
            } else false);
        }
    }
}

test "Task message acceptance synchronously submits ready text without duplicating owned input" {
    const scenario = try ReviewScenario.initForInput(.controlled);
    defer scenario.deinit();
    fake_core.adopt_input_before_receipt = true;
    const task = scenario.control.testTask(scenario.task_id).?;
    const run_id = task.runtime.active_run_id;
    const order_before = task.durable.recent_order;
    const accepted = try scenario.control.sendInput("accepted-ready", scenario.task_id, .{ .text = "new constraint fixture-secret" });
    try std.testing.expect(task.durable.recent_order > order_before);
    try std.testing.expectEqual(.accepted, accepted.outcome);
    try std.testing.expect(accepted.reason == null);
    try std.testing.expectEqual(@as(usize, 0), task.input_submissions.items.len);
    const record = &task.durable.runs[0].?.additional_inputs[0].?;
    try std.testing.expectEqualStrings("accepted-ready", record.submission.?.operationId());
    try std.testing.expectEqualStrings("new constraint fixture-secret", record.raw_text.?);
    try std.testing.expectEqual(@as(usize, record.raw_text.?.len), scenario.control.task_runtime.pending_input_bytes);
    try std.testing.expect(std.mem.indexOf(u8, record.text, "fixture-secret") == null);
    try std.testing.expectEqual(@as(u64, run_id), task.runtime.active_run_id);
    var output: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&output);
    try scenario.control.writeSendInputResult(&writer, accepted);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"outcome\":\"accepted\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "runId") == null);
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.pending_input_bytes);
    try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
}

test "Task message acceptance during title cleanup remains stoppable and preserves input after stop" {
    var configuration = productControlConfiguration();
    configuration.completion_factory = .{ .create_fn = fixture.createCompletion };
    const storage = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
    defer std.testing.allocator.free(storage);
    var history: TaskPersistenceProbe = .{ .storage = storage };
    configuration.task_persistence = history.capability();
    const scenario = try ReviewScenario.initConfigured(configuration, 2, .controlled, true);
    defer scenario.deinit();
    fake_core.setCompletionTitle("Generated task title");
    fake_core.controlNextCompletion();
    var title_released = false;
    defer if (!title_released) fake_core.releaseCompletion();
    fake_core.releaseControlled();
    fake_core.waitCompletionEntered();
    try waitControlSnapshot(&scenario.control, "\"terminal\":{\"outcome\":\"completed\"");
    const task = scenario.control.testTask(scenario.task_id).?;
    try std.testing.expect(task.runtime.active_operation == .none);
    try std.testing.expect(task.runtime.worker_leases.hasLive());
    try std.testing.expect(task.durable.runs[0].?.execution != null);
    var result = try scenario.control.sendInput("during-title", scenario.task_id, .{ .text = "cancel this pending message" });
    try std.testing.expectEqual(.accepted, result.outcome);
    try std.testing.expectEqual(@as(usize, 1), task.input_submissions.items.len);
    try std.testing.expectEqual(.waiting, task.input_submissions.items[0].state);
    try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
    try waitHistoryNeedle(&scenario.control, &history, "during-title");
    {
        const saved_bytes = try std.testing.allocator.dupe(u8, storage[0..history.len]);
        defer std.testing.allocator.free(saved_bytes);
        var restored_configuration = configuration;
        restored_configuration.task_persistence = history.capabilityRestored(saved_bytes);
        var restored = try product_control.Runtime.init(std.testing.allocator, std.testing.io, scenario.runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 2 }, restored_configuration);
        defer restored.deinit();
        const saved_task = restored.testTask(scenario.task_id).?;
        try std.testing.expectEqual(@as(usize, 1), saved_task.input_submissions.items.len);
        const record = saved_task.input_submissions.items[0];
        try std.testing.expectEqual(.interrupted, record.state);
        try std.testing.expect(record.payload == null and record.reason == null);
        try std.testing.expectEqualStrings("during-title", record.submission.operationId());
    }
    try scenario.control.stopTask(scenario.task_id);
    try std.testing.expectEqual(.cancelled, task.input_submissions.items[0].state);
    try std.testing.expect(task.input_submissions.items[0].payload == null);
    try waitHistoryNeedle(&scenario.control, &history, "\"state\":\"cancelled\"");
    try std.testing.expect(std.mem.indexOf(u8, storage[0..history.len], "continuation_cancelled") == null);
    result = try scenario.control.sendInput("after-stop", scenario.task_id, .{ .text = "preserve this new intent" });
    try std.testing.expectEqual(.accepted, result.outcome);
    try std.testing.expectEqual(.waiting, task.input_submissions.items[1].state);
    fake_core.expected_run_text = "preserve this new intent";
    fake_core.releaseCompletion();
    title_released = true;
    try settleInputScenario(scenario);
    var executions_released = beginControlWait(&scenario.control);
    while (true) : (try executions_released.next()) {
        try scenario.control.drainAgentEvents();
        if (task.durable.runs[0].?.execution == null and task.durable.runs[1].?.execution == null) break;
    }
    try std.testing.expectEqual(@as(usize, 2), fake_core.run_calls);
    try std.testing.expect(fake_core.run_text_matches);
    try std.testing.expectEqualStrings("after-stop", task.durable.runs[1].?.submission.?.operationId());
    try std.testing.expectEqual(@as(usize, 1), task.input_submissions.items.len);
    try std.testing.expectEqual(.cancelled, task.input_submissions.items[0].state);
}

test "Task message acceptance after active stop survives the stopped terminal" {
    const scenario = try ReviewScenario.initForInput(.controlled);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    // The first message is synchronously submitted. Stop cancels its
    // continuation, while the subsequent accepted message is a new intent.
    const first = try scenario.control.sendInput("before-active-stop", scenario.task_id, .{ .text = "old intent" });
    try std.testing.expectEqual(.accepted, first.outcome);
    try scenario.control.stopTask(scenario.task_id);
    const after = try scenario.control.sendInput("after-active-stop", scenario.task_id, .{ .text = "new intent after stop" });
    try std.testing.expectEqual(.accepted, after.outcome);
    fake_core.expected_run_text = "new intent after stop";
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    try std.testing.expectEqual(@as(usize, 2), fake_core.run_calls);
    try std.testing.expect(fake_core.run_text_matches);
    try std.testing.expectEqualStrings("after-active-stop", task.durable.runs[1].?.submission.?.operationId());
    try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.pending_input_bytes);
}

const ImageAdmissionProbe = struct {
    calls: usize = 0,
    released: usize = 0,
    available: bool = true,
    model: []const u8 = "image-a",
    secret: []const u8 = "run-image-secret-a",
    workspace_id: u64 = 0,
    workspace_epoch: u64 = 0,

    fn prepare(context: *anyopaque, authority: fixture.product_workspace.TaskAuthority) ?product_task.OwnedImageExecution {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.workspace_id = authority.id;
        self.workspace_epoch = authority.epoch;
        if (!self.available) return null;
        return .{
            .candidate = models_contract.OwnedMediaCandidate.copy(std.testing.allocator, .image, self.model, self.secret, 7) catch unreachable,
            .transport = .{ .perform_fn = imageHttp },
            .output = .{ .context = self, .commit_fn = output },
            .output_owner = self,
            .release_output_fn = release,
        };
    }
    fn release(context: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.released += 1;
    }
    fn imageHttp(_: ?*anyopaque, _: lifecycle.CompletionHttpRequest, _: *const lifecycle.CompletionCancellation, _: []u8) lifecycle.CompletionTransportError!lifecycle.CompletionTransportResponse {
        @panic("this Product lifecycle scenario must not execute image effects");
    }
    fn output(_: *anyopaque, _: []const u8, _: lifecycle.ImageGenerationFormat, _: *const lifecycle.ImageGenerationCancellation) lifecycle.ImageGenerationOutputResult {
        @panic("this Product lifecycle scenario must not execute image effects");
    }
};

/// Every history candidate the writer captures, read for one value.
const CapturedHistory = struct {
    secret: []const u8,
    commits: usize = 0,
    exposed: usize = 0,

    fn commit(context: ?*anyopaque, input: *product_task.history.Candidate) product_task.history.Commit {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        input.token = @splat(29);
        const bytes = product_task.history.encodeAlloc(std.testing.allocator, input.value, input.preserved, product_control.persistenceLimits(.{}, 16)) catch return .failed;
        defer std.testing.allocator.free(bytes);
        self.commits += 1;
        if (std.mem.indexOf(u8, bytes, self.secret) != null) self.exposed += 1;
        return .committed;
    }

    fn resolve(_: ?*anyopaque, _: product_task.history.CommitToken) product_task.history.Commit {
        return .committed;
    }

    fn capability(self: *@This()) product_task.history.Capability {
        return .{ .context = self, .enabled = true, .commit_fn = commit, .confirmed_commit_fn = commit, .resolve_commit_fn = resolve, .recover_fn = commit };
    }
};

/// Fails the main thread's next allocation once it is armed, and no other.
const OneFailure = struct {
    backing: std.mem.Allocator,
    main: std.Thread.Id,
    armed: std.atomic.Value(bool) = .init(false),

    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (std.Thread.getCurrentId() == self.main and self.armed.swap(false, .acq_rel)) return null;
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }
    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }
    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }
    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

/// A file delivery preparation that offers none and arms the allocation
/// failure: the Run preparation's next step (its instructions) cannot
/// allocate, so `gather_run_resources` is refused after the image's
/// credential was registered.
const RefuseAfterImage = struct {
    allocation: *OneFailure,
    fn prepare(context: *anyopaque, _: fixture.product_workspace.TaskAuthority) ?product_task.OwnedFileDelivery {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.allocation.armed.store(true, .release);
        return null;
    }
};

test "a credential the execution table registers is gone from every Task before the pass writes history or publishes" {
    // Three ways the execution table learns a credential for one Task's
    // Run: an image preparation; the binding candidate Models resolves; and
    // an image preparation after which the Run's resources are refused.
    const Path = enum { image, binding, image_refused };
    inline for ([_]Path{ .image, .binding, .image_refused }) |path| {
        const secret = switch (path) {
            .image => "late-image-secret",
            .binding => "late-binding-secret",
            .image_refused => "late-refused-secret",
        };
        fake_core.reset();
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 2 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var history: CapturedHistory = .{ .secret = secret };
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(root);
        var automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, root);
        defer automatic_root.deinit();
        var schedule_support: TestScheduleSupport = .{};
        var configuration = productControlConfiguration();
        configuration.task_persistence = history.capability();
        // A user home: a Run's instructions read its global file, so their
        // preparation allocates (the refused path fails it).
        configuration.directories.canonical_user_home = root;
        configuration.directories.testing_automatic_workspace_root = &automatic_root;
        configuration.schedule_timer = schedule_support.timer();
        configuration.schedule_persistence = schedule_support.persistence();
        configuration.schedule_notifier = schedule_support.notifier();
        var allocation: OneFailure = .{ .backing = std.testing.allocator, .main = std.Thread.getCurrentId() };
        var control = try product_control.Runtime.init(allocation.allocator(), std.testing.io, runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 2,
            .max_scheduled_tasks = 1,
            .max_runs_per_task = 2,
        }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        const first = try control.createTask(productControlTaskInput(), newTaskModelSelectionInput(&control, "fixture-model"));
        try waitInitialTaskCatalog(&control, first);
        try settleWorkspaceSkillQueries(&control, try control.taskWorkspaceId(first));
        const other = try control.createTask(productControlTaskInput(), newTaskModelSelectionInput(&control, "fixture-model"));
        try waitInitialTaskCatalog(&control, other);

        var image: ImageAdmissionProbe = .{ .secret = secret };
        var refusal: RefuseAfterImage = .{ .allocation = &allocation };
        switch (path) {
            .image => control.setImageRunPreparation(.{ .context = &image, .prepare_fn = ImageAdmissionProbe.prepare }),
            .image_refused => {
                control.setImageRunPreparation(.{ .context = &image, .prepare_fn = ImageAdmissionProbe.prepare });
                control.setFileDeliveryPreparation(.{ .context = &refusal, .prepare_fn = RefuseAfterImage.prepare });
            },
            .binding => {
                // Models now resolves the Task's model with a credential
                // nothing in Product knows yet; the Task's next Run binds it.
                try product_control.TestSupport.configureMetaskSourceWithCredential(&control, 2, secret);
                try std.testing.expect(control.testTask(first).?.durable.model_intent != null);
                control.testTask(first).?.runtime.execution().?.model_intent_revision = 0;
            },
        }
        defer control.setImageRunPreparation(null);
        defer control.setFileDeliveryPreparation(null);
        // Shown in the clear before anyone knew it was a credential: the
        // other Task's title, a record of history Product keeps for a Task
        // it no longer holds, and a scheduled plan's instructions.
        const plan = try control.createScheduledTask(.{
            .title = "Morning summary",
            .model_selection = newTaskModelSelectionInput(&control, "fixture-model"),
            .approval_mode = .manual,
            .input = "Use " ++ secret,
            .recurrence = .{ .once = .{ .at_unix_seconds = 2_000 } },
        });
        control.syncLifecycle();
        try std.testing.expect(!control.schedule.takeChanged());
        const schedule_commits = schedule_support.commits;
        try control.renameTask(other, "notes " ++ secret);
        try control.task_runtime.retainRecord(.{ .kind = .task, .id = 93, .order = 93, .payload = "{\"checkpoint_anchor\":\"none\",\"note\":\"" ++ secret ++ "\"}" });
        try std.testing.expect(std.mem.indexOf(u8, control.testTask(other).?.durable.title, secret) != null);

        const commits = history.commits;
        const exposed = history.exposed;
        switch (path) {
            .image, .binding => _ = try runPreparedTask(&control, first, .{ .text = "use the new credential" }),
            .image_refused => if (control.runTask(first, .{ .text = "use the new credential" })) |_|
                return error.TestUnexpectedResult
            else |err| switch (err) {
                // The catalog's worker wakes Control once it has loaded.
                error.CatalogLoading => {
                    var loaded = beginControlWait(&control);
                    while (true) : (try loaded.next()) {
                        try control.drainAgentEvents();
                        if (control.runTask(first, .{ .text = "use the new credential" })) |_|
                            return error.TestUnexpectedResult
                        else |retry| switch (retry) {
                            error.CatalogLoading => {},
                            error.OutOfMemory => break,
                            else => return retry,
                        }
                    }
                },
                error.OutOfMemory => {},
                else => return err,
            },
        }
        switch (path) {
            .image => try std.testing.expectEqual(@as(usize, 1), image.calls),
            .binding => {
                // The Run is on the binding Models resolved for it.
                const task = control.testTask(first).?;
                try std.testing.expectEqual(task.durable.model_intent.?.revision, task.runtime.execution().?.model_intent_revision);
            },
            .image_refused => {
                // The image was prepared and its credential registered;
                // then the Run's resources were refused and went back.
                try std.testing.expectEqual(@as(usize, 1), image.calls);
                try std.testing.expectEqual(@as(usize, 1), image.released);
                try std.testing.expect(control.testTask(first).?.durable.runs[0] == null);
                // The next history write is the first after the pass.
                try control.renameTask(first, "after the refusal");
            },
        }
        // The history written after the credential was registered (in the
        // same pass for a Run that started, at the next write otherwise):
        // without it, everywhere.
        try std.testing.expect(history.commits > commits);
        try std.testing.expectEqual(exposed, history.exposed);
        try std.testing.expect(std.mem.indexOf(u8, control.testTask(other).?.durable.title, secret) == null);
        for (control.task_runtime.retained.items) |record|
            try std.testing.expect(std.mem.indexOf(u8, record.payload, secret) == null);
        var snapshot: [256 * 1024]u8 = undefined;
        const encoded = try control.writeAggregateFixture(&snapshot);
        try std.testing.expect(std.mem.indexOf(u8, encoded, secret) == null);
        // The plan's durable instructions were scrubbed, and the pass
        // published that change, plan due times for waiting cards included,
        // before it returned.
        try std.testing.expect(schedule_support.commits > schedule_commits);
        try std.testing.expect(std.mem.indexOf(u8, control.schedule.store.find(plan).?.input.value, secret) == null);
        try std.testing.expect(!control.schedule.takeChanged());
        if (path != .image_refused) try waitTaskRunSettled(&control, first, 0);
    }
}

/// An allocator that keeps the blocks it is asked to free, filled with
/// `byte`, and frees them only at `deinit`: a read of freed memory reads
/// `byte`s, a second free of a block fails, and the backing allocator still
/// reports what was never freed.
const PoisonedFrees = struct {
    backing: std.mem.Allocator,
    byte: u8 = 'Q',
    mutex: std.Io.Mutex = .init,
    kept: std.ArrayList(Block) = .empty,

    const Block = struct { memory: []u8, alignment: std.mem.Alignment };

    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }
    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        // A moved block would free the old one behind this allocator.
        return null;
    }
    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        for (self.kept.items) |block| if (block.memory.ptr == memory.ptr) @panic("block freed twice");
        @memset(memory, self.byte);
        self.kept.append(self.backing, .{ .memory = memory, .alignment = alignment }) catch @panic("out of memory");
    }
    fn deinit(self: *@This()) void {
        for (self.kept.items) |block| self.backing.rawFree(block.memory, block.alignment, @returnAddress());
        self.kept.deinit(self.backing);
    }
};

test "a credential an approval change's restore learns reaches Schedule before the approval pass returns" {
    // A detached Task's approval change admits its restore in Control's
    // approval pass. Resolving the binding learns a credential nothing in
    // Product knew; the Schedule change that scrubbing it made is published
    // before the pass returns.
    const secret = "approval-restore-secret";
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 2 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, root);
    defer automatic_root.deinit();
    var schedule_support: TestScheduleSupport = .{};
    var checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, root);
    defer checkpoints.deinit();
    var history: TaskPersistenceProbe = .{};
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = root;
    configuration.directories.testing_automatic_workspace_root = &automatic_root;
    configuration.checkpoint_store = .{ .file_store = &checkpoints };
    configuration.task_persistence = history.capability();
    configuration.schedule_timer = schedule_support.timer();
    configuration.schedule_persistence = schedule_support.persistence();
    configuration.schedule_notifier = schedule_support.notifier();
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_scheduled_tasks = 1,
        .max_runs_per_task = 2,
    }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    const task_id = try control.createTask(productControlTaskInput(), newTaskModelSelectionInput(&control, "fixture-model"));
    try waitInitialTaskCatalog(&control, task_id);
    const plan = try control.createScheduledTask(.{
        .title = "Morning summary",
        .model_selection = newTaskModelSelectionInput(&control, "fixture-model"),
        .approval_mode = .manual,
        .input = "Use " ++ secret,
        .recurrence = .{ .once = .{ .at_unix_seconds = 2_000 } },
    });
    control.syncLifecycle();
    try std.testing.expect(!control.schedule.takeChanged());
    // The Task's Session is gone; Models now resolves the Task's model with
    // that credential.
    const task = control.testTask(task_id).?;
    try std.testing.expect(task.durable.model_intent != null);
    try std.testing.expect(try product_control.TestSupport.retryTaskSessionClose(&control, task_id));
    var detached = beginControlWait(&control);
    while (true) : (try detached.next()) {
        control.syncLifecycle();
        if (task.runtime.attachment == .detached and task.runtime.close_thread == null) break;
    }
    const schedule_commits = schedule_support.commits;
    try product_control.TestSupport.configureMetaskSourceWithCredential(&control, 2, secret);
    const target: product_task.ApprovalMode = if (try control.taskApprovalMode(task_id) == .auto_review) .manual else .auto_review;
    _ = try control.setApprovalMode(task_id, target, task.durable.binding_epoch, 1);
    // The change admitted its restore: its binding was resolved.
    try std.testing.expect(task.approval_change.?.recovery_attempt_id != null);
    // The plan's durable instructions were scrubbed, and that change was
    // published before the pass returned.
    try std.testing.expect(schedule_support.commits > schedule_commits);
    try std.testing.expect(std.mem.indexOf(u8, control.schedule.store.find(plan).?.input.value, secret) == null);
    try std.testing.expect(!control.schedule.takeChanged());
}

test "a restore's inputs refused after their key is registered hand the Tasks' scrub no freed key" {
    // The execution table registers the candidate's key and the driver hands
    // what it learned to every Task after the table returns. A refusal frees
    // the candidate on its way out, so the table may learn the key only once
    // nothing else can refuse.
    fake_core.reset();
    // Declared first, released last: Control frees into it until its end.
    var frees: PoisonedFrees = .{ .backing = std.testing.allocator };
    defer frees.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer checkpoints.deinit();
    var history: TaskPersistenceProbe = .{};
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = history.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoints };
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(frees.allocator(), std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1 }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    var input = productControlTaskInput();
    input.workspace_root = home;
    input.trust = .explicitly_trusted;
    const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    const task = control.testTask(task_id).?;
    try waitInitialTaskCatalog(&control, task_id);
    // Text a scrub with the freed key's bytes would remove.
    const poisoned = "notes " ++ "Q" ** 64;
    try control.renameTask(task_id, poisoned);
    const attempts_before = control.task_runtime.next_restore_attempt_id;
    // The gather's last step fails: no execution generation is left.
    control.execution_generations.last = std.math.maxInt(u64);
    const candidate = try models_contract.OwnedSourceCandidate.initOwned(
        frees.allocator(),
        .metask,
        .anthropic_messages,
        try frees.allocator().dupe(u8, "fixture-model"),
        try frees.allocator().dupe(u8, models_contract.metask_anthropic_messages_url),
        1,
        try frees.allocator().dupe(u8, "restore-candidate-secret"),
        "",
    );
    try std.testing.expect(candidate.input().projectedKey().len != 0);
    const outcome = product_control.TestSupport.executeTaskNeed(&control, .{
        .ticket = .{ .task_id = task_id, .unit = .input, .binding_epoch = task.durable.binding_epoch, .serial = 1 },
        .work = .{ .gather_restore_inputs = .{ .admit = .{
            .candidate = candidate,
            .captured = null,
            .workspace_id = task.durable.workspace_id,
            .workspace_epoch = task.durable.workspace_epoch,
            .source_execution_generation = task.durable.execution_generation,
            .recheck_mcp = false,
        } } },
    });
    try std.testing.expectEqual(@as(anyerror, error.ExecutionUnavailable), outcome.restore_inputs.refused);
    try std.testing.expectEqual(attempts_before, control.task_runtime.next_restore_attempt_id);
    // The pass handed every Task's scrub only keys it still held.
    try std.testing.expectEqualStrings(poisoned, task.durable.title);
}

test "MCP applying between a pass's facts and its restore reaches Task as MCP's refusal (D3)" {
    // The facts said MCP admitted restores; the apply started before the
    // execution table gathered the restore's inputs. The table asks again,
    // and Task gets MCP's own refusal, which a queued message waits on.
    fake_core.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer checkpoints.deinit();
    var history: TaskPersistenceProbe = .{};
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = history.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoints };
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 1 }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    var input = productControlTaskInput();
    input.workspace_root = home;
    input.trust = .explicitly_trusted;
    const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    const task = control.testTask(task_id).?;
    try waitInitialTaskCatalog(&control, task_id);
    try std.testing.expect(try product_control.TestSupport.retryTaskSessionClose(&control, task_id));
    var detached = beginControlWait(&control);
    while (true) : (try detached.next()) {
        try control.drainAgentEvents();
        if (task.runtime.attachment == .detached and task.runtime.close_thread == null) break;
    }

    runtime.sessions_mutex.lockUncancelable(std.testing.io);
    runtime.mcp_operation.phase = .apply;
    runtime.sessions_mutex.unlock(std.testing.io);
    defer {
        runtime.sessions_mutex.lockUncancelable(std.testing.io);
        runtime.mcp_operation.phase = .idle;
        runtime.sessions_mutex.unlock(std.testing.io);
    }
    const attempts_before = control.task_runtime.next_restore_attempt_id;
    const candidate = try models_contract.OwnedSourceCandidate.initOwned(
        std.testing.allocator,
        .metask,
        .anthropic_messages,
        try std.testing.allocator.dupe(u8, "fixture-model"),
        try std.testing.allocator.dupe(u8, models_contract.metask_anthropic_messages_url),
        1,
        try std.testing.allocator.dupe(u8, "fixture-secret"),
        "",
    );
    const outcome = product_control.TestSupport.executeTaskNeed(&control, .{
        .ticket = .{ .task_id = task_id, .unit = .input, .binding_epoch = task.durable.binding_epoch, .serial = 1 },
        .work = .{ .gather_restore_inputs = .{ .admit = .{
            .candidate = candidate,
            .captured = null,
            .workspace_id = task.durable.workspace_id,
            .workspace_epoch = task.durable.workspace_epoch,
            .source_execution_generation = task.durable.execution_generation,
            .recheck_mcp = true,
        } } },
    });
    try std.testing.expectEqual(@as(anyerror, error.McpRestoreBusy), outcome.restore_inputs.refused);
    // Nothing was gathered for a start: no restore started.
    try std.testing.expectEqual(attempts_before, control.task_runtime.next_restore_attempt_id);
    // And Task's disposition for it is to wait, as `startWaitingInput` does
    // when the facts already say so.
    const policy = product_task.testing.policy_module;
    try std.testing.expectEqual(task_state.InputWaitReason.session_recovering, policy.dispose(.queued_restore, policy.admissionError(error.McpRestoreBusy)).wait.?);
}

test "image permission review carries Host cost facts without trusting a same-named tool" {
    const cases = .{
        .{ "host", "GenerateImage", true },
        .{ "builtin", "GenerateImage", false },
        .{ "mcp", "GenerateImage", false },
        .{ "host", "OtherTool", false },
    };
    inline for (cases) |case| {
        fake_core.reset();
        fake_core.setNextPlan(.ui_wait);
        fake_core.permission_tool_namespace = case[0];
        fake_core.permission_tool_name = case[1];
        fake_core.permission_session_choices = false;
        fake_core.permission_arguments_json = "{\"prompt\":\"draw run-image-secret-a\"}";
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 1 }, productControlConfiguration());
        defer control.deinit();
        try installControlExecution(&control);
        var image: ImageAdmissionProbe = .{};
        control.setImageRunPreparation(.{ .context = &image, .prepare_fn = ImageAdmissionProbe.prepare });
        var input = productControlTaskInput();
        input.approval_mode = .manual;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        _ = try runPreparedTask(&control, task_id, .{ .text = "Draw without exposing run-image-secret-a or fixture-secret" });
        try waitControlSnapshot(&control, "\"currentRunPhase\":\"waiting_ui\"");
        _ = try control.task_runtime.testSetPermissionReviewDelegation(task_id, true);
        var prepared = (try control.task_runtime.preparePermissionReview(task_id, product_control.TestSupport.taskPermissionReviewText(&control))).?;
        defer prepared.deinit();
        try std.testing.expectEqualStrings(case[1], prepared.input.request.tool_name);
        try std.testing.expectEqual(case[2], std.mem.indexOf(u8, prepared.input.host.constraints, "may be charged") != null);
        try std.testing.expectEqual(case[2], std.mem.indexOf(u8, prepared.input.host.constraints, "do not automatically retry") != null);
        try std.testing.expect(std.mem.indexOf(u8, prepared.input.host.constraints, "Never create Session grants") != null);
        try std.testing.expect(std.mem.indexOf(u8, prepared.input.request.arguments_json, image.secret) == null);
        try std.testing.expect(std.mem.indexOf(u8, prepared.input.user_intent, image.secret) == null);
        try std.testing.expect(std.mem.indexOf(u8, prepared.input.user_intent, "fixture-secret") == null);
        try std.testing.expectEqual(@as(usize, 1), image.calls);
    }
}

test "image Run admission freezes per-Run input and retains scrub ownership through terminal event drain" {
    const scenario = try ReviewScenario.initConfigured(productControlConfiguration(), 4, .controlled, true);
    defer scenario.deinit();
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    var image: ImageAdmissionProbe = .{};
    scenario.control.setImageRunPreparation(.{ .context = &image, .prepare_fn = ImageAdmissionProbe.prepare });
    defer scenario.control.setImageRunPreparation(null);
    fake_core.rearmControlled();
    const id = try runPreparedTask(&scenario.control, scenario.task_id, .{ .text = "use run-image-secret-a safely" });
    try waitControlSnapshot(&scenario.control, "\"inputReady\":true");
    const task = scenario.control.testTask(scenario.task_id).?;
    const run = &task.durable.runs[1].?;
    try std.testing.expectEqual(@as(usize, 1), image.calls);
    try std.testing.expectEqual(task.durable.workspace_id, image.workspace_id);
    try std.testing.expectEqual(task.durable.workspace_epoch, image.workspace_epoch);
    try std.testing.expectEqualStrings("use *** safely", run.input.text.value);
    try std.testing.expect(run.input.text.redacted);
    try std.testing.expectEqualStrings("image-a", run.image_execution.?.input().binding.model);
    image.secret = "run-image-secret-b";
    image.model = "image-b";
    image.available = false;
    try std.testing.expectEqualStrings("run-image-secret-a", run.image_execution.?.input().binding.credential);
    try std.testing.expect(scenario.control.task_runtime.containsExecutionCredential("run-image-secret-a"));
    try std.testing.expectEqual(@as(usize, "run-image-secret-a".len), scenario.control.task_runtime.matchedExecutionCredentialPrefix("run-image-secret-a suffix"));
    try std.testing.expect(scenario.control.task_runtime.executionCredentialMayContinue("run-image-"));
    fake_core.releaseControlled();
    // Do not drain Agent events: worker completion alone must not erase the
    // credential needed to sanitize canonical events still in the pump.
    var released = beginControlWait(&scenario.control);
    while (true) : (try released.next()) {
        scenario.control.syncLifecycle();
        if (!task.runtime.worker_leases.hasLive()) break;
    }
    try std.testing.expect(!task.runtime.worker_leases.hasLive());
    try std.testing.expectEqual(@as(usize, 0), image.released);
    try std.testing.expect(run.image_execution != null);
    var event = try fixture.pumpEnvelope(scenario.task_id, id, "{\"text_chunk\":\"run-image-secret-a\"}");
    defer event.deinit();
    try scenario.control.applyEvent(&event);
    for ([_][]const u8{ run.assistant.list.items, run.output_segment.list.items, run.output_continued.list.items }) |bytes|
        try std.testing.expect(std.mem.indexOf(u8, bytes, "run-image-secret-a") == null);
    try settleInputScenario(scenario);
    try std.testing.expect(run.image_execution == null);
    try std.testing.expectEqual(@as(usize, 1), image.released);
    try std.testing.expect(!scenario.control.task_runtime.containsExecutionCredential("run-image-secret-a"));
    var snapshot: [128 * 1024]u8 = undefined;
    const encoded = try scenario.control.writeAggregateFixture(&snapshot);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "run-image-secret-a") == null);
    fake_core.rearmControlled();
    _ = try runPreparedTask(&scenario.control, scenario.task_id, .{ .text = "text remains available" });
    try waitControlSnapshot(&scenario.control, "\"inputReady\":true");
    try std.testing.expectEqual(@as(usize, 2), image.calls);
    try std.testing.expect(task.durable.runs[2].?.image_execution == null);
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    try std.testing.expectEqual(@as(usize, 1), image.released);
    try std.testing.expect(fake_core.image_tool_seen);
}

test "a follow-up's Skill step and the Run admission after it each give back their catalog offer" {
    // An interactive Task in a Workspace with Skills prepares its catalog
    // for the follow-up and again for the Run that follows in the same
    // pass: each offer is lent for its own `settle` and goes back after it.
    // The testing allocator fails the test on a leak.
    fake_core.reset();
    fake_core.input_enabled = true;
    fake_core.setNextPlan(.controlled);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const home = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var skill_enablement_store = try product_skill.enablement.FileStore.init(std.testing.io, home);
    defer skill_enablement_store.deinit();
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 3,
    }, .{
        .change_notifier = default_change_notifier,
        .directories = .{ .canonical_user_home = home },
        .skill_enablement = .{ .file_store = &skill_enablement_store },
    });
    defer control.deinit();
    try installControlExecution(&control);
    const workspace_id = try control.openWorkspace(productControlTaskInput());
    const catalog = try waitCatalogReady(&control, workspace_id);
    const task_id = try control.createTaskInWorkspace(workspace_id, try control.workspaceEpoch(workspace_id), try product_control.TestSupport.fixtureModelSelection(&control), catalog.revision, catalog.selection_revision, .{ .interactive = null });
    _ = try runPreparedTask(&control, task_id, .{ .text = "source for follow-up" });
    try waitControlSnapshot(&control, "\"inputReady\":true");
    const sent = try control.sendInput("skill-follow-up", task_id, .{ .text = "follow up" });
    try std.testing.expectEqual(.accepted, sent.outcome);
    fake_core.releaseControlled();
    const task = control.testTask(task_id).?;
    var next_settled = beginControlWait(&control);
    while (true) : (try next_settled.next()) {
        try control.drainAgentEvents();
        control.syncLifecycle();
        if (task.durable.runs[1]) |*run| if (task_state.terminalPayload(run) != null and
            task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
    }
    try std.testing.expectEqual(@as(?u64, task.durable.runs[1].?.id), task.durable.runs[0].?.additional_inputs[0].?.transferred_to_run_id);
}

test "image Run follow-up resolves the next configuration and admission rollback releases its owner" {
    const scenario = try ReviewScenario.initConfigured(productControlConfiguration(), 4, .controlled, true);
    defer scenario.deinit();
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    var image: ImageAdmissionProbe = .{};
    scenario.control.setImageRunPreparation(.{ .context = &image, .prepare_fn = ImageAdmissionProbe.prepare });
    defer scenario.control.setImageRunPreparation(null);
    try std.testing.expectError(error.InvalidRunInput, scenario.control.runTask(scenario.task_id, .{ .text = "\xff" }));
    try std.testing.expectEqual(@as(usize, 1), image.calls);
    try std.testing.expectEqual(@as(usize, 1), image.released);
    const task = scenario.control.testTask(scenario.task_id).?;
    try std.testing.expect(task.durable.runs[1] == null);
    fake_core.rearmControlled();
    _ = try runPreparedTask(&scenario.control, scenario.task_id, .{ .text = "source for follow-up" });
    try waitControlSnapshot(&scenario.control, "\"inputReady\":true");
    const sent = try scenario.control.sendInput("image-follow-up", scenario.task_id, .{ .text = "new instruction run-image-secret-a" });
    try std.testing.expectEqual(.accepted, sent.outcome);
    try std.testing.expect(std.mem.indexOf(u8, task.durable.runs[1].?.additional_inputs[0].?.text, "run-image-secret-a") == null);
    image.available = false;
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    // The source Run's image owner goes with its execution, which a pass
    // retires once the Run's last work has settled; the Task is idle before.
    var retired = beginControlWait(&scenario.control);
    while (true) : (try retired.next()) {
        try scenario.control.drainAgentEvents();
        if (task.durable.runs[1].?.execution == null) break;
    }
    try std.testing.expectEqual(@as(usize, 3), image.calls);
    try std.testing.expectEqual(@as(usize, 2), image.released);
    try std.testing.expect(task.durable.runs[1].?.image_execution == null);
    try std.testing.expect(task.durable.runs[2].?.image_execution == null);
    try std.testing.expectEqual(@as(?u64, task.durable.runs[2].?.id), task.durable.runs[1].?.additional_inputs[0].?.transferred_to_run_id);
    try std.testing.expect(fake_core.image_tool_seen);
}

test "image Run duplicate bearer ownership does not revoke the Renderer on admission completion or rejection" {
    for ([_]bool{ false, true }) |account_owned| {
        const scenario = try ReviewScenario.initConfigured(productControlConfiguration(), 4, .controlled, true);
        defer scenario.deinit();
        fake_core.releaseControlled();
        try settleInputScenario(scenario);
        const Account = struct {
            fn visit(_: *anyopaque, context: *anyopaque, callback: *const fn (*anyopaque, []const u8) std.mem.Allocator.Error!void) std.mem.Allocator.Error!void {
                try callback(context, "account-image-token");
            }
        };
        var image: ImageAdmissionProbe = .{ .secret = if (account_owned) "account-image-token" else "fixture-secret" };
        if (account_owned) scenario.control.setAccountProjectionCredentials(.{ .context = &image, .visit_fn = Account.visit });
        scenario.control.setImageRunPreparation(.{ .context = &image, .prepare_fn = ImageAdmissionProbe.prepare });
        defer scenario.control.setImageRunPreparation(null);
        const epoch = scenario.control.projectionSecurityEpoch();
        for (0..2) |index| {
            fake_core.rearmControlled();
            _ = try runPreparedTask(&scenario.control, scenario.task_id, .{ .text = "ordinary message with image capability" });
            try waitControlSnapshot(&scenario.control, "\"inputReady\":true");
            try std.testing.expectEqual(epoch, scenario.control.projectionSecurityEpoch());
            fake_core.releaseControlled();
            try settleInputScenario(scenario);
            // Product terminal may precede the last worker lease (for example the
            // automatic title). Observe the actual image-owner release boundary.
            var released = beginControlWait(&scenario.control);
            while (true) : (try released.next()) {
                try scenario.control.drainAgentEvents();
                if (image.released == index + 1) break;
            }
            try std.testing.expectEqual(index + 1, image.released);
            try std.testing.expectEqual(epoch, scenario.control.projectionSecurityEpoch());
        }
        try std.testing.expectEqual(@as(usize, 2), image.released);
        try std.testing.expectError(error.InvalidRunInput, scenario.control.runTask(scenario.task_id, .{ .text = "\xff" }));
        try std.testing.expectEqual(epoch, scenario.control.projectionSecurityEpoch());
        image.secret = "new-image-bearer";
        try std.testing.expectError(error.InvalidRunInput, scenario.control.runTask(scenario.task_id, .{ .text = "\xff" }));
        try std.testing.expectEqual(epoch + 1, scenario.control.projectionSecurityEpoch());
    }
}

test "built-in source replacement keeps canonical Task catalog pinned until explicit idle refresh" {
    const Source = struct {
        references: std.atomic.Value(usize) = .init(1),
        fn retain(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.references.fetchAdd(1, .monotonic);
            return true;
        }
        fn release(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(self.references.fetchSub(1, .acq_rel) > 1);
        }
        fn lifetime(self: *@This()) lifecycle.CatalogSourceLifetime {
            return .{ .context = self, .retain_fn = retain, .release_fn = release };
        }
    };
    fake_core.reset();
    var first: Source = .{};
    var second: Source = .{};
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const home = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    try temporary.dir.createDirPath(std.testing.io, "office-a");
    try temporary.dir.createDirPath(std.testing.io, "office-b");
    const root_a = try temporary.dir.realPathFileAlloc(std.testing.io, "office-a", std.testing.allocator);
    defer std.testing.allocator.free(root_a);
    const root_b = try temporary.dir.realPathFileAlloc(std.testing.io, "office-b", std.testing.allocator);
    defer std.testing.allocator.free(root_b);
    var enablement_store = try product_skill.enablement.FileStore.init(std.testing.io, home);
    defer enablement_store.deinit();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 1,
    }, .{
        .change_notifier = default_change_notifier,
        .directories = .{ .canonical_user_home = home },
        .skill_enablement = .{ .file_store = &enablement_store },
    });
    defer control.deinit();
    try installControlExecution(&control);
    try std.testing.expect(try control.replaceBuiltinSkillSource(.{ .root = root_a, .lifetime = first.lifetime() }));
    var input = productControlTaskInput();
    input.workspace_root = home;
    input.trust = .explicitly_trusted;
    const workspace = try control.openWorkspace(input);
    const catalog = try waitCatalogReady(&control, workspace);
    const task = try control.createTaskInWorkspace(workspace, try control.workspaceEpoch(workspace), try product_control.TestSupport.fixtureModelSelection(&control), catalog.revision, catalog.selection_revision, .{ .interactive = null });
    try settleWorkspaceSkillQueries(&control, workspace);
    try std.testing.expect(try control.replaceBuiltinSkillSource(.{ .root = root_b, .lifetime = second.lifetime() }));
    try settleWorkspaceSkillQueries(&control, workspace);
    // Both scope catalogs have switched. The original Session alone still
    // retains its original Core catalog and therefore the first source lifetime.
    try std.testing.expect(first.references.load(.acquire) > 1);
    try std.testing.expect(second.references.load(.acquire) > 1);
    try control.refreshTaskCatalog(task, try control.taskBindingEpoch(task));
    try std.testing.expectEqual(@as(usize, 1), first.references.load(.acquire));
    try std.testing.expect(second.references.load(.acquire) > 1);
    try std.testing.expectEqual(@as(usize, 1), (try control.taskCatalog(task)).skills.len);
}

const DeliveryAdmissionProbe = struct {
    calls: usize = 0,
    released: usize = 0,
    workspace_id: u64 = 0,
    workspace_epoch: u64 = 0,
    fn prepare(context: *anyopaque, authority: fixture.product_workspace.TaskAuthority) ?product_task.OwnedFileDelivery {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.workspace_id = authority.id;
        self.workspace_epoch = authority.epoch;
        return .{ .input = .{ .context = self, .inspect_fn = inspect }, .release_fn = release };
    }
    fn inspect(_: *anyopaque, _: []const u8, _: *const std.atomic.Value(bool)) lifecycle.FileDeliveryInspection {
        @panic("this admission lifecycle case must not read files");
    }
    fn release(context: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.released += 1;
    }
};

test "file delivery Run authority survives preparation changes until worker and event drain quiesce" {
    const scenario = try ReviewScenario.initConfigured(productControlConfiguration(), 4, .controlled, true);
    defer scenario.deinit();
    fake_core.releaseControlled();
    try settleInputScenario(scenario);
    var probe: DeliveryAdmissionProbe = .{};
    scenario.control.setFileDeliveryPreparation(.{ .context = &probe, .prepare_fn = DeliveryAdmissionProbe.prepare });
    defer scenario.control.setFileDeliveryPreparation(null);
    fake_core.rearmControlled();
    _ = try runPreparedTask(&scenario.control, scenario.task_id, .{ .text = "explicit file delivery" });
    try waitControlSnapshot(&scenario.control, "\"inputReady\":true");
    const task = scenario.control.testTask(scenario.task_id).?;
    const run = &task.durable.runs[1].?;
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(task.durable.workspace_id, probe.workspace_id);
    try std.testing.expectEqual(task.durable.workspace_epoch, probe.workspace_epoch);
    scenario.control.setFileDeliveryPreparation(null);
    try std.testing.expectEqual(@as(*anyopaque, &probe), run.file_delivery.?.input.context);
    fake_core.releaseControlled();
    var released = beginControlWait(&scenario.control);
    while (true) : (try released.next()) {
        scenario.control.syncLifecycle();
        if (!task.runtime.worker_leases.hasLive()) break;
    }
    try std.testing.expect(!task.runtime.worker_leases.hasLive());
    try std.testing.expectEqual(@as(usize, 0), probe.released);
    try std.testing.expect(run.file_delivery != null);
    try settleInputScenario(scenario);
    try std.testing.expect(run.file_delivery == null);
    try std.testing.expectEqual(@as(usize, 1), probe.released);
}

test "approval recovery waits for Session pressure and the MCP apply barrier" {
    try expectApprovalRecoveryWaitsForClose(false);
}

test "approval recovery waits for a requested Session close before its worker starts" {
    try expectApprovalRecoveryWaitsForClose(true);
}

// The pass that attaches the restored Session moves the change on to its
// mode commit; that takes the history job then, not on a later pass that
// nothing wakes. In the app a pass runs only on a wake, and the change used
// to stay in `mode_commit` until something else woke Control.
test "an approval change whose recovery opens a new Session commits its mode without another wake" {
    fake_core.reset();
    var wakes: ControlWakes = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer checkpoints.deinit();
    var history: TaskPersistenceProbe = .{};
    var configuration = productControlConfiguration();
    configuration.change_notifier = .{ .context = &wakes, .wake = ControlWakes.changed };
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = history.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoints };
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 1,
        .event_ready_notifier = .{ .context = &wakes, .notify_fn = ControlWakes.eventReady },
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
    }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    var input = productControlTaskInput();
    input.workspace_root = home;
    input.trust = .explicitly_trusted;
    input.approval_mode = .manual;
    const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    const task = control.testTask(task_id).?;
    try std.testing.expect(try product_control.TestSupport.retryTaskSessionClose(&control, task_id));
    var detached = wakes.begin();
    while (true) : (try detached.next()) {
        control.syncLifecycle();
        if (task.runtime.attachment == .detached and task.runtime.close_thread == null) break;
    }
    const revision = try control.setApprovalMode(task_id, .auto_review, task.durable.binding_epoch, 1);
    var attached_passes: usize = 0;
    var committed = wakes.begin();
    while (true) : (try committed.next()) {
        control.syncLifecycle();
        const change = task.approval_change orelse break;
        if (!task.runtime.hasAttachedSession()) continue;
        // Every pass that leaves the change with the restored Session on
        // has its mode commit in flight, which wakes Control when it ends.
        attached_passes += 1;
        try std.testing.expectEqual(.mode_commit, change.phase);
        try std.testing.expect(control.task_runtime.approvalJobFor(task_id));
    }
    try std.testing.expect(attached_passes != 0);
    try std.testing.expectEqual(.completed, task.approval_result.?.outcome);
    try std.testing.expectEqual(revision, task.durable.approval_revision);
    try std.testing.expectEqual(.auto_review, try control.taskApprovalMode(task_id));
    try std.testing.expect(task.runtime.hasAttachedSession());
}

fn expectApprovalRecoveryWaitsForClose(close_running_task: bool) !void {
    fake_core.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer checkpoints.deinit();
    var history: TaskPersistenceProbe = .{};
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = history.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoints };
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = if (close_running_task) 2 else 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = if (close_running_task) 3 else 2,
    }, configuration);
    defer control.deinit();
    defer fake_core.releaseControlled();
    try installControlExecution(&control);
    var input = productControlTaskInput();
    input.workspace_root = home;
    input.trust = .explicitly_trusted;
    input.approval_mode = .manual;
    const waiter_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    const waiter = control.testTask(waiter_id).?;
    try std.testing.expect(try product_control.TestSupport.retryTaskSessionClose(&control, waiter_id));
    var waiter_detached = beginControlWait(&control);
    while (true) : (try waiter_detached.next()) {
        control.syncLifecycle();
        if (waiter.runtime.attachment == .detached and waiter.runtime.close_thread == null) break;
    }
    const other_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    try waitInitialTaskCatalog(&control, other_id);
    const other = control.testTask(other_id).?;
    const destroyed = fake_core.session_destroyed;
    runtime.mcp_operation.phase = .apply;
    defer {
        runtime.mcp_operation.phase = .idle;
    }
    try std.testing.expectError(error.RecoveryUnavailable, control.restoreTaskConversation(waiter_id, waiter.durable.binding_epoch));
    try std.testing.expect(other.runtime.hasAttachedSession());
    try std.testing.expect(other.runtime.close_thread == null);
    try std.testing.expect(!other.runtime.close_requested);
    try std.testing.expectEqual(destroyed, fake_core.session_destroyed);

    runtime.mcp_operation.phase = .idle;
    const releasing = if (close_running_task) closing: {
        fake_core.setNextPlan(.controlled);
        const id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        try waitInitialTaskCatalog(&control, id);
        _ = try runPreparedTask(&control, id, .{ .text = "Hold the Session until its requested close can start." });
        try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");
        try std.testing.expect(try product_control.TestSupport.retryTaskSessionClose(&control, id));
        const task = control.testTask(id).?;
        try std.testing.expect(task.runtime.close_requested);
        try std.testing.expect(task.runtime.close_thread == null);
        break :closing task;
    } else other;
    const attempt_before = control.task_runtime.next_restore_attempt_id;
    const revision = try control.setApprovalMode(waiter_id, .auto_review, waiter.durable.binding_epoch, 1);
    try std.testing.expect(waiter.approval_change != null);
    try std.testing.expect(waiter.approval_result == null);
    if (close_running_task) {
        try std.testing.expect(releasing.runtime.close_requested);
        try std.testing.expect(releasing.runtime.close_thread == null);
        try std.testing.expect(other.runtime.hasAttachedSession());
        try std.testing.expect(other.runtime.close_thread == null);
    } else try std.testing.expect(other.runtime.close_thread != null);
    try std.testing.expectEqual(attempt_before, control.task_runtime.next_restore_attempt_id);

    runtime.sessions_mutex.lockUncancelable(std.testing.io);
    runtime.mcp_operation.phase = .apply;
    runtime.sessions_mutex.unlock(std.testing.io);
    if (close_running_task) fake_core.releaseControlled();
    var releasing_detached = beginControlWait(&control);
    while (true) : (try releasing_detached.next()) {
        if (close_running_task) try control.drainAgentEvents();
        control.syncLifecycle();
        if (releasing.runtime.attachment == .detached) break;
    }
    try std.testing.expect(waiter.approval_change != null);
    try std.testing.expectEqual(attempt_before, control.task_runtime.next_restore_attempt_id);

    runtime.mcp_operation.phase = .idle;
    var waiter_changed = beginControlWait(&control);
    while (true) : (try waiter_changed.next()) {
        control.syncLifecycle();
        if (waiter.approval_change == null) break;
    }
    try std.testing.expectEqual(.completed, waiter.approval_result.?.outcome);
    try std.testing.expectEqual(revision, waiter.durable.approval_revision);
    try std.testing.expectEqual(.auto_review, try control.taskApprovalMode(waiter_id));
    try std.testing.expectEqual(attempt_before + 1, control.task_runtime.next_restore_attempt_id);
}

test "a closing Session admits no approval history job of its Task" {
    try expectCloseAdmitsNoApprovalHistory(false);
}

test "a closing Session admits no readback of its Task's unknown approval write" {
    try expectCloseAdmitsNoApprovalHistory(true);
}

/// Removing a Workspace closes the Sessions of its Tasks whatever their
/// approval change is doing. A history job holds its Task's lease, and a closed
/// Session is released only once no lease is live.
fn expectCloseAdmitsNoApprovalHistory(readback: bool) !void {
    const Hold = struct {
        entered: fixture.Reached = .{},
        released: std.atomic.Value(bool) = .init(false),
        fn execute(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.entered.mark();
            while (!self.released.load(.acquire)) std.Thread.yield() catch {};
        }
        fn cancel(_: *anyopaque) void {}
        fn wait(self: *@This()) !void {
            try self.entered.wait();
        }
    };
    fake_core.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "writer", .default_dir);
    try tmp.dir.createDir(std.testing.io, "closing", .default_dir);
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    const writer_root = try tmp.dir.realPathFileAlloc(std.testing.io, "writer", std.testing.allocator);
    defer std.testing.allocator.free(writer_root);
    const closing_root = try tmp.dir.realPathFileAlloc(std.testing.io, "closing", std.testing.allocator);
    defer std.testing.allocator.free(closing_root);
    var history: TaskPersistenceProbe = .{};
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = history.capability();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 2 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 2,
    }, configuration);
    defer control.deinit();
    var first: Hold = .{};
    var later: Hold = .{};
    var close: Hold = .{};
    defer {
        first.released.store(true, .release);
        later.released.store(true, .release);
        close.released.store(true, .release);
    }
    try installControlExecution(&control);
    var input = productControlTaskInput();
    input.trust = .explicitly_trusted;
    input.approval_mode = .manual;
    input.workspace_root = writer_root;
    const writer_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    input.workspace_root = closing_root;
    const closing_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    try waitInitialTaskCatalog(&control, writer_id);
    try waitInitialTaskCatalog(&control, closing_id);
    const writer = control.testTask(writer_id).?;
    const closing = control.testTask(closing_id).?;
    const workspace_id = try control.taskWorkspaceId(closing_id);

    // The approval executor has one worker: each Hold keeps it while the test
    // arranges what the next lifecycle turn observes.
    try control.approval_executor.enqueue(.{ .identity = &first, .context = &first, .execute_fn = Hold.execute, .cancel_fn = Hold.cancel });
    try first.wait();
    if (readback) {
        // The closing Task's own write ends unknown. Its readback is asked for
        // while the Session is still closing.
        history.result = .outcome_unknown;
        history.store_on_outcome_unknown = true;
        _ = try control.setApprovalMode(closing_id, .auto_review, closing.durable.binding_epoch, 1);
        first.released.store(true, .release);
        var unknown = beginControlWait(&control);
        while (true) : (try unknown.next()) {
            control.syncLifecycle();
            if (closing.approval_change.?.phase == .outcome_unknown) break;
        }
        try control.approval_executor.enqueue(.{ .identity = &later, .context = &later, .execute_fn = Hold.execute, .cancel_fn = Hold.cancel });
        try later.wait();
        fake_core.lock();
        fake_core.session_destroy_probe = .{ .context = &close, .observe_fn = Hold.execute };
        fake_core.unlock();
        try control.removeWorkspace(workspace_id);
        try close.wait();
        try std.testing.expectEqual(.unavailable, control.recoverTaskHistory(control.currentRevision()));
        close.released.store(true, .release);
    } else {
        // The other Task owns the single history writer, so this one's write
        // waits while its Workspace is removed.
        _ = try control.setApprovalMode(writer_id, .auto_review, writer.durable.binding_epoch, 1);
        control.syncLifecycle();
        try std.testing.expect(control.task_runtime.approvalJobFor(writer_id));
        _ = try control.setApprovalMode(closing_id, .auto_review, closing.durable.binding_epoch, 1);
        control.syncLifecycle();
        try std.testing.expectEqual(.mode_commit, closing.approval_change.?.phase);
        try std.testing.expect(!control.task_runtime.approvalJobFor(closing_id));
        try control.approval_executor.enqueue(.{ .identity = &later, .context = &later, .execute_fn = Hold.execute, .cancel_fn = Hold.cancel });
        try control.removeWorkspace(workspace_id);
        first.released.store(true, .release);
        // The writer is free again and `later` keeps the next job queued.
        try later.wait();
    }
    var closed = beginControlWait(&control);
    while (true) : (try closed.next()) {
        if (closing.runtime.close_completion.load(.acquire) == .closed) break;
    }
    // One turn observes both the free writer and the finished close.
    control.syncLifecycle();
    try std.testing.expectEqual(.detached, std.meta.activeTag(closing.runtime.attachment));
    try std.testing.expect(closing.runtime.close_thread == null);
    later.released.store(true, .release);
    if (readback) {
        history.result = .committed;
        try std.testing.expectEqual(.outcome_unknown, control.recoverTaskHistory(control.currentRevision()));
    }
    var removed = beginControlWait(&control);
    while (true) : (try removed.next()) {
        control.syncLifecycle();
        if (closing.approval_change == null and control.task_runtime.workspaceRemovalState(workspace_id) == .ready) break;
    }
    try std.testing.expectEqual(.completed, closing.approval_result.?.outcome);
    try std.testing.expectEqual(.auto_review, try control.taskApprovalMode(closing_id));
}

// What an approval mode change comes to for each outcome of its confirmed
// write, and of the readback an unknown one waits for, pinned before PR 3
// (S5 of the Product owner refactor) moves the approval
// switch onto Task's protocol. A row that changes is an intended behavior
// change and is listed in that PR.
const approval_write_dispositions = struct {
    const Commit = product_task.history.Commit;
    const Row = struct {
        /// What the approval lane's confirmed write of the new mode returns.
        write: Commit,
        /// For an unknown write: what the user's "recover history" reads back
        /// once the writer's own readback stayed unknown.
        readback: ?Commit = null,
        outcome: @FieldType(task_state.ApprovalResult, "outcome"),
        reason: ?task_state.ApprovalFailureReason = null,
        /// The Task's committed approval revision and review delegation after.
        revision: u64,
        delegated: bool,
        /// The history writer's health after.
        health: product_task.history.Health,
    };
    const rows = [_]Row{
        .{ .write = .committed, .outcome = .completed, .revision = 2, .delegated = true, .health = .ready },
        .{ .write = .failed, .outcome = .failed, .reason = .persistence_failed, .revision = 1, .delegated = false, .health = .ready },
        .{ .write = .outcome_unknown, .readback = .committed, .outcome = .completed, .revision = 2, .delegated = true, .health = .ready },
        .{ .write = .outcome_unknown, .readback = .failed, .outcome = .failed, .reason = .persistence_failed, .revision = 1, .delegated = false, .health = .ready },
    };
};

test "Product ownership: approval mode outcomes by confirmed write are pinned (S5 table)" {
    for (approval_write_dispositions.rows) |row| {
        errdefer std.debug.print("approval write row {s} readback {?}\n", .{ @tagName(row.write), row.readback });
        fake_core.reset();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(home);
        var history: TaskPersistenceProbe = .{ .main_thread = std.Thread.getCurrentId() };
        var configuration = productControlConfiguration();
        configuration.directories.canonical_user_home = home;
        configuration.task_persistence = history.capability();
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_tasks = 1,
        }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        var input = productControlTaskInput();
        input.workspace_root = home;
        input.trust = .explicitly_trusted;
        input.approval_mode = .manual;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        try waitInitialTaskCatalog(&control, task_id);
        const task = control.testTask(task_id).?;
        // Review delegation keeps the Session's profile: the change's only
        // job is the confirmed write of the new mode.
        history.result = row.write;
        const main_commits = history.main_commits;
        try std.testing.expectEqual(@as(u64, 2), try control.setApprovalMode(task_id, .auto_review, task.durable.binding_epoch, 1));
        var written = beginControlWait(&control);
        while (true) : (try written.next()) {
            control.syncLifecycle();
            const change = task.approval_change orelse break;
            if (change.phase == .outcome_unknown and history.readbacks.load(.acquire) == 1 and
                !control.task_runtime.approvalHistoryWorkerActive()) break;
        }
        if (row.readback) |readback| {
            // The writer read the write back once by itself and it stayed
            // unknown; the user's "recover history" reads it back again.
            try std.testing.expect(task.approval_change.?.unknown_history != null);
            history.result = readback;
            history.store_on_outcome_unknown = readback == .committed;
            try std.testing.expectEqual(.outcome_unknown, control.recoverTaskHistory(control.currentRevision()));
            var decided = beginControlWait(&control);
            while (true) : (try decided.next()) {
                control.syncLifecycle();
                if (task.approval_change == null and !control.task_runtime.approvalHistoryWorkerActive()) break;
            }
            try std.testing.expectEqual(@as(usize, 2), history.readbacks.load(.acquire));
        } else try std.testing.expectEqual(@as(usize, 0), history.readbacks.load(.acquire));
        try std.testing.expectEqual(row.outcome, task.approval_result.?.outcome);
        try std.testing.expectEqual(row.reason, task.approval_result.?.reason);
        try std.testing.expectEqual(row.revision, task.durable.approval_revision);
        try std.testing.expectEqual(row.delegated, task.durable.permission_review_delegated);
        try std.testing.expectEqual(row.health, control.history_writer.health);
        // Only the approval lane wrote the change's confirmed record.
        try std.testing.expectEqual(main_commits, history.main_commits);
        try std.testing.expect(!task.runtime.worker_leases.hasLive());
    }
}

test "Session pressure never cancels busy work or automatically retries a failed close" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(1);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer checkpoints.deinit();
    const storage = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
    defer std.testing.allocator.free(storage);
    var history = TaskPersistenceProbe{ .storage = storage };
    var records: product_control.TestSupport.RunLog = .{ .only = .@"task.create_rejected" };
    var configuration = productControlConfiguration();
    configuration.log_sink = records.sink();
    configuration.run_clock.now_ms_fn = operationLogClock;
    configuration.directories.canonical_user_home = home;
    configuration.task_persistence = history.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoints };
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 3, .max_runs_per_task = 2 }, configuration);
    defer control.deinit();
    defer fake_core.releaseControlled();
    try installControlExecution(&control);
    var input = productControlTaskInput();
    input.workspace_root = home;
    input.trust = .explicitly_trusted;
    input.approval_mode = .manual;
    fake_core.setNextPlan(.controlled);
    const id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    try waitInitialTaskCatalog(&control, id);
    const run_id = try runPreparedTask(&control, id, .{ .text = "Keep this accepted work running." });
    try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");
    const task = control.testTask(id).?;
    try std.testing.expectError(error.SessionCapacity, control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control)));
    try records.expect(0, .@"task.create_rejected", .info, .{ .workspace_kind = "manual", .reason = "SessionCapacity", .origin = "internal" });
    try std.testing.expect(task.runtime.hasAttachedSession());
    try std.testing.expect(!task.runtime.cancel_requested);
    try std.testing.expectEqual(run_id, task.runtime.active_operation.run);
    fake_core.releaseControlled();
    try waitCheckpointRecord(&control, &history);
    var retired = beginControlWait(&control);
    while (true) : (try retired.next()) {
        control.syncLifecycle();
        if (task.durable.runs[0].?.execution == null) break;
    }
    // Terminal work still cannot be released while an artifact or continuation owns it.
    task.durable.runs[0].?.pending_file_change_artifacts = 1;
    try std.testing.expectError(error.SessionCapacity, control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control)));
    try std.testing.expect(task.runtime.hasAttachedSession());
    task.durable.runs[0].?.pending_file_change_artifacts = 0;
    task.durable.runs[0].?.input_continuation_pending = true;
    try std.testing.expect(control.task_runtime.idleReleaseRouteId(null) == null);
    task.durable.runs[0].?.input_continuation_pending = false;
    fake_core.forceNextSessionDestroyStatus(wire.STATUS_CORE_ERROR);
    try std.testing.expectError(error.SessionReleasing, control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control)));
    try records.expect(2, .@"task.create_rejected", .warn, .{ .workspace_kind = "manual", .reason = "SessionReleasing", .origin = "internal" });
    var close_failed = beginControlWait(&control);
    while (true) : (try close_failed.next()) {
        control.syncLifecycle();
        if (task.runtime.close_failed) break;
    }
    try std.testing.expect(task.runtime.hasClosingSession());
    try std.testing.expect(task.runtime.parked_capabilities != null);
    try std.testing.expectEqual(id, control.sessionReleaseFailureTaskId().?);
    const destroyed = fake_core.session_destroyed;
    for (0..8) |_| {
        try std.testing.expectError(error.SessionReleaseFailed, control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control)));
        control.syncLifecycle();
    }
    try std.testing.expectEqual(destroyed, fake_core.session_destroyed);
    try std.testing.expect(task.runtime.close_thread == null);
    try std.testing.expect(try product_control.TestSupport.retryTaskSessionClose(&control, id));
    var detached = beginControlWait(&control);
    while (true) : (try detached.next()) {
        control.syncLifecycle();
        if (task.runtime.attachment == .detached) break;
    }
    fake_core.setNextPlan(.controlled);
    const second = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    try waitInitialTaskCatalog(&control, second);
    _ = try runPreparedTask(&control, second, .{ .text = "Occupy the only live Session." });
    try waitControlSnapshot(&control, "\"currentRunPhase\":\"running\"");
    records = .{ .only = .@"input.failed" };
    try std.testing.expectEqual(.accepted, (try control.sendInput("busy-capacity", id, .{ .text = "Keep the unavailable draft." })).outcome);
    try std.testing.expectEqual(.session_capacity, task.input_submissions.items[0].reason.?);
    try records.expect(0, .@"input.failed", .info, .{ .task_id = id, .reason = "session_capacity", .origin = "internal" });
    try std.testing.expect(task.input_submissions.items[0].blocking_task_id == null);
    fake_core.releaseControlled();
    const other = control.testTask(second).?;
    var other_retired = beginControlWait(&control);
    while (true) : (try other_retired.next()) {
        try control.drainAgentEvents();
        control.syncLifecycle();
        if (other.durable.runs[0].?.execution == null) break;
    }
    fake_core.forceNextSessionDestroyStatus(wire.STATUS_CORE_ERROR);
    try std.testing.expectEqual(.accepted, (try control.sendInput("start-release", id, .{ .text = "Try releasing capacity." })).outcome);
    try std.testing.expectEqual(.session_releasing, task.input_submissions.items[1].reason.?);
    try records.expect(1, .@"input.failed", .warn, .{ .task_id = id, .reason = "session_releasing", .origin = "internal" });
    var other_close_failed = beginControlWait(&control);
    while (true) : (try other_close_failed.next()) {
        control.syncLifecycle();
        if (other.runtime.close_failed) break;
    }
    try std.testing.expectEqual(.accepted, (try control.sendInput("failed-release", id, .{ .text = "Keep the blocked draft." })).outcome);
    const failed = task.input_submissions.items[2];
    try std.testing.expectEqual(.failed, failed.state);
    try std.testing.expectEqual(.session_close_failed, failed.reason.?);
    try std.testing.expectEqual(second, failed.blocking_task_id.?);
    try std.testing.expectEqual(3, records.count);
    try records.expect(2, .@"input.failed", .@"error", .{ .task_id = id, .reason = "session_close_failed", .origin = "internal", .blocking_task_id = second });
    try std.testing.expect(failed.payload == null);
    try std.testing.expectEqual(run_id, task.durable.runs[0].?.id);
    try std.testing.expect(task.durable.runs[1] == null);
}

test "waiting ordinary attachment messages exhaust stock before payload and Stop restores it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    var store = try product_control.AttachmentFileStore.init(std.testing.io, std.testing.allocator, path_buffer[0..path_len]);
    defer store.deinit();
    var configuration = productControlConfiguration();
    configuration.attachment_store = &store;
    // A real Product Task and Core permission wait keep multimodal messages
    // waiting without inventing a second queue or altering execution admission.
    const scenario = try ReviewScenario.initWithConfiguration(configuration);
    defer scenario.deinit();
    const task = scenario.control.testTask(scenario.task_id).?;
    const count = product_control.attachment_record_capacity / 2;
    for (0..count) |index| {
        var descriptors: [2]product_control.AttachmentDescriptor = undefined;
        const ready = try scenario.control.stageAttachments(&.{ .{ .display_name = "a.pdf", .bytes = "x" }, .{ .display_name = "b.pdf", .bytes = "y" } }, &descriptors);
        const ids = [_]u64{ ready[0].id, ready[1].id };
        var operation: [64]u8 = undefined;
        const operation_id = try std.fmt.bufPrint(&operation, "queued-files-{d}", .{index});
        const result = try scenario.control.sendInput(operation_id, scenario.task_id, .{ .multimodal = .{ .text = "Inspect later", .attachment_ids = &ids } });
        try std.testing.expectEqual(.accepted, result.outcome);
        try std.testing.expectEqual(.waiting, task.input_submissions.items[index].state);
    }
    try std.testing.expectEqual(count, task.input_submissions.items.len);
    try std.testing.expect(scenario.control.task_runtime.pending_input_bytes < lifecycle.max_submitted_input_bytes);
    try std.testing.expectEqual(product_control.attachment_record_capacity, scenario.control.attachments.used_bytes);
    var output: [1]product_control.AttachmentDescriptor = undefined;
    try std.testing.expectError(error.StagingCapacity, scenario.control.stageAttachments(&.{.{ .display_name = "draft.txt", .bytes = "z" }}, &output));
    try scenario.control.stopTask(scenario.task_id);
    try std.testing.expectEqual(@as(usize, 0), scenario.control.task_runtime.pending_input_bytes);
    try std.testing.expectEqual(@as(usize, 0), scenario.control.attachments.used_bytes);
    for (task.input_submissions.items) |record| try std.testing.expectEqual(.cancelled, record.state);
    const ready = try scenario.control.stageAttachments(&.{.{ .display_name = "draft.txt", .bytes = "z" }}, &output);
    try std.testing.expect(try scenario.control.releaseAttachmentChecked(ready[0].id));
}

test "Task permission handoff reason is copied before cancellation invalidates the review" {
    const scenario = try ReviewScenario.init();
    defer scenario.deinit();
    var preparation = try scenario.prepare();
    defer preparation.deinit();
    var commit = ReviewCommit{};
    try std.testing.expect(!scenario.control.task_runtime.acceptPermissionReview(preparation.identity, reviewSuggestion(.needs_user, "Confirm this publication."), commit.effects(scenario)));
    const task = scenario.control.testTask(scenario.task_id).?;
    try std.testing.expectEqual(@as(usize, 0), task.durable.ui_history_count);
    try scenario.control.cancel(scenario.task_id, preparation.identity.run_id);
    const record = &task.durable.ui_history[0].?;
    try std.testing.expectEqual(.cancelled, record.state);
    try std.testing.expect(record.answered_by == null);
    try std.testing.expect(record.reviewReason() == null);
    try std.testing.expectEqual(.needs_user, record.review.?.outcome);
    try std.testing.expectEqualStrings("Confirm this publication.", record.review.?.reasonText().?);
}

test "each step a reviewer would deny in one Run reaches the person in turn, with its reason, and review goes on" {
    fake_core.reset();
    fake_core.repeated_permission_count = 3;
    fake_core.setNextPlan(.ui_wait_repeated);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var transport = ReviewerTransport{ .result = "{\"decision\":\"deny\",\"reason\":\"This effect needs confirmation.\"}" };
    transport.released.store(true, .release);
    var persistence = TaskPersistenceProbe{};
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capability();
    configuration.completion_factory = .{ .context = &transport, .create_fn = ReviewerTransport.create };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 1, .max_tasks = 1, .max_runs_per_task = 2 }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    var input = productControlTaskInput();
    input.approval_mode = .auto_review;
    const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    try waitInitialTaskCatalog(&control, task_id);
    try settleWorkspaceSkillQueries(&control, try control.taskWorkspaceId(task_id));
    const run_id = try runPreparedTask(&control, task_id, .{ .text = "Perform the bounded operation" });
    const task = control.testTask(task_id).?;
    const answers = [_]product_control.PermissionChoice{ .allow_once, .deny_once, .allow_once };
    var previous: u64 = 0;
    for (answers, 0..) |answer, step| {
        // The next request is reviewed, then handed over: never answered
        // for the person, and never left waiting on a review.
        var handed = beginControlWait(&control);
        while (true) : (try handed.next()) {
            try control.drainAgentEvents();
            if (task.runtime.pending_ui_request_id > previous and task.permissionReviewPhase() == .needs_user) break;
        }
        const request_id = task.runtime.pending_ui_request_id;
        try std.testing.expectEqual(step + 1, transport.calls.load(.acquire));
        try std.testing.expectEqual(step, task.durable.ui_history_count);
        try std.testing.expectEqual(.reviewer_concern, task.runtime.permission_review.cause);
        try std.testing.expectEqualStrings("This effect needs confirmation.", task.runtime.permission_review.reason[0..task.runtime.permission_review.reason_len]);
        try control.respondUi(task_id, run_id, request_id, .{ .permission = answer });
        previous = request_id;
    }
    fake_core.releaseControlled();
    try waitControlSnapshot(&control, "\"terminal\":{\"outcome\":\"completed\"");
    try std.testing.expectEqual(answers.len, transport.calls.load(.acquire));
    try std.testing.expectEqual(answers.len, task.durable.ui_history_count);
    // Each record is the person's answer to its own request, in order, and
    // keeps the reviewer's deny.
    var last: u64 = 0;
    for (answers, 0..) |answer, index| {
        const record = &task.durable.ui_history[index].?;
        try std.testing.expect(record.request_id > last);
        last = record.request_id;
        try std.testing.expectEqual(.user, record.answered_by.?);
        try std.testing.expectEqual(@as(task_state.UiRecordState, if (answer == .allow_once) .allowed_once else .denied), record.state);
        try std.testing.expectEqual(.deny, record.review.?.outcome);
        try std.testing.expectEqual(.reviewer_concern, record.review.?.cause.?);
        try std.testing.expectEqualStrings("This effect needs confirmation.", record.review.?.reasonText().?);
    }
    try std.testing.expectEqual(@as(u32, 0), task_state.findRun(task.durable.runs, run_id).?.permission_auto_allowed);
    try std.testing.expectEqual(answers.len, uiAnsweredCallbacks());
    try std.testing.expectEqual(.auto_review, try control.taskApprovalMode(task_id));
}

// #34: the user's instruction files reach a Run's Session before it starts.

const InstructionFiles = struct {
    tmp: std.testing.TmpDir,
    home: [:0]u8,
    workspace: [:0]u8,

    fn init() !InstructionFiles {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "home" ++ std.fs.path.sep_str ++ ".metawork");
        try tmp.dir.createDirPath(std.testing.io, "workspace");
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", std.testing.allocator);
        errdefer std.testing.allocator.free(home);
        const workspace = try tmp.dir.realPathFileAlloc(std.testing.io, "workspace", std.testing.allocator);
        return .{ .tmp = tmp, .home = home, .workspace = workspace };
    }

    fn deinit(self: *InstructionFiles) void {
        std.testing.allocator.free(self.home);
        std.testing.allocator.free(self.workspace);
        self.tmp.cleanup();
    }

    const global_path = "home" ++ std.fs.path.sep_str ++ ".metawork" ++ std.fs.path.sep_str ++ "AGENTS.md";
    const project_path = "workspace" ++ std.fs.path.sep_str ++ "AGENTS.md";

    fn write(self: *InstructionFiles, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }
};

fn liveFakeSession() *fixture.FakeSession {
    for (&fake_core.sessions) |*session| {
        if (session.in_use and !session.destroyed) return session;
    }
    unreachable;
}

fn instructionProfile() fixture.FakePromptProfile {
    const session = liveFakeSession();
    session.lock();
    defer session.unlock();
    return session.prompt_profile;
}

fn promptUpdates() usize {
    fake_core.lock();
    defer fake_core.unlock();
    return fake_core.prompt_updates;
}

/// Starts a Run and waits until the Task has nothing in flight.
fn runInstructionTurn(control: *product_control.Runtime, task_id: u64, text: []const u8) !*task_state.RunRecord {
    const run_id = try runPreparedTask(control, task_id, .{ .text = text });
    const task = control.testTask(task_id).?;
    var settled = beginControlWait(control);
    while (true) : (try settled.next()) {
        try control.drainAgentEvents();
        if (task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
    }
    const run = task_state.findRun(task.durable.runs, run_id).?;
    try std.testing.expectEqual(product_task.RunOutcome.completed, task_state.productTerminalFacts(run).?.outcome);
    return run;
}

test "a Run carries the user's instruction files, and a later Run replaces them only when a file changed" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var files = try InstructionFiles.init();
    defer files.deinit();
    try files.write(InstructionFiles.global_path, "Global rule.");
    try files.write(InstructionFiles.project_path, "Project rule.");
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = files.home;
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 4,
    }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    const task_id = try control.createTask(.{ .workspace_root = files.workspace, .trust = .explicitly_trusted }, try product_control.TestSupport.fixtureModelSelection(&control));
    // Creating the Session installs nothing of the user's.
    try std.testing.expectEqual(@as(usize, 0), promptUpdates());

    const first = try runInstructionTurn(&control, task_id, "first");
    try std.testing.expectEqual(@as(usize, 1), promptUpdates());
    const both = instructionProfile();
    const global = both.find("host:user-instructions-global").?;
    const project = both.find("host:user-instructions-project").?;
    try std.testing.expect(global < project);
    try std.testing.expect(std.mem.endsWith(u8, both.sectionText(global), "Global rule."));
    try std.testing.expect(std.mem.endsWith(u8, both.sectionText(project), "Project rule."));
    try std.testing.expect(std.mem.indexOf(u8, both.sectionText(project), files.workspace) != null);
    const used = first.instructions.?;
    try std.testing.expectEqual(task_state.product_instructions.State.applied, used.global.state);
    try std.testing.expectEqual(task_state.product_instructions.State.applied, used.project.?.state);
    try std.testing.expect(!used.global.truncated);

    // Nothing changed: no Core call, and the Run reports what its Session carries.
    const second = try runInstructionTurn(&control, task_id, "second");
    try std.testing.expectEqual(@as(usize, 1), promptUpdates());
    try std.testing.expectEqualDeep(used, second.instructions.?);

    // A changed file is installed before the next Run, and only that Run.
    try files.write(InstructionFiles.global_path, "Global rule, revised.");
    _ = try runInstructionTurn(&control, task_id, "third");
    try std.testing.expectEqual(@as(usize, 2), promptUpdates());
    const revised = instructionProfile();
    try std.testing.expect(std.mem.endsWith(u8, revised.sectionText(revised.find("host:user-instructions-global").?), "Global rule, revised."));

    // A removed file takes its section with it.
    try files.tmp.dir.deleteFile(std.testing.io, InstructionFiles.project_path);
    const fourth = try runInstructionTurn(&control, task_id, "fourth");
    try std.testing.expectEqual(@as(usize, 3), promptUpdates());
    try std.testing.expect(instructionProfile().find("host:user-instructions-project") == null);
    try std.testing.expectEqual(task_state.product_instructions.State.absent, fourth.instructions.?.project.?.state);
    try std.testing.expectEqual(task_state.product_instructions.State.applied, fourth.instructions.?.global.state);

    // The Run keeps the project file its preparation opened, gone or not,
    // and its view says the same.
    const opened = try std.fs.path.join(std.testing.allocator, &.{ files.workspace, "AGENTS.md" });
    defer std.testing.allocator.free(opened);
    try std.testing.expectEqualStrings(opened, fourth.instructions_project_path.?);
    var quoted_storage: [4096]u8 = undefined;
    var quoted: std.Io.Writer = .fixed(&quoted_storage);
    try std.json.Stringify.value(opened, .{}, &quoted);
    const expected = try std.fmt.allocPrint(std.testing.allocator, "\"instructions\":{{\"global\":{{\"state\":\"applied\",\"truncated\":false,\"reason\":null}},\"project\":{{\"path\":{s},\"state\":\"absent\",\"truncated\":false,\"reason\":null}}}}", .{quoted.buffered()});
    defer std.testing.allocator.free(expected);
    var output: [512 * 1024]u8 = undefined;
    const snapshot = try control.writeAggregateFixture(&output);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, expected) != null);
}

test "an instruction file that cannot be read or that Core refuses never stops a Run" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var files = try InstructionFiles.init();
    defer files.deinit();
    // A directory where the global file belongs, and a project file that is not text.
    try files.tmp.dir.createDirPath(std.testing.io, InstructionFiles.global_path);
    try files.write(InstructionFiles.project_path, "caf\xe9");
    var configuration = productControlConfiguration();
    var records: product_control.TestSupport.RunLog = .{ .only = .@"task.instructions_update_failed" };
    configuration.log_sink = records.sink();
    configuration.directories.canonical_user_home = files.home;
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 4,
    }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    const task_id = try control.createTask(.{ .workspace_root = files.workspace, .trust = .explicitly_trusted }, try product_control.TestSupport.fixtureModelSelection(&control));

    const unreadable = try runInstructionTurn(&control, task_id, "unreadable");
    // Nothing to carry and nothing carried: Core is not asked.
    try std.testing.expectEqual(@as(usize, 0), promptUpdates());
    try std.testing.expectEqual(task_state.product_instructions.Unreadable.not_regular_file, unreadable.instructions.?.global.reason.?);
    try std.testing.expectEqual(task_state.product_instructions.Unreadable.not_utf8, unreadable.instructions.?.project.?.reason.?);

    // Core refuses the project file only: the global one is still installed.
    try files.tmp.dir.deleteDir(std.testing.io, InstructionFiles.global_path);
    try files.write(InstructionFiles.global_path, "Global rule.");
    try files.write(InstructionFiles.project_path, "Project rule.");
    fake_core.lock();
    fake_core.prompt_reject_marker = "Project rule.";
    fake_core.unlock();
    const refused = try runInstructionTurn(&control, task_id, "refused");
    try std.testing.expectEqual(task_state.product_instructions.State.applied, refused.instructions.?.global.state);
    try std.testing.expectEqual(task_state.product_instructions.State.rejected, refused.instructions.?.project.?.state);
    try std.testing.expect(instructionProfile().find("host:user-instructions-global") != null);
    try std.testing.expect(instructionProfile().find("host:user-instructions-project") == null);
    fake_core.lock();
    fake_core.prompt_reject_marker = null;
    fake_core.unlock();

    // A Session that cannot be updated keeps what it had for this Run, and
    // the next Run tries again. Each file says what the Run has of it: the
    // earlier global text, and nothing of the project file Core had refused.
    try files.write(InstructionFiles.global_path, "Global rule, revised.");
    const kept = instructionProfile();
    fake_core.lock();
    fake_core.forced_prompt_status = wire.STATUS_OUT_OF_MEMORY;
    fake_core.unlock();
    const failed = try runInstructionTurn(&control, task_id, "update failed");
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"task.instructions_update_failed", .warn, .{ .task_id = task_id, .origin = "internal", .@"error" = "InstructionsUpdateFailed" });
    try std.testing.expectEqual(task_state.product_instructions.State.update_failed, failed.instructions.?.global.state);
    try std.testing.expectEqual(task_state.product_instructions.State.not_installed, failed.instructions.?.project.?.state);
    try std.testing.expect(std.meta.eql(kept, instructionProfile()));
    const retried = try runInstructionTurn(&control, task_id, "retried");
    try std.testing.expectEqual(task_state.product_instructions.State.applied, retried.instructions.?.global.state);
    try std.testing.expectEqual(task_state.product_instructions.State.applied, retried.instructions.?.project.?.state);
}

test "a working directory that is not explicitly trusted, and a scheduled Task, carry only the global file" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 2 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var files = try InstructionFiles.init();
    defer files.deinit();
    try files.write(InstructionFiles.global_path, "Global rule.");
    // Present, but this directory is only temporarily trusted.
    try files.write(InstructionFiles.project_path, "Project rule.");
    try files.tmp.dir.createDirPath(std.testing.io, "automatic");
    const automatic = try files.tmp.dir.realPathFileAlloc(std.testing.io, "automatic", std.testing.allocator);
    defer std.testing.allocator.free(automatic);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, automatic);
    defer automatic_root.deinit();
    var schedule_support: TestScheduleSupport = .{};
    var task_persistence: TaskPersistenceProbe = .{};
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 2,
        .max_scheduled_tasks = 1,
        .max_runs_per_task = 1,
    }, .{
        .change_notifier = default_change_notifier,
        .directories = .{ .canonical_user_home = files.home, .testing_automatic_workspace_root = &automatic_root },
        .schedule_timer = schedule_support.timer(),
        .schedule_persistence = schedule_support.persistence(),
        .schedule_notifier = schedule_support.notifier(),
        .task_persistence = task_persistence.capability(),
    });
    defer control.deinit();
    try installControlExecution(&control);

    const temporary_task = try control.createTask(.{ .workspace_root = files.workspace, .trust = .{ .temporary = files.workspace } }, try product_control.TestSupport.fixtureModelSelection(&control));
    const temporary = try runInstructionTurn(&control, temporary_task, "temporary");
    try std.testing.expect(temporary.instructions.?.project == null);
    try std.testing.expectEqual(task_state.product_instructions.State.applied, temporary.instructions.?.global.state);

    const schedule_id = try control.createScheduledTask(.{
        .title = "Instructions",
        .model_selection = try product_control.TestSupport.fixtureModelSelection(&control),
        .approval_mode = .manual,
        .input = "Scheduled turn",
        .recurrence = .{ .once = .{ .at_unix_seconds = 2_000 } },
    });
    const scheduled_task = try control.runScheduledTaskNow(schedule_id, 1);
    const task = control.testTask(scheduled_task).?;
    var settled = beginControlWait(&control);
    while (true) : (try settled.next()) {
        try control.drainAgentEvents();
        if (task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
    }
    const scheduled = task.durable.runs[0].?.instructions.?;
    try std.testing.expect(scheduled.project == null);
    try std.testing.expectEqual(task_state.product_instructions.State.applied, scheduled.global.state);
}

test "a lost Session fails only that turn, a busy one defers it, and later turns carry the instructions" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 2 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var files = try InstructionFiles.init();
    defer files.deinit();
    try files.write(InstructionFiles.global_path, "Global rule.");
    // Rebuilding a Session goes through Conversation recovery.
    var checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, files.home);
    defer checkpoints.deinit();
    const history = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
    defer std.testing.allocator.free(history);
    var persistence = TaskPersistenceProbe{ .storage = history };
    var configuration = productControlConfiguration();
    configuration.directories.canonical_user_home = files.home;
    configuration.task_persistence = persistence.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoints };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 4,
    }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    const task_id = try control.createTask(.{ .workspace_root = files.workspace, .trust = .explicitly_trusted }, try product_control.TestSupport.fixtureModelSelection(&control));
    const task = control.testTask(task_id).?;

    // Core loses the Session while installing: that turn cannot start on it.
    fake_core.lock();
    fake_core.forced_prompt_status = wire.STATUS_INVALID_STATE;
    fake_core.unlock();
    try std.testing.expectError(error.SessionPoisoned, runPreparedTask(&control, task_id, .{ .text = "lost" }));
    try std.testing.expectEqual(.session_poisoned, task.runtime.attached().?.health);
    // The ordinary close takes the poisoned Session away ...
    var detached = beginControlWait(&control);
    while (true) : (try detached.next()) {
        try control.drainAgentEvents();
        control.syncLifecycle();
        if (task.runtime.attachment == .detached and task.runtime.close_thread == null) break;
    }
    // ... and the next message rebuilds one, which installs the files again.
    _ = try control.restoreTaskConversation(task_id, task.durable.binding_epoch);
    var restored = beginControlWait(&control);
    while (true) : (try restored.next()) {
        try control.drainAgentEvents();
        control.syncLifecycle();
        if (task.runtime.attached() != null and task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
    }
    const recovered = try runInstructionTurn(&control, task_id, "recovered");
    try std.testing.expectEqual(task_state.product_instructions.State.applied, recovered.instructions.?.global.state);
    try std.testing.expect(instructionProfile().find("host:user-instructions-global") != null);

    // A Session that answers busy defers the turn rather than dropping the
    // files; the turn after installs them.
    try files.write(InstructionFiles.global_path, "Global rule, revised.");
    fake_core.lock();
    fake_core.forced_prompt_status = wire.STATUS_BUSY;
    fake_core.unlock();
    try std.testing.expectError(error.TaskBusy, runPreparedTask(&control, task_id, .{ .text = "busy" }));
    try std.testing.expectEqual(.available, task.runtime.attached().?.health);
    const after_busy = try runInstructionTurn(&control, task_id, "after busy");
    try std.testing.expectEqual(task_state.product_instructions.State.applied, after_busy.instructions.?.global.state);
    const profile = instructionProfile();
    try std.testing.expect(std.mem.endsWith(u8, profile.sectionText(profile.find("host:user-instructions-global").?), "Global rule, revised."));
}

// ---------------------------------------------------------------- PA §4.6
// Recovery as a transaction: one test for each transaction the owner plan
// names for PR 2b of the Product owner refactor (the
// recovery transactions), against `docs/product-architecture.md` §4.6. Each
// pins what Product does today; where that departs from the contract the
// test says so.

/// The history store for these tests. A confirmation from the approval lane
/// whose candidate carries `hold_epoch` for the Task waits until released,
/// then answers `result`; readbacks answer `readbacks` in order.
const HeldConfirmation = struct {
    probe: *TaskPersistenceProbe,
    main_thread: std.Thread.Id,
    /// Woken when a confirmation is held, which no worker reports.
    wake_loop: *fixture.LifecycleWakeLoop,
    task_id: u64 = 0,
    /// The binding epoch whose confirmation this holds: a restore's
    /// adoption, whose candidate carries the Task's next epoch. Zero holds
    /// none.
    hold_epoch: u64 = 0,
    result: product_task.history.Commit = .committed,
    readbacks: [2]product_task.history.Commit = .{ .committed, .committed },
    readback_count: std.atomic.Value(usize) = .init(0),
    worker_confirmations: std.atomic.Value(usize) = .init(0),
    entered: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    /// The held candidate's binding for the Task.
    held_generation: u64 = 0,
    held_anchor_epoch: ?u64 = null,

    fn ordinary(context: ?*anyopaque, input: *product_task.history.Candidate) product_task.history.Commit {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        return TaskPersistenceProbe.commit(self.probe, input);
    }

    fn confirmed(context: ?*anyopaque, input: *product_task.history.Candidate) product_task.history.Commit {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (std.Thread.getCurrentId() == self.main_thread) return TaskPersistenceProbe.commit(self.probe, input);
        _ = self.worker_confirmations.fetchAdd(1, .acq_rel);
        const task = for (input.value.tasks) |*task| {
            if (task.id == self.task_id) break task;
        } else return TaskPersistenceProbe.commit(self.probe, input);
        if (self.hold_epoch == 0 or task.binding.epoch != self.hold_epoch)
            return TaskPersistenceProbe.commit(self.probe, input);
        self.held_generation = task.binding.execution_generation;
        self.held_anchor_epoch = if (task.checkpoint) |checkpoint| checkpoint.anchor.binding_epoch else null;
        self.entered.store(true, .release);
        _ = fixture.LifecycleWakeLoop.wake(self.wake_loop);
        while (!self.released.load(.acquire)) std.Thread.yield() catch {};
        if (self.result == .committed) return TaskPersistenceProbe.commit(self.probe, input);
        input.token = @splat(23);
        return self.result;
    }

    fn resolve(context: ?*anyopaque, token: product_task.history.CommitToken) product_task.history.Commit {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        std.debug.assert(std.mem.eql(u8, &token, &(@as(product_task.history.CommitToken, @splat(23)))));
        const index = self.readback_count.fetchAdd(1, .acq_rel);
        return self.readbacks[@min(index, self.readbacks.len - 1)];
    }

    fn restore(context: ?*anyopaque) anyerror!?product_task.history.RecoveredState {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        return TaskPersistenceProbe.restoreFixture(self.probe);
    }

    fn capability(self: *@This()) product_task.history.Capability {
        return .{
            .context = self,
            .enabled = true,
            .commit_fn = ordinary,
            .confirmed_commit_fn = confirmed,
            .resolve_commit_fn = resolve,
            .recover_fn = ordinary,
        };
    }
};

/// A Task whose first Run left a checkpoint, on a Control whose Models has a
/// second connection the Task's intent can move to. Every wait is on
/// Control's own wakes.
const RecoveryContract = struct {
    tmp: std.testing.TmpDir,
    home: [:0]u8,
    checkpoints: product_task.checkpoint_store.FileStore,
    storage: []u8,
    persistence: TaskPersistenceProbe,
    held: HeldConfirmation,
    wake_loop: fixture.LifecycleWakeLoop,
    runtime: *lifecycle.Runtime,
    control: product_control.Runtime,
    control_live: bool,
    vault: TaskModelsVault,
    target: models_contract.CustomModelTestCommand,
    input: product_control.TaskCreateInput,
    limits: product_control.Limits,
    configuration: product_control.Configuration,
    history: ?[]u8 = null,

    const Options = struct { max_sessions: usize = 1, max_tasks: usize = 1 };

    fn init(self: *RecoveryContract, options: Options) !void {
        fake_core.reset();
        fake_core.setCheckpointGeneration(1);
        self.history = null;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.home = try self.tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        errdefer std.testing.allocator.free(self.home);
        self.checkpoints = try product_task.checkpoint_store.FileStore.init(std.testing.io, self.home);
        errdefer self.checkpoints.deinit();
        self.storage = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
        errdefer std.testing.allocator.free(self.storage);
        self.persistence = .{ .storage = self.storage };
        self.held = .{ .probe = &self.persistence, .main_thread = std.Thread.getCurrentId(), .wake_loop = &self.wake_loop };
        self.wake_loop = .{};
        self.vault = .{};
        self.configuration = productControlConfiguration();
        self.configuration.change_notifier = .{ .context = &self.wake_loop, .wake = fixture.LifecycleWakeLoop.wake };
        self.configuration.directories.canonical_user_home = self.home;
        self.configuration.task_persistence = self.held.capability();
        self.configuration.checkpoint_store = .{ .file_store = &self.checkpoints };
        self.runtime = try createTestComposition(.{
            .worker_count = 1,
            .queue_capacity = 2,
            .max_sessions = options.max_sessions,
            .event_ready_notifier = .{ .context = &self.wake_loop, .notify_fn = fixture.LifecycleWakeLoop.agentWake },
        });
        errdefer {
            shutdownTestComposition(self.runtime) catch unreachable;
            deinitTestComposition(self.runtime);
        }
        self.limits = .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = options.max_tasks, .max_runs_per_task = 3 };
        self.input = productControlTaskInput();
        self.input.workspace_root = self.home;
        self.input.trust = .explicitly_trusted;
        self.input.approval_mode = .manual;
        try self.start();
    }

    fn start(self: *RecoveryContract) !void {
        self.control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, self.runtime.runtimePort(), self.limits, self.configuration);
        self.control_live = true;
        errdefer self.stop();
        try self.control.startCustomProviders(self.home, self.vault.port());
        try installControlExecution(&self.control);
        installTwoModelCatalog(&self.control);
        self.target = try configureTaskRebindTarget(&self.control);
    }

    fn stop(self: *RecoveryContract) void {
        if (!self.control_live) return;
        self.control_live = false;
        self.control.stopCustomProviders();
        self.control.deinit();
    }

    /// Stops this Control and starts another on the history it wrote, as a
    /// relaunch does: every Task comes back detached.
    fn restart(self: *RecoveryContract) !void {
        self.history = try std.testing.allocator.dupe(u8, self.storage[0..self.persistence.len]);
        self.control.shutdownExecutor();
        self.stop();
        self.persistence.fixture_restore = self.history;
        self.configuration.task_persistence = self.held.capability();
        self.configuration.task_persistence.restore_fn = HeldConfirmation.restore;
        try self.start();
        try self.waitWorkspaceSkills(try self.control.openWorkspace(self.input));
    }

    fn deinit(self: *RecoveryContract) void {
        self.held.released.store(true, .release);
        fake_core.releaseControlledRestore();
        fake_core.releaseControlled();
        fake_core.lock();
        fake_core.session_destroy_probe = null;
        fake_core.unlock();
        self.stop();
        TaskModelsVault.delete(&self.vault, TaskModelsVault.slot) catch unreachable;
        shutdownTestComposition(self.runtime) catch unreachable;
        deinitTestComposition(self.runtime);
        if (self.history) |bytes| std.testing.allocator.free(bytes);
        std.testing.allocator.free(self.storage);
        self.checkpoints.deinit();
        std.testing.allocator.free(self.home);
        self.tmp.cleanup();
    }

    /// One pass for each wake until `done` holds.
    fn waitUntil(self: *RecoveryContract, context: anytype, comptime done: fn (@TypeOf(context)) bool) !void {
        var wait = self.wake_loop.begin();
        while (true) : (try wait.next()) {
            try self.wake_loop.drain(&self.control);
            if (done(context)) return;
        }
    }

    /// A Task with one finished Run and its checkpoint, idle, whose Core
    /// restore answers with that checkpoint's Conversation.
    fn historyTask(self: *RecoveryContract) !*task_state.Task {
        const id = try self.control.createTask(self.input, try product_control.TestSupport.fixtureModelSelection(&self.control));
        self.held.task_id = id;
        _ = try runPreparedTask(&self.control, id, .{ .text = "keep this original context" });
        const task = self.control.testTask(id).?;
        try self.waitUntil(task, struct {
            fn done(t: *task_state.Task) bool {
                return t.durable.checkpoint != null and t.durable.checkpoint_anchor == .available and
                    t.runtime.active_operation == .none and !t.runtime.worker_leases.hasLive();
            }
        }.done);
        try self.waitUntil(&self.persistence, struct {
            fn done(p: *TaskPersistenceProbe) bool {
                return p.len != 0 and std.mem.indexOf(u8, p.storage.?[0..p.len], "\"checkpoint_anchor\":\"available\"") != null;
            }
        }.done);
        fake_core.setRestoredLogicalId(task.durable.checkpoint.?.session.logical_session_id);
        fake_core.lock();
        fake_core.restore_last_run_id = 1;
        fake_core.unlock();
        return task;
    }

    /// Moves the Task's intent to the other connection's model.
    fn selectTarget(self: *RecoveryContract, task: *const task_state.Task) !u64 {
        const ready = self.control.modelsView().custom_providers[0];
        return self.control.selectTaskModel(task.durable.id, .{
            .expected_selection_revision = task.durable.model_intent.?.revision,
            .target = self.target.model,
            .expected_source_generation = ready.source_generation,
            .expected_catalog_generation = ready.catalog_generation,
        });
    }

    fn settled(task: *task_state.Task) bool {
        return task.runtime.restore_job == null;
    }

    fn firstInputLeftWaiting(task: *task_state.Task) bool {
        return task.input_submissions.items.len != 0 and task.input_submissions.items[0].state != .waiting;
    }

    /// Failed messages the Snapshot offers to send again, with `reason`.
    fn retryableFailures(self: *RecoveryContract, task_id: u64, reason: []const u8) !usize {
        const bytes = try std.testing.allocator.alloc(u8, 512 * 1024);
        defer std.testing.allocator.free(bytes);
        const snapshot = try self.control.writeAggregateFixture(bytes);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, snapshot, .{});
        defer parsed.deinit();
        var id_buffer: [24]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buffer, "{d}", .{task_id});
        var count: usize = 0;
        for (parsed.value.object.get("tasks").?.array.items) |item| {
            if (!std.mem.eql(u8, item.object.get("id").?.string, id)) continue;
            for (item.object.get("inputSubmissions").?.array.items) |record| {
                const fields = record.object;
                if (!std.mem.eql(u8, fields.get("state").?.string, "failed")) continue;
                const value = fields.get("reason").?;
                if (value != .string or !std.mem.eql(u8, value.string, reason)) continue;
                const retry = fields.get("retryAvailable") orelse continue;
                if (retry == .bool and retry.bool) count += 1;
            }
        }
        return count;
    }

    /// Passes until the target's restore is queued, then waits for the
    /// worker to enter the held Core restore, which wakes no one.
    fn waitRestoreEntered(self: *RecoveryContract, task: *task_state.Task) !void {
        try self.waitUntil(task, struct {
            fn done(t: *task_state.Task) bool {
                const job = t.runtime.restore_job orelse return false;
                const rebind = job.rebind orelse return true;
                return rebind.phase == .restoring_target;
            }
        }.done);
        fake_core.waitUntilRestoreEntered();
    }

    fn confirmationHeld(self: *RecoveryContract) bool {
        return self.held.entered.load(.acquire);
    }

    /// The Task's first Skill catalog has loaded or failed.
    fn waitCatalog(self: *RecoveryContract, task_id: u64) !void {
        const Wait = struct {
            control: *product_control.Runtime,
            id: u64,
            fn done(w: *const @This()) bool {
                const catalog = w.control.taskCatalog(w.id) catch return false;
                return catalog.availability != .loading;
            }
        };
        const wait: Wait = .{ .control = &self.control, .id = task_id };
        try self.waitUntil(&wait, Wait.done);
    }

    /// The Workspace's Skill discovery and catalog jobs have finished.
    fn waitWorkspaceSkills(self: *RecoveryContract, workspace_id: u64) !void {
        const Wait = struct {
            control: *product_control.Runtime,
            id: u64,
            fn done(w: *const @This()) bool {
                const epoch = w.control.workspaceEpoch(w.id) catch return false;
                const discovery = w.control.skill.workspaceSourceDiscovery(w.id, epoch);
                return !w.control.skill.hasWorkspaceJob(w.id) and w.control.skill.personal_job == null and
                    (discovery == null or !discovery.?.checking);
            }
        };
        const wait: Wait = .{ .control = &self.control, .id = workspace_id };
        try self.waitUntil(&wait, Wait.done);
    }

    /// Counts Core's Session destroys, the failed ones too.
    const DestroyCalls = struct {
        count: std.atomic.Value(usize) = .init(0),
        fn observe(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.count.fetchAdd(1, .acq_rel);
        }
        fn install(self: *@This()) void {
            fake_core.lock();
            defer fake_core.unlock();
            fake_core.session_destroy_probe = .{ .context = self, .observe_fn = observe };
        }
    };

    fn counter(comptime field: []const u8) usize {
        fake_core.lock();
        defer fake_core.unlock();
        return @field(fake_core, field);
    }

    const Projected = struct { recovery_available: bool, continuation_available: bool };

    /// What the Task projects about its Session continuing, from the
    /// Snapshot the Renderer reads.
    fn projected(self: *RecoveryContract, task_id: u64) !Projected {
        const bytes = try std.testing.allocator.alloc(u8, 512 * 1024);
        defer std.testing.allocator.free(bytes);
        const snapshot = try self.control.writeAggregateFixture(bytes);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, snapshot, .{});
        defer parsed.deinit();
        var id_buffer: [24]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buffer, "{d}", .{task_id});
        for (parsed.value.object.get("tasks").?.array.items) |item| {
            const task = item.object;
            if (!std.mem.eql(u8, task.get("id").?.string, id)) continue;
            return .{
                .recovery_available = task.get("continuationRecoveryAvailable").?.bool,
                .continuation_available = task.get("continuationAvailable").?.bool,
            };
        }
        return error.TaskNotProjected;
    }
};

test "an explicit Run whose rebind meets MCP applying gets MCP's refusal and keeps its Session (D3)" {
    var c: RecoveryContract = undefined;
    try c.init(.{});
    defer c.deinit();
    const task = try c.historyTask();
    _ = try c.selectTarget(task);
    const session = task.runtime.attachedConst().?.binding.route_id;
    var destroys: RecoveryContract.DestroyCalls = .{};
    destroys.install();
    const exports = RecoveryContract.counter("checkpoint_exports");
    const restores = RecoveryContract.counter("checkpoint_restores");
    c.runtime.sessions_mutex.lockUncancelable(std.testing.io);
    c.runtime.mcp_operation.phase = .apply;
    c.runtime.sessions_mutex.unlock(std.testing.io);
    defer {
        c.runtime.sessions_mutex.lockUncancelable(std.testing.io);
        c.runtime.mcp_operation.phase = .idle;
        c.runtime.sessions_mutex.unlock(std.testing.io);
    }
    // The Run needs the Task's intent rebound; MCP holds restores back. The
    // command gets MCP's own refusal before anything of the rebind starts.
    try std.testing.expectError(error.McpRestoreBusy, c.control.runTask(task.durable.id, .{ .text = "on the other model" }));
    try std.testing.expect(task.runtime.restore_job == null);
    try std.testing.expectEqual(.attached, std.meta.activeTag(task.runtime.attachment));
    try std.testing.expectEqual(session, task.runtime.attachedConst().?.binding.route_id);
    try std.testing.expectEqual(exports, RecoveryContract.counter("checkpoint_exports"));
    try std.testing.expectEqual(restores, RecoveryContract.counter("checkpoint_restores"));
    try std.testing.expectEqual(@as(usize, 0), destroys.count.load(.acquire));
}

test "recovery contract: a restore runs on the inputs it froze at admission (PA §4.6)" {
    var c: RecoveryContract = undefined;
    try c.init(.{});
    defer c.deinit();
    const task = try c.historyTask();
    const revision = try c.selectTarget(task);
    const source_generation = task.durable.execution_generation;
    fake_core.armControlledRestore();
    _ = try c.control.restoreTaskConversation(task.durable.id, task.durable.binding_epoch);
    const job = task.runtime.restore_job.?;
    // Admission froze the whole source and target authority as owned values.
    try std.testing.expectEqualStrings(c.home, job.attempt.workspace.canonical_root);
    try std.testing.expect(job.attempt.workspace.canonical_root.ptr != task.durable.workspace_root.ptr);
    try std.testing.expectEqualStrings("other-model", job.attempt.task_model);
    try std.testing.expectEqualStrings("other-secret", job.attempt.execution.secret);
    try std.testing.expectEqual(source_generation, job.attempt.source_execution_generation);
    try std.testing.expect(job.attempt.target_execution_generation > source_generation);
    try std.testing.expectEqual(revision, job.attempt.execution.model_intent_revision);
    try std.testing.expect(job.rebind.?.capabilities != null);
    try c.waitRestoreEntered(task);
    // While the worker restores, Product neither asks Skill for a catalog
    // nor builds an MCP selection for it.
    const queries = RecoveryContract.counter("catalog_queries");
    const mcp_updates = RecoveryContract.counter("mcp_updates");
    fake_core.releaseControlledRestore();
    try c.waitUntil(task, RecoveryContract.settled);
    try std.testing.expectEqual(queries, RecoveryContract.counter("catalog_queries"));
    try std.testing.expectEqual(mcp_updates, RecoveryContract.counter("mcp_updates"));
    try std.testing.expect(task.runtime.last_restore_failure == null);
    try std.testing.expectEqualStrings("other-model", task.durable.execution_model);
}

test "recovery contract: one failed attempt ends the restore, never retried or replayed (PA §4.6)" {
    var c: RecoveryContract = undefined;
    try c.init(.{});
    defer c.deinit();
    const task_id = (try c.historyTask()).durable.id;
    _ = try c.selectTarget(c.control.testTask(task_id).?);
    try c.restart();
    const task = c.control.testTask(task_id).?;
    try std.testing.expectEqual(.detached, std.meta.activeTag(task.runtime.attachment));
    const epoch = task.durable.binding_epoch;
    const generation = task.durable.execution_generation;
    const runs = RecoveryContract.counter("run_calls");
    const restores = RecoveryContract.counter("checkpoint_restores");
    // AgentCore fails the restore: that is the attempt's result.
    fake_core.forceNextCheckpointRestoreStatus(wire.STATUS_CORE_ERROR);
    fake_core.armControlledRestore();
    _ = try c.control.restoreTaskConversation(task_id, epoch);
    fake_core.waitUntilRestoreEntered();
    // A message arrives while it restores; it waits for the Session.
    try std.testing.expectEqual(.accepted, (try c.control.sendInput("during-restore", task_id, .{ .text = "Send this once the Session is back." })).outcome);
    try std.testing.expectEqual(.waiting, task.input_submissions.items[0].state);
    fake_core.releaseControlledRestore();
    try c.waitUntil(task, RecoveryContract.settled);
    try c.waitUntil(task, RecoveryContract.firstInputLeftWaiting);
    try std.testing.expect(task.runtime.last_restore_failure != null);
    // The message does not start a restore of its own: it fails as a
    // capped preparation does, and the user can send it again.
    try std.testing.expectEqual(.failed, task.input_submissions.items[0].state);
    try std.testing.expectEqual(task_state.SendInputReason.binding_unavailable, task.input_submissions.items[0].reason.?);
    try std.testing.expectEqual(@as(usize, 1), try c.retryableFailures(task_id, "binding_unavailable"));
    try std.testing.expectEqual(.detached, std.meta.activeTag(task.runtime.attachment));
    try std.testing.expectEqual(epoch, task.durable.binding_epoch);
    try std.testing.expectEqual(generation, task.durable.execution_generation);
    try std.testing.expectEqualStrings("other-model", task.durable.model_intent.?.model_id);
    try std.testing.expectEqual(restores + 1, RecoveryContract.counter("checkpoint_restores"));
    // Later passes restart nothing and replay no input.
    for (0..8) |_| c.control.syncLifecycle();
    try std.testing.expectEqual(restores + 1, RecoveryContract.counter("checkpoint_restores"));
    try std.testing.expectEqual(runs, RecoveryContract.counter("run_calls"));
    try std.testing.expect(task.runtime.restore_job == null);
    const projection = try c.projected(task_id);
    try std.testing.expect(projection.recovery_available);
    try std.testing.expect(!projection.continuation_available);
}

test "recovery contract: a candidate is revalidated and adopted through one confirmed write (PA §4.6)" {
    var c: RecoveryContract = undefined;
    try c.init(.{});
    defer c.deinit();
    const task = try c.historyTask();
    _ = try c.selectTarget(task);
    const epoch = task.durable.binding_epoch;
    const generation = task.durable.execution_generation;
    c.held.hold_epoch = epoch + 1;
    _ = try c.control.restoreTaskConversation(task.durable.id, epoch);
    const target_generation = task.runtime.restore_job.?.attempt.target_execution_generation;
    try c.waitUntil(&c, RecoveryContract.confirmationHeld);
    // One transaction carries the next binding, its generation and the
    // checkpoint anchor together.
    try std.testing.expectEqual(target_generation, c.held.held_generation);
    try std.testing.expectEqual(epoch + 1, c.held.held_anchor_epoch.?);
    // While it is pending the old binding stands, the candidate and its
    // lease are kept, and nothing executable is published.
    for (0..4) |_| c.control.syncLifecycle();
    const job = task.runtime.restore_job.?;
    try std.testing.expectEqual(.pending, job.binding_commit);
    try std.testing.expectEqual(.candidate, std.meta.activeTag(job.outcome));
    try std.testing.expect(task.runtime.worker_leases.hasLive());
    try std.testing.expectEqual(epoch, task.durable.binding_epoch);
    try std.testing.expectEqual(generation, task.durable.execution_generation);
    try std.testing.expect(!task.runtime.hasAttachedSession());
    try std.testing.expect(!(try c.projected(task.durable.id)).continuation_available);
    c.held.released.store(true, .release);
    try c.waitUntil(task, RecoveryContract.settled);
    try std.testing.expect(task.runtime.last_restore_failure == null);
    try std.testing.expect(task.runtime.hasAttachedSession());
    try std.testing.expectEqual(epoch + 1, task.durable.binding_epoch);
    try std.testing.expectEqual(target_generation, task.durable.execution_generation);
    try std.testing.expectEqual(epoch + 1, task.durable.checkpoint.?.anchor.binding_epoch);
    try std.testing.expect((try c.projected(task.durable.id)).continuation_available);
}

test "recovery contract: a candidate that fails revalidation is destroyed and never adopted (PA §4.6)" {
    var c: RecoveryContract = undefined;
    try c.init(.{});
    defer c.deinit();
    const task = try c.historyTask();
    const revision = try c.selectTarget(task);
    const epoch = task.durable.binding_epoch;
    const generation = task.durable.execution_generation;
    // An adoption's confirmed write carries the Task's next epoch: noted,
    // never held.
    c.held.hold_epoch = epoch + 1;
    c.held.released.store(true, .release);
    fake_core.armControlledRestore();
    const attempt = try c.control.restoreTaskConversation(task.durable.id, epoch);
    try c.waitRestoreEntered(task);
    // Models changes the target connection's catalog while it restores: the
    // candidate the worker returns no longer matches the target it froze.
    _ = try configureTaskRebindModel(&c.control, "third-model");
    fake_core.releaseControlledRestore();
    const Ended = struct {
        task: *task_state.Task,
        attempt: u64,
        fn done(e: *const @This()) bool {
            const job = e.task.runtime.restore_job orelse return true;
            return job.attempt.attempt_id != e.attempt;
        }
    };
    const ended: Ended = .{ .task = task, .attempt = attempt };
    try c.waitUntil(&ended, Ended.done);
    try c.waitUntil(task, RecoveryContract.settled);
    // The main thread's revalidation rejected it: no adoption was written,
    // the binding and its generation stand, and the original configuration
    // came back once.
    try std.testing.expect(!c.held.entered.load(.acquire));
    try std.testing.expectEqual(epoch, task.durable.binding_epoch);
    try std.testing.expectEqual(generation, task.durable.execution_generation);
    try std.testing.expectEqual(@as(usize, 2), RecoveryContract.counter("checkpoint_restores"));
    try std.testing.expect(task.runtime.hasAttachedSession());
    try std.testing.expectEqualStrings("fixture-model", task.durable.execution_model);
    try std.testing.expectEqualStrings("other-model", task.durable.model_intent.?.model_id);
    try std.testing.expectEqual(revision, task.durable.model_intent.?.revision);
    try std.testing.expect(task.runtime.last_restore_failure != null);
}

test "recovery contract: an unknown adoption freezes history until a readback, never a retry (PA §4.6)" {
    var c: RecoveryContract = undefined;
    try c.init(.{});
    defer c.deinit();
    const task = try c.historyTask();
    _ = try c.selectTarget(task);
    const epoch = task.durable.binding_epoch;
    c.held.hold_epoch = epoch + 1;
    c.held.result = .outcome_unknown;
    // The writer's own readback finds nothing; the next one finds the
    // candidate.
    c.held.readbacks = .{ .outcome_unknown, .committed };
    _ = try c.control.restoreTaskConversation(task.durable.id, epoch);
    try c.waitUntil(&c, RecoveryContract.confirmationHeld);
    c.held.released.store(true, .release);
    // The writer reads the unknown adoption back once by itself, on the
    // approval lane, and it stays unknown.
    var readback_wait = c.wake_loop.begin();
    while (true) : (try readback_wait.next()) {
        try c.wake_loop.drain(&c.control);
        if (c.held.readback_count.load(.acquire) == 1 and !c.control.task_runtime.approvalHistoryWorkerActive()) break;
    }
    while (c.wake_loop.pending.load(.acquire) != 0) try c.wake_loop.drain(&c.control);
    const confirmations = c.held.worker_confirmations.load(.acquire);
    const commits = c.persistence.commits;
    for (0..4) |_| c.control.syncLifecycle();
    const job = task.runtime.restore_job.?;
    try std.testing.expectEqual(.outcome_unknown, job.binding_commit);
    try std.testing.expectEqual(.candidate, std.meta.activeTag(job.outcome));
    try std.testing.expect(task.runtime.worker_leases.hasLive());
    try std.testing.expectEqual(epoch, task.durable.binding_epoch);
    try std.testing.expect(!task.runtime.hasAttachedSession());
    try std.testing.expectEqual(.outcome_unknown, c.control.history_writer.health);
    // Frozen: no other write, no second adoption write, no guess.
    try std.testing.expectEqual(confirmations, c.held.worker_confirmations.load(.acquire));
    try std.testing.expectEqual(commits, c.persistence.commits);
    try std.testing.expectEqual(@as(usize, 1), c.held.readback_count.load(.acquire));
    // "Recover history" reads it back; only a readback settles it.
    try std.testing.expectEqual(.outcome_unknown, c.control.recoverTaskHistory(c.control.currentRevision()));
    try c.waitUntil(task, RecoveryContract.settled);
    try std.testing.expectEqual(@as(usize, 2), c.held.readback_count.load(.acquire));
    try std.testing.expectEqual(confirmations, c.held.worker_confirmations.load(.acquire));
    try std.testing.expect(task.runtime.last_restore_failure == null);
    try std.testing.expect(task.runtime.hasAttachedSession());
    try std.testing.expectEqual(epoch + 1, task.durable.binding_epoch);
}

test "recovery contract: a rejected candidate reaches the close owner without its credential and is never closed again unasked (PA §4.6)" {
    var c: RecoveryContract = undefined;
    try c.init(.{});
    defer c.deinit();
    const task = try c.historyTask();
    var revision = try c.selectTarget(task);
    const epoch = task.durable.binding_epoch;
    fake_core.armControlledRestore();
    _ = try c.control.restoreTaskConversation(task.durable.id, epoch);
    try c.waitRestoreEntered(task);
    // The intent moves while the target restores: the candidate loses its
    // authority, and closing it fails.
    const ready = c.control.modelsView().custom_providers[0];
    revision = try c.control.selectTaskModel(task.durable.id, .{
        .expected_selection_revision = revision,
        .target = c.target.model,
        .expected_source_generation = ready.source_generation,
        .expected_catalog_generation = ready.catalog_generation,
    });
    fake_core.forceNextSessionDestroyStatus(wire.STATUS_CORE_ERROR);
    var destroys: RecoveryContract.DestroyCalls = .{};
    destroys.install();
    fake_core.releaseControlledRestore();
    try c.waitUntil(task, RecoveryContract.settled);
    try std.testing.expect(task.runtime.close_failed);
    try std.testing.expect(task.runtime.hasClosingSession());
    // The close owner holds the Session's binding and no credential.
    try std.testing.expectEqual(@as(usize, 0), task.runtime.executionConst().?.secret.len);
    try std.testing.expect(!(try c.projected(task.durable.id)).continuation_available);
    try std.testing.expectEqual(epoch, task.durable.binding_epoch);
    try std.testing.expectEqual(revision, task.durable.model_intent.?.revision);
    // Lifecycle passes never retry the failed close.
    try std.testing.expectEqual(@as(usize, 1), destroys.count.load(.acquire));
    for (0..8) |_| c.control.syncLifecycle();
    try std.testing.expectEqual(@as(usize, 1), destroys.count.load(.acquire));
    try std.testing.expect(task.runtime.close_thread == null);
}

test "recovery contract: a rebind counts its own route, a detached restore needs a free slot, and nothing is reserved (PA §4.6)" {
    var c: RecoveryContract = undefined;
    try c.init(.{ .max_sessions = 1, .max_tasks = 2 });
    defer c.deinit();
    const task = try c.historyTask();
    _ = try c.selectTarget(task);
    // The only slot is this Task's own idle Session, which a rebind releases.
    try std.testing.expect(task.runtime.hasAttachedSession());
    try std.testing.expect(c.runtime.restoreAdmission(null) != .available);
    try std.testing.expect((try c.projected(task.durable.id)).recovery_available);
    // The observation reserves nothing: a new Task takes the slot by
    // releasing that idle Session.
    try std.testing.expectError(error.SessionReleasing, c.control.createTask(c.input, try product_control.TestSupport.fixtureModelSelection(&c.control)));
    try c.waitUntil(task, struct {
        fn done(t: *task_state.Task) bool {
            return t.runtime.attachment == .detached and t.runtime.close_thread == null;
        }
    }.done);
    fake_core.setNextPlan(.controlled);
    const other_id = try c.control.createTask(c.input, try product_control.TestSupport.fixtureModelSelection(&c.control));
    try c.waitCatalog(other_id);
    _ = try runPreparedTask(&c.control, other_id, .{ .text = "Occupy the only Session." });
    fake_core.waitRunEntered();
    const other = c.control.testTask(other_id).?;
    // Detached, with the slot busy: no capacity, and nothing busy is cancelled.
    try std.testing.expect(!(try c.projected(task.durable.id)).recovery_available);
    try std.testing.expectError(error.SessionCapacity, c.control.restoreTaskConversation(task.durable.id, task.durable.binding_epoch));
    try std.testing.expect(!other.runtime.cancel_requested);
    try std.testing.expect(task.runtime.restore_job == null);
    fake_core.releaseControlled();
    try c.waitUntil(other, struct {
        fn done(t: *task_state.Task) bool {
            return t.runtime.active_operation == .none and !t.runtime.worker_leases.hasLive() and
                t.durable.runs[0].?.execution == null;
        }
    }.done);
    // Idle elsewhere: the detached restore releases that Session and asks
    // again later; it does not take the slot now.
    try std.testing.expect((try c.projected(task.durable.id)).recovery_available);
    try std.testing.expectError(error.SessionReleasing, c.control.restoreTaskConversation(task.durable.id, task.durable.binding_epoch));
    try std.testing.expect(task.runtime.restore_job == null);
    try c.waitUntil(other, struct {
        fn done(t: *task_state.Task) bool {
            return t.runtime.attachment == .detached and t.runtime.close_thread == null;
        }
    }.done);
    _ = try c.control.restoreTaskConversation(task.durable.id, task.durable.binding_epoch);
    try c.waitUntil(task, RecoveryContract.settled);
    try std.testing.expect(task.runtime.last_restore_failure == null);
    try std.testing.expect(task.runtime.hasAttachedSession());
}

test "recovery contract: a message's rebind that keeps failing is attempted once, the messages behind it do not try again, and the user's retry rebinds once more (PA §4.6)" {
    var c: RecoveryContract = undefined;
    try c.init(.{});
    defer c.deinit();
    const task = try c.historyTask();
    const revision = try c.selectTarget(task);
    const epoch = task.durable.binding_epoch;
    const runs = RecoveryContract.counter("run_calls");
    const restores = RecoveryContract.counter("checkpoint_restores");
    // Every restore on the target's protocol fails; the original's does not.
    fake_core.failRestoresOfProtocol(wire.OPENAI_PROTOCOL_RESPONSES);
    // The first message's admission rebinds; the second waits behind it.
    try std.testing.expectEqual(.accepted, (try c.control.sendInput("first", task.durable.id, .{ .text = "first" })).outcome);
    try std.testing.expectEqual(.accepted, (try c.control.sendInput("second", task.durable.id, .{ .text = "second" })).outcome);
    // A bounded wait: a rebind retried unasked would restore again, wake
    // after wake.
    var wait = c.wake_loop.begin();
    var wakes: usize = 0;
    while (true) : (try wait.next()) {
        try c.wake_loop.drain(&c.control);
        if (RecoveryContract.counter("checkpoint_restores") > restores + 2) return error.TestUnexpectedResult;
        if (task.input_submissions.items[0].state != .waiting and task.input_submissions.items[1].state != .waiting) break;
        wakes += 1;
        if (wakes > 1_000) return error.TestUnexpectedResult;
    }
    // One attempt: the target once, the original once. Both messages are
    // kept as failed ones the user can send again; the intent is kept.
    try std.testing.expectEqual(restores + 2, RecoveryContract.counter("checkpoint_restores"));
    for (task.input_submissions.items[0..2]) |record| {
        try std.testing.expectEqual(.failed, record.state);
        try std.testing.expectEqual(task_state.SendInputReason.binding_unavailable, record.reason.?);
    }
    try std.testing.expectEqual(@as(usize, 2), try c.retryableFailures(task.durable.id, "binding_unavailable"));
    try std.testing.expect(task.runtime.hasAttachedSession());
    try std.testing.expectEqualStrings("fixture-model", task.durable.execution_model);
    try std.testing.expectEqual(epoch, task.durable.binding_epoch);
    try std.testing.expectEqual(revision, task.durable.model_intent.?.revision);
    try std.testing.expectEqual(runs, RecoveryContract.counter("run_calls"));
    for (0..8) |_| c.control.syncLifecycle();
    try std.testing.expectEqual(restores + 2, RecoveryContract.counter("checkpoint_restores"));
    // The user sends the first again, and the target restores now: one
    // rebind more, and the message runs once, on the target.
    fake_core.failRestoresOfProtocol(null);
    try std.testing.expectEqual(.accepted, (try c.control.retryTaskInput(task.durable.id, "first", "first-again")).outcome);
    try c.waitUntil(task, struct {
        fn done(t: *task_state.Task) bool {
            return t.runtime.restore_job == null and t.durable.runs[1] != null;
        }
    }.done);
    try std.testing.expectEqual(restores + 3, RecoveryContract.counter("checkpoint_restores"));
    try std.testing.expectEqualStrings("other-model", task.durable.runs[1].?.execution_model);
}

test "recovery contract: a failure before the target is confirmed keeps the intent and the queued input for a retry, and restores the original once (PA §4.6)" {
    var c: RecoveryContract = undefined;
    try c.init(.{});
    defer c.deinit();
    const task = try c.historyTask();
    const revision = try c.selectTarget(task);
    const epoch = task.durable.binding_epoch;
    const generation = task.durable.execution_generation;
    const runs = RecoveryContract.counter("run_calls");
    // The target's restore is held, then refused.
    fake_core.forceNextCheckpointRestoreStatus(wire.STATUS_CORE_ERROR);
    fake_core.armControlledRestore();
    const attempt = try c.control.restoreTaskConversation(task.durable.id, epoch);
    try c.waitRestoreEntered(task);
    // A message arrives while the target restores; it waits.
    try std.testing.expectEqual(.accepted, (try c.control.sendInput("during-rebind", task.durable.id, .{ .text = "Send this once the Session is back." })).outcome);
    try std.testing.expectEqual(.waiting, task.input_submissions.items[0].state);
    fake_core.releaseControlledRestore();
    const Ended = struct {
        task: *task_state.Task,
        attempt: u64,
        fn done(e: *const @This()) bool {
            const job = e.task.runtime.restore_job orelse return true;
            return job.attempt.attempt_id != e.attempt;
        }
    };
    const ended: Ended = .{ .task = task, .attempt = attempt };
    try c.waitUntil(&ended, Ended.done);
    try c.waitUntil(task, RecoveryContract.firstInputLeftWaiting);
    // That attempt is over: the original configuration came back once, and
    // the intent is kept. The message waited through it: it does not ask for
    // this rebind again, and is kept as a failed message the user can send
    // again.
    try std.testing.expectEqual(@as(usize, 2), RecoveryContract.counter("checkpoint_restores"));
    try std.testing.expect(task.runtime.hasAttachedSession());
    try std.testing.expectEqualStrings("fixture-model", task.durable.execution_model);
    try std.testing.expectEqual(epoch, task.durable.binding_epoch);
    try std.testing.expectEqual(generation, task.durable.execution_generation);
    try std.testing.expectEqualStrings("other-model", task.durable.model_intent.?.model_id);
    try std.testing.expectEqual(revision, task.durable.model_intent.?.revision);
    try std.testing.expectEqual(.failed, task.input_submissions.items[0].state);
    try std.testing.expectEqual(task_state.SendInputReason.binding_unavailable, task.input_submissions.items[0].reason.?);
    try std.testing.expectEqual(@as(usize, 1), try c.retryableFailures(task.durable.id, "binding_unavailable"));
    try std.testing.expectEqual(runs, RecoveryContract.counter("run_calls"));
    for (0..8) |_| c.control.syncLifecycle();
    try std.testing.expectEqual(@as(usize, 2), RecoveryContract.counter("checkpoint_restores"));
    // The user's retry rebinds once more. That one succeeds, and the
    // message runs once, on the target.
    try std.testing.expectEqual(.accepted, (try c.control.retryTaskInput(task.durable.id, "during-rebind", "during-rebind-again")).outcome);
    try c.waitUntil(task, struct {
        fn done(t: *task_state.Task) bool {
            return t.runtime.restore_job == null and t.durable.runs[1] != null;
        }
    }.done);
    try std.testing.expectEqual(@as(usize, 3), RecoveryContract.counter("checkpoint_restores"));
    try std.testing.expectEqualStrings("other-model", task.durable.execution_model);
    try std.testing.expectEqual(epoch + 1, task.durable.binding_epoch);
    try std.testing.expectEqualStrings("other-model", task.durable.runs[1].?.execution_model);
    try std.testing.expect(task.durable.runs[2] == null);
}

/// S7 of the Product owner refactor (PR 4): what a
/// creation request becomes, in the order the rows run, so each row's
/// default is what the rows before it left. A person's new Task remembers
/// its mode; a noninteractive create (a scheduled occurrence's) neither
/// reads nor writes the remembered default.
const creation_admissions = struct {
    const Request = union(enum) {
        /// `createTaskInWorkspace` from the new-Task flow.
        manual: product_control.TaskPermissionRequest,
        /// `createTaskForWorkspace(.automatic)`.
        automatic: product_control.TaskPermissionRequest,
    };
    const Row = struct {
        request: Request,
        mode: product_control.ApprovalMode,
        profile: product_control.PermissionProfile,
        interaction: product_control.PermissionInteraction,
        default_after: product_control.ApprovalMode,
    };
    const rows = [_]Row{
        .{ .request = .{ .manual = .{ .interactive = null } }, .mode = .auto_review, .profile = .approval_required, .interaction = .interactive, .default_after = .auto_review },
        .{ .request = .{ .manual = .{ .interactive = .manual } }, .mode = .manual, .profile = .approval_required, .interaction = .interactive, .default_after = .manual },
        .{ .request = .{ .manual = .{ .interactive = null } }, .mode = .manual, .profile = .approval_required, .interaction = .interactive, .default_after = .manual },
        .{ .request = .{ .manual = .{ .noninteractive = .full_access } }, .mode = .full_access, .profile = .full_access, .interaction = .noninteractive, .default_after = .manual },
        .{ .request = .{ .manual = .{ .noninteractive = .auto_review } }, .mode = .auto_review, .profile = .approval_required, .interaction = .noninteractive, .default_after = .manual },
        .{ .request = .{ .automatic = .{ .interactive = .full_access } }, .mode = .full_access, .profile = .full_access, .interaction = .interactive, .default_after = .full_access },
        .{ .request = .{ .manual = .{ .interactive = null } }, .mode = .full_access, .profile = .full_access, .interaction = .interactive, .default_after = .full_access },
        .{ .request = .{ .automatic = .{ .interactive = null } }, .mode = .full_access, .profile = .full_access, .interaction = .interactive, .default_after = .full_access },
        .{ .request = .{ .manual = .{ .interactive = .auto_review } }, .mode = .auto_review, .profile = .approval_required, .interaction = .interactive, .default_after = .auto_review },
    };
};

test "Product ownership: Task creation admission by request is pinned (S7 table)" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = creation_admissions.rows.len });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var automatic_root = try product_control.AutomaticWorkspaceRoot.open(std.testing.io, std.testing.allocator, home);
    defer automatic_root.deinit();
    var configuration = productControlConfiguration();
    configuration.directories = .{ .canonical_user_home = home, .testing_automatic_workspace_root = &automatic_root };
    var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_tasks = creation_admissions.rows.len + 1,
    }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    const workspace = try control.openWorkspace(productControlTaskInput());
    try std.testing.expectEqual(.auto_review, control.defaultApprovalMode());
    for (creation_admissions.rows, 0..) |row, index| {
        errdefer std.debug.print("creation row {d}\n", .{index});
        const selection = try product_control.TestSupport.fixtureModelSelection(&control);
        const task_id = switch (row.request) {
            .manual => |permission| try control.createTaskInWorkspace(workspace, try control.workspaceEpoch(workspace), selection, null, null, permission),
            .automatic => |permission| try control.createTaskForWorkspace(.automatic, null, selection, null, null, permission),
        };
        try std.testing.expectEqual(row.mode, try control.taskApprovalMode(task_id));
        try std.testing.expectEqual(row.profile, try control.taskPermissionProfile(task_id));
        try std.testing.expectEqual(row.interaction, try control.taskPermissionInteraction(task_id));
        try std.testing.expectEqual(row.default_after, control.defaultApprovalMode());
        try std.testing.expectEqual(row.default_after.profile(), control.defaultPermissionProfile());
    }
    // A create Session capacity refuses (no checkpoint store, so no idle
    // Session is released) leaves the default as it was.
    try std.testing.expectError(error.SessionCapacity, control.createTaskInWorkspace(workspace, try control.workspaceEpoch(workspace), try product_control.TestSupport.fixtureModelSelection(&control), null, null, .{ .interactive = .full_access }));
    try std.testing.expectEqual(.auto_review, control.defaultApprovalMode());
}

/// S8 of the Product owner refactor (PR 4): what a Task's
/// deletion leaves for each outcome of the history write that removes its
/// record. The first deletion releases the Session and commits once the
/// close settles; a failed deletion is asked again with the Session gone, so
/// the command itself reports the write.
const deletion_commits = struct {
    const Row = struct {
        write: product_task.history.Commit,
        /// What asking again with the Session gone does: the command reports
        /// the write, or the deletion waits while the writer is blocked on
        /// the unknown write.
        retry: union(enum) { none, reports: anyerror, waits },
    };
    const rows = [_]Row{
        .{ .write = .committed, .retry = .none },
        .{ .write = .failed, .retry = .{ .reports = error.TaskPersistenceFailed } },
        .{ .write = .outcome_unknown, .retry = .waits },
    };
    const Drafts = struct {
        removed: [4]u64 = @splat(0),
        count: usize = 0,
        fn remove(context: *anyopaque, task_id: u64) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.removed[self.count] = task_id;
            self.count += 1;
        }
    };
};

test "Product ownership: what a Task's deletion leaves by its history write is pinned (S8 table)" {
    for (deletion_commits.rows) |row| {
        errdefer std.debug.print("deletion write {s}\n", .{@tagName(row.write)});
        fake_core.reset();
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        const storage = try std.testing.allocator.alloc(u8, product_task.history.max_store_bytes);
        defer std.testing.allocator.free(storage);
        var persistence = TaskPersistenceProbe{ .storage = storage };
        var configuration = productControlConfiguration();
        configuration.task_persistence = persistence.capability();
        var control = try product_control.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_tasks = 1,
            .max_runs_per_task = 1,
        }, configuration);
        defer control.deinit();
        try installControlExecution(&control);
        var drafts: deletion_commits.Drafts = .{};
        control.setDraftsPort(.{ .context = &drafts, .remove_task_fn = deletion_commits.Drafts.remove });
        const task_id = try control.createTask(productControlTaskInput(), try product_control.TestSupport.fixtureModelSelection(&control));
        persistence.result = row.write;
        // The Session is attached: the command only starts its release.
        try control.deleteTask(task_id);
        var settled = beginControlWait(&control);
        while (true) : (try settled.next()) {
            control.syncLifecycle();
            if (control.testTask(task_id) == null) break;
            if (control.task_runtime.taskDeletionState(task_id) == .failed) break;
        }
        try std.testing.expectEqual(@as(usize, 1), fake_core.session_destroyed);
        switch (row.retry) {
            .none => {},
            .reports => |failure| {
                try std.testing.expect(!control.testTask(task_id).?.durable.archived);
                try std.testing.expectEqual(@as(usize, 0), drafts.count);
                try std.testing.expectError(failure, control.deleteTask(task_id));
                try std.testing.expectEqual(.failed, control.task_runtime.taskDeletionState(task_id).?);
                try std.testing.expectEqual(@as(usize, 0), drafts.count);
                persistence.result = .committed;
                try control.deleteTask(task_id);
            },
            .waits => {
                try std.testing.expect(!control.testTask(task_id).?.durable.archived);
                try std.testing.expectEqual(@as(usize, 0), drafts.count);
                try control.deleteTask(task_id);
                try std.testing.expectEqual(.deleting, control.task_runtime.taskDeletionState(task_id).?);
                try std.testing.expectEqual(@as(usize, 0), drafts.count);
                // The writer's readback timer is Application's; none runs
                // here, so the deletion still waits when the row ends.
                continue;
            },
        }
        try std.testing.expect(control.testTask(task_id) == null);
        try std.testing.expectEqual(@as(usize, 1), drafts.count);
        try std.testing.expectEqual(task_id, drafts.removed[0]);
    }
}

test "Product ownership: a handoff's create keeps its own mode and never the default, created or rolled back (S7 table)" {
    const a = std.testing.allocator;
    const bytes = try a.alloc(u8, 1024 * 1024);
    defer a.free(bytes);
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 3 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var persistence: TaskPersistenceProbe = .{ .storage = bytes };
    var configuration = productControlConfiguration();
    configuration.task_persistence = persistence.capability();
    var control = try product_control.Runtime.init(a, std.testing.io, runtime.runtimePort(), .{ .max_tasks = 3 }, configuration);
    defer control.deinit();
    try installControlExecution(&control);
    const wid = try control.openWorkspace(productControlTaskInput());
    const epoch = try control.workspaceEpoch(wid);
    const model = try product_control.TestSupport.fixtureModelSelection(&control);
    // A person's new Task leaves manual as the default.
    _ = try control.createTaskInWorkspace(wid, epoch, model, null, null, .{ .interactive = .manual });
    try std.testing.expectEqual(.manual, control.defaultApprovalMode());
    const Identity = struct {
        fn get(_: ?*anyopaque) ?[32]u8 {
            return @splat('c');
        }
    };
    control.task_persistence.instance_fn = Identity.get;
    control.history_writer.health = .ready;
    control.inbox.start(true);
    _ = try control.inbox.bind(0, .{ .server_id = "s", .service = @splat(3), .fingerprint = @splat('a') });
    const binding = control.inbox.binding;
    _ = try control.inbox.confirmMember(binding, try .init("member"));
    const source: product_control.HandoffSource = .{ .binding = binding, .account = &control.inbox.account_scope.?, .referenced = "101", .canonical = "104" };
    try std.testing.expect(control.inbox.recordDetail(binding, try .init(source.referenced), try .init(source.canonical)));
    const workspace: product_control.TaskWorkspaceRequest = .{ .manual = .{ .workspace_id = wid, .expected_epoch = epoch } };
    const instance = try control.handoffInstance();
    // Its confirmed write fails: the prepared Task is rolled back.
    persistence.result = .failed;
    try std.testing.expectError(error.TaskPersistenceFailed, control.createHandoffTask(source, &instance, "create-1", workspace, null, model, null, null, .full_access));
    try std.testing.expectEqual(.manual, control.defaultApprovalMode());
    // Created: the Task takes the handed-over mode, the default stays.
    persistence.result = .committed;
    const created = try control.createHandoffTask(source, &instance, "create-2", workspace, null, model, null, null, .full_access);
    try std.testing.expect(!created.existing);
    try std.testing.expectEqual(.full_access, try control.taskApprovalMode(created.id));
    try std.testing.expectEqual(.interactive, try control.taskPermissionInteraction(created.id));
    try std.testing.expectEqual(.manual, control.defaultApprovalMode());
}
