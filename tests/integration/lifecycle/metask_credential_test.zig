//! Real Account/Models/Product lifecycle with a synthetic Core ABI.
//! Expired-token rejection is injected; this does not claim live Metask evidence.
const fixture = @import("lifecycle_fixture");
const std = fixture.std;
const account = fixture.account;
const account_coordinator = fixture.account_coordinator;
const control_api = fixture.product_control;
const coordinator_api = fixture.models_coordinator;
const models = fixture.models_contract;
const fake_core = &fixture.fake_core;

const access_a = "synthetic-lifecycle-access-a";
const access_b = "synthetic-lifecycle-access-b";
const model_id = "glm-5.3-flash";
/// A Responses-only model: switching to it needs a new Session, not setModel.
const responses_model_id = "glm-5.3-responses";
const catalog_with_responses = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"" ++ model_id ++ "\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}}}},{\"id\":\"" ++ responses_model_id ++ "\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"responses\":{\"supported\":true}}}}]}";
/// The Task's own model, with another declaration or another endpoint.
const catalog_own_model_with_images = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"" ++ model_id ++ "\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}},\"input\":{\"image\":{\"supported\":true}}}}]}";
const catalog_own_model_on_responses = "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"" ++ model_id ++ "\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"responses\":{\"supported\":true}}}}]}";
const switched_principal = "different-principal";
/// Initial stored refresh token and the one issued by the login exchange.
const switch_secrets = [_][]const u8{ access_a, access_b, "synthetic-lifecycle-refresh-a", "synthetic-lifecycle-refresh-0" };

const Network = struct {
    expected_access: []const u8 = access_a,
    catalog_calls: std.atomic.Value(usize) = .init(0),
    refresh_calls: std.atomic.Value(usize) = .init(0),
    fail_catalog: bool = false,
    /// The catalog answers 401, as for a token the gateway refuses.
    refuse_catalog: bool = false,
    login_principal: []const u8 = "credential-lifecycle",
    catalog_drift: bool = false,
    own_change: enum { none, declaration, protocol } = .none,
    responses_model: bool = false,
    rotate_token: bool = true,
    next_access: ?[]const u8 = null,
    /// A refresh attempt fails this way instead of rotating.
    refresh_failure: ?account.TransportError = null,
    refresh_attempts: std.atomic.Value(usize) = .init(0),
    /// Keeps a catalog request underway.
    hold_catalog: std.atomic.Value(bool) = .init(false),

    fn wake(_: *anyopaque) void {}

    fn refresh(context: *anyopaque, request: account.TransportRequest, buffer: []u8) account.TransportError!account.TransportResponse {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (request.kind == .refresh_token) {
            _ = self.refresh_attempts.fetchAdd(1, .monotonic);
            if (self.refresh_failure) |failure| return failure;
        }
        if (request.kind == .userinfo) {
            const body = std.fmt.bufPrint(buffer, "{{\"sub\":\"{s}\",\"name\":\"Synthetic user\",\"client_id\":\"metawork\",\"authorization_id\":\"synthetic-authorization\"}}", .{self.login_principal}) catch return error.ResponseTooLarge;
            return .{ .status = 200, .body = body };
        }
        if (request.kind != .refresh_token and request.kind != .exchange_code) return error.ProtocolFailed;
        const refresh_index = if (request.kind == .refresh_token) self.refresh_calls.fetchAdd(1, .monotonic) + 1 else 0;
        const body = std.fmt.bufPrint(buffer, "{{\"access_token\":\"{s}\",\"refresh_token\":\"synthetic-lifecycle-refresh-{d}\",\"token_type\":\"Bearer\",\"expires_in\":3600}}", .{ self.next_access orelse if (self.rotate_token) access_b else access_a, refresh_index }) catch return error.ResponseTooLarge;
        return .{ .status = 200, .body = body };
    }

    fn catalog(context: *anyopaque, request: fixture.metask_transport.Request, buffer: []u8) fixture.metask_transport.TransportError!fixture.metask_transport.Response {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (request.kind != .models or !std.mem.eql(u8, request.bearer orelse "", self.expected_access)) return error.ProtocolFailed;
        _ = self.catalog_calls.fetchAdd(1, .monotonic);
        for (0..5000) |_| {
            if (!self.hold_catalog.load(.acquire)) break;
            std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch return error.NetworkFailed;
        }
        if (self.fail_catalog) return .{ .status = 503, .body = "unavailable" };
        if (self.refuse_catalog) return .{ .status = 401, .body = "" };
        const renewed = std.mem.eql(u8, self.expected_access, access_b);
        const body = if (self.responses_model) catalog_with_responses else if (self.own_change == .declaration and renewed) catalog_own_model_with_images else if (self.own_change == .protocol and renewed) catalog_own_model_on_responses else if (self.catalog_drift and std.mem.eql(u8, self.expected_access, access_a)) "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"catalog-default-model\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}}}},{\"id\":\"" ++ model_id ++ "\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}}}}]}" else "{\"object\":\"list\",\"has_more\":false,\"data\":[{\"id\":\"" ++ model_id ++ "\",\"object\":\"model\",\"type\":\"model\",\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}}}}]}";
        @memcpy(buffer[0..body.len], body);
        return .{ .status = 200, .body = buffer[0..body.len] };
    }

    // No Custom Provider is created; any credential-vault access is a bug in
    // this Metask-only composition. Account has its own in-memory platform.
    fn generate(_: *anyopaque, _: *[fixture.models_ports.credential_slot_bytes]u8) anyerror!void {
        return error.UnexpectedVaultAccess;
    }
    fn store(_: *anyopaque, _: []const u8, _: []const u8) anyerror!void {
        return error.UnexpectedVaultAccess;
    }
    fn get(_: *anyopaque, _: []const u8, _: []u8) anyerror!?[]const u8 {
        return error.UnexpectedVaultAccess;
    }
    fn delete(_: *anyopaque, _: []const u8) anyerror!void {
        return error.UnexpectedVaultAccess;
    }
};

/// A login renews a Task's Session at its commit unless the Session is busy
/// compacting or exporting a checkpoint; then the renewal is deferred and
/// Account hands the credential over on a later turn. Turn Account, then
/// Control, on each wake, in the order the app's effects wake does, until the
/// Task holds the current generation with nothing deferred. Only a wake moves
/// this on, so a busy Session that never wakes Product fails here.
fn awaitCredentialHandoff(wake_loop: *fixture.LifecycleWakeLoop, control: *control_api.Runtime, accounts: *account_coordinator.Coordinator, task_id: u64) !void {
    const task = control.testTask(task_id).?;
    const generation = accounts.runtime.authorization().use().ready;
    for (0..5000) |_| {
        if (!task.runtime.credential_renewal_deferred and
            task.runtime.executionConst().?.credential_generation == generation) return;
        if (wake_loop.pending.load(.acquire) != 0) {
            accounts.drain();
            try wake_loop.drain(control);
        } else try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    return error.CredentialHandoffDidNotSettle;
}

fn drainCatalog(coordinator: *coordinator_api.Coordinator) !void {
    for (0..5000) |_| {
        coordinator.drain();
        if (coordinator.catalog_job == null) return;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    return error.CatalogDidNotSettle;
}

/// Force the worker into checkpoint export after renewal's state observation.
const CheckpointRotationAllocator = struct {
    parent: std.mem.Allocator = std.testing.allocator,
    armed: bool = true,

    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.armed) {
            self.armed = false;
            fake_core.releaseControlled();
            fake_core.waitCheckpointExportEntered();
        }
        return self.parent.rawAlloc(len, alignment, ra);
    }
    fn resize(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.parent.rawResize(bytes, alignment, len, ra);
    }
    fn remap(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.parent.rawRemap(bytes, alignment, len, ra);
    }
    fn free(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.parent.rawFree(bytes, alignment, ra);
    }
};

fn createTask(control: *control_api.Runtime, workspace: u64) !u64 {
    return createTaskWithMode(control, workspace, .manual);
}

fn createTaskWithMode(control: *control_api.Runtime, workspace: u64, mode: control_api.ApprovalMode) !u64 {
    const view = control.modelsView();
    const provider = view.providers[0];
    return control.createTaskInWorkspace(workspace, try control.workspaceEpoch(workspace), .{
        .target = .{ .source_id = models.metask_source_id, .model_id = model_id },
        .expected_source_generation = provider.source_generation,
        .expected_catalog_generation = provider.catalog_generation,
    }, null, null, .{ .interactive = mode });
}

fn runCalls() usize {
    fake_core.lock();
    defer fake_core.unlock();
    return fake_core.run_calls;
}

