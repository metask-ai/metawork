//! Canonical binary, production callback/pump and Product projection/drain.
//! Only the remote provider and credential vault are synthetic local effects.
const f = @import("lifecycle_fixture");
const std = f.std;
const agent = f.lifecycle;
const control_api = f.product_control;
const task_api = f.product_task;
const state = task_api.testing.state_module;
const options = @import("office_pipeline_options");
const config_file = @import("config_file");

/// A Session belongs to a Task, and these tests do not model one. The values
/// are therefore fixed and nonzero: zero is invalid by construction on the
/// acceptance path, so a test opening a Session at Task 0 would be exercising
/// a state Product never produces.
const test_task_id: u64 = 1;
const test_binding_epoch: u64 = 1;

const Provider = struct {
    child: std.process.Child,
    endpoint: []u8,

    fn start(root: []const u8, mode: []const u8) !Provider {
        const trace = try std.fs.path.join(std.testing.allocator, &.{ root, "trace.jsonl" });
        defer std.testing.allocator.free(trace);
        var child = try std.process.spawn(std.testing.io, .{
            .argv = &.{ options.node_path, options.fixture_path, trace, mode, options.component_host },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .create_no_window = true,
        });
        errdefer child.kill(std.testing.io);
        var storage: [1024]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(std.testing.io, &storage);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        if (try reader.interface.takeByte() != '\n') return error.InvalidFixtureHandshake;
        const ready = try std.json.parseFromSlice(struct { endpoint: []const u8 }, std.testing.allocator, line, .{});
        defer ready.deinit();
        return .{ .child = child, .endpoint = try std.testing.allocator.dupe(u8, ready.value.endpoint) };
    }
    fn deinit(self: *Provider) void {
        self.child.kill(std.testing.io);
        std.testing.allocator.free(self.endpoint);
    }
};

test "canonical finalizing Stop can abort while terminal Stop preserves authentication failure" {
    const Consumer = struct {
        runtime: *agent.Runtime = undefined,
        session: *agent.Session = undefined,
        phase: agent.RunStatePhase,
        requested: bool = false,
        fn notify(context: ?*anyopaque) agent.EventReadyNotification {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            while (self.runtime.takeEvent()) |value| {
                var event = value;
                defer event.deinit();
                if (!self.requested and event.event.value == .known and event.event.value.known == .run_state and
                    event.event.value.known.run_state.phase == self.phase)
                {
                    self.requested = true;
                    self.session.requestTermination(event.run_id, .{ .interrupted = .user_cancel }) catch unreachable;
                }
            }
            return .scheduled;
        }
    };
    for ([_]agent.RunStatePhase{ .finalizing, .failed }) |phase| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(root);
        var provider = try Provider.start(root, "boundary-auth");
        defer provider.deinit();
        var consumer: Consumer = .{ .phase = phase };
        const runtime = try agent.Runtime.init(std.testing.io, std.testing.allocator, .{ .max_sessions = 1, .event_ready_notifier = .{ .context = &consumer, .notify_fn = Consumer.notify } });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        consumer.runtime = runtime;
        const session = try runtime.createSession(.{
            .task_id = test_task_id,
            .binding_epoch = test_binding_epoch,
            .model_binding = .{ .target = .{ .provider_id = "boundary-fixture", .protocol = .anthropic_messages, .base_url = provider.endpoint, .model = "claude-sonnet-4-20250514" }, .credential = "synthetic-boundary-key" },
            .permission_mode = .default,
            .shell_policy = .unrestricted,
            .workspace = .{ .canonical_root = root, .trust = .explicitly_trusted },
            .canonical_user_home = root,
        });
        consumer.session = session;
        const id = try session.prepareRun(.{ .text = "Exercise authentication failure and Stop ordering." });
        var run = try session.beginRun(id);
        var terminal = run.execute();
        run.deinit();
        defer terminal.deinit();
        try std.testing.expect(consumer.requested);
        try std.testing.expect(terminal.failure == null);
        const decision = task_api.testing.policy_module.classifyAgentTerminal(&terminal);
        if (phase == .finalizing) {
            try std.testing.expectEqual(.ok, terminal.abort_status.?);
            try std.testing.expectEqual(.aborted, terminal.stop_reason.?);
            try std.testing.expect(terminal.model_error == null);
            try std.testing.expectEqual(.cancelled, decision.outcome);
        } else {
            try std.testing.expectEqual(.too_late, terminal.abort_status.?);
            try std.testing.expectEqual(.api_error, terminal.stop_reason.?);
            // AgentCore cuts what the provider said to the lengths we take.
            const said = (&terminal.model_error.?).view();
            const limits = agent.ModelError.limits;
            try std.testing.expectEqual(.authentication, said.category);
            try std.testing.expectEqual(401, said.http_status.?);
            try std.testing.expect(said.truncated);
            try std.testing.expectEqual(limits.message_bytes, said.message.len);
            try std.testing.expectEqual(limits.code_bytes, said.code.?.len);
            try std.testing.expectEqual(limits.type_bytes, said.type.?.len);
            try std.testing.expectEqual(limits.request_id_bytes, said.request_id.?.len);
            try std.testing.expectEqual(.failed, decision.outcome);
            try std.testing.expectEqual(.provider_failure, decision.cause.?);
        }
        try std.testing.expectEqual(.reusable, terminal.session_disposition_at_completion);
        try session.close(.session_close);
    }
}

