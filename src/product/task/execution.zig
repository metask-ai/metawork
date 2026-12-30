//! Task-owned executor payloads and worker callbacks.
//! Jobs borrow only stable records, scoped Agent Session access, narrow effect
//! capabilities, and the specific atomics that keep their records alive. They
//! never retain a composition aggregate or Task runtime pointer.

const std = @import("std");
const log = @import("metawork_log_contract");
const credential_match = @import("product_credential_match");
const agent = @import("metawork_agent_contract");
const checkpoint_record = @import("product_task_checkpoint_record");
const checkpoint_store = @import("product_task_checkpoint_store");
const agent_session = @import("product_task_agent_session");
const state = @import("product_task_state");
const policy = @import("product_task_policy");
const terminal_rules = @import("product_task_terminal");
const worker_lease = @import("product_task_worker_lease");
pub const missing_outputs = @import("missing_outputs.zig");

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
    workspace_id: u64,
    log_sink: ?log.Sink,
    run_trace: RunTrace,
    lease: worker_lease.WorkerLease,
    checkpoint_lease: ?worker_lease.WorkerLease,
    notifier: Notifier,
    projector: TextProjector,
    checkpoint: CheckpointResources,
    /// The application exits: the check of the Run's files is cut short.
    exiting: *const std.atomic.Value(bool),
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
            _ = run.core_handoff.cmpxchgStrong(.unknown, .not_handed, .acq_rel, .acquire);
            run.agent_handoff.store(.finishing, .release);
            commitBeginFailure(job.projector, run, failure);
            job.notifier.notify();
            return;
        },
    };
    run.execution.?.run_control = agent_run.control();
    // The Agent began the Run: its input is Core's from here, whatever ends
    // it, a lost process included (#701). Published with the handoff below.
    run.core_handoff.store(.handed, .release);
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
    observeOutputs(run, .before, &.{}, job.exiting);
    var terminal = agent_run.execute();
    if (terminal.coreWasInvoked()) {
        findMissingOutputs(job.checkpoint.io, run, terminal.receipts.shown.items, job.exiting, job.workspace_id, job.task_id, job.log_sink);
        refreshShownOutputs(run, terminal.receipts.shown.items, job.exiting);
        observeOutputs(run, .after, terminal.receipts.shown.items, job.exiting);
        if (job.exiting.load(.acquire) or run.pending_termination.load(.acquire) != .none)
            run.execution.?.missing_outputs.deinit();
    }
    run.agent_handoff.store(.finishing, .release);
    // Core had nothing to retry: the Conversation never held this Run, so
    // no checkpoint can be taken that ends with it.
    if (terminal.refused_before_admission) run.core_handoff.store(.not_handed, .release);
    run.background_commands = terminal.background_commands;
    _ = commitAgentTerminal(job.projector, run, &terminal);
    // A message Core took nothing in of leaves the Conversation the last
    // checkpoint has. Where an edit took a turn back first, that checkpoint is
    // the only place the turn still is.
    const nothing_taken_in = if (terminal.model_error) |*failure| failure.inputRefusal() != null else false;
    const checkpoint_eligible = terminal.coreWasInvoked() and !terminal.refused_before_admission and !nothing_taken_in and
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
}

