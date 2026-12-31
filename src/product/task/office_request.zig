//! A Task's Office request: its Run's LoadPythonRuntime call that waits, and
//! what it is to be told. The wait itself is the Session's; the Task keeps
//! what it last saw of it (`observe`), so the request goes when the wait does,
//! however that ended. It lives only in memory.
//!
//! Control gives the component's facts by value and hands the component's own
//! actions to the component. Whether the request stands, and what the call is
//! told, is decided here.
const std = @import("std");
const task_state = @import("product_task_state");
const task_policy = @import("product_task_policy");
const agent = @import("metawork_agent_contract");
const Task = task_state.Task;
const Waiting = agent.load_python_runtime.Waiting;
const Outcome = agent.load_python_runtime.Outcome;
const State = @FieldType(task_state.OfficeRequest, "state");

/// The component, as far as a waiting call is concerned.
pub const Component = union(enum) {
    ready: struct { python: []const u8, version: []const u8 },
    /// A download, verification or installation is running.
    working,
    /// Only the user can bring it on: nothing is installed, or the last job
    /// failed, was cancelled or found it damaged.
    asks,
    /// Nothing can install it in this run of the application.
    unavailable,
};

/// Takes what the Task's Session waits for now. True when that changed.
pub fn observe(task: *Task, waiting: ?Waiting) bool {
    const call = waiting orelse {
        if (task.office_request == null) return false;
        task.office_request = null;
        noteChange(task);
        return true;
    };
    if (task.office_request) |request| if (std.meta.eql(request.call, call)) return false;
    task.office_request = .{ .call = call };
    noteChange(task);
    return true;
}

/// Takes what the call waits for now. True when that changed.
pub fn setState(task: *Task, state: State) bool {
    const request = &task.office_request.?;
    if (request.state == state) return false;
    request.state = state;
    request.ranked = false;
    request.announced = false;
    noteChange(task);
    return true;
}

/// The Run shows whether it waits on the user.
fn noteChange(task: *Task) void {
    if (task_state.findRun(task.durable.runs, task.runtime.active_run_id)) |run| run.noteProjectionChange();
}

/// Whether the request the user answered still waits. A Run asks again under
/// a new id, so an answer meant for an earlier card never counts for it.
pub fn stands(task: *const Task, run_id: u64, request_id: u64) bool {
    const request = task.office_request orelse return false;
    return request.call.run_id == run_id and request.call.request_id == request_id and
        task_policy.runGoingOn(task) != null;
}

/// The request a card shows: once it was weighed, while it waits.
pub fn shown(task: *const Task) ?*const task_state.OfficeRequest {
    const request = if (task.office_request) |*value| value else return null;
    if (request.state == .new or !stands(task, request.call.run_id, request.call.request_id)) return null;
    return request;
}

pub const Verdict = union(enum) {
    answer: Outcome,
    wait: State,
};

/// What the waiting call is told now. Null when its Run is ending: that ends
/// the wait by itself.
pub fn verdict(task: *const Task, component: Component) ?Verdict {
    const request = task.office_request orelse return null;
    const run = task_policy.runGoingOn(task) orelse return null;
    if (run.id != request.call.run_id) return null;
    switch (component) {
        .ready => |ready| return .{ .answer = .{ .status = .ready, .python = ready.python, .version = ready.version } },
        .unavailable => return .{ .answer = .{ .status = .unavailable } },
        .working, .asks => {},
    }
    if (declined(task, request.call)) return .{ .answer = .{ .status = .declined } };
    if (run.permission_interaction != .interactive) return .{ .answer = .{ .status = .unattended } };
    // The model has not read what the user added since it planned this call.
    for (run.additional_inputs) |entry| if (entry) |input| if (input.sequence) |sequence|
        if (sequence > request.call.input_adopted_count) return .{ .answer = .{ .status = .user_message } };
    return .{ .wait = if (component == .asks) .asks else .working };
}

/// The user chose not to download it. That holds until the model has read
/// something new of theirs.
pub fn decline(task: *Task) void {
    const call = task.office_request.?.call;
    task.office_declined = .{ .run_id = call.run_id, .input_adopted_count = call.input_adopted_count };
}

