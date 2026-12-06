//! Bounded approval transaction work. Inputs own an Access and immutable
//! observations, or an encoded history candidate; no worker reads Task state.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const agent_session = @import("product_task_agent_session");
const checkpoint_record = @import("product_task_checkpoint_record");
const checkpoint_store = @import("product_task_checkpoint_store");
const persistence = @import("product_task_persistence");
const worker_lease = @import("product_task_worker_lease");

pub const max_operations: usize = 8;
const state = @import("product_task_state");
pub const FailureReason = state.ApprovalFailureReason;

pub const Notifier = struct {
    context: ?*anyopaque,
    notify_fn: *const fn (?*anyopaque) bool,

    fn notify(self: Notifier) void {
        _ = self.notify_fn(self.context);
    }
};

pub const CheckpointWork = struct {
    access: agent_session.Access,
    store: *checkpoint_store.FileStore,
    store_health: *std.atomic.Value(checkpoint_store.Health),
    limits: agent.CheckpointLimits,
    task_id: u64,
    binding_epoch: u64,
    approval_revision: u64,
    last_run_id: u64,
    last_compact_id: u64,
    model: []const u8,
    expected_mode: agent.PermissionMode,
    target_mode: agent.PermissionMode,
    mutate: bool,
    /// Set on a Task whose Conversation is this AgentCore saved session:
    /// nothing is exported, and the saved session is confirmed instead.
    saved_session_id: ?agent.SavedSessionId = null,
};

pub const HistoryWork = struct {
    input: HistoryInput,
    capability: persistence.Capability,
};

pub const HistoryInput = union(enum) {
    candidate: persistence.OwnedCandidate,
    resolution: persistence.CommitToken,
    pub fn deinit(self: *HistoryInput) void {
        if (self.* == .candidate) self.candidate.deinit();
        self.* = undefined;
    }
};

pub const Work = union(enum) {
    checkpoint: CheckpointWork,
    history: HistoryWork,
    retire: struct { store: *checkpoint_store.FileStore, identity: checkpoint_store.Identity },
};

pub const Failure = struct {
    reason: FailureReason,
    /// True requires closing the attachment and restoring the confirmed
    /// baseline. A failed reverse mutation cannot reconstruct revoked grants.
    restore_required: bool,
};

pub const Outcome = union(enum) {
    none,
    checkpoint: checkpoint_record.Record,
    history: persistence.Commit,
    retired,
    failure: Failure,
};

pub const Job = struct {
    allocator: std.mem.Allocator,
    lease: worker_lease.WorkerLease,
    notifier: Notifier,
    work: Work,
    cancelled: std.atomic.Value(bool) = .init(false),
    state: std.atomic.Value(enum(u8) { queued, running, completed, cancelled }) = .init(.queued),
    outcome: Outcome = .none,

    pub fn execute(context: *anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(context));
        const prior = self.state.cmpxchgStrong(.queued, .running, .acq_rel, .acquire);
        std.debug.assert(prior == null);
        self.outcome = self.run();
        const notifier = self.notifier;
        self.state.store(.completed, .release);
        notifier.notify();
    }

    pub fn cancelQueued(context: *anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(context));
        self.cancelled.store(true, .release);
        const prior = self.state.cmpxchgStrong(.queued, .running, .acq_rel, .acquire);
        std.debug.assert(prior == null);
        // Publish completion last, after every worker-owned result.
        self.outcome = .{ .failure = .{ .reason = .cancelled, .restore_required = false } };
        const notifier = self.notifier;
        self.state.store(.cancelled, .release);
        notifier.notify();
    }

    pub fn requestCancellation(self: *Job) void {
        self.cancelled.store(true, .release);
    }

    pub fn completionReady(self: *const Job) bool {
        return switch (self.state.load(.acquire)) {
            .queued, .running => false,
            .completed, .cancelled => true,
        };
    }

    pub fn takeCheckpoint(self: *Job) ?checkpoint_record.Record {
        if (self.outcome != .checkpoint) return null;
        const record = self.outcome.checkpoint;
        self.outcome = .none;
        return record;
    }

    pub fn historyFailureOrigin(self: *const Job) persistence.FailureOrigin {
        if (self.work != .history or self.work.history.input != .candidate) return .unknown;
        return self.work.history.input.candidate.candidate.failure_origin;
    }

    pub fn historyToken(self: *const Job) ?persistence.CommitToken {
        if (self.work != .history) return null;
        return switch (self.work.history.input) {
            .candidate => |owned| owned.candidate.token,
            .resolution => |token| token,
        };
    }

    pub fn deinit(self: *Job) void {
        std.debug.assert(self.completionReady());
        if (self.outcome == .checkpoint) self.outcome.checkpoint.deinit(self.allocator);
        switch (self.work) {
            .checkpoint => |*work| {
                work.access.deinit();
                self.allocator.free(work.model);
            },
            .history => |*work| work.input.deinit(),
            .retire => {},
        }
        self.lease.deinit();
        const allocator = self.allocator;
        self.* = undefined;
        allocator.destroy(self);
    }

    fn fail(reason: FailureReason, restore_required: bool) Outcome {
        return .{ .failure = .{ .reason = reason, .restore_required = restore_required } };
    }

    fn run(self: *Job) Outcome {
        if (self.cancelled.load(.acquire)) return fail(.cancelled, false);
        switch (self.work) {
            .history => |*work| {
                const result = switch (work.input) {
                    .resolution => |token| work.capability.resolveCommit(token),
                    .candidate => |*owned| work.capability.commitConfirmed(&owned.candidate),
                };
                // Store can report an older unresolved transaction before it
                // prepares this candidate. That gives this job no commit to
                // confirm; reject it rather than publishing a tokenless wait.
                return .{ .history = if (result == .outcome_unknown and self.historyToken() == null) .failed else result };
            },
            .retire => |work| {
                work.store.delete(work.identity);
                return .retired;
            },
            .checkpoint => |*work| return exportCheckpoint(self.allocator, &self.cancelled, work),
        }
    }
};

