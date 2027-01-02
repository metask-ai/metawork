//! The goal a Task works toward by itself (docs/product-architecture.md
//! §2.2): which message sets one, whether a turn reached it, when its next
//! round begins and why it stops. It lives in memory; the message that set it
//! is marked while it is open, and after a restart it is there again, paused.
//!
//! A round is a Run no message of the user's began. It takes the queue's way
//! into the Conversation as a record of its own kind, which nobody sees,
//! resends, returns to a draft or stores: what would do that to a message
//! withdraws the round and stops the goal.
//!
//! Once nothing else is left to do, a model is asked whether the goal is
//! reached (`goal_check.zig`). Control asks it beside the Task, which goes on
//! as if nobody did: whatever the user does meanwhile voids the question.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const task_state = @import("product_task_state");
const task_policy = @import("product_task_policy");
const task_view = @import("product_task_view");
const goal_check = @import("goal_check.zig");
const input_queue = @import("input_queue.zig");
const permission = @import("permission.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Task = task_state.Task;
const Goal = task_state.Goal;

/// What a message the user sends now means to the goal.
pub fn said(task: *const Task) Goal.Said {
    const goal = task.goal orelse return .{};
    return .{ .goes_on = goal.state.hearsUser(), .heard = lastDenial(task) };
}

/// A waiting message or round became `run_id`, or a message joined it. A
/// message that sets a goal replaces the one there was; a round counts from
/// here.
pub fn taken(self: *Runtime, task: *Task, run_id: u64, record: *const task_state.InputSubmission, joined: bool) void {
    // One that joined is the Run's already, and sets no goal.
    if (!joined) {
        const input = (record.payload orelse return).input;
        if (input == .goal) {
            task.goal.?.rounds += 1;
            return;
        }
        if (Goal.setBy(input)) |objective| {
            end(self, task);
            task.goal = .{ .run_id = run_id, .objective = self.allocator.dupe(u8, objective) catch return, .seen_run_id = run_id - 1 };
            return mark(self, task, true);
        }
    }
    const goal = if (task.goal) |*value| value else return;
    if (goal.state == .done) return end(self, task);
    goal.rounds = 0;
    if (record.goal.heard.after(goal.heard)) goal.heard = record.goal.heard;
    // A turn taken up again is the user's word to go on, whatever it stopped
    // for.
    if (record.goal.goes_on or record.recovery != null) goOn(goal, run_id - 1);
}

fn goOn(goal: *Goal, seen_run_id: u64) void {
    goal.state = .active;
    goal.pausing = false;
    goal.rounds = 0;
    goal.seen_run_id = seen_run_id;
    goal.check = .{};
}

/// The user has `run_id` stopped for a message of theirs, which is no word
/// against the goal.
pub fn interrupted(task: *Task, run_id: ?u64) void {
    if (task.goal) |*goal| goal.interrupted_run_id = run_id orelse 0;
}

pub fn interruptedRun(task: *const Task, run_id: u64) bool {
    return if (task.goal) |goal| goal.interrupted_run_id == run_id else false;
}

/// The message of `run_id` is edited, and what came after it goes.
pub fn edited(self: *Runtime, task: *Task, run_id: u64) void {
    const goal = if (task.goal) |*value| value else return;
    if (run_id <= goal.run_id or goal.state == .done) return end(self, task);
    // The answer still says why the goal stopped, and no more than that.
    goal.answered_run_id = 0;
}

/// Looks at the turns that ended since the last pass, the user's own included.
/// Once nothing else is left to do, whether the last one reached the goal is
/// to be asked. Whether anything shown changed.
pub fn advanceAll(self: *Runtime) bool {
    var changed = false;
    for (self.tasks) |entry| if (entry) |task| {
        changed = advance(self, task) or changed;
    };
    return changed;
}

fn advance(self: *Runtime, task: *Task) bool {
    const goal = if (task.goal) |*value| value else return false;
    if (!goal.state.works()) return false;
    if (!runtime.acceptsOrdinaryInput(task)) return stop(self, task, .paused);
    // In order, before what waits: a later turn must not hide how this one
    // went.
    while (firstAfter(task, goal.seen_run_id)) |run| {
        if (!settled(task, run)) break;
        goal.seen_run_id = run.id;
        goal.check = .{};
        if (broken(goal, run)) |state| return stop(self, task, state);
    }
    const before = goal.state;
    // The user's messages go first, and so does what they added to a turn.
    if (!atRest(task, goal)) {
        goal.state = .active;
        return goal.state != before;
    }
    const last = task_state.findRun(task.durable.runs, goal.seen_run_id) orelse return false;
    if (last.input_continuation_failure != null) return stop(self, task, .unfinished);
    if (filesPending(task, goal)) {
        if (goal.pausing) return stop(self, task, .paused);
        goal.state = .files;
    } else {
        goal.state = .active;
        if (goal.check.phase == .none) goal.check = .{ .phase = .wanted };
    }
    return goal.state != before;
}

/// Every turn since the goal was set was looked at, and nothing is under way.
fn atRest(task: *const Task, goal: *const Goal) bool {
    return idle(task) and goal.seen_run_id >= goal.run_id and goal.seen_run_id == task_policy.runHistoryHighWater(task);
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

/// Why the goal does not go on from this turn by itself.
fn broken(goal: *const Goal, run: *const task_state.RunRecord) ?Goal.State {
    if (run.id == goal.interrupted_run_id) return null;
    const terminal = task_state.productTerminalFacts(run).?;
    if (terminal.cause == .user_cancel) return .paused;
    if (terminal.outcome != .completed) return .unfinished;
    // Nobody can tell whether the model has what the user added.
    for (run.additional_inputs) |*entry| if (entry.*) |*record| if (record.state == .unknown) return .unfinished;
    return if (kept(run)) null else .unfinished;
}

/// Whether the next turn goes on from this one. Core saves nothing while a
/// command runs in the background: the turn is then in the live Session only,
/// where it is safe to go on from. Any other that was not saved may be lost.
fn kept(run: *const task_state.RunRecord) bool {
    return run.coverage == .covered or run.shared_copy == .saved or
        (run.coverage == .pending and run.background_commands != .none);
}

fn filesPending(task: *const Task, goal: *const Goal) bool {
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.id < goal.run_id or !task_policy.runProjected(task, run)) continue;
        for (run.media_jobs.items) |*job| if (!job.lost) return true;
    };
    return false;
}

