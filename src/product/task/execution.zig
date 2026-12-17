//! Task-owned executor payloads and worker callbacks.
//! Jobs borrow only stable records, scoped Agent Session access, narrow effect
//! capabilities, and the specific atomics that keep their records alive. They
//! never retain a composition aggregate or Task runtime pointer.

const std = @import("std");
const credential_match = @import("product_credential_match");
const agent = @import("metawork_agent_contract");
const checkpoint_record = @import("product_task_checkpoint_record");
const checkpoint_store = @import("product_task_checkpoint_store");
const execution_binding = @import("product_task_execution_binding");
const agent_session = @import("product_task_agent_session");
const state = @import("product_task_state");
const policy = @import("product_task_policy");
const terminal_rules = @import("product_task_terminal");
const worker_lease = @import("product_task_worker_lease");
const agent_protocol = @import("product_agent_protocol_adapter");

pub const Notifier = struct {
    context: ?*anyopaque = null,
    notify_fn: *const fn (?*anyopaque) bool,

    pub fn notify(self: Notifier) void {
        _ = self.notify_fn(self.context);
    }
};

/// Application-owned fault breadcrumbs.
///
/// The worker that owns a Run publishes its identity before execution and
/// marks it finished afterwards, so a process-fatal fault can name the Runs it
/// interrupted without a fault handler walking Product state -- which it could
/// not do safely. Product requires nothing of the port: absent, Runs execute
/// exactly as before.
pub const RunTrace = struct {
    context: ?*anyopaque = null,
    begin_fn: ?*const fn (?*anyopaque, u64, u64) u32 = null,
    finish_fn: ?*const fn (?*anyopaque, u32, u64, u64) void = null,

    pub fn begin(self: RunTrace, task_id: u64, run_id: u64) ?u32 {
        const begin_fn = self.begin_fn orelse return null;
        return begin_fn(self.context, task_id, run_id);
    }

    pub fn finish(self: RunTrace, claim: ?u32, task_id: u64, run_id: u64) void {
        const value = claim orelse return;
        const finish_fn = self.finish_fn orelse return;
        finish_fn(self.context, value, task_id, run_id);
    }
};

pub const CompletionFactory = struct {
    context: ?*anyopaque = null,
    create_fn: ?*const fn (
        ?*anyopaque,
        std.mem.Allocator,
        agent.ModelBinding,
    ) anyerror!*agent.Completion = null,

    fn create(
        self: CompletionFactory,
        allocator: std.mem.Allocator,
        binding: agent.ModelBinding,
    ) anyerror!*agent.Completion {
        if (self.create_fn) |create_fn|
            return create_fn(self.context, allocator, binding);
        return error.CompletionUnavailable;
    }
};

pub const Projection = struct {
    len: usize,
    truncated: bool,
    redacted: bool,
};

/// Projects Task-owned text into a fixed destination while replacing any
/// credential match with a short marker. Worker jobs and the live aggregate
/// share this implementation so credential handling cannot drift across the
/// executor boundary.
pub fn projectSanitized(
    destination: []u8,
    value: []const u8,
    secrets: []const []const u8,
) Projection {
    var read: usize = 0;
    var write: usize = 0;
    var redacted = false;
    while (read < value.len) {
        if (credentialsEndAtCodepoint(value, read, secrets)) |redaction_end| {
            const marker_len = @min(redaction_end - read, 3);
            if (marker_len > destination.len - write) break;
            @memset(destination[write..][0..marker_len], '*');
            write += marker_len;
            read = redaction_end;
            redacted = true;
            continue;
        }
        const sequence_len = credential_match.codepointLen(value, read);
        if (sequence_len > value.len - read or sequence_len > destination.len - write)
            break;
        @memcpy(
            destination[write..][0..sequence_len],
            value[read..][0..sequence_len],
        );
        write += sequence_len;
        read += sequence_len;
    }
    return .{
        .len = write,
        .truncated = read != value.len,
        .redacted = redacted,
    };
}

fn credentialsEndAtCodepoint(value: []const u8, start: usize, secrets: []const []const u8) ?usize {
    var end: usize = 0;
    var cursor = start;
    // Merge overlaps using the original bytes, never a previously masked copy.
    while (cursor == start or cursor < end) : (cursor += credential_match.codepointLen(value, cursor)) {
        for (secrets) |secret| if (credential_match.matchEnd(value, cursor, secret)) |match_end| {
            end = @max(end, match_end);
        };
    }
    return if (end == 0) null else end;
}

test "image Run projection masks both credentials and their overlapping original bytes" {
    var output: [128]u8 = undefined;
    const result = projectSanitized(&output, "prefix abcdef suffix image-token", &.{ "abcd", "cdef", "image-token" });
    try std.testing.expectEqualStrings("prefix *** suffix ***", output[0..result.len]);
    try std.testing.expect(result.redacted);
    try std.testing.expect(!result.truncated);
    const short = projectSanitized(output[0..2], "image-token", &.{"image-token"});
    try std.testing.expect(short.truncated);
    try std.testing.expectEqual(@as(usize, 0), short.len);
}

pub const TextProjector = struct {
    project_fn: *const fn ([]u8, []const u8, []const []const u8) Projection,

    fn project(
        self: TextProjector,
        destination: []u8,
        value: []const u8,
        secrets: []const []const u8,
    ) Projection {
        return self.project_fn(destination, value, secrets);
    }
};

pub const CheckpointResources = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: ?*checkpoint_store.FileStore,
    store_health: *std.atomic.Value(checkpoint_store.Health),
    limits: agent.CheckpointLimits,
};

pub const RunJob = struct {
    run: *state.RunRecord,
    /// Owning Task, copied for the fault breadcrumb: the Run record alone does
    /// not carry its Task identity, and a fault handler cannot go looking.
    task_id: u64,
    run_trace: RunTrace,
    lease: worker_lease.WorkerLease,
    checkpoint_lease: ?worker_lease.WorkerLease,
    notifier: Notifier,
    projector: TextProjector,
    completion_factory: CompletionFactory,
    checkpoint: CheckpointResources,
    title_execution: ?execution_binding.OwnedTaskExecution = null,
    title_credential: ?*execution_binding.credential.Source = null,
    access: ?agent_session.Access = null,

    pub fn sessionAccess(self: *RunJob) *agent_session.Access {
        return if (self.access) |*value| value else unreachable;
    }

    fn releaseSessionAccess(self: *RunJob) void {
        if (self.access) |*access| access.deinit();
        self.access = null;
    }

    fn finish(self: *RunJob) void {
        // Notifier lifetime extends through every worker join. No job/Task access follows release.
        const notifier = self.notifier;
        self.destroy();
        if (!notifier.notify_fn(notifier.context)) @panic("required Run cleanup wake failed");
    }

    pub fn destroy(self: *RunJob) void {
        self.releaseSessionAccess();
        if (self.title_execution) |*execution| execution.deinit();
        self.title_execution = null;
        if (self.title_credential) |reader| reader.release();
        self.title_credential = null;
        if (self.checkpoint_lease) |*lease| lease.deinit();
        self.checkpoint_lease = null;
        self.lease.deinit();
        std.heap.c_allocator.destroy(self);
    }
};

