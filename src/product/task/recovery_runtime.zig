//! Task's recovery and rebind (docs/product-architecture.md §4.6):
//! a restore's admission and start, and settling what its bounded job
//! found -- a rebind's baseline export, confirmation and close, the
//! candidate's adoption or rejection, and the one restore of the original
//! configuration. `recovery.zig` stays the pure admission policy.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const models_contract = @import("metawork_product_models_contract");
const log = @import("metawork_log_contract");
const task_state = @import("product_task_state");
const task_persistence = @import("product_task_persistence");
const task_policy = @import("product_task_policy");
const checkpoint_store = @import("product_task_checkpoint_store");
const checkpoint_record = @import("product_task_checkpoint_record");
const task_execution = @import("product_task_execution");
const task_recovery = @import("product_task_recovery");
const task_agent_session = @import("product_task_agent_session");
const owned_task_execution = @import("product_task_execution_binding");
const product_skill = @import("metawork_product_skill");
const recovery_job = @import("product_task_recovery_job");
const input_queue = @import("input_queue.zig");
const approval = @import("approval.zig");
const model_binding = @import("model_binding.zig");
const runtime = @import("runtime.zig");
const sharing_runtime = @import("sharing_runtime.zig");
const holding = @import("holding.zig");
const protocol = @import("protocol.zig");
const Runtime = runtime.Runtime;
const find = runtime.findTask;
const findConst = runtime.findTaskConst;
const approval_job = runtime.approval_job;
const DurableCommit = runtime.DurableCommit;
const ExecutorPort = runtime.ExecutorPort;
const ProjectionAuthority = runtime.ProjectionAuthority;
const ProjectionAuthorityQuery = runtime.ProjectionAuthorityQuery;
const ReleaseEffects = runtime.ReleaseEffects;
const TextProjection = runtime.TextProjection;
const checkpointIdentityEqual = runtime.checkpointIdentityEqual;
const keepContext = runtime.keepContext;
const projectionAuthorityQuery = runtime.projectionAuthorityQuery;
const startCloseWorker = runtime.startCloseWorker;
const taskExecutionInput = runtime.taskExecutionInput;
const freshConversationAllowed = runtime.freshConversationAllowed;
const beginCheckpointCoverageOverlay = runtime.beginCheckpointCoverageOverlay;
const rollbackCheckpointCoverageOverlay = runtime.rollbackCheckpointCoverageOverlay;
const checkpointRetirementWaiting = Runtime.checkpointRetirementWaiting;
const agentSessionPermission = runtime.agentSessionPermission;

pub const RecoveryMode = enum { checkpoint, fresh };

pub const RecoveryStartFacts = struct {
    mode: RecoveryMode,
    workspace_id: u64,
    workspace_epoch: u64,
    execution_model: []const u8,
};

pub const RecoveryWorkspaceTrust = enum { explicitly_trusted, temporary };

pub const RestoreCapabilities = recovery_job.RestoreCapabilities;

pub const ModelIntentAuthority = recovery_job.ModelIntentAuthority;

pub const ModelRebindStart = struct {
    source_id: []const u8,
    selection_revision: u64,
    catalog_generation: u64,
    /// Cleared when the bounded attempt takes ownership, including a later
    /// executor admission failure. Before that point errors consume nothing.
    capabilities: ?*?RestoreCapabilities = null,
    text: TextProjection,
};

pub const RecoveryStartInput = struct {
    durable_budget: ?agent.SessionOpenOptions.DurableBudget = null,
    expected_binding_epoch: u64,
    workspace_id: u64,
    workspace_epoch: u64,
    workspace_root: []const u8,
    canonical_user_home: []const u8,
    workspace_trust: RecoveryWorkspaceTrust,
    workspace_kind: recovery_job.WorkspaceKind,
    execution: models_contract.ConfigInput,
    source_generation: u64 = 0,
    /// The Account generation this attempt's Metask credential was leased at.
    credential_generation: u64 = 0,
    continuation_source_id: ?u64 = null,
    /// Pending approval transaction identity for synchronous recovery admission.
    approval_revision: ?u64 = null,
    agent_runtime: agent.RuntimePort,
    /// For the worker to look at the shared folder with. Null: it is taken to
    /// have been there before, and none is made.
    io: ?std.Io = null,
    checkpoint_store: ?*checkpoint_store.FileStore,
    checkpoint_limits: agent.CheckpointLimits,
    notifier: task_execution.Notifier,
    executor: ExecutorPort,
    rebind: ?ModelRebindStart = null,
    checkpoint_store_health: ?*std.atomic.Value(checkpoint_store.Health) = null,
};

pub const RecoveryStartError = agent.Error || std.mem.Allocator.Error || error{
    UnknownTask,
    BindingEpochMismatch,
    RecoveryUnavailable,
    RestoreAttemptExhausted,
    ExecutorShuttingDown,
    QueueFull,
    BindingEpochExhausted,
    TaskPersistenceFailed,
    TaskPersistenceOutcomeUnknown,
    ProjectionCapacity,
    ExecutionUnavailable,
    ExecutionGenerationMismatch,
};

pub const RecoveryExternalAuthority = struct {
    pub const Execution = enum { exact, changed, unavailable };

    workspace_root: []const u8,
    workspace_kind: recovery_job.WorkspaceKind,
    target_execution_generation: u64,
    shutting_down: bool,
    workspace_authority_exact: bool,
    automatic_owner_exact: bool,
    target_execution: Execution,

    fn authorityChanged(self: RecoveryExternalAuthority) bool {
        return !self.workspace_authority_exact or !self.automatic_owner_exact or self.target_execution == .changed;
    }
};

pub const RecoverySync = struct {
    changed: bool = false,
    durable_changed: bool = false,
    mcp_refresh_needed: bool = false,
    /// A rebind's Session close settled in this pass: its restore goes on.
    rebind_close_settled: bool = false,

    pub fn include(self: *RecoverySync, next: RecoverySync) void {
        self.changed = next.changed or self.changed;
        self.durable_changed = next.durable_changed or self.durable_changed;
        self.mcp_refresh_needed = next.mcp_refresh_needed or self.mcp_refresh_needed;
    }
};

/// Whether the Agent can take one more Session for the Task: Task's reading
/// of what the Agent answered. A full Runtime counts as available when the
/// Task collection has an idle Session to yield, which the admission yields
/// itself before it tries.
pub fn runtimeAdmission(authority: ProjectionAuthority) task_recovery.RuntimeAdmission {
    if (authority.shutting_down) return .shutting_down;
    return switch (authority.restore_capacity.admission) {
        .available => .available,
        .mcp_busy => .busy,
        .unavailable => .unavailable,
        .capacity_reached => if (authority.restore_capacity.releasable) .available else .capacity_reached,
    };
}

/// Recovery binding confirmation shares the same single history writer.
/// Only immutable bytes and capabilities cross into that worker.
pub fn queueRecoveryHistory(self: *Runtime, task_id: u64, input: approval_job.HistoryInput, capability: task_persistence.Capability, executor: ExecutorPort, notifier: task_execution.Notifier) !void {
    const resolve_only = input == .resolution;
    if (self.approvalHistoryWorkerActive() or (!resolve_only and self.approvalHistoryBlocked())) return error.TaskBusy;
    const task = find(self, task_id) orelse return error.UnknownTask;
    const restore = task.runtime.restore_job orelse return error.TaskBusy;
    if (resolve_only and (restore.binding_commit != .outcome_unknown or restore.unknown_history == null)) return error.TaskBusy;
    try self.queueApprovalHistoryWork(.{ .recovery = .{ .task_id = task_id, .attempt_id = restore.attempt.attempt_id } }, input, capability, executor, notifier);
    if (!resolve_only) restore.binding_commit = .pending;
}

pub fn finishRecoveryHistory(self: *Runtime, task_id: u64, attempt_id: u64, job: *const approval_job.Job) enum { unchanged, ready, write_failed, outcome_unknown } {
    const task = find(self, task_id) orelse unreachable;
    const restore = task.runtime.restore_job orelse unreachable;
    std.debug.assert(restore.attempt.attempt_id == attempt_id);
    const readback = job.work.history.input == .resolution;
    switch (job.outcome) {
        .history => |outcome| switch (outcome) {
            .committed, .failed => {
                restore.binding_commit = if (outcome == .committed) .committed else .failed;
                restore.unknown_history = null;
                task.runtime.last_restore_failure = if (outcome == .failed) .binding_persistence_failed else null;
                return if (outcome == .committed or readback) .ready else .write_failed;
            },
            .outcome_unknown => {
                restore.binding_commit = .outcome_unknown;
                if (!readback) restore.unknown_history = job.historyToken();
                task.runtime.last_restore_failure = .binding_persistence_unknown;
                return .outcome_unknown;
            },
        },
        .none, .failure, .checkpoint, .retired => {
            if (readback) return .unchanged;
            restore.binding_commit = .failed;
            if (job.outcome == .failure and job.outcome.failure.reason == .cancelled) {
                task.runtime.last_restore_failure = .cancelled;
                return .unchanged;
            }
            return .write_failed;
        },
    }
}

pub fn modelRebindFacts(self: *const Runtime, task_id: u64) error{ UnknownTask, RestoreBusy, RecoveryUnavailable }!struct {
    attached: bool,
    workspace_id: u64,
    workspace_epoch: u64,
    execution_generation: u64,
    has_model_intent: bool,
} {
    const task = findConst(self, task_id) orelse return error.UnknownTask;
    if (task.runtime.active_operation != .none or task.runtime.worker_leases.hasLive()) return error.RestoreBusy;
    if (task.durable.archived or task.read_only_history != null) return error.RecoveryUnavailable;
    return .{
        .attached = task.runtime.hasAttachedSession(),
        .workspace_id = task.durable.workspace_id,
        .workspace_epoch = task.durable.workspace_epoch,
        .execution_generation = task.durable.execution_generation,
        .has_model_intent = task.durable.model_intent != null,
    };
}

pub const RestoreFilters = protocol.RestoreFilters;

pub fn restoreSkillFacts(self: *const Runtime, task_id: u64) ?struct {
    workspace_id: u64,
    workspace_epoch: u64,
    catalog: ?product_skill.catalog.CatalogProjection,
} {
    const task = findConst(self, task_id) orelse return null;
    const pinned = task.runtime.pinnedCatalogConst() orelse
        if (task.runtime.restore_catalog) |*snapshot| snapshot else null;
    return .{
        .workspace_id = task.durable.workspace_id,
        .workspace_epoch = task.durable.workspace_epoch,
        .catalog = if (pinned) |snapshot| snapshot.view() else null,
    };
}

pub fn sameRestoreFilters(capabilities: *const RestoreCapabilities, current: RestoreFilters) error{Unavailable}!bool {
    if (capabilities.mcp_catalog_generation != current.mcp_catalog_generation) return false;
    // A failed borrow cannot establish whether the grants changed.
    const before_ids: []const []const u8 = if (capabilities.skill) |value| borrowed: {
        const borrow = capabilities.original.agent.borrowSkillRestoreInputs(value) orelse
            return error.Unavailable;
        break :borrowed borrow.policy.granted_skill_ids;
    } else &.{};
    const after_ids: []const []const u8 = if (current.skill) |value| borrowed: {
        const borrow = capabilities.original.agent.borrowSkillRestoreInputs(value) orelse
            return error.Unavailable;
        break :borrowed borrow.policy.granted_skill_ids;
    } else &.{};
    if (before_ids.len != after_ids.len) return false;
    for (before_ids, after_ids) |before, after| if (!std.mem.eql(u8, before, after)) return false;
    const before_tools = if (capabilities.mcp) |value| value.selectedTools() else &.{};
    const after_tools = if (current.mcp) |value| value.selectedTools() else &.{};
    if (before_tools.len != after_tools.len) return false;
    for (before_tools, after_tools) |before, after|
        if (!std.mem.eql(u8, before.server_id, after.server_id) or !std.mem.eql(u8, before.name, after.name)) return false;
    return true;
}

