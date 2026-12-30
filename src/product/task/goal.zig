//! The goal a Task works toward by itself (docs/product-architecture.md
//! §2.2): which message sets one, when its next round begins and why it stops.
//! It lives in memory only; after a restart there is none.
//!
//! A round is a Run no message of the user's began. It takes the queue's way
//! into the Conversation as a record of its own kind, which nobody sees,
//! resends, returns to a draft or stores: what would do that to a message
//! withdraws the round and stops the goal.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const task_state = @import("product_task_state");
const task_policy = @import("product_task_policy");
const input_queue = @import("input_queue.zig");
const office_request = @import("office_request.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Task = task_state.Task;
const Goal = task_state.Goal;

/// A waiting message or round became `run_id`. A message that sets a goal
/// replaces the one there was; a round counts from here.
pub fn begun(self: *Runtime, task: *Task, run_id: u64, record: *const task_state.InputSubmission) void {
    const input = (record.payload orelse return).input;
    if (input == .goal) {
        task.goal.?.rounds += 1;
        return;
    }
    const objective = Goal.setBy(input) orelse return;
    end(self, task);
    task.goal = .{ .run_id = run_id, .objective = self.allocator.dupe(u8, objective) catch return, .judged_run_id = run_id - 1 };
}

/// Judges the Runs that ended since the last pass, the user's own included,
/// and begins the next round once nothing else is left to do. Whether
/// anything changed.
pub fn advanceAll(self: *Runtime, now_unix_ms: ?u64) bool {
    var changed = false;
    for (self.tasks) |entry| if (entry) |task| {
        changed = advance(self, task, now_unix_ms) or changed;
    };
    return changed;
}

fn advance(self: *Runtime, task: *Task, now_unix_ms: ?u64) bool {
    const goal = if (task.goal) |*value| value else return false;
    if (goal.stopped != null) return false;
    if (!runtime.acceptsOrdinaryInput(task)) return stop(self, task, .paused);
    // In order, before what waits: a later Run must not hide how this one went.
    while (firstAfter(task, goal.judged_run_id)) |run| {
        if (!settled(task, run)) return false;
        goal.judged_run_id = run.id;
        if (stopAfter(task, run)) |reason| return stop(self, task, reason);
    }
    // The user's messages go first, and so does what they added to a Run.
    if (!idle(task)) return false;
    const last = task_state.findRun(task.durable.runs, goal.judged_run_id) orelse return false;
    if (last.input_continuation_failure != null) return stop(self, task, .unfinished);
    if (last.input == .goal and !usedTool(last)) return stop(self, task, .no_action);
    if (goal.rounds >= Goal.max_rounds) return stop(self, task, .limit);
    queueRound(self, task, last, now_unix_ms) catch return stop(self, task, .unfinished);
    return true;
}

fn idle(task: *const Task) bool {
    return task.runtime.active_operation == .none and !runtime.hasWaitingInputs(task) and runtime.inputContinuationSlot(task) == null;
}

fn firstAfter(task: *const Task, run_id: u64) ?*const task_state.RunRecord {
    var first: ?*const task_state.RunRecord = null;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.id > run_id and (first == null or run.id < first.?.id)) first = run;
    };
    return first;
}

fn lastBefore(task: *const Task, run_id: u64) ?*const task_state.RunRecord {
    var last: ?*const task_state.RunRecord = null;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.id < run_id and (last == null or run.id > last.?.id)) last = run;
    };
    return last;
}

/// Nothing about this Run changes any more, whether its turn was saved
/// included.
fn settled(task: *const Task, run: *const task_state.RunRecord) bool {
    if (task_state.productTerminalFacts(run) == null or !run.terminal_observed or !run.event_stream_finalized) return false;
    return run.id != task_policy.runHistoryHighWater(task) or !task.runtime.worker_leases.hasLive();
}

fn stopAfter(task: *const Task, run: *const task_state.RunRecord) ?Goal.Stop {
    const terminal = task_state.productTerminalFacts(run).?;
    if (terminal.cause == .user_cancel) return .paused;
    if (terminal.outcome != .completed) return .unfinished;
    for (task.durable.ui_history) |*slot| if (slot.*) |*record| {
        if (record.run_id == run.id and record.isDenial() and record.answered_by == .user) return .unfinished;
    };
    // Nobody can tell whether the model has what the user added.
    for (run.additional_inputs) |*entry| if (entry.*) |*record| if (record.state == .unknown) return .unfinished;
    for (run.leftMediaJobs()) |*job| if (!job.lost) return .pending;
    if (run.background_commands == .own or office_request.standsFor(task, run.id)) return .pending;
    // Core saves nothing while a command runs, so a server an earlier Run
    // started keeps the turn in the live Session only, where it is safe to go
    // on from. Any other turn that was not saved may be lost to the next.
    const kept = run.coverage == .covered or run.shared_copy == .saved or
        (run.coverage == .pending and run.background_commands == .earlier);
    return if (kept) null else .unfinished;
}

