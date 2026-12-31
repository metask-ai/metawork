//! Carries out what a Task's shared conversation asks for
//! (docs/product-architecture.md, "共享会话"). Task decides, in
//! `Runtime.stepSharing`; here each action goes to whoever can do it, and its
//! outcome comes back as the next event.
//!
//! `send` is the only way an event reaches the state, so an action is never
//! lost between the two. A Task that shares nothing never gets here.

const std = @import("std");
const Runtime = @import("runtime.zig").Runtime;
const product_task = @import("metawork_product_task");
const task_driver = @import("task_driver.zig");
const shared_watch = @import("shared_watch.zig");
const sharing = product_task.sharing;

const Event = sharing.Event;
const Action = sharing.Action;

/// Events that carrying out one event's actions may give rise to at once.
/// Each action answers with at most one, and an answer that fails leads to
/// `look` at the latest.
const max_immediate = 32;

/// Goes through what is due for shared conversations: answers that came in,
/// a restore that opens one, and the message that waits for it. On every
/// lifecycle pass and every second of the watch's timer, on the main thread.
pub fn advance(self: *Runtime) void {
    if (self.shutting_down) return;
    var last: u64 = 0;
    while (self.task_runtime.nextSharedTask(last)) |task_id| : (last = task_id) {
        // Opened now, it would fail, and give back the message that waits.
        if (self.workspace.checking(self.task_runtime.taskWorkspaceId(task_id) orelse continue, self.task_runtime.taskWorkspaceEpoch(task_id) orelse continue)) continue;
        // Each answer leads to at most a few more that are known at once.
        for (0..max_immediate) |_| switch (self.task_runtime.takeSharingDue(task_id, nowMs(self))) {
            .none => break,
            .event => |event| {
                _ = send(self, task_id, event);
                // From now on others are told that it can be handed over, and
                // not that this version cannot, whatever it does first.
                if (event == .open_answered and event.open_answered == .done) self.shared_holder.announce(self, task_id);
            },
            .record_id => if (!recordId(self, task_id)) break,
            .open => open(self, task_id),
            .commit => if (!commit(self, task_id)) break,
            .leave => switch (leave(self, task_id)) {
                .left => _ = send(self, task_id, .unshared),
                .later => break,
                .stays => {},
            },
        };
        closeOffscreenViewer(self, task_id);
    }
}

/// The only reconciliation point for a viewer that has finished its work
/// while nobody has its Task on screen. Sending unviewed changes the role to
/// closed, so the nested send cannot meet this condition again.
fn closeOffscreenViewer(self: *Runtime, task_id: u64) void {
    const entry = self.shared_watch.entries.getPtr(task_id);
    const observing = if (entry) |watching| watching.looking or watching.settling_look or watching.look_again else false;
    if (self.shared_watch.screen != task_id and !observing and self.task_runtime.sharedViewerMayClose(task_id))
        shared_watch.leave(self, task_id);
}

/// Opens the conversation through the Task's ordinary restore. Task policy
/// names the saved session, so a restore nobody asked for here opens none.
fn open(self: *Runtime, task_id: u64) void {
    const epoch = self.task_runtime.taskBindingEpoch(task_id) orelse return;
    const err = switch (task_driver.driveRestore(self, task_id, epoch, .user)) {
        // How it ended comes back through `takeSharingDue`.
        .started => return,
        .failed => |err| err,
        .published_then_failed => |failure| failure.err,
    };
    _ = send(self, task_id, .{ .open_answered = switch (err) {
        error.RestoreBusy, error.TaskBusy, error.SessionReleasing => .busy,
        else => .failed,
    } });
}

/// Has the history take the id of the session the first message is about to
/// make, where it was busy when the Task was created. False while it still is,
/// or while nobody can tell what became of a write: the next pass asks again.
/// To go on alone would not help then, no Task's message does before that is
/// known. Only where the history cannot take the id does the Task go on alone.
fn recordId(self: *Runtime, task_id: u64) bool {
    if (self.history_writer.commitIfConfigured(.required)) |_| {
        self.task_runtime.noteSharedIdRecorded(task_id);
    } else |err| switch (err) {
        error.TaskBusy, error.TaskPersistenceOutcomeUnknown => return false,
        else => _ = send(self, task_id, .{ .open_answered = .not_recorded }),
    }
    return true;
}