pub fn restoreAdmissionDetached(self: *const Runtime, task_id: u64) error{ UnknownTask, RecoveryUnavailable }!bool {
    const task = findConst(self, task_id) orelse return error.UnknownTask;
    if (task.durable.model_intent == null or task.runtime.active_operation != .none)
        return error.RecoveryUnavailable;
    return task.runtime.attachment == .detached;
}

pub fn recoveryReleaseRoute(self: *const Runtime, task_id: u64) ?u64 {
    const task = findConst(self, task_id) orelse return null;
    const attached = task.runtime.attachedConst() orelse return null;
    return if (attached.health == .available) attached.binding.routeId() else null;
}

/// An owned copy survives release of the live Session access.
pub fn captureModelRebindInputs(self: *Runtime, task_id: u64) !?agent.SessionRestoreInputs {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (task.runtime.hasAttachedSession()) {
        var access = try task.runtime.acquireAccess();
        defer access.deinit();
        return try access.captureRestoreInputs();
    }
    const parked = task.runtime.parked_capabilities orelse return null;
    var original = parked;
    original.skill = null;
    errdefer original.release() catch {};
    if (parked.skill) |skill| original.skill = try parked.agent.cloneSkillRestoreInputs(skill);
    return original;
}

pub fn recoveryStartFacts(
    self: *const Runtime,
    task_id: u64,
    expected_binding_epoch: u64,
    external: ProjectionAuthority,
) error{ UnknownTask, BindingEpochMismatch, RecoveryUnavailable, SessionCapacity, McpRestoreBusy }!RecoveryStartFacts {
    const task = findConst(self, task_id) orelse return error.UnknownTask;
    if (expected_binding_epoch == 0 or
        expected_binding_epoch != task.durable.binding_epoch)
        return error.BindingEpochMismatch;
    switch (task_recovery.evaluateRecoveryAdmission(
        recoveryAdmissionFacts(self, task, external),
    )) {
        .admitted => {},
        .denied => |reason| {
            if (reason == .runtime_unavailable and external.authority_stable) switch (runtimeAdmission(external)) {
                .capacity_reached => return error.SessionCapacity,
                .busy => return error.McpRestoreBusy,
                else => {},
            };
            return error.RecoveryUnavailable;
        },
    }
    return .{
        .mode = if (freshConversationAllowed(task)) .fresh else .checkpoint,
        .workspace_id = task.durable.workspace_id,
        .workspace_epoch = task.durable.workspace_epoch,
        .execution_model = task.durable.execution_model,
    };
}

/// Enqueues attachment reconstruction from a checkpoint or an empty
/// Conversation. Excluded Product history supplies only allocation floors.
/// Private to this file: a restore's one admission (`restoreSettle`) is the
/// only start.
fn startRecovery(
    self: *Runtime,
    task_id: u64,
    input: RecoveryStartInput,
) RecoveryStartError!u64 {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (input_queue.inputContinuation(self, task_id)) |source| {
        if (input.continuation_source_id != source.id or input.rebind == null or
            source.input_continuation_attempted or source.input_continuation_cancelled or
            !source.event_stream_finalized) return error.RestoreBusy;
    } else if (input.continuation_source_id != null) return error.RecoveryUnavailable;
    if (input.expected_binding_epoch == 0 or
        input.expected_binding_epoch != task.durable.binding_epoch)
        return error.BindingEpochMismatch;
    if (input.approval_revision) |revision| {
        const change = task.approval_change orelse return error.RecoveryUnavailable;
        if (task.runtime.attachment != .detached or input.continuation_source_id != null or
            change.revision != revision or change.recovery_attempt_id != null or
            (change.phase != .waiting and change.phase != .recovering))
            return error.RecoveryUnavailable;
    } else if (task.approval_change != null and task_policy.sharedWay(task) == null) return error.RecoveryUnavailable;
    const checkpoint = if (task_policy.opensWithoutCheckpoint(task)) null else task.durable.checkpoint;
    const attached_rebind = input.rebind != null and task.runtime.hasAttachedSession();
    if (attached_rebind) _ = try taskExecutionInput(task);
    if (input.workspace_id != task.durable.workspace_id or
        input.workspace_epoch != task.durable.workspace_epoch or
        (!attached_rebind and checkpoint == null and !freshConversationAllowed(task)) or
        (checkpoint != null and input.checkpoint_store == null))
        return error.RecoveryUnavailable;
    if (input.execution.execution_generation == 0 or
        (input.rebind == null and input.execution.target.protocol != task.durable.execution_protocol))
        return error.RecoveryUnavailable;
    if (task.runtime.active_operation != .none or
        (!attached_rebind and task.runtime.liveConst() != null) or task.runtime.close_requested or task.runtime.close_failed or
        task.runtime.worker_leases.hasLive() or task_state.hasUnfinalizedTerminalEvents(task) or
        task.model_intent_prepared or task.durable.archived or
        (attached_rebind and (input.checkpoint_store == null or input.rebind.?.capabilities == null)) or
        (input.rebind != null and input.checkpoint_store != null and input.checkpoint_store_health == null))
        return error.RecoveryUnavailable;
    const saved_session = task_policy.savedSessionToOpen(task) orelse return error.RecoveryUnavailable;
    if (self.next_restore_attempt_id == 0 or
        self.next_restore_attempt_id == std.math.maxInt(u64))
        return error.RestoreAttemptExhausted;
    const attempt_id = self.next_restore_attempt_id;
    var checkpoint_copy = if (checkpoint) |record| try record.clone(self.allocator) else null;
    var checkpoint_live = true;
    errdefer if (checkpoint_live) if (checkpoint_copy) |*record| record.deinit(self.allocator);
    var epoch_storage: [32]u8 = undefined;
    const epoch_token = std.fmt.bufPrint(
        &epoch_storage,
        "{d}",
        .{input.workspace_epoch},
    ) catch unreachable;
    var workspace = try recovery_job.OwnedWorkspaceBinding.init(
        self.allocator,
        input.workspace_root,
        input.canonical_user_home,
        if (input.canonical_user_home.len != 0) epoch_token else "",
        switch (input.workspace_trust) {
            .explicitly_trusted => .explicitly_trusted,
            .temporary => .temporary,
        },
    );
    var workspace_live = true;
    errdefer if (workspace_live) workspace.deinit();
    var folder_history = try sharing_runtime.folderHistory(self, task, input.io);
    errdefer if (workspace_live) if (folder_history) |*history| history.deinit(self.allocator);
    var restored_execution = input.execution;
    if (input.rebind == null) restored_execution.target.model = task.durable.execution_model;
    var execution = try owned_task_execution.OwnedTaskExecution.clone(
        self.allocator,
        restored_execution,
    );
    execution.source_generation = input.source_generation;
    execution.credential_generation = input.credential_generation;
    if (input.rebind) |rebind| execution.model_intent_revision = rebind.selection_revision;
    errdefer execution.deinit();
    const model = try self.allocator.dupe(u8, restored_execution.target.model);
    var model_live = true;
    errdefer if (model_live) self.allocator.free(model);
    var restore_lease = task.runtime.worker_leases.acquire() catch return error.RestoreBusy;
    var restore_lease_owned = true;
    errdefer if (restore_lease_owned) restore_lease.deinit();
    const job = try self.allocator.create(recovery_job.Job);
    var job_owned = true;
    var job_initialized = false;
    errdefer if (job_owned) {
        if (job_initialized) {
            job.state.store(.cancelled, .release);
            if (job.rebind) |*rebind| if (rebind.projected_model) |value| {
                input.rebind.?.text.discardCandidate(value);
                rebind.projected_model = null;
            };
            if (!job.deinit()) self.recovery_poisoned = true;
        } else {
            self.allocator.destroy(job);
        }
    };
    const permission = agentSessionPermission(task.durable.permission_profile);
    job.* = .{
        .allocator = self.allocator,
        .runtime = input.agent_runtime,
        .store = input.checkpoint_store,
        .notifier = .{
            .context = input.notifier.context,
            .notify_fn = input.notifier.notify_fn,
        },
        .checkpoint_limits = input.checkpoint_limits,
        .durable_budget = input.durable_budget,
        .lease = restore_lease.take(),
        .attempt = .{
            .attempt_id = attempt_id,
            .task_id = task_id,
            .binding_epoch = input.expected_binding_epoch,
            .workspace_id = input.workspace_id,
            .workspace_epoch = input.workspace_epoch,
            .workspace_kind = input.workspace_kind,
            .checkpoint = checkpoint_copy,
            .saved_session = saved_session,
            .folder_history = folder_history,
            .run_id_floor = task_policy.runHistoryHighWater(task),
            .last_live_profile_run_id = task.durable.last_live_profile_run_id,
            .compact_id_floor = task_policy.compactHistoryHighWater(task),
            .ui_request_id_floor = task_policy.uiRequestHistoryHighWater(task),
            .workspace = workspace,
            .execution = execution.take(),
            .source_execution_generation = task.durable.execution_generation,
            .target_execution_generation = input.execution.execution_generation,
            .task_model = model,
            .protocol = restored_execution.target.protocol,
            .permission_mode = permission.mode,
            .shell_policy = permission.shell,
            .compact_boundary = task.durable.compact_boundary,
            .highest_position = task_policy.highestConversationPosition(task, if (checkpoint_copy) |record| record.session.last_run_id else 0),
        },
    };
    job.continuation_source_id = input.continuation_source_id;
    job.credential = job.attempt.execution.projectedSecret();
    restore_lease_owned = false;
    job_initialized = true;
    checkpoint_live = false;
    workspace_live = false;
    model_live = false;
    if (input.rebind) |rebind_input| {
        const intent = task.durable.model_intent orelse return error.RecoveryUnavailable;
        if (intent.revision != rebind_input.selection_revision or !std.mem.eql(u8, intent.source_id, rebind_input.source_id) or
            !std.mem.eql(u8, intent.model_id, model)) return error.RecoveryUnavailable;
        var original: ?owned_task_execution.OwnedTaskExecution = null;
        errdefer if (original) |*value| value.deinit();
        if (attached_rebind) {
            const installed = task.runtime.executionConst().?;
            original = try owned_task_execution.OwnedTaskExecution.clone(self.allocator, installed.input());
            original.?.source_generation = installed.source_generation;
            original.?.credential_generation = installed.credential_generation;
            original.?.model_intent_revision = installed.model_intent_revision;
        }
        const original_model = if (attached_rebind) try self.allocator.dupe(u8, task.durable.execution_model) else null;
        errdefer if (original_model) |value| self.allocator.free(value);
        const source_id = try self.allocator.dupe(u8, rebind_input.source_id);
        errdefer self.allocator.free(source_id);
        const projected = try rebind_input.text.project(model, models_contract.Limits.model_id_bytes, &.{input.execution.projectedKey()}, 0);
        errdefer rebind_input.text.discardCandidate(projected.value);
        var access = if (attached_rebind) try task.runtime.acquireAccess() else null;
        errdefer if (access) |*value| value.deinit();
        const capabilities = if (rebind_input.capabilities) |owner| owner.* orelse return error.RecoveryUnavailable else null;
        job.rebind = .{
            .phase = if (attached_rebind) .exporting_baseline else .restoring_target,
            .source_id = source_id,
            .selection_revision = rebind_input.selection_revision,
            .source_generation = input.source_generation,
            .catalog_generation = rebind_input.catalog_generation,
            .approval_revision = task.durable.approval_revision,
            .last_run_id = task_policy.lastConversationRunId(task) orelse 0,
            .last_compact_id = task_policy.lastConversationCompactId(task),
            .original_execution = if (original) |*value| value.take() else null,
            .original_credential = &.{},
            .original_model = original_model,
            .capabilities = capabilities,
            .projected_model = projected.value,
            .baseline_access = if (access) |*value| value.take() else null,
            .store_health = input.checkpoint_store_health,
        };
        if (rebind_input.capabilities) |owner| owner.* = null;
        if (job.rebind.?.original_execution) |value| job.rebind.?.original_credential = value.projectedSecret();
        job.export_checkpoint_fn = exportRecoveryCheckpoint;
        if (capabilities) |value| {
            job.attempt.permission_mode = value.original.permission_mode;
            job.attempt.shell_policy = value.original.shell_policy;
        }
    }
    task.runtime.active_operation = .{ .restore = .{ .id = attempt_id } };
    job.log_started_ms = if (self.log_sink != null) self.log_clock.now() else null;
    task.runtime.restore_job = job;
    task.runtime.last_restore_failure = null;
    input.executor.enqueue(
        job,
        job,
        recovery_job.Job.execute,
        recovery_job.Job.cancelQueued,
    ) catch |err| {
        task.runtime.restore_job = null;
        task.runtime.active_operation = .none;
        job.outcome = .{ .failure = .cancelled };
        job.state.store(.cancelled, .release);
        return err;
    };
    job_owned = false;
    self.next_restore_attempt_id += 1;
    if (input.approval_revision != null) task.approval_change.?.recovery_attempt_id = attempt_id;
    // A restore that never returns leaves no finish record; this one
    // says when it began.
    if (self.log_sink) |sink| sink.record(.info, .@"task.recovery_started", .{
        .task_id = task_id,
        .attempt_seq = attempt_id,
        .mode = @as(RecoveryMode, if (checkpoint != null) .checkpoint else .fresh),
    });
    return attempt_id;
}

