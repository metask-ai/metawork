//! Task's approval change (docs/product-architecture.md §2.2):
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
const model_binding = @import("model_binding.zig");
const runtime = @import("runtime.zig");
const protocol = @import("protocol.zig");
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
const keepContext = runtime.keepContext;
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
    /// The readback of a prepared model intent's unknown confirmed write.
    model_intent,

    pub fn taskId(self: ApprovalJobRecipient) ?u64 {
        return switch (self) {
            .approval => |id| id,
            .recovery => |identity| identity.task_id,
            .history_projection, .checkpoint_retirement, .model_intent => null,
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
    if (model_binding.modelIntentUnknown(self) != null) return true;
    for (self.tasks) |entry| if (entry) |task| {
        if (task.approval_change) |change| if (change.phase == .outcome_unknown) return true;
        if (task.runtime.restore_job) |job| if (job.binding_commit != .not_started) return true;
    };
    return false;
}

/// Whether an adoption's outcome is unknown: its write is over, and only a
/// readback or a recovery ends what `approvalHistoryBlocked` reports for it.
pub fn approvalHistoryUnknown(self: *const Runtime) bool {
    if (model_binding.modelIntentUnknown(self) != null) return true;
    for (self.tasks) |entry| if (entry) |task| {
        if (task.approval_change) |change| if (change.phase == .outcome_unknown) return true;
        if (task.runtime.restore_job) |job| if (job.binding_commit == .outcome_unknown) return true;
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
    if (task.runtime.executionConst()) |execution| if (execution.modelRef()) |model|
        keepContext(self.allocator, task, &change.candidate.?, model);
    change.phase = switch (change.phase) {
        .baseline_export => .baseline_commit,
        .mutation_export => .mode_commit,
        else => unreachable,
    };
}

/// `cause` is the step and error behind `reason`, where one was met.
pub fn failApprovalChange(self: *Runtime, task_id: u64, reason: task_state.ApprovalFailureReason, restore_required: bool, cause: ?task_state.ApprovalFailureCause) void {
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
        task.approval_change.?.failure_cause = cause;
        task.approval_change.?.phase = .recovering;
    } else {
        recordApprovalChangeFailed(self, task_id, revision, reason, cause, change.failure);
        task.approval_result = .{ .revision = revision, .outcome = .failed, .reason = reason };
        task.approval_change = null;
    }
}

/// A failed close cannot make a mutated, uncommitted Session reusable.
/// Keep the existing explicit close-retry path and end this approval intent.
/// The person sees the change failed; the record names the step and error
/// where one was met, and the reason a recovery was for. A request the
/// state answered (cancelled, busy, a budget needed) is not a failure.
fn recordApprovalChangeFailed(self: *const Runtime, task_id: u64, revision: u64, reason: task_state.ApprovalFailureReason, cause: ?task_state.ApprovalFailureCause, first_reason: ?task_state.ApprovalFailureReason) void {
    switch (reason) {
        .cancelled, .busy, .budget_required => return,
        .mode_update_failed, .checkpoint_failed, .persistence_failed, .outcome_unknown, .recovery_failed, .dependency_contract => {},
    }
    const sink = self.log_sink orelse return;
    sink.record(.@"error", .@"task.approval_change_failed", .{
        .task_id = task_id,
        .revision = revision,
        .reason = reason,
        .first_reason = @as(?task_state.ApprovalFailureReason, if (first_reason) |first| if (first != reason) first else null else null),
        .stage = if (cause) |known| known.stage else null,
        .@"error" = @as(?anyerror, if (cause) |known| known.err else null),
        .origin = if (cause) |known| (if (known.err == error.OutOfMemory) log.Origin.internal else log.storageFailureOrigin(known.err)) else switch (reason) {
            // The Agent answered something its own contract rules out.
            .dependency_contract => log.Origin.internal,
            else => log.Origin.unknown,
        },
    });
}

pub fn failApprovalRecovery(self: *Runtime, task_id: u64, cause: ?task_state.ApprovalFailureCause) void {
    const task = find(self, task_id) orelse return;
    if (task.runtime.attached()) |attached| attached.health = .session_poisoned;
    task.runtime.close_failed = true;
    failApprovalChange(self, task_id, .recovery_failed, false, cause);
}

pub fn advanceApprovalAttachment(self: *Runtime, task_id: u64) union(enum) { wait, changed, detached, detach, checkpoint: bool } {
    const task = find(self, task_id) orelse return .wait;
    const change = if (task.approval_change) |*value| value else return .wait;
    std.debug.assert(change.phase == .waiting or change.phase == .recovering);
    if (task.runtime.close_failed and task.runtime.close_thread == null and
        (change.phase == .recovering or change.recovery_attempt_id != null))
    {
        failApprovalRecovery(self, task_id, null);
        return .changed;
    }
    if (!task.runtime.hasAttachedSession()) return .detached;
    // A shared conversation being opened or let go takes no change yet: also
    // not between its Session being there and the conversation knowing of it.
    if (task.durable.shared.bindingConst() != null) switch (task.sharing) {
        .closed, .viewer => return .wait,
        .writer => |writer| if (writer == .syncing or writer == .yielding) return .wait,
    };
    if (change.phase == .recovering) {
        if (!approvalCoreIdle(self, task_id)) return .wait;
        if (change.recovery_attempt_id != null and task.runtime.active_operation == .none) {
            std.debug.assert(change.candidate == null);
            failApprovalChange(self, task_id, change.failure orelse .mode_update_failed, false, change.failure_cause);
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
            .rejected => failApprovalChange(self, task_id, .mode_update_failed, false, null),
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
        failApprovalChange(self, task_id, .busy, false, null);
        return .changed;
    }
    return .{ .checkpoint = change.baseline_confirmed };
}

pub const ApprovalRecoveryOutcome = union(enum) {
    started,
    waiting: task_state.ApprovalRecoveryWait,
    failed,
};

/// What a detached Task's approval change does about its restore now.
pub const DetachedRecovery = enum {
    /// It waits on the blocker it observed, or there is nothing to do.
    unchanged,
    /// It ended.
    changed,
    /// It asks for its restore, through the restore's one admission.
    start,
};

/// Whether a detached Task's approval change waits on what held its restore
/// back, ends, or asks for its restore now. `mcp_applying`: MCP is applying
/// its configuration.
pub fn detachedRecovery(self: *Runtime, task_id: u64, mcp_applying: bool) DetachedRecovery {
    const task = find(self, task_id) orelse return .unchanged;
    const change = if (task.approval_change) |*value| value else return .unchanged;
    if (change.phase != .waiting and change.phase != .recovering) return .unchanged;
    std.debug.assert(change.candidate == null);
    if (task.runtime.active_operation != .none or task.runtime.hasAttachedSession() or
        task.runtime.hasClosingSession() or task.runtime.close_thread != null) return .unchanged;
    if (change.recovery_attempt_id != null or task.durable.archived or task.deletion != .idle or
        task.runtime.close_requested)
    {
        failApprovalChange(self, task_id, .recovery_failed, false, null);
        return .changed;
    }
    if (change.recovery_wait) |wait| {
        if (wait.binding_epoch != task.durable.binding_epoch) {
            failApprovalChange(self, task_id, .recovery_failed, false, null);
            return .changed;
        }
        switch (wait.reason) {
            .session_close => |blocking_id| if (findConst(self, blocking_id)) |blocking| switch (sessionState(blocking)) {
                .closing => return .unchanged,
                .close_failed => {
                    failApprovalChange(self, task_id, .recovery_failed, false, null);
                    return .changed;
                },
                .none, .live => {},
            },
            .mcp_apply => if (mcp_applying) return .unchanged,
        }
    }
    change.recovery_wait = null;
    if (task.durable.shared.bindingConst() == null) return .start;
    // A shared conversation is opened its own way, behind its gate; the change
    // then goes on with the Session. What is only put back opens as it was
    // before the change, whenever that is.
    if (change.phase == .waiting) switch (task.sharing) {
        .closed => {},
        .viewer => |viewer| if (viewer.opening != null) return .unchanged,
        .writer => return .unchanged,
    };
    if (change.phase == .waiting and task.sharing_open_wanted) return .unchanged;
    if (change.phase == .waiting and !change.shared_open_asked) {
        change.shared_open_asked = true;
        task.sharing_open_wanted = true;
        return .unchanged;
    }
    failApprovalChange(self, task_id, .recovery_failed, false, null);
    return .changed;
}

/// What the change's restore came to: it started, it waits on what refused
/// it, or the change fails.
pub fn settleRestore(self: *Runtime, task_id: u64, outcome: ApprovalRecoveryOutcome) void {
    const task = find(self, task_id) orelse return;
    const change = if (task.approval_change) |*value| value else return;
    switch (outcome) {
        .started => {},
        .waiting => |wait| change.recovery_wait = .{ .binding_epoch = task.durable.binding_epoch, .reason = wait },
        .failed => failApprovalChange(self, task_id, .recovery_failed, false, null),
    }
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

/// Where a checkpoint the change no longer needs goes: the approval lane's
/// retirement, Task's own work, with the checkpoint store it is lent. Nothing
/// retires while Product shuts down.
pub const Retirement = struct {
    lane: runtime.ApprovalLane,
    store: ?*checkpoint_store.FileStore,
    shutting_down: bool,

    fn retire(self: Retirement, owner: *Runtime, identity: checkpoint_store.Identity) void {
        if (self.shutting_down) return;
        if (self.store) |store| retireCheckpoint(owner, store, identity, self.lane.approval_executor, self.lane.approval_notifier);
    }
};

pub fn rejectApprovalChange(self: *Runtime, retirement: Retirement, task_id: u64, reason: task_state.ApprovalFailureReason, restore_required: bool, cause: ?task_state.ApprovalFailureCause) void {
    const task = find(self, task_id) orelse return;
    const change = task.approval_change orelse return;
    const rejected = if (change.candidate) |record| record.blob else null;
    const canonical = if (task.durable.checkpoint) |record| record.blob else null;
    failApprovalChange(self, task_id, reason, restore_required or change.live_run_id != null or change.correcting_mode, cause);
    // Only a confirmed rejection allows retirement of a noncanonical candidate.
    if (rejected) |identity| {
        if (canonical) |old| if (std.meta.eql(old, identity)) return;
        retirement.retire(self, identity);
    }
}

/// A confirmed write the history writer is capturing (`persist.approval_confirmation`):
/// what the change would commit is laid over the Task's durable record from the
/// step that asks for the write to the settle that takes the capture, one step
/// and one settle of the same pass, and nothing else reads it in between.
pub const Write = struct {
    task_id: u64,
    ticket: protocol.Ticket = undefined,
    prepared: PreparedApprovalCommit,
};

/// The change's checkpoint candidate, which the capture writes in place of
/// the Task's committed one while its confirmed write is captured.
pub fn writeOverride(self: *const Runtime) ?task_persistence.CheckpointPersistenceOverride {
    const write = self.approval_write orelse return null;
    const record = write.prepared.checkpoint orelse return null;
    return .{ .task_id = write.task_id, .record = record, .anchor = .available };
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
    if (model_binding.modelIntentUnknown(self)) |token| {
        if (approvalHistoryWorkerActive(self)) return error.TaskBusy;
        return queueApprovalHistoryWork(self, .model_intent, .{ .resolution = token }, capability, executor, notifier);
    }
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

/// What reaping the approval lane found that is the history writer's: its own
/// jobs' completions and what Task's confirmed writes learned of the store's
/// health, in the order they ended, and each confirmed mode's publication.
pub const LaneEvent = union(enum) {
    /// The writer's own job ended: a best-effort projection or a readback.
    writer: ApprovalProjectionCompletion,
    /// A confirmed write on the lane learned the store's health.
    health: struct { health: ApprovalHistoryHealth, origin: task_persistence.FailureOrigin },
    /// A confirmed mode is installed and admission reopened.
    published,
    /// The readback of a model intent's unknown write: what it found (null:
    /// it did not run), and the change it installed.
    model_intent: struct {
        commit: ?DurableCommit,
        installed: ?model_binding.InstalledModelIntent = null,
        failure_origin: task_persistence.FailureOrigin = .unknown,
    },
};

pub const LaneReport = struct {
    changed: bool = false,
    events: [approval_job.max_operations * 2 + 1]LaneEvent = undefined,
    count: usize = 0,

    fn add(self: *LaneReport, event: LaneEvent) void {
        self.events[self.count] = event;
        self.count += 1;
    }

    pub fn items(self: *const LaneReport) []const LaneEvent {
        return self.events[0..self.count];
    }
};

/// Reaps every completed job on the approval lane before another store write
/// is admitted. Task takes its own jobs' results; what is the history
/// writer's comes back in the report. The approval pass begins here.
pub fn reapApprovalJobs(self: *Runtime, retirement: Retirement) LaneReport {
    self.approval_pass = null;
    var report: LaneReport = .{};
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
            .model_intent => {
                const commit: ?DurableCommit = if (slot.job.outcome == .history) slot.job.outcome.history else null;
                const origin = slot.job.historyFailureOrigin();
                slot.job.deinit();
                entry.* = null;
                // Task's own write: it settles the intent once the readback
                // decides. The writer learns the store's health and Models
                // remembers the preference.
                const installed = if (commit) |result| switch (result) {
                    .committed => model_binding.settleModelIntent(self, .committed),
                    .failed => model_binding.settleModelIntent(self, .failed),
                    .outcome_unknown => null,
                } else null;
                report.add(.{ .model_intent = .{ .commit = commit, .installed = installed, .failure_origin = origin } });
                report.changed = true;
                continue;
            },
            .history_projection => {
                report.add(.{ .writer = .{
                    .readback = slot.job.work.history.input == .resolution,
                    .commit = if (slot.job.outcome == .history) slot.job.outcome.history else null,
                    .token = slot.job.historyToken(),
                    .failure_origin = slot.job.historyFailureOrigin(),
                } });
                report.changed = true;
                slot.job.deinit();
                entry.* = null;
                continue;
            },
            .recovery => |identity| {
                switch (self.finishRecoveryHistory(identity.task_id, identity.attempt_id, slot.job)) {
                    .unchanged => {},
                    .ready => report.add(.{ .health = .{ .health = .ready, .origin = .unknown } }),
                    .write_failed => if (!retirement.shutting_down or slot.job.outcome == .history)
                        report.add(.{ .health = .{ .health = .write_failed, .origin = slot.job.historyFailureOrigin() } }),
                    .outcome_unknown => report.add(.{ .health = .{ .health = .outcome_unknown, .origin = .unknown } }),
                }
                slot.job.deinit();
                entry.* = null;
                report.changed = true;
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
        report.changed = true;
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
                    report.add(.published);
                    if (retired) |identity| retirement.retire(self, identity);
                },
                .failed => {
                    if (phase == .outcome_unknown) history_confirmed = true;
                    rejectApprovalChange(self, retirement, task_id, .persistence_failed, mode_commit and task.approval_change.?.candidate != null, null);
                },
                .outcome_unknown => {
                    report.add(.{ .health = .{ .health = .outcome_unknown, .origin = .unknown } });
                    markApprovalUnknown(self, task_id, unknown_bytes);
                },
            },
            .failure => |failure| if (phase == .outcome_unknown)
                markApprovalUnknown(self, task_id, null)
            else
                rejectApprovalChange(self, retirement, task_id, failure.reason, failure.restore_required or (phase == .mode_commit and task.approval_change.?.candidate != null), failure.cause),
            .none, .retired => if (phase == .outcome_unknown)
                markApprovalUnknown(self, task_id, null)
            else
                rejectApprovalChange(self, retirement, task_id, .dependency_contract, phase == .mutation_export, null),
        }
    }
    if (history_confirmed) report.add(.{ .health = .{ .health = .ready, .origin = .unknown } });
    if (!retirement.shutting_down) if (retirement.store) |store|
        flushCheckpointRetirements(self, store, retirement.lane.approval_executor, retirement.lane.approval_notifier);
    return report;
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

// ---------------------------------------------------------------- protocol
// The approval unit (docs/product-architecture.md §1.1).
// Control's approval pass reaps the lane (`reapApprovalJobs`), then lends
// Task the lane and steps each Task with a change or a permission observation
// to consume. Task moves the change on with its own leaves, asks the history
// writer for the capture of its confirmed write (`persist.approval_confirmation`)
// and queues it on the lane, and admits a detached Task's restore through the
// restore's one admission, whose end is the change's (`settleRestore`).

/// One Task's progress in the current approval pass. The lane's reap at the
/// pass's start clears it.
pub const Pass = struct {
    task_id: u64,
    /// The change's steps in this pass; at most `approval_steps_limit`.
    steps: usize = 0,
    /// The Run's permission observation was looked at.
    verified: bool = false,
    shutting_down: bool = false,
};

fn passFor(self: *Runtime, task_id: u64, shutting_down: bool) *Pass {
    if (self.approval_pass == null or self.approval_pass.?.task_id != task_id) self.approval_pass = .{ .task_id = task_id };
    self.approval_pass.?.shutting_down = shutting_down;
    return &self.approval_pass.?;
}

/// The Tasks the approval pass steps: a change under way, or a Run's
/// permission observation to consume.
pub fn hasApprovalWork(task: *const task_state.Task) bool {
    return task.approval_change != null or task.verifying_run_id != null;
}

/// One step of the Task's approval unit: at the pass's first, the Run's
/// permission observation, then the change, one step at a time. A step that
/// leaves the change in a phase this pass can act on takes the next step now:
/// nothing in flight would wake Control for it, so a later pass might not come.
pub fn step(self: *Runtime, task_id: u64, facts: *const protocol.TaskFacts, leaves: runtime.Leaves) protocol.Step {
    const task = find(self, task_id) orelse return .idle;
    const current = passFor(self, task_id, facts.shutting_down);
    if (!current.verified) {
        current.verified = true;
        if (finishPermissionVerification(task)) return .{ .progressed = .{} };
    }
    if (current.steps == approval_steps_limit) {
        // Only a step that goes back can get here. Leave the change to a
        // later pass, as before steps went on, and say so: the app no longer
        // moves it on its own.
        recordApprovalStepsExhausted(self, task, current.steps);
        return .idle;
    }
    current.steps += 1;
    return switch (advanceApprovalChange(self, task, facts, leaves)) {
        .unchanged => .idle,
        .waits => .{ .progressed = .{ .pass_done = true } },
        .continues => .{ .progressed = .{} },
        .persist => need: {
            self.protocol_serial +%= 1;
            const ticket: protocol.Ticket = .{ .task_id = task_id, .unit = .approval, .binding_epoch = task.durable.binding_epoch, .serial = self.protocol_serial };
            self.approval_write.?.ticket = ticket;
            break :need .{ .need = .{ .ticket = ticket, .work = .{ .persist = .approval_confirmation } } };
        },
        .restore => admitRestore(self, task, facts, leaves),
    };
}

/// A detached Task's change asks for its restore: the one admission the
/// user's restore goes through, at the change's revision. How it ends is the
/// change's (`settleRestore`), not a command's.
fn admitRestore(self: *Runtime, task: *task_state.Task, facts: *const protocol.TaskFacts, leaves: runtime.Leaves) protocol.Step {
    recovery_runtime.requestRestore(self, task.durable.id, task.durable.binding_epoch, .{ .approval = task.approval_change.?.revision });
    return recovery_runtime.commandStep(self, &self.restore_command.?, facts, leaves);
}

/// Takes the writer's capture of the change's confirmed write: the overlay
/// comes off, and the capture is queued on the approval lane. The overlay
/// comes off whatever the ticket: one that no longer names the write only
/// releases the capture, and the change's next step prepares the write again.
pub fn settle(self: *Runtime, ticket: protocol.Ticket, outcome: protocol.Outcome, leaves: runtime.Leaves) protocol.Settled {
    const write = self.approval_write orelse return releaseOutcome(outcome);
    self.approval_write = null;
    write.prepared.rollback();
    if (write.ticket.serial != ticket.serial) return releaseOutcome(outcome);
    const task = find(self, ticket.task_id).?;
    const change = task.approval_change.?;
    const restore_required = change.phase == .mode_commit and change.candidate != null;
    const lane = leaves.approval_lane.?;
    const retirement: Retirement = .{
        .lane = lane,
        .store = leaves.operation.worker.checkpoint.store,
        .shutting_down = if (self.approval_pass) |current| current.shutting_down else false,
    };
    const result: ApprovalStep = switch (outcome.persist) {
        .capture => |candidate| queued: {
            queueApprovalHistory(self, ticket.task_id, candidate, lane.persistence, lane.approval_executor, lane.approval_notifier) catch |err| {
                var owned = candidate;
                owned.deinit();
                if (err == error.QueueFull) break :queued .unchanged;
                rejectApprovalChange(self, retirement, ticket.task_id, .persistence_failed, restore_required, .{ .stage = .queue_history, .err = err });
                break :queued approvalStepAfterChange(task);
            };
            break :queued .waits;
        },
        .failed => |err| failed: {
            rejectApprovalChange(self, retirement, ticket.task_id, .persistence_failed, restore_required, .{ .stage = .persist, .err = err });
            break :failed approvalStepAfterChange(task);
        },
        .committed, .writer_busy => unreachable,
    };
    return switch (result) {
        .unchanged => .{ .pass_done = true },
        .waits => .{ .published = true, .pass_done = true },
        .continues => .{ .published = true },
        .persist, .restore => unreachable,
    };
}

fn releaseOutcome(outcome: protocol.Outcome) protocol.Settled {
    switch (outcome) {
        .persist => |result| switch (result) {
            .capture => |candidate| {
                var owned = candidate;
                owned.deinit();
            },
            .committed, .failed, .writer_busy => {},
        },
        .turn_start, .skills, .mcp, .binding, .run_resources, .restore_inputs, .removal, .deletion_mark, .retirement, .initial_catalog => unreachable,
    }
    return .{};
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
    /// The change's confirmed write: the writer captures it next.
    persist,
    /// A detached Task's change asks for its restore.
    restore,
};

/// One step of a Task's approval change. It goes on (`.continues`)
/// only forward: `outcome_unknown` to `recovering` once the Core is
/// idle; `waiting` to `mode_commit` or `outcome_unknown` through the
/// attachment; `waiting` (its checkpoint) or a commit phase to
/// `recovering` when queueing or capture failed and a restore is
/// required. From `recovering` it detaches, restores, waits or ends.
pub fn advanceApprovalChange(self: *Runtime, task: *task_state.Task, facts: *const protocol.TaskFacts, leaves: runtime.Leaves) ApprovalStep {
    const change = task.approval_change orelse return .unchanged;
    // A lost execution RPC has no history token to read. The link
    // owner settles that Run before recovering the committed profile.
    if (change.phase == .outcome_unknown and change.unknown_history == null and change.live_run_id != null and approvalCoreIdle(self, task.durable.id)) {
        failApprovalChange(self, task.durable.id, .outcome_unknown, true, null);
        return approvalStepAfterChange(task);
    }
    if (approvalJobFor(self, task.durable.id) or checkpointRetirementWaiting(task)) return .unchanged;
    if (facts.shutting_down) return .unchanged;
    const lane = leaves.approval_lane.?;
    const retirement: Retirement = .{ .lane = lane, .store = leaves.operation.worker.checkpoint.store, .shutting_down = facts.shutting_down };
    switch (change.phase) {
        .waiting, .recovering => switch (advanceApprovalAttachment(self, task.durable.id)) {
            .wait => return .unchanged,
            // A mode to commit or a recovery to take is the next step's.
            .changed => return approvalStepAfterChange(task),
            .detached => return switch (detachedRecovery(self, task.durable.id, facts.mcp_applying)) {
                .unchanged => .unchanged,
                .changed => .waits,
                .start => .restore,
            },
            .detach => {
                _ = self.beginDetach(task.durable.id, leaves.operation) catch |err| switch (err) {
                    error.CloseInProgress => {},
                    else => failApprovalRecovery(self, task.durable.id, .{ .stage = .detach, .err = err }),
                };
                return .waits;
            },
            .checkpoint => |baseline_confirmed| {
                const resources = leaves.operation.worker.checkpoint;
                queueApprovalCheckpoint(self, task.durable.id, baseline_confirmed, resources, lane.approval_executor, lane.approval_notifier) catch |err| {
                    if (err == error.QueueFull) return .unchanged;
                    rejectApprovalChange(self, retirement, task.durable.id, .checkpoint_failed, false, .{ .stage = .queue_checkpoint, .err = err });
                    return approvalStepAfterChange(task);
                };
                return .waits;
            },
        },
        .baseline_commit, .mode_commit => {
            if (facts.history_blocked or !approvalJobCapacityAvailable(self) or
                closeStarted(task)) return .unchanged;
            const prepared = prepareApprovalCommit(self, task.durable.id) catch |err| {
                rejectApprovalChange(self, retirement, task.durable.id, .persistence_failed, change.phase == .mode_commit and change.candidate != null, .{ .stage = .prepare_commit, .err = err });
                return approvalStepAfterChange(task);
            };
            self.approval_write = .{ .task_id = task.durable.id, .prepared = prepared };
            return .persist;
        },
        .baseline_export, .mutation_export, .outcome_unknown => return .unchanged,
    }
}

/// An ended change waits on nothing; one that goes on may be in a phase
/// the next step can act on, such as a mode to commit or a recovery.
pub fn approvalStepAfterChange(task: *const task_state.Task) ApprovalStep {
    return if (task.approval_change == null) .waits else .continues;
}