fn lastDenial(task: *const Task) Goal.Denial {
    var last: Goal.Denial = .{};
    for (task.durable.ui_history) |*slot| if (slot.*) |*record| {
        if (!record.isDenial() or record.answered_by != .user) continue;
        const denial: Goal.Denial = .{ .run_id = record.run_id, .request_id = record.request_id };
        if (denial.after(last)) last = denial;
    };
    return last;
}

/// Names one question about one goal.
pub const Identity = struct { task_id: u64, serial: u64 };

/// Transferable: what is asked, without who answers it.
pub const Question = struct {
    allocator: std.mem.Allocator,
    identity: Identity,
    message: []u8,

    pub fn deinit(self: *Question) void {
        std.crypto.secureZero(u8, self.message);
        self.allocator.free(self.message);
        self.* = undefined;
    }
};

/// The next question a goal wants asked, claimed for Control to ask.
pub fn nextQuestion(self: *Runtime) ?Question {
    for (self.tasks) |entry| if (entry) |task| {
        const goal = if (task.goal) |*value| value else continue;
        if (goal.check.phase != .wanted or modelChanging(task) or !atRest(task, goal)) continue;
        const message = compose(self.allocator, task, goal) catch {
            _ = stop(self, task, .unconfirmed);
            continue;
        };
        self.goal_check_serial += 1;
        goal.check.phase = .asking;
        goal.check.serial = self.goal_check_serial;
        goal.check.model_revision = modelRevision(task);
        return .{ .allocator = self.allocator, .identity = .{ .task_id = task.durable.id, .serial = goal.check.serial }, .message = message };
    };
    return null;
}

