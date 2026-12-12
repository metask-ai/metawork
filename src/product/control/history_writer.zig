//! Product Control's history writer (docs/plans/product-owner-architecture.md
//! §1.5): what is written when, how writes are merged and ordered, and what
//! happens after a write whose outcome is unknown. The owner of a fact decides
//! what to write and how strictly; the writer executes it.

const std = @import("std");
const product_log = @import("metawork_log_contract");
const control = @import("runtime.zig");
const Runtime = control.Runtime;
const Error = control.Error;
const PersistenceRecoveryOutcome = control.PersistenceRecoveryOutcome;
const HandoffTransaction = control.HandoffTransaction;
const product_task = @import("metawork_product_task");
const task_persistence = product_task.history;
const task_runtime = product_task;
const TaskPersistenceHealth = task_persistence.Health;
const CheckpointPersistenceOverride = task_persistence.CheckpointPersistenceOverride;

/// When the next `task.history_commit_slow` may be recorded, and how many
/// slow commits went unrecorded since the last one.
pub const SlowHistoryCommits = struct {
    /// Longer than one 60 Hz frame on the main thread.
    pub const threshold_ms: u64 = 16;
    pub const interval_ms: u64 = std.time.ms_per_hour;
    next_record_ms: ?u64 = null,
    suppressed: u64 = 0,
};

pub const HistoryWritePurpose = enum { projection, required };

pub fn handoffReady(self: *Runtime) Error!void {
    if (self.shutting_down) return error.ExecutorShuttingDown;
    if (!self.task_persistence.enabled or self.task_persistence_health == .degraded or
        !self.task_persistence_health.allowsWrite(.after_readback)) return error.TaskPersistenceUnavailable;
    if (!self.resolveOrdinaryHistoryCommit() or self.pending_handoff != null) return error.TaskPersistenceOutcomeUnknown;
    if (self.requiredHistoryBlocked() or self.task_runtime.approvalChangePending()) return error.TaskBusy;
}

pub fn approvalHistoryBlocked(self: *const Runtime) bool {
    return self.ordinary_history_unknown != null or self.backgroundHistoryBlocked();
}

pub fn backgroundHistoryBlocked(self: *const Runtime) bool {
    return self.approval_history_unknown != null or self.task_runtime.approvalHistoryBlocked();
}

pub fn resolveOrdinaryHistoryCommit(self: *Runtime) bool {
    const token = self.ordinary_history_unknown orelse return self.pending_handoff == null;
    self.syncHistoryCredentials(null, null);
    const outcome = self.task_persistence.resolveCommit(token);
    if (outcome == .outcome_unknown) return false;
    self.ordinary_history_unknown = null;
    if (self.pending_handoff) |*transaction| {
        if (transaction.created) |*created| created.task.reveal();
        self.finishHandoff(transaction, outcome == .committed);
        self.pending_handoff = null;
        self.setTaskPersistenceHealth(if (outcome == .committed) .ready else .write_failed, .unknown);
        self.bumpRevision();
    }
    return true;
}

pub fn requiredHistoryBlocked(self: *Runtime) bool {
    if (self.backgroundHistoryBlocked()) return true;
    if (self.ordinary_history_unknown == null) return self.pending_handoff != null;
    if (!self.resolveOrdinaryHistoryCommit()) return true;
    if (!self.shutting_down) _ = self.change_notifier.notify();
    return false;
}

pub fn captureTaskHistoryCandidate(self: *Runtime, checkpoint: ?CheckpointPersistenceOverride) Error!task_persistence.OwnedCandidate {
    self.syncHistoryCredentials(null, null);
    var scratch = try self.buildTaskStateWireWithCheckpoint(checkpoint);
    defer scratch.deinit();
    if (self.containsKnownHistoryCredential(scratch.state, scratch.preserved)) return error.TaskStoreEncodeFailed;
    return task_persistence.OwnedCandidate.capture(self.allocator, .{ .value = scratch.state, .preserved = scratch.preserved });
}

pub fn queueApprovalProjection(self: *Runtime, resolve_only: bool) !void {
    if (!self.task_runtime.approvalJobCapacityAvailable()) return error.QueueFull;
    if (resolve_only and !self.task_runtime.approvalHistoryWorkerActive()) self.syncHistoryCredentials(null, null);
    var input: task_runtime.HistoryInput = if (resolve_only)
        .{ .resolution = self.approval_history_unknown orelse return error.TaskBusy }
    else
        .{ .candidate = try self.captureTaskHistoryCandidate(null) };
    errdefer input.deinit();
    try self.task_runtime.queueApprovalProjection(input, self.task_persistence, self.approvalExecutor(), self.approvalNotifier());
    if (!resolve_only) self.approval_history_dirty = false;
}