fn usedTool(run: *const task_state.RunRecord) bool {
    for (run.tools) |tool| if (tool != null) return true;
    return false;
}

fn queueRound(self: *Runtime, task: *Task, last: *task_state.RunRecord, now_unix_ms: ?u64) !void {
    var submission: task_state.Submission = .{
        .operation_id_len = 0,
        .received_at_unix_ms = now_unix_ms,
        .presentation_order = try runtime.takeRunPresentationOrder(task, last),
        .anchor_run_id = last.id,
        .after_output_count = last.outputPartCount(),
    };
    submission.operation_id_len = @intCast((try std.fmt.bufPrint(&submission.operation_id, "goal-{d}-{d}", .{ last.id, submission.presentation_order.? })).len);
    try task.input_submissions.ensureUnusedCapacity(self.allocator, 1);
    const payload = try task_state.OwnedRunInput.clone(self.allocator, .{ .goal = task.goal.?.objective }, agent.max_submitted_input_bytes - self.pending_input_bytes);
    self.pending_input_bytes += payload.bytes.len;
    task.input_submissions.appendAssumeCapacity(.{ .submission = submission, .input = .{ .goal = .{ .run_id = task.goal.?.run_id } }, .payload = payload });
}

/// Takes a round back that has not begun: something of the user's goes first,
/// or the goal goes on no further. An admission of it ends by itself.
pub fn withdrawRound(self: *Runtime, task: *Task) void {
    for (task.input_submissions.items, 0..) |*record, index| {
        if (record.input != .goal) continue;
        task.skill_preparation = null;
        self.releaseSubmissionPayload(record);
        _ = task.input_submissions.orderedRemove(index);
        return;
    }
}

/// The goal goes on no further until the user says so. The first reason stays.
pub fn stop(self: *Runtime, task: *Task, reason: Goal.Stop) bool {
    withdrawRound(self, task);
    const goal = if (task.goal) |*value| value else return false;
    if (goal.stopped != null) return false;
    goal.stopped = reason;
    return true;
}

pub fn end(self: *Runtime, task: *Task) void {
    withdrawRound(self, task);
    const goal = task.goal orelse return;
    std.crypto.secureZero(u8, goal.objective);
    self.allocator.free(goal.objective);
    task.goal = null;
}

/// Whether "continue" is offered: the goal stopped, nothing is under way, and
/// the last turn ended well and is still in the Conversation. One that did
/// not is taken up from its own card first.
pub fn resumable(task: *const Task) bool {
    const goal = task.goal orelse return false;
    if (goal.stopped == null or !runtime.acceptsOrdinaryInput(task) or !idle(task)) return false;
    var last = task_state.findRunConst(task.durable.runs, task_policy.runHistoryHighWater(task)) orelse return false;
    if (!settled(task, last)) return false;
    // A round Core never took in left nothing: the turn before it counts.
    while (last.input == .goal and !task_policy.turnTakenIn(last)) last = lastBefore(task, last.id) orelse return false;
    return task_state.productTerminalFacts(last).?.outcome == .completed and
        (last.coverage != .excluded or last.shared_copy == .saved);
}

pub const Action = enum { @"resume", end };

/// What the user pressed on the goal's line. False when it is not offered.
pub fn command(self: *Runtime, task_id: u64, action: Action, now_unix_ms: ?u64) bool {
    const task = runtime.findTask(self, task_id) orelse return false;
    if (task.goal == null) return false;
    switch (action) {
        .end => end(self, task),
        .@"resume" => {
            if (!resumable(task)) return false;
            const last = task_state.findRun(task.durable.runs, task_policy.runHistoryHighWater(task)).?;
            const goal = &task.goal.?;
            goal.* = .{ .run_id = goal.run_id, .objective = goal.objective, .judged_run_id = last.id };
            office_request.withdraw(task);
            queueRound(self, task, last, now_unix_ms) catch return stop(self, task, .unfinished);
        },
    }
    return true;
}
