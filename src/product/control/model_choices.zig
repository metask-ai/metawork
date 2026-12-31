//! Choices of a Task's model, and of the effort for it, that wait until the
//! history can take them (docs/product-architecture.md §4.2).
//!
//! A choice is confirmed: it counts once the history has it. While the approval
//! lane writes the history, for whatever Task, none can be written, and that is
//! over in a moment. The choice is kept here then, and is the first to be written
//! once the lane is free, before the writer hands it the next projection. Nothing
//! was checked for it but what cannot come right: when its turn comes it is taken
//! as if it had been made then.
//!
//! What does not end by itself is not waited for: an earlier write whose outcome
//! is unknown, and a change of the Task's own approval mode. Reading the last
//! message of a shared conversation holds nothing here: only the write that
//! follows does.
//!
//! Until a choice is written the Task's messages wait, as they do while one is
//! being confirmed (`model_intent_prepared`). One that comes to nothing leaves the
//! Task as it was, and gives them back: none goes out with the model the user
//! meant to leave (`input_queue.returnInputsForModel`).

const std = @import("std");
const control_runtime = @import("runtime.zig");
const models_contract = @import("metawork_product_models_contract");
const Runtime = control_runtime.Runtime;
const Error = control_runtime.Error;
const Allocator = std.mem.Allocator;

/// How long a choice waits, from when it was made. The Renderer waits longer
/// for its answer (frontend/src/services/requests/tasks.ts).
pub const limit_ms: u64 = 10_000;

pub const Choice = union(enum) {
    model: control_runtime.TaskModelSelectionInput,
    effort: struct { target: models_contract.ModelRef, effort: models_contract.ReasoningEffort },

    fn target(self: *Choice) *models_contract.ModelRef {
        return switch (self.*) {
            inline else => |*value| &value.target,
        };
    }
};

/// The Task's selection revision; 0 for an effort, which has none.
pub const Installed = u64;

pub const Outcome = union(enum) {
    done: Installed,
    /// Told later, under this ticket (`takeAnswer`).
    waiting: u64,
};

pub const Answer = struct { ticket: u64, task_id: u64, result: Error!Installed };

const Waiting = struct {
    ticket: u64,
    task_id: u64,
    /// Names its model in `names`.
    choice: Choice,
    names: []u8,
    since_ms: ?u64,
    due_unix_ms: ?u64,
};

pub const Choices = struct {
    /// At most one for a Task, in the order they were made.
    waiting: std.ArrayList(Waiting) = .empty,
    /// What became of those that waited. There is room for one of each.
    answers: std.ArrayList(Answer) = .empty,
    last_ticket: u64 = 0,

    pub fn deinit(self: *Choices, allocator: Allocator) void {
        for (self.waiting.items) |*entry| allocator.free(entry.names);
        self.waiting.deinit(allocator);
        self.answers.deinit(allocator);
        self.* = undefined;
    }

    /// When the first of them has waited long enough.
    pub fn dueUnixMs(self: *const Choices) ?u64 {
        var due: ?u64 = null;
        for (self.waiting.items) |*entry| if (entry.due_unix_ms) |at| {
            due = @min(due orelse at, at);
        };
        return due;
    }
};

const Turn = union(enum) {
    now,
    /// Once the write under way is over.
    later,
    /// Nobody can say when.
    refused: Error,
};

fn turnOf(self: *Runtime, task_id: u64) Turn {
    if (self.task_runtime.approvalModeChanging(task_id)) return .{ .refused = error.ApprovalModeChanging };
    return switch (self.history_writer.modelIntentTurn()) {
        .now => .now,
        .after_write => .later,
        .selection_unknown => .{ .refused = error.TaskPersistenceOutcomeUnknown },
        .unknown => .{ .refused = error.HistoryUnconfirmed },
    };
}