pub fn finishApprovalProjection(context: *anyopaque, completion: task_runtime.Runtime.ApprovalProjectionCompletion) void {
    const self: *Runtime = @ptrCast(@alignCast(context));
    if (completion.commit) |result| switch (result) {
        .committed, .failed => {
            if (completion.readback) {
                if (self.task_runtime.settleModelIntent(result == .committed)) |task_id| {
                    self.rememberTaskModelPreference(task_id);
                }
                self.approval_history_unknown = null;
                self.approval_history_dirty = true;
            }
            if (completion.readback or result == .committed)
                self.setTaskPersistenceHealth(.ready, .unknown)
            else {
                self.approval_history_dirty = true;
                self.markTaskPersistenceWriteFailed(completion.failure_origin);
            }
        },
        .outcome_unknown => {
            if (!completion.readback) {
                std.debug.assert(self.approval_history_unknown == null);
                self.approval_history_unknown = completion.token;
            }
            self.approval_history_dirty = true;
            self.setTaskPersistenceHealth(.outcome_unknown, .unknown);
        },
    } else if (!completion.readback) {
        self.approval_history_dirty = true;
        if (!self.shutting_down) self.markTaskPersistenceWriteFailed(.unknown);
    }
}

pub fn approvalHistoryHealth(context: *anyopaque, health: task_runtime.Runtime.ApprovalHistoryHealth, origin: product_log.Origin) void {
    const self: *Runtime = @ptrCast(@alignCast(context));
    switch (health) {
        .ready => self.setTaskPersistenceHealth(.ready, .unknown),
        .write_failed => self.markTaskPersistenceWriteFailed(origin),
        .outcome_unknown => self.setTaskPersistenceHealth(.outcome_unknown, .unknown),
    }
}

pub fn approvalWriterBlocked(context: *anyopaque) bool {
    const self: *Runtime = @ptrCast(@alignCast(context));
    return self.approvalHistoryBlocked();
}

pub fn captureApprovalHistory(context: *anyopaque, checkpoint: ?CheckpointPersistenceOverride) anyerror!task_persistence.OwnedCandidate {
    const self: *Runtime = @ptrCast(@alignCast(context));
    return self.captureTaskHistoryCandidate(checkpoint);
}

pub fn syncApprovalChanges(self: *Runtime) bool {
    if (self.approval_syncing) return false;
    self.approval_syncing = true;
    defer self.approval_syncing = false;
    const effects = self.approvalEffects();
    var changed = self.task_runtime.reapApprovalJobs(effects);
    if (self.shutting_down) if (self.task_runtime.takeShutdownRestoreWitness()) |token| {
        std.debug.assert(self.approval_history_unknown == null);
        self.approval_history_unknown = token;
    };
    if (!self.shutting_down) if (self.checkpoint_store) |store| {
        self.task_runtime.flushCheckpointRetirements(store, effects.executor, effects.notifier);
    };
    changed = self.task_runtime.advanceApprovalChanges(effects) or changed;
    if (changed) self.bumpRevision();
    return changed;
}

pub fn flushApprovalProjectionNoFail(self: *Runtime) void {
    if (self.approval_history_dirty and !self.shutting_down and
        self.task_persistence_health.operational() and !self.approvalHistoryBlocked())
    {
        self.queueApprovalProjection(false) catch |err| switch (err) {
            error.QueueFull, error.TaskBusy => {},
            else => self.markTaskPersistenceWriteFailed(.unknown),
        };
    }
}

pub fn waitingInputHistoryBlocked(context: *anyopaque) bool {
    const self: *Runtime = @ptrCast(@alignCast(context));
    return self.approvalHistoryBlocked();
}

pub fn taskHistoryRecoveryAvailable(self: *const Runtime) bool {
    if (self.task_persistence.restore_incompatible) return false;
    if (!self.task_persistence.enabled) return false;
    if (self.task_runtime.approvalHistoryWorkerActive()) return false;
    return switch (self.task_persistence_health) {
        .read_failed, .corrupt, .write_failed, .outcome_unknown => true,
        .unavailable, .ready, .degraded => false,
    };
}

