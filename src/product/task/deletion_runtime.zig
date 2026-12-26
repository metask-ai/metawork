//! Task deletion (docs/product-architecture.md §2.2): the
//! deletion intent and the pass that advances it to the record's removal.
//! The state machine itself is task/deletion.zig.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const checkpoint_record = @import("product_task_checkpoint_record");
const task_state = @import("product_task_state");
const task_policy = @import("product_task_policy");
const task_deletion = @import("product_task_deletion");
const task_execution = @import("product_task_execution");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const find = runtime.findTask;
const findConst = runtime.findTaskConst;
const OperationEffects = runtime.OperationEffects;
const Leaves = runtime.Leaves;
const protocol = @import("protocol.zig");
const office_request = @import("office_request.zig");
const shared_changes = @import("shared_changes.zig");
const beginDetach = @import("session.zig").beginDetach;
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
    if (!shared_changes.mayDelete(task)) return error.TaskBusy;
    task.runtime.permission_review.invalidate();
    task.deletion = .deleting;
    shared_changes.noteDeletionRequested(task);
    office_request.withdraw(task);
    _ = self.cancelWaitingInputs(task_id, .continuation_cancelled, .all);
    _ = self.cancelInputContinuation(task_id, null, .continuation_cancelled);
    return true;
}

/// One step of a Task's deletion in the deletion pass: the next effect
/// task/deletion.zig decides. Releasing the Session is Task's own detach; the
/// record leaves the collection before history is written without it, and
/// `settle` destroys it once the write committed or puts it back.
pub fn step(self: *Runtime, task_id: u64, facts: *const protocol.TaskFacts, leaves: Leaves) protocol.Step {
    const slot = self.findIndex(task_id) orelse return .idle;
    const task = self.tasks[slot].?;
    // A record that is written back as it was found cannot be marked or go.
    if (task.deletion != .deleting or task.read_only_history != null) return .idle;
    const session: task_deletion.Session = if (task.runtime.hasAttachedSession())
        .attached
    else if (task.runtime.hasClosingSession())
        if (task.runtime.close_failed) .retryable_close_failure else .closing
    else
        .detached;
    const decision = task_deletion.decide(task.deletion, .{
        .checkpoint_pending = facts.removal.checkpoint_store_available and
            task.runtime.worker_leases.hasLive(),
        // A requested close may still be waiting for worker leases;
        // deletion must not issue a second detach in that interval.
        .close_operation_running = sessionState(task) == .closing,
        .unfinalized_terminal_events = task_state.hasUnfinalizedTerminalEvents(task),
        .session = session,
        .has_live_workers = task.runtime.worker_leases.hasLive(),
        .shared = shared_changes.deletionFacts(task),
    });
    switch (decision) {
        .wait => return .idle,
        .cancel_checkpoint => {
            cancelTaskCheckpoints(task);
            return .{ .progressed = .{ .pass_done = true } };
        },
        .release_session => {
            _ = beginDetach(self, task_id, leaves.operation) catch |err| {
                task.deletion = .failed;
                return .{ .progressed = .{ .pass_done = true, .removal = .{ .changed = true, .failed = .{ .task_id = task_id, .err = err } } } };
            };
            return .{ .progressed = .{ .pass_done = true, .removal = .{ .changed = true } } };
        },
        .commit_deletion_mark => {
            self.removal_serial += 1;
            task.durable.shared.binding().?.deleting = true;
            return .{ .need = .{
                .ticket = .{ .task_id = task_id, .unit = .deletion, .binding_epoch = task.durable.binding_epoch, .serial = self.removal_serial },
                .work = .commit_deletion_mark,
            } };
        },
        .commit_record_deletion => {
            if (!facts.removal.quiescent) return .idle;
            std.debug.assert(self.held_removal == null);
            self.removal_serial += 1;
            self.held_removal = .{ .slot = slot, .task = task, .serial = self.removal_serial };
            self.tasks[slot] = null;
            return .{ .need = .{
                .ticket = .{ .task_id = task_id, .unit = .deletion, .binding_epoch = task.durable.binding_epoch, .serial = self.removal_serial },
                .work = .{ .commit_removal = .{ .workspace_id = task.durable.workspace_id } },
            } };
        },
    }
}

/// What the history write without a deleting Task's record came to. Only a
/// committed write removes the record; the blobs and references it owned go
/// as leaf effects after.
pub fn settle(self: *Runtime, ticket: protocol.Ticket, outcome: protocol.Outcome, leaves: Leaves) protocol.Settled {
    if (outcome == .deletion_mark) return settleMark(self, ticket, outcome.deletion_mark);
    const held = self.held_removal.?;
    std.debug.assert(held.serial == ticket.serial and held.task.durable.id == ticket.task_id);
    self.held_removal = null;
    switch (outcome.removal) {
        // Nothing was written; the record waits for a later pass.
        .writer_busy => {
            self.tasks[held.slot] = held.task;
            return .{ .pass_done = true };
        },
        .committed => {
            const owns_storage = self.ownsTaskStorage(ticket.task_id);
            // What AgentCore kept beside the shared copy goes by the same id.
            const session_id = if (held.task.durable.shared.bindingConst()) |binding|
                binding.session_id
            else if (held.task.durable.checkpoint) |record|
                checkpoint_record.parseSessionId(record.session.logical_session_id)
            else
                null;
            deinitTask(self, held.task, leaves.operation.release);
            self.allocator.destroy(held.task);
            self.noteSearchChange();
            var count: usize = 0;
            self.settled_effects[count] = .{ .task_removed = .{ .session_id = session_id } };
            count += 1;
            if (owns_storage) {
                self.settled_effects[count] = .delete_task_storage;
                count += 1;
            }
            return .{ .pass_done = true, .removal = .{ .changed = true }, .effects = self.settled_effects[0..count] };
        },
        .failed, .outcome_unknown => |failure| {
            self.tasks[held.slot] = held.task;
            held.task.deletion = .failed;
            return .{ .pass_done = true, .removal = .{ .changed = true, .failed = .{
                .task_id = ticket.task_id,
                .write = if (failure == .failed) .failed else .outcome_unknown,
            } } };
        },
    }
}

/// What the history write with a deleting Task's mark came to. The shared
/// copy is touched only once it is known to have committed.
fn settleMark(self: *Runtime, ticket: protocol.Ticket, result: protocol.RemovalResult) protocol.Settled {
    const task = find(self, ticket.task_id) orelse return .{ .pass_done = true };
    const binding = task.durable.shared.binding() orelse return .{ .pass_done = true };
    std.debug.assert(ticket.serial == self.removal_serial and task.deletion == .deleting);
    switch (result) {
        .committed => {
            task.shared_progress.deletion = .marked;
            return .{ .pass_done = true, .removal = .{ .changed = true } };
        },
        // Written again on a later pass: nothing depends on it yet.
        .writer_busy => {
            binding.deleting = false;
            return .{ .pass_done = true };
        },
        // It may be there. Once the writer has read back, it is written again.
        .outcome_unknown => return .{ .pass_done = true },
        .failed => {
            binding.deleting = false;
            task.deletion = .failed;
            return .{ .pass_done = true, .removal = .{ .changed = true, .failed = .{ .task_id = ticket.task_id, .write = .failed } } };
        },
    }
}