const Vault = struct {
    key: [64]u8 = @splat(0),
    len: usize = 0,
    fn generate(_: *anyopaque, slot: *[f.models_ports.credential_slot_bytes]u8) anyerror!void {
        @memcpy(slot, f.models_ports.credential_slot_prefix ++ ("1" ** 32));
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
    try std.testing.expect(control.createCustomProviderWithCredential("office-pipeline-synthetic-key", .{
        .display_name = "Office local provider fixture",
        .protocol = .anthropic_messages,
        .normalized_base_url = endpoint,
    }).accepted);
    const created = control.modelsView().custom_providers[0];
    const id = try std.testing.allocator.dupe(u8, created.id);
    defer std.testing.allocator.free(id);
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

// Test-only latency injection around the existing real history writer.
const SlowHistory = struct {
    inner: *f.TypedHistory,
    enabled: std.atomic.Value(bool) = .init(false),
    max_commit_ns: std.atomic.Value(u64) = .init(0),
    /// How many commits were made slow.
    slowed: std.atomic.Value(usize) = .init(0),

    fn commit(raw: ?*anyopaque, candidate: *task_api.history.Candidate) task_api.history.Commit {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        const started = std.Io.Timestamp.now(std.testing.io, .awake);
        const slow = self.enabled.load(.acquire);
        if (slow) {
            _ = self.slowed.fetchAdd(1, .monotonic);
            std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake) catch return .failed;
        }
        const result = self.inner.capability().commit(candidate);
        if (slow) _ = self.max_commit_ns.fetchMax(@intCast(started.durationTo(std.Io.Timestamp.now(std.testing.io, .awake)).nanoseconds), .monotonic);
        return result;
    }
    fn resolve(raw: ?*anyopaque, token: task_api.history.CommitToken) task_api.history.Commit {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        return self.inner.capability().resolveCommit(token);
    }
    fn capability(self: *@This()) task_api.history.Capability {
        return .{ .context = self, .enabled = true, .commit_fn = commit, .confirmed_commit_fn = commit, .resolve_commit_fn = resolve };
    }
};

fn finish(control: *control_api.Runtime, task_id: u64, id: u64, mode: []const u8) !void {
    const task = control.testTask(task_id).?;
    var answered: ?u64 = null;
    var approval_count: usize = 0;
    var cancelled = false;
    // Bash may report an automatic background job after its first 15 seconds;
    // BashOutput then has its own bounded wait before Product can finish.
    const attempts: usize = if (std.mem.eql(u8, mode, "managed-interpreter") or
        std.mem.eql(u8, mode, "auto-background-slow") or
        std.mem.eql(u8, mode, "auto-background-timeout") or
        std.mem.eql(u8, mode, "success") or
        std.mem.eql(u8, mode, "nonzero") or
        std.mem.eql(u8, mode, "multi-run") or
        std.mem.eql(u8, mode, "retry") or
        std.mem.eql(u8, mode, "bash-search") or
        std.mem.eql(u8, mode, "bash-write") or
        std.mem.eql(u8, mode, "slow-stop")) 90000 else 15000;
    for (0..attempts) |_| {
        try control.drainAgentEvents();
        const run = state.findRun(task.durable.runs, id).?;
        if (std.mem.eql(u8, mode, "cancel") and !cancelled and run.output_segment.list.items.len != 0) {
            try control.cancel(task_id, id);
            cancelled = true;
        }
        if (task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) {
            const terminal = state.productTerminalFacts(run) orelse return error.MissingProductTerminal;
            if (std.mem.startsWith(u8, mode, "auto-background-")) {
                try std.testing.expectEqual(@as(usize, 1), approval_count);
                try std.testing.expectEqual(@as(u32, 1), run.permission_asks);
                var approval_records: usize = 0;
                for (task.durable.ui_history) |slot| {
                    const record = slot orelse continue;
                    if (record.run_id != id) continue;
                    approval_records += 1;
                    const permission = record.permission orelse return error.MissingBashPermission;
                    try std.testing.expectEqualStrings("Bash", permission.toolName());
                }
                try std.testing.expectEqual(@as(usize, 1), approval_records);
                var bash_calls: usize = 0;
                var bash_output_calls: usize = 0;
                var total_calls: usize = 0;
                for (run.tools) |slot| {
                    const tool = slot orelse continue;
                    total_calls += 1;
                    if (std.mem.eql(u8, tool.name, "Bash")) {
                        bash_calls += 1;
                    } else if (std.mem.eql(u8, tool.name, "BashOutput")) {
                        bash_output_calls += 1;
                    } else return error.UnexpectedOfficeTool;
                }
                try std.testing.expectEqual(@as(usize, 2), total_calls);
                try std.testing.expectEqual(@as(usize, 1), bash_calls);
                try std.testing.expectEqual(@as(usize, 1), bash_output_calls);
            }
            if (std.mem.eql(u8, mode, "callback-budget")) {
                try std.testing.expect(terminal.phase == .failed);
                try std.testing.expectEqual(task_api.RunOutcome.failed, terminal.outcome);
                try std.testing.expect(terminal.cause == .event_payload_too_large);
                const diagnostic = run.terminal_diagnostic[0..state.terminalPayload(run).?.diagnostic_len];
                try std.testing.expect(std.mem.indexOf(u8, diagnostic, "boundary=event_decode reason=oversized") != null);
                try std.testing.expect(std.mem.indexOf(u8, diagnostic, agent.core_manifest_sha256) != null);
                try std.testing.expect(run.event_stream_finalized);
                return;
            }
            if (std.mem.eql(u8, mode, "consumer-starvation")) {
                try std.testing.expectEqual(task_api.RunOutcome.completed, terminal.outcome);
                try std.testing.expect(run.event_stream_finalized);
                try std.testing.expect(run.first_event_rejection == null);
                try std.testing.expectEqual(@as(usize, 256), std.mem.count(u8, run.assistant.list.items, "Synthetic stream chunk. "));
                try std.testing.expectEqual(state.AssistantOutputKind.final, run.assistant_output_kind.?);
                try std.testing.expectEqual(agent.SessionDisposition.reusable, state.terminalPayload(run).?.session_disposition_at_completion);
                return;
            }
            if (std.mem.eql(u8, mode, "slow-stop")) {
                try std.testing.expectEqual(task_api.RunOutcome.cancelled, terminal.outcome);
                try std.testing.expectEqual(state.RunCause.user_cancel, terminal.cause.?);
                try std.testing.expect(run.event_stream_finalized);
                try std.testing.expect(!state.terminalPayload(run).?.event_delivery_lost);
                try std.testing.expectEqual(agent.SessionDisposition.reusable, state.terminalPayload(run).?.session_disposition_at_completion);
                return;
            }
            if (std.mem.eql(u8, mode, "fixture-error") or std.mem.eql(u8, mode, "auto-background-timeout")) {
                try std.testing.expectEqual(task_api.RunOutcome.failed, terminal.outcome);
                try std.testing.expect(terminal.cause == .provider_failure);
                try std.testing.expect(run.event_stream_finalized);
                try std.testing.expect(run.first_event_rejection == null);
                return;
            }
            if (run.first_event_rejection != null) {
                std.debug.print("Office pipeline mode={s} first={any} terminal={any}\n", .{ mode, run.first_event_rejection, terminal });
            }
            const expected_outcome: task_api.RunOutcome = if (std.mem.eql(u8, mode, "cancel")) .cancelled else if (std.mem.eql(u8, mode, "stream-interruption")) .failed else .completed;
            try std.testing.expectEqual(expected_outcome, terminal.outcome);
            try std.testing.expect(run.event_stream_finalized);
            try std.testing.expect(run.first_event_rejection == null);
            try std.testing.expect(!run.output_segment_open);
            if (std.mem.eql(u8, mode, "stream-interruption")) {
                try std.testing.expect(run.assistant_output_kind != .final);
                try std.testing.expect(terminal.cause != .dependency_contract_failure);
                try std.testing.expect(terminal.cause != .event_pipeline_failure);
            } else if (!std.mem.eql(u8, mode, "cancel")) {
                try std.testing.expectEqual(!std.mem.eql(u8, mode, "bash-search"), answered != null);
                try std.testing.expect(run.commentary_count > 0);
                try std.testing.expect(run.assistant_output_kind == .final);
                const tool_failed = std.mem.eql(u8, mode, "nonzero") or std.mem.eql(u8, mode, "deny");
                try std.testing.expectEqualStrings(if (tool_failed)
                    "Checking the requested operation. The controlled tool failed as expected."
                else
                    "Checking the requested operation. The controlled tool completed.", run.assistant.list.items);
            } else try std.testing.expect(cancelled);
            return;
        }
        // Only a request Product adopted and left to a person: one raised
        // since the pass may be a routine read Product answers itself when
        // it adopts it, and then nobody is asked.
        const request_id = task.runtime.pending_ui_request_id;
        if (request_id != 0 and answered != request_id) {
            try control.respondUi(task_id, id, request_id, .{ .permission = if (std.mem.eql(u8, mode, "deny")) .deny_once else .allow_once });
            answered = request_id;
            approval_count += 1;
        }
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    return error.OfficePipelineTimeout;
}

fn stopAtApproval(control: *control_api.Runtime, task_id: u64) !u64 {
    const id = try f.runPreparedTask(control, task_id, .{ .text = "Request a write and wait for approval." });
    const task = control.testTask(task_id).?;
    for (0..15000) |_| {
        try control.drainAgentEvents();
        if (task.runtime.pending_ui_request_id != 0) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else return error.MissingApproval;
    const route = task.runtime.routeId();
    try std.testing.expect(route != 0);
    try control.stopTask(task_id);
    for (0..15000) |_| {
        try control.drainAgentEvents();
        if (task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else return error.OfficePipelineTimeout;
    const run = state.findRun(task.durable.runs, id).?;
    const terminal = state.productTerminalFacts(run) orelse return error.MissingProductTerminal;
    try std.testing.expectEqual(task_api.RunOutcome.cancelled, terminal.outcome);
    try std.testing.expectEqual(state.RunCause.user_cancel, terminal.cause.?);
    try std.testing.expectEqual(agent.SessionDisposition.reusable, state.terminalPayload(run).?.session_disposition_at_completion);
    return route;
}

fn qualify(mode: []const u8) !void {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var provider = try Provider.start(root, mode);
    defer provider.deinit();
    var agent_limits: agent.Limits = .{ .max_sessions = 1 };
    if (std.mem.eql(u8, mode, "callback-budget")) agent_limits.max_event_bytes = 32;
    const runtime = try agent.Runtime.init(std.testing.io, std.testing.allocator, agent_limits);
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    var vault: Vault = .{};
    defer std.crypto.secureZero(u8, &vault.key);
    var history = try task_api.history.FileStore.init(std.testing.io, root);
    defer history.deinit();
    var typed_history: f.TypedHistory = .{ .file_store = &history };
    defer typed_history.deinit();
    var slow_history: SlowHistory = .{ .inner = &typed_history };
    var checkpoints = try task_api.checkpoint_store.FileStore.init(std.testing.io, root);
    defer checkpoints.deinit();
    var configuration = f.productControlConfiguration();
    configuration.directories.canonical_user_home = root;
    configuration.task_persistence = if (std.mem.eql(u8, mode, "slow-stop")) slow_history.capability() else typed_history.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoints };
    var control = try control_api.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_tasks = 1,
        .max_runs_per_task = 3,
    }, configuration);
    defer control.deinit();
    try control.startCustomProviders(f.models_ports.testing.files(root), vault.capability());
    defer control.stopCustomProviders();
    try configureProvider(&control, provider.endpoint);
    // Keep provider traces and Product persistence outside the observed root.
    const bash_case = std.mem.startsWith(u8, mode, "bash-");
    const workspace = if (bash_case) work: {
        try temporary.dir.createDir(std.testing.io, "workspace", .default_dir);
        try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/existing.txt", .data = "needle" });
        break :work try temporary.dir.realPathFileAlloc(std.testing.io, "workspace", std.testing.allocator);
    } else root;
    defer if (bash_case) std.testing.allocator.free(workspace);
    const task_id = try control.createTask(.{ .workspace_root = workspace, .trust = .explicitly_trusted, .approval_mode = if (std.mem.eql(u8, mode, "slow-stop")) .full_access else .manual }, try control_api.TestSupport.fixtureModelSelection(&control));
    const multi_run = std.mem.eql(u8, mode, "multi-run");
    const stopped_route = if (multi_run) try stopAtApproval(&control, task_id) else null;
    if (multi_run) try std.testing.expectError(error.FileNotFound, temporary.dir.statFile(std.testing.io, "operation.txt", .{}));
    const repetitions: usize = if (multi_run) 2 else 1;
    for (0..repetitions) |_| {
        const id = try f.runPreparedTask(&control, task_id, .{ .text = "Run the synthetic Office pipeline operation." });
        if (std.mem.eql(u8, mode, "consumer-starvation")) {
            // Deliberately withhold the sole Product consumer while actual Core
            // receives a bounded legal stream. Keep all production queue limits
            // unchanged. This models an occupied Native loop, not an actual
            // OS dialog. Resume after the former fatal deadline has passed.
            var ready = false;
            for (0..5000) |_| {
                if (temporary.dir.statFile(std.testing.io, "starvation-ready", .{})) |_| {
                    ready = true;
                    break;
                } else |err| if (err != error.FileNotFound) return err;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
            try std.testing.expect(ready);
            try std.Io.sleep(std.testing.io, .fromMilliseconds(300), .awake);
            const task = control.testTask(task_id).?;
            try std.testing.expect(runtime.pendingEventCount(task.runtime.routeId()) != 0);
            try std.testing.expect(state.terminalPayload(state.findRun(task.durable.runs, id).?) == null);
        }
        var stop_started: ?std.Io.Timestamp = null;
        if (std.mem.eql(u8, mode, "slow-stop")) {
            const task = control.testTask(task_id).?;
            for (0..10000) |_| {
                if (runtime.pendingEventCount(task.runtime.routeId()) >= 100) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
            try std.testing.expect(runtime.pendingEventCount(task.runtime.routeId()) >= 100);
            slow_history.enabled.store(true, .release);
            const started = std.Io.Timestamp.now(std.testing.io, .awake);
            try control.drainAgentEvents();
            const elapsed = started.durationTo(std.Io.Timestamp.now(std.testing.io, .awake)).nanoseconds;
            // One pass takes some of the events and leaves the rest, and what
            // it took costs a few commits however slow each is, not one an event.
            const commits = slow_history.slowed.load(.monotonic);
            errdefer std.debug.print("slow-stop commits in one pass: {d}\n", .{commits});
            try std.testing.expect(commits <= 4);
            try std.testing.expect(runtime.pendingEventCount(task.runtime.routeId()) != 0);
            stop_started = std.Io.Timestamp.now(std.testing.io, .awake);
            try control.cancel(task_id, id);
            std.debug.print("slow-stop drain_ns={d} commits={d} max_commit_ns={d} pending_after_stop={d}\n", .{ elapsed, commits, slow_history.max_commit_ns.load(.monotonic), runtime.pendingEventCount(task.runtime.routeId()) });
        }
        finish(&control, task_id, id, mode) catch |err| {
            const trace = temporary.dir.readFileAlloc(std.testing.io, "trace.jsonl", std.testing.allocator, .limited(2 * 1024 * 1024)) catch return err;
            defer std.testing.allocator.free(trace);
            var lines = std.mem.splitScalar(u8, trace, '\n');
            while (lines.next()) |line| {
                if (std.mem.startsWith(u8, line, "{\"kind\":\"fixture_error\""))
                    std.debug.print("Office fixture mode={s}: {s}\n", .{ mode, line });
            }
            return err;
        };
        if (stopped_route) |route| try std.testing.expectEqual(route, control.testTask(task_id).?.runtime.routeId());
        if (bash_case) {
            const run = state.findRun(control.testTask(task_id).?.durable.runs, id).?;
            const permission = run.permission_provenance orelse return error.MissingBashPermission;
            try std.testing.expectEqualStrings("Bash", permission.toolName());
            const expected_source: agent.PermissionDecisionSource = if (std.mem.eql(u8, mode, "bash-search")) .builtin_classification else .callback;
            try std.testing.expectEqual(expected_source, permission.source);
            var created: usize = 0;
            var modified: usize = 0;
            for (run.file_changes) |slot| {
                const change = slot orelse continue;
                if (std.mem.eql(u8, change.display_path, "created.txt") and change.kind == .created) {
                    created += 1;
                } else if (std.mem.eql(u8, change.display_path, "existing.txt") and change.kind == .modified) {
                    try std.testing.expect(!change.diff_complete);
                    modified += 1;
                } else return error.UnexpectedBashFileChange;
                try std.testing.expectEqual(.applied, change.status);
            }
            const writes: usize = @intFromBool(std.mem.eql(u8, mode, "bash-write"));
            try std.testing.expectEqual(writes, created);
            try std.testing.expectEqual(writes, modified);
            if (std.mem.eql(u8, mode, "bash-background")) {
                try std.testing.expect(run.file_changes_known_loss);
                try std.testing.expectEqual(.incomplete, run.file_change_observation.?);
            } else if (std.mem.eql(u8, mode, "bash-search")) {
                try std.testing.expectEqual(.complete, run.file_change_observation.?);
            }
        }
        if (stop_started) |started| {
            const elapsed = started.durationTo(std.Io.Timestamp.now(std.testing.io, .awake)).nanoseconds;
            std.debug.print("slow-stop terminal_ns={d}\n", .{elapsed});
            try std.testing.expect(elapsed < 10 * std.time.ns_per_s);
        }
    }
    if (std.mem.eql(u8, mode, "callback-budget")) {
        // The first actual Core event exceeds the deliberately tiny fixture
        // limit, before any Provider request. History must retain its identity.
        try std.testing.expectError(error.FileNotFound, temporary.dir.statFile(std.testing.io, "trace.jsonl", .{}));
        const saved = (try history.loadAlloc(std.testing.allocator)).?;
        defer std.testing.allocator.free(saved);
        try std.testing.expect(std.mem.indexOf(u8, saved, "boundary=event_decode reason=oversized") != null);
        try std.testing.expect(std.mem.indexOf(u8, saved, agent.core_manifest_sha256) != null);
    } else {
        const trace = try temporary.dir.readFileAlloc(std.testing.io, "trace.jsonl", std.testing.allocator, .limited(2 * 1024 * 1024));
        defer std.testing.allocator.free(trace);
        if (std.mem.eql(u8, mode, "fixture-error")) {
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "\"kind\":\"request\""));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "\"kind\":\"fixture_error\""));
            try std.testing.expect(std.mem.indexOf(u8, trace, "Controlled fixture assertion") != null);
        } else if (std.mem.eql(u8, mode, "auto-background-timeout")) {
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "\"kind\":\"fixture_error\""));
            try std.testing.expect(std.mem.indexOf(u8, trace, "BashOutput did not exit within 1000 ms") != null);
        } else try std.testing.expect(std.mem.indexOf(u8, trace, "fixture_error") == null);
        if (std.mem.startsWith(u8, mode, "auto-background-")) {
            try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, trace, "\"kind\":\"request\""));
            try std.testing.expect(std.mem.indexOf(u8, trace, "\"kind\":\"bash-auto-backgrounded\"") != null);
            const wait_prefix = "{\"kind\":\"bash-background-wait\"";
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, wait_prefix));
            const wait_start = std.mem.indexOf(u8, trace, wait_prefix) orelse return error.MissingBashOutputWait;
            const waited = try std.json.parseFromSlice(struct {
                kind: []const u8,
                status: []const u8,
                is_error: bool,
                returned_on: []const u8,
                waited_ms: i64,
            }, std.testing.allocator, std.mem.sliceTo(trace[wait_start..], '\n'), .{});
            defer waited.deinit();
            try std.testing.expect(!waited.value.is_error);
            if (std.mem.eql(u8, mode, "auto-background-timeout")) {
                try std.testing.expectEqualStrings("running", waited.value.status);
                try std.testing.expectEqualStrings("deadline", waited.value.returned_on);
                try std.testing.expect(waited.value.waited_ms >= 900);
                try std.testing.expect(waited.value.waited_ms <= 20_000);
            } else try std.testing.expectEqualStrings("exited", waited.value.status);
        }
        if (std.mem.eql(u8, mode, "managed-interpreter")) {
            const start = std.mem.indexOf(u8, trace, "{\"kind\":\"generation-restart\"") orelse return error.MissingRestartEvidence;
            std.debug.print("{s}\n", .{std.mem.sliceTo(trace[start..], '\n')});
        }
        if (std.mem.eql(u8, mode, "consumer-starvation")) {
            const saved = (try history.loadAlloc(std.testing.allocator)).?;
            defer std.testing.allocator.free(saved);
            try std.testing.expect(std.mem.indexOf(u8, saved, "Synthetic stream chunk.") != null);
            try std.testing.expect(std.mem.indexOf(u8, saved, "queue_capacity_failure") == null);
            try std.testing.expect(std.mem.indexOf(u8, saved, "event_pipeline_failure") == null);
        }
    }
    if (std.mem.eql(u8, mode, "deny")) try std.testing.expectError(error.FileNotFound, temporary.dir.statFile(std.testing.io, "denied.txt", .{}));
    var snapshot: [256 * 1024]u8 = undefined;
    const encoded = try control.writeAggregateFixture(&snapshot);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "office-pipeline-synthetic-key") == null);
}