pub const CompactJob = struct {
    compact: *state.CompactRecord,
    lease: worker_lease.WorkerLease,
    checkpoint_lease: ?worker_lease.WorkerLease,
    notifier: Notifier,
    projector: TextProjector,
    checkpoint: CheckpointResources,
    access: ?agent_session.Access = null,

    pub fn sessionAccess(self: *CompactJob) *agent_session.Access {
        return if (self.access) |*value| value else unreachable;
    }

    /// The terminal is published while the job still holds its leases, so
    /// what waits for them to go is decided on the wake that follows release.
    fn finish(self: *CompactJob) void {
        // Notifier lifetime extends through every worker join. No job/Task access follows release.
        const notifier = self.notifier;
        self.destroy();
        if (!notifier.notify_fn(notifier.context)) @panic("required compact cleanup wake failed");
    }

    pub fn destroy(self: *CompactJob) void {
        if (self.access) |*access| access.deinit();
        self.access = null;
        if (self.checkpoint_lease) |*lease| lease.deinit();
        self.checkpoint_lease = null;
        self.lease.deinit();
        std.heap.c_allocator.destroy(self);
    }
};

const automatic_title_result_capacity = state.automatic_title_result_capacity;
const automatic_title_timeout_ms: u32 = 15_000;
/// DNS, TCP and TLS share at most 15 s of the title budget.
const automatic_title_connect_timeout_ms: u32 = @min(automatic_title_timeout_ms, 15_000);
const automatic_title_watchdog_poll_ms: u32 = 10;
const automatic_title_system_prompt =
    "Generate a concise title for this task. Return only one plain-text title " ++
    "in the user's language, without quotes or Markdown. Use at most 32 Unicode characters.";

const AutomaticTitleWatchdog = struct {
    io: std.Io,
    title: *state.AutomaticTitle,
    request_cancellation: *agent.CompletionCancellation,
    finished: std.atomic.Value(bool) = .init(false),
    timed_out: std.atomic.Value(bool) = .init(false),

    fn run(self: *AutomaticTitleWatchdog) void {
        var elapsed_ms: u32 = 0;
        while (elapsed_ms < automatic_title_timeout_ms) : (elapsed_ms += automatic_title_watchdog_poll_ms) {
            if (self.finished.load(.acquire)) return;
            if (self.title.cancel_requested.load(.acquire)) {
                self.request_cancellation.request();
                return;
            }
            std.Io.Timeout.sleep(.{ .duration = .{
                .raw = std.Io.Duration.fromMilliseconds(automatic_title_watchdog_poll_ms),
                .clock = .awake,
            } }, self.io) catch break;
        }
        if (self.finished.load(.acquire)) return;
        if (self.title.cancel_requested.load(.acquire)) {
            self.request_cancellation.request();
            return;
        }
        self.timed_out.store(true, .release);
        self.request_cancellation.request();
    }
};

pub fn executeRun(context: *anyopaque) void {
    const job: *RunJob = @ptrCast(@alignCast(context));
    defer job.finish();
    const run = job.run;
    // Published by this worker, on this thread, for the whole of the Run: a
    // fatal fault anywhere in the process can then say which Runs it took
    // with it, and which thread was in which Run.
    const breadcrumb = job.run_trace.begin(job.task_id, run.id);
    defer job.run_trace.finish(breadcrumb, job.task_id, run.id);
    const claimed = run.agent_handoff.cmpxchgStrong(.queued, .starting, .acq_rel, .acquire);
    std.debug.assert(claimed == null);
    var agent_run = switch (job.sessionAccess().beginRunOutcome(run.id)) {
        .run => |value| value,
        .failure => |failure| {
            run.agent_handoff.store(.finishing, .release);
            commitBeginFailure(job.projector, run, failure);
            publishAutomaticTitleFallback(run);
            job.notifier.notify();
            return;
        },
    };
    run.execution.?.run_control = agent_run.control();
    // Pair with requestRunTermination so both sides cannot miss the handoff.
    run.agent_handoff.store(.running, .seq_cst);
    if (run.pending_termination.load(.seq_cst) != .none) {
        if (run.execution.?.run_control.tryAcquireLease()) |lease_value| {
            var lease = lease_value;
            const result = lease.requestTermination(policy.pendingTerminationSignal(run));
            lease.deinit();
            // The predicate is named in `policy.zig` because a comparison is
            // not a switch: adding a value to the result points the compiler
            // at every exhaustive switch and at neither of the two sites that
            // panic. An undelivered request answers false there -- it says
            // nothing about the RunControl just published, and the Run reaches
            // its own terminal with that same failure a moment later.
            if (policy.publishedControlStale(result)) std.debug.panic(
                "newly published RunControl for Run {d} was already stale",
                .{run.id},
            );
        }
    }
    // Control reads the handoff on a lifecycle pass: the Run's phase, and
    // what waits for a running Run (queued input, an approval change). The
    // Session's begin wake came before the store and Core may say nothing
    // until it ends, so the pass that sees the Run running needs this wake.
    job.notifier.notify();
    observeOutputs(run, .before, &.{});
    var terminal = agent_run.execute();
    if (terminal.coreWasInvoked()) {
        refreshShownOutputs(run, terminal.receipts.shown.items);
        observeOutputs(run, .after, terminal.receipts.shown.items);
    }
    run.agent_handoff.store(.finishing, .release);
    _ = commitAgentTerminal(job.projector, run, &terminal);
    const checkpoint_eligible = terminal.coreWasInvoked() and
        terminal.session_disposition_at_completion == .reusable;
    terminal.deinit();
    agent_run.deinit();
    _ = checkpoint_eligible and postprocessCheckpoint(
        job.checkpoint,
        job.sessionAccess(),
        &run.checkpoint,
        run.execution.?.checkpoint_export_context,
        &job.checkpoint_lease,
    );
    job.releaseSessionAccess();
    job.notifier.notify();
    generateAutomaticTitle(job);
    job.notifier.notify();
}

/// Reads every file this Run showed once more as it ended, so its record
/// holds what the file is when the turn is over: a file shown early and
/// changed later needs no second showing. A file whose size and modification
/// time have not moved since it was shown is not read again. One that cannot
/// be read now (gone, changing, the Run stopped) keeps the facts it was shown
/// with.
fn refreshShownOutputs(run: *state.RunRecord, shown: []agent.OutputReceipt) void {
    const delivery = run.file_delivery orelse return;
    const cancelled: std.atomic.Value(bool) = .init(false);
    for (shown) |*receipt| {
        if (run.pending_termination.load(.acquire) != .none) return;
        if (delivery.stamp_fn) |stamp| {
            const now = stamp(delivery.input.context, receipt.pathView(), &cancelled) orelse continue;
            if (now.size_bytes == receipt.size_bytes and now.modified_ns == receipt.modified_ns) continue;
        }
        switch (delivery.input.inspect_fn(delivery.input.context, receipt.pathView(), &cancelled)) {
            .verified => |facts| {
                receipt.size_bytes = facts.size_bytes;
                receipt.sha256 = facts.sha256;
                receipt.kind = facts.kind;
                receipt.modified_ns = facts.modified_ns;
            },
            .failed => {},
        }
    }
}