pub fn recoverTaskHistory(
    self: *Runtime,
    expected_revision: u64,
) PersistenceRecoveryOutcome {
    self.syncLifecycle();
    if (self.shutting_down) return .shutting_down;
    if (expected_revision != self.revision) return .stale_revision;
    // An approval candidate owns the indeterminate history transaction.
    // Resolve it on the bounded executor; never quarantine or rewrite it.
    const resolved_pending = self.ordinary_history_unknown != null;
    if (!self.resolveOrdinaryHistoryCommit()) return .outcome_unknown;
    defer if (resolved_pending and !self.approvalHistoryBlocked()) {
        _ = self.change_notifier.notify();
    };
    if (self.approval_history_unknown != null) {
        self.queueApprovalProjection(true) catch return .unavailable;
        self.bumpRevision();
        return .outcome_unknown;
    }
    if (self.approval_history_dirty and !self.approvalHistoryBlocked() and self.task_persistence_health == .write_failed) {
        self.queueApprovalProjection(false) catch return .unavailable;
        self.bumpRevision();
        return .outcome_unknown;
    }
    if (self.approvalHistoryBlocked()) {
        self.task_runtime.queueTaskHistoryReadback(self.task_persistence, self.approvalExecutor(), self.approvalNotifier()) catch return .unavailable;
        self.bumpRevision();
        return .outcome_unknown;
    }
    if (!self.taskHistoryRecoveryAvailable()) return switch (self.task_persistence_health) {
        .ready, .degraded => .not_required,
        else => .unavailable,
    };
    var scratch = self.buildTaskStateWire() catch return .failed;
    defer scratch.deinit();
    if (self.containsKnownHistoryCredential(scratch.state, scratch.preserved)) return .failed;
    var candidate: task_persistence.Candidate = .{ .value = scratch.state, .preserved = scratch.preserved };
    return switch (if (resolved_pending) self.task_persistence.commitConfirmed(&candidate) else self.task_persistence.recover(&candidate)) {
        .committed => recovered: {
            self.setTaskPersistenceHealth(.ready, .unknown);
            self.approval_history_dirty = false;
            self.bumpRevision();
            break :recovered .recovered;
        },
        .failed => .failed,
        .outcome_unknown => unknown: {
            self.ordinary_history_unknown = candidate.token;
            self.setTaskPersistenceHealth(.outcome_unknown, .unknown);
            self.bumpRevision();
            break :unknown .outcome_unknown;
        },
    };
}

pub fn commitDrainedEventHistory(self: *Runtime) void {
    if (!self.event_history_pending) return;
    self.event_history_pending = false;
    self.commitTaskStateNoFail();
}

pub fn queueTaskRuntimeBinding(context: *anyopaque, task_id: u64) !?task_runtime.DurableCommit {
    const self: *Runtime = @ptrCast(@alignCast(context));
    if (self.task_persistence_health == .unavailable and !self.task_persistence.enabled and !self.task_persistence.restore_failed)
        return .committed;
    if (!self.task_persistence_health.operational()) return .failed;
    if (self.approvalHistoryBlocked()) return error.TaskBusy;
    if (!self.task_runtime.approvalJobCapacityAvailable()) return error.QueueFull;
    var input: task_runtime.HistoryInput = .{ .candidate = try self.captureTaskHistoryCandidate(null) };
    errdefer input.deinit();
    try self.task_runtime.queueRecoveryHistory(task_id, input, self.task_persistence, self.approvalExecutor(), self.approvalNotifier());
    return null;
}

pub fn commitTaskStateIfConfigured(self: *Runtime, purpose: HistoryWritePurpose) Error!void {
    if (self.task_persistence_health == .unavailable and
        !self.task_persistence.enabled and
        !self.task_persistence.restore_failed)
        return;
    return self.commitTaskStateWithCheckpoint(null, purpose);
}

pub fn commitTaskStateBestEffort(self: *Runtime) Error!void {
    self.commitTaskStateIfConfigured(.projection) catch |err| return switch (err) {
        error.TaskBusy => {},
        error.TaskPersistenceOutcomeUnknown,
        error.TaskPersistenceUnavailable,
        error.TaskPersistenceFailed,
        => {},
        else => err,
    };
}

pub fn commitTaskStateNoFail(self: *Runtime) void {
    self.commitTaskStateIfConfigured(.projection) catch |err| switch (err) {
        error.TaskBusy => {},
        error.TaskPersistenceOutcomeUnknown,
        error.TaskPersistenceUnavailable,
        error.TaskPersistenceFailed,
        => {},
        else => {
            if (self.task_persistence_health.operational()) {
                self.setTaskPersistenceHealth(.write_failed, .unknown);
                self.bumpRevision();
            }
        },
    };
}

pub fn setTaskPersistenceHealth(self: *Runtime, health: TaskPersistenceHealth, origin: ?product_log.Origin) void {
    const previous = self.task_persistence_health;
    if (previous == health) return;
    self.task_persistence_health = health;
    if (origin) |cause| product_log.storageHealthChanged(self.log_sink, .history, previous, health, cause);
}

pub fn markTaskPersistenceWriteFailed(self: *Runtime, origin: ?product_log.Origin) void {
    if (self.task_persistence_health == .write_failed) return;
    self.setTaskPersistenceHealth(.write_failed, origin);
    self.bumpRevision();
}

pub fn commitTaskState(self: *Runtime) Error!void {
    return self.commitTaskStateWithCheckpoint(null, .projection);
}

