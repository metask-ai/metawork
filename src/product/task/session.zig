//! A Task's Session release (docs/product-architecture.md §4.6): detaching it, releasing an idle one under pressure, and releasing
//! a Workspace's Sessions when it is removed.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const task_state = @import("product_task_state");
const task_policy = @import("product_task_policy");
const task_deletion = @import("product_task_deletion");
const task_execution = @import("product_task_execution");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const task_permission = @import("permission.zig");
const holding = @import("holding.zig");
const failUiRequestIdentityCollision = runtime.failUiRequestIdentityCollision;
const pushUiRecord = runtime.pushUiRecord;
const closeReady = runtime.closeReady;
const requestRunTermination = runtime.requestRunTermination;
const ensureCancellationHistory = runtime.ensureCancellationHistory;
const prepareCancelledUiRecord = runtime.prepareCancelledUiRecord;
const startCloseWorker = runtime.startCloseWorker;
const cancelCompactRecord = runtime.cancelCompactRecord;
const canRetryFailedSessionClose = runtime.canRetryFailedSessionClose;
const idleSessionReleasable = runtime.idleSessionReleasable;
const find = runtime.findTask;
const findConst = runtime.findTaskConst;
const OperationEffects = runtime.OperationEffects;
const CloseError = runtime.CloseError;

/// Pressure release uses the ordinary close owner, but never cancels work.
/// The caller retries admission after completion; no operation is replayed.
pub fn releaseIdleSession(self: *Runtime, except_task_id: ?u64, notifier: task_execution.Notifier) (agent.Error || std.mem.Allocator.Error || std.Thread.SpawnError)!bool {
    if (self.sessionCloseBlockers().closing != null) return false;
    var candidate: ?*task_state.Task = null;
    for (self.tasks) |*entry| {
        const task = entry.* orelse continue;
        if (except_task_id == task.durable.id or !idleSessionReleasable(task) or task.runtime.let_go_refused) continue;
        if (candidate == null or task.durable.recent_order < candidate.?.durable.recent_order)
            candidate = task;
    }
    const task = candidate orelse return false;
    if (holding.holds(task)) {
        holding.requestLetGo(task, .capacity, notifier);
        return true;
    }
    var access = try task.runtime.acquireAccess();
    const capabilities = access.captureRestoreInputs() catch |err| {
        access.deinit();
        return err;
    };
    access.deinit();
    task.runtime.parked_capabilities = capabilities;
    const attached = task.runtime.attached().?;
    task.runtime.restore_catalog = attached.pinned_catalog;
    attached.pinned_catalog = null;
    startCloseWorker(self.close_threads, task, notifier, false) catch |err| {
        task.runtime.attached().?.pinned_catalog = task.runtime.restore_catalog;
        task.runtime.restore_catalog = null;
        task.runtime.parked_capabilities.?.release() catch {};
        task.runtime.parked_capabilities = null;
        return err;
    };
    return true;
}

pub fn retryFailedSessionClose(self: *Runtime, task_id: u64, expected_binding_epoch: u64, effects: OperationEffects) CloseError!bool {
    const task = find(self, task_id) orelse return false;
    if (task.durable.binding_epoch != expected_binding_epoch or !canRetryFailedSessionClose(task)) return false;
    return self.beginDetach(task_id, effects);
}

pub fn beginDetach(
    self: *Runtime,
    task_id: u64,
    effects: OperationEffects,
) CloseError!bool {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (task.runtime.close_requested or task.runtime.close_thread != null)
        return error.CloseInProgress;
    const retrying = task.runtime.close_failed and
        task.runtime.hasClosingSession();
    if (task.runtime.live() == null) return false;
    _ = self.cancelInputContinuation(task_id, null, .continuation_cancelled);
    if (task.runtime.active_operation == .compact) {
        const compact_id = switch (task.runtime.active_operation) {
            .compact => |id| id,
            else => unreachable,
        };
        const compact = task_state.findCompact(
            task.durable.compacts,
            compact_id,
        ) orelse return error.NoSuchCompact;
        _ = try cancelCompactRecord(
            task,
            compact,
            .session_close,
            effects,
        );
    }
    var observation_access = task.runtime.acquireAccess() catch null;
    defer if (observation_access) |*access| access.deinit();
    const cancelled_ui = if (task.runtime.pending_ui_request_id != 0 and
        observation_access != null)
        prepareCancelledUiRecord(
            self,
            task,
            &observation_access.?,
            task.runtime.active_run_id,
            if (task_state.findRun(
                task.durable.runs,
                task.runtime.active_run_id,
            )) |run_record|
                run_record.redactionSecrets()
            else if (task.runtime.execution()) |execution|
                &.{execution.projectedSecret()}
            else
                &.{},
        )
    else
        null;
    try ensureCancellationHistory(self.allocator, task, cancelled_ui);
    if (task_state.findRun(
        task.durable.runs,
        task.runtime.active_run_id,
    )) |run_record| {
        const dispatch = requestRunTermination(self.log_sink, task.durable.id, run_record, .session_close, task.run_phases.current(run_record.id, self.log_clock.now()));
        if (effects.executor.cancel(run_record)) {
            run_record.terminal_observed = true;
        } else if (task_policy.dispatchedControlStale(dispatch)) {
            std.debug.panic(
                "active Task Run {d} published a stale RunControl",
                .{run_record.id},
            );
        }
    }
    task.runtime.cancel_requested = task.runtime.active_operation == .run;
    if (task_state.findRun(
        task.durable.runs,
        task.runtime.active_run_id,
    )) |run_record| {
        if (!task_state.isTerminalPhase(task_state.runPhase(run_record)))
            _ = task_state.setActivePhase(run_record, .stopping);
    }
    task.runtime.close_requested = true;
    task.runtime.permission_review.invalidate();
    if (closeReady(task))
        try startCloseWorker(self.close_threads, task, effects.worker.notifier, retrying);
    if (cancelled_ui) |record| switch (pushUiRecord(task, record)) {
        .inserted => task_permission.recordPermissionAnswer(self, task.durable.id, &record),
        .already_resolved => {},
        .identity_collision => if (observation_access) |*access|
            failUiRequestIdentityCollision(task, access, record.run_id),
    };
    return true;
}

pub fn releaseWorkspaceSessions(
    self: *Runtime,
    workspace_id: u64,
    effects: OperationEffects,
) bool {
    for (self.tasks) |*entry| {
        const task = entry.* orelse continue;
        if (task.durable.workspace_id != workspace_id) continue;
        _ = self.cancelWaitingInputs(task.durable.id, .workspace_removing, .all);
        _ = self.cancelInputContinuation(task.durable.id, null, .workspace_removing);
        if (!task.runtime.hasAttachedSession()) continue;
        _ = beginDetach(self, task.durable.id, effects) catch return false;
    }
    return true;
}