/// Finds where the files of the Task's outputs went that are no longer at
/// their paths, or have another file there, by the file each was when it was
/// shown: so before the files this Run showed are read again. Cut short, it
/// says nothing of any.
fn findMissingOutputs(io: std.Io, run: *state.RunRecord, shown: []const agent.OutputReceipt, exiting: *const std.atomic.Value(bool), workspace_id: u64, task_id: u64, log_sink: ?log.Sink) void {
    const delivery = run.file_delivery orelse return;
    const execution = run.execution orelse return;
    const missing = &execution.missing_outputs;
    var capacity_waited_ms: ?u64 = null;
    const found = missing_outputs.findBounded(io, workspace_id, &delivery, shown, execution.tracked_outputs, &run.pending_termination, exiting, &capacity_waited_ms) orelse {
        if (capacity_waited_ms) |waited_ms| if (log_sink) |sink| sink.record(.info, .@"run.output_rename_capacity_timeout", .{
            .task_id = task_id,
            .run_id = run.id,
            .workspace_id = workspace_id,
            .waited_ms = waited_ms,
            .capacity = missing_outputs.max_inflight_rename_scans,
        });
        return;
    };
    if (exiting.load(.acquire) or run.pending_termination.load(.acquire) != .none) {
        var arena = found.arena;
        arena.deinit();
        return;
    }
    missing.arena = found.arena;
    missing.items = found.result.items;
    missing.settled_ids = found.result.settled_ids;
    missing.recovered_ids = found.result.recovered_ids;
}

