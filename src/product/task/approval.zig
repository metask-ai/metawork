//! Task's approval change (docs/plans/product-owner-architecture.md §5.1):
//! switching a Task's approval mode through its checkpoint exports, the
//! confirmed write of the new mode, a live Run's permission update and the
//! restore of the committed mode, and the approval lane those jobs share with
//! a restore's confirmed write, the history writer's background work and
//! checkpoint retirement. `approval_job.zig` stays the jobs.

const std = @import("std");
const log = @import("metawork_log_contract");
const task_state = @import("product_task_state");
const task_persistence = @import("product_task_persistence");
const task_policy = @import("product_task_policy");
const task_execution = @import("product_task_execution");
const checkpoint_store = @import("product_task_checkpoint_store");
const checkpoint_record = @import("product_task_checkpoint_record");
const recovery_runtime = @import("recovery_runtime.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const find = runtime.findTask;
const findConst = runtime.findTaskConst;
const approval_job = runtime.approval_job;
const DurableCommit = runtime.DurableCommit;
const ExecutorPort = runtime.ExecutorPort;
const OperationEffects = runtime.OperationEffects;
const ProjectionAuthority = runtime.ProjectionAuthority;
const ReviewState = runtime.ReviewState;
const CheckpointCoverageOverlay = runtime.CheckpointCoverageOverlay;
const beginCheckpointCoverageOverlay = runtime.beginCheckpointCoverageOverlay;
const rollbackCheckpointCoverageOverlay = runtime.rollbackCheckpointCoverageOverlay;
const checkpointIdentityEqual = runtime.checkpointIdentityEqual;
const agentSessionPermission = runtime.agentSessionPermission;
const runtimeAdmission = runtime.runtimeAdmission;
const sessionState = runtime.sessionState;
const closeStarted = runtime.closeStarted;
const poisonAttachment = runtime.poisonAttachment;
const notePendingApprovalGroupChange = runtime.notePendingApprovalGroupChange;

pub const ApprovalJobRecipient = union(enum) {
    approval: u64,
    recovery: struct { task_id: u64, attempt_id: u64 },
    history_projection,
    checkpoint_retirement,

    pub fn taskId(self: ApprovalJobRecipient) ?u64 {
        return switch (self) {
            .approval => |id| id,
            .recovery => |identity| identity.task_id,
            .history_projection, .checkpoint_retirement => null,
        };
    }
};

pub const ApprovalError = error{
    UnknownTask,
    BindingEpochMismatch,
    ApprovalRevisionMismatch,
    ApprovalRevisionExhausted,
    ReviewGenerationExhausted,
    TaskBusy,
    TaskClosing,
    UnsupportedPermissionProfile,
    ApprovalUnavailable,
};

/// Projection and commands share the same per-target admission decision.
pub fn approvalChangeRevision(
    self: *const Runtime,
    task: *const task_state.Task,
    expected_binding_epoch: u64,
    expected_revision: u64,
    target: task_state.ApprovalMode,
    authority: ProjectionAuthority,
) ApprovalError!u64 {
    if (expected_binding_epoch == 0 or expected_binding_epoch != task.durable.binding_epoch)
        return error.BindingEpochMismatch;
    if (expected_revision == 0 or expected_revision != task.durable.approval_revision)
        return error.ApprovalRevisionMismatch;
    if (task.approval_change != null) return error.TaskBusy;
    if (task.durable.permission_interaction != .interactive) return error.UnsupportedPermissionProfile;
    if (task_policy.taskLifecycle(task) != .open or task.durable.archived or task.deletion != .idle)
        return error.TaskClosing;
    const current = task_state.ApprovalMode.fromFacts(task.durable.permission_profile, task.durable.permission_review_delegated);
    if (current == target) return task.durable.approval_revision;
    if (task.verifying_run_id) |id| {
        const run = task_state.findRun(task.durable.runs, id) orelse return error.TaskBusy;
        if (task_state.terminalPayload(run) != null or run.agent_handoff.load(.acquire) != .running) return error.TaskBusy;
    }
    if (self.permission_reviews_closed or task.runtime.active_operation == .compact or task.runtime.active_operation == .restore)
        return error.TaskBusy;
    if (authority.shutting_down or !authority.task_persistence_ready or
        !authority.workspace_identity_exact or !authority.automatic_owner_exact or !authority.authority_stable)
        return error.ApprovalUnavailable;
    if (!task.runtime.hasAttachedSession() and
        (authority.execution_admission != .available or runtimeAdmission(authority) != .available))
        return error.ApprovalUnavailable;
    if ((current.profile() != target.profile() or !task.runtime.hasAttachedSession()) and !authority.checkpoint_store_ready)
        return error.ApprovalUnavailable;
    if (target == .auto_review and (task.runtime.permission_review.exhausted or
        task.runtime.permission_review.generation == std.math.maxInt(u64)))
        return error.ReviewGenerationExhausted;
    return std.math.add(u64, task.durable.approval_revision, 1) catch return error.ApprovalRevisionExhausted;
}

pub fn availableApprovalModes(self: *const Runtime, task: *const task_state.Task, authority: ProjectionAuthority, buffer: *[3]task_state.ApprovalMode) []const task_state.ApprovalMode {
    if (authority.shutting_down) return &.{};
    var count: usize = 0;
    for (std.enums.values(task_state.ApprovalMode)) |mode| {
        _ = approvalChangeRevision(self, task, task.durable.binding_epoch, task.durable.approval_revision, mode, authority) catch continue;
        buffer[count] = mode;
        count += 1;
    }
    return buffer[0..count];
}

pub fn beginApprovalChange(
    self: *Runtime,
    task_id: u64,
    expected_binding_epoch: u64,
    expected_revision: u64,
    target: task_state.ApprovalMode,
    authority: ProjectionAuthority,
) ApprovalError!u64 {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (task.read_only_history != null) return error.TaskClosing;
    const revision = try approvalChangeRevision(self, task, expected_binding_epoch, expected_revision, target, authority);
    if (revision == task.durable.approval_revision) return revision;
    const previous_approval_order = task.pendingApprovalOrder(task.runtime.active_run_id);
    defer notePendingApprovalGroupChange(task, previous_approval_order);
    self.applyMutationImpact(task_id, .{ .approval_mode = .{
        .profile_changes = task.durable.permission_profile != target.profile(),
    } });
    const review = &task.runtime.permission_review;
    review.consecutive_denials = 0;
    // What the review of the waiting request had come to. One under way
    // is superseded by the switch, with the time it ran; one already
    // handed to a person keeps its audit; none stays none.
    const pending = task.runtime.pending_ui_request_id;
    const kept: ?ReviewState.Audit = switch (review.phaseForRequest(task.runtime.active_run_id, pending)) {
        .reviewing => .{ .outcome = .superseded, .duration_ms = self.log_clock.elapsed(review.observation.started_ms) },
        .needs_user => review.audit,
        .idle => null,
    };
    review.invalidate();
    if (target != .auto_review and pending != 0) {
        review.phase = .needs_user;
        review.settled_request_id = pending;
        review.audit = kept;
    }
    task.approval_result = null;
    task.approval_change = .{ .revision = revision, .target = target };
    return revision;
}

pub fn approvalJobSlot(self: *const Runtime) error{QueueFull}!usize {
    for (self.approval_jobs, 0..) |entry, index| if (entry == null) return index;
    return error.QueueFull;
}

pub fn approvalJobCapacityAvailable(self: *const Runtime) bool {
    return if (approvalJobSlot(self)) |_| true else |_| false;
}

pub fn approvalJobFor(self: *const Runtime, task_id: u64) bool {
    for (self.approval_jobs) |entry| if (entry) |slot| if (slot.recipient.taskId() == task_id) return true;
    return false;
}

pub fn approvalHistoryWorkerActive(self: *const Runtime) bool {
    for (self.approval_jobs) |entry| if (entry) |slot| if (slot.job.work == .history) return true;
    return false;
}

pub fn approvalHistoryBlocked(self: *const Runtime) bool {
    if (approvalHistoryWorkerActive(self)) return true;
    for (self.tasks) |entry| if (entry) |task| {
        if (task.approval_change) |change| if (change.phase == .outcome_unknown) return true;
        if (task.runtime.restore_job) |job| if (job.binding_commit != .not_started) return true;
    };
    return false;
}

pub fn approvalChangePending(self: *const Runtime) bool {
    for (self.tasks) |entry| if (entry) |task| {
        if (task.approval_change != null) return true;
    };
    return false;
}

pub fn approvalCoreIdle(self: *const Runtime, task_id: u64) bool {
    const task = findConst(self, task_id) orelse return false;
    return task.runtime.active_operation == .none and
        !task.runtime.worker_leases.hasLive() and !task_state.hasUnfinalizedTerminalEvents(task);
}

pub fn queueApprovalCheckpoint(self: *Runtime, task_id: u64, mutate: bool, resources: task_execution.CheckpointResources, executor: ExecutorPort, notifier: task_execution.Notifier) !void {
    const task = find(self, task_id) orelse return error.UnknownTask;
    const change = task.approval_change orelse return error.TaskBusy;
    if (approvalJobFor(self, task_id) or task.runtime.active_operation != .none or
        task.runtime.worker_leases.hasLive() or task_state.hasUnfinalizedTerminalEvents(task)) return error.TaskBusy;
    const store = resources.store orelse return error.ApprovalUnavailable;
    const slot = try approvalJobSlot(self);
    var access = try task.runtime.acquireAccess();
    var access_live = true;
    errdefer if (access_live) access.deinit();
    const model = try self.allocator.dupe(u8, task.durable.execution_model);
    errdefer self.allocator.free(model);
    var lease = try task.runtime.worker_leases.acquire();
    var lease_live = true;
    errdefer if (lease_live) lease.deinit();
    const job = try self.allocator.create(approval_job.Job);
    errdefer self.allocator.destroy(job);
    job.* = .{
        .allocator = self.allocator,
        .lease = lease.take(),
        .notifier = .{ .context = notifier.context, .notify_fn = notifier.notify_fn },
        .work = .{ .checkpoint = .{
            .access = access.take(),
            .model = model,
            .store = store,
            .store_health = resources.store_health,
            .limits = resources.limits,
            .task_id = task_id,
            .binding_epoch = task.durable.binding_epoch,
            .approval_revision = if (mutate) change.revision else task.durable.approval_revision,
            .last_run_id = task_policy.lastConversationRunId(task) orelse 0,
            .last_compact_id = task_policy.lastConversationCompactId(task),
            .expected_mode = agentSessionPermission(task.durable.permission_profile).mode,
            .target_mode = agentSessionPermission(change.target.profile()).mode,
            .mutate = mutate,
        } },
    };
    // The job owns resources even if executor admission rejects it.
    access_live = false;
    lease_live = false;
    executor.enqueue(job, job, approval_job.Job.execute, approval_job.Job.cancelQueued) catch |err| {
        job.work.checkpoint.access.deinit();
        job.lease.deinit();
        return err;
    };
    self.approval_jobs[slot] = .{ .recipient = .{ .approval = task_id }, .job = job };
    task.approval_change.?.phase = if (mutate) .mutation_export else .baseline_export;
}

pub fn queueApprovalHistory(self: *Runtime, task_id: u64, candidate: task_persistence.OwnedCandidate, capability: task_persistence.Capability, executor: ExecutorPort, notifier: task_execution.Notifier) !void {
    if (approvalHistoryBlocked(self)) return error.TaskBusy;
    return queueApprovalHistoryWork(self, .{ .approval = task_id }, .{ .candidate = candidate }, capability, executor, notifier);
}

pub fn queueApprovalResolution(self: *Runtime, task_id: u64, capability: task_persistence.Capability, executor: ExecutorPort, notifier: task_execution.Notifier) !void {
    if (approvalHistoryWorkerActive(self)) return error.TaskBusy;
    const task = find(self, task_id) orelse return error.UnknownTask;
    const change = task.approval_change orelse return error.TaskBusy;
    if (change.phase != .outcome_unknown) return error.TaskBusy;
    const history = change.unknown_history orelse return error.ApprovalUnavailable;
    try queueApprovalHistoryWork(self, .{ .approval = task_id }, .{ .resolution = history.token }, capability, executor, notifier);
}

/// A post-commit projection uses the same bounded writer and outlives the
/// completed Task intent, like retirement of its superseded checkpoint.
pub fn queueApprovalProjection(self: *Runtime, input: approval_job.HistoryInput, capability: task_persistence.Capability, executor: ExecutorPort, notifier: task_execution.Notifier) !void {
    if (approvalHistoryWorkerActive(self)) return error.TaskBusy;
    return queueApprovalHistoryWork(self, .history_projection, input, capability, executor, notifier);
}

pub fn queueApprovalHistoryWork(self: *Runtime, recipient: ApprovalJobRecipient, input: approval_job.HistoryInput, capability: task_persistence.Capability, executor: ExecutorPort, notifier: task_execution.Notifier) !void {
    const leases = if (recipient.taskId()) |task_id| leases: {
        const task = find(self, task_id) orelse return error.UnknownTask;
        // Work that reaches the Session is refused once its close starts.
        // This job only writes history, so the same rule is stated here.
        if (recipient == .approval and closeStarted(task)) return error.TaskBusy;
        break :leases &task.runtime.worker_leases;
    } else &self.approval_cleanup_leases;
    const slot = try approvalJobSlot(self);
    var lease = try leases.acquire();
    var lease_live = true;
    errdefer if (lease_live) lease.deinit();
    const job = try self.allocator.create(approval_job.Job);
    errdefer self.allocator.destroy(job);
    job.* = .{
        .allocator = self.allocator,
        .lease = lease.take(),
        .notifier = .{ .context = notifier.context, .notify_fn = notifier.notify_fn },
        .work = .{ .history = .{ .input = input, .capability = capability } },
    };
    lease_live = false;
    executor.enqueue(job, job, approval_job.Job.execute, approval_job.Job.cancelQueued) catch |err| {
        job.lease.deinit();
        return err;
    };
    self.approval_jobs[slot] = .{ .recipient = recipient, .job = job };
}

pub fn queueApprovalRetirement(self: *Runtime, store: *checkpoint_store.FileStore, identity: checkpoint_store.Identity, executor: ExecutorPort, notifier: task_execution.Notifier) !void {
    const slot = try approvalJobSlot(self);
    var lease = try self.approval_cleanup_leases.acquire();
    var lease_live = true;
    errdefer if (lease_live) lease.deinit();
    const job = try self.allocator.create(approval_job.Job);
    errdefer self.allocator.destroy(job);
    job.* = .{
        .allocator = self.allocator,
        .lease = lease.take(),
        .notifier = .{ .context = notifier.context, .notify_fn = notifier.notify_fn },
        .work = .{ .retire = .{ .store = store, .identity = identity } },
    };
    lease_live = false;
    executor.enqueue(job, job, approval_job.Job.execute, approval_job.Job.cancelQueued) catch |err| {
        job.lease.deinit();
        return err;
    };
    self.approval_jobs[slot] = .{ .recipient = .checkpoint_retirement, .job = job };
}

pub fn retireCheckpoint(self: *Runtime, store: *checkpoint_store.FileStore, identity: checkpoint_store.Identity, executor: ExecutorPort, notifier: task_execution.Notifier) void {
    queueApprovalRetirement(self, store, identity, executor, notifier) catch |err| {
        if (err != error.QueueFull) return;
        const task = find(self, identity.task_id) orelse unreachable;
        for (task.pending_checkpoint_retirements) |entry| {
            if (entry) |pending| if (checkpointIdentityEqual(pending, identity)) return;
        }
        for (&task.pending_checkpoint_retirements) |*entry| {
            if (entry.* != null) continue;
            entry.* = identity;
            return;
        }
        unreachable; // No new transition for this Task can accumulate another batch.
    };
}

pub fn flushCheckpointRetirements(self: *Runtime, store: *checkpoint_store.FileStore, executor: ExecutorPort, notifier: task_execution.Notifier) void {
    for (self.tasks) |entry| {
        const task = entry orelse continue;
        for (&task.pending_checkpoint_retirements) |*pending| {
            const identity = pending.* orelse continue;
            queueApprovalRetirement(self, store, identity, executor, notifier) catch return;
            pending.* = null;
        }
    }
}

pub fn checkpointRetirementWaiting(task: *const task_state.Task) bool {
    for (task.pending_checkpoint_retirements) |entry| if (entry != null) return true;
    return false;
}

pub const PreparedApprovalCommit = struct {
    task: *task_state.Task,
    previous_profile: task_state.PermissionProfile,
    previous_delegated: bool,
    previous_revision: u64,
    previous_profile_run_id: u64,
    coverage: ?CheckpointCoverageOverlay,
    checkpoint: ?*const checkpoint_record.Record,

    pub fn rollback(self: PreparedApprovalCommit) void {
        self.task.durable.permission_profile = self.previous_profile;
        self.task.durable.permission_review_delegated = self.previous_delegated;
        self.task.durable.approval_revision = self.previous_revision;
        self.task.durable.last_live_profile_run_id = self.previous_profile_run_id;
        if (self.coverage) |overlay| rollbackCheckpointCoverageOverlay(self.task, overlay);
    }
};

pub fn prepareApprovalCommit(self: *Runtime, task_id: u64) !PreparedApprovalCommit {
    const task = find(self, task_id) orelse return error.UnknownTask;
    const change = task.approval_change orelse return error.TaskBusy;
    var prepared = PreparedApprovalCommit{
        .task = task,
        .previous_profile = task.durable.permission_profile,
        .previous_delegated = task.durable.permission_review_delegated,
        .previous_revision = task.durable.approval_revision,
        .previous_profile_run_id = task.durable.last_live_profile_run_id,
        .coverage = null,
        .checkpoint = null,
    };
    if (change.phase == .mode_commit) {
        if (change.live_run_id) |id| task.durable.last_live_profile_run_id = id;
        task.durable.permission_profile = change.target.profile();
        task.durable.permission_review_delegated = change.target == .auto_review;
        task.durable.approval_revision = change.revision;
    }
    errdefer prepared.rollback();
    if (task.approval_change.?.candidate) |*record| {
        const candidate = task_state.CheckpointCandidate{ .record = record.*, .metrics = .{ .chunk_count = 0, .export_duration_ns = 0 } };
        prepared.coverage = beginCheckpointCoverageOverlay(task, &candidate) orelse return error.ApprovalUnavailable;
        prepared.checkpoint = record;
    }
    return prepared;
}

pub fn recordApprovalCheckpoint(self: *Runtime, task_id: u64, record: checkpoint_record.Record) void {
    const task = find(self, task_id) orelse unreachable;
    const change = &task.approval_change.?;
    std.debug.assert(change.candidate == null);
    change.candidate = record;
    change.phase = switch (change.phase) {
        .baseline_export => .baseline_commit,
        .mutation_export => .mode_commit,
        else => unreachable,
    };
}

pub fn failApprovalChange(self: *Runtime, task_id: u64, reason: task_state.ApprovalFailureReason, restore_required: bool) void {
    const task = find(self, task_id) orelse return;
    const change = &(task.approval_change orelse return);
    const revision = change.revision;
    task.approval_change.?.unknown_history = null;
    if (task.approval_change.?.candidate) |*record| record.deinit(self.allocator);
    task.approval_change.?.candidate = null;
    if (restore_required) {
        // Recovery restores the committed mode. This Run's observation
        // now belongs to an uncommitted (or undelivered) later selection.
        if (change.live_run_id != null) task.verifying_run_id = null;
        task.approval_change.?.failure = reason;
        task.approval_change.?.phase = .recovering;
    } else {
        task.approval_result = .{ .revision = revision, .outcome = .failed, .reason = reason };
        task.approval_change = null;
    }
}

/// A failed close cannot make a mutated, uncommitted Session reusable.
/// Keep the existing explicit close-retry path and end this approval intent.
pub fn failApprovalRecovery(self: *Runtime, task_id: u64) void {
    const task = find(self, task_id) orelse return;
    if (task.runtime.attached()) |attached| attached.health = .session_poisoned;
    task.runtime.close_failed = true;
    failApprovalChange(self, task_id, .recovery_failed, false);
}

pub fn advanceApprovalAttachment(self: *Runtime, task_id: u64) union(enum) { wait, changed, detached, detach, checkpoint: bool } {
    const task = find(self, task_id) orelse return .wait;
    const change = if (task.approval_change) |*value| value else return .wait;
    std.debug.assert(change.phase == .waiting or change.phase == .recovering);
    if (task.runtime.close_failed and task.runtime.close_thread == null and
        (change.phase == .recovering or change.recovery_attempt_id != null))
    {
        failApprovalRecovery(self, task_id);
        return .changed;
    }
    if (!task.runtime.hasAttachedSession()) return .detached;
    if (change.phase == .recovering) {
        if (!approvalCoreIdle(self, task_id)) return .wait;
        if (change.recovery_attempt_id != null and task.runtime.active_operation == .none) {
            std.debug.assert(change.candidate == null);
            failApprovalChange(self, task_id, change.failure orelse .mode_update_failed, false);
            return .changed;
        }
        return .detach;
    }
    const impact = task_policy.mutationImpact(task_policy.approvalMutation(task).?);
    if (impact.execution_config == .unchanged) {
        change.phase = .mode_commit;
        return .changed;
    }
    if (task.runtime.active_operation == .run) {
        const run = task_state.findRun(task.durable.runs, task.runtime.active_operation.run) orelse return .wait;
        if (run.agent_handoff.load(.acquire) != .running or task.runtime.cancel_requested) return .wait;
        var lease = run.execution.?.run_control.tryAcquireLease() orelse return .wait;
        defer lease.deinit();
        const target = agentSessionPermission(change.target.profile()).mode;
        switch (lease.updatePermissionMode(target)) {
            .accepted => |pending_id| {
                if (pending_id) |id| run.prior_policy_request_id = id;
                if (task.durable.permission_profile == .approval_required)
                    run.previous_review_delegated = task.durable.permission_review_delegated;
                change.live_run_id = run.id;
                change.phase = .mode_commit;
            },
            .busy => return .wait,
            .rejected => failApprovalChange(self, task_id, .mode_update_failed, false),
            .unavailable => {
                change.phase = .outcome_unknown;
                change.live_run_id = run.id;
            },
        }
        return .changed;
    }
    if (!approvalCoreIdle(self, task_id)) return .wait;
    if (task.verifying_run_id != null) {
        // Run return won the race with a second live command. Resolve the
        // previous accepted selection before admitting an idle mutation.
        failApprovalChange(self, task_id, .busy, false);
        return .changed;
    }
    return .{ .checkpoint = change.baseline_confirmed };
}

pub const ApprovalRecoveryOutcome = union(enum) {
    started,
    waiting: task_state.ApprovalRecoveryWait,
    failed,
};

pub const ApprovalRecoveryEffects = struct {
    context: *anyopaque,
    start_fn: *const fn (*anyopaque, u64, u64, u64) ApprovalRecoveryOutcome,
    mcp_apply_pending_fn: *const fn (*anyopaque) bool,
};

pub fn advanceDetachedApprovalRecovery(self: *Runtime, task_id: u64, effects: ApprovalRecoveryEffects) bool {
    const task = find(self, task_id) orelse return false;
    const change = if (task.approval_change) |*value| value else return false;
    if (change.phase != .waiting and change.phase != .recovering) return false;
    std.debug.assert(change.candidate == null);
    if (task.runtime.active_operation != .none or task.runtime.hasAttachedSession() or
        task.runtime.hasClosingSession() or task.runtime.close_thread != null) return false;
    if (change.recovery_attempt_id != null or task.durable.archived or task.deletion != .idle or
        task.runtime.close_requested)
    {
        failApprovalChange(self, task_id, .recovery_failed, false);
        return true;
    }
    if (change.recovery_wait) |wait| {
        if (wait.binding_epoch != task.durable.binding_epoch) {
            failApprovalChange(self, task_id, .recovery_failed, false);
            return true;
        }
        switch (wait.reason) {
            .session_close => |blocking_id| if (findConst(self, blocking_id)) |blocking| switch (sessionState(blocking)) {
                .closing => return false,
                .close_failed => {
                    failApprovalChange(self, task_id, .recovery_failed, false);
                    return true;
                },
                .none, .live => {},
            },
            .mcp_apply => if (effects.mcp_apply_pending_fn(effects.context)) return false,
        }
    }
    change.recovery_wait = null;
    switch (effects.start_fn(effects.context, task_id, task.durable.binding_epoch, change.revision)) {
        .started => {},
        .waiting => |wait| change.recovery_wait = .{ .binding_epoch = task.durable.binding_epoch, .reason = wait },
        .failed => failApprovalChange(self, task_id, .recovery_failed, false),
    }
    return true;
}

pub fn markApprovalUnknown(self: *Runtime, task_id: u64, token: ?task_persistence.CommitToken) void {
    const task = find(self, task_id) orelse unreachable;
    const change = &task.approval_change.?;
    if (token) |candidate| {
        std.debug.assert(change.unknown_history == null);
        change.unknown_history = .{ .token = candidate, .mode_commit = change.phase == .mode_commit };
    }
    change.phase = .outcome_unknown;
    change.failure = .outcome_unknown;
}

pub fn resumeApprovalConfirmation(self: *Runtime, task_id: u64) !void {
    const task = find(self, task_id) orelse return error.UnknownTask;
    const change = &(task.approval_change orelse return error.TaskBusy);
    if (change.phase != .outcome_unknown) return;
    const history = change.unknown_history orelse return error.ApprovalUnavailable;
    task.approval_change.?.phase = if (history.mode_commit) .mode_commit else .baseline_commit;
}

pub fn acceptApprovalCommit(self: *Runtime, task_id: u64) !?checkpoint_store.Identity {
    const task = find(self, task_id) orelse return error.UnknownTask;
    const prepared = try prepareApprovalCommit(self, task_id);
    // The same candidate was durably confirmed; retain this overlay.
    var old_identity: ?checkpoint_store.Identity = null;
    if (task.approval_change.?.candidate) |record| {
        if (task.durable.checkpoint) |*old| {
            if (!std.meta.eql(old.blob, record.blob)) old_identity = old.blob;
            old.deinit(self.allocator);
        }
        task.durable.checkpoint = record;
        task.approval_change.?.candidate = null;
        task.durable.checkpoint_anchor = .available;
        task.durable.checkpoint_attempt = .none;
    }
    _ = prepared;
    task.approval_change.?.unknown_history = null;
    if (task.approval_change.?.phase == .baseline_commit) {
        task.approval_change.?.baseline_confirmed = true;
        task.approval_change.?.phase = .waiting;
    } else {
        if (task.approval_change.?.live_run_id) |id| task.verifying_run_id = id;
        const correction = task.approval_change.?.correcting_mode;
        task.approval_result = .{
            .revision = task.durable.approval_revision,
            .outcome = if (correction) .failed else if (task.verifying_run_id != null) .verifying else .completed,
            .reason = if (correction) .mode_update_failed else null,
        };
        task.approval_change = null;
    }
    return old_identity;
}

pub const ApprovalProjectionCompletion = struct {
    failure_origin: task_persistence.FailureOrigin = .unknown,
    readback: bool,
    commit: ?DurableCommit,
    token: ?task_persistence.CommitToken,
};

pub const ApprovalHistoryHealth = enum { ready, write_failed, outcome_unknown };

pub const ApprovalEffects = struct {
    context: *anyopaque,
    executor: ExecutorPort,
    notifier: task_execution.Notifier,
    persistence: task_persistence.Capability,
    recovery: ApprovalRecoveryEffects,
    shutting_down: bool,
    operation_fn: *const fn (*anyopaque) OperationEffects,
    history_blocked_fn: *const fn (*anyopaque) bool,
    capture_history_fn: *const fn (*anyopaque, ?task_persistence.CheckpointPersistenceOverride) anyerror!task_persistence.OwnedCandidate,
    projection_finished_fn: *const fn (*anyopaque, ApprovalProjectionCompletion) void,
    history_health_fn: *const fn (*anyopaque, ApprovalHistoryHealth, task_persistence.FailureOrigin) void,
    publish_fn: *const fn (*anyopaque) void,
    retire_fn: *const fn (*anyopaque, checkpoint_store.Identity) void,
};

pub fn rejectApprovalChange(self: *Runtime, effects: ApprovalEffects, task_id: u64, reason: task_state.ApprovalFailureReason, restore_required: bool) void {
    const task = find(self, task_id) orelse return;
    const change = task.approval_change orelse return;
    const rejected = if (change.candidate) |record| record.blob else null;
    const canonical = if (task.durable.checkpoint) |record| record.blob else null;
    failApprovalChange(self, task_id, reason, restore_required or change.live_run_id != null or change.correcting_mode);
    // Only a confirmed rejection allows retirement of a noncanonical candidate.
    if (rejected) |identity| {
        if (canonical) |old| if (std.meta.eql(old, identity)) return;
        effects.retire_fn(effects.context, identity);
    }
}

pub fn captureApprovalCandidate(self: *Runtime, effects: ApprovalEffects, task_id: u64) !task_persistence.OwnedCandidate {
    const prepared = try prepareApprovalCommit(self, task_id);
    defer prepared.rollback();
    return effects.capture_history_fn(effects.context, if (prepared.checkpoint) |record|
        .{ .task_id = task_id, .record = record, .anchor = .available }
    else
        null);
}

pub fn queueTaskHistoryReadback(self: *Runtime, capability: task_persistence.Capability, executor: ExecutorPort, notifier: task_execution.Notifier) !void {
    for (self.tasks) |entry| if (entry) |task| if (task.runtime.restore_job) |restore| {
        if (restore.binding_commit != .outcome_unknown) continue;
        const token = restore.unknown_history orelse return error.ApprovalUnavailable;
        return self.queueRecoveryHistory(task.durable.id, .{ .resolution = token }, capability, executor, notifier);
    };
    for (self.tasks) |entry| if (entry) |task| if (task.approval_change) |change| {
        if (change.phase == .outcome_unknown)
            return queueApprovalResolution(self, task.durable.id, capability, executor, notifier);
    };
    return error.ApprovalUnavailable;
}

pub fn takeShutdownRestoreWitness(self: *Runtime) ?task_persistence.CommitToken {
    var witness: ?task_persistence.CommitToken = null;
    for (self.tasks) |entry| if (entry) |task| if (task.runtime.restore_job) |restore| {
        if (restore.binding_commit != .outcome_unknown) continue;
        // Keep the canonical witness without reading back during shutdown.
        std.debug.assert(witness == null);
        witness = restore.unknown_history;
        restore.unknown_history = null;
        restore.binding_commit = .failed;
    };
    return witness;
}

pub fn reapApprovalJobs(self: *Runtime, effects: ApprovalEffects) bool {
    var changed = false;
    var history_confirmed = false;
    // Reap every completed worker before admitting another store write.
    for (&self.approval_jobs) |*entry| {
        const slot = entry.* orelse continue;
        if (!slot.job.completionReady()) continue;
        const task_id = switch (slot.recipient) {
            .checkpoint_retirement => {
                slot.job.deinit();
                entry.* = null;
                continue;
            },
            .history_projection => {
                effects.projection_finished_fn(effects.context, .{
                    .readback = slot.job.work.history.input == .resolution,
                    .commit = if (slot.job.outcome == .history) slot.job.outcome.history else null,
                    .token = slot.job.historyToken(),
                    .failure_origin = slot.job.historyFailureOrigin(),
                });
                changed = true;
                slot.job.deinit();
                entry.* = null;
                continue;
            },
            .recovery => |identity| {
                switch (self.finishRecoveryHistory(identity.task_id, identity.attempt_id, slot.job)) {
                    .unchanged => {},
                    .ready => effects.history_health_fn(effects.context, .ready, .unknown),
                    .write_failed => if (!effects.shutting_down or slot.job.outcome == .history)
                        effects.history_health_fn(effects.context, .write_failed, slot.job.historyFailureOrigin()),
                    .outcome_unknown => effects.history_health_fn(effects.context, .outcome_unknown, .unknown),
                }
                slot.job.deinit();
                entry.* = null;
                changed = true;
                continue;
            },
            .approval => |id| id,
        };
        const task = find(self, task_id) orelse unreachable;
        const change = task.approval_change.?;
        const mode_commit = if (change.phase == .outcome_unknown) if (change.unknown_history) |history| history.mode_commit else false else change.phase == .mode_commit;
        const phase = change.phase;
        const outcome = slot.job.outcome;
        const unknown_bytes = if (outcome == .history and outcome.history == .outcome_unknown and slot.job.work.history.input != .resolution)
            slot.job.historyToken()
        else
            null;
        const record = slot.job.takeCheckpoint();
        slot.job.deinit();
        entry.* = null;
        changed = true;
        switch (outcome) {
            .checkpoint => recordApprovalCheckpoint(self, task_id, record.?),
            .history => |result| switch (result) {
                .committed => {
                    resumeApprovalConfirmation(self, task_id) catch {
                        markApprovalUnknown(self, task_id, null);
                        continue;
                    };
                    const retired = acceptApprovalCommit(self, task_id) catch {
                        markApprovalUnknown(self, task_id, null);
                        continue;
                    };
                    history_confirmed = true;
                    // Canonical mode is installed and admission is reopened
                    // before a separate worker retires the superseded blob.
                    effects.publish_fn(effects.context);
                    if (retired) |identity| effects.retire_fn(effects.context, identity);
                },
                .failed => {
                    if (phase == .outcome_unknown) history_confirmed = true;
                    rejectApprovalChange(self, effects, task_id, .persistence_failed, mode_commit and task.approval_change.?.candidate != null);
                },
                .outcome_unknown => {
                    effects.history_health_fn(effects.context, .outcome_unknown, .unknown);
                    markApprovalUnknown(self, task_id, unknown_bytes);
                },
            },
            .failure => |failure| if (phase == .outcome_unknown)
                markApprovalUnknown(self, task_id, null)
            else
                rejectApprovalChange(self, effects, task_id, failure.reason, failure.restore_required or (phase == .mode_commit and task.approval_change.?.candidate != null)),
            .none, .retired => if (phase == .outcome_unknown)
                markApprovalUnknown(self, task_id, null)
            else
                rejectApprovalChange(self, effects, task_id, .dependency_contract, phase == .mutation_export),
        }
    }
    if (history_confirmed) effects.history_health_fn(effects.context, .ready, .unknown);
    return changed;
}

/// The Run worker publishes its observation before its terminal receipt
/// and checkpoint. Consume it only after the latest mode commit finishes.
pub fn finishPermissionVerification(task: *task_state.Task) bool {
    const run_id = task.verifying_run_id orelse return false;
    const run = task_state.findRun(task.durable.runs, run_id) orelse return false;
    if (task_state.terminalPayload(run) == null or task.approval_change != null or
        task.runtime.worker_leases.hasLive()) return false;
    task.verifying_run_id = null;
    const verification = run.permission_verification orelse .unavailable;
    switch (verification) {
        .matched => {
            if (task.approval_result == null or task.approval_result.?.outcome == .verifying)
                task.approval_result = .{ .revision = task.durable.approval_revision, .outcome = .completed };
        },
        .mismatch => |actual| {
            const target: task_state.ApprovalMode = switch (actual) {
                .accept_edits => task_state.ApprovalMode.fromFacts(.approval_required, run.previous_review_delegated),
                .full_access => .full_access,
                else => {
                    poisonAttachment(task);
                    task.approval_result = .{ .revision = task.durable.approval_revision, .outcome = .failed, .reason = .dependency_contract };
                    return true;
                },
            };
            // Persist the observed facts using the same confirmed history
            // writer. Advance the revision so an earlier menu cannot authorize
            // a command against the corrected mode.
            task.approval_change = .{ .revision = task.durable.approval_revision +| 1, .target = target, .phase = .mode_commit, .correcting_mode = true };
            task.approval_result = null;
        },
        .unavailable => task.approval_result = .{ .revision = task.durable.approval_revision, .outcome = .failed, .reason = .recovery_failed },
    }
    return true;
}

/// The most steps one call takes for one Task's change. A step that goes
/// on moves the change to a later phase and `recovering` never goes on
/// (see `advanceApprovalChange`), so the longest chain, `waiting` to
/// `mode_commit` to `recovering`, is three steps; one step per phase
/// leaves room without letting a broken step spin the main thread.
pub const approval_steps_limit = @typeInfo(@FieldType(task_state.ApprovalChange, "phase")).@"enum".fields.len;

pub fn advanceApprovalChanges(self: *Runtime, effects: ApprovalEffects) bool {
    var changed = false;
    for (self.tasks) |*entry| {
        const task = entry.* orelse continue;
        changed = finishPermissionVerification(task) or changed;
        // A step that leaves the change in a phase this call can act on
        // takes the next step now. Nothing in flight would wake Control
        // for it, so a later pass might not come.
        var steps: usize = 0;
        while (true) : (steps += 1) {
            if (steps == approval_steps_limit) {
                // Only a step that goes back can get here. Leave the
                // change to a later pass, as before steps went on, and
                // say so: the app no longer moves it on its own.
                recordApprovalStepsExhausted(self, task, steps);
                break;
            }
            switch (advanceApprovalChange(self, task, effects)) {
                .unchanged => break,
                .waits => {
                    changed = true;
                    break;
                },
                .continues => changed = true,
            }
        }
    }
    return changed;
}

pub fn recordApprovalStepsExhausted(self: *Runtime, task: *const task_state.Task, steps: usize) void {
    const sink = self.log_sink orelse return;
    const change = task.approval_change orelse return;
    sink.record(.@"error", .@"task.approval_steps_exhausted", .{
        .task_id = task.durable.id,
        .phase = change.phase,
        .steps = steps,
        .origin = log.Origin.internal,
    });
}

pub const ApprovalStep = enum {
    /// Nothing to do now: the change waits on a job, a close, a restore,
    /// the Core, the history writer, a person, or there is none.
    unchanged,
    /// Changed, and now waits on work that wakes Control when it is
    /// done, or ended.
    waits,
    /// Changed into a phase the next step can act on at once.
    continues,
};

/// One step of a Task's approval change. It goes on (`.continues`)
/// only forward: `outcome_unknown` to `recovering` once the Core is
/// idle; `waiting` to `mode_commit` or `outcome_unknown` through the
/// attachment; `waiting` (its checkpoint) or a commit phase to
/// `recovering` when queueing or capture failed and a restore is
/// required. From `recovering` it detaches, restores, waits or ends.
pub fn advanceApprovalChange(self: *Runtime, task: *task_state.Task, effects: ApprovalEffects) ApprovalStep {
    const change = task.approval_change orelse return .unchanged;
    // A lost execution RPC has no history token to read. The link
    // owner settles that Run before recovering the committed profile.
    if (change.phase == .outcome_unknown and change.unknown_history == null and change.live_run_id != null and approvalCoreIdle(self, task.durable.id)) {
        failApprovalChange(self, task.durable.id, .outcome_unknown, true);
        return approvalStepAfterChange(task);
    }
    if (approvalJobFor(self, task.durable.id) or checkpointRetirementWaiting(task)) return .unchanged;
    if (effects.shutting_down) return .unchanged;
    switch (change.phase) {
        .waiting, .recovering => switch (advanceApprovalAttachment(self, task.durable.id)) {
            .wait => return .unchanged,
            // A mode to commit or a recovery to take is the next step's.
            .changed => return approvalStepAfterChange(task),
            .detached => return if (advanceDetachedApprovalRecovery(self, task.durable.id, effects.recovery)) .waits else .unchanged,
            .detach => {
                _ = self.beginDetach(task.durable.id, effects.operation_fn(effects.context)) catch |err| switch (err) {
                    error.CloseInProgress => {},
                    else => failApprovalRecovery(self, task.durable.id),
                };
                return .waits;
            },
            .checkpoint => |baseline_confirmed| {
                const resources = effects.operation_fn(effects.context).worker.checkpoint;
                queueApprovalCheckpoint(self, task.durable.id, baseline_confirmed, resources, effects.executor, effects.notifier) catch |err| {
                    if (err == error.QueueFull) return .unchanged;
                    rejectApprovalChange(self, effects, task.durable.id, .checkpoint_failed, false);
                    return approvalStepAfterChange(task);
                };
                return .waits;
            },
        },
        .baseline_commit, .mode_commit => {
            if (effects.history_blocked_fn(effects.context) or !approvalJobCapacityAvailable(self) or
                closeStarted(task)) return .unchanged;
            var candidate = captureApprovalCandidate(self, effects, task.durable.id) catch {
                rejectApprovalChange(self, effects, task.durable.id, .persistence_failed, change.phase == .mode_commit and change.candidate != null);
                return approvalStepAfterChange(task);
            };
            queueApprovalHistory(self, task.durable.id, candidate, effects.persistence, effects.executor, effects.notifier) catch |err| {
                candidate.deinit();
                if (err == error.QueueFull) return .unchanged;
                rejectApprovalChange(self, effects, task.durable.id, .persistence_failed, change.phase == .mode_commit and change.candidate != null);
                return approvalStepAfterChange(task);
            };
            return .waits;
        },
        .baseline_export, .mutation_export, .outcome_unknown => return .unchanged,
    }
}

/// An ended change waits on nothing; one that goes on may be in a phase
/// the next step can act on, such as a mode to commit or a recovery.
pub fn approvalStepAfterChange(task: *const task_state.Task) ApprovalStep {
    return if (task.approval_change == null) .waits else .continues;
}