test "Office component production Bash reads its retired generation across primary Host restart" {
    if (!try std.testing.environ.contains(std.testing.allocator, "METAWORK_OFFICE_INPUT_DIR")) return error.SkipZigTest;
    try qualify("managed-interpreter");
}

test "Bash file changes and approvals reach their owning Product Run" {
    for ([_][]const u8{ "bash-search", "bash-write", "bash-background" }) |mode| try qualify(mode);
}

test "Office canonical Product pipeline tools, legitimate failures, denial and multi-run" {
    for ([_][]const u8{ "success", "nonzero", "deny", "multi-run" }) |mode| try qualify(mode);
}

test "Office Bash automatic backgrounding waits for the original command to exit" {
    try qualify("auto-background-slow");
}

test "Office Bash automatic backgrounding fails when the bounded wait expires" {
    try qualify("auto-background-timeout");
}

test "Office canonical Product pipeline retries and closes streaming cancellation" {
    for ([_][]const u8{ "retry", "stream-interruption", "cancel" }) |mode| try qualify(mode);
}

test "Office fixture assertions fail without Provider retries" {
    try qualify("fixture-error");
}

test "Office canonical Product executor retains real callback rejection identity in terminal history" {
    try qualify("callback-budget");
}

test "Office canonical stream survives consumer backpressure and retains the full response" {
    try qualify("consumer-starvation");
}

