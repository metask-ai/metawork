//! Task deletion (docs/plans/product-owner-architecture.md §5.1, S8): the
//! deletion intent and the pass that advances it to the record's removal.
//! The state machine itself is task/deletion.zig.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const task_state = @import("product_task_state");
const task_policy = @import("product_task_policy");
const task_deletion = @import("product_task_deletion");
const task_execution = @import("product_task_execution");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const find = runtime.findTask;
const findConst = runtime.findTaskConst;
const OperationEffects = runtime.OperationEffects;
const DeletionEffects = runtime.DeletionEffects;
const DurableCommit = runtime.DurableCommit;
const ControlError = runtime.ControlError;
const sessionState = runtime.sessionState;
const deleteBlocker = runtime.deleteBlocker;
const cancelTaskCheckpoints = runtime.cancelTaskCheckpoints;
const deinitTask = runtime.deinitTask;

pub const DeletionError = error{
    TaskBusy,
    UnknownTask,
    TaskReadOnly,
    TaskPersistenceFailed,
    TaskPersistenceOutcomeUnknown,
};

pub const DeletionSync = struct {
    changed: bool = false,
    failed_task_id: ?u64 = null,
    failed_commit: ?DurableCommit = null,
};

pub const DeletionStart = union(enum) { unchanged, requested, stop_failed: ControlError };

pub fn beginDeletion(self: *Runtime, task_id: u64, effects: OperationEffects) DeletionError!DeletionStart {
    if (!try requestDeletion(self, task_id)) return .unchanged;
    self.stopOperation(task_id, effects) catch |err| {
        find(self, task_id).?.deletion = .failed;
        return .{ .stop_failed = err };
    };
    return .requested;
}

pub fn requestDeletion(self: *Runtime, task_id: u64) DeletionError!bool {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (deleteBlocker(task)) |blocker| switch (blocker) {
        .history_read_only => return error.TaskReadOnly,
        .deleting => return false,
        else => return error.TaskBusy,
    };
    task.runtime.permission_review.invalidate();
    task.deletion = .deleting;
    _ = self.cancelWaitingInputs(task_id, .continuation_cancelled, .all);
    _ = self.cancelInputContinuation(task_id, null, .continuation_cancelled);
    return true;
}

/// Advances accepted Task deletion intents. The Runtime owns the state
/// machine and removes the Task candidate before the shared history commit;
/// composition may remove an automatic Workspace in that same callback.
pub fn syncDeletions(
    self: *Runtime,
    checkpoint_store_available: bool,
    effects: DeletionEffects,
) DeletionSync {
    var result: DeletionSync = .{};
    for (self.tasks) |*entry| {
        const task = entry.* orelse continue;
        if (task.deletion != .deleting) continue;
        const session: task_deletion.Session = if (task.runtime.hasAttachedSession())
            .attached
        else if (task.runtime.hasClosingSession())
            if (task.runtime.close_failed) .retryable_close_failure else .closing
        else
            .detached;
        const decision = task_deletion.decide(task.deletion, .{
            .checkpoint_pending = checkpoint_store_available and
                task.runtime.worker_leases.hasLive(),
            // A requested close may still be waiting for worker leases;
            // deletion must not issue a second detach in that interval.
            .close_operation_running = sessionState(task) == .closing,
            .unfinalized_terminal_events = task_state.hasUnfinalizedTerminalEvents(task),
            .session = session,
            .has_live_workers = task.runtime.worker_leases.hasLive(),
        });
        switch (decision) {
            .wait => {},
            .cancel_checkpoint => cancelTaskCheckpoints(task),
            .release_session => switch (effects.releaseSession(task.durable.id)) {
                .unchanged, .started => result.changed = true,
                .failed => {
                    task.deletion = .failed;
                    result.changed = true;
                    result.failed_task_id = task.durable.id;
                },
            },
            .commit_record_deletion => {
                if (effects.resources_quiescent_fn) |quiescent|
                    if (!quiescent(effects.context, task.durable.id, task.durable.workspace_id)) continue;
                const task_id = task.durable.id;
                const workspace_id = task.durable.workspace_id;
                const removed = task;
                entry.* = null;
                const commit = effects.commitWithoutTask(workspace_id) catch {
                    entry.* = removed;
                    continue;
                };
                switch (commit) {
                    .committed => {
                        if (effects.task_deleted_fn) |deleted| deleted(effects.context, task_id);
                        if (self.ownsTaskStorage(task_id)) {
                            effects.deleteCheckpointTask(task_id);
                            effects.deleteFileChangeTask(task_id);
                            effects.deleteAttachmentTask(task_id);
                        }
                        deinitTask(self, removed, effects.release);
                        self.allocator.destroy(removed);
                        self.noteSearchChange();
                        result.changed = true;
                    },
                    .failed => {
                        entry.* = removed;
                        entry.*.?.deletion = .failed;
                        result.changed = true;
                        result.failed_task_id = task_id;
                        result.failed_commit = .failed;
                    },
                    .outcome_unknown => {
                        entry.* = removed;
                        entry.*.?.deletion = .failed;
                        result.changed = true;
                        result.failed_task_id = task_id;
                        result.failed_commit = .outcome_unknown;
                    },
                }
            },
        }
    }
    return result;
}