/// Whether a file was updated during the Run, for every path an earlier Run
/// showed. A path this Run showed again is this Run's own output, as it was
/// when the Run ended, so it is not said to have been updated.
fn observeOutputs(run: *state.RunRecord, phase: enum { before, after }, shown: []const agent.OutputReceipt) void {
    const delivery = run.file_delivery orelse return;
    const execution = run.execution orelse return;
    const cancelled: std.atomic.Value(bool) = .init(false);
    for (execution.tracked_outputs) |*output| {
        if (run.pending_termination.load(.acquire) != .none) return;
        if (phase == .after and output.before == null) continue;
        if (phase == .after) if (for (shown) |*receipt| {
            if (std.mem.eql(u8, receipt.pathView(), output.locator)) break true;
        } else false) continue;
        const observation = delivery.input.inspect_fn(delivery.input.context, output.locator, &cancelled);
        if (observation != .verified) continue;
        if (phase == .before) {
            output.before = observation.verified.sha256;
        } else {
            output.changed = !std.mem.eql(u8, &output.before.?, &observation.verified.sha256);
        }
    }
}

test "Run output observation compares against bytes at execution start" {
    const Source = struct {
        byte: u8,
        fn inspect(context: *anyopaque, _: []const u8, _: *const std.atomic.Value(bool)) agent.FileDeliveryInspection {
            const self: *@This() = @ptrCast(@alignCast(context));
            return .{ .verified = .{ .size_bytes = 4, .sha256 = @splat(self.byte), .kind = .file, .modified_ns = 0 } };
        }
        fn release(_: *anyopaque) void {}
    };
    var source: Source = .{ .byte = 2 };
    var artifacts = [_]state.TrackedOutput{.{ .id = ("01" ** 16).*, .locator = @constCast("report.docx") }};
    var execution: state.RunExecution = .{ .tracked_outputs = &artifacts };
    var run: state.RunRecord = undefined;
    run.execution = &execution;
    run.pending_termination = .init(.none);
    run.file_delivery = .{ .input = .{ .context = &source, .inspect_fn = Source.inspect }, .release_fn = Source.release };
    observeOutputs(&run, .before, &.{});
    observeOutputs(&run, .after, &.{});
    try std.testing.expect(!artifacts[0].changed);
    source.byte = 3;
    var shown = [_]agent.OutputReceipt{try .init(("02" ** 8).*, "report.docx", .{ .size_bytes = 4, .sha256 = @splat(2), .kind = .file, .modified_ns = 0 })};
    observeOutputs(&run, .after, &shown);
    try std.testing.expect(!artifacts[0].changed);
    observeOutputs(&run, .after, &.{});
    try std.testing.expect(artifacts[0].changed);
}

test "the end of a Run reads a shown file again only when its size or modification time moved" {
    const Source = struct {
        size: u64 = 4,
        modified_ns: i96 = 10,
        byte: u8 = 2,
        reads: usize = 0,
        missing: bool = false,
        fn inspect(context: *anyopaque, _: []const u8, _: *const std.atomic.Value(bool)) agent.FileDeliveryInspection {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.reads += 1;
            if (self.missing) return .{ .failed = .missing };
            return .{ .verified = .{ .size_bytes = self.size, .sha256 = @splat(self.byte), .kind = .image, .modified_ns = self.modified_ns } };
        }
        fn stamp(context: *anyopaque, _: []const u8, _: *const std.atomic.Value(bool)) ?state.OwnedFileDelivery.OutputStamp {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.missing) return null;
            return .{ .size_bytes = self.size, .modified_ns = self.modified_ns };
        }
        fn release(_: *anyopaque) void {}
    };
    var source: Source = .{};
    var run: state.RunRecord = undefined;
    run.pending_termination = .init(.none);
    run.file_delivery = .{
        .input = .{ .context = &source, .inspect_fn = Source.inspect },
        .release_fn = Source.release,
        .stamp_fn = Source.stamp,
    };
    var shown = [_]agent.OutputReceipt{try .init(("02" ** 8).*, "report.docx", .{ .size_bytes = 4, .sha256 = @splat(2), .kind = .file, .modified_ns = 10 })};

    refreshShownOutputs(&run, &shown);
    try std.testing.expectEqual(@as(usize, 0), source.reads);
    try std.testing.expectEqual(agent.OutputKind.file, shown[0].kind);

    source.byte = 3;
    source.modified_ns = 11;
    refreshShownOutputs(&run, &shown);
    try std.testing.expectEqual(@as(usize, 1), source.reads);
    try std.testing.expectEqual(@as(u8, 3), shown[0].sha256[0]);
    try std.testing.expectEqual(agent.OutputKind.image, shown[0].kind);
    try std.testing.expectEqualStrings("report.docx", shown[0].pathView());

    source.missing = true;
    source.modified_ns = 12;
    refreshShownOutputs(&run, &shown);
    try std.testing.expectEqual(@as(usize, 1), source.reads);
    try std.testing.expectEqual(@as(i96, 11), shown[0].modified_ns);

    run.file_delivery.?.stamp_fn = null;
    source.missing = false;
    source.byte = 4;
    run.pending_termination = .init(.user_cancel);
    refreshShownOutputs(&run, &shown);
    try std.testing.expectEqual(@as(usize, 1), source.reads);
    run.pending_termination = .init(.none);
    refreshShownOutputs(&run, &shown);
    try std.testing.expectEqual(@as(usize, 2), source.reads);
    try std.testing.expectEqual(@as(u8, 4), shown[0].sha256[0]);
}

pub fn cancelRun(context: *anyopaque) void {
    const job: *RunJob = @ptrCast(@alignCast(context));
    defer job.finish();
    const run = job.run;
    _ = run.pending_termination.cmpxchgStrong(.none, .app_shutdown, .acq_rel, .acquire);
    const signal = policy.pendingTerminationSignal(run);
    const decision = policy.decisionForSignal(signal);
    const interruption = switch (signal) {
        .interrupted => |value| value,
        else => unreachable,
    };
    cancelPreparedRunOrPanic(job.sessionAccess(), run.id);
    _ = commitRunTerminal(
        job.projector,
        run,
        decision.phase,
        decision.outcome,
        decision.cause,
        switch (interruption) {
            .user_cancel, .timeout => .reusable,
            .session_close, .app_shutdown => .closing,
        },
        "",
        false,
        true,
        null,
        null,
        false,
    );
    publishAutomaticTitleFallback(run);
    job.notifier.notify();
}

pub fn executeCompact(context: *anyopaque) void {
    const job: *CompactJob = @ptrCast(@alignCast(context));
    defer job.finish();
    const compact = job.compact;
    compact.agent_handoff.store(.starting, .release);
    job.notifier.notify();
    compact.agent_handoff.store(.running, .release);
    var terminal = job.sessionAccess().executePreparedCompact(compact.id) catch |err| {
        compact.agent_handoff.store(.finishing, .release);
        _ = commitCompactProductTerminal(
            job.projector,
            compact,
            .failed,
            if (err == error.SessionClosing) .session_close else .dependency_contract_failure,
            if (err == error.SessionClosing) .closing else .poisoned,
            .{},
            0,
            0,
            "",
            false,
            true,
        );
        job.notifier.notify();
        return;
    };
    compact.agent_handoff.store(.finishing, .release);
    commitCompactTerminal(job.projector, compact, &terminal);
    const checkpoint_eligible = terminal.coreWasInvoked() and
        terminal.session_disposition_at_completion == .reusable;
    terminal.deinit();
    _ = checkpoint_eligible and postprocessCheckpoint(
        job.checkpoint,
        job.sessionAccess(),
        &compact.checkpoint,
        compact.checkpoint_export_context,
        &job.checkpoint_lease,
    );
    job.notifier.notify();
}