/// Export work shared by approval changes and execution rebind. The caller
/// retains Access ownership and confirms the returned record separately.
pub fn exportCheckpoint(allocator: std.mem.Allocator, cancelled: *const std.atomic.Value(bool), work: *CheckpointWork) Outcome {
    if (work.saved_session_id) |saved_session_id| return confirmSavedSession(allocator, cancelled, work, saved_session_id);
    if (work.store_health.load(.acquire) != .ready) return Job.fail(.checkpoint_failed, false);
    var writer = work.store.begin(work.task_id, work.limits.hard_bytes) catch return Job.fail(.checkpoint_failed, false);
    defer writer.deinit();
    var mutated = false;
    var generation: ?u64 = null;
    if (work.mutate) {
        const result = work.access.updatePermissionMode(work.expected_mode, work.target_mode) catch |err| {
            const poisoned = work.access.sessionState() == .poisoned;
            return Job.fail(switch (err) {
                error.PermissionModeBudgetRequired => .budget_required,
                error.SessionNotIdle => .busy,
                else => .mode_update_failed,
            }, poisoned);
        };
        mutated = result.changed;
        generation = result.policy_generation;
        if (!mutated) return Job.fail(.dependency_contract, true);
    }
    if (cancelled.load(.acquire)) return Job.fail(.cancelled, mutated);
    var sink = Sink{ .writer = &writer, .cancelled = cancelled };
    var outcome = work.access.exportCheckpoint(
        work.limits,
        .{ .context = &sink, .write_fn = Sink.write },
        work.last_run_id,
        work.last_compact_id,
        work.model,
    ) catch return Job.fail(.checkpoint_failed, mutated or work.access.sessionState() == .poisoned);
    defer outcome.deinit();
    if (outcome == .failure) return Job.fail(
        if (outcome.failure.reason == .busy) .busy else .checkpoint_failed,
        mutated or outcome.failure.disposition == .poisoned,
    );
    const success = &outcome.success;
    if (generation) |expected| if (success.description.policy_generation != expected)
        return Job.fail(.dependency_contract, true);
    if (!permissionModeMatches(success.description.permission_mode, if (work.mutate) work.target_mode else work.expected_mode))
        return Job.fail(.dependency_contract, true);
    const logical_id = allocator.dupe(u8, success.description.session_id) catch return Job.fail(.checkpoint_failed, mutated);
    const model = allocator.dupe(u8, success.description.model) catch {
        allocator.free(logical_id);
        return Job.fail(.checkpoint_failed, mutated);
    };
    var record = checkpoint_record.Record{
        .blob = .{
            .task_id = work.task_id,
            .generation = success.checkpoint.generation,
            .digest = success.checkpoint.digest,
            .byte_size = success.checkpoint.total_bytes,
        },
        .session = .{
            .logical_session_id = logical_id,
            .last_run_id = success.description.last_run_id,
            .last_compact_id = success.description.last_compact_id,
            .model = model,
        },
        .anchor = .{ .terminal = .{ .approval = work.approval_revision }, .binding_epoch = work.binding_epoch },
    };
    const exported = record.blob.?;
    _ = writer.commit(exported.generation, exported.digest, exported.byte_size) catch |err| {
        if (err == error.BlobAlreadyExists) {
            // Identical exports may use an existing immutable blob,
            // but only after the canonical reader verifies it.
            var existing = work.store.openVerified(exported, cancelled) catch {
                record.deinit(allocator);
                return Job.fail(.checkpoint_failed, mutated);
            };
            existing.deinit();
            return .{ .checkpoint = record };
        }
        if (err == error.PersistenceOutcomeUnknown) work.store_health.store(.outcome_unknown, .release);
        record.deinit(allocator);
        return Job.fail(if (err == error.PersistenceOutcomeUnknown) .outcome_unknown else .checkpoint_failed, mutated);
    };
    return .{ .checkpoint = record };
}