fn runAndExpect(wake_loop: *fixture.LifecycleWakeLoop, control: *control_api.Runtime, task_id: u64, operation: []const u8, expected: fixture.product_task.RunOutcome) !void {
    const task = control.testTask(task_id).?;
    const previous_calls = runCalls();
    const accepted = try control.sendInput(operation, task_id, .{ .text = "Reply with a short text; do not call tools." });
    try std.testing.expectEqual(.accepted, accepted.outcome);
    for (0..5000) |_| {
        try wake_loop.drain(control);
        if (runCalls() > previous_calls and task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else {
        if (task.runtime.restore_job) |job| if (job.rebind) |rebind|
            std.debug.print("isolated input stalled: phase={s}, binding_commit={s}\n", .{ @tagName(rebind.phase), @tagName(job.binding_commit) });
        return error.RunDidNotSettle;
    }
    try std.testing.expectEqual(previous_calls + 1, runCalls());
    const run = fixture.product_task.testing.policy_module.latestTerminalRun(task).?;
    const terminal = fixture.product_task.testing.state_module.productTerminalFacts(run).?;
    try std.testing.expectEqual(expected, terminal.outcome);
    if (expected == .failed) {
        try std.testing.expectEqual(.provider_failure, terminal.cause.?);
        try std.testing.expectEqual(.absent, terminal.diagnostic_disposition);
        try std.testing.expectEqual(.reusable, terminal.session_disposition_at_completion);
    }
    // Slots grow only for records, so the Run holds no Tool record at all.
    var records: usize = 0;
    for (run.tools) |tool| {
        if (tool != null) records += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), records);
}

test "Metask token rotation renews an idle old Task without changing its model intent" {
    try characterizeCredentialExpiry(.rotation);
}

test "Metask token rotation and Task input survive unrelated corrupt Schedule storage" {
    try characterizeCredentialExpiryWithSchedule(.rotation, true);
}

test "Metask hard expiry with no refresh underway renews on the next message and runs it once" {
    try characterizeCredentialExpiry(.expiry);
}

test "Metask unsent renewal fails the waiting message once and its resend runs after the retry" {
    try characterizeCredentialExpiry(.renewal_unsent);
}

test "Metask renewal with an unknown outcome signs out as a restart would and blocks for sign-in" {
    try characterizeCredentialExpiry(.renewal_lost);
}

test "Metask token expiry and its renewal keep the catalog and hold a new Task back" {
    try characterizeCredentialExpiry(.recovery_keeps_catalog);
}

test "Metask message sent while a restart confirms the login runs once after it" {
    try characterizeCredentialExpiry(.restart_confirms);
}

test "Metask detached Task waits while a login is confirmed, for that attempt only" {
    try characterizeCredentialExpiry(.detached_confirms);
}

test "Metask restart without a connection keeps the login and each message waits for one attempt" {
    try characterizeCredentialExpiry(.restart_unreachable);
}

test "Metask sign-in over a signed-in account is refused and keeps its generation and catalog" {
    try characterizeCredentialExpiry(.login_cancelled);
}

test "Metask explicit relogin of the same principal lets an old Task continue without restart" {
    try characterizeCredentialExpiry(.relogin);
}

test "Metask account replacement lets an old Task continue with the new account credential" {
    try characterizeCredentialExpiry(.account_switch);
}

test "Metask relogin during an active Run renews it in place without changing its binding" {
    try characterizeCredentialExpiry(.relogin_during_run);
}

test "Metask account replacement during an active Run renews it in place without changing its binding" {
    try characterizeCredentialExpiry(.account_switch_during_run);
}

test "Metask logout during an active Run keeps its credential and lets the Run finish" {
    try characterizeCredentialExpiry(.logout_during_run);
}

test "Metask logout then another account login moves inference and Models authority to the new account" {
    try characterizeCredentialExpiry(.account_switch_after_logout);
}

test "Metask catalog refresh failure after a renewal stays out of sight, and a failed load fails its message once until a retry" {
    try characterizeCredentialExpiry(.catalog_failure);
}

test "Metask catalog without content refused for its token loads by itself once Account renews" {
    try characterizeCredentialExpiry(.catalog_unauthorized);
}

test "Metask catalog loading defers an attached Task until the load completes, and a renewal defers nothing" {
    try characterizeCredentialExpiry(.catalog_loading_attached);
}

test "Metask catalog loading defers a detached Task until the load completes, and a renewal defers nothing" {
    try characterizeCredentialExpiry(.catalog_loading_detached);
}

test "Metask Task retries failed Session close before explicit input retry" {
    try characterizeCredentialExpiry(.session_close_retry);
}

test "Metask rejected credential update does not replay a Run and permits one explicit retry" {
    try characterizeCredentialExpiry(.update_rejected);
}

test "Metask credential update contract failure poisons the Session without replay" {
    try characterizeCredentialExpiry(.update_contract);
}

test "Metask restore underway during a renewal attaches and renews at the next admission" {
    try characterizeCredentialExpiry(.candidate_rotation);
}

test "Metask restore candidate never borrows credentials after relogin" {
    try characterizeCredentialExpiry(.candidate_relogin);
}

test "Metask restore rejects a candidate across relogin even when token bytes are unchanged" {
    try characterizeCredentialExpiry(.candidate_same_token_relogin);
}

test "Metask queued input reuses the Session renewed during an active Run" {
    try characterizeCredentialExpiry(.queued_rotation);
}

test "Metask renewed main Agent and automatic reviewer use the same new credential" {
    try characterizeCredentialExpiry(.reviewer);
}

test "Metask original configuration restored across an account switch renews to the new account at the next admission" {
    try characterizeCredentialExpiry(.rebind_original_account_switch);
}

test "Metask original configuration restored across relogin is rebuilt with the current credential for the selected model" {
    try characterizeCredentialExpiry(.rebind_original_relogin);
}

test "Metask original configuration restored across a renewal renews at the next admission" {
    try characterizeCredentialExpiry(.rebind_original_renewal);
}

test "Metask manual compaction uses the credential of the current login" {
    try characterizeCredentialExpiry(.compact_rotation);
}

test "Metask manual compaction after a restored original configuration rebinds before it compacts" {
    try characterizeCredentialExpiry(.compact_rebind_original_relogin);
}

test "Metask logout blocks old Tasks until the next login" {
    try characterizeCredentialExpiry(.logout);
}

test "Metask detached Task restores with the current credential after relogin" {
    try characterizeCredentialExpiry(.detached);
}

test "Metask detached Task restores with the new account credential after account replacement" {
    try characterizeCredentialExpiry(.detached_account_switch);
}

test "Metask catalog change to other models keeps the Session and renews it in place" {
    try characterizeCredentialExpiry(.catalog_drift);
}

test "Metask model's own declaration or protocol change rebuilds its Session once" {
    for ([_]Scenario{ .own_declaration, .own_protocol }) |scenario| try characterizeCredentialExpiry(scenario);
}

test "Metask unadopted additional input survives credential renewal exactly once" {
    try characterizeCredentialExpiry(.continuation_rotation);
}

test "Metask continuation with unchanged credential does not recreate the Session" {
    try characterizeCredentialExpiry(.continuation_unchanged);
}

test "Metask stopping a continuation during renewal never resubmits it" {
    try characterizeCredentialExpiry(.continuation_cancelled);
}

test "Metask relogin not yet accepted by Models rejects pending continuation input" {
    try characterizeCredentialExpiry(.continuation_stale_auth);
}

test "Metask hard expiry during continuation renewal prevents the next Run" {
    try characterizeCredentialExpiry(.continuation_expired);
}

test "Metask automatic title goes out beside the first Run with the credential of that moment" {
    try characterizeCredentialExpiry(.title_admission);
}

test "Metask renewal defers when checkpoint starts after its state observation" {
    try characterizeCredentialExpiry(.checkpoint_rotation);
}

test "Metask idle renewal does not self-wake while history maintenance is not ready" {
    try characterizeCredentialExpiry(.retirement_not_ready);
}

test "Metask waiting approval Run resumes with the renewed credential" {
    try characterizeCredentialExpiry(.waiting_ui_rotation);
}

test "Metask rejected update terminates an active Run once without replay" {
    try characterizeCredentialExpiry(.active_update_rejected);
}

test "Metask renewal allocation failure terminates before Core mutation" {
    try characterizeCredentialExpiry(.active_update_oom);
}

test "Metask long Run retains more than 128 rotations and protects unrelated Task titles" {
    try characterizeCredentialExpiry(.many_rotations);
}

const Scenario = enum { detached_confirms, recovery_keeps_catalog, restart_confirms, restart_unreachable, login_cancelled, retirement_not_ready, checkpoint_rotation, title_admission, waiting_ui_rotation, active_update_rejected, active_update_oom, many_rotations, rotation, expiry, renewal_unsent, renewal_lost, relogin, relogin_during_run, account_switch_during_run, logout_during_run, rebind_original_account_switch, rebind_original_relogin, rebind_original_renewal, account_switch, account_switch_after_logout, logout, detached, detached_account_switch, catalog_failure, catalog_unauthorized, catalog_loading_attached, catalog_loading_detached, session_close_retry, catalog_drift, own_declaration, own_protocol, update_rejected, update_contract, candidate_rotation, candidate_relogin, candidate_same_token_relogin, queued_rotation, continuation_rotation, continuation_unchanged, continuation_cancelled, continuation_stale_auth, continuation_expired, reviewer, compact_rotation, compact_rebind_original_relogin };

/// The Models coordinator's platform clock and its one timer.
const CatalogHost = struct {
    now_ms: u64 = 1_000,
    /// The wait of the timer armed now.
    armed_ms: ?u64 = null,
    /// How many times a retry's short wait was armed.
    retries: usize = 0,

    fn port(self: *CatalogHost) coordinator_api.Coordinator.Host {
        return .{ .context = self, .now_ns_fn = now, .start_timer_fn = start, .cancel_timer_fn = cancel };
    }

    fn now(context: ?*anyopaque) u64 {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        return self.now_ms * std.time.ns_per_ms;
    }

    fn start(context: ?*anyopaque, id: u64, interval: u64, repeats: bool) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        try std.testing.expect(id == coordinator_api.timer_id and !repeats and interval != 0);
        const ms = interval / std.time.ns_per_ms;
        // A retry waits seconds; the beat waits minutes.
        if (ms <= 2_000) self.retries += 1;
        self.armed_ms = ms;
    }

    fn cancel(context: ?*anyopaque, id: u64) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (id == coordinator_api.timer_id) self.armed_ms = null;
    }

    /// The armed timer fires: time moves on by its wait.
    fn fire(self: *CatalogHost, coordinator: *coordinator_api.Coordinator) !void {
        const wait = self.armed_ms orelse return error.CatalogTimerNotArmed;
        self.now_ms += wait;
        coordinator.onTimer();
    }
};

fn characterizeCredentialExpiry(scenario: Scenario) !void {
    try characterizeCredentialExpiryWithSchedule(scenario, false);
}