pub fn cancelCompact(context: *anyopaque) void {
    const job: *CompactJob = @ptrCast(@alignCast(context));
    defer job.finish();
    const compact = job.compact;
    _ = compact.pending_interruption.cmpxchgStrong(.none, .app_shutdown, .acq_rel, .acquire);
    const interruption = policy.pendingExternalInterruption(compact);
    cancelPreparedCompactOrPanic(job.sessionAccess(), compact.id);
    _ = commitCompactProductTerminal(
        job.projector,
        compact,
        .aborted,
        policy.productCompactCause(compact, policy.compactCauseForInterruption(interruption)),
        if (interruption == .user_cancel) .reusable else .closing,
        .{},
        0,
        0,
        "",
        false,
        true,
    );
    job.notifier.notify();
}

fn generateAutomaticTitle(job: *RunJob) void {
    const run = job.run;
    const claimed = run.execution.?.automatic_title.state.cmpxchgStrong(.pending, .running, .acq_rel, .acquire);
    if (claimed != null) return;
    defer run.execution.?.automatic_title.state.store(.ready, .release);
    if (run.execution.?.automatic_title.cancel_requested.load(.acquire)) return;
    const source = automaticTitleCompletionInput(&run.input) orelse return;
    const execution = &(job.title_execution orelse return);
    const config = execution.input();
    var credential = (job.title_credential orelse return).copy(std.heap.c_allocator) catch return;
    defer credential.deinit();
    const owner = job.completion_factory.create(std.heap.c_allocator, .{
        .target = .{
            .provider_id = config.target.provider_id,
            .protocol = agent_protocol.toAgent(config.target.protocol),
            .base_url = config.target.base_url,
            .model = config.target.model,
        },
        .credential = credential.bytes,
    }) catch return;
    defer owner.deinit();
    const messages = [_]agent.CompletionMessage{.{ .role = .user, .text = source }};
    var request_cancellation = owner.newCancellation();
    var watchdog = AutomaticTitleWatchdog{
        .io = job.checkpoint.io,
        .title = &run.execution.?.automatic_title,
        .request_cancellation = &request_cancellation,
    };
    const watchdog_thread = std.Thread.spawn(.{}, AutomaticTitleWatchdog.run, .{&watchdog}) catch {
        return;
    };
    var completion_outcome = owner.complete(.{
        .system = automatic_title_system_prompt,
        .messages = &messages,
        .max_output_tokens = 4096,
        .connect_timeout_ms = automatic_title_connect_timeout_ms,
        .idle_timeout_ms = automatic_title_timeout_ms,
    }, &request_cancellation);
    watchdog.finished.store(true, .release);
    watchdog_thread.join();
    if (watchdog.timed_out.load(.acquire) or
        run.execution.?.automatic_title.cancel_requested.load(.acquire) or
        request_cancellation.isRequested())
    {
        switch (completion_outcome) {
            .result => |*result| result.deinit(),
            .failure => {},
        }
        return;
    }
    var result = switch (completion_outcome) {
        .result => |value| value,
        .failure => return,
    };
    defer result.deinit();
    if (result.stop_reason != .end_turn or
        result.text.len > automatic_title_result_capacity)
        return;
    storeAutomaticTitle(
        job.projector,
        &run.execution.?.automatic_title,
        run.initialRedactionSecrets(),
        execution,
        credential.bytes,
        result.text,
    );
}

/// Keeps a generated title, masked with the Run's initial credentials and the
/// title request's own key. The request sends that key either way; it masks
/// the title only where it is a secret, not where it is a Custom Provider
/// placeholder.
fn storeAutomaticTitle(
    projector: TextProjector,
    title: *state.AutomaticTitle,
    initial: [3][]const u8,
    execution: *const execution_binding.OwnedTaskExecution,
    credential: []const u8,
    text: []const u8,
) void {
    const projected = projector.project(
        &title.result,
        text,
        &.{ initial[0], initial[1], execution.projectedCredential(credential) },
    );
    title.result_len = projected.len;
    title.generated_redacted = projected.redacted;
    title.generated = true;
}

test "an automatic title keeps a word that is only a Custom Provider placeholder key" {
    const projector: TextProjector = .{ .project_fn = projectSanitized };
    for ([_]struct { key: []const u8, kept: bool }{
        .{ .key = "ollama", .kept = true },
        .{ .key = "local-service-key-0001", .kept = false },
    }) |case| {
        var execution = try execution_binding.OwnedTaskExecution.cloneTarget(std.testing.allocator, .{
            .provider_id = "custom_provider:local",
            .protocol = .openai_chat_completions,
            .model = "model",
            .base_url = "http://127.0.0.1:11434/v1/chat/completions",
        }, 7);
        defer execution.deinit();
        var title: state.AutomaticTitle = .{};
        var storage: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&storage, "Fix the {s} setup", .{case.key});
        storeAutomaticTitle(projector, &title, .{ "", "", "" }, &execution, case.key, text);
        try std.testing.expect(title.generated);
        try std.testing.expectEqual(!case.kept, title.generated_redacted);
        try std.testing.expectEqual(case.kept, std.mem.eql(u8, title.result[0..title.result_len], text));
    }
}

fn automaticTitleCompletionInput(input: *const state.RunInputRecord) ?[]const u8 {
    const value = switch (input.*) {
        .text => |text| text.value,
        .multimodal => |multimodal| multimodal.text orelse
            if (multimodal.attachments.len != 0)
                multimodal.attachments[0].display_name
            else
                "",
        .skill => |skill| skill.display_name,
    };
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0 or !std.unicode.utf8ValidateSlice(trimmed)) return null;
    return trimmed;
}

pub fn publishAutomaticTitleFallback(run: *state.RunRecord) void {
    const execution = run.execution orelse return;
    _ = execution.automatic_title.state.cmpxchgStrong(.pending, .ready, .acq_rel, .acquire);
}