/// The saved-session side of `exportCheckpoint`. The permission mode is
/// changed the same way; what follows is a confirmation that the saved
/// session holds the Conversation, not an export. A reopened saved session
/// takes its mode from the Task, so no checkpoint has to carry it.
fn confirmSavedSession(
    allocator: std.mem.Allocator,
    cancelled: *const std.atomic.Value(bool),
    work: *CheckpointWork,
    saved_session_id: agent.SavedSessionId,
) Outcome {
    var mutated = false;
    if (work.mutate) {
        const result = work.access.updatePermissionMode(work.expected_mode, work.target_mode) catch |err| {
            const poisoned = work.access.sessionState() == .poisoned;
            return Job.fail(switch (err) {
                error.PermissionModeBudgetRequired => .budget_required,
                error.SessionNotIdle => .busy,
                else => .mode_update_failed,
            }, poisoned);
        };
        mutated = result.changed;
        if (!mutated) return Job.fail(.dependency_contract, true);
    }
    if (cancelled.load(.acquire)) return Job.fail(.cancelled, mutated);
    const message_count = work.access.confirmSavedSession(saved_session_id) catch |err| return Job.fail(
        switch (err) {
            error.SavedSessionChanged => .dependency_contract,
            error.SavedSessionBehind, error.SavedSessionUnreadable => .checkpoint_failed,
        },
        mutated or err == error.SavedSessionChanged or work.access.sessionState() == .poisoned,
    );
    const record = checkpoint_record.Record.initSavedSession(
        allocator,
        saved_session_id.slice(),
        work.last_run_id,
        work.last_compact_id,
        work.model,
        .{ .terminal = .{ .approval = work.approval_revision }, .binding_epoch = work.binding_epoch },
        message_count,
    ) catch return Job.fail(.checkpoint_failed, mutated);
    return .{ .checkpoint = record };
}

fn permissionModeMatches(mode: anytype, expected: agent.PermissionMode) bool {
    return std.mem.eql(u8, @tagName(mode), @tagName(expected));
}

const Sink = struct {
    writer: *checkpoint_store.Writer,
    cancelled: *const std.atomic.Value(bool),

    fn write(context: ?*anyopaque, bytes: []const u8) agent.CheckpointSinkWriteResult {
        const self: *Sink = @ptrCast(@alignCast(context orelse return .contract_failed));
        if (self.cancelled.load(.acquire)) return .cancelled;
        self.writer.write(bytes) catch |err| return switch (err) {
            error.ResourceLimit => .contract_failed,
            error.WriteFailed => .io_failed,
        };
        return .ok;
    }
};

test "queued approval cancellation publishes one completion and releases owned resources" {
    const Harness = struct {
        fn notify(_: ?*anyopaque) bool {
            return true;
        }
        fn commit(_: ?*anyopaque, _: *persistence.Candidate) persistence.Commit {
            return .committed;
        }
    };
    var leases: worker_lease.WorkerLeaseSet = .{};
    const job = try std.testing.allocator.create(Job);
    job.* = .{
        .allocator = std.testing.allocator,
        .lease = try leases.acquire(),
        .notifier = .{ .context = null, .notify_fn = Harness.notify },
        .work = .{ .history = .{
            .input = .{ .candidate = try persistence.OwnedCandidate.capture(std.testing.allocator, .{ .value = .{ .next_workspace_id = 1, .next_workspace_recent_order = 1, .next_task_id = 7, .next_task_recent_order = 1, .workspaces = &.{}, .tasks = &.{} } }) },
            .capability = .{ .enabled = true, .confirmed_commit_fn = Harness.commit },
        } },
    };
    Job.cancelQueued(job);
    try std.testing.expect(job.completionReady());
    try std.testing.expectEqual(FailureReason.cancelled, job.outcome.failure.reason);
    try std.testing.expect(!job.outcome.failure.restore_required);
    job.deinit();
    try std.testing.expectEqual(@as(usize, 0), leases.liveCount());
}