/// Whether that still holds for `call`: for the Run it was said in, and for
/// the later ones no message of the user's began, as a goal's rounds.
fn declined(task: *const Task, call: Waiting) bool {
    const at = task.office_declined orelse return false;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.id < at.run_id or run.id > call.run_id) continue;
        if (run.id != at.run_id and run.input.isMessage()) return false;
        const read = if (run.id == call.run_id) call.input_adopted_count else adopted(run);
        if (read > if (run.id == at.run_id) at.input_adopted_count else 0) return false;
    };
    return true;
}

fn adopted(run: *const task_state.RunRecord) u32 {
    var count: u32 = 0;
    for (run.additional_inputs) |entry| if (entry) |input| {
        if (input.state == .adopted) count += 1;
    };
    return count;
}

const testing = std.testing;
const installed: Component = .{ .ready = .{ .python = "/data/python", .version = "2026.12.12" } };

/// A Task whose one Run is under way and waits for the component.
const Fixture = struct {
    runs: [3]?task_state.RunRecord = .{ null, null, null },
    task: Task = undefined,

    fn init(self: *Fixture) void {
        self.runs[0] = activeRun(4);
        self.task = .{
            .durable = .{
                .id = 1,
                .recent_order = 1,
                .execution_generation = 1,
                .execution_protocol = .anthropic_messages,
                .execution_model = @constCast("m"),
                .permission_profile = .approval_required,
                .permission_interaction = .interactive,
                .workspace_id = 1,
                .workspace_root = @constCast("root"),
                .title = @constCast("title"),
                .runs = &self.runs,
                .compacts = &.{},
                .ui_history = &.{},
            },
            .runtime = .{},
        };
        self.task.runtime.active_run_id = 4;
    }

    fn ask(self: *Fixture, request_id: u64, read: u32) void {
        std.debug.assert(observe(&self.task, .{ .run_id = self.task.runtime.active_run_id, .request_id = request_id, .input_adopted_count = read }));
    }

    fn expect(self: *Fixture, component: Component, expected: Verdict) !void {
        try testing.expectEqualDeep(@as(?Verdict, expected), verdict(&self.task, component));
    }
};

pub fn activeRun(id: u64) task_state.RunRecord {
    var run = completedRun(id);
    run.terminal_publication = .init(.open);
    run.terminal_observed = false;
    run.active_phase = .running;
    return run;
}

/// A Run that completed, for the Task's tests.
pub fn completedRun(id: u64) task_state.RunRecord {
    return .{
        .id = id,
        .coverage = .covered,
        .generation = id,
        .execution_generation = 1,
        .execution_protocol = .anthropic_messages,
        .execution_model = @constCast("model"),
        .permission_profile = .approval_required,
        .permission_interaction = .interactive,
        .input = .{ .text = .{ .value = @constCast("input") } },
        .commentary_ends = @constCast(&[_]u64{}),
        .tools = @constCast(&[_]?task_state.ToolView{}),
        .terminal_publication = .init(.published),
        .terminal_payload = .{
            .exclude_on_product_terminal = false,
            .phase = .completed,
            .outcome = .completed,
            .cause = null,
            .session_disposition_at_completion = .reusable,
        },
        .terminal_observed = true,
        .event_stream_finalized = true,
        .terminal_diagnostic = @constCast(""),
    };
}

fn told(status: agent.load_python_runtime.Status) Verdict {
    return .{ .answer = .{ .status = status } };
}

test "a waiting call is told nothing until the component is ready or the user said no" {
    var fixture: Fixture = .{};
    fixture.init();
    fixture.ask(1, 0);
    try fixture.expect(.asks, .{ .wait = .asks });
    try fixture.expect(.working, .{ .wait = .working });
    try fixture.expect(installed, .{ .answer = .{ .status = .ready, .python = "/data/python", .version = "2026.12.12" } });
    try fixture.expect(.unavailable, told(.unavailable));
    decline(&fixture.task);
    try fixture.expect(.asks, told(.declined));
    try fixture.expect(.working, told(.declined));
    // Installed meanwhile, it is there to use.
    try testing.expectEqual(.ready, verdict(&fixture.task, installed).?.answer.status);
    // Nobody is there in a scheduled Run: it never waits, not for a job either.
    fixture.task.office_declined = null;
    fixture.runs[0].?.permission_interaction = .noninteractive;
    try fixture.expect(.asks, told(.unattended));
    try fixture.expect(.working, told(.unattended));
    try testing.expectEqual(.ready, verdict(&fixture.task, installed).?.answer.status);
}