/// Writes the adoption. False while the outcome is open: the writer is busy,
/// or reading back what it could not tell. The next pass asks again.
fn commit(self: *Runtime, task_id: u64) bool {
    // An approval change waits for this conversation to be open, so its own turn
    // at the history is no reason to wait here.
    const committed = if (self.history_writer.commitIfConfigured(.required)) |_| true else |err| switch (err) {
        error.TaskBusy, error.TaskPersistenceOutcomeUnknown => return false,
        else => false,
    };
    self.task_runtime.finishSharedCommit(task_id);
    _ = send(self, task_id, .{ .adopted = committed });
    return true;
}

/// Has the history take that the Task leaves its shared copy, whose checkpoint
/// it has by now. Only then it has left: before, a start finds a Task that is
/// still shared, and the copy has everything. `later` while the outcome is open,
/// as in `commit`; no message opens the conversation until then.
fn leave(self: *Runtime, task_id: u64) sharing.machine.Leaving {
    const binding = self.task_runtime.beginLeavingShared(task_id) orelse return .stays;
    if (self.history_writer.commitIfConfigured(.required)) |_| {
        self.task_runtime.finishLeavingShared(task_id, binding, .left);
        return .left;
    } else |err| switch (err) {
        error.TaskBusy, error.TaskPersistenceOutcomeUnknown => {
            self.task_runtime.finishLeavingShared(task_id, binding, .later);
            // It may be there. What is true until then is written after it.
            if (err == error.TaskPersistenceOutcomeUnknown) self.history_writer.noteDurableChange();
            return .later;
        },
        else => {
            self.task_runtime.finishLeavingShared(task_id, binding, .stays);
            return .stays;
        },
    }
}

/// Tells the Task what happened and carries out what follows. On the main
/// thread. True when the Task shares a conversation.
pub fn send(self: *Runtime, task_id: u64, event: Event) bool {
    var queue: [max_immediate]Event = undefined;
    queue[0] = event;
    var len: usize = 1;
    var next: usize = 0;
    while (next < len) : (next += 1) {
        const actions = self.task_runtime.stepSharing(task_id, queue[next], nowMs(self)) orelse {
            shared_watch.arm(self);
            return next != 0;
        };
        const opened: ?sharing.facts.Answer = if (queue[next] == .open_answered) queue[next].open_answered else null;
        if (opened == .done) shared_watch.noteOpened(self, true);
        for (actions.slice()) |action| {
            if (action == .stop_sharing and opened == .directory_missing) shared_watch.noteOpened(self, false);
            const answer = perform(self, task_id, action) orelse continue;
            if (len == queue.len) {
                _ = unhandled(self, task_id, action);
                continue;
            }
            queue[len] = answer;
            len += 1;
        }
    }
    closeOffscreenViewer(self, task_id);
    shared_watch.publish(self, task_id);
    shared_watch.arm(self);
    return true;
}

/// The clock every deadline of a shared conversation runs on. It stands still
/// while the machine sleeps, so nothing expires unseen.
pub fn nowMs(self: *const Runtime) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(self.io, .awake).nanoseconds, std.time.ns_per_ms));
}