/// Takes a choice, now or as soon as the history can.
pub fn choose(self: *Runtime, task_id: u64, choice: Choice) Error!Outcome {
    switch (turnOf(self, task_id)) {
        .now => return .{ .done = try self.installModelChoice(task_id, choice) },
        .refused => |err| return err,
        .later => {},
    }
    try self.checkModelChoice(task_id, choice);
    const choices = &self.model_choices;
    const allocator = self.allocator;
    var kept = choice;
    const target = kept.target();
    const names = try std.mem.concat(allocator, u8, &.{ target.source_id, target.model_id });
    errdefer allocator.free(names);
    const middle = target.source_id.len;
    target.* = .{ .source_id = names[0..middle], .model_id = names[middle..] };
    try choices.waiting.ensureUnusedCapacity(allocator, 1);
    try choices.answers.ensureUnusedCapacity(allocator, choices.waiting.items.len + 1);
    // The later choice counts.
    for (choices.waiting.items, 0..) |entry, index| if (entry.task_id == task_id) {
        finish(self, index, error.TaskModelMismatch);
        break;
    };
    choices.last_ticket += 1;
    choices.waiting.appendAssumeCapacity(.{
        .ticket = choices.last_ticket,
        .task_id = task_id,
        .choice = kept,
        .names = names,
        .since_ms = self.run_clock.now(),
        .due_unix_ms = if (self.run_clock.nowUnixMs()) |now| now + limit_ms else null,
    });
    self.task_runtime.holdInputsForModel(task_id, true);
    self.rearmUnattendedWaitTimerNoFail();
    return .{ .waiting = choices.last_ticket };
}

/// Goes on with what waits: in every lifecycle pass, once what the approval lane
/// finished is taken in and before it is given anything else. True when one of
/// them came to an end.
pub fn advance(self: *Runtime) bool {
    const choices = &self.model_choices;
    var ended = false;
    var index: usize = 0;
    while (index < choices.waiting.items.len) {
        const entry = choices.waiting.items[index];
        const result: Error!Installed = result: {
            if (self.shutting_down) break :result error.ExecutorShuttingDown;
            // Closed, archived or deleted meanwhile.
            self.checkModelChoice(entry.task_id, entry.choice) catch |err| break :result err;
            switch (turnOf(self, entry.task_id)) {
                .now => break :result self.installModelChoice(entry.task_id, entry.choice),
                .refused => |err| break :result err,
                .later => {},
            }
            if (waitedOut(self, &entry)) break :result error.HistoryBusy;
            index += 1;
            continue;
        };
        if (result) |_| {} else |err| {
            self.recordCommandRejected(.select_model, err, entry.task_id);
            if (!self.shutting_down) self.task_runtime.returnInputsForModel(entry.task_id);
        }
        finish(self, index, result);
        ended = true;
    }
    return ended;
}

/// Either clock ends it: the timer goes by the one, and that may be set.
fn waitedOut(self: *const Runtime, entry: *const Waiting) bool {
    if (self.run_clock.elapsed(entry.since_ms)) |waited| if (waited >= limit_ms) return true;
    const due = entry.due_unix_ms orelse return false;
    return (self.run_clock.nowUnixMs() orelse return false) >= due;
}

/// The next choice that waited and came to an end. The caller's to tell.
pub fn takeAnswer(self: *Runtime) ?Answer {
    const answers = &self.model_choices.answers;
    return if (answers.items.len == 0) null else answers.orderedRemove(0);
}

fn finish(self: *Runtime, index: usize, result: Error!Installed) void {
    const choices = &self.model_choices;
    const entry = choices.waiting.orderedRemove(index);
    self.allocator.free(entry.names);
    self.task_runtime.holdInputsForModel(entry.task_id, false);
    choices.answers.appendAssumeCapacity(.{ .ticket = entry.ticket, .task_id = entry.task_id, .result = result });
    // Whoever asked is told in the wake after this pass.
    _ = self.change_notifier.notify();
}