pub fn commitRunTerminal(
    projector: TextProjector,
    run: *state.RunRecord,
    phase: state.RunPhase,
    outcome: state.RunOutcome,
    cause: ?state.RunCause,
    session_disposition: agent.SessionDisposition,
    diagnostic: []const u8,
    source_diagnostic_truncated: bool,
    exclude_on_product_terminal: bool,
    model_error: ?state.RunModelError,
    environment_fault: ?agent.EnvironmentFault,
    event_delivery_lost: bool,
) bool {
    if (run.terminal_publication.cmpxchgStrong(.open, .publishing, .acq_rel, .acquire) == null) {
        // A terminal commits no-fail and write-once: what history would
        // refuse is brought within its bounds here, never refused.
        const ended = terminal_rules.legalPhaseOutcome(phase, outcome);
        const projected = projector.project(run.terminal_diagnostic, diagnostic, &run.initialRedactionSecrets());
        const diagnostic_len = terminal_rules.legalTextLength(run.terminal_diagnostic[0..projected.len], run.terminal_diagnostic.len);
        run.terminal_payload = .{
            .exclude_on_product_terminal = exclude_on_product_terminal,
            .phase = ended.phase,
            .outcome = ended.outcome,
            .cause = cause,
            .session_disposition_at_completion = session_disposition,
            .diagnostic_len = diagnostic_len,
            .diagnostic_truncated = source_diagnostic_truncated or projected.truncated or diagnostic_len != projected.len,
            .diagnostic_redacted = projected.redacted,
            .event_delivery_lost = event_delivery_lost,
            .model_error = if (model_error) |value| saved: {
                const kept = terminal_rules.keptModelError(value) orelse break :saved null;
                const storage = run.model_error_storage.?;
                storage.* = kept;
                storage.source = run.model_error_source;
                break :saved storage;
            } else null,
            .environment_fault = terminal_rules.keptFault(cause, environment_fault),
        };
        run.terminal_publication.store(.published, .release);
        return true;
    }
    _ = state.terminalPayload(run).?;
    return false;
}

fn commitAgentTerminal(projector: TextProjector, run: *state.RunRecord, result: *const agent.TerminalResult) bool {
    if (!result.receipts.isEmpty() and state.terminalPayload(run) == null) {
        // The Agent's lists go with its result; the Run keeps its own copy.
        const execution = run.execution.?;
        execution.terminal_receipts.vision_usage = result.receipts.vision_usage;
        execution.terminal_receipts.unsent.appendSlice(execution.allocator, result.receipts.unsent.items) catch {
            _ = state.recordEventProjectionFailure(run);
        };
        // A copy that cannot be made leaves the facts the files were shown
        // with: the record is still true of the turn, only earlier in it.
        execution.terminal_receipts.shown.appendSlice(execution.allocator, result.receipts.shown.items) catch {};
    }
    run.completed_input_counts = result.input_counts;
    run.permission_verification = result.permission_verification;
    if (result.file_changes_lost and run.file_change_observation != null) {
        run.file_changes_known_loss = true;
        run.file_change_observation = .incomplete;
    }
    // A fault whose texts history would refuse is as if none was observed,
    // as the Agent treats one; the Run's cause follows from that.
    var observed = result.*;
    observed.environment_fault = terminal_rules.observedFault(result.environment_fault);
    var decision = policy.classifyAgentTerminal(&observed);
    if (decision.cause == .admission_budget_unknown) {
        if (run.durable_budget) |budget| if (result.durable_budget) |observation| {
            const reserve = budget.provider_result_cap_bytes + budget.audit_reserve_bytes + budget.terminal_reserve_bytes;
            // Core controls how a Skill becomes durable input. Its wire
            // identifiers alone cannot prove the size of the expansion.
            const includes_skill = run.input == .skill or (run.input == .multimodal and run.input.multimodal.skill != null);
            const minimum_input = if (includes_skill) 0 else run.host_input_bytes orelse 0;
            if (observation.durable_usage_bytes +| minimum_input +| reserve > budget.hard_bytes)
                decision.cause = .conversation_too_large;
        };
    }
    run.observed_budget = result.durable_budget;
    run.budget_status = result.abi_status;
    run.budget_stop = result.stop_reason;
    decision.cause = policy.productCancelCause(run, decision.cause);
    var safe_diagnostic: [1024]u8 = undefined;
    var diagnostic = result.diagnostic();
    var truncated = result.diagnostic_truncated;
    if (result.first_callback_rejection != null or result.failure == .dependency_contract or result.abi_status == .callback_failed) {
        const rejection = result.first_callback_rejection;
        var prefix_truncated = false;
        const prefix = std.fmt.bufPrint(&safe_diagnostic, "agent.callback_rejection core_manifest_sha256={s} boundary={s} reason={s} event={s} error={s} bytes={?d} host_run={d} observed_run={?d} state={s} handle_matches={?} identity_matches={?}; ", .{
            agent.core_manifest_sha256,
            if (rejection) |value| @tagName(value.boundary) else "unobserved",
            if (rejection) |value| @tagName(value.reason) else "unknown",
            if (rejection) |value| if (value.event) |kind| @tagName(kind) else "unknown" else "unknown",
            if (rejection) |value| if (value.failure) |failure| @errorName(failure) else "none" else "none",
            if (rejection) |value| value.encoded_bytes else null,
            if (rejection) |value| value.host_run_id else run.id,
            if (rejection) |value| value.observed_run_id else null,
            if (rejection) |value| @tagName(value.state) else "unknown",
            if (rejection) |value| value.session_handle_matches else null,
            if (rejection) |value| value.session_identity_matches else null,
        }) catch prefix_failure: {
            prefix_truncated = true;
            break :prefix_failure "agent.callback_rejection details=unavailable; ";
        };
        // Prefix formatting and output capacity are diagnostic limits only.
        // Neither can fail or change the immutable Agent terminal decision.
        if (prefix.ptr != safe_diagnostic[0..].ptr) @memcpy(safe_diagnostic[0..prefix.len], prefix);
        const count = @min(safe_diagnostic.len - prefix.len, diagnostic.len);
        @memcpy(safe_diagnostic[prefix.len..][0..count], diagnostic[0..count]);
        truncated = truncated or prefix_truncated or count != diagnostic.len;
        diagnostic = safe_diagnostic[0 .. prefix.len + count];
    }
    return commitRunTerminal(
        projector,
        run,
        decision.phase,
        decision.outcome,
        decision.cause,
        result.session_disposition_at_completion,
        diagnostic,
        truncated,
        false,
        if (result.model_error) |detail| projectModelError(projector, detail, &run.initialRedactionSecrets()) else null,
        observed.environment_fault,
        result.event_delivery_lost,
    );
}

fn commitBeginFailure(projector: TextProjector, run: *state.RunRecord, failure: agent.BeginRunFailure) void {
    const decision = policy.classifyBeginFailure(run, failure);
    _ = commitRunTerminal(
        projector,
        run,
        decision.phase,
        decision.outcome,
        decision.cause,
        failure.session_disposition,
        "",
        false,
        true,
        null,
        null,
        false,
    );
}

fn projectModelError(projector: TextProjector, value: agent.ModelError, secrets: []const []const u8) state.RunModelError {
    var result: state.RunModelError = .{ .detail = value };
    const source = value.view();
    const message = projector.project(&result.detail.message.bytes, source.message, secrets);
    result.detail.message.len = message.len;
    @memset(result.detail.message.bytes[message.len..], 0);
    result.host_redacted = message.redacted;
    result.host_truncated = message.truncated;
    inline for (.{ "code", "type", "request_id" }) |field| {
        if (@field(result.detail, field)) |*target| {
            const projected = projector.project(&target.bytes, @field(source, field).?, secrets);
            target.len = projected.len;
            @memset(target.bytes[projected.len..], 0);
            result.host_redacted = result.host_redacted or projected.redacted;
            result.host_truncated = result.host_truncated or projected.truncated;
        }
    }
    return result;
}