/// Carries out one action. An action whose outcome is known at once returns
/// it; the others answer later, through `send`.
fn perform(self: *Runtime, task_id: u64, action: Action) ?Event {
    switch (action) {
        // Watching.
        .look => {
            shared_watch.look(self, task_id);
            return null;
        },
        .read => return if (shared_watch.read(self, task_id)) null else refusal(action),
        .write_request => return if (shared_watch.handoff(self, task_id, null)) null else refusal(action),
        .withdraw_request => |id| {
            _ = shared_watch.handoff(self, task_id, id);
            return null;
        },
        // Holding.
        .announce => self.shared_holder.announce(self, task_id),
        .decline => |decline| return self.shared_holder.answer(self, task_id, .{ .decline = .{ .id = decline.id, .reason = switch (decline.reason) {
            .host_queue => .host_queue,
            .host_busy => .host_busy,
        } } }),
        .prepare_yield => |request| return self.shared_holder.answer(self, task_id, .{ .prepare_yield = request }),
        .close_session => |content_id| return self.shared_holder.close(self, task_id, if (content_id) |*id| id.slice() else null),
        .abort_yield => return self.shared_holder.answer(self, task_id, .abort_yield),
        .destroy_session => return self.shared_holder.close(self, task_id, null),
        .note_wakeups_ended => |count| self.task_runtime.noteSharedWakeupsEnded(task_id, count),
        .note_unsaved => {
            if (self.log_sink) |sink| sink.record(.warn, .@"task.shared_copy_unsaved", .{ .task_id = task_id, .origin = .environment });
            if (self.task_runtime.markSharedUnsaved(task_id)) self.history_writer.noteDurableChange();
        },
        // Opening.
        .prepare_open => |how| return .{ .open_planned = shared_watch.planOpening(self, task_id, how.from_copy) orelse return null },
        .open_session => |how| self.task_runtime.openSharedAt(task_id, nowMs(self) + how.after_ms),
        .confirm_synced => |shown| {
            // Before AgentCore repairs or adds anything: then it names MetaWork.
            self.task_runtime.noteSharedWriter(task_id, shared_watch.writerOf(self, task_id));
            self.task_runtime.startSharedConfirm(task_id, shown, self.agent_runtime.*) catch return refusal(action);
        },
        .adopt => |how| self.task_runtime.startSharedAdoption(task_id, how.way, how.shown, self.agent_runtime.*) catch return refusal(action),
        // The queue goes on by itself: `sharedInputWaits` no longer holds it.
        .send_message => {},
        .return_message => |message| self.task_runtime.returnSharedMessages(task_id, message.to),
        // The next Run exports one. Until then the stored checkpoint is
        // refused as superseded, and the conversation opens from disk.
        .export_checkpoint => {},
        // Without the binding the message goes on as in an unshared Task.
        .stop_sharing => {
            self.task_runtime.giveUpSharing(task_id);
            self.history_writer.commitProjection();
        },
        .note_from_copy => self.task_runtime.noteSharedFromCopy(task_id),
        .leave_sharing => |let_go_as| if (self.task_runtime.leaveLargeCopy(task_id, let_go_as) and leave(self, task_id) == .left) return .unshared,
    }
    return null;
}

/// Nobody carries this action out. That is a defect, and it is said, not
/// passed over.
fn unhandled(self: *Runtime, task_id: u64, action: Action) ?Event {
    if (self.log_sink) |sink| sink.record(.@"error", .@"task.sharing_action_unhandled", .{
        .task_id = task_id,
        .action = std.meta.activeTag(action),
        .origin = .internal,
    });
    return refusal(action);
}

/// The answer that leaves the conversation as it is on disk and the Task
/// read-only: what was asked for did not happen. Null when nothing waits for
/// an answer, or when only the truth may be told: a Session that was not
/// destroyed is still held.
fn refusal(action: Action) ?Event {
    return switch (action) {
        .read => .read_failed,
        .write_request => .{ .takeover_answered = .{ .refused = .failed } },
        .prepare_open => .{ .open_planned = .not_shared },
        .open_session => .{ .open_answered = .failed },
        .confirm_synced => .{ .confirm_answered = .{ .failed = .failed } },
        .adopt => .{ .adopted = false },
        .prepare_yield => .{ .yield_answered = .{ .failed = .failed } },
        .close_session => .{ .release_failed = .{ .usable = true } },
        .look,
        .withdraw_request,
        .send_message,
        .return_message,
        .export_checkpoint,
        .stop_sharing,
        .leave_sharing,
        .announce,
        .decline,
        .abort_yield,
        .destroy_session,
        .note_wakeups_ended,
        .note_unsaved,
        .note_from_copy,
        => null,
    };
}

test "an action nobody carries out never ends in a Task that may write" {
    const machine = sharing.machine;
    // A free conversation, and a message for it.
    var state: sharing.State = .closed;
    _ = sharing.step(&state, .viewed, 0);
    _ = sharing.step(&state, .{ .observed = .not_created }, 0);
    var event: Event = .{ .open = 7 };
    var returned: usize = 0;
    for (0..max_immediate) |_| {
        const actions = sharing.step(&state, event, 0);
        var answer: ?Event = null;
        for (actions.slice()) |action| {
            if (action == .return_message) returned += 1;
            answer = refusal(action) orelse answer;
        }
        event = answer orelse break;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(state == .viewer);
    try std.testing.expectEqual(null, state.viewer.opening);
    try std.testing.expectEqual(1, returned);
    try std.testing.expectEqual(machine.Code.free, sharing.codeOf(state));
}