/// Product init queues personal discovery as soon as a canonical home exists,
/// and asset mutation is refused for as long as that query is in flight. Wait
/// for the fact admission is gated on, and for a snapshot that holds what the
/// previous step wrote.
fn awaitPersonalCatalog(control: *control_api.Runtime) !void {
    _ = try control.selectSkillScope(.management, .personal);
    for (0..5000) |_| {
        try control.drainAgentEvents();
        const available = control.skillCatalog();
        if (try control_api.TestSupport.personalCatalogSettled(control) and
            (available.availability == .ready or available.availability == .degraded)) return;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    return error.SkillCatalogTimeout;
}

fn hasSkill(projection: anytype, name: []const u8) bool {
    for (projection.skills) |skill| if (std.mem.eql(u8, skill.invocation_name, name)) return true;
    return false;
}

// The built-in root ships beside the application, which a user can move or
// replace while it runs. Losing it leaves only the built-in Skill out of the
// next query; personal Skills stay, read through canonical Core.
test "Skill catalog keeps personal Skills when the built-in root disappears after startup" {
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "home/.agents/skills/personal-marker");
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "home/.agents/skills/personal-marker/SKILL.md", .data = "---\nname: personal-marker\ndescription: Personal marker\n---\nMarker.\n" });
    try temporary.dir.createDirPath(std.testing.io, "builtin/office");
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "builtin/office/SKILL.md", .data = "---\nname: office\ndescription: Built-in marker\n---\nMarker.\n" });
    const home = try temporary.dir.realPathFileAlloc(std.testing.io, "home", std.testing.allocator);
    defer std.testing.allocator.free(home);
    const builtin_root = try temporary.dir.realPathFileAlloc(std.testing.io, "builtin", std.testing.allocator);
    defer std.testing.allocator.free(builtin_root);
    const runtime = try agent.Runtime.init(std.testing.io, std.testing.allocator, .{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const enablement_path: config_file.testing.Directory = try .of(temporary.dir);
    var enablement: f.product_skill.enablement.FileStore = .{ .file = enablement_path.file(.skill_enablement) };
    var configuration = f.productControlConfiguration();
    configuration.directories.canonical_user_home = home;
    configuration.builtin_skill_root = builtin_root;
    configuration.skill_enablement = .{ .file_store = &enablement };
    var control = try control_api.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 4,
        .max_tasks = 1,
        .max_runs_per_task = 1,
    }, configuration);
    defer control.deinit();
    try awaitPersonalCatalog(&control);
    const before = control.skillCatalog();
    try std.testing.expect(hasSkill(before, "office"));
    try std.testing.expect(hasSkill(before, "personal-marker"));
    try temporary.dir.deleteTree(std.testing.io, "builtin");
    try control.refreshSkillCatalog();
    try awaitPersonalCatalog(&control);
    const after = control.skillCatalog();
    try std.testing.expectEqual(@TypeOf(after.availability).ready, after.availability);
    try std.testing.expect(!hasSkill(after, "office"));
    try std.testing.expect(hasSkill(after, "personal-marker"));
}