/// Whether the answer is still wanted: nothing the user did, and nothing that
/// became of the Task, has voided the question.
pub fn current(self: *const Runtime, identity: Identity) bool {
    const task = runtime.findTaskConst(self, identity.task_id) orelse return false;
    const goal = if (task.goal) |*value| value else return false;
    return asks(goal, identity) and goal.state == .active and runtime.acceptsOrdinaryInput(task) and atRest(task, goal) and
        !modelChanging(task) and goal.check.model_revision == modelRevision(task);
}

/// The user chose another model, and it may still come to nothing.
fn modelChanging(task: *const Task) bool {
    return task.model_intent_prepared or task.model_choice_waits;
}

fn asks(goal: *const Goal, identity: Identity) bool {
    return goal.check.phase == .asking and goal.check.serial == identity.serial;
}

fn modelRevision(task: *const Task) u64 {
    return if (task.durable.model_intent) |intent| intent.revision else 0;
}

/// Takes what came back of a question and does what follows from it. One that
/// is no longer current changes nothing; if the goal still works, it is asked
/// anew.
pub fn settle(self: *Runtime, identity: Identity, outcome: goal_check.Outcome, now_unix_ms: ?u64) void {
    const task = runtime.findTask(self, identity.task_id) orelse return;
    const goal = if (task.goal) |*value| value else return;
    if (!asks(goal, identity)) return;
    if (!current(self, identity)) {
        goal.check = .{};
        return;
    }
    const answer = switch (outcome) {
        .check => |answer| answer,
        .failed => |failure| {
            goal.check.unanswered += 1;
            if (failure == .refused or goal.check.unanswered > 1) {
                _ = stop(self, task, .unconfirmed);
            } else goal.check.phase = .wanted;
            return;
        },
    };
    goal.check = .{};
    goal.answer = answer;
    goal.answered_run_id = goal.seen_run_id;
    switch (answer.verdict) {
        .DONE => {
            goal.state = .done;
            goal.pausing = false;
            mark(self, task, false);
        },
        .ASK => _ = stop(self, task, .ask),
        .BLOCKED => _ = stop(self, task, .blocked),
        .CONTINUE => {
            const last = task_state.findRun(task.durable.runs, goal.seen_run_id).?;
            const state: Goal.State = if (goal.pausing)
                .paused
            else if (lastDenial(task).run_id >= goal.run_id and lastDenial(task).after(goal.heard))
                .declined
            else if (goal.rounds >= Goal.max_rounds)
                .limit
            else if (kept(last))
                return queueRound(self, task, last, now_unix_ms) catch {
                    _ = stop(self, task, .unfinished);
                }
            else
                .unfinished;
            _ = stop(self, task, state);
        },
    }
}

/// Signing out of Metask: nobody can be asked any more for a Task that uses it.
pub fn signedOut(self: *Runtime) void {
    for (self.tasks) |entry| if (entry) |task| if (task.goal) |goal| {
        if (goal.check.phase != .none and self.modelFacts(task.durable.id).?.uses_metask) _ = stop(self, task, .unconfirmed);
    };
}