pub fn recoveryAdmissionFacts(
    self: *const Runtime,
    task: *const task_state.Task,
    external: ProjectionAuthority,
) task_recovery.RecoveryAdmissionFacts {
    const checkpoint = task.durable.checkpoint;
    const checkpoint_binding_valid = if (checkpoint) |record| binding: {
        if (record.blob.generation == 0) break :binding false;
        record.validateBinding(task.durable.id, task.durable.binding_epoch) catch
            break :binding false;
        break :binding true;
    } else false;
    return .{
        .archived = task.durable.archived,
        .attachment = if (task.deletion == .deleting)
            .closing
        else
            task_policy.recoveryAttachment(task.runtime.attachment),
        .operation = task_policy.recoveryOperation(task.runtime.active_operation),
        .task_persistence_ready = external.task_persistence_ready or task_policy.beginsAlone(task),
        .checkpoint_store_ready = external.checkpoint_store_ready,
        .runtime_admission = runtimeAdmission(external),
        .execution_admission = external.execution_admission,
        .core = .{
            .fresh_conversation_allowed = freshConversationAllowed(task),
            .checkpoint_available = checkpoint != null and
                task.durable.checkpoint_anchor == .available,
            .checkpoint_binding_exact = checkpoint_binding_valid,
            .checkpoint_history_exact = if (checkpoint) |record|
                task_policy.checkpointMatchesCurrentHistory(task, record)
            else
                false,
            // A turn that still waits for its checkpoint may bring one, and a
            // shared conversation goes on from the shared copy.
            .checkpoint_final = task.durable.shared.bindingConst() == null and
                !task_policy.hasPendingConversationCoverage(task) and !task.runtime.worker_leases.hasLive(),
            .workspace_identity_exact = external.workspace_identity_exact,
            .automatic_owner_exact = external.automatic_owner_exact,
            .authority_stable = !self.recovery_poisoned and external.authority_stable,
        },
        .recovery_failed = task.runtime.last_restore_failure != null,
        .history_read_only = task.read_only_history != null,
        .session_unrecorded = task.shared_id_unrecorded,
    };
}

pub fn retireUnusedRecoveryCheckpoint(self: *Runtime, task: *const task_state.Task, record: checkpoint_record.Record, settling: *Settling) void {
    if (task.durable.checkpoint) |current| if (checkpointIdentityEqual(current.blob, record.blob)) return;
    retireRecoveryCheckpoint(self, settling, record.blob);
}

/// A checkpoint the restore no longer needs goes to the approval lane's
/// retirement, Task's own work. Nothing retires while Product shuts down.
fn retireRecoveryCheckpoint(self: *Runtime, settling: *const Settling, identity: checkpoint_store.Identity) void {
    if (settling.shutting_down) return;
    if (settling.leaves.operation.worker.checkpoint.store) |store|
        self.retireCheckpoint(store, identity, settling.settle.approval_executor, settling.settle.approval_notifier);
}

/// How serious the end of an attempt is in the log. What AgentCore declines as
/// a matter of course is as the message that comes back for it
/// (`input_queue.inputFailureLevel`).
pub fn failureLevel(declined: ?recovery_job.Declined, usable: bool) log.Level {
    if (declined != null) return .info;
    return if (usable) .warn else .@"error";
}

pub fn failureOrigin(reason: recovery_job.Failure, declined: ?recovery_job.Declined) log.Origin {
    if (declined != null) return .environment;
    return switch (reason) {
        .cancelled => .user,
        .checkpoint_io => .environment,
        .checkpoint_missing, .binding_persistence_failed, .binding_persistence_unknown => .unknown,
        .checkpoint_mismatch, .runtime_busy, .runtime_refresh_required, .runtime_unavailable, .session_capacity, .restore_rejected, .binding_epoch_exhausted, .candidate_cleanup_failed => .internal,
    };
}

pub fn finishRecovery(self: *Runtime, task: *task_state.Task, job: *recovery_job.Job, settling: *Settling) void {
    // Pending/unknown history owns every possible witness. Main must
    // resolve it, or transfer the barrier to Control during shutdown;
    // Control declines all retirement while shutting down.
    std.debug.assert(job.binding_commit != .pending and job.binding_commit != .outcome_unknown);
    if (job.attempt.checkpoint) |record| retireUnusedRecoveryCheckpoint(self, task, record, settling);
    if (job.outcome == .baseline) retireUnusedRecoveryCheckpoint(self, task, job.outcome.baseline, settling);
    if (job.rebind) |*rebind| {
        if (rebind.baseline) |record| retireUnusedRecoveryCheckpoint(self, task, record, settling);
        if (rebind.projected_model) |value| {
            settling.leaves.operation.release.releaseProjectionBytes(value.len);
            self.allocator.free(value);
            rebind.projected_model = null;
        }
        if (task.runtime.parked_capabilities == null) if (task.runtime.restore_catalog) |*snapshot| {
            settling.leaves.operation.release.releaseProjectionBytes(snapshot.projected_bytes);
            snapshot.deinit();
            task.runtime.restore_catalog = null;
        };
    }
    const continuation = job.continuation_source_id;
    const original_epoch = job.attempt.binding_epoch;
    const continued = job.rebind != null and job.rebind.?.phase == .restoring_target and
        task.runtime.executionConst() != null and
        task.runtime.executionConst().?.execution_generation == job.attempt.target_execution_generation;
    const attempt_id = job.attempt.attempt_id;
    const mode: RecoveryMode = if (job.attempt.checkpoint != null) .checkpoint else .fresh;
    const rebind_failure = if (job.rebind) |rebind| rebind.failure else null;
    const log_cause = job.log_cause;
    // One that has an original goes back to it, and tells of both in one.
    const has_original = if (job.rebind) |rebind| rebind.original_execution != null else false;
    const job_declined = if (has_original) null else job.declined;
    const shared_answer: ?task_state.sharing.Answer = if (job.attempt.saved_session == .none) null else job.answered orelse .failed;
    const session_state: enum { target, original_restored, existing, detached, closing } = if (task.runtime.hasAttachedSession())
        if (job.rebind) |rebind| switch (rebind.phase) {
            .restoring_target => .target,
            .restoring_original => .original_restored,
            else => .existing,
        } else .target
    else if (task.runtime.hasClosingSession() and !task.runtime.discarding_restore) .closing else .detached;
    const started_ms = job.log_started_ms;
    // The intent the attempt was for: a rebind's target, not the original
    // its failure restored.
    const attempt_revision = if (job.rebind) |rebind| rebind.selection_revision else job.attempt.execution.model_intent_revision;
    task.runtime.restore_job = null;
    task.runtime.active_operation = .none;
    if (shared_answer) |answer| task.sharing_answer = if (session_state == .target) .done else answer;
    if (!job.deinit()) {
        self.recovery_poisoned = true;
        task.runtime.last_restore_failure = .candidate_cleanup_failed;
    }
    // A failed attempt ends here (a rebind's before its target was
    // confirmed, or a restore's). The messages that waited through it keep
    // their place, and none asks for a restore to this intent again: the
    // failed attempt is never retried unasked.
    if (task.runtime.last_restore_failure != null or rebind_failure != null) for (task.input_submissions.items) |*record| {
        if (record.state == .waiting) record.restore_failed_revision = attempt_revision;
    };
    if (self.log_sink) |sink| {
        const product_failure = task.runtime.last_restore_failure orelse rebind_failure;
        const cause: recovery_job.LogCause = if (product_failure == .candidate_cleanup_failed)
            .{ .failure = .candidate_cleanup_failed }
        else if (log_cause != .none)
            log_cause
        else if (product_failure) |reason|
            .fromFailure(reason)
        else
            .none;
        const failure: ?recovery_job.Failure = switch (cause) {
            .failure => |reason| reason,
            .cancelled => .cancelled,
            .none, .authority_changed => null,
        };
        // Something worse that came after it is told as ever.
        const declined = if (cause == .failure and failure == .restore_rejected) job_declined else null;
        const origin: ?log.Origin = if (cause == .authority_changed) .user else if (failure) |reason| failureOrigin(reason, declined) else null;
        const usable = if (task.runtime.attachedConst()) |attached| attached.health == .available and !self.recovery_poisoned and failure != .candidate_cleanup_failed else false;
        const outcome: enum { recovered, cancelled, invalidated, recovery_required, rolled_back, failed } = switch (cause) {
            .cancelled => .cancelled,
            .authority_changed => if (session_state == .detached) .recovery_required else .invalidated,
            .failure => if (usable and session_state == .original_restored) .rolled_back else .failed,
            .none => if (session_state == .detached) .recovery_required else .recovered,
        };
        const level: log.Level = if (cause == .failure) failureLevel(declined, usable) else .info;
        sink.record(level, .@"task.recovery_finished", .{
            .session_state = session_state,
            .recovery_poisoned = self.recovery_poisoned,
            .authority_changed = cause == .authority_changed,
            .task_id = task.durable.id,
            .attempt_seq = attempt_id,
            .mode = mode,
            .outcome = outcome,
            .failure = failure,
            .declined = declined,
            .origin = origin,
            .duration_ms = self.log_clock.elapsed(started_ms),
        });
    }
    if (continuation) |source_id| {
        const source = task_state.findRun(task.durable.runs, source_id) orelse unreachable;
        if (!source.input_continuation_pending) return;
        if (!continued or task.runtime.last_restore_failure != null) {
            _ = self.cancelInputContinuation(task.durable.id, source_id, .admission_failed);
        } else if (source.input_continuation_binding_epoch != original_epoch) {
            _ = self.cancelInputContinuation(task.durable.id, source_id, .binding_changed);
        } else {
            // Only the successful, explicitly owned transaction can move
            // this pending batch to the new binding. It has not been sent.
            source.input_continuation_binding_epoch = task.durable.binding_epoch;
            source.noteProjectionChange();
        }
    }
}