pub fn commitTaskStateWithCheckpoint(
    self: *Runtime,
    checkpoint_override: ?CheckpointPersistenceOverride,
    purpose: HistoryWritePurpose,
) Error!void {
    return self.commitTaskHistory(checkpoint_override, purpose, null);
}

/// A whole-history commit holds the main thread. One that takes longer
/// than a frame is recorded, at most once an hour; the others in between
/// are counted, so the log shows when real histories reach that size.
pub fn noteHistoryCommitDuration(self: *Runtime, started_ms: ?u64, rows: usize) void {
    const sink = self.log_sink orelse return;
    const now_ms = self.run_clock.now() orelse return;
    const duration_ms = now_ms -| (started_ms orelse return);
    if (duration_ms <= SlowHistoryCommits.threshold_ms) return;
    const slow = &self.slow_history_commits;
    if (slow.next_record_ms) |next| if (now_ms < next) {
        slow.suppressed +|= 1;
        return;
    };
    sink.record(.info, .@"task.history_commit_slow", .{
        .duration_ms = duration_ms,
        .history_rows = rows,
        .history_bytes = self.projection_bytes,
        .suppressed = slow.suppressed,
    });
    slow.* = .{ .next_record_ms = now_ms +| SlowHistoryCommits.interval_ms };
}

pub fn recordHistoryInvariantRejected(self: *Runtime, failure: task_persistence.ValidationFailure) void {
    if (self.log_sink) |sink| sink.record(.@"error", .@"task.history_invariant_rejected", .{
        .scope = failure.scope,
        .code = failure.code,
        .origin = product_log.Origin.internal,
    });
}

pub fn commitTaskHistory(self: *Runtime, checkpoint_override: ?CheckpointPersistenceOverride, purpose: HistoryWritePurpose, transaction: ?*HandoffTransaction) Error!void {
    const started_ms = self.run_clock.now();
    if (purpose == .required and self.requiredHistoryBlocked()) return error.TaskBusy;
    const resolved_pending = self.ordinary_history_unknown != null;
    if (!self.resolveOrdinaryHistoryCommit()) return error.TaskPersistenceOutcomeUnknown;
    defer if (resolved_pending and !self.shutting_down and !self.approvalHistoryBlocked()) {
        _ = self.change_notifier.notify();
    };
    // During an approval transaction, ordinary lifecycle facts join the
    // existing bounded history writer. Even a gap between its jobs must
    // not turn cancel/terminal reconciliation into synchronous disk I/O.
    if (purpose == .projection and (self.task_runtime.approvalChangePending() or self.approvalHistoryBlocked())) {
        self.approval_history_dirty = true;
        return error.TaskBusy;
    }
    // Retry failed memory scrubs using the Store's retained credential
    // lease, even if its execution owner has already retired.
    self.syncHistoryCredentials(null, null);
    if (!self.task_persistence_health.allowsWrite(.after_readback)) return error.TaskPersistenceUnavailable;
    var scratch = self.buildTaskStateWireWithCheckpoint(checkpoint_override) catch |err| {
        self.markTaskPersistenceWriteFailed(if (err == error.OutOfMemory) .internal else .unknown);
        return err;
    };
    defer scratch.deinit();
    if (transaction) |tx| tx.plan.project(scratch.state.tasks);
    const persistence_limits = self.taskPersistenceLimits();
    if (task_persistence.validateCandidate(&scratch.state, persistence_limits)) |failure| {
        self.recordHistoryInvariantRejected(failure);
        self.markTaskPersistenceWriteFailed(.internal);
        return error.TaskStoreEncodeFailed;
    }
    // The store refuses a candidate holding a known credential. It holds
    // every credential synchronized above, and retired ones besides.
    var candidate: task_persistence.Candidate = .{ .value = scratch.state, .preserved = scratch.preserved };
    if (transaction) |tx| candidate.header_scope = .{ .task_ids = tx.plan.ids.items, .created_workspace = tx.workspace };
    const outcome = if (transaction != null) self.task_persistence.commitConfirmed(&candidate) else self.task_persistence.commit(&candidate);
    switch (outcome) {
        .committed => {
            self.approval_history_dirty = false;
            self.event_history_pending = false;
            if (self.task_persistence_health != .ready) {
                self.setTaskPersistenceHealth(.ready, .unknown);
                self.bumpRevision();
            }
            self.noteHistoryCommitDuration(started_ms, candidate.rows);
        },
        .failed => {
            if (candidate.failure) |failure| self.recordHistoryInvariantRejected(failure);
            self.markTaskPersistenceWriteFailed(if (candidate.failure != null) .internal else candidate.failure_origin);
            return error.TaskPersistenceFailed;
        },
        .outcome_unknown => {
            self.ordinary_history_unknown = candidate.token;
            self.setTaskPersistenceHealth(.outcome_unknown, .unknown);
            self.bumpRevision();
            return error.TaskPersistenceOutcomeUnknown;
        },
    }
}