test "a request goes with its wait and its Run, and an earlier card never answers for a later one" {
    var fixture: Fixture = .{};
    fixture.init();
    fixture.ask(1, 0);
    try testing.expect(stands(&fixture.task, 4, 1));
    // Seen again, it is the same request.
    fixture.task.office_request.?.state = .asks;
    try testing.expect(!observe(&fixture.task, fixture.task.office_request.?.call));
    try testing.expectEqual(.asks, fixture.task.office_request.?.state);
    // The Run asked again: the first card's answer is for nobody.
    fixture.ask(2, 0);
    try testing.expect(!stands(&fixture.task, 4, 1));
    try testing.expect(stands(&fixture.task, 4, 2));
    try testing.expect(!stands(&fixture.task, 5, 2));
    // A Stop ends it before the wait is seen to have ended, answers included.
    fixture.task.runtime.cancel_requested = true;
    try testing.expect(!stands(&fixture.task, 4, 2));
    try testing.expectEqual(@as(?Verdict, null), verdict(&fixture.task, installed));
    fixture.task.runtime.cancel_requested = false;
    fixture.task.deletion = .deleting;
    try testing.expect(!stands(&fixture.task, 4, 2));
    fixture.task.deletion = .idle;
    try testing.expect(observe(&fixture.task, null));
    try testing.expect(!stands(&fixture.task, 4, 2));
    try testing.expect(!observe(&fixture.task, null));
}

test "a message the model has not read ends the wait, for every call planned before it" {
    var fixture: Fixture = .{};
    fixture.init();
    var added = [_]?task_state.AdditionalInput{.{ .id = 1, .after_output_count = 0, .operation_id_len = 0, .text = @constCast("use a CSV"), .redacted = false }};
    fixture.runs[0].?.additional_inputs = &added;
    fixture.ask(1, 0);
    // Not taken by Core yet: it may still be refused.
    try fixture.expect(.asks, .{ .wait = .asks });
    added[0].?.sequence = 1;
    try fixture.expect(.asks, told(.user_message));
    // Another call of the same reply.
    fixture.ask(2, 0);
    try fixture.expect(.asks, told(.user_message));
    // One made after the model read it asks as any other.
    added[0].?.state = .adopted;
    fixture.ask(3, 1);
    try fixture.expect(.asks, .{ .wait = .asks });
}

test "a declined download is not asked for again until the model has read something new" {
    var fixture: Fixture = .{};
    fixture.init();
    fixture.ask(1, 0);
    decline(&fixture.task);
    fixture.ask(2, 0);
    try fixture.expect(.asks, told(.declined));
    // The user added a message and the model read it.
    fixture.ask(3, 1);
    try fixture.expect(.asks, .{ .wait = .asks });
    // A goal's next round is no message; the user's next message is.
    const rounds = [_]struct { input: task_state.RunInputRecord, expected: Verdict }{
        .{ .input = .{ .goal = .{ .run_id = 4 } }, .expected = told(.declined) },
        .{ .input = .{ .text = .{ .value = @constCast("go on") } }, .expected = .{ .wait = .asks } },
    };
    for (rounds, 1..) |round, request_id| {
        fixture.runs[0] = completedRun(4);
        fixture.runs[1] = activeRun(5);
        fixture.runs[1].?.input = round.input;
        fixture.task.runtime.active_run_id = 5;
        fixture.ask(request_id, 0);
        try fixture.expect(.asks, round.expected);
    }
    // Read in the Run it was declined in, after that: the round asks.
    var added = [_]?task_state.AdditionalInput{.{ .id = 1, .after_output_count = 0, .operation_id_len = 0, .text = @constCast("do it"), .redacted = false, .state = .adopted, .sequence = 1 }};
    fixture.runs[0].?.additional_inputs = &added;
    fixture.runs[1].?.input = .{ .goal = .{ .run_id = 4 } };
    try fixture.expect(.asks, .{ .wait = .asks });
}