pub fn enqueueRecovery(job: *recovery_job.Job, executor: ExecutorPort) void {
    job.outcome = .none;
    job.state.store(.queued, .release);
    executor.enqueue(job, job, recovery_job.Job.execute, recovery_job.Job.cancelQueued) catch |err| {
        job.outcome = .{ .failure = if (err == error.QueueFull) .runtime_busy else .runtime_unavailable };
        job.state.store(.completed, .release);
    };
}

pub fn beginOriginalRestore(self: *Runtime, task: *task_state.Task, job: *recovery_job.Job, settling: *Settling) void {
    const rebind = &job.rebind.?;
    if (rebind.original_execution == null or !rebind.original_execution.?.owned or !refreshCapabilities(job, settling)) {
        finishRecovery(self, task, job, settling);
        return;
    }
    const authority = settling.authority(task, job);
    if (authority.shutting_down or !authority.workspace_authority_exact or !authority.automatic_owner_exact) {
        finishRecovery(self, task, job, settling);
        return;
    }
    job.credential = &.{};
    job.attempt.execution.deinit();
    job.attempt.execution = rebind.original_execution.?.take();
    job.credential = job.attempt.execution.projectedSecret();
    self.allocator.free(job.attempt.task_model);
    job.attempt.task_model = rebind.original_model.?;
    rebind.original_model = null;
    job.attempt.protocol = job.attempt.execution.protocol;
    job.attempt.source_execution_generation = task.durable.execution_generation;
    job.attempt.target_execution_generation = job.attempt.execution.execution_generation;
    job.attempt.binding_epoch = task.durable.binding_epoch;
    job.attempt.checkpoint.?.anchor.binding_epoch = task.durable.binding_epoch;
    rebind.phase = .restoring_original;
    job.binding_commit = .not_started;
    job.cancellation.store(false, .release);
    enqueueRecovery(job, settling.leaves.operation.executor);
}

pub fn startRebindCloseWorker(self: *Runtime, task: *task_state.Task, notifier: task_execution.Notifier, retrying: bool) std.Thread.SpawnError!void {
    if (@import("builtin").is_test) {
        if (self.test_rebind_close_start_failure) |err| {
            self.test_rebind_close_start_failure = null;
            return err;
        }
    }
    return startCloseWorker(self.close_threads, task, notifier, retrying);
}

/// Brings what the Task recorded in line with the Conversation a Session was
/// restored with, whose last turn is `last_run_id`. Restoring the
/// same checkpoint again changes nothing further, so a crash on either side
/// of the write does no harm.
pub fn adoptConversationNumbering(task: *task_state.Task, numbering: task_agent_session.ConversationNumbering, last_run_id: u64) bool {
    var changed = task.durable.compact_boundary != numbering.boundary;
    // Somebody else may have compacted it: what the binding names was not.
    if (changed and task.shared_boundary_before == null and task_policy.opensShared(task)) task.shared_boundary_before = task.durable.compact_boundary;
    task.durable.compact_boundary = numbering.boundary;
    // The turns this checkpoint does not hold are gone from the Conversation,
    // and the numbers they had go to whatever is sent next. A lost turn now
    // comes after everything restored, unless what preceded it is all still
    // there: then its own position is still the place before it.
    const end = numbering.message_count +| 1;
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        if (!lostByRestore(run, last_run_id)) continue;
        const position = run.conversation_position orelse continue;
        if (position == end) continue;
        const kept = position < end and for (task.durable.runs) |*other| {
            const earlier = &(other.* orelse continue);
            if (earlier.id < run.id and lostByRestore(earlier, last_run_id) and
                (earlier.conversation_position orelse continue) < position) break false;
        } else true;
        if (kept) continue;
        run.conversation_position = end;
        run.noteProjectionChange();
        changed = true;
    }
    return changed;
}

fn lostByRestore(run: *const task_state.RunRecord, last_run_id: u64) bool {
    return run.coverage == .excluded and run.id > last_run_id;
}

/// Advances preparation on the composition thread. Core export/restore,
/// history confirmation and close each retain their existing worker owner.
pub fn syncRebindPreparation(self: *Runtime, task: *task_state.Task, job: *recovery_job.Job, settling: *Settling) enum { waiting, advanced, finished, candidate, write } {
    const rebind = &job.rebind.?;
    switch (rebind.phase) {
        .exporting_baseline => {
            if (job.outcome == .baseline) {
                if (task.runtime.executionConst()) |execution| if (execution.modelRef()) |model|
                    keepContext(self.allocator, task, &job.outcome.baseline, model);
                var duplicate = job.outcome.baseline.clone(self.allocator) catch {
                    task.runtime.last_restore_failure = .checkpoint_io;
                    finishRecovery(self, task, job, settling);
                    return .finished;
                };
                if (job.attempt.checkpoint) |*previous| previous.deinit(self.allocator);
                job.attempt.checkpoint = duplicate;
                duplicate = undefined;
                rebind.baseline = job.outcome.baseline;
                job.outcome = .none;
                rebind.phase = .confirming_baseline;
                return .advanced;
            }
            task.runtime.last_restore_failure = job.failure() orelse .checkpoint_io;
            if (rebind.export_poisoned) if (task.runtime.attached()) |attached| {
                attached.health = .session_poisoned;
            };
            finishRecovery(self, task, job, settling);
            return .finished;
        },
        .confirming_baseline => {
            switch (job.binding_commit) {
                .pending, .outcome_unknown => return .waiting,
                .not_started => {
                    if (job.cancellation.load(.acquire)) {
                        task.runtime.last_restore_failure = .cancelled;
                        finishRecovery(self, task, job, settling);
                        return .finished;
                    }
                    const candidate: task_state.CheckpointCandidate = .{ .record = rebind.baseline.?, .metrics = .{ .chunk_count = 0, .export_duration_ns = 0 } };
                    const overlay = beginCheckpointCoverageOverlay(task, &candidate) orelse {
                        task.runtime.last_restore_failure = .checkpoint_mismatch;
                        finishRecovery(self, task, job, settling);
                        return .finished;
                    };
                    // The writer captures the baseline as if confirmed, for its
                    // confirmed write; settling the write takes it back.
                    self.restore_write = .{ .task_id = task.durable.id, .overlay = .{ .baseline = .{
                        .checkpoint = task.durable.checkpoint,
                        .anchor = task.durable.checkpoint_anchor,
                        .coverage = overlay,
                    } } };
                    task.durable.checkpoint = rebind.baseline;
                    task.durable.checkpoint_anchor = .available;
                    return .write;
                },
                .failed => {
                    task.runtime.last_restore_failure = task.runtime.last_restore_failure orelse .binding_persistence_failed;
                    finishRecovery(self, task, job, settling);
                    return .finished;
                },
                .committed => {
                    const candidate: task_state.CheckpointCandidate = .{ .record = rebind.baseline.?, .metrics = .{ .chunk_count = 0, .export_duration_ns = 0 } };
                    _ = beginCheckpointCoverageOverlay(task, &candidate) orelse unreachable;
                    if (task.durable.checkpoint) |*old| {
                        if (!checkpointIdentityEqual(old.blob, rebind.baseline.?.blob))
                            retireRecoveryCheckpoint(self, settling, old.blob);
                        old.deinit(self.allocator);
                    }
                    task.durable.checkpoint = rebind.baseline;
                    task.durable.checkpoint_anchor = .available;
                    task.durable.checkpoint_attempt = .none;
                    rebind.baseline = null;
                    job.binding_commit = .not_started;
                    const authority = settling.authority(task, job);
                    if (job.cancellation.load(.acquire) or authority.shutting_down or !authority.workspace_authority_exact or
                        !authority.automatic_owner_exact or authority.target_execution != .exact)
                    {
                        job.noteLogCause(if (job.cancellation.load(.acquire) or authority.shutting_down) .cancelled else if (authority.authorityChanged()) .authority_changed else .{ .failure = .restore_rejected });
                        task.runtime.last_restore_failure = if (job.cancellation.load(.acquire)) .cancelled else .restore_rejected;
                        finishRecovery(self, task, job, settling);
                        return .finished;
                    }
                    std.debug.assert(task.runtime.worker_leases.liveCount() == 1);
                    const attached = task.runtime.attached().?;
                    task.runtime.restore_catalog = attached.pinned_catalog;
                    attached.pinned_catalog = null;
                    rebind.phase = .closing_original;
                    startRebindCloseWorker(self, task, settling.leaves.operation.worker.notifier, false) catch {
                        task.runtime.attached().?.pinned_catalog = task.runtime.restore_catalog;
                        task.runtime.restore_catalog = null;
                        task.runtime.last_restore_failure = .runtime_busy;
                        finishRecovery(self, task, job, settling);
                        return .finished;
                    };
                    return .advanced;
                },
            }
        },
        .closing_original, .closing_candidate => {
            if (task.runtime.close_thread != null) return .waiting;
            if (task.runtime.close_failed) {
                if (rebind.phase == .closing_original) if (task.runtime.live()) |live| {
                    live.pinned_catalog = task.runtime.restore_catalog;
                    task.runtime.restore_catalog = null;
                };
                task.runtime.last_restore_failure = .candidate_cleanup_failed;
                finishRecovery(self, task, job, settling);
                return .finished;
            }
            if (task.runtime.attachment != .detached) return .waiting;
            const authority = settling.authority(task, job);
            if (authority.shutting_down) {
                task.runtime.last_restore_failure = .cancelled;
                finishRecovery(self, task, job, settling);
                return .finished;
            }
            if (rebind.phase == .closing_candidate or job.cancellation.load(.acquire) or
                !authority.workspace_authority_exact or !authority.automatic_owner_exact or authority.target_execution != .exact)
            {
                if (job.cancellation.load(.acquire)) {
                    job.noteLogCause(.cancelled);
                } else if (rebind.phase == .closing_original) {
                    job.noteLogCause(if (authority.authorityChanged()) .authority_changed else .{ .failure = .restore_rejected });
                }
                rebind.failure = rebind.failure orelse .restore_rejected;
                beginOriginalRestore(self, task, job, settling);
                return .advanced;
            }
            rebind.phase = .restoring_target;
            enqueueRecovery(job, settling.leaves.operation.executor);
            return .advanced;
        },
        .restoring_target, .restoring_original => {
            if (job.outcome == .candidate) return .candidate;
            task.runtime.last_restore_failure = job.failure() orelse .restore_rejected;
            job.noteLogCause(.fromFailure(task.runtime.last_restore_failure.?));
            if (rebind.phase == .restoring_target) {
                rebind.failure = task.runtime.last_restore_failure;
                beginOriginalRestore(self, task, job, settling);
                return .advanced;
            }
            finishRecovery(self, task, job, settling);
            return .finished;
        },
    }
}