fn commitCompactTerminal(
    projector: TextProjector,
    compact: *state.CompactRecord,
    result: *const agent.CompactTerminalResult,
) void {
    const decision = policy.classifyCompactTerminal(result);
    _ = commitCompactProductTerminal(
        projector,
        compact,
        decision.phase,
        policy.productCompactCause(compact, decision.cause),
        result.session_disposition_at_completion,
        .{
            .input_tokens = result.input_tokens,
            .output_tokens = result.output_tokens,
            .cache_read_input_tokens = result.cache_read_input_tokens,
            .cache_creation_input_tokens = result.cache_creation_input_tokens,
        },
        result.before_context_tokens,
        result.after_context_tokens,
        result.diagnostic(),
        result.diagnostic_truncated,
        false,
    );
}

pub fn commitCompactProductTerminal(
    projector: TextProjector,
    compact: *state.CompactRecord,
    phase: state.CompactPhase,
    cause: ?state.CompactCause,
    session_disposition: agent.SessionDisposition,
    usage: state.UsageView,
    before_context_tokens: u64,
    after_context_tokens: u64,
    diagnostic: []const u8,
    source_diagnostic_truncated: bool,
    exclude_on_product_terminal: bool,
) bool {
    if (compact.terminal_publication.cmpxchgStrong(.open, .publishing, .acq_rel, .acquire) == null) {
        // As for a Run: a phase that does not end a compact is mended to
        // `failed`, never stored as it came.
        const ended: state.CompactPhase = if (state.isTerminalCompactPhase(phase)) phase else .failed;
        const projected = projector.project(
            compact.terminal_diagnostic,
            diagnostic,
            &.{compact.redaction_secret},
        );
        const diagnostic_len = terminal_rules.legalTextLength(compact.terminal_diagnostic[0..projected.len], compact.terminal_diagnostic.len);
        compact.terminal_payload = .{
            .exclude_on_product_terminal = exclude_on_product_terminal,
            .phase = ended,
            .cause = cause,
            .before_context_tokens = before_context_tokens,
            .after_context_tokens = after_context_tokens,
            .usage = usage,
            .session_disposition_at_completion = session_disposition,
            .diagnostic_len = diagnostic_len,
            .diagnostic_truncated = source_diagnostic_truncated or projected.truncated or diagnostic_len != projected.len,
            .diagnostic_redacted = projected.redacted,
        };
        compact.terminal_publication.store(.published, .release);
        return true;
    }
    _ = state.compactTerminalPayload(compact).?;
    return false;
}

const CheckpointSinkContext = struct {
    writer: *checkpoint_store.Writer,
    cancelled: *std.atomic.Value(bool),

    fn write(context: ?*anyopaque, bytes: []const u8) agent.CheckpointSinkWriteResult {
        const self: *CheckpointSinkContext = @ptrCast(@alignCast(context orelse return .contract_failed));
        if (self.cancelled.load(.acquire)) return .cancelled;
        self.writer.write(bytes) catch |err| return switch (err) {
            error.ResourceLimit => .contract_failed,
            error.WriteFailed => .io_failed,
        };
        return .ok;
    }
};

fn postprocessCheckpoint(
    resources: CheckpointResources,
    access: *agent_session.Access,
    postprocess: *state.CheckpointPostprocess,
    context: state.CheckpointExportContext,
    checkpoint_lease: *?worker_lease.WorkerLease,
) bool {
    if (resources.store_health.load(.acquire) != .ready) return false;
    const store = resources.store orelse return false;
    std.debug.assert(postprocess.lease == null);
    if (checkpoint_lease.*) |*lease| {
        postprocess.lease = lease.take();
    } else unreachable;
    checkpoint_lease.* = null;
    postprocess.binding_epoch = context.binding_epoch;
    postprocess.state.store(.exporting, .release);
    if (postprocess.cancelled.load(.acquire)) {
        publishCheckpointFailure(postprocess, .cancelled);
        return true;
    }
    var writer = store.begin(context.task_id, resources.limits.hard_bytes) catch {
        publishCheckpointFailure(postprocess, .io_failed);
        return true;
    };
    defer writer.deinit();
    var sink_context = CheckpointSinkContext{ .writer = &writer, .cancelled = &postprocess.cancelled };
    const started = std.Io.Timestamp.now(resources.io, .awake);
    var outcome = access.exportCheckpoint(
        resources.limits,
        .{ .context = &sink_context, .write_fn = CheckpointSinkContext.write },
        context.last_run_id,
        context.last_compact_id,
        context.model,
    ) catch {
        postprocess.session_disposition = switch (access.sessionState()) {
            .poisoned => .poisoned,
            .closing, .closed => .closing,
            else => .reusable,
        };
        publishCheckpointFailure(postprocess, .export_failed);
        return true;
    };
    const finished = std.Io.Timestamp.now(resources.io, .awake);
    const duration_ns: i128 = @intCast(started.durationTo(finished).nanoseconds);
    switch (outcome) {
        .failure => |failure| {
            const attempt = policy.checkpointFailureAttempt(failure);
            postprocess.session_disposition = switch (failure.disposition) {
                .reusable => .reusable,
                .poisoned => .poisoned,
            };
            outcome.deinit();
            publishCheckpointFailure(postprocess, attempt);
            return true;
        },
        .success => |*success| {
            postprocess.session_disposition = .reusable;
            const chunk_count = success.checkpoint.chunk_count;
            var candidate = state.CheckpointCandidate{
                .record = takeCheckpointRecord(
                    success,
                    context.task_id,
                    context.terminal_kind,
                    context.terminal_id,
                    context.binding_epoch,
                ),
                .metrics = .{ .chunk_count = chunk_count, .export_duration_ns = duration_ns },
            };
            outcome = undefined;
            const identity = writer.commit(
                candidate.record.blob.generation,
                candidate.record.blob.digest,
                candidate.record.blob.byte_size,
            ) catch |err| {
                if (err == error.PersistenceOutcomeUnknown) {
                    resources.store_health.store(.outcome_unknown, .release);
                    candidate.record.deinit(resources.allocator);
                    publishCheckpointFailure(postprocess, .outcome_unknown);
                    return true;
                }
                candidate.record.deinit(resources.allocator);
                publishCheckpointFailure(postprocess, .io_failed);
                return true;
            };
            candidate.record.blob = identity;
            postprocess.payload = .{ .candidate = candidate };
            postprocess.state.store(.candidate_ready, .release);
            return true;
        },
    }
}

fn publishCheckpointFailure(postprocess: *state.CheckpointPostprocess, attempt: state.CheckpointAttempt) void {
    postprocess.payload = .{ .failure = attempt };
    postprocess.state.store(.failure_ready, .release);
}