const resource_skill = "---\nname: qa-resource-context\ndescription: QA-only marker\n---\n" ++
    "When explicitly invoked, read the bundled qa-reference.txt, then reply exactly QA_SKILL_OK_7429 followed by its reference marker. Do not modify files or access links.\n";

fn skillControl(
    runtime: *agent.Runtime,
    root: []const u8,
    management: @FieldType(control_api.Configuration, "skill_management"),
    enablement: *f.product_skill.enablement.FileStore,
) !control_api.Runtime {
    var configuration = f.productControlConfiguration();
    configuration.directories.canonical_user_home = root;
    configuration.run_clock.now_unix_ms_fn = struct {
        fn now(_: ?*anyopaque) ?u64 {
            return 1_800_000_000_000;
        }
    }.now;
    configuration.skill_management = management;
    configuration.skill_enablement = .{ .file_store = enablement };
    return control_api.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{
        .worker_count = 1,
        .queue_capacity = 4,
        .max_tasks = 1,
        .max_runs_per_task = 2,
    }, configuration);
}

/// Runs the only Skill of a new Task and expects the marker from its resource.
fn runResourceSkill(control: *control_api.Runtime, directory: std.Io.Dir, work: []const u8, mode: []const u8) !void {
    const task_id = try control.createTask(.{ .workspace_root = work, .trust = .explicitly_trusted, .approval_mode = .full_access }, try control_api.TestSupport.fixtureModelSelection(control));
    const task = control.testTask(task_id).?;
    const workspace_id = task.durable.workspace_id;
    _ = (try control.selectSkillScope(.composer, .{ .project = .{ .workspace_id = workspace_id, .workspace_epoch = try control.workspaceEpoch(workspace_id) } })).?.available;
    for (0..5000) |_| {
        try control.drainAgentEvents();
        const available = try control.workspaceCatalog(workspace_id);
        if (available.availability == .ready or available.availability == .degraded) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else return error.SkillCatalogTimeout;
    const catalog = try control.workspaceCatalog(workspace_id);
    try std.testing.expectEqual(@as(usize, 1), catalog.skills.len);
    const input: control_api.TaskRunInput = if (std.mem.eql(u8, mode, "skill-resource-typed")) .{ .skill = .{
        .skill_id = catalog.skills[0].skill_id,
        .catalog_revision = catalog.revision,
        .selection_revision = catalog.selection_revision.?,
        .argument_values = &.{},
    } } else .{ .text = "Invoke qa-resource-context, read the bundled qa-reference.txt and return its marker. Do not search outside the Skill." };
    const id = try f.runPreparedTask(control, task_id, input);
    for (0..10000) |_| {
        try control.drainAgentEvents();
        if (task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else return error.SkillResourceTimeout;
    const run = state.findRun(task.durable.runs, id).?;
    const terminal = state.productTerminalFacts(run).?;
    try std.testing.expectEqual(task_api.RunOutcome.completed, terminal.outcome);
    try std.testing.expect(std.mem.indexOf(u8, run.assistant.list.items, "QA_SKILL_OK_7429 QA028_DIRECTORY_REFERENCE_7429") != null);
    try std.testing.expect(run.event_stream_finalized);
    const trace = try directory.readFileAlloc(std.testing.io, "trace.jsonl", std.testing.allocator, .limited(256 * 1024));
    defer std.testing.allocator.free(trace);
    try std.testing.expect(std.mem.indexOf(u8, trace, "fixture_error") == null);
    try std.testing.expect(std.mem.indexOf(u8, trace, "skill-resource-read") != null);
}

// Same canonical runtime, Product executor and local Provider infrastructure;
// the asset is the issue's relative-only definition, imported through Product.
test "Skill resource context reads a managed import through tool and typed inputs" {
    for ([_][]const u8{ "skill-resource-tool", "skill-resource-typed" }) |mode| {
        var temporary = std.testing.tmpDir(.{ .iterate = true });
        defer temporary.cleanup();
        const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(root);
        for ([_][]const u8{ "source", "stage", "work" }) |dir| try temporary.dir.createDir(std.testing.io, dir, .default_dir);
        const source = try std.fs.path.join(std.testing.allocator, &.{ root, "source" });
        defer std.testing.allocator.free(source);
        const stage = try std.fs.path.join(std.testing.allocator, &.{ root, "stage" });
        defer std.testing.allocator.free(stage);
        const work = try std.fs.path.join(std.testing.allocator, &.{ root, "work" });
        defer std.testing.allocator.free(work);
        try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "source/SKILL.md", .data = resource_skill });
        try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "source/qa-reference.txt", .data = "QA028_DIRECTORY_REFERENCE_7429" });
        var provider = try Provider.start(root, mode);
        defer provider.deinit();
        const runtime = try agent.Runtime.init(std.testing.io, std.testing.allocator, .{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        var vault: Vault = .{};
        defer std.crypto.secureZero(u8, &vault.key);
        const store_path: config_file.testing.Directory = try .of(temporary.dir);
        var store: f.product_skill.management.FileStore = .{ .file = store_path.file(.skill_installations) };
        const enablement_path: config_file.testing.Directory = try .of(temporary.dir);
        var enablement: f.product_skill.enablement.FileStore = .{ .file = enablement_path.file(.skill_enablement) };
        var control = try skillControl(runtime, root, .{ .file_store = &store, .staging_root = stage }, &enablement);
        defer control.deinit();
        try control.startCustomProviders(f.models_ports.testing.files(root), vault.capability());
        defer control.stopCustomProviders();
        try configureProvider(&control, provider.endpoint);
        try awaitPersonalCatalog(&control);
        const preparation = try control.prepareSkillImport(source, .local_directory, .{ .scope = .personal });
        try control.preflightSkillImport(preparation.id, preparation.revision, preparation.effect);
        const installed = try control.commitSkillImport(preparation.id, preparation.revision, preparation.effect);
        try awaitPersonalCatalog(&control);
        try runResourceSkill(&control, temporary.dir, work, mode);

        _ = try control.uninstallSkill(installed.install_id);
        try awaitPersonalCatalog(&control);
        const after_uninstall = control.skillCatalog();
        try std.testing.expectEqual(@as(usize, 0), after_uninstall.skills.len);
        try std.testing.expectEqual(@as(usize, 0), after_uninstall.issues.len);

        try temporary.dir.createDir(std.testing.io, ".agents/skills/external-review", .default_dir);
        try temporary.dir.writeFile(std.testing.io, .{
            .sub_path = ".agents/skills/external-review/SKILL.md",
            .data = "---\nname: external-review\ndescription: Manually copied skill\n---\nReview.\n",
        });
        try control.refreshSkillCatalog();
        try awaitPersonalCatalog(&control);
        const external_catalog = control.skillCatalog();
        try std.testing.expectEqual(@as(usize, 1), external_catalog.skills.len);
        const external = external_catalog.skills[0];
        try std.testing.expectEqualStrings("external-review", external.invocation_name);
        var management_storage: [8192]u8 = undefined;
        const management_view = try control.readSkillScope(.management, .personal, &management_storage);
        try std.testing.expect(std.mem.indexOf(u8, management_view, "\"installId\":null,\"sourceKind\":\"external\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, management_view, "\"canUninstall\":true") != null);
        try std.testing.expectError(error.StaleCatalog, control.uninstallExternalSkill(external.skill_id, "stale"));
        _ = try temporary.dir.statFile(std.testing.io, ".agents/skills/external-review/SKILL.md", .{ .follow_symlinks = false });
        const removed = try control.uninstallExternalSkill(external.skill_id, external_catalog.revision);
        try std.testing.expect(removed.verification_pending);
        try awaitPersonalCatalog(&control);
        try std.testing.expectEqual(@as(usize, 0), control.skillCatalog().skills.len);
        try std.testing.expectEqual(@as(usize, 0), control.skillCatalog().issues.len);
        try std.testing.expectError(error.FileNotFound, temporary.dir.statFile(std.testing.io, ".agents/skills/external-review", .{ .follow_symlinks = false }));
    }
}

// The record says only which Skills MetaWork installed. The Skills are their
// files: without it they run as before, listed as Skills put there by hand.
test "Skill resource context survives a damaged installation record" {
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    for ([_][]const u8{ "source", "stage", "work" }) |dir| try temporary.dir.createDir(std.testing.io, dir, .default_dir);
    const source = try std.fs.path.join(std.testing.allocator, &.{ root, "source" });
    defer std.testing.allocator.free(source);
    const stage = try std.fs.path.join(std.testing.allocator, &.{ root, "stage" });
    defer std.testing.allocator.free(stage);
    const work = try std.fs.path.join(std.testing.allocator, &.{ root, "work" });
    defer std.testing.allocator.free(work);
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "source/SKILL.md", .data = resource_skill });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "source/qa-reference.txt", .data = "QA028_DIRECTORY_REFERENCE_7429" });
    const mode = "skill-resource-typed";
    var provider = try Provider.start(root, mode);
    defer provider.deinit();
    const runtime = try agent.Runtime.init(std.testing.io, std.testing.allocator, .{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    var vault: Vault = .{};
    defer std.crypto.secureZero(u8, &vault.key);
    const store_path: config_file.testing.Directory = try .of(temporary.dir);
    var store: f.product_skill.management.FileStore = .{ .file = store_path.file(.skill_installations) };
    const enablement_path: config_file.testing.Directory = try .of(temporary.dir);
    var enablement: f.product_skill.enablement.FileStore = .{ .file = enablement_path.file(.skill_enablement) };
    {
        var control = try skillControl(runtime, root, .{ .file_store = &store, .staging_root = stage }, &enablement);
        defer control.deinit();
        try awaitPersonalCatalog(&control);
        const preparation = try control.prepareSkillImport(source, .local_directory, .{ .scope = .personal });
        try control.preflightSkillImport(preparation.id, preparation.revision, preparation.effect);
        _ = try control.commitSkillImport(preparation.id, preparation.revision, preparation.effect);
        try awaitPersonalCatalog(&control);
        var storage: [8192]u8 = undefined;
        const view = try control.readSkillScope(.management, .personal, &storage);
        try std.testing.expect(std.mem.indexOf(u8, view, "\"sourceKind\":\"local_directory\"") != null);
    }

    const damaged = "{ not a record";
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = config_file.Config.skill_installations.fileName(), .data = damaged });
    var control = try skillControl(runtime, root, .{ .file_store = &store, .staging_root = stage, .restored_bytes = damaged }, &enablement);
    defer control.deinit();
    try control.startCustomProviders(f.models_ports.testing.files(root), vault.capability());
    defer control.stopCustomProviders();
    try configureProvider(&control, provider.endpoint);
    try awaitPersonalCatalog(&control);
    try std.testing.expectError(error.FileNotFound, temporary.dir.statFile(std.testing.io, config_file.Config.skill_installations.fileName(), .{}));

    var storage: [8192]u8 = undefined;
    const view = try control.readSkillScope(.management, .personal, &storage);
    for ([_][]const u8{
        "\"installId\":null,\"sourceKind\":\"external\"",
        "\"managementState\":\"externally_managed\"",
        "\"canExport\":false,\"canReimport\":false,\"canUninstall\":true",
        "\"enabled\":true",
    }) |fact| {
        errdefer std.debug.print("missing {s} in {s}\n", .{ fact, view });
        try std.testing.expect(std.mem.indexOf(u8, view, fact) != null);
    }
    try runResourceSkill(&control, temporary.dir, work, mode);
    // Importing it again offers to replace those files, which records it again.
    const again = try control.prepareSkillImport(source, .local_directory, .{ .scope = .personal });
    try std.testing.expect(again.effect == .replace_directory);
    try control.preflightSkillImport(again.id, again.revision, again.effect);
    _ = try control.commitSkillImport(again.id, again.revision, again.effect);
    try awaitPersonalCatalog(&control);
    const managed = try control.readSkillScope(.management, .personal, &storage);
    try std.testing.expect(std.mem.indexOf(u8, managed, "\"canExport\":true,\"canReimport\":true,\"canUninstall\":true") != null);
}

test "canonical saturated stream and slow history return to the main loop for Stop" {
    try qualify("slow-stop");
}