/// One transition of a restore whose job finished, against what the owners
/// answered a moment ago (`settling.check`). The next step reacquires the
/// job: finishing recovery destroys it, and enqueuing transfers its state to
/// a worker until completionReady publishes the result.
fn settleAttempt(self: *Runtime, task: *task_state.Task, settling: *Settling) void {
    {
        const job = task.runtime.restore_job orelse return;
        std.debug.assert(job.completionReady());
        if (job.rebind != null) switch (syncRebindPreparation(self, task, job, settling)) {
            .waiting, .write => return,
            .finished => {
                std.debug.assert(task.runtime.restore_job == null);
                settling.sync.changed = true;
                return;
            },
            .advanced => {
                settling.sync.changed = true;
                return;
            },
            .candidate => {},
        };
        const external = settling.authority(task, job);
        const active_attempt_id: ?u64 = switch (task.runtime.active_operation) {
            .restore => |attempt| attempt.id,
            .none, .run, .compact => null,
        };
        if (job.outcome == .candidate) {
            const rejection: ?recovery_job.Failure = if (job.cancellation.load(.acquire)) .cancelled else job.outcome.candidate.rejection;
            if (rejection) |reason| task.runtime.last_restore_failure = reason;
            const checkpoint_matches = if (job.rebind != null and job.rebind.?.phase == .restoring_original) original: {
                const expected = job.attempt.checkpoint.?;
                const current = task.durable.checkpoint orelse break :original false;
                break :original std.mem.eql(u8, current.session.logical_session_id, expected.session.logical_session_id) and
                    current.session.last_run_id == expected.session.last_run_id and current.session.last_compact_id == expected.session.last_compact_id;
            } else if (job.attempt.checkpoint) |expected|
                if (task.durable.checkpoint) |record|
                    checkpointIdentityEqual(record.blob, expected.blob) and task_policy.checkpointMatchesCurrentHistory(task, record)
                else
                    false
            else
                freshConversationAllowed(task) and
                    task_policy.runHistoryHighWater(task) == job.attempt.run_id_floor and
                    task_policy.compactHistoryHighWater(task) == job.attempt.compact_id_floor and
                    task_policy.uiRequestHistoryHighWater(task) == job.attempt.ui_request_id_floor;
            const allowed = rejection == null and recovery_job.commitAllowed(
                &job.attempt,
                .{
                    .task_id = task.durable.id,
                    .binding_epoch = task.durable.binding_epoch,
                    .workspace_id = task.durable.workspace_id,
                    .workspace_epoch = task.durable.workspace_epoch,
                    .workspace_kind = external.workspace_kind,
                    .workspace_root = external.workspace_root,
                    .source_execution_generation = task.durable.execution_generation,
                    .target_execution_generation = external.target_execution_generation,
                    .task_model = if (job.rebind != null) job.attempt.task_model else task.durable.execution_model,
                    .protocol = if (job.rebind != null) job.attempt.protocol else task.durable.execution_protocol,
                    .active_attempt_id = active_attempt_id,
                    .shutting_down = external.shutting_down,
                    .archived = task.durable.archived,
                    .attachment_detached = task.runtime.attachment == .detached,
                    .checkpoint_matches = checkpoint_matches,
                    .workspace_authority_exact = external.workspace_authority_exact,
                    .automatic_owner_exact = external.automatic_owner_exact,
                    .target_execution_authority_exact = external.target_execution == .exact,
                },
            );
            var install_candidate = allowed;
            const advances_binding = job.attempt.source_execution_generation != job.attempt.target_execution_generation;
            if (advances_binding or job.rebind != null) {
                // Nothing saved is of the epoch before, so nothing waits for
                // the history to hold this one. Its next write does, as for a
                // Task made with its Session.
                if (allowed and job.binding_commit == .not_started and task_policy.beginsAlone(task)) {
                    job.binding_commit = .committed;
                    settling.sync.durable_changed = true;
                }
                switch (job.binding_commit) {
                    .pending, .outcome_unknown => return,
                    .not_started => if (allowed) adoption: {
                        const previous_epoch = task.durable.binding_epoch;
                        // The same function the Session was opened
                        // through, so the epoch it carries and the epoch
                        // installed here cannot be two different numbers.
                        const next_epoch = checkpoint_record.installedBindingEpoch(
                            previous_epoch,
                            advances_binding,
                        ) catch {
                            task.runtime.last_restore_failure = .binding_epoch_exhausted;
                            install_candidate = false;
                            break :adoption;
                        };
                        if (job.outcome.candidate.checkpoint) |*record| if (job.outcome.candidate.execution.modelRef()) |model|
                            keepContext(self.allocator, task, record, model);
                        const previous_checkpoint = task.durable.checkpoint;
                        const previous_model = task.durable.execution_model;
                        const previous_protocol = task.durable.execution_protocol;
                        var checkpoint = job.outcome.candidate.checkpoint;
                        if (checkpoint == null) checkpoint = previous_checkpoint;
                        if (advances_binding) if (checkpoint) |*record| {
                            record.adoptBindingEpoch(previous_epoch, next_epoch) catch {
                                task.runtime.last_restore_failure = .binding_persistence_failed;
                                install_candidate = false;
                                break :adoption;
                            };
                        };
                        // The writer captures the adoption as if confirmed --
                        // binding, epoch, generation and checkpoint anchor in
                        // one transaction -- for its confirmed write;
                        // settling the write takes it back.
                        self.restore_write = .{ .task_id = task.durable.id, .overlay = .{ .adoption = .{
                            .checkpoint = previous_checkpoint,
                            .model = previous_model,
                            .protocol = previous_protocol,
                            .epoch = previous_epoch,
                        } } };
                        task.durable.checkpoint = checkpoint;
                        if (job.rebind) |rebind| {
                            if (rebind.phase == .restoring_target or !std.mem.eql(u8, previous_model, job.attempt.task_model))
                                task.durable.execution_model = rebind.projected_model.?;
                            task.durable.execution_protocol = job.attempt.protocol;
                        }
                        task.durable.execution_generation = job.attempt.target_execution_generation;
                        task.durable.binding_epoch = next_epoch;
                        return;
                    },
                    .committed => {
                        // Durable truth must be adopted even if external
                        // authority became stale after the writer started.
                        std.debug.assert(task.durable.binding_epoch == job.attempt.binding_epoch);
                        std.debug.assert(task.durable.execution_generation == job.attempt.source_execution_generation);
                        const previous_epoch = task.durable.binding_epoch;
                        // The same function the open and the `.not_started`
                        // arm use. `unreachable` is sound here and nowhere
                        // else: the assert above pins this epoch to the
                        // attempt's, and the attempt could not have been
                        // opened at `maxInt` with an advancing binding --
                        // `openSession` refuses that before a Session
                        // exists.
                        const next_epoch = checkpoint_record.installedBindingEpoch(
                            previous_epoch,
                            advances_binding,
                        ) catch unreachable;
                        if (job.rebind) |*rebind| {
                            if (job.outcome.candidate.checkpoint) |value| {
                                var record = value;
                                if (advances_binding) record.adoptBindingEpoch(previous_epoch, next_epoch) catch unreachable;
                                if (task.durable.checkpoint) |*old| {
                                    // The original baseline is still needed
                                    // for a possible rollback. A superseded
                                    // committed target is no longer needed.
                                    const baseline_owned = if (job.attempt.checkpoint) |baseline| checkpointIdentityEqual(old.blob, baseline.blob) else false;
                                    if (!baseline_owned and !checkpointIdentityEqual(old.blob, record.blob))
                                        retireRecoveryCheckpoint(self, settling, old.blob);
                                    old.deinit(self.allocator);
                                }
                                task.durable.checkpoint = record;
                            } else if (advances_binding) if (task.durable.checkpoint) |*record| record.adoptBindingEpoch(previous_epoch, next_epoch) catch unreachable;
                            job.outcome.candidate.checkpoint = null;
                            if (rebind.phase == .restoring_target or !std.mem.eql(u8, task.durable.execution_model, job.attempt.task_model)) {
                                const previous_model = task.durable.execution_model;
                                task.durable.execution_model = rebind.projected_model.?;
                                rebind.projected_model = previous_model;
                            }
                            task.durable.execution_protocol = job.attempt.protocol;
                        } else if (task.durable.checkpoint) |*record| record.adoptBindingEpoch(previous_epoch, next_epoch) catch unreachable;
                        task.durable.binding_epoch = next_epoch;
                        task.durable.execution_generation = job.attempt.target_execution_generation;
                    },
                    .failed => {
                        if (task.runtime.last_restore_failure != .binding_persistence_unknown and task.runtime.last_restore_failure != .cancelled)
                            task.runtime.last_restore_failure = .binding_persistence_failed;
                        install_candidate = false;
                    },
                }
            }
            var candidate = job.takeCandidate().?;
            if (candidate.checkpoint) |*record| {
                retireUnusedRecoveryCheckpoint(self, task, record.*, settling);
                record.deinit(self.allocator);
            }
            if (install_candidate) {
                // Core restores the checkpoint's selection intersected
                // with the one passed in; the next Run replaces it.
                task.runtime.mcp_digest = null;
                task.runtime.credential_update_failed = false;
                task.runtime.credential_failed_generation = 0;
                task.runtime.credential_renewal_deferred = false;
                task.runtime.last_restore_report = candidate.report;
                task.runtime.last_restore_permission = if (candidate.report) |report| .{
                    .restored_rules = if (report.revoked_after_restore) 0 else report.restored_permission_rules,
                    .invalidated_rules = report.invalidated_permission_rules +| (if (report.revoked_after_restore) report.restored_permission_rules else 0),
                } else null;
                var pinned: ?product_skill.catalog.Snapshot = null;
                if (job.rebind != null and job.rebind.?.capabilities != null) {
                    const rebind = &job.rebind.?;
                    pinned = task.runtime.restore_catalog;
                    task.runtime.restore_catalog = null;
                    if (pinned) |*snapshot| for (snapshot.skills) |*skill| {
                        // The one site that keeps the empty default,
                        // because here empty already restricts: a skill
                        // is enabled only if the grant list names it, so
                        // an empty list enables nothing. Unlike the
                        // comparison above, an empty list cannot be
                        // mistaken for an unchanged one.
                        const granted: []const []const u8 = if (rebind.capabilities) |capabilities|
                            if (capabilities.skill) |inputs|
                                if (capabilities.original.agent.borrowSkillRestoreInputs(inputs)) |borrow|
                                    borrow.policy.granted_skill_ids
                                else
                                    &.{}
                            else
                                &.{}
                        else
                            &.{};
                        skill.enabled = skill.enabled and for (granted) |id| {
                            if (std.mem.eql(u8, id, skill.skill_id)) break true;
                        } else false;
                    };
                    if (pinned) |*snapshot| if (candidate.report) |report| if (report.invalidated_skill_authority != 0) {
                        snapshot.health = .degraded;
                    };
                    task.initial_catalog_preparation = .unavailable;
                } else {
                    task.runtime.mcp_authority = null;
                    task.initial_catalog_preparation = .uninitialized;
                }
                task.runtime.attachment = .{ .attached = .{
                    .binding = candidate.takeBinding(),
                    .execution = candidate.takeExecution(),
                    .pinned_catalog = pinned,
                } };
                if (task.runtime.parked_capabilities) |*inputs| {
                    inputs.release() catch {};
                    task.runtime.parked_capabilities = null;
                }
                task.conversation_observation = .{};
                if (task_policy.checkpointContextReading(task)) |reading| if (task.runtime.executionConst().?.modelRef()) |model| {
                    if (reading.model.eql(model)) task.conversation_observation.read(reading.tokens);
                };
                if (adoptConversationNumbering(
                    task,
                    task.runtime.attached().?.binding.numbering,
                    // Nothing of a saved Conversation was lost by opening it.
                    // A checkpoint holds the turns up to its last one, saved
                    // to the shared copy or not.
                    if (job.attempt.saved_session == .open) std.math.maxInt(u64) else if (job.attempt.checkpoint) |record| record.session.last_run_id else 0,
                )) settling.sync.durable_changed = true;
                task.runtime.last_restore_failure = if (job.rebind) |rebind| if (rebind.phase == .restoring_original) rebind.failure else null else null;
            } else {
                // Capture the worker result before cancellation, shutdown
                // or a stale grant can replace it in the product projection.
                if (candidate.rejection) |reason| job.noteLogCause(.fromFailure(reason));
                if (job.binding_commit == .failed or allowed) {
                    job.noteLogCause(.fromFailure(task.runtime.last_restore_failure orelse .restore_rejected));
                } else if (rejection == .cancelled or external.shutting_down) {
                    job.noteLogCause(.cancelled);
                } else if (external.authorityChanged()) {
                    job.noteLogCause(.authority_changed);
                } else if (candidate.rejection == null) {
                    job.noteLogCause(.{ .failure = .restore_rejected });
                }
                std.debug.assert(task.runtime.attachment == .detached);
                self.retireCredential(settling.leaves.operation.release, candidate.execution.projectedSecret());
                job.credential = &.{};
                if (job.rebind) |*rebind| if (rebind.original_credential.ptr == candidate.execution.secret.ptr) {
                    rebind.original_credential = &.{};
                };
                candidate.execution.clearCredential();
                // Handed over below: the close owner never holds the
                // credential, not even for a moment.
                std.debug.assert(candidate.execution.secret.len == 0);
                // Only the ordinary close worker receives this binding.
                // It is never published as an executable attachment.
                task.initial_catalog_preparation = .uninitialized;
                task.runtime.attachment = .{ .attached = .{
                    .binding = candidate.takeBinding(),
                    .execution = candidate.takeExecution(),
                    .pinned_catalog = null,
                    .health = .session_poisoned,
                } };
                std.debug.assert(task.runtime.beginClosing());
                task.runtime.discarding_restore = true;
                task.runtime.close_requested = true;
                if (job.rebind) |*rebind| {
                    rebind.failure = rebind.failure orelse task.runtime.last_restore_failure orelse .restore_rejected;
                    const restore_original = !external.shutting_down and rebind.phase != .restoring_original and
                        rebind.original_execution != null and rebind.original_execution.?.owned;
                    if (restore_original) {
                        rebind.phase = .closing_candidate;
                        task.runtime.close_requested = false;
                        startRebindCloseWorker(self, task, settling.leaves.operation.worker.notifier, true) catch {
                            task.runtime.close_failed = true;
                        };
                        settling.sync.changed = true;
                        return;
                    }
                }
            }
        } else if (job.failure()) |failure| {
            task.runtime.last_restore_failure = failure;
            settling.sync.mcp_refresh_needed = settling.sync.mcp_refresh_needed or
                failure == .runtime_refresh_required;
            switch (failure) {
                .checkpoint_missing => {
                    task.durable.checkpoint_anchor = .blob_missing;
                    settling.sync.durable_changed = true;
                },
                .checkpoint_mismatch => {
                    task.durable.checkpoint_anchor = .blob_mismatch;
                    settling.sync.durable_changed = true;
                },
                .checkpoint_io => {
                    task.durable.checkpoint_attempt = .io_failed;
                    settling.sync.durable_changed = true;
                },
                .candidate_cleanup_failed => self.recovery_poisoned = true,
                else => {},
            }
        }
        finishRecovery(self, task, job, settling);
        settling.sync.changed = true;
    }
}