fn takeCheckpointRecord(
    success: *agent.CheckpointSuccess,
    task_id: u64,
    terminal_kind: std.meta.Tag(checkpoint_record.Terminal),
    terminal_id: u64,
    binding_epoch: u64,
) checkpoint_record.Record {
    const description = &success.description;
    if (description.skill_catalog_revision) |value| description.allocator.free(value);
    description.allocator.free(description.mcp_selection_fingerprint);
    const terminal: checkpoint_record.Terminal = switch (terminal_kind) {
        .run => .{ .run = terminal_id },
        .compact => .{ .compact = terminal_id },
        .approval => .{ .approval = terminal_id },
    };
    const result = checkpoint_record.Record{
        .blob = .{
            .task_id = task_id,
            .generation = success.checkpoint.generation,
            .byte_size = success.checkpoint.total_bytes,
            .digest = success.checkpoint.digest,
        },
        .session = .{
            .logical_session_id = description.session_id,
            .last_run_id = description.last_run_id,
            .last_compact_id = description.last_compact_id,
            .model = description.model,
        },
        .anchor = .{ .terminal = terminal, .binding_epoch = binding_epoch },
    };
    success.* = undefined;
    return result;
}

pub fn cancelPreparedRunOrPanic(access: *agent_session.Access, run_id: u64) void {
    access.cancelPreparedRun(run_id) catch |err| std.debug.panic(
        "Executor removed queued Run {d}, but Agent rejected prepared cancellation: {s}",
        .{ run_id, @errorName(err) },
    );
}

pub fn cancelPreparedCompactOrPanic(access: *agent_session.Access, operation_id: u64) void {
    access.cancelPreparedCompact(operation_id) catch |err| std.debug.panic(
        "Executor removed queued compact {d}, but Agent rejected prepared cancellation: {s}",
        .{ operation_id, @errorName(err) },
    );
}

// What Task stores when it accepts a Run's terminal, for boundary values that
// reach acceptance directly. The Agent bounds what AgentCore sends before it
// gets here; these rows are what acceptance itself does with what it is
// given. A row that changes is an intended behavior change listed in its PR.
const terminal_acceptance = struct {
    const Fault = struct { tool: []const u8, code: []const u8 };
    const Row = struct {
        name: []const u8,
        phase: state.RunPhase = .failed,
        outcome: state.RunOutcome = .failed,
        cause: state.RunCause,
        fault: ?Fault = null,
        diagnostic: []const u8 = "",
        /// What Task keeps.
        kept_phase: state.RunPhase = .failed,
        kept_outcome: state.RunOutcome = .failed,
        kept_fault: ?Fault = null,
        kept_diagnostic: []const u8 = "",
        kept_truncated: bool = false,
    };
    const rows = [_]Row{
        .{ .name = "fault", .cause = .environment_unavailable, .fault = .{ .tool = "Bash", .code = "working_dir_unavailable" }, .kept_fault = .{ .tool = "Bash", .code = "working_dir_unavailable" } },
        .{ .name = "fault without a code", .cause = .environment_unavailable, .fault = .{ .tool = "Bash", .code = "" }, .kept_fault = .{ .tool = "Bash", .code = "" } },
        .{ .name = "fault without a tool", .cause = .environment_unavailable, .fault = .{ .tool = "", .code = "working_dir_unavailable" } },
        .{ .name = "fault of another cause", .cause = .tool_failure, .fault = .{ .tool = "Bash", .code = "working_dir_unavailable" } },
        .{ .name = "diagnostic", .cause = .provider_failure, .diagnostic = "plain", .kept_diagnostic = "plain" },
        .{ .name = "diagnostic ending in part of a character", .cause = .provider_failure, .diagnostic = "abc\xc3", .kept_diagnostic = "abc", .kept_truncated = true },
        .{ .name = "diagnostic holding a byte that is not UTF-8", .cause = .provider_failure, .diagnostic = "abc\xffdef", .kept_diagnostic = "abc", .kept_truncated = true },
        .{ .name = "completed outcome beside a failed phase", .phase = .failed, .outcome = .completed, .cause = .provider_failure },
        .{ .name = "phase that does not end a Run", .phase = .running, .outcome = .stopped, .cause = .provider_failure, .kept_phase = .stopped, .kept_outcome = .stopped },
    };
};

test "terminal values Task keeps when it accepts a Run's terminal are pinned (S2 table)" {
    for (terminal_acceptance.rows) |row| {
        errdefer std.debug.print("terminal acceptance row {s}\n", .{row.name});
        var storage: [64]u8 = undefined;
        var record: state.RunRecord = .{
            .id = 7,
            .generation = 1,
            .execution_generation = 1,
            .execution_protocol = .anthropic_messages,
            .execution_model = "fixture",
            .permission_profile = .approval_required,
            .permission_interaction = .interactive,
            .input = .{ .text = .{ .value = &.{} } },
            .commentary_ends = &.{},
            .tools = &.{},
            .terminal_diagnostic = &storage,
        };
        const fault: ?agent.EnvironmentFault = if (row.fault) |value| .init(value.tool, value.code, 3, 3) else null;
        try std.testing.expect(commitRunTerminal(.{ .project_fn = projectSanitized }, &record, row.phase, row.outcome, row.cause, .reusable, row.diagnostic, false, false, null, fault, false));
        const terminal = state.terminalPayload(&record).?;
        try std.testing.expectEqual(row.kept_phase, terminal.phase);
        try std.testing.expectEqual(row.kept_outcome, terminal.outcome);
        try std.testing.expect(terminal_rules.phaseOutcomeLegal(terminal.phase, terminal.outcome));
        if (row.kept_fault) |expected| {
            const kept = terminal.environment_fault orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(expected.tool, kept.toolName());
            try std.testing.expectEqualStrings(expected.code, kept.codeName());
        } else try std.testing.expect(terminal.environment_fault == null);
        try std.testing.expectEqualStrings(row.kept_diagnostic, record.terminal_diagnostic[0..terminal.diagnostic_len]);
        try std.testing.expectEqual(row.kept_truncated, terminal.diagnostic_truncated);
        // Whatever acceptance keeps, history's rules accept.
        try std.testing.expect(terminal_rules.diagnosticLegal(record.terminal_diagnostic[0..terminal.diagnostic_len], storage.len));
        if (terminal.environment_fault) |*kept| {
            try std.testing.expect(terminal_rules.faultBelongsTo(terminal.cause));
            try std.testing.expect(terminal_rules.faultTextsLegal(kept.toolName(), kept.codeName()));
        }
    }
}