test "approval history worker publishes the confirmed commit disposition exactly once" {
    const Harness = struct {
        calls: usize = 0,
        result: persistence.Commit,
        fn notify(_: ?*anyopaque) bool {
            return true;
        }
        fn commit(context: ?*anyopaque, candidate: *persistence.Candidate) persistence.Commit {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            std.debug.assert(candidate.value.next_task_id == 7);
            candidate.token = @splat(17);
            self.calls += 1;
            return self.result;
        }
    };
    for ([_]persistence.Commit{ .committed, .failed, .outcome_unknown }) |result| {
        var harness = Harness{ .result = result };
        var leases: worker_lease.WorkerLeaseSet = .{};
        const job = try std.testing.allocator.create(Job);
        job.* = .{
            .allocator = std.testing.allocator,
            .lease = try leases.acquire(),
            .notifier = .{ .context = null, .notify_fn = Harness.notify },
            .work = .{ .history = .{
                .input = .{ .candidate = try persistence.OwnedCandidate.capture(std.testing.allocator, .{ .value = .{ .next_workspace_id = 1, .next_workspace_recent_order = 1, .next_task_id = 7, .next_task_recent_order = 1, .workspaces = &.{}, .tasks = &.{} } }) },
                .capability = .{ .enabled = true, .context = &harness, .confirmed_commit_fn = Harness.commit },
            } },
        };
        Job.execute(job);
        try std.testing.expect(job.completionReady());
        try std.testing.expectEqual(result, job.outcome.history);
        try std.testing.expectEqual(@as(usize, 1), harness.calls);
        job.deinit();
        try std.testing.expectEqual(@as(usize, 0), leases.liveCount());
    }
}

test "approval resolution worker only reads the retained candidate and releases its own copy" {
    const Harness = struct {
        writes: usize = 0,
        reads: usize = 0,
        fn notify(_: ?*anyopaque) bool {
            return true;
        }
        fn write(context: ?*anyopaque, _: *persistence.Candidate) persistence.Commit {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.writes += 1;
            return .committed;
        }
        fn read(context: ?*anyopaque, token: persistence.CommitToken) persistence.Commit {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.reads += 1;
            std.debug.assert(std.mem.eql(u8, &token, &(@as(persistence.CommitToken, @splat(9)))));
            return .committed;
        }
    };
    var harness: Harness = .{};
    var leases: worker_lease.WorkerLeaseSet = .{};
    const job = try std.testing.allocator.create(Job);
    job.* = .{
        .allocator = std.testing.allocator,
        .lease = try leases.acquire(),
        .notifier = .{ .context = null, .notify_fn = Harness.notify },
        .work = .{ .history = .{
            .input = .{ .resolution = @splat(9) },
            .capability = .{ .enabled = true, .context = &harness, .confirmed_commit_fn = Harness.write, .resolve_commit_fn = Harness.read },
        } },
    };
    Job.execute(job);
    try std.testing.expectEqual(persistence.Commit.committed, job.outcome.history);
    try std.testing.expectEqual(@as(usize, 0), harness.writes);
    try std.testing.expectEqual(@as(usize, 1), harness.reads);
    job.deinit();
    try std.testing.expectEqual(@as(usize, 0), leases.liveCount());
}

test "history worker rejects unknown without a candidate token while preserving resolution unknown" {
    const Harness = struct {
        fn notify(_: ?*anyopaque) bool {
            return true;
        }
        fn commit(_: ?*anyopaque, _: *persistence.Candidate) persistence.Commit {
            return .outcome_unknown;
        }
        fn resolve(_: ?*anyopaque, _: persistence.CommitToken) persistence.Commit {
            return .outcome_unknown;
        }
    };
    for ([_]bool{ false, true }) |resolution| {
        var leases: worker_lease.WorkerLeaseSet = .{};
        const job = try std.testing.allocator.create(Job);
        job.* = .{
            .allocator = std.testing.allocator,
            .lease = try leases.acquire(),
            .notifier = .{ .context = null, .notify_fn = Harness.notify },
            .work = .{ .history = .{
                .input = if (resolution) .{ .resolution = @splat(9) } else .{ .candidate = try persistence.OwnedCandidate.capture(std.testing.allocator, .{ .value = .{ .next_workspace_id = 1, .next_workspace_recent_order = 1, .next_task_id = 1, .next_task_recent_order = 1, .workspaces = &.{}, .tasks = &.{} } }) },
                .capability = .{ .enabled = true, .confirmed_commit_fn = Harness.commit, .resolve_commit_fn = Harness.resolve },
            } },
        };
        Job.execute(job);
        const outcome = job.outcome.history;
        const token_present = job.historyToken() != null;
        const completed = job.completionReady();
        job.deinit();
        try std.testing.expect(completed);
        try std.testing.expectEqual(@as(usize, 0), leases.liveCount());
        try std.testing.expectEqual(resolution, token_present);
        try std.testing.expectEqual(if (resolution) persistence.Commit.outcome_unknown else .failed, outcome);
    }
}