/// What the model is told of the goal and of what became of it.
fn compose(allocator: std.mem.Allocator, task: *const Task, goal: *const Goal) error{OutOfMemory}![]u8 {
    var storage: std.heap.ArenaAllocator = .init(allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const first = task_state.findRunConst(task.durable.runs, goal.run_id) orelse return goal_check.request(allocator, .{ .objective = goal.objective });
    const last = task_state.findRunConst(task.durable.runs, goal.seen_run_id).?;
    var conversation: std.ArrayList(goal_check.Said) = .empty;
    var delivered: std.ArrayList([]const u8) = .empty;
    var generated: std.ArrayList([]const u8) = .empty;
    var not_generated: std.ArrayList(agent.MediaJobKind) = .empty;
    var declined: std.ArrayList([]const u8) = .empty;
    var facts: goal_check.Facts = .{ .command_running = last.background_commands != .none, .previous = if (goal.answered_run_id != 0) goal.answer else null };
    var id = goal.run_id - 1;
    while (firstAfter(task, id)) |run| {
        id = run.id;
        if (!permission.inGoalIntent(first, run)) continue;
        if (run != first and run.input.isMessage()) {
            var words: Words = .{ .arena = arena };
            task_view.appendReadableInput(&run.input, &words);
            try conversation.append(arena, .{ .by = .user, .text = try words.finish() });
        }
        const added = task_policy.adoptedInputs(run) catch task_policy.AdoptedInputs{};
        for (added.items()) |record| try conversation.append(arena, .{ .by = .user, .text = record.text });
        if (run != last) if (finalReply(run)) |text| try conversation.append(arena, .{ .by = .assistant, .text = text });
        // What the model was told of before is no news.
        const since = run.id > goal.answered_run_id;
        for (run.outputs.items) |*output| if (!output.redacted)
            try (if (output.after_reply and since) &generated else &delivered).append(arena, std.fs.path.basename(output.locator));
        if (since) for (run.media_jobs.items) |*job| if (job.lost) try not_generated.append(arena, job.kind);
    }
    for (task.durable.ui_history) |*slot| if (slot.*) |*record| {
        if (!record.isDenial() or record.answered_by != .user) continue;
        const run = task_state.findRunConst(task.durable.runs, record.run_id) orelse continue;
        if (run.id < first.id or !permission.inGoalIntent(first, run)) continue;
        const name = if (record.permission) |*summary| summary.toolName() else continue;
        for (declined.items) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else try declined.append(arena, name);
    };
    if (task.office_declined) |at| if (at.run_id >= goal.run_id) try declined.append(arena, "Download of the Office component");
    for (last.tools) |*entry| if (entry.*) |*tool| {
        facts.tool_calls += 1;
        facts.failed_tool_calls += @intFromBool(tool.state == .failed or tool.is_error);
    };
    facts.delivered = delivered.items;
    facts.generated = generated.items;
    facts.not_generated = not_generated.items;
    facts.declined = declined.items;
    return goal_check.request(allocator, .{
        .objective = goal.objective,
        .conversation = conversation.items,
        .last_reply = finalReply(last) orelse "",
        .facts = facts,
    });
}

/// A message as it is read: a Skill by its name, and files by theirs.
const Words = struct {
    arena: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    failed: bool = false,

    pub fn append(self: *Words, bytes: []const u8) void {
        self.text.appendSlice(self.arena, bytes) catch {
            self.failed = true;
        };
    }

    fn finish(self: *Words) error{OutOfMemory}![]const u8 {
        return if (self.failed) error.OutOfMemory else self.text.items;
    }
};

/// What a turn said last, without what it said on the way.
fn finalReply(run: *const task_state.RunRecord) ?[]const u8 {
    const start = run.assistant_output_start orelse return null;
    return run.assistant.list.items[@min(start, run.assistant.committed_len)..run.assistant.committed_len];
}

/// Told after the goal in a round, where the model reads it: AgentCore writes
/// the rest.
const still_missing = "\n\n(Automatic check, not the user: this still seems to be missing: {s}. It adds no new request and gives no permission. If it is already done, show where.)";
const command_runs = "\n\n(A command you started is still running in the background. Wait for it instead of starting it again.)";

/// The goal, with what the last answer missed of it and that a command still
/// runs, each as far as there is room.
fn roundObjective(arena: std.mem.Allocator, goal: *const Goal, last: *const task_state.RunRecord) error{OutOfMemory}![]const u8 {
    var text = goal.objective;
    if (goal.answer) |*answer| if (answer.verdict == .CONTINUE and goal.answered_run_id == last.id)
        try appendNote(&text, arena, try std.fmt.allocPrint(arena, still_missing, .{answer.reason()}));
    if (last.background_commands != .none) try appendNote(&text, arena, command_runs);
    return text;
}

fn appendNote(text: *[]u8, arena: std.mem.Allocator, note: []const u8) error{OutOfMemory}!void {
    const length = (std.unicode.utf8CountCodepoints(text.*) catch return) + (std.unicode.utf8CountCodepoints(note) catch return);
    if (length <= Goal.max_objective_codepoints) text.* = try std.mem.concat(arena, u8, &.{ text.*, note });
}

fn queueRound(self: *Runtime, task: *Task, last: *task_state.RunRecord, now_unix_ms: ?u64) !void {
    var storage: std.heap.ArenaAllocator = .init(self.allocator);
    defer storage.deinit();
    const objective = try roundObjective(storage.allocator(), &task.goal.?, last);
    var submission: task_state.Submission = .{
        .operation_id_len = 0,
        .received_at_unix_ms = now_unix_ms,
        .presentation_order = try runtime.takeRunPresentationOrder(task, last),
        .anchor_run_id = last.id,
        .after_output_count = last.outputPartCount(),
    };
    submission.operation_id_len = @intCast((try std.fmt.bufPrint(&submission.operation_id, "goal-{d}-{d}", .{ last.id, submission.presentation_order.? })).len);
    try task.input_submissions.ensureUnusedCapacity(self.allocator, 1);
    const payload = try task_state.OwnedRunInput.clone(self.allocator, .{ .goal = objective }, agent.max_submitted_input_bytes - self.pending_input_bytes);
    self.pending_input_bytes += payload.bytes.len;
    task.input_submissions.appendAssumeCapacity(.{ .submission = submission, .input = .{ .goal = .{ .run_id = task.goal.?.run_id } }, .payload = payload });
}

fn roundWaits(task: *const Task) bool {
    for (task.input_submissions.items) |*record| if (record.input == .goal) return true;
    return false;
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

/// The goal goes on no further by itself. The first reason stays.
pub fn stop(self: *Runtime, task: *Task, state: Goal.State) bool {
    withdrawRound(self, task);
    const goal = if (task.goal) |*value| value else return false;
    if (!goal.state.works()) return false;
    halt(goal, state);
    return true;
}

fn halt(goal: *Goal, state: Goal.State) void {
    goal.state = state;
    goal.pausing = false;
    goal.check = .{};
}

/// The goal is gone, and does not come back after a restart.
pub fn end(self: *Runtime, task: *Task) void {
    withdrawRound(self, task);
    mark(self, task, false);
    forget(self, task);
}

/// Lets go of what the goal holds, and leaves the record as it is.
pub fn forget(self: *Runtime, task: *Task) void {
    const goal = task.goal orelse return;
    std.crypto.secureZero(u8, goal.objective);
    self.allocator.free(goal.objective);
    task.goal = null;
}

/// Notes on the message that set the goal whether it is open.
fn mark(self: *Runtime, task: *Task, open: bool) void {
    const goal = task.goal orelse return;
    const run = task_state.findRun(task.durable.runs, goal.run_id) orelse return;
    const kept_open = run.input.goalOpen() orelse return;
    if (kept_open.* == open) return;
    kept_open.* = open;
    run.noteProjectionChange();
    self.goal_record_changed = true;
}

/// A Task read from the history: the goal that was open is there again, and
/// only the user has it go on. Words a credential was taken out of are not
/// the goal the user wrote.
pub fn restore(self: *Runtime, task: *Task) error{OutOfMemory}!void {
    if (task.read_only_history != null) return;
    var newest: ?*task_state.RunRecord = null;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        const open = run.input.goalOpen() orelse continue;
        if (!open.*) continue;
        if (newest) |other| {
            // MetaWork ended before the earlier one's mark was taken off.
            const earlier = if (other.id < run.id) other else run;
            earlier.input.goalOpen().?.* = false;
            if (earlier == run) continue;
        }
        newest = run;
    };
    const run = newest orelse return;
    const text = switch (run.input) {
        .text => |text| if (text.redacted) return else text.value,
        .multimodal => |media| if (media.redacted) return else media.text orelse return,
        .skill, .retry, .goal => unreachable,
    };
    const objective = try self.allocator.dupe(u8, Goal.objectiveOf(text) orelse return);
    task.goal = .{ .run_id = run.id, .objective = objective, .state = .restarted, .seen_run_id = task_policy.runHistoryHighWater(task) };
    // Only what the user began afterwards tells that they spoke since.
    const denial = lastDenial(task);
    for (task.durable.runs) |*entry| if (entry.*) |*later| {
        if (later.id > denial.run_id and later.input.isMessage()) task.goal.?.heard = denial;
    };
}

/// Whether "continue" is offered: to take back a pause that has not come, or
/// where the goal stopped, nothing is under way, and the last turn ended well
/// and is still in the Conversation. One that did not is taken up again by
/// itself (`task_policy.recoveryDecision`), and the goal with it.
pub fn resumable(task: *const Task) bool {
    const goal = task.goal orelse return false;
    if (!runtime.acceptsOrdinaryInput(task)) return false;
    switch (goal.state) {
        .active => return goal.pausing,
        .files, .ask, .declined, .done => return false,
        .unfinished, .limit, .unconfirmed, .blocked, .paused, .restarted => {},
    }
    const last = lastTurn(task) orelse return false;
    return task_state.productTerminalFacts(last).?.outcome == .completed and
        (last.coverage != .excluded or last.shared_copy == .saved);
}

/// The last turn the model had, once nothing is under way. A round Core never
/// took in left nothing: the turn before it counts.
fn lastTurn(task: *const Task) ?*const task_state.RunRecord {
    if (!idle(task)) return null;
    var last = task_state.findRunConst(task.durable.runs, task_policy.runHistoryHighWater(task)) orelse return null;
    if (!settled(task, last)) return null;
    while (last.input == .goal and !task_policy.turnTakenIn(last)) last = lastBefore(task, last.id) orelse return null;
    return last;
}

pub const Action = enum { pause, @"resume", end };

/// What the user pressed on the goal's line. False when it is not offered.
pub fn command(self: *Runtime, task_id: u64, action: Action, now_unix_ms: ?u64) bool {
    const task = runtime.findTask(self, task_id) orelse return false;
    const goal = if (task.goal) |*value| value else return false;
    switch (action) {
        .end => end(self, task),
        .pause => {
            switch (goal.state) {
                // A round that has not begun does not.
                .active => if (roundWaits(task)) {
                    _ = stop(self, task, .paused);
                } else {
                    goal.pausing = true;
                },
                .files, .ask, .declined => halt(goal, .paused),
                .unfinished, .limit, .unconfirmed, .blocked, .paused, .restarted, .done => return false,
            }
            // It is the later word: what still waits is answered, and no more.
            for (task.input_submissions.items) |*record| record.goal.goes_on = false;
        },
        .@"resume" => {
            if (!resumable(task)) return false;
            if (goal.state == .active) {
                goal.pausing = false;
                return true;
            }
            goOn(goal, task_policy.runHistoryHighWater(task));
            // What is still being made comes first, and then the question. What
            // comes of that turn is news once more.
            if (filesPending(task, goal)) {
                if (task.notification_marks) |*marks| marks.terminal_run_id = @min(marks.terminal_run_id, goal.seen_run_id - 1);
                return true;
            }
            const last = task_state.findRun(task.durable.runs, goal.seen_run_id).?;
            queueRound(self, task, last, now_unix_ms) catch return stop(self, task, .unfinished);
        },
    }
    return true;
}