// ---------------------------------------------------------------- an attempt's result
// A recovery job's completion comes back to Task in Control's lifecycle pass,
// as before (docs/product-architecture.md §1.1), now through the
// protocol: Task asks what the Workspace, Models, Account and the capability
// filters say now (`gather_restore_inputs.recheck`) and takes one transition
// of the job's result against that in `settle`; a rebind's baseline and a
// candidate's adoption ask the history writer for their confirmed write
// (`persist.restore_adoption`). Task settles attempts only when it is lent
// what that takes (`Leaves.settle_restores`), which is the lifecycle pass.

/// A confirmed write the writer is capturing: the state it captures is laid
/// over the Task's durable record from the decision to the write's outcome,
/// one step and one settle of the same pass, and nothing else reads it in
/// between.
pub const RestoreWrite = struct {
    task_id: u64,
    /// What the overlay replaced.
    overlay: union(enum) {
        baseline: struct {
            checkpoint: ?checkpoint_record.Record,
            anchor: task_state.CheckpointAnchor,
            coverage: runtime.CheckpointCoverageOverlay,
        },
        adoption: struct {
            checkpoint: ?checkpoint_record.Record,
            model: []u8,
            protocol: task_state.Protocol,
            epoch: u64,
        },
    },
};

/// What the owners answered for one step of an attempt.
pub const Check = struct {
    answer: protocol.RestoreAuthority,
    filters_taken: bool = false,

    fn filters(self: *const Check) ?RestoreFilters {
        if (self.filters_taken) return null;
        const result = self.answer.filters orelse return null;
        return switch (result) {
            .ready => |value| value,
            .unavailable => null,
        };
    }

    /// The filters become the job's own.
    fn takeFilters(self: *Check) ?RestoreFilters {
        const value = self.filters() orelse return null;
        self.filters_taken = true;
        return value;
    }

    /// Filters no transition took are released.
    fn release(self: *Check, port: agent.RuntimePort) void {
        const value = self.filters() orelse return;
        self.filters_taken = true;
        if (value.skill) |skill| port.releaseSkillRestoreInputs(skill) catch {};
        if (value.mcp) |selection| selection.deinit();
    }
};

/// What settling a step of an attempt uses and reports.
pub const Settling = struct {
    leaves: runtime.Leaves,
    settle: runtime.RestoreSettleLeaves,
    shutting_down: bool = false,
    check: ?Check = null,
    sync: RecoverySync = .{},
    /// The writer could not take the write now: this Task's pass is done,
    /// and the next lifecycle pass asks again.
    pass_done: bool = false,

    /// The job's authority now: what the owners answered, and Task's own
    /// comparisons of its intent and approval revision with the job's.
    pub fn authority(self: *Settling, task: *const task_state.Task, job: *const recovery_job.Job) RecoveryExternalAuthority {
        const check = &self.check.?;
        const answer = check.answer;
        const target: RecoveryExternalAuthority.Execution = if (job.rebind) |*rebind| target: {
            if (rebind.phase != .restoring_original) {
                const intent = task.durable.model_intent orelse break :target .changed;
                if (!(answer.target_current orelse false)) break :target .changed;
                if (task.model_intent_prepared or intent.revision != rebind.selection_revision or
                    !std.mem.eql(u8, intent.source_id, rebind.source_id) or
                    !std.mem.eql(u8, intent.model_id, job.attempt.task_model)) break :target .changed;
            }
            break :target capabilityAuthority(task, rebind, check);
        } else .unavailable;
        return .{
            .workspace_root = answer.workspace.canonical_root,
            .workspace_kind = switch (answer.workspace.kind) {
                .manual => .manual,
                .automatic => .automatic,
            },
            .target_execution_generation = job.attempt.target_execution_generation,
            .shutting_down = answer.shutting_down,
            .workspace_authority_exact = answer.workspace.identity_exact,
            .automatic_owner_exact = answer.workspace.automatic_owner_exact,
            .target_execution = target,
        };
    }
};

/// Whether the job's capabilities still hold: its approval revision, the
/// Account's admission of its provider, and the filters narrowed now from
/// what it captured compared with the ones it restores with.
fn capabilityAuthority(task: *const task_state.Task, rebind: *const recovery_job.Rebind, check: *const Check) RecoveryExternalAuthority.Execution {
    if (task.durable.approval_revision != rebind.approval_revision) return .changed;
    if (!check.answer.provider_authorized) return .changed;
    const capabilities = if (rebind.capabilities) |*value| value else return .exact;
    const current = check.filters() orelse return .unavailable;
    return if (sameRestoreFilters(capabilities, current) catch return .unavailable) .exact else .changed;
}

/// The original configuration restores with the filters narrowed now.
fn refreshCapabilities(job: *recovery_job.Job, settling: *Settling) bool {
    const rebind = &job.rebind.?;
    const capabilities = if (rebind.capabilities) |*value| value else return true;
    const check = if (settling.check) |*value| value else return false;
    const current = check.takeFilters() orelse return false;
    if (capabilities.skill) |value| capabilities.original.agent.releaseSkillRestoreInputs(value) catch {
        capabilities.skill = null;
        if (current.skill) |replacement| capabilities.original.agent.releaseSkillRestoreInputs(replacement) catch {};
        if (current.mcp) |replacement| replacement.deinit();
        return false;
    };
    if (capabilities.mcp) |value| value.deinit();
    capabilities.skill = current.skill;
    capabilities.mcp = current.mcp;
    capabilities.mcp_catalog_generation = current.mcp_catalog_generation;
    return true;
}

/// Whether this step of a rebind reads freshly narrowed filters: where it
/// checks the job's authority (`Settling.authority` compares the job's
/// filters with them) or begins the original restore with them. Exporting
/// the baseline, writing it and the failures that only finish read none.
fn readsFilters(task: *const task_state.Task, job: *const recovery_job.Job) bool {
    const rebind = job.rebind orelse return false;
    return switch (rebind.phase) {
        .exporting_baseline => false,
        .confirming_baseline => job.binding_commit == .committed,
        .closing_original, .closing_candidate => !task.runtime.close_failed,
        .restoring_target => true,
        .restoring_original => job.outcome == .candidate,
    };
}

/// What a step of an attempt asks the owners.
fn recheckRequest(task: *const task_state.Task, job: *recovery_job.Job) protocol.RestoreRecheck {
    const execution = if (job.outcome == .candidate) &job.outcome.candidate.execution else &job.attempt.execution;
    var request: protocol.RestoreRecheck = .{
        .workspace_id = task.durable.workspace_id,
        .workspace_epoch = task.durable.workspace_epoch,
        .metask_provider = std.mem.eql(u8, execution.provider_id, models_contract.metask_source_id),
    };
    const rebind = if (job.rebind) |*value| value else return request;
    if (rebind.phase != .restoring_original) {
        request.check_target = true;
        request.target_source_generation = rebind.source_generation;
        request.target_catalog_generation = rebind.catalog_generation;
        request.target_protocol = job.attempt.protocol;
    }
    if (rebind.capabilities != null and readsFilters(task, job)) {
        const capabilities = &rebind.capabilities.?;
        request.filters = true;
        if (capabilities.original.skill) |skill| {
            request.captured_skill = capabilities.original.agent.cloneSkillRestoreInputs(skill) catch copy: {
                request.copy_failed = true;
                break :copy null;
            };
        }
    }
    return request;
}

fn attemptNeed(self: *Runtime, task: *const task_state.Task, work: protocol.Work) protocol.Step {
    self.protocol_serial +%= 1;
    const ticket: protocol.Ticket = .{ .task_id = task.durable.id, .unit = .recovery, .binding_epoch = task.durable.binding_epoch, .serial = self.protocol_serial };
    self.attempt_awaiting = ticket;
    return .{ .need = .{ .ticket = ticket, .work = work } };
}

/// The next need of a restore whose job finished, or idle while it waits
/// on its worker, the history writer, a Session close or a checkpoint
/// retirement.
pub fn attemptStep(self: *Runtime, task_id: u64, facts: *const protocol.TaskFacts) protocol.Step {
    const task = find(self, task_id) orelse return .idle;
    if (self.restore_write) |write| if (write.task_id == task_id)
        return attemptNeed(self, task, .{ .persist = .restore_adoption });
    const job = task.runtime.restore_job orelse return .idle;
    if (!job.completionReady()) return .idle;
    if (!facts.shutting_down and checkpointRetirementWaiting(task)) return .idle;
    if (job.binding_commit == .pending or job.binding_commit == .outcome_unknown) return .idle;
    if (job.rebind) |rebind| switch (rebind.phase) {
        .closing_original, .closing_candidate => if (task.runtime.close_thread != null or
            (!task.runtime.close_failed and task.runtime.attachment != .detached)) return .idle,
        else => {},
    };
    return attemptNeed(self, task, .{ .gather_restore_inputs = .{ .recheck = recheckRequest(task, job) } });
}