test "callback diagnostic enrichment preserves terminal decisions and bounded credential redaction" {
    for ([_]bool{ false, true }) |observed| {
        for ([_]usize{ 1, 512 }) |capacity| {
            var storage: [512]u8 = undefined;
            var record: state.RunRecord = .{
                .id = 7,
                .generation = 1,
                .execution_generation = 1,
                .execution_protocol = .anthropic_messages,
                .execution_model = "fixture",
                .permission_profile = .approval_required,
                .permission_interaction = .interactive,
                .input = .{ .text = .{ .value = &.{} } },
                .commentary_ends = &.{},
                .tools = &.{},
                .terminal_diagnostic = storage[0..capacity],
                .initial_credentials = .{ "SECRET-KEY", &.{}, &.{} },
            };
            const run = &record;
            var result: agent.TerminalResult = .{
                .allocator = std.testing.allocator,
                .diagnostic_storage = try std.testing.allocator.dupe(u8, "SECRET-KEY"),
                .diagnostic_len = "SECRET-KEY".len,
                .diagnostic_truncated = false,
                .abi_status = .callback_failed,
                .raw_status_code = null,
                .stop_reason = null,
                .raw_stop_reason_code = null,
                .abort_status = null,
                .raw_abort_status_code = null,
                .termination_signal = .{ .event_pump_failure = .invalid_event },
                .failure = .abi_status,
                .session_disposition_at_completion = .poisoned,
                .first_callback_rejection = if (observed) .{ .boundary = .event_decode, .reason = .decode_failed, .failure = error.InvalidPayload, .encoded_bytes = 2 } else null,
            };
            defer result.deinit();
            const decision = policy.classifyAgentTerminal(&result);
            try std.testing.expect(commitAgentTerminal(.{ .project_fn = projectSanitized }, run, &result));
            const terminal = state.terminalPayload(run).?;
            try std.testing.expectEqual(decision.phase, terminal.phase);
            try std.testing.expectEqual(decision.outcome, terminal.outcome);
            try std.testing.expectEqual(decision.cause, terminal.cause);
            try std.testing.expectEqual(agent.SessionDisposition.poisoned, terminal.session_disposition_at_completion);
            const diagnostic = run.terminal_diagnostic[0..terminal.diagnostic_len];
            try std.testing.expect(std.mem.indexOf(u8, diagnostic, "SECRET-KEY") == null);
            if (capacity == 1) try std.testing.expect(terminal.diagnostic_truncated) else {
                try std.testing.expect(std.mem.indexOf(u8, diagnostic, agent.core_manifest_sha256) != null);
                try std.testing.expect(std.mem.indexOf(u8, diagnostic, if (observed) "decode_failed" else "unobserved") != null);
            }
        }
    }
}

test "terminal file observation loss is retained even without a file record" {
    var run: state.RunRecord = .{
        .id = 7,
        .generation = 1,
        .execution_generation = 1,
        .execution_protocol = .openai_chat_completions,
        .execution_model = "fixture",
        .permission_profile = .approval_required,
        .permission_interaction = .interactive,
        .input = .{ .text = .{ .value = &.{} } },
        .commentary_ends = &.{},
        .tools = &.{},
        .file_change_observation = .collecting,
        .terminal_diagnostic = &.{},
    };
    const result: agent.TerminalResult = .{
        .allocator = std.testing.allocator,
        .diagnostic_storage = &.{},
        .diagnostic_len = 0,
        .diagnostic_truncated = false,
        .abi_status = .ok,
        .raw_status_code = null,
        .stop_reason = .end_turn,
        .raw_stop_reason_code = null,
        .abort_status = null,
        .raw_abort_status_code = null,
        .termination_signal = null,
        .failure = null,
        .session_disposition_at_completion = .reusable,
        .file_changes_lost = true,
    };
    try std.testing.expect(commitAgentTerminal(.{ .project_fn = projectSanitized }, &run, &result));
    run.event_stream_finalized = true;
    try std.testing.expectEqual(@as(usize, 0), run.file_changes.len);
    try std.testing.expect(run.file_changes_known_loss);
    try std.testing.expectEqual(state.FileChangeObservation.incomplete, state.finalizedFileChangeObservation(&run));
    try std.testing.expectEqual(state.RunOutcome.completed, state.productTerminalFacts(&run).?.outcome);
}

test "model error publication owns sanitized fields and preserves primary and supplemental terminal facts" {
    for ([_]bool{ false, true }) |callback_failed| {
        var storage: [32]u8 = undefined;
        var model_error_storage: state.RunModelError = undefined;
        var run: state.RunRecord = .{
            .id = 7,
            .generation = 1,
            .execution_generation = 1,
            .execution_protocol = .openai_chat_completions,
            .execution_model = "fixture",
            .permission_profile = .approval_required,
            .permission_interaction = .interactive,
            .input = .{ .text = .{ .value = &.{} } },
            .commentary_ends = &.{},
            .tools = &.{},
            .terminal_diagnostic = &storage,
            .model_error_storage = &model_error_storage,
            .initial_credentials = .{ "SECRET", "SECRET-LONG", &.{} },
        };
        var result: agent.TerminalResult = .{
            .allocator = std.testing.allocator,
            .diagnostic_storage = &.{},
            .diagnostic_len = 0,
            .diagnostic_truncated = false,
            .abi_status = if (callback_failed) .callback_failed else .ok,
            .raw_status_code = null,
            .stop_reason = if (callback_failed) null else .api_error,
            .raw_stop_reason_code = null,
            .abort_status = null,
            .raw_abort_status_code = null,
            .termination_signal = if (callback_failed) .{ .event_pump_failure = .invalid_event } else null,
            .failure = if (callback_failed) .abi_status else null,
            .session_disposition_at_completion = if (callback_failed) .poisoned else .reusable,
            .model_error = try agent.ModelError.init(.{
                .run_id = 900,
                .category = .authentication,
                .message = "服务 SECRET-LONG refused",
                .code = "SECRET-code",
                .type = "SECRET-type",
                .request_id = "SECRET-request",
                .retry = .unknown,
                .attempts = 2,
                .http_status = 200,
                .truncated = true,
            }),
        };
        try std.testing.expect(commitAgentTerminal(.{ .project_fn = projectSanitized }, &run, &result));
        result.deinit();
        const terminal = state.terminalPayload(&run).?;
        const observation = terminal.model_error.?;
        const detail = observation.detail.view();
        try std.testing.expectEqual(@as(u64, 900), detail.run_id);
        try std.testing.expectEqual(.authentication, detail.category);
        try std.testing.expectEqualStrings("服务 *** refused", detail.message);
        inline for (.{ "code", "type", "request_id" }) |field|
            try std.testing.expect(std.mem.indexOf(u8, @field(detail, field).?, "SECRET") == null);
        try std.testing.expect(observation.host_redacted);
        try std.testing.expect(!observation.host_truncated);
        try std.testing.expect(detail.truncated);
        try std.testing.expectEqual(@as(u32, 2), detail.attempts);
        try std.testing.expectEqual(@as(?u16, 200), detail.http_status);
        try std.testing.expect(std.mem.indexOf(u8, &observation.detail.message.bytes, "SECRET") == null);
        if (callback_failed) {
            try std.testing.expect(terminal.cause != .provider_failure);
        } else try std.testing.expectEqual(state.RunCause.provider_failure, terminal.cause.?);
        run.event_stream_finalized = true;
        run.event_projection_failure = .dependency_contract_failure;
        try std.testing.expectEqual(state.RunOutcome.dependency_contract_failure, state.productTerminalFacts(&run).?.outcome);
        try std.testing.expect(state.terminalPayload(&run).?.model_error != null);
        try std.testing.expect(!commitAgentTerminal(.{ .project_fn = projectSanitized }, &run, &.{
            .allocator = std.testing.allocator,
            .diagnostic_storage = &.{},
            .diagnostic_len = 0,
            .diagnostic_truncated = false,
            .abi_status = .ok,
            .raw_status_code = null,
            .stop_reason = .end_turn,
            .raw_stop_reason_code = null,
            .abort_status = null,
            .raw_abort_status_code = null,
            .termination_signal = null,
            .failure = null,
            .session_disposition_at_completion = .reusable,
        }));
        try std.testing.expectEqualStrings(detail.message, state.terminalPayload(&run).?.model_error.?.detail.view().message);
    }
}