/// Reads every file this Run showed once more as it ended, so its record
/// holds what the file is when the turn is over: a file shown early and
/// changed later needs no second showing. One that cannot be read now (in
/// use, changing, the check cut short) keeps the facts it was shown with, and
/// one that is gone is `findMissingOutputs`'s.
fn refreshShownOutputs(run: *state.RunRecord, shown: []agent.OutputReceipt, exiting: *const std.atomic.Value(bool)) void {
    const delivery = run.file_delivery orelse return;
    for (shown) |*receipt| {
        if (endCheckCut(run, exiting)) return;
        if (!mayHaveChanged(&delivery, receipt.pathView(), receipt.size_bytes, receipt.modified_ns, exiting)) continue;
        switch (delivery.input.inspect_fn(delivery.input.context, receipt.pathView(), exiting)) {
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
fn observeOutputs(run: *state.RunRecord, phase: enum { before, after }, shown: []const agent.OutputReceipt, exiting: *const std.atomic.Value(bool)) void {
    const delivery = run.file_delivery orelse return;
    const execution = run.execution orelse return;
    for (execution.tracked_outputs) |*output| {
        if (phase == .before) {
            // Stopped before it began, a Run changes nothing.
            if (run.pending_termination.load(.acquire) != .none) return;
            output.before = switch (delivery.input.inspect_fn(delivery.input.context, output.locator, exiting)) {
                .verified => |facts| facts,
                .failed => null,
            };
            continue;
        }
        if (endCheckCut(run, exiting)) return;
        const before = output.before orelse continue;
        // Its file is elsewhere now: another one is at its path.
        if (for (execution.missing_outputs.items) |*entry| {
            if (entry.of == .earlier_runs and std.mem.eql(u8, entry.path, output.locator)) break true;
        } else false) continue;
        if (for (shown) |*receipt| {
            if (std.mem.eql(u8, receipt.pathView(), output.locator)) break true;
        } else false) continue;
        if (!mayHaveChanged(&delivery, output.locator, before.size_bytes, before.modified_ns, exiting)) continue;
        switch (delivery.input.inspect_fn(delivery.input.context, output.locator, exiting)) {
            .verified => |facts| if (!std.mem.eql(u8, &before.sha256, &facts.sha256)) {
                output.after = .{ .size_bytes = facts.size_bytes, .sha256 = facts.sha256 };
            },
            .failed => {},
        }
    }
}

/// The other end-of-Run observations still run on a stopped Run; only exit
/// cuts them short. Rename searching has its own stop gate.
fn endCheckCut(run: *const state.RunRecord, exiting: *const std.atomic.Value(bool)) bool {
    return exiting.load(.acquire) or run.pending_termination.load(.acquire) == .app_shutdown;
}

/// Whether a file has to be read again to say what it holds. One with the size
/// and modification time it was last read with has not changed, and one that
/// cannot be located has nothing to say.
fn mayHaveChanged(delivery: *const state.OwnedFileDelivery, path: []const u8, size_bytes: u64, modified_ns: i96, exiting: *const std.atomic.Value(bool)) bool {
    const stamp = delivery.stamp_fn orelse return true;
    return switch (stamp(delivery.input.context, path, exiting)) {
        .file => |now| now.size_bytes != size_bytes or now.modified_ns != modified_ns,
        .gone, .unknown => false,
    };
}

const never_exiting: std.atomic.Value(bool) = .init(false);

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
    observeOutputs(&run, .before, &.{}, &never_exiting);
    observeOutputs(&run, .after, &.{}, &never_exiting);
    try std.testing.expect(artifacts[0].after == null);
    source.byte = 3;
    var shown = [_]agent.OutputReceipt{try .init(("02" ** 8).*, "report.docx", .{ .size_bytes = 4, .sha256 = @splat(2), .kind = .file, .modified_ns = 0 })};
    observeOutputs(&run, .after, &shown, &never_exiting);
    try std.testing.expect(artifacts[0].after == null);
    observeOutputs(&run, .after, &.{}, &never_exiting);
    try std.testing.expectEqual(state.OutputRecord.Digest{ .size_bytes = 4, .sha256 = @splat(3) }, artifacts[0].after.?);
}

test "an earlier output that moved is not said to hold what the file at its old path does" {
    const Source = struct {
        byte: u8 = 1,
        fn inspect(context: *anyopaque, _: []const u8, _: *const std.atomic.Value(bool)) agent.FileDeliveryInspection {
            const self: *@This() = @ptrCast(@alignCast(context));
            return .{ .verified = .{ .size_bytes = 4, .sha256 = @splat(self.byte), .kind = .file, .modified_ns = 0 } };
        }
        fn release(_: *anyopaque) void {}
    };
    var source: Source = .{};
    var tracked = [_]state.TrackedOutput{.{ .id = ("01" ** 16).*, .locator = @constCast("quote.md") }};
    var execution: state.RunExecution = .{ .tracked_outputs = &tracked };
    var run: state.RunRecord = undefined;
    run.execution = &execution;
    run.pending_termination = .init(.none);
    run.file_delivery = .{ .input = .{ .context = &source, .inspect_fn = Source.inspect }, .release_fn = Source.release };
    observeOutputs(&run, .before, &.{}, &never_exiting);
    source.byte = 2;
    execution.missing_outputs.items = &.{.{ .path = "quote.md", .now = "quote-a.md", .of = .earlier_runs }};
    observeOutputs(&run, .after, &.{}, &never_exiting);
    try std.testing.expect(tracked[0].after == null);
    execution.missing_outputs.items = &.{};
    observeOutputs(&run, .after, &.{}, &never_exiting);
    try std.testing.expect(tracked[0].after != null);
}

test "the end of a Run reads a shown file again only when its size or modification time moved" {
    const Source = struct {
        size: u64 = 4,
        modified_ns: i96 = 10,
        byte: u8 = 2,
        reads: usize = 0,
        unreadable: ?state.OwnedFileDelivery.OutputStamp = null,
        fn inspect(context: *anyopaque, _: []const u8, _: *const std.atomic.Value(bool)) agent.FileDeliveryInspection {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.reads += 1;
            return .{ .verified = .{ .size_bytes = self.size, .sha256 = @splat(self.byte), .kind = .image, .modified_ns = self.modified_ns } };
        }
        fn stamp(context: *anyopaque, _: []const u8, _: *const std.atomic.Value(bool)) state.OwnedFileDelivery.OutputStamp {
            const self: *@This() = @ptrCast(@alignCast(context));
            return if (self.unreadable) |answer| answer else .{ .file = .{ .size_bytes = self.size, .modified_ns = self.modified_ns } };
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

    refreshShownOutputs(&run, &shown, &never_exiting);
    try std.testing.expectEqual(@as(usize, 0), source.reads);
    try std.testing.expectEqual(agent.OutputKind.file, shown[0].kind);

    source.byte = 3;
    source.modified_ns = 11;
    refreshShownOutputs(&run, &shown, &never_exiting);
    try std.testing.expectEqual(@as(usize, 1), source.reads);
    try std.testing.expectEqual(@as(u8, 3), shown[0].sha256[0]);
    try std.testing.expectEqual(agent.OutputKind.image, shown[0].kind);
    try std.testing.expectEqualStrings("report.docx", shown[0].pathView());

    // What cannot be read now, or is gone, keeps the facts it was read with.
    source.modified_ns = 12;
    for ([_]state.OwnedFileDelivery.OutputStamp{ .unknown, .gone }) |answer| {
        source.unreadable = answer;
        refreshShownOutputs(&run, &shown, &never_exiting);
        try std.testing.expectEqual(@as(usize, 1), source.reads);
        try std.testing.expectEqual(@as(i96, 11), shown[0].modified_ns);
    }
}

test "a restored settled output remains tracked for a later content update" {
    const Source = struct {
        byte: u8 = 1,
        fn inspect(context: *anyopaque, _: []const u8, _: *const std.atomic.Value(bool)) agent.FileDeliveryInspection {
            const self: *@This() = @ptrCast(@alignCast(context));
            return .{ .verified = .{ .size_bytes = 4, .sha256 = @splat(self.byte), .kind = .file, .modified_ns = self.byte } };
        }
        fn stamp(context: *anyopaque, _: []const u8, _: *const std.atomic.Value(bool)) state.OwnedFileDelivery.OutputStamp {
            const self: *@This() = @ptrCast(@alignCast(context));
            return .{ .file = .{ .size_bytes = 4, .modified_ns = self.byte } };
        }
        fn release(_: *anyopaque) void {}
    };
    var source: Source = .{};
    var tracked = [_]state.TrackedOutput{.{ .id = @splat('a'), .locator = @constCast("restored.txt"), .rename_settled = true }};
    var execution: state.RunExecution = .{ .tracked_outputs = &tracked };
    var run: state.RunRecord = undefined;
    run.execution = &execution;
    run.pending_termination = .init(.none);
    run.file_delivery = .{ .input = .{ .context = &source, .inspect_fn = Source.inspect }, .release_fn = Source.release, .stamp_fn = Source.stamp };
    observeOutputs(&run, .before, &.{}, &never_exiting);
    source.byte = 2;
    observeOutputs(&run, .after, &.{}, &never_exiting);
    try std.testing.expectEqual(@as(u8, 2), tracked[0].after.?.sha256[0]);
}

test "a Run is checked as it ends whatever stopped it, except the exit" {
    const Source = struct {
        modified_ns: i96 = 10,
        reads: usize = 0,
        fn inspect(context: *anyopaque, _: []const u8, _: *const std.atomic.Value(bool)) agent.FileDeliveryInspection {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.reads += 1;
            return .{ .verified = .{ .size_bytes = 4, .sha256 = @splat(@intCast(self.modified_ns)), .kind = .file, .modified_ns = self.modified_ns } };
        }
        fn stamp(context: *anyopaque, path: []const u8, _: *const std.atomic.Value(bool)) state.OwnedFileDelivery.OutputStamp {
            const self: *@This() = @ptrCast(@alignCast(context));
            return if (std.mem.eql(u8, path, "deleted.docx")) .gone else .{ .file = .{ .size_bytes = 4, .modified_ns = self.modified_ns } };
        }
        fn filesOfSize(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u64, _: *const std.atomic.Value(bool)) ?[]const []const u8 {
            return &.{};
        }
        fn inodeOf(_: *anyopaque, _: []const u8, _: *const state.OwnedFileDelivery.Facts) ?std.Io.File.INode {
            return null;
        }
        fn release(_: *anyopaque) void {}
        fn retain(_: *anyopaque) void {}
    };
    for (std.enums.values(state.PendingInterruption)) |reason| for ([_]bool{ false, true }) |exits| {
        errdefer std.debug.print("{t}, exits {}\n", .{ reason, exits });
        var source: Source = .{};
        var tracked = [_]state.TrackedOutput{.{ .id = ("01" ** 16).*, .locator = @constCast("earlier.docx") }};
        var execution: state.RunExecution = .{ .allocator = std.testing.allocator, .tracked_outputs = &tracked };
        var run: state.RunRecord = undefined;
        run.execution = &execution;
        run.pending_termination = .init(.none);
        run.file_delivery = .{
            .input = .{ .context = &source, .inspect_fn = Source.inspect },
            .release_fn = Source.release,
            .stamp_fn = Source.stamp,
            .rename_search = .{
                .retain_fn = Source.retain,
                .files_of_size_fn = Source.filesOfSize,
                .inode_fn = Source.inodeOf,
            },
        };
        var shown = [_]agent.OutputReceipt{try .init(("02" ** 8).*, "report.docx", .{ .size_bytes = 4, .sha256 = @splat(10), .kind = .file, .modified_ns = 10 })};
        observeOutputs(&run, .before, &.{}, &never_exiting);
        try std.testing.expectEqual(@as(usize, 1), source.reads);

        run.pending_termination = .init(reason);
        const exiting: std.atomic.Value(bool) = .init(exits);
        // Nothing moved, nothing is read.
        refreshShownOutputs(&run, &shown, &exiting);
        observeOutputs(&run, .after, &shown, &exiting);
        try std.testing.expectEqual(@as(usize, 1), source.reads);

        source.modified_ns = 11;
        refreshShownOutputs(&run, &shown, &exiting);
        observeOutputs(&run, .after, &shown, &exiting);
        const checked = !exits and reason != .app_shutdown;
        try std.testing.expectEqual(@as(usize, if (checked) 3 else 1), source.reads);
        try std.testing.expectEqual(@as(u8, if (checked) 11 else 10), shown[0].sha256[0]);
        try std.testing.expectEqual(checked, tracked[0].after != null);

        // Nothing is given up by a rename search that stop or exit cut short.
        const deleted = [_]agent.OutputReceipt{try .init(("03" ** 8).*, "deleted.docx", .{ .size_bytes = 4, .sha256 = @splat(10), .kind = .file, .modified_ns = 10 })};
        findMissingOutputs(std.testing.io, &run, &deleted, &exiting, 1, 1, null);
        defer execution.missing_outputs.deinit();
        const search_checked = !exits and reason == .none;
        try std.testing.expectEqual(@as(usize, if (search_checked) 1 else 0), execution.missing_outputs.items.len);
        if (search_checked) try std.testing.expect(execution.missing_outputs.items[0].now == null);
    };
}

pub fn cancelRun(context: *anyopaque) void {
    const job: *RunJob = @ptrCast(@alignCast(context));
    defer job.finish();
    const run = job.run;
    _ = run.pending_termination.cmpxchgStrong(.none, .app_shutdown, .acq_rel, .acquire);
    // Stopped before it began: Core never had its input.
    _ = run.core_handoff.cmpxchgStrong(.unknown, .not_handed, .acq_rel, .acquire);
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
    job.notifier.notify();
}

pub fn executeCompact(context: *anyopaque) void {
    const job: *CompactJob = @ptrCast(@alignCast(context));
    defer job.finish();
    const compact = job.compact;
    compact.agent_handoff.store(.running, .release);
    // Control reads the handoff on a lifecycle pass, and nothing else wakes
    // it until the compaction ends: the wake follows the store.
    job.notifier.notify();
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
    run.saved_copy = result.saved_copy;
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
        result.refused_before_admission or (if (result.model_error) |*detail| detail.inputRefusal() != null else false),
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
    compact.saved_copy = result.saved_copy;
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
    const usable = if (resources.store_health.load(.acquire) == .ready) resources.store else null;
    if (usable == null and !context.shared) return false;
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
    const store = usable orelse {
        tellUnstoredCopy(resources, access, postprocess, context);
        postprocess.payload = .none;
        postprocess.state.store(.failure_ready, .release);
        return true;
    };
    var writer = store.begin(context.task_id, resources.limits.hard_bytes) catch {
        if (context.shared) tellUnstoredCopy(resources, access, postprocess, context);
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
        postprocess.session_disposition = dispositionNow(access);
        publishCheckpointFailure(postprocess, .export_failed);
        return true;
    };
    const finished = std.Io.Timestamp.now(resources.io, .awake);
    const duration_ns: i128 = @intCast(started.durationTo(finished).nanoseconds);
    switch (outcome) {
        .failure => |failure| {
            const attempt = policy.checkpointFailureAttempt(failure);
            if (failure.saved_version) |*version|
                postprocess.shared_copy = .from(resources.allocator, version.content_id.slice(), version.count);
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
            const context_usage = success.description.context;
            const compact_boundary = success.description.compact_boundary;
            const copy_is_large = success.copy_is_large;
            var candidate = state.CheckpointCandidate{
                .context = context_usage,
                .shared_copy = .from(resources.allocator, success.description.content_id, success.description.message_count),
                .record = takeCheckpointRecord(
                    success,
                    context.task_id,
                    context.terminal_kind,
                    context.terminal_id,
                    context.binding_epoch,
                ),
                .compact_boundary = compact_boundary,
                .copy_is_large = copy_is_large,
                .metrics = .{ .chunk_count = chunk_count, .export_duration_ns = duration_ns },
            };
            outcome = undefined;
            const identity = writer.commit(
                candidate.record.blob.generation,
                candidate.record.blob.digest,
                candidate.record.blob.byte_size,
            ) catch |err| {
                postprocess.shared_copy = candidate.shared_copy;
                candidate.shared_copy = null;
                if (err == error.PersistenceOutcomeUnknown) {
                    resources.store_health.store(.outcome_unknown, .release);
                    candidate.deinit(resources.allocator);
                    publishCheckpointFailure(postprocess, .outcome_unknown);
                    return true;
                }
                candidate.deinit(resources.allocator);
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

/// What the Session is good for after a call on it that came to nothing.
fn dispositionNow(access: *agent_session.Access) agent.SessionDisposition {
    return switch (access.sessionState()) {
        .poisoned => .poisoned,
        .closing, .closed => .closing,
        else => .reusable,
    };
}

/// Takes down what the shared copy holds after an operation no checkpoint of
/// which can be stored. The Session tells it as it does where storing one
/// fails, and what became of the Session itself is taken down as it is there.
fn tellUnstoredCopy(resources: CheckpointResources, access: *agent_session.Access, postprocess: *state.CheckpointPostprocess, context: state.CheckpointExportContext) void {
    const nowhere = struct {
        fn write(_: ?*anyopaque, _: []const u8) agent.CheckpointSinkWriteResult {
            return .io_failed;
        }
    }.write;
    var outcome = access.exportCheckpoint(
        resources.limits,
        .{ .context = null, .write_fn = nowhere },
        context.last_run_id,
        context.last_compact_id,
        context.model,
    ) catch {
        postprocess.session_disposition = dispositionNow(access);
        return;
    };
    defer outcome.deinit();
    postprocess.session_disposition = .reusable;
    if (outcome != .failure) return;
    if (outcome.failure.disposition == .poisoned) postprocess.session_disposition = .poisoned;
    if (outcome.failure.saved_version) |*version|
        postprocess.shared_copy = .from(resources.allocator, version.content_id.slice(), version.count);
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
    if (description.content_id) |value| description.allocator.free(value);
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
            .message_count = description.message_count,
            .told = .of(description.told.last_run_id, description.told.last_compact_id, description.last_run_id, description.last_compact_id),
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
                .initial_credentials = .{ "SECRET-KEY", &.{}, &.{}, &.{} },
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
            .initial_credentials = .{ "SECRET", "SECRET-LONG", &.{}, &.{} },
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