/// Takes what Control did for an attempt's need. Null: the ticket is not an
/// attempt's.
pub fn attemptSettle(self: *Runtime, ticket: protocol.Ticket, outcome: protocol.Outcome, leaves: runtime.Leaves) ?protocol.Settled {
    const awaiting = self.attempt_awaiting orelse return null;
    if (awaiting.serial != ticket.serial) return null;
    self.attempt_awaiting = null;
    var settling: Settling = .{ .leaves = leaves, .settle = leaves.settle_restores.? };
    const task = find(self, ticket.task_id).?;
    const restoring = task.runtime.restore_job != null;
    switch (outcome) {
        .restore_inputs => |result| switch (result) {
            .checked => |answer| {
                settling.check = .{ .answer = answer };
                settling.shutting_down = answer.shutting_down;
                if (task.runtime.restore_job != null) settleAttempt(self, task, &settling);
                settling.check.?.release(leaves.recovery.?.agent_runtime);
            },
            .ready, .refused => unreachable,
        },
        .persist => |result| settleWrite(self, task, result, &settling),
        else => unreachable,
    }
    // The attempt's lease was the Task's last: its ended Runs give back their
    // frozen effects and scrub credentials in this pass, as the lifecycle
    // pass's own sweep would, also when it settles after that sweep (a
    // rebind's close settled in it) and during shutdown, where no later wake
    // runs.
    if (restoring and task.runtime.restore_job == null) self.releaseQuiescentRunEffects(leaves.operation.release);
    var count: usize = 0;
    if (settling.sync.mcp_refresh_needed) {
        self.settled_effects[0] = .recover_expired_mcp_catalog;
        count = 1;
    }
    return .{
        .changes = .{ .durable = settling.sync.durable_changed },
        .published = settling.sync.changed,
        .pass_done = settling.pass_done,
        .effects = self.settled_effects[0..count],
    };
}

/// The writer's answer for a restore's confirmed write: the overlay comes
/// off, and the write is the job's, queued on Task's approval lane when the
/// writer captured it.
fn settleWrite(self: *Runtime, task: *task_state.Task, result: protocol.PersistResult, settling: *Settling) void {
    const write = self.restore_write.?;
    self.restore_write = null;
    std.debug.assert(write.task_id == task.durable.id);
    const job = task.runtime.restore_job.?;
    switch (write.overlay) {
        .baseline => |saved| {
            task.durable.checkpoint = saved.checkpoint;
            task.durable.checkpoint_anchor = saved.anchor;
            rollbackCheckpointCoverageOverlay(task, saved.coverage);
        },
        .adoption => |saved| {
            task.durable.execution_generation = job.attempt.source_execution_generation;
            task.durable.binding_epoch = saved.epoch;
            task.durable.checkpoint = saved.checkpoint;
            task.durable.execution_model = saved.model;
            task.durable.execution_protocol = saved.protocol;
        },
    }
    switch (result) {
        .committed => job.binding_commit = .committed,
        .failed => job.binding_commit = .failed,
        // A busy writer or a full approval lane: ask again next pass.
        .writer_busy => settling.pass_done = true,
        .capture => |candidate| {
            var input: approval_job.HistoryInput = .{ .candidate = candidate };
            queueRecoveryHistory(self, task.durable.id, input, settling.settle.persistence, settling.settle.approval_executor, settling.settle.approval_notifier) catch |err| {
                input.deinit();
                if (err == error.TaskBusy or err == error.QueueFull)
                    settling.pass_done = true
                else
                    job.binding_commit = .failed;
            };
        },
    }
    if (job.binding_commit != .not_started) settling.sync.changed = true;
}

/// What a stale restore outcome carries back is released.
pub fn releaseAttemptOutcome(outcome: protocol.Outcome, port: ?agent.RuntimePort) void {
    switch (outcome) {
        .restore_inputs => |result| releaseRestoreInputs(result, port),
        .persist => |result| switch (result) {
            .capture => |candidate| {
                var input: approval_job.HistoryInput = .{ .candidate = candidate };
                input.deinit();
            },
            else => {},
        },
        else => {},
    }
}

// ---------------------------------------------------------------- admission
// A restore's one admission (docs/product-architecture.md §4.6): the checks the restore and rebind entries made in Control, here,
// with what other owners hold coming in as facts and needs. A queued
// message, a continuation and a compaction run it inside their own
// admission; the user's restore and an approval change's run it as a
// command.

/// Who asks for a restore. It decides which checks apply and what a
/// refusal is reported as.
pub const RestoreOrigin = union(enum) {
    /// The user's explicit restore.
    user,
    /// A queued message whose Session has to come back first.
    queued,
    /// An approval change's restore, at its revision. The change takes
    /// how it ends (`approval.settleRestore`).
    approval: u64,
    /// A Run's rebind to the Task's intent, with the candidate its binding
    /// need resolved: a message's or an explicit Run's (no source), a
    /// continuation's (its source Run) or a compaction's. Only the rebind's
    /// own checks apply. A message's and an explicit Run's ask MCP first
    /// (`asks_mcp`), as the restore entries did for every rebind but a
    /// continuation's.
    rebind: struct {
        candidate: models_contract.OwnedSourceCandidate,
        continuation_source_id: ?u64 = null,
        asks_mcp: bool = false,
    },
};

/// How a restore's admission ended: the attempt it started, or the refusal
/// as its origin reports it.
pub const RestoreEnd = union(enum) { started: u64, refused: anyerror };

pub const RestoreAdmission = struct {
    task_id: u64,
    binding_epoch: u64,
    origin: Origin,
    stage: Stage,
    plan: Runtime.BindingPlan = .keep,
    candidate: ?models_contract.OwnedSourceCandidate = null,
    detached: bool = false,

    pub const Origin = union(enum) {
        user,
        queued,
        approval: u64,
        rebind: struct { continuation_source_id: ?u64, asks_mcp: bool },
    };

    pub const Stage = enum {
        /// The restore entry's checks, then the binding plan.
        entry,
        /// Waiting for the candidate of the Task's intent.
        binding,
        /// A detached Task's runtime admission, then the plan's verdict.
        detached,
        /// The rebind's own checks and the capture of what it restores with.
        rebind,
        /// Waiting for the Workspace binding, filters and generation.
        inputs,
    };

    pub fn init(task_id: u64, binding_epoch: u64, origin: RestoreOrigin) RestoreAdmission {
        return switch (origin) {
            .user => .{ .task_id = task_id, .binding_epoch = binding_epoch, .origin = .user, .stage = .entry },
            .queued => .{ .task_id = task_id, .binding_epoch = binding_epoch, .origin = .queued, .stage = .entry },
            .approval => |revision| .{ .task_id = task_id, .binding_epoch = binding_epoch, .origin = .{ .approval = revision }, .stage = .entry },
            .rebind => |rebind| .{
                .task_id = task_id,
                .binding_epoch = binding_epoch,
                .origin = .{ .rebind = .{ .continuation_source_id = rebind.continuation_source_id, .asks_mcp = rebind.asks_mcp } },
                .stage = .rebind,
                .plan = .rebind,
                .candidate = rebind.candidate,
            },
        };
    }

    pub fn deinit(self: *RestoreAdmission) void {
        if (self.candidate) |*candidate| candidate.deinit();
        self.candidate = null;
    }

    fn approvalRevision(self: *const RestoreAdmission) ?u64 {
        return switch (self.origin) {
            .approval => |revision| revision,
            else => null,
        };
    }

    /// A queued message's restore, and a message's or an explicit Run's
    /// rebind, ask MCP first whether it holds restores back, and report it as
    /// MCP's own refusal: a queued message waits on it (D3).
    fn asksMcp(self: *const RestoreAdmission) bool {
        return switch (self.origin) {
            .queued => true,
            .rebind => |rebind| rebind.asks_mcp,
            else => false,
        };
    }

    /// What a refusal of this admission is reported as. The user's restore,
    /// and a queued message's that goes through it, report MCP holding
    /// restores back as unavailable.
    fn refusal(self: *const RestoreAdmission, err: anyerror) anyerror {
        return switch (self.origin) {
            .user, .queued => userRestoreRefusal(err),
            .approval, .rebind => err,
        };
    }
};

pub const RestoreStep = union(enum) {
    need: protocol.Work,
    ended: RestoreEnd,
};

/// What the user's restore reports for a refusal: MCP holding restores back
/// is unavailable to them.
pub fn userRestoreRefusal(err: anyerror) anyerror {
    return switch (err) {
        error.McpRestoreBusy => error.RecoveryUnavailable,
        else => err,
    };
}

/// What a restore refusal is for an approval change: it waits on a Session
/// close underway or on MCP's apply, and fails otherwise.
pub fn approvalRestoreOutcome(err: anyerror, pending_close: ?u64) Runtime.ApprovalRecoveryOutcome {
    return switch (err) {
        error.SessionReleasing => if (pending_close) |blocking_id|
            .{ .waiting = .{ .session_close = blocking_id } }
        else
            .failed,
        error.McpRestoreBusy => .{ .waiting = .mcp_apply },
        else => .failed,
    };
}

/// Why the user's restore is refused before any lifecycle pass.
pub const UserRestoreBlock = error{ ExecutorShuttingDown, TaskPersistenceOutcomeUnknown };

/// The user's restore is refused before any lifecycle pass when Product
/// is shutting down or the Task's intent is not yet confirmed.
pub fn userRestoreBlocker(self: *const Runtime, task_id: u64, shutting_down: bool) ?UserRestoreBlock {
    if (shutting_down) return error.ExecutorShuttingDown;
    const task = findConst(self, task_id) orelse return null;
    if (task.model_intent_prepared) return error.TaskPersistenceOutcomeUnknown;
    return null;
}

/// The Runtime is full: the Task collection yields an idle Session of
/// another Task when the history writer lets it detach one, and the restore
/// asks again later.
fn sessionPressure(self: *Runtime, except_task_id: u64, facts: *const protocol.TaskFacts, leaves: runtime.Leaves, published: *bool) anyerror {
    if (facts.checkpoint_detach_open and facts.authority.checkpoint_store_ready) {
        const started = self.releaseIdleSession(except_task_id, leaves.operation.worker.notifier) catch |err| return err;
        if (started) {
            published.* = true;
            return error.SessionReleasing;
        }
    }
    const blockers = self.sessionCloseBlockers();
    if (blockers.closing != null) return error.SessionReleasing;
    if (blockers.close_failed != null) return error.SessionReleaseFailed;
    return error.SessionCapacity;
}