fn characterizeCredentialExpiryWithSchedule(scenario: Scenario, corrupt_schedule: bool) !void {
    const continuation = switch (scenario) {
        .continuation_rotation, .continuation_unchanged, .continuation_cancelled, .continuation_stale_auth, .continuation_expired => true,
        else => false,
    };
    const continuation_failure = continuation and scenario != .continuation_rotation and scenario != .continuation_unchanged;
    const renewed_token = if (scenario == .continuation_unchanged or scenario == .candidate_same_token_relogin) access_a else access_b;
    fake_core.reset();
    fake_core.setCheckpointGeneration(1);
    var wake_loop: fixture.LifecycleWakeLoop = .{};
    const runtime = try fixture.createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 2, .event_ready_notifier = .{ .context = &wake_loop, .notify_fn = fixture.LifecycleWakeLoop.agentWake } });
    defer {
        fixture.shutdownTestComposition(runtime) catch unreachable;
        fixture.deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(home);
    var checkpoints = try fixture.product_task.checkpoint_store.FileStore.init(std.testing.io, home);
    defer checkpoints.deinit();
    var history = try fixture.product_task.history.FileStore.init(std.testing.io, home);
    defer history.deinit();
    var typed_history: History = .{ .file_store = &history };
    defer typed_history.deinit();
    var review = ReviewProbe{};
    var configuration = fixture.productControlConfiguration();
    configuration.change_notifier = .{ .context = &wake_loop, .wake = fixture.LifecycleWakeLoop.wake };
    if (scenario == .reviewer or scenario == .title_admission) configuration.completion_factory = .{ .context = &review, .create_fn = ReviewProbe.create };
    configuration.task_persistence = typed_history.capability();
    configuration.checkpoint_store = .{ .file_store = &checkpoints };
    const attachment_root = try std.fs.path.join(std.testing.allocator, &.{ home, "retry-attachments" });
    defer std.testing.allocator.free(attachment_root);
    var attachments = if (scenario == .catalog_failure) try control_api.AttachmentFileStore.init(std.testing.io, std.testing.allocator, attachment_root) else null;
    defer if (attachments) |*store| store.deinit();
    if (attachments) |*store| {
        configuration.attachment_store = store;
        configuration.attachment_images = .{ .decode_fn = control_api.TestSupport.attachment_images.decode };
    }
    configuration.directories.canonical_user_home = home;
    if (corrupt_schedule) configuration.schedule_persistence = .{ .enabled = true, .restored_bytes = "not-json" };
    var control = try control_api.Runtime.init(std.testing.allocator, std.testing.io, runtime.runtimePort(), .{ .worker_count = 1, .queue_capacity = 2, .max_tasks = 2, .max_runs_per_task = 5 }, configuration);
    defer control.deinit();
    if (corrupt_schedule) try std.testing.expectEqual(.corrupt, control.schedule.persistenceHealth());
    defer fake_core.releaseControlledRestore();
    defer fake_core.releaseControlled();

    var network: Network = .{ .catalog_drift = scenario == .catalog_drift, .own_change = if (scenario == .own_declaration) .declaration else if (scenario == .own_protocol) .protocol else .none, .responses_model = scenario == .rebind_original_account_switch or scenario == .rebind_original_relogin or scenario == .rebind_original_renewal or scenario == .compact_rebind_original_relogin, .rotate_token = scenario != .continuation_unchanged and scenario != .candidate_same_token_relogin };
    var account_runtime = account.Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), .{ .context = &network, .perform_fn = Network.refresh, .retire_fn = account.retireNothing }, account.TestSupport.loopbackEndpoint(), .{ .context = &network, .notify_fn = Network.wake });
    var platform: account.TestSupport.Platform = .{ .now_unix_seconds = 100 };
    account.TestSupport.attachPlatform(&account_runtime, &platform);
    defer {
        account.TestSupport.detachPlatform(&account_runtime);
        account_runtime.deinit();
    }
    control.setAccountProjectionCredentials(account_runtime.accessTokenProjection());
    defer control.clearAccountProjectionCredentials();
    var accounts = account_coordinator.Coordinator.init(&account_runtime, control.accountCommitSink(), std.Thread.getCurrentId());
    var coordinator = coordinator_api.Coordinator.init(accounts.credentialSource(), .{ .context = &network, .perform_fn = Network.catalog }, control.modelsManagement(), std.Thread.getCurrentId(), std.testing.io);
    control.setMetaskCredentials(coordinator.metaskCredentials());
    var catalog_host: CatalogHost = .{};
    const runs_timing = scenario == .catalog_failure or scenario == .catalog_unauthorized or scenario == .catalog_drift or scenario == .own_declaration or scenario == .own_protocol;
    if (runs_timing) coordinator.setHost(catalog_host.port());
    coordinator.setProbeNotifier(.{ .context = &wake_loop, .notify_fn = struct {
        fn notify(context: *anyopaque) void {
            _ = fixture.LifecycleWakeLoop.wake(context);
        }
    }.notify });
    coordinator.start(fixture.models_ports.testing.files(home), .{ .context = &network, .generate_slot_fn = Network.generate, .store_fn = Network.store, .get_fn = Network.get, .delete_fn = Network.delete });
    defer coordinator.shutdown();
    // Product may consult the admission port while settling recovery at shutdown.
    defer {
        fake_core.releaseControlledRestore();
        fake_core.releaseControlled();
        control.shutdownExecutor();
    }
    control.setAccountAuthorization(accounts.authorizationQuery());
    accounts.setCredentialRenewal(control.metaskCredentialRenewal());
    accounts.setFollower(fixture.catalogFollower(&coordinator));
    // In front, so the beat runs where a scenario lets timing run.
    if (runs_timing) coordinator.setActive(true);
    try std.testing.expect(account_coordinator.TestSupport.commit(&accounts, try account.TestSupport.prepareAuthenticatedAndSchedule(&account_runtime, "credential-lifecycle", "Synthetic user", access_a, "synthetic-lifecycle-refresh-a", 200)).accepted);
    try drainCatalog(&coordinator);
    try std.testing.expectEqual(@as(usize, 1), network.catalog_calls.load(.acquire));
    try std.testing.expectEqual(.ready, control.modelsView().providers[0].catalog_state);

    const workspace = try control.openWorkspace(.{ .workspace_root = home, .trust = .explicitly_trusted });
    const old_id = try createTaskWithMode(&control, workspace, if (scenario == .reviewer) .auto_review else .manual);
    const old = control.testTask(old_id).?;
    const old_epoch = old.durable.binding_epoch;
    const old_source = old.runtime.executionConst().?.source_generation;
    const old_revision = old.durable.model_intent.?.revision;
    if (scenario == .title_admission) {
        review.title_success = true;
        fake_core.setSessionPlan(.controlled);
        _ = try control.sendInput("title-at-admission", old_id, .{ .text = "A title goes out with the Run." });
        defer fake_core.releaseControlled();
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            if (runCalls() == 1 and review.title_calls.load(.acquire) == 1) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.RunDidNotStart;
        // The Run is still held: the title did not wait for it.
        try std.testing.expect(old.runtime.active_operation != .none);
        try std.testing.expect(review.title_credential_matched.load(.acquire));
        // A renewal while the Run goes on leaves the request it already sent.
        platform.now_unix_seconds = 150;
        network.expected_access = access_b;
        try fixture.renewAccountToken(&accounts);
        try drainCatalog(&coordinator);
        fake_core.releaseControlled();
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            if (old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive() and
                !control.taskAuxiliaryCallPending(old_id)) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.RunDidNotSettle;
        control.syncLifecycle();
        try std.testing.expectEqual(@as(usize, 1), review.title_calls.load(.acquire));
        // The answer echoed the key the request carried; the title masks it.
        try std.testing.expect(old.durable.title_redacted);
        try std.testing.expect(std.mem.indexOf(u8, old.durable.title, access_a) == null);
        try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
        return;
    }
    try runAndExpect(&wake_loop, &control, old_id, "before-expiry", .completed);
    try std.testing.expectEqualStrings(access_a, old.runtime.executionConst().?.secret);
    try std.testing.expectEqualDeep(fixture.credentialDigest(access_a), fake_core.sessions[0].credential_digest);
    if (scenario == .expiry or scenario == .renewal_unsent or scenario == .renewal_lost) {
        try characterizeRenewal(scenario, &wake_loop, &control, &accounts, &platform, &coordinator, &network, old_id);
        return;
    }
    switch (scenario) {
        .detached_confirms => return characterizeDetachedConfirmation(&wake_loop, &control, &accounts, old_id),
        .recovery_keeps_catalog => return characterizeRecovery(&wake_loop, &control, &accounts, &platform, &coordinator, &network, old_id),
        .restart_unreachable => return characterizeUnreachableRestart(&wake_loop, &control, &accounts, &platform, &coordinator, &network, old_id),
        .restart_confirms => return characterizeRestart(&wake_loop, &control, &accounts, &platform, &coordinator, &network, old_id),
        .login_cancelled => return characterizeCancelledLogin(&wake_loop, &control, &accounts, &coordinator, &network, old_id),
        else => {},
    }
    if (scenario == .compact_rotation) {
        // An ordinary rotation is already renewed in place for an idle
        // attached Task. Compaction must admit that Session unchanged: same
        // binding, no second renewal and no rebuild.
        platform.now_unix_seconds = 150;
        network.expected_access = access_b;
        try fixture.renewAccountToken(&accounts);
        try drainCatalog(&coordinator);
        try std.testing.expectEqual(@as(usize, 1), fake_core.credential_updates);
        _ = try control.compactTaskAtBinding(old_id, old_epoch);
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            if (old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.CompactDidNotSettle;
        try std.testing.expectEqual(@as(usize, 1), fake_core.compact_calls);
        try std.testing.expectEqual(@as(usize, 1), fake_core.credential_updates);
        try std.testing.expectEqualStrings(access_b, old.runtime.executionConst().?.secret);
        try std.testing.expectEqualDeep(fixture.credentialDigest(access_b), fake_core.sessions[0].credential_digest);
        // The Session is reused; compaction renews in place, never rebuilds.
        try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
        try std.testing.expectEqual(old_epoch, old.durable.binding_epoch);
        return;
    }

    const rebuilds = scenario == .own_declaration or scenario == .own_protocol;
    const old_generation = old.durable.execution_generation;
    try std.testing.expect(old.durable.checkpoint != null);
    fake_core.setRestoredLogicalId(old.durable.checkpoint.?.session.logical_session_id);
    fake_core.setRestoreHistory(1, 0);
    fake_core.setRestoredModel(model_id);
    const default_revision = control.modelsView().selection_revision;
    if (scenario == .session_close_retry) {
        try std.testing.expect(!try control.retryTaskSessionClose(old_id, old_epoch));
        fake_core.failNextSessionDestroy();
        try std.testing.expect(try control_api.TestSupport.retryTaskSessionClose(&control, old_id));
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            if (old.runtime.close_failed) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.CloseFailureDidNotSettle;
        try expectBlocked(&control, old_id, "input-after-close-failed");
        const failed = control.task_runtime.retrySubmission(old_id, "input-after-close-failed").?;
        try std.testing.expectEqual(.session_close_failed, failed.reason.?);
        try std.testing.expectEqual(old_id, failed.blocking_task_id.?);
        const premature = try control.retryTaskInput(old_id, "input-after-close-failed", "premature-retry");
        try std.testing.expectEqual(.rejected, premature.outcome);
        try std.testing.expect(failed.retry_payload != null);
        try std.testing.expect(!control.task_runtime.hasInputReceipt(old_id, "premature-retry"));
        try std.testing.expect(!try control.retryTaskSessionClose(old_id, old_epoch + 1));
        try std.testing.expect(try control.retryTaskSessionClose(old_id, old_epoch));
        try std.testing.expect(!try control.retryTaskSessionClose(old_id, old_epoch));
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            if (old.runtime.attachment == .detached and old.runtime.close_thread == null) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.CloseRetryDidNotSettle;
        try std.testing.expectEqual(@as(usize, 1), runCalls());
        const retried = try control.retryTaskInput(old_id, "input-after-close-failed", "retry-after-close");
        try std.testing.expectEqual(.accepted, retried.outcome);
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            if (runCalls() == 2 and old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.SessionCloseInputDidNotFinish;
        try std.testing.expect(control.task_runtime.hasInputReceipt(old_id, "retry-after-close"));
        return;
    }
    if (scenario == .catalog_unauthorized) {
        // The catalog goes with the sign-out; the new login's load is
        // refused for its token, twice, and ends failed.
        network.refuse_catalog = true;
        network.expected_access = access_b;
        try relogin(&accounts);
        try drainCatalog(&coordinator);
        try std.testing.expectEqual(.loading, control.modelsView().providers[0].catalog_state);
        try std.testing.expectEqual(@as(usize, 1), catalog_host.retries);
        try catalog_host.fire(&coordinator);
        try drainCatalog(&coordinator);
        try std.testing.expectEqual(.failed, control.modelsView().providers[0].catalog_state);
        try std.testing.expectEqual(.catalog_unavailable, control.modelsView().providers[0].error_code);
        try std.testing.expectEqual(@as(usize, 3), network.catalog_calls.load(.acquire));
        // An Account publication with the same credential tries nothing.
        coordinator.follow(account_runtime.authorization());
        try std.testing.expect(coordinator.catalog_job == null);
        try std.testing.expectEqual(@as(usize, 3), network.catalog_calls.load(.acquire));
        // Account renews: the failed load tries once with the new credential,
        // out of sight, and the catalog is there.
        network.refuse_catalog = false;
        network.next_access = access_a;
        network.expected_access = access_a;
        platform.now_unix_seconds = platform.now_unix_seconds.? + 3540;
        try fixture.renewAccountToken(&accounts);
        try drainCatalog(&coordinator);
        try std.testing.expectEqual(@as(usize, 4), network.catalog_calls.load(.acquire));
        try std.testing.expectEqual(.ready, control.modelsView().providers[0].catalog_state);
        try std.testing.expectEqual(.idle, control.modelsView().operation);
        try runAndExpect(&wake_loop, &control, old_id, "after-catalog-recovered", .completed);
        return;
    }
    if (scenario == .catalog_loading_attached or scenario == .catalog_loading_detached) {
        if (scenario == .catalog_loading_detached) {
            try std.testing.expect(try control_api.TestSupport.retryTaskSessionClose(&control, old_id));
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (old.runtime.attachment == .detached and old.runtime.close_thread == null) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.DetachDidNotSettle;
        }
        // A renewal leaves the account's catalog as it is: nothing is
        // fetched, and nothing would wait.
        platform.now_unix_seconds = 150;
        network.expected_access = access_b;
        const before = control.modelsView().providers[0];
        try fixture.renewAccountToken(&accounts);
        try std.testing.expect(coordinator.catalog_job == null);
        try std.testing.expectEqual(.ready, control.modelsView().providers[0].catalog_state);
        try std.testing.expectEqual(before.catalog_generation, control.modelsView().providers[0].catalog_generation);
        try std.testing.expectEqual(@as(usize, 1), network.catalog_calls.load(.acquire));
        // Only an account without a catalog waits: here the one a new login
        // loads, held underway.
        network.hold_catalog.store(true, .release);
        defer network.hold_catalog.store(false, .release);
        try relogin(&accounts);
        try std.testing.expectEqual(.loading, control.modelsView().providers[0].catalog_state);
        try std.testing.expectEqual(.refreshing_catalog, control.modelsView().operation);
        const accepted = try control.sendInput("wait-for-model-catalog", old_id, .{ .text = "Send after the catalog is ready." });
        try std.testing.expectEqual(.accepted, accepted.outcome);
        try std.testing.expectEqual(.waiting, old.input_submissions.items[0].state);
        try std.testing.expectEqual(@as(usize, 1), runCalls());
        network.hold_catalog.store(false, .release);
        try drainCatalog(&coordinator);
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            if (runCalls() == 2 and old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.CatalogWaitDidNotFinish;
        try std.testing.expectEqual(@as(usize, 0), old.input_submissions.items.len);
        try std.testing.expectEqual(@as(usize, 2), runCalls());
        try std.testing.expect(control.task_runtime.hasInputReceipt(old_id, "wait-for-model-catalog"));
        return;
    }
    if (scenario == .detached or scenario == .detached_account_switch) {
        try std.testing.expect(try control_api.TestSupport.retryTaskSessionClose(&control, old_id));
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            if (old.runtime.attachment == .detached and old.runtime.close_thread == null) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.DetachDidNotSettle;
        if (scenario == .detached_account_switch) network.login_principal = switched_principal;
        network.expected_access = access_b;
        try relogin(&accounts);
        try drainCatalog(&coordinator);
        // The released Session is rebuilt from history with the current login.
        try expectOldTaskAdoptsLogin(&wake_loop, &control, old_id, "detached-after-login", 2);
        return;
    }
    if (scenario == .logout) {
        try std.testing.expect(accounts.commandSink().submit(.logout).accepted);
        try std.testing.expectEqual(.signed_out, account_runtime.view().state);
        try expectBlockedFor(&control, old_id, "logged-out", .metask_authorization_required);
        network.expected_access = access_b;
        try relogin(&accounts);
        try drainCatalog(&coordinator);
        try expectOldTaskAdoptsLogin(&wake_loop, &control, old_id, "logged-in-again", 1);
        return;
    }
    if (scenario == .account_switch_after_logout) {
        const before = control.modelsView().providers[0];
        try std.testing.expectEqualStrings("credential-lifecycle", before.principal_ref);
        try expectPersistedMetaskSource(tmp.dir, "credential-lifecycle", before.source_generation);
        try signOut(&accounts);
        try std.testing.expectEqual(.needs_authentication, control.modelsView().providers[0].catalog_state);
        try expectBlockedFor(&control, old_id, "signed-out", .metask_authorization_required);
        network.login_principal = switched_principal;
        network.expected_access = access_b;
        try relogin(&accounts);
        try drainCatalog(&coordinator);
        try expectSwitchedAccount(&wake_loop, &control, &accounts, tmp.dir, workspace, old_id, before.source_generation);
        return;
    }
    if (scenario == .relogin or scenario == .account_switch) {
        const previous_source_generation = control.modelsView().providers[0].source_generation;
        network.login_principal = if (scenario == .relogin) "credential-lifecycle" else switched_principal;
        network.expected_access = access_b;
        try relogin(&accounts);
        try drainCatalog(&coordinator);
        if (scenario == .account_switch) {
            try expectSwitchedAccount(&wake_loop, &control, &accounts, tmp.dir, workspace, old_id, previous_source_generation);
            return;
        }
        // Userinfo bound the new login to the same principal, so the source
        // and what models.json says of it stay as they were.
        const relogged = control.modelsView().providers[0];
        try std.testing.expectEqualStrings("credential-lifecycle", relogged.principal_ref);
        try std.testing.expectEqual(previous_source_generation, relogged.source_generation);
        try expectPersistedMetaskSource(tmp.dir, "credential-lifecycle", relogged.source_generation);
        // The idle Session receives the new login in place, without a new
        // binding or execution generation.
        try expectOldTaskAdoptsLogin(&wake_loop, &control, old_id, "replaced-authorization", 1);
        try std.testing.expectEqual(@as(usize, 1), fake_core.credential_updates);
        try std.testing.expectEqual(old_epoch, old.durable.binding_epoch);
        try std.testing.expectEqual(old_generation, old.durable.execution_generation);
        try std.testing.expectEqual(old_revision, old.durable.model_intent.?.revision);
        const new_id = try createTask(&control, workspace);
        // Before any admission could correct it.
        try std.testing.expectEqual(account_runtime.authorization().use().ready, control.testTask(new_id).?.runtime.executionConst().?.credential_generation);
        try runAndExpect(&wake_loop, &control, new_id, "new-authorization", .completed);
        return;
    }
    // Selecting the original model again admits the restored Session as it is.
    const reselects_original = scenario == .rebind_original_account_switch or scenario == .rebind_original_renewal;
    if (reselects_original or scenario == .rebind_original_relogin or
        scenario == .compact_rebind_original_relogin)
    {
        // Switching to a Responses model needs a new Session. Its restore
        // fails, so the rebind restores the original configuration, and the
        // next login or renewal completes while that restore is in progress.
        const before = control.modelsView().providers[0];
        _ = try control.selectTaskModel(old_id, .{
            .expected_selection_revision = old.durable.model_intent.?.revision,
            .target = .{ .source_id = models.metask_source_id, .model_id = responses_model_id },
            .expected_source_generation = before.source_generation,
            .expected_catalog_generation = before.catalog_generation,
        });
        fake_core.forceNextCheckpointRestoreStatus(fixture.wire.STATUS_CHECKPOINT_CORRUPT);
        fake_core.armControlledRestoreAfterCreate();
        // Neither Account's generation nor the candidate's.
        const original_credential = account_runtime.authorization().use().ready + 100;
        old.runtime.execution().?.credential_generation = original_credential;
        _ = try control.restoreTaskConversation(old_id, old_epoch);
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            fake_core.lock();
            const entered = fake_core.restore_entered;
            fake_core.unlock();
            if (entered) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.OriginalRestoreDidNotStart;
        try std.testing.expectEqual(.restoring_original, old.runtime.restore_job.?.rebind.?.phase);
        if (scenario == .rebind_original_account_switch) network.login_principal = switched_principal;
        network.expected_access = access_b;
        if (scenario == .rebind_original_renewal) {
            platform.now_unix_seconds = 150;
            try fixture.renewAccountToken(&accounts);
        } else try relogin(&accounts);
        try drainCatalog(&coordinator);
        try std.testing.expectEqual(@as(usize, 0), fake_core.credential_updates);
        fake_core.releaseControlledRestore();
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            if (old.runtime.restore_job == null and !old.runtime.worker_leases.hasLive() and old.runtime.close_thread == null) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.RestoreDidNotSettle;
        // The original configuration is back, still holding the credential of
        // the login it was installed under.
        try std.testing.expect(old.runtime.hasAttachedSession());
        try std.testing.expect(old.runtime.last_restore_failure != null);
        try std.testing.expectEqual(old_epoch, old.durable.binding_epoch);
        try std.testing.expectEqual(old_generation, old.durable.execution_generation);
        try std.testing.expectEqualStrings(model_id, old.durable.execution_model);
        try std.testing.expectEqualStrings(access_a, old.runtime.executionConst().?.secret);
        try std.testing.expectEqual(original_credential, old.runtime.executionConst().?.credential_generation);
        try std.testing.expectEqual(@as(usize, 2), fake_core.session_created);
        fake_core.lock();
        const restores = fake_core.checkpoint_restores;
        fake_core.unlock();
        try std.testing.expectEqual(@as(usize, 2), restores);
        if (scenario == .compact_rebind_original_relogin) {
            // Compaction is a model entry: the selected Responses model still
            // differs from the restored Session, so this compaction is refused
            // and starts the rebind it needs. The next one runs on the Session
            // the current login rebuilt.
            try std.testing.expectError(error.RestoreBusy, control.compactTaskAtBinding(old_id, old_epoch));
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (old.runtime.restore_job == null and !old.runtime.worker_leases.hasLive() and
                    old.runtime.close_thread == null and old.runtime.active_operation == .none) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.RebindDidNotSettle;
            try std.testing.expectEqualStrings(access_b, old.runtime.executionConst().?.secret);
            try std.testing.expectEqual(old_epoch + 1, old.durable.binding_epoch);
            try std.testing.expectEqualStrings(responses_model_id, old.durable.execution_model);
            try std.testing.expectEqual(@as(usize, 0), fake_core.compact_calls);
            _ = try control.compactTaskAtBinding(old_id, old.durable.binding_epoch);
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.CompactDidNotSettle;
            try std.testing.expectEqual(@as(usize, 1), fake_core.compact_calls);
            try std.testing.expectEqualStrings(access_b, old.runtime.executionConst().?.secret);
            try std.testing.expectEqualDeep(fixture.credentialDigest(access_b), fake_core.sessions[2].credential_digest);
            // The rebind rebuilt the Session, so nothing was renewed in place.
            try std.testing.expectEqual(@as(usize, 0), fake_core.credential_updates);
            try std.testing.expectEqual(@as(usize, 1), runCalls());
            return;
        }
        if (reselects_original) {
            // Its next admission renews the credential in place.
            const current = control.modelsView().providers[0];
            _ = try control.selectTaskModel(old_id, .{
                .expected_selection_revision = old.durable.model_intent.?.revision,
                .target = .{ .source_id = models.metask_source_id, .model_id = model_id },
                .expected_source_generation = current.source_generation,
                .expected_catalog_generation = current.catalog_generation,
            });
            try expectOldTaskAdoptsLogin(&wake_loop, &control, old_id, "after-original-restore", 2);
            try std.testing.expectEqual(@as(usize, 1), fake_core.credential_updates);
            try std.testing.expectEqual(old_epoch, old.durable.binding_epoch);
            try std.testing.expectEqualStrings(model_id, old.durable.execution_model);
        } else {
            // The selected Responses model still differs from the restored
            // Session, so the next admission rebuilds it with the current login.
            try expectOldTaskAdoptsLogin(&wake_loop, &control, old_id, "after-original-restore", 3);
            try std.testing.expectEqual(@as(usize, 0), fake_core.credential_updates);
            try std.testing.expectEqual(old_epoch + 1, old.durable.binding_epoch);
            try std.testing.expectEqualStrings(responses_model_id, old.durable.execution_model);
        }
        // One new Run; the first Run and its input are not replayed.
        try std.testing.expectEqual(@as(usize, 2), runCalls());
        try std.testing.expect(old.durable.runs[2] == null);
        fake_core.lock();
        const settled_restores = fake_core.checkpoint_restores;
        fake_core.unlock();
        try std.testing.expectEqual(@as(usize, if (reselects_original) 2 else 3), settled_restores);
        return;
    }
    const restoring_candidate = scenario == .candidate_rotation or scenario == .candidate_relogin or scenario == .candidate_same_token_relogin;
    if (restoring_candidate) {
        try std.testing.expect(try control_api.TestSupport.retryTaskSessionClose(&control, old_id));
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            if (old.runtime.attachment == .detached and old.runtime.close_thread == null) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.DetachDidNotSettle;
        fake_core.armControlledRestoreAfterCreate();
        _ = try control.restoreTaskConversation(old_id, old.durable.binding_epoch);
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            fake_core.lock();
            const entered = fake_core.restore_entered;
            fake_core.unlock();
            if (entered) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.RestoreDidNotStart;
    }
    const login_during_run = scenario == .relogin_during_run or scenario == .account_switch_during_run or scenario == .logout_during_run;
    const held_run = scenario == .queued_rotation or login_during_run or continuation or scenario == .many_rotations or scenario == .waiting_ui_rotation or scenario == .active_update_rejected or scenario == .active_update_oom or scenario == .checkpoint_rotation;
    if (held_run) {
        fake_core.input_enabled = continuation;
        fake_core.setCheckpointGeneration(2);
        fake_core.setSessionPlan(if (scenario == .waiting_ui_rotation) .ui_wait else .controlled);
        const accepted = try control.sendInput("in-flight", old_id, .{ .text = "Finish the existing Run." });
        try std.testing.expectEqual(.accepted, accepted.outcome);
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            if (runCalls() == 2 and (scenario != .waiting_ui_rotation or old.runtime.pending_ui_request_id != 0)) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.RunDidNotStart;
        fake_core.setRestoreHistory(2, 0);
    }
    defer fake_core.releaseControlled();
    if (login_during_run) {
        const logout = scenario == .logout_during_run;
        if (logout) {
            // An Account commit that is no sign-out stops nothing.
            control.commitAccountChangeNoFail(.{ .fact = .{ .view = accounts.runtime.view() } });
            try std.testing.expectEqual(.none, old.durable.runs[1].?.pending_termination.load(.acquire));
            // A message waits behind the Run that signing out stops.
            const behind = try control.sendInput("behind-the-run", old_id, .{ .text = "Then reply once more." });
            try std.testing.expectEqual(.accepted, behind.outcome);
            try signOut(&accounts);
        } else {
            if (scenario == .account_switch_during_run) network.login_principal = switched_principal;
            network.expected_access = access_b;
            try relogin(&accounts);
            try drainCatalog(&coordinator);
            // Signing out on the way stops the held Run, and its worker then
            // exports the Run's checkpoint. A login committed during that
            // export reaches the Session on a later Account turn.
            try awaitCredentialHandoff(&wake_loop, &control, &accounts, old_id);
        }
        // A new login renews the admitted Run's Session like a token refresh;
        // logout leaves the credential it already holds. Neither changes its
        // binding or execution generation; only a logout stops the Run.
        const held = if (logout) access_a else access_b;
        try std.testing.expectEqualStrings(held, old.runtime.executionConst().?.secret);
        try std.testing.expectEqualDeep(fixture.credentialDigest(held), fake_core.sessions[0].credential_digest);
        try std.testing.expectEqual(@as(usize, if (logout) 0 else 1), fake_core.credential_updates);
        try std.testing.expect(!old.runtime.credential_update_failed);
        try std.testing.expectEqual(old_epoch, old.durable.binding_epoch);
        try std.testing.expectEqual(old_generation, old.durable.execution_generation);
        fake_core.releaseControlled();
        for (0..5000) |_| {
            try wake_loop.drain(&control);
            if (old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.RunDidNotSettle;
        // The fake core remembers the stop until it is rearmed, unlike Core;
        // the next Run then finishes as the held one would have.
        fake_core.rearmControlled();
        fake_core.releaseControlled();
        const terminal = fixture.product_task.testing.state_module.productTerminalFacts(&old.durable.runs[1].?).?;
        try std.testing.expectEqual(@as(usize, 2), runCalls());
        try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
        // Signing out, also on the way to another login, stopped the Run on
        // that login, for that reason.
        try std.testing.expectEqual(@as(?@TypeOf(terminal.cause.?), .account_logout), terminal.cause);
        if (logout) {
            // The stop did not fail it: it waited for a login and failed for
            // want of one, keeping what it said.
            const behind = control.task_runtime.retrySubmission(old_id, "behind-the-run") orelse
                return error.MessageBehindTheRunDidNotFail;
            try std.testing.expectEqual(.metask_authorization_required, behind.reason.?);
            try std.testing.expect(behind.retry_payload != null);
            try std.testing.expectEqualStrings(access_a, old.runtime.executionConst().?.secret);
            // Signed in again, it is sent again.
            network.expected_access = access_b;
            try relogin(&accounts);
            try drainCatalog(&coordinator);
            const resent = try control.retryTaskInput(old_id, "behind-the-run", "behind-the-run-again");
            try std.testing.expectEqual(.accepted, resent.outcome);
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (control.task_runtime.hasInputReceipt(old_id, "behind-the-run-again") and old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.ResentMessageDidNotRun;
            try std.testing.expectEqualStrings(access_b, old.runtime.executionConst().?.secret);
            return;
        }
        try expectOldTaskAdoptsLogin(&wake_loop, &control, old_id, "after-login-run", 1);
        try std.testing.expectEqual(@as(usize, 1), fake_core.credential_updates);
        return;
    }
    var checkpoint_rotation_allocator: CheckpointRotationAllocator = .{};
    if (scenario == .checkpoint_rotation) {
        fake_core.controlNextCheckpointExport();
        old.runtime.execution().?.allocator = checkpoint_rotation_allocator.allocator();
    }
    defer if (scenario == .checkpoint_rotation) {
        old.runtime.execution().?.allocator = std.testing.allocator;
        fake_core.releaseCheckpointExport();
    };
    var renewal_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    if (scenario == .active_update_oom) old.runtime.execution().?.allocator = renewal_allocator.allocator();
    // Every remaining scenario rotates the token before it expires; the
    // block bounds the credential-writer override deferred inside it.
    {
        platform.now_unix_seconds = 150;
        network.expected_access = renewed_token;
        network.fail_catalog = scenario == .catalog_failure or scenario == .many_rotations;
        if (scenario == .update_rejected or scenario == .update_contract or scenario == .active_update_rejected) {
            fake_core.forced_update_credential_status = if (scenario == .update_contract) fixture.wire.STATUS_BUSY else fixture.wire.STATUS_INVALID_ARGUMENT;
        }
        const previous_credentials = control.task_persistence.credentials_fn;
        defer control.task_persistence.credentials_fn = previous_credentials;
        if (scenario == .retirement_not_ready) control.task_persistence.credentials_fn = struct {
            fn credentials(_: ?*anyopaque, _: []const []const u8, _: bool, _: fixture.product_task.history.CredentialScrub) fixture.product_task.history.CredentialStatus {
                return .{ .epoch = 1, .ready = false };
            }
        }.credentials;
        try fixture.renewAccountToken(&accounts);
        try drainCatalog(&coordinator);
        if (scenario == .catalog_drift or rebuilds) {
            // A renewal fetches nothing; the changed catalog arrives with
            // the next beat, asked with the renewed token.
            try std.testing.expectEqual(@as(usize, 1), network.catalog_calls.load(.acquire));
            try catalog_host.fire(&coordinator);
            try drainCatalog(&coordinator);
        }
        if (scenario == .retirement_not_ready) {
            for (0..32) |_| {
                if (wake_loop.pending.load(.acquire) == 0) break;
                try wake_loop.drain(&control);
            } else return error.CredentialRetirementDidNotQuiesce;
            try std.testing.expectEqualStrings(access_b, old.runtime.executionConst().?.secret);
            try std.testing.expectEqual(@as(usize, 0), old.runtime.executionConst().?.retired_credentials.items.len);
            try std.testing.expectEqual(.write_failed, control.history_writer.health);
            const security_epoch = control.projectionSecurityEpoch();
            for (0..3) |_| try control.drainAgentEvents();
            try std.testing.expectEqual(security_epoch, control.projectionSecurityEpoch());
            try std.testing.expectEqual(@as(usize, 0), wake_loop.pending.load(.acquire));
            try std.testing.expectEqual(@as(usize, 1), fake_core.credential_updates);
            return;
        }
        if (scenario == .checkpoint_rotation) {
            try std.testing.expect(!checkpoint_rotation_allocator.armed);
            try std.testing.expect(old.runtime.credential_renewal_deferred);
            try std.testing.expect(!old.runtime.credential_update_failed);
            try std.testing.expectEqualStrings(access_a, old.runtime.executionConst().?.secret);
            try std.testing.expectEqual(@as(usize, 0), fake_core.credential_updates);
            old.runtime.execution().?.allocator = std.testing.allocator;
            fake_core.releaseCheckpointExport();
            for (0..5000) |_| {
                accounts.drain();
                try wake_loop.drain(&control);
                if (!old.runtime.credential_renewal_deferred and old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.DeferredCredentialDidNotSettle;
            try std.testing.expectEqualStrings(access_b, old.runtime.executionConst().?.secret);
            try std.testing.expectEqual(@as(usize, 1), fake_core.credential_updates);
            try std.testing.expectEqual(@as(u64, 2), old.durable.checkpoint.?.session.last_run_id);
            try std.testing.expectEqual(.none, old.durable.checkpoint_attempt);
            try std.testing.expectEqual(@as(usize, 2), runCalls());
            try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
            return;
        }
        if (restoring_candidate) {
            if (scenario == .candidate_relogin or scenario == .candidate_same_token_relogin) {
                try relogin(&accounts);
                try drainCatalog(&coordinator);
            }
            fake_core.releaseControlledRestore();
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (old.runtime.restore_job == null and !old.runtime.worker_leases.hasLive() and old.runtime.close_thread == null) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.RestoreDidNotSettle;
            try std.testing.expectEqual(@as(usize, 0), fake_core.credential_updates);
            if (scenario == .candidate_rotation) {
                // A renewal leaves the catalog and its generation as they
                // were, so the restore underway is still exact: it attaches
                // with the credential it was resolved with, and the next
                // admission renews that in place.
                try std.testing.expectEqual(.attached, std.meta.activeTag(old.runtime.attachment));
                try std.testing.expectEqualStrings(access_a, old.runtime.executionConst().?.secret);
                try std.testing.expect(old.runtime.executionConst().?.credential_generation != account_runtime.authorization().use().ready);
                try runAndExpect(&wake_loop, &control, old_id, "after-restore-across-renewal", .completed);
                try std.testing.expectEqual(@as(usize, 1), fake_core.credential_updates);
                try std.testing.expectEqualStrings(renewed_token, old.runtime.executionConst().?.secret);
                try std.testing.expectEqual(account_runtime.authorization().use().ready, old.runtime.executionConst().?.credential_generation);
                return;
            }
            try std.testing.expectEqual(.detached, std.meta.activeTag(old.runtime.attachment));
            try std.testing.expectEqual(@as(usize, 1), runCalls());
            // A new explicit restore obtains the current config and login.
            // Refresh or login never repairs or restarts the stale candidate.
            _ = try control.restoreTaskConversation(old_id, old.durable.binding_epoch);
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.RestoreDidNotSettle;
            try std.testing.expectEqualStrings(renewed_token, old.runtime.executionConst().?.secret);
            try std.testing.expectEqual(account_runtime.authorization().use().ready, old.runtime.executionConst().?.credential_generation);
            try std.testing.expectEqual(@as(usize, 1), runCalls());
            return;
        }
        if (scenario == .active_update_rejected or scenario == .active_update_oom) {
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.RunDidNotSettle;
            const terminal = fixture.product_task.testing.state_module.productTerminalFacts(&old.durable.runs[1].?).?;
            try std.testing.expectEqual(.failed, terminal.outcome);
            try std.testing.expectEqual(if (scenario == .active_update_oom) fixture.product_task.testing.state_module.RunCause.resource_limit else .agent_failure, terminal.cause.?);
            try std.testing.expectEqual(@as(usize, if (scenario == .active_update_oom) 0 else 1), fake_core.credential_updates);
            try std.testing.expectEqual(@as(usize, 2), runCalls());
            try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
            var current = (try account_runtime.credential()).?;
            defer current.deinit();
            try std.testing.expectEqualStrings(access_b, current.access_token);
            for (0..5) |_| try wake_loop.drain(&control);
            try std.testing.expectEqual(@as(usize, 2), runCalls());
            return;
        }
        if (scenario == .waiting_ui_rotation) {
            try std.testing.expectEqualStrings(access_b, old.runtime.executionConst().?.secret);
            try std.testing.expectEqual(@as(usize, 1), old.runtime.executionConst().?.retired_credentials.items.len);
            try control.respondUi(old_id, old.runtime.active_run_id, old.runtime.pending_ui_request_id, .{ .permission = .allow_once });
            fake_core.releaseControlled();
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.RunDidNotSettle;
            try std.testing.expectEqual(.completed, fixture.product_task.testing.state_module.productTerminalFacts(&old.durable.runs[1].?).?.outcome);
            try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
            try std.testing.expectEqual(@as(usize, 0), old.runtime.executionConst().?.retired_credentials.items.len);
            return;
        }
        if (scenario == .many_rotations) {
            var token_buffer: [64]u8 = undefined;
            for (0..130) |index| {
                const token = try std.fmt.bufPrint(&token_buffer, "synthetic-lifecycle-rotation-{d}", .{index});
                network.next_access = token;
                platform.now_unix_seconds = platform.now_unix_seconds.? + 3540;
                network.expected_access = token;
                try fixture.renewAccountToken(&accounts);
                try drainCatalog(&coordinator);
            }
            try std.testing.expectEqual(@as(usize, 131), fake_core.credential_updates);
            try std.testing.expectEqual(@as(usize, 131), old.runtime.executionConst().?.retired_credentials.items.len);
            try std.testing.expectEqual(@as(usize, 133), old.durable.runs[1].?.redactionSecrets().len);
            try std.testing.expect(control.task_runtime.containsExecutionCredential(access_a));
            // A is long expired, but its operation is still live. Its value
            // must remain known to global projection, including another Task.
            network.fail_catalog = false;
            _ = coordinator.refreshCatalog();
            try drainCatalog(&coordinator);
            const other_id = try createTask(&control, workspace);
            try control.renameTask(other_id, access_a);
            try std.testing.expect(std.mem.indexOf(u8, control.testTask(other_id).?.durable.title, access_a) == null);
            const snapshot_buffer = try std.testing.allocator.alloc(u8, 1024 * 1024);
            defer std.testing.allocator.free(snapshot_buffer);
            const snapshot = try control_api.TestSupport.writeAggregateFixture(&control, snapshot_buffer);
            try std.testing.expect(std.mem.indexOf(u8, snapshot, access_a) == null);
            fake_core.releaseControlled();
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.RunDidNotSettle;
            try std.testing.expectEqual(@as(usize, 0), old.runtime.executionConst().?.retired_credentials.items.len);
            try std.testing.expect(!control.task_runtime.containsExecutionCredential(access_a));
            try std.testing.expectEqual(@as(usize, 2), runCalls());
            try std.testing.expectEqual(old_epoch, old.durable.binding_epoch);
            try std.testing.expectEqual(old_generation, old.durable.execution_generation);
            return;
        }
        if (scenario == .catalog_failure) {
            // A renewal fetches nothing; the next beat's refresh fails out
            // of sight, and the message runs with the renewed token.
            const before = control.modelsView().providers[0];
            try std.testing.expectEqual(@as(usize, 1), network.catalog_calls.load(.acquire));
            try catalog_host.fire(&coordinator);
            try drainCatalog(&coordinator);
            try std.testing.expectEqual(@as(usize, 2), network.catalog_calls.load(.acquire));
            try std.testing.expectEqual(.ready, control.modelsView().providers[0].catalog_state);
            try std.testing.expectEqual(before.catalog_generation, control.modelsView().providers[0].catalog_generation);
            try std.testing.expectEqual(.idle, control.modelsView().operation);
            try runAndExpect(&wake_loop, &control, old_id, "after-failed-refresh", .completed);
            try std.testing.expectEqualStrings(access_b, old.runtime.executionConst().?.secret);
            try std.testing.expectEqualDeep(fixture.credentialDigest(access_b), fake_core.sessions[0].credential_digest);
            try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
            // Without content the load someone waits for gets one more try,
            // and only then fails what waited.
            try relogin(&accounts);
            try drainCatalog(&coordinator);
            try std.testing.expectEqual(.loading, control.modelsView().providers[0].catalog_state);
            const retries = catalog_host.retries;
            var descriptors: [1]control_api.AttachmentDescriptor = undefined;
            const staged = try control.stageAttachments(&.{.{ .display_name = "test.png", .bytes = control_api.TestSupport.attachment_images.png }}, &descriptors);
            const id = staged[0].id;
            const image = try control.sendInput("image-before-retry", old_id, .{ .multimodal = .{ .text = "Check this image", .attachment_ids = &.{id} } });
            try std.testing.expectEqual(.accepted, image.outcome);
            try std.testing.expect(control.task_runtime.retrySubmission(old_id, "image-before-retry") == null);
            try catalog_host.fire(&coordinator);
            try drainCatalog(&coordinator);
            try std.testing.expectEqual(retries, catalog_host.retries);
            try std.testing.expectEqual(.failed, control.modelsView().providers[0].catalog_state);
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (control.task_runtime.retrySubmission(old_id, "image-before-retry") != null) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.WaitingMessageDidNotFail;
            const failed = control.task_runtime.retrySubmission(old_id, "image-before-retry").?;
            try std.testing.expectEqual(.models_catalog_failed, failed.reason.?);
            try std.testing.expect(failed.payload == null);
            try std.testing.expectEqual(@as(usize, 0), failed.retry_payload.?.attachments[0].bytes.len);
            try std.testing.expect(!control.releaseAttachment(id));
            // The person's retry loads it; the resend then runs once.
            network.fail_catalog = false;
            try std.testing.expect(coordinator.refreshCatalog().accepted);
            try drainCatalog(&coordinator);
            try std.testing.expectEqual(.ready, control.modelsView().providers[0].catalog_state);
            const calls = network.catalog_calls.load(.acquire);
            coordinator.onTimer();
            try std.testing.expectEqual(calls, network.catalog_calls.load(.acquire));
            const retried = try control.retryTaskInput(old_id, "image-before-retry", "new-image-operation");
            try std.testing.expectEqual(.accepted, retried.outcome);
            const duplicate = try control.retryTaskInput(old_id, "image-before-retry", "duplicate-image-operation");
            try std.testing.expectEqual(.accepted, duplicate.outcome);
            try std.testing.expectEqualStrings("new-image-operation", duplicate.operationId());
            try std.testing.expect(control.task_runtime.hasInputReceipt(old_id, "new-image-operation"));
            try std.testing.expect(!control.task_runtime.hasInputReceipt(old_id, "duplicate-image-operation"));
            try std.testing.expect(control.task_runtime.retrySubmission(old_id, "image-before-retry").?.retry_payload == null);
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (runCalls() == 3 and old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.ImageRetryDidNotFinish;
            const run = fixture.product_task.testing.policy_module.latestTerminalRun(old).?;
            try std.testing.expectEqual(.completed, fixture.product_task.testing.state_module.productTerminalFacts(run).?.outcome);
            try std.testing.expectEqualStrings("new-image-operation", run.submission.?.operationId());
            return;
        }
        try std.testing.expectEqual(@as(usize, 1), network.refresh_calls.load(.acquire));
        // A renewal fetches no catalog; only a beat does.
        try std.testing.expectEqual(@as(usize, if (scenario == .catalog_drift or rebuilds) 2 else 1), network.catalog_calls.load(.acquire));
        try std.testing.expectEqual(old_source, control.modelsView().providers[0].source_generation);
        try std.testing.expectEqual(default_revision, control.modelsView().selection_revision);
        if (scenario == .catalog_drift or rebuilds) {
            try std.testing.expectEqualStrings(model_id, control.modelsView().default_selection.?.model_id);
            try std.testing.expectEqual(old_revision, old.durable.model_intent.?.revision);
        }
        if (scenario == .update_rejected or scenario == .update_contract) {
            try std.testing.expect(old.runtime.credential_update_failed);
            if (scenario == .update_rejected) try std.testing.expectEqualStrings(access_a, old.runtime.executionConst().?.secret);
            try std.testing.expectEqual(@as(usize, 1), fake_core.credential_updates);
            for (0..5) |_| try wake_loop.drain(&control);
            try std.testing.expectEqual(@as(usize, 1), fake_core.credential_updates);
            try std.testing.expectEqual(@as(usize, 1), runCalls());
            if (scenario == .update_rejected) {
                fake_core.forced_update_credential_status = null;
                try runAndExpect(&wake_loop, &control, old_id, "explicit-retry-current-token", .completed);
                try std.testing.expectEqual(@as(usize, 2), fake_core.credential_updates);
                try std.testing.expectEqualStrings(access_b, old.runtime.executionConst().?.secret);
            } else {
                for (0..5000) |_| {
                    try wake_loop.drain(&control);
                    if (old.runtime.attachment == .detached and old.runtime.close_thread == null) break;
                    try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
                } else return error.DetachDidNotSettle;
                try std.testing.expectEqual(@as(usize, 1), fake_core.session_destroyed);
                _ = try control.restoreTaskConversation(old_id, old.durable.binding_epoch);
                for (0..5000) |_| {
                    try wake_loop.drain(&control);
                    if (old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
                    try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
                } else return error.RestoreDidNotSettle;
                try std.testing.expectEqualStrings(access_b, old.runtime.executionConst().?.secret);
                try std.testing.expect(!old.runtime.credential_update_failed);
                try std.testing.expectEqual(@as(usize, 2), fake_core.session_created);
                try std.testing.expectEqual(@as(usize, 1), runCalls());
                return;
            }
            try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
            return;
        }
        if (scenario == .queued_rotation or continuation) {
            const queued = try control.sendInput("queued-after-rotation", old_id, .{ .text = "Start the next Run with the renewed token." });
            try std.testing.expectEqual(.accepted, queued.outcome);
            try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
            try std.testing.expectEqualStrings(renewed_token, old.runtime.executionConst().?.secret);
            if (continuation) {
                // The user inserts it into the Run in flight.
                try std.testing.expect(control.insertTaskInput(old_id, "queued-after-rotation") == .accepted);
                for (0..1000) |_| {
                    try wake_loop.drain(&control);
                    if (old.durable.runs[1].?.additional_inputs[0] != null) break;
                    try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
                } else return error.AdditionalInputNotSubmitted;
            }
            if (scenario == .continuation_cancelled) try control.stopTask(old_id);
            if (scenario == .continuation_stale_auth) try relogin(&accounts);
            if (scenario == .continuation_expired) platform.now_unix_seconds = 4000;
            fake_core.releaseControlled();
            if (continuation_failure) {
                for (0..5000) |_| {
                    try wake_loop.drain(&control);
                    // The pass that ends the continuation comes after the worker has gone.
                    if (old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive() and old.runtime.close_thread == null and
                        old.durable.runs[1].?.input_continuation_failure != null) break;
                    try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
                } else return error.RestoreDidNotSettle;
                const source = old.durable.runs[1].?;
                // A relogin signs out first, which stops the Run.
                const stopped = scenario == .continuation_cancelled or scenario == .continuation_stale_auth;
                try std.testing.expectEqual(if (stopped) fixture.product_task.RunOutcome.cancelled else .completed, fixture.product_task.testing.state_module.productTerminalFacts(&source).?.outcome);
                try std.testing.expect(source.input_continuation_failure != null);
                try std.testing.expect(!source.input_continuation_pending);
                try std.testing.expectEqual(.unadopted, source.additional_inputs[0].?.state);
                try std.testing.expect(source.additional_inputs[0].?.raw_input == null);
                try std.testing.expectEqual(@as(usize, 0), control.task_runtime.pending_input_bytes);
                for (0..10) |_| try wake_loop.drain(&control);
                try std.testing.expectEqual(@as(usize, 2), runCalls());
                return;
            }
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (runCalls() == 3 and old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.QueuedRunDidNotSettle;
            try std.testing.expectEqualStrings(renewed_token, old.runtime.executionConst().?.secret);
            try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
            if (continuation) {
                const source = old.durable.runs[1].?;
                const additional = source.additional_inputs[0].?;
                try std.testing.expectEqual(.transferred, additional.state);
                try std.testing.expectEqual(old.durable.runs[2].?.id, additional.transferred_to_run_id.?);
                try std.testing.expect(additional.raw_input == null);
                try std.testing.expect(source.input_continuation_failure == null);
                try std.testing.expectEqual(@as(usize, 0), control.task_runtime.pending_input_bytes);
                for (0..5) |_| try wake_loop.drain(&control);
                try std.testing.expectEqual(@as(usize, 3), runCalls());
            }
            return;
        }
        if (scenario == .rotation) {
            // Model an idle desktop before the sole post-refresh input. Earlier
            // baseline/catalog notifications must not rescue a missing handoff.
            for (0..100) |_| {
                try wake_loop.drain(&control);
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
            try std.testing.expectEqual(@as(usize, 0), wake_loop.pending.load(.acquire));
        }
        try runAndExpect(&wake_loop, &control, old_id, "rotated-before-old-expiry", .completed);
        if (scenario == .reviewer) {
            fake_core.setSessionPlan(.ui_wait);
            const accepted = try control.sendInput("review-new-authority", old_id, .{ .text = "Ask permission for this operation." });
            try std.testing.expectEqual(.accepted, accepted.outcome);
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (old.permissionReviewPhase() == .needs_user) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.ReviewDidNotSettle;
            try std.testing.expectEqual(@as(usize, 1), review.calls.load(.acquire));
            try std.testing.expect(review.credential_matched.load(.acquire));
            try std.testing.expectEqualDeep(fixture.credentialDigest(access_b), fake_core.sessions[0].credential_digest);
            // Reviewer HTTP failure does not fail the main Run or approve the tool.
            try std.testing.expectEqual(.run, std.meta.activeTag(old.runtime.active_operation));
            try control.respondUi(old_id, old.runtime.active_run_id, old.runtime.pending_ui_request_id, .{ .permission = .allow_once });
            fake_core.releaseControlled();
            for (0..5000) |_| {
                try wake_loop.drain(&control);
                if (old.runtime.active_operation == .none and !old.runtime.worker_leases.hasLive()) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.RunDidNotSettle;
            const run = fixture.product_task.testing.policy_module.latestTerminalRun(old).?;
            try std.testing.expectEqual(.completed, fixture.product_task.testing.state_module.productTerminalFacts(run).?.outcome);
            return;
        }
    }

    platform.now_unix_seconds = 201;
    var lease = try account_runtime.credential();
    defer if (lease) |*value| value.deinit();
    try std.testing.expectEqualStrings(access_b, lease.?.access_token);
    // A is now rejected by the synthetic provider. The existing Session must
    // already hold B without restoring history or replaying tools.
    fake_core.lock();
    fake_core.rejected_credential_digest = fixture.credentialDigest(access_a);
    fake_core.unlock();
    try runAndExpect(&wake_loop, &control, old_id, "expired-old-first", .completed);
    try runAndExpect(&wake_loop, &control, old_id, "expired-old-repeat", .completed);
    try std.testing.expectEqualStrings(access_b, old.runtime.executionConst().?.secret);
    // Three messages followed the change; only the first could rebuild.
    try std.testing.expectEqual(old_epoch + @as(u64, if (rebuilds) 1 else 0), old.durable.binding_epoch);
    if (rebuilds) try std.testing.expect(old_generation != old.durable.execution_generation) else try std.testing.expectEqual(old_generation, old.durable.execution_generation);
    try std.testing.expectEqual(@as(usize, if (rebuilds) 2 else 1), fake_core.session_created);
    try std.testing.expectEqual(@as(usize, if (rebuilds) 1 else 0), fake_core.session_destroyed);
    const new_id = try createTask(&control, workspace);
    try runAndExpect(&wake_loop, &control, new_id, "fresh-task-control", .completed);
    const new = control.testTask(new_id).?;
    try std.testing.expectEqualStrings(access_b, new.runtime.executionConst().?.secret);
    try std.testing.expectEqualDeep(fixture.credentialDigest(access_b), fake_core.sessions[if (rebuilds) 2 else 1].credential_digest);
    try std.testing.expectEqualStrings(old.durable.execution_model, new.durable.execution_model);
    try std.testing.expectEqual(old.durable.execution_protocol, new.durable.execution_protocol);
    try std.testing.expectEqual(old_revision, old.durable.model_intent.?.revision);
    var snapshot: [512 * 1024]u8 = undefined;
    const json = try control.writeAggregateFixture(&snapshot);
    for ([_][]const u8{ access_a, access_b, "synthetic-lifecycle-refresh-a", "synthetic-lifecycle-refresh-b" }) |secret|
        try std.testing.expect(std.mem.indexOf(u8, json, secret) == null);
}

/// The token expired with no refresh underway. The next message waits for the
/// one renewal the next tick starts, and that outcome decides it.
fn characterizeRenewal(
    scenario: Scenario,
    wake_loop: *fixture.LifecycleWakeLoop,
    control: *control_api.Runtime,
    accounts: *account_coordinator.Coordinator,
    platform: *account.TestSupport.Platform,
    coordinator: *coordinator_api.Coordinator,
    network: *Network,
    task_id: u64,
) !void {
    const task = control.testTask(task_id).?;
    // The durable store holds the credential the running session refreshes.
    try platform.setStoredRefreshToken("synthetic-lifecycle-refresh-a");
    network.refresh_failure = switch (scenario) {
        .renewal_unsent => error.NetworkNotSent,
        .renewal_lost => error.NetworkFailed,
        else => null,
    };
    platform.now_unix_seconds = 201;
    const accepted = try control.sendInput("after-expiry", task_id, .{ .text = "Reply with a short text; do not call tools." });
    try std.testing.expectEqual(.accepted, accepted.outcome);
    try std.testing.expectEqual(.waiting, lastSubmission(task).state);
    try std.testing.expectEqual(.metask_authorization_recovering, control_api.TestSupport.taskModelInputBlocker(control, task_id).?);
    try std.testing.expectEqual(.authenticated, control.accountView().state);
    // Observing the expiry starts nothing.
    try std.testing.expect(accounts.runtime.account.activeAttempt() == null);
    try std.testing.expectEqual(@as(usize, 0), network.refresh_attempts.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), runCalls());

    network.expected_access = access_b;
    try fixture.renewAccountToken(accounts);
    try std.testing.expectEqual(@as(usize, 1), network.refresh_attempts.load(.acquire));
    switch (scenario) {
        .expiry => {
            try drainCatalog(coordinator);
            try expectWaitingInputRuns(wake_loop, control, task_id, "after-expiry");
        },
        .renewal_unsent => {
            // The renewal it waited for failed unsent: it is not run, and the
            // verified session keeps recovering through its armed retry.
            control.syncLifecycle();
            const unsent = control.task_runtime.retrySubmission(task_id, "after-expiry") orelse
                return error.WaitingMessageDidNotFail;
            try std.testing.expectEqual(.metask_connection_unavailable, unsent.reason.?);
            try std.testing.expectEqual(.authenticated, control.accountView().state);
            try std.testing.expectEqual(.metask_authorization_recovering, control_api.TestSupport.taskModelInputBlocker(control, task_id).?);
            try std.testing.expectEqual(@as(usize, 1), runCalls());
            network.refresh_failure = null;
            const resent = try control.retryTaskInput(task_id, "after-expiry", "resent-after-reconnect");
            try std.testing.expectEqual(.accepted, resent.outcome);
            try std.testing.expectEqual(.waiting, lastSubmission(task).state);
            platform.now_unix_seconds = 231;
            try fixture.renewAccountToken(accounts);
            try std.testing.expectEqual(@as(usize, 2), network.refresh_attempts.load(.acquire));
            try drainCatalog(coordinator);
            try expectWaitingInputRuns(wake_loop, control, task_id, "resent-after-reconnect");
        },
        .renewal_lost => {
            // The outcome is unknown: the session ends now, as a restart ends it.
            try std.testing.expectEqual(.signed_out, control.accountView().state);
            try std.testing.expectEqual(.token_refresh_failed, control.accountView().error_code);
            control.syncLifecycle();
            const lost = control.task_runtime.retrySubmission(task_id, "after-expiry") orelse
                return error.WaitingMessageDidNotFail;
            try std.testing.expectEqual(.metask_authorization_required, lost.reason.?);
            try std.testing.expectEqual(.metask_authorization_required, control_api.TestSupport.taskModelInputBlocker(control, task_id).?);
            try std.testing.expectEqual(@as(usize, 1), runCalls());
            var restarted = account.Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), .{ .context = network, .perform_fn = Network.refresh, .retire_fn = account.retireNothing }, account.TestSupport.loopbackEndpoint(), .{ .context = network, .notify_fn = Network.wake });
            defer {
                account.TestSupport.detachPlatform(&restarted);
                restarted.deinit();
            }
            var restored = restarted.prepareStart(platform.ports());
            defer restored.deinit();
            try std.testing.expect(!restarted.takeRefreshAfterCommit(&restored));
            restarted.commit(&restored);
            // What may have been spent was deleted, so nothing is left to try.
            try std.testing.expectEqual(.signed_out, restarted.view().state);
            try std.testing.expectEqual(.none, restarted.view().error_code);
            try std.testing.expectEqual(@as(usize, 1), network.refresh_attempts.load(.acquire));
        },
        else => unreachable,
    }
    var snapshot: [512 * 1024]u8 = undefined;
    const json = try control.writeAggregateFixture(&snapshot);
    for ([_][]const u8{ access_a, access_b, "synthetic-lifecycle-refresh-a", "synthetic-lifecycle-refresh-1" }) |secret|
        try std.testing.expect(std.mem.indexOf(u8, json, secret) == null);
}

/// The account is the same and the renewal only replaces its credential, so
/// neither the catalog nor a catalog request underway is given up.
fn characterizeRecovery(
    wake_loop: *fixture.LifecycleWakeLoop,
    control: *control_api.Runtime,
    accounts: *account_coordinator.Coordinator,
    platform: *account.TestSupport.Platform,
    coordinator: *coordinator_api.Coordinator,
    network: *Network,
    task_id: u64,
) !void {
    try platform.setStoredRefreshToken("synthetic-lifecycle-refresh-a");
    try std.testing.expectEqual(.none, control.newTaskAdmissionView().metask);
    network.hold_catalog.store(true, .release);
    defer network.hold_catalog.store(false, .release);
    try std.testing.expect(coordinator.refreshCatalog().accepted);
    const job = coordinator.catalog_job.?;

    platform.now_unix_seconds = 201;
    try std.testing.expectEqual(.recovering, control.newTaskAdmissionView().metask);
    network.refresh_failure = error.NetworkNotSent;
    try fixture.renewAccountToken(accounts);
    try std.testing.expectEqual(.@"unreachable", control.newTaskAdmissionView().metask);
    try std.testing.expectEqual(job, coordinator.catalog_job.?);
    network.hold_catalog.store(false, .release);
    try drainCatalog(coordinator);
    const provider = control.modelsView().providers[0];
    try std.testing.expectEqual(.ready, provider.catalog_state);
    try std.testing.expect(provider.models.len != 0);
    try std.testing.expectError(error.ExecutionUnavailable, createTask(control, control.testTask(task_id).?.durable.workspace_id));

    _ = try control.sendInput("after-expiry", task_id, .{ .text = "Reply with a short text; do not call tools." });
    try std.testing.expectEqual(.waiting, lastSubmission(control.testTask(task_id).?).state);
    network.refresh_failure = null;
    network.expected_access = access_b;
    platform.now_unix_seconds = 231;
    try std.testing.expect(accounts.tick());
    // The retry keeps showing the failure until it has a result of its own.
    try std.testing.expectEqual(.@"unreachable", control.newTaskAdmissionView().metask);
    try std.testing.expectEqual(.ready, control.modelsView().providers[0].catalog_state);
    account.TestSupport.joinNetwork(accounts.runtime);
    accounts.drain();
    try std.testing.expectEqual(.none, control.newTaskAdmissionView().metask);
    try drainCatalog(coordinator);
    try expectWaitingInputRuns(wake_loop, control, task_id, "after-expiry");
}

/// A real restart leaves every Task detached. While the login is confirmed it
/// takes a message as an attached one does, and restores nothing for it.
fn characterizeDetachedConfirmation(wake_loop: *fixture.LifecycleWakeLoop, control: *control_api.Runtime, accounts: *account_coordinator.Coordinator, task_id: u64) !void {
    const Confirming = struct {
        epoch: u64 = 0,
        fn status(context: *anyopaque) fixture.account_contract.Authorization {
            const self: *@This() = @ptrCast(@alignCast(context));
            return .{ .checking = self.epoch };
        }
    };
    const task = control.testTask(task_id).?;
    try std.testing.expect(try control_api.TestSupport.retryTaskSessionClose(control, task_id));
    for (0..5000) |_| {
        try wake_loop.drain(control);
        if (task.runtime.attachment == .detached and task.runtime.close_thread == null) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else return error.DetachDidNotSettle;
    var confirming: Confirming = .{};
    control.setAccountAuthorization(.{ .context = &confirming, .status_fn = Confirming.status });
    defer control.setAccountAuthorization(accounts.authorizationQuery());

    _ = try control.sendInput("while-detached", task_id, .{ .text = "Reply with a short text; do not call tools." });
    for (0..5000) |_| {
        try wake_loop.drain(control);
        if (lastSubmission(task).metask_recovery_epoch != null) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else return error.DetachedMessageDidNotWait;
    try std.testing.expectEqual(.waiting, lastSubmission(task).state);
    confirming.epoch += 1;
    control.syncLifecycle();
    const unsent = control.task_runtime.retrySubmission(task_id, "while-detached") orelse
        return error.WaitingMessageDidNotFail;
    try std.testing.expectEqual(.metask_connection_unavailable, unsent.reason.?);
    try std.testing.expect(task.runtime.attachment == .detached and runCalls() == 1);
}

/// Account starts again over the stored login, as a restart does, while this
/// Product keeps the Task that receives the message.
fn restartAccount(
    control: *control_api.Runtime,
    accounts: *account_coordinator.Coordinator,
    platform: *account.TestSupport.Platform,
    coordinator: *coordinator_api.Coordinator,
    network: *Network,
) !void {
    try platform.setStoredRefreshToken("synthetic-lifecycle-refresh-a");
    const runtime = accounts.runtime;
    control.clearAccountProjectionCredentials();
    account.TestSupport.detachPlatform(runtime);
    runtime.deinit();
    runtime.* = account.Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), .{ .context = network, .perform_fn = Network.refresh, .retire_fn = account.retireNothing }, account.TestSupport.loopbackEndpoint(), .{ .context = network, .notify_fn = Network.wake });
    control.setAccountProjectionCredentials(runtime.accessTokenProjection());
    // Only a real restart also starts Product and Models again.
    runtime.credentials.generation = 100;
    accounts.* = account_coordinator.Coordinator.init(runtime, control.accountCommitSink(), std.Thread.getCurrentId());
    accounts.setCredentialRenewal(control.metaskCredentialRenewal());
    accounts.setFollower(fixture.catalogFollower(coordinator));
    accounts.start(platform.ports());
    try std.testing.expectEqual(.checking, control.accountView().state);
}

/// Token exchange, then the identity it belongs to.
fn confirmLogin(control: *control_api.Runtime, accounts: *account_coordinator.Coordinator) !void {
    for (0..2) |_| {
        account.TestSupport.joinNetwork(accounts.runtime);
        accounts.drain();
    }
    try std.testing.expectEqual(.authenticated, control.accountView().state);
}

fn characterizeRestart(
    wake_loop: *fixture.LifecycleWakeLoop,
    control: *control_api.Runtime,
    accounts: *account_coordinator.Coordinator,
    platform: *account.TestSupport.Platform,
    coordinator: *coordinator_api.Coordinator,
    network: *Network,
    task_id: u64,
) !void {
    network.expected_access = access_b;
    try restartAccount(control, accounts, platform, coordinator, network);
    try std.testing.expectEqual(.recovering, control.newTaskAdmissionView().metask);
    _ = try control.sendInput("while-checking", task_id, .{ .text = "Reply with a short text; do not call tools." });
    try std.testing.expectEqual(.waiting, lastSubmission(control.testTask(task_id).?).state);
    try std.testing.expectEqual(.metask_authorization_recovering, control_api.TestSupport.taskModelInputBlocker(control, task_id).?);
    try confirmLogin(control, accounts);
    try drainCatalog(coordinator);
    try expectWaitingInputRuns(wake_loop, control, task_id, "while-checking");
}

fn characterizeUnreachableRestart(
    wake_loop: *fixture.LifecycleWakeLoop,
    control: *control_api.Runtime,
    accounts: *account_coordinator.Coordinator,
    platform: *account.TestSupport.Platform,
    coordinator: *coordinator_api.Coordinator,
    network: *Network,
    task_id: u64,
) !void {
    network.refresh_failure = error.NetworkNotSent;
    try restartAccount(control, accounts, platform, coordinator, network);
    _ = try control.sendInput("while-checking", task_id, .{ .text = "Reply with a short text; do not call tools." });
    for ([_]i64{ 100, 130 }) |now| {
        // Nothing reached the server: it is tried every thirty seconds.
        platform.now_unix_seconds = now;
        _ = accounts.tick();
        account.TestSupport.joinNetwork(accounts.runtime);
        accounts.drain();
    }
    try std.testing.expectEqual(.checking, control.accountView().state);
    try std.testing.expect(control.accountView().actions.retry);
    try std.testing.expectEqual(.@"unreachable", control.newTaskAdmissionView().metask);
    control.syncLifecycle();
    const unsent = control.task_runtime.retrySubmission(task_id, "while-checking") orelse
        return error.WaitingMessageDidNotFail;
    try std.testing.expectEqual(.metask_connection_unavailable, unsent.reason.?);

    // The resend waits for the next attempt.
    network.refresh_failure = null;
    network.expected_access = access_b;
    platform.now_unix_seconds = 159;
    try std.testing.expect(!accounts.tick());
    const resent = try control.retryTaskInput(task_id, "while-checking", "resent-while-checking");
    try std.testing.expectEqual(.accepted, resent.outcome);
    try std.testing.expectEqual(.waiting, lastSubmission(control.testTask(task_id).?).state);
    try wake_loop.drain(control);
    try std.testing.expect(!accounts.tick());
    platform.now_unix_seconds = 160;
    for (0..5000) |_| {
        try wake_loop.drain(control);
        if (accounts.tick()) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else return error.NextAttemptDidNotStart;
    try std.testing.expect(accounts.runtime.account.refreshInFlight());
    try confirmLogin(control, accounts);
    try std.testing.expectEqual(@as(usize, 3), network.refresh_attempts.load(.acquire));
    try drainCatalog(coordinator);
    try expectWaitingInputRuns(wake_loop, control, task_id, "resent-while-checking");
}

/// A sign-in is refused over a verified login: its generation, its catalog
/// and the next Run are untouched, and there is nothing to cancel.
fn characterizeCancelledLogin(
    wake_loop: *fixture.LifecycleWakeLoop,
    control: *control_api.Runtime,
    accounts: *account_coordinator.Coordinator,
    coordinator: *coordinator_api.Coordinator,
    network: *Network,
    task_id: u64,
) !void {
    _ = coordinator;
    const generation = accounts.runtime.authorization().use().ready;
    try std.testing.expect(!accounts.commandSink().submit(.begin_login).accepted);
    try std.testing.expect(!accounts.commandSink().submit(.cancel_operation).accepted);
    try std.testing.expectEqual(generation, accounts.runtime.authorization().use().ready);
    try std.testing.expectEqual(@as(usize, 1), network.catalog_calls.load(.acquire));
    try std.testing.expectEqual(.ready, control.modelsView().providers[0].catalog_state);
    try runAndExpect(wake_loop, control, task_id, "after-cancel", .completed);
}

fn lastSubmission(task: anytype) @TypeOf(task.input_submissions.items[0]) {
    return task.input_submissions.items[task.input_submissions.items.len - 1];
}

/// The message that waited for Account runs. The app follows whatever Account
/// commits with a pass of Control in the same wake; no wake of Control's own
/// comes of the commit.
fn expectWaitingInputRuns(wake_loop: *fixture.LifecycleWakeLoop, control: *control_api.Runtime, task_id: u64, operation: []const u8) !void {
    const task = control.testTask(task_id).?;
    try control.drainAgentEvents();
    for (0..5000) |_| {
        try wake_loop.drain(control);
        if (runCalls() == 2 and task.runtime.active_operation == .none and !task.runtime.worker_leases.hasLive()) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else return error.WaitingInputDidNotRun;
    for (0..5) |_| try wake_loop.drain(control);
    try std.testing.expectEqual(@as(usize, 2), runCalls());
    try std.testing.expect(control.task_runtime.hasInputReceipt(task_id, operation));
    try std.testing.expectEqualStrings(access_b, task.runtime.executionConst().?.secret);
}

const History = fixture.TypedHistory;

fn expectBlocked(control: *control_api.Runtime, task_id: u64, operation: []const u8) !void {
    const before = runCalls();
    const result = try control.sendInput(operation, task_id, .{ .text = "No tools; this must not reach the provider." });
    try std.testing.expectEqual(.accepted, result.outcome);
    const task = control.testTask(task_id).?;
    const record = task.input_submissions.items[task.input_submissions.items.len - 1];
    try std.testing.expectEqual(.failed, record.state);
    try std.testing.expectEqual(before, runCalls());
    try std.testing.expectEqual(.none, task.runtime.active_operation);
}

fn expectBlockedFor(control: *control_api.Runtime, task_id: u64, operation: []const u8, reason: fixture.product_task.testing.state_module.SendInputReason) !void {
    try expectBlocked(control, task_id, operation);
    try std.testing.expectEqual(reason, control.task_runtime.retrySubmission(task_id, operation).?.reason.?);
}

/// A later login, of the same or another principal, carries an old Task
/// forward without restart. The previous login's credential is rejected by the
/// provider, so a completed Run proves the current credential is installed.
fn expectOldTaskAdoptsLogin(wake_loop: *fixture.LifecycleWakeLoop, control: *control_api.Runtime, task_id: u64, operation: []const u8, sessions: usize) !void {
    fake_core.lock();
    fake_core.rejected_credential_digest = fixture.credentialDigest(access_a);
    fake_core.unlock();
    try runAndExpect(wake_loop, control, task_id, operation, .completed);
    const task = control.testTask(task_id).?;
    try std.testing.expectEqualStrings(access_b, task.runtime.executionConst().?.secret);
    try std.testing.expectEqual(sessions, fake_core.session_created);
    try std.testing.expectEqualDeep(fixture.credentialDigest(access_b), fake_core.sessions[sessions - 1].credential_digest);
}

/// A new OAuth login. Its every commit goes through the Account coordinator,
/// so Product, running executions and the catalog see each step. A verified
/// login is never replaced by a sign-in, so it signs out first, as changing
/// accounts does.
fn relogin(accounts: *account_coordinator.Coordinator) !void {
    const runtime = accounts.runtime;
    const commit = account_coordinator.TestSupport.commit;
    if (runtime.view().state == .authenticated) try signOut(accounts);
    try std.testing.expect(commit(accounts, account.TestSupport.prepareBeginLoginWithoutEffect(runtime)).accepted);
    var input = try account.TestSupport.exchangeInput(std.testing.allocator, "synthetic-authorization-code");
    defer input.deinit();
    try std.testing.expect(commit(accounts, account.TestSupport.prepareLoginExchange(runtime, &input)).accepted);
    // Token exchange, durable rotation, then Userinfo identity confirmation.
    for (0..2) |_| {
        account.TestSupport.joinNetwork(runtime);
        accounts.drain();
    }
    try std.testing.expectEqual(.authenticated, runtime.view().state);
}

fn signOut(accounts: *account_coordinator.Coordinator) !void {
    try std.testing.expect(accounts.commandSink().submit(.logout).accepted);
    accounts.drain();
    try std.testing.expectEqual(.signed_out, accounts.runtime.view().state);
}

/// Login replacement by another principal must re-bind Models to that
/// principal, durably, and admit new inference only with its credential.
fn expectSwitchedAccount(wake_loop: *fixture.LifecycleWakeLoop, control: *control_api.Runtime, accounts: *account_coordinator.Coordinator, dir: std.Io.Dir, workspace: u64, old_id: u64, previous_source_generation: u64) !void {
    var lease = (try accounts.runtime.credential()).?;
    defer lease.deinit();
    try std.testing.expectEqualStrings(switched_principal, lease.principal_ref);
    try std.testing.expectEqualStrings(access_b, lease.access_token);
    const provider = control.modelsView().providers[0];
    try std.testing.expectEqual(.ready, provider.catalog_state);
    try std.testing.expectEqualStrings(switched_principal, provider.principal_ref);
    try std.testing.expect(provider.source_generation != previous_source_generation);
    try expectPersistedMetaskSource(dir, switched_principal, provider.source_generation);

    // Tasks are not bound to an account: the old Task continues under the
    // current account, while the old account's credential is rejected.
    try expectOldTaskAdoptsLogin(wake_loop, control, old_id, "old-account-task", 1);
    const new_id = try createTask(control, workspace);
    try runAndExpect(wake_loop, control, new_id, "new-account-task", .completed);
    const new = control.testTask(new_id).?;
    try std.testing.expectEqualStrings(access_b, new.runtime.executionConst().?.secret);
    try std.testing.expectEqual(@as(usize, 2), fake_core.session_created);
    try std.testing.expectEqualDeep(fixture.credentialDigest(access_b), fake_core.sessions[1].credential_digest);
    var snapshot: [512 * 1024]u8 = undefined;
    const json = try control.writeAggregateFixture(&snapshot);
    for (switch_secrets) |secret|
        try std.testing.expect(std.mem.indexOf(u8, json, secret) == null);
}

fn expectPersistedMetaskSource(dir: std.Io.Dir, principal_ref: []const u8, source_generation: u64) !void {
    const bytes = try dir.readFileAlloc(std.testing.io, "models.json", std.testing.allocator, .limited(256 * 1024));
    defer std.testing.allocator.free(bytes);
    for (switch_secrets) |secret|
        try std.testing.expect(std.mem.indexOf(u8, bytes, secret) == null);
    const Stored = struct { metask: ?struct { principal_ref: []const u8, source_generation: u64 } };
    const parsed = try std.json.parseFromSlice(Stored, std.testing.allocator, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const metask = parsed.value.metask orelse return error.TestExpectedMetaskSource;
    try std.testing.expectEqualStrings(principal_ref, metask.principal_ref);
    try std.testing.expectEqual(source_generation, metask.source_generation);
}

const ReviewProbe = struct {
    calls: std.atomic.Value(usize) = .init(0),
    credential_matched: std.atomic.Value(bool) = .init(false),
    title_success: bool = false,
    title_calls: std.atomic.Value(usize) = .init(0),
    title_credential_matched: std.atomic.Value(bool) = .init(false),

    fn create(context: ?*anyopaque, allocator: std.mem.Allocator, binding: fixture.lifecycle.ModelBinding) anyerror!*fixture.lifecycle.Completion {
        return fixture.lifecycle.Completion.init(allocator, .{ .context = context, .perform_fn = perform }, binding);
    }
    fn perform(context: ?*anyopaque, request: fixture.lifecycle.CompletionHttpRequest, _: *const fixture.lifecycle.CompletionCancellation, _: []u8) fixture.lifecycle.CompletionTransportError!fixture.lifecycle.CompletionTransportResponse {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (std.mem.indexOf(u8, request.body, "allow_once") != null) {
            _ = self.calls.fetchAdd(1, .acq_rel);
            for (request.headers) |header| if (std.ascii.eqlIgnoreCase(header.name, "x-api-key")) {
                self.credential_matched.store(std.mem.eql(u8, header.value, access_b), .release);
            };
        } else {
            _ = self.title_calls.fetchAdd(1, .acq_rel);
            for (request.headers) |header| if (std.ascii.eqlIgnoreCase(header.name, "x-api-key")) {
                self.title_credential_matched.store(std.mem.eql(u8, header.value, access_a), .release);
            };
            // The title echoes the key the request carried.
            if (self.title_success) return .{ .status = 200, .body = "{\"id\":\"title\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"glm-5.3-flash\",\"content\":[{\"type\":\"text\",\"text\":\"safe " ++ access_a ++ " title\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}" };
        }
        return .{ .status = 400, .body = "synthetic reviewer rejection" };
    }
};