/// The next need of a restore's admission, or how it ends.
pub fn restoreStep(self: *Runtime, admission: *RestoreAdmission, facts: *const protocol.TaskFacts, leaves: runtime.Leaves, published: *bool) RestoreStep {
    const task_id = admission.task_id;
    while (true) switch (admission.stage) {
        .entry => {
            if (admission.asksMcp() and runtimeAdmission(facts.authority) == .busy)
                return .{ .ended = .{ .refused = error.McpRestoreBusy } };
            switch (admission.origin) {
                .user, .queued => if (userRestoreBlocker(self, task_id, facts.shutting_down)) |err|
                    return .{ .ended = .{ .refused = admission.refusal(err) } },
                else => {},
            }
            admission.detached = restoreAdmissionDetached(self, task_id) catch |err|
                return .{ .ended = .{ .refused = admission.refusal(err) } };
            admission.plan = self.bindingPlan(task_id, facts.binding orelse .{ .authorized = false });
            switch (admission.plan) {
                .blocked => |reason| return .{ .ended = .{ .refused = admission.refusal(switch (reason) {
                    .unknown_task => error.UnknownTask,
                    .intent_unconfirmed => error.TaskPersistenceOutcomeUnknown,
                    .authorization, .model_unavailable => error.ExecutionUnavailable,
                }) } },
                .keep => admission.stage = .detached,
                .renew, .set_model, .rebind, .restore => {
                    admission.stage = .binding;
                    return .{ .need = .{ .resolve_binding = .{} } };
                },
            }
        },
        .binding => unreachable,
        .detached => {
            if (admission.detached) {
                _ = recoveryStartFacts(self, task_id, admission.binding_epoch, facts.authority) catch |err| return .{ .ended = .{
                    .refused = admission.refusal(if (err == error.SessionCapacity) sessionPressure(self, task_id, facts, leaves, published) else err),
                } };
                switch (facts.authority.restore_capacity.admission) {
                    .available => {},
                    .capacity_reached => return .{ .ended = .{ .refused = admission.refusal(sessionPressure(self, task_id, facts, leaves, published)) } },
                    .mcp_busy => return .{ .ended = .{ .refused = admission.refusal(error.McpRestoreBusy) } },
                    .unavailable => return .{ .ended = .{ .refused = admission.refusal(error.RecoveryUnavailable) } },
                }
            }
            switch (admission.plan) {
                .rebind, .restore => admission.stage = .rebind,
                .keep, .renew, .set_model, .blocked => return .{ .ended = .{ .refused = admission.refusal(error.RecoveryUnavailable) } },
            }
        },
        .rebind => {
            if (admission.asksMcp() and admission.origin == .rebind and runtimeAdmission(facts.authority) == .busy)
                return .{ .ended = .{ .refused = error.McpRestoreBusy } };
            const rebind = modelRebindFacts(self, task_id) catch |err| return .{ .ended = .{ .refused = admission.refusal(err) } };
            if (rebind.attached) if (find(self, task_id)) |task| if (holding.holds(task)) {
                published.* = true;
                return .{ .ended = .{ .refused = holding.reopenForModel(task, leaves.operation.worker.notifier) } };
            };
            if (!rebind.attached) {
                _ = recoveryStartFacts(self, task_id, admission.binding_epoch, facts.authority) catch |err| return .{ .ended = .{
                    .refused = admission.refusal(if (err == error.McpRestoreBusy and admission.approvalRevision() == null) error.RecoveryUnavailable else err),
                } };
            } else if (!facts.checkpoint_detach_open or !facts.authority.checkpoint_store_ready) {
                return .{ .ended = .{ .refused = admission.refusal(error.RecoveryUnavailable) } };
            }
            if (!rebind.has_model_intent) return .{ .ended = .{ .refused = admission.refusal(error.RecoveryUnavailable) } };
            const captured = captureModelRebindInputs(self, task_id) catch |err| return .{ .ended = .{ .refused = admission.refusal(err) } };
            const candidate = admission.candidate.?;
            admission.candidate = null;
            admission.stage = .inputs;
            return .{ .need = .{ .gather_restore_inputs = .{ .admit = .{
                .candidate = candidate,
                .captured = captured,
                .workspace_id = rebind.workspace_id,
                .workspace_epoch = rebind.workspace_epoch,
                .source_execution_generation = rebind.execution_generation,
                .recheck_mcp = admission.asksMcp(),
            } } } };
        },
        .inputs => unreachable,
    };
}

/// Takes what Control did for a restore's need. Null: the admission goes
/// on with its next step.
pub fn restoreSettle(self: *Runtime, admission: *RestoreAdmission, outcome: protocol.Outcome, leaves: runtime.Leaves, published: *bool) ?RestoreEnd {
    const task_id = admission.task_id;
    switch (admission.stage) {
        .binding => switch (outcome.binding) {
            .refused => |err| return .{ .refused = admission.refusal(err) },
            .candidate => |result| {
                admission.candidate = result.value;
                const adoption = model_binding.adoptCandidate(self, task_id, admission.plan, admission.candidate.?.input(), leaves.operation) catch |err|
                    return .{ .refused = admission.refusal(err) };
                if (adoption == .keep) {
                    admission.candidate.?.deinit();
                    admission.candidate = null;
                    admission.plan = .keep;
                }
                admission.stage = .detached;
                return null;
            },
        },
        .inputs => switch (outcome.restore_inputs) {
            .refused => |err| return .{ .refused = if (err == error.McpRestoreBusy and admission.asksMcp()) err else admission.refusal(err) },
            .ready => |ready| {
                var inputs = ready;
                defer inputs.candidate.deinit();
                var capabilities = inputs.capabilities;
                defer if (capabilities) |*value| value.deinit() catch {};
                const recovery = leaves.recovery.?;
                const checkpoint = leaves.operation.worker.checkpoint;
                const execution = inputs.candidate.input();
                const attempt = startRecovery(self, task_id, .{
                    .expected_binding_epoch = admission.binding_epoch,
                    .workspace_id = inputs.workspace.id,
                    .workspace_epoch = (findConst(self, task_id) orelse return .{ .refused = admission.refusal(error.UnknownTask) }).durable.workspace_epoch,
                    .workspace_root = inputs.workspace.canonical_root,
                    .canonical_user_home = inputs.canonical_user_home,
                    .workspace_trust = switch (inputs.workspace.trust) {
                        .explicitly_trusted => .explicitly_trusted,
                        .temporary => .temporary,
                    },
                    .workspace_kind = switch (inputs.workspace.kind) {
                        .manual => .manual,
                        .automatic => .automatic,
                    },
                    .execution = .{ .execution_generation = inputs.execution_generation, .target = execution.target, .api_key = execution.api_key },
                    .source_generation = execution.source_generation,
                    .credential_generation = execution.credential_generation,
                    .continuation_source_id = switch (admission.origin) {
                        .rebind => |rebind| rebind.continuation_source_id,
                        else => null,
                    },
                    .approval_revision = admission.approvalRevision(),
                    .agent_runtime = recovery.agent_runtime,
                    .io = recovery.io,
                    .durable_budget = recovery.durable_budget,
                    .checkpoint_store = checkpoint.store,
                    .checkpoint_store_health = checkpoint.store_health,
                    .checkpoint_limits = checkpoint.limits,
                    .notifier = leaves.operation.worker.notifier,
                    .executor = leaves.operation.executor,
                    .rebind = .{
                        .source_id = inputs.authority.source_id,
                        .selection_revision = inputs.authority.selection_revision,
                        .catalog_generation = inputs.authority.catalog_generation,
                        .capabilities = if (capabilities != null) &capabilities else null,
                        .text = leaves.operation.text,
                    },
                }) catch |err| return .{ .refused = admission.refusal(err) };
                published.* = true;
                return .{ .started = attempt };
            },
            .checked => unreachable,
        },
        .entry, .detached, .rebind => unreachable,
    }
}

/// What a restore's outcome carries back when its ticket is stale.
/// What gathered or rechecked inputs hand back when no one takes them. A
/// recheck's narrowed Skill inputs go back to the Agent that narrowed them.
pub fn releaseRestoreInputs(result: protocol.RestoreInputsResult, port: ?agent.RuntimePort) void {
    switch (result) {
        .ready => |ready| {
            var inputs = ready;
            inputs.candidate.deinit();
            if (inputs.capabilities) |*capabilities| capabilities.deinit() catch {};
        },
        .refused => {},
        .checked => |answer| {
            var check: Check = .{ .answer = answer };
            if (port) |value| check.release(value);
        },
    }
}

// ------------------------------------------------------------ the command

/// The user's restore, a compaction's rebind or an approval change's
/// restore, admitted by the driver in one go.
pub const CommandRestore = struct {
    admission: RestoreAdmission,
    awaiting: ?protocol.Ticket = null,
};

pub fn requestRestore(self: *Runtime, task_id: u64, expected_binding_epoch: u64, origin: RestoreOrigin) void {
    std.debug.assert(self.restore_command == null);
    // An approval change's restore leaves the commands' result alone.
    if (origin != .approval) self.command_result = null;
    self.restore_command = .{ .admission = RestoreAdmission.init(task_id, expected_binding_epoch, origin) };
}

pub fn commandStep(self: *Runtime, command: *CommandRestore, facts: *const protocol.TaskFacts, leaves: runtime.Leaves) protocol.Step {
    std.debug.assert(command.awaiting == null);
    var published = false;
    switch (restoreStep(self, &command.admission, facts, leaves, &published)) {
        .need => |work| {
            self.protocol_serial +%= 1;
            const epoch = if (findConst(self, command.admission.task_id)) |task| task.durable.binding_epoch else 0;
            const ticket: protocol.Ticket = .{ .task_id = command.admission.task_id, .unit = .recovery, .binding_epoch = epoch, .serial = self.protocol_serial };
            command.awaiting = ticket;
            return .{ .need = .{ .ticket = ticket, .work = work } };
        },
        .ended => |end| {
            // An approval change's restore ends the change's step whatever
            // came of it.
            const for_approval = command.admission.origin == .approval;
            endCommand(self, end);
            // A refusal publishes nothing unless a yielded Session did.
            return if (published or for_approval) .{ .progressed = .{ .pass_done = true } } else .idle;
        },
    }
}

pub fn commandSettle(self: *Runtime, ticket: protocol.Ticket, outcome: protocol.Outcome, leaves: runtime.Leaves) ?protocol.Settled {
    const command = if (self.restore_command) |*value| value else return null;
    const awaiting = command.awaiting orelse return null;
    if (awaiting.serial != ticket.serial) return null;
    command.awaiting = null;
    var published = false;
    const end = restoreSettle(self, &command.admission, outcome, leaves, &published) orelse return .{ .published = published };
    const for_approval = command.admission.origin == .approval;
    endCommand(self, end);
    return .{ .published = published or for_approval, .pass_done = true };
}

fn endCommand(self: *Runtime, end: RestoreEnd) void {
    var command = self.restore_command.?;
    command.admission.deinit();
    self.restore_command = null;
    const result: runtime.CommandResult = switch (end) {
        .started => |attempt| .{ .started = attempt },
        .refused => |err| .{ .failed = err },
    };
    // An approval change's restore is the change's, not a command's.
    switch (command.admission.origin) {
        .approval => approval.settleRestore(self, command.admission.task_id, approvalRecoveryOutcome(self, result)),
        .user, .queued, .rebind => self.command_result = result,
    }
}

/// What an approval change's restore came to, for the change.
pub fn approvalRecoveryOutcome(self: *const Runtime, end: runtime.CommandResult) Runtime.ApprovalRecoveryOutcome {
    return switch (end) {
        .started => .started,
        .failed => |err| approvalRestoreOutcome(err, if (err == error.SessionReleasing) self.sessionCloseBlockers().closing else null),
        .published_then_failed => unreachable,
    };
}

pub fn exportRecoveryCheckpoint(job: *recovery_job.Job, access: *task_agent_session.Access, model: []const u8) recovery_job.ExportOutcome {
    const rebind = &job.rebind.?;
    var work: approval_job.CheckpointWork = .{
        .access = access.*,
        .store = job.store.?,
        .store_health = rebind.store_health.?,
        .limits = job.checkpoint_limits,
        .task_id = job.attempt.task_id,
        .binding_epoch = job.attempt.binding_epoch,
        .approval_revision = rebind.approval_revision,
        .last_run_id = rebind.last_run_id,
        .last_compact_id = rebind.last_compact_id,
        .model = model,
        .expected_mode = job.attempt.permission_mode,
        .target_mode = job.attempt.permission_mode,
        .mutate = false,
    };
    return switch (approval_job.exportCheckpoint(job.allocator, &job.cancellation, &work)) {
        .checkpoint => |record| .{ .checkpoint = record },
        .failure => |failure| .{ .failure = .{ .reason = switch (failure.reason) {
            .cancelled => .cancelled,
            .busy => .runtime_busy,
            else => .checkpoint_io,
        }, .poisoned = failure.restore_required } },
        .none, .history, .retired => unreachable,
    };
}
