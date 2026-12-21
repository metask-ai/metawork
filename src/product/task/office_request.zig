//! A Task's Office request: the Run whose LoadPythonRuntime found the
//! managed Office Python not ready while someone could answer, and what the
//! user did with it. It lives only in memory: after a restart the user asks
//! again and the model calls again.
//!
//! The request is the Task's. Whether it still stands, and what the user may
//! do with it, is decided here from the Task's own state and the component's
//! facts, which Control gives by value. Control hands the component actions
//! to the component and nothing else; continuing is this Task taking one
//! ordinary input and marking the request continued in the same step.
const std = @import("std");
const task_state = @import("product_task_state");
const task_policy = @import("product_task_policy");
const Task = task_state.Task;

pub const State = @FieldType(task_state.OfficeRequest, "state");

/// The component's state, as the component reports it.
pub const Facts = struct {
    ready: bool = false,
    /// A download, verification or installation is running.
    busy: bool = false,
    /// Nothing is installed: the card asks whether to download.
    not_installed: bool = false,
};

/// What the user may do with the request itself. The component's own
/// actions (install, repair, cancel) only ask whether it stands.
pub const Answer = enum { decline, @"continue" };

/// What the Renderer shows, or null for no card.
pub const Projection = struct {
    run_id: u64,
    can_decline: bool,
    can_continue: bool,
    /// Why the Task would not take the continuation now, in the reasons
    /// the Composer shows; null when nothing stands in its way.
    continue_blocker: ?task_state.SendInputReason,
};

/// The Run a request was raised by. Only the Task's latest Run raises one.
/// A Run asking again keeps the answer it has, and so does an older Run's
/// request; a newer Run's replaces it. A request withdrawn by what the user
/// did instead opens again when its Run, still the latest, asks again.
/// False when nothing changed.
pub fn raise(task: *Task, run_id: u64) bool {
    if (run_id == 0 or run_id != task_policy.runHistoryHighWater(task)) return false;
    if (task.office_request) |request| {
        if (request.run_id > run_id) return false;
        if (request.run_id == run_id and request.state != .withdrawn) return false;
    }
    task.office_request = .{ .run_id = run_id };
    return true;
}

/// Ends an open request because the user did something else: sent a
/// message (one that joins the Run in flight too), archived the Task or
/// began deleting it. An undone archive or a message that fails later does
/// not bring it back.
pub fn withdraw(task: *Task) void {
    if (task.office_request) |*request| if (request.state == .open) {
        request.state = .withdrawn;
    };
}

/// Whether the user declined the request of `run_id`: that Run's further
/// calls are told so, not asked again.
pub fn declined(task: *const Task, run_id: u64) bool {
    const request = task.office_request orelse return false;
    return request.run_id == run_id and request.state == .declined;
}

/// The Run of the request that still stands: it is open, its Run is the
/// Task's latest and still shown, and that Run is running or completed;
/// a Run stopped, cancelled, interrupted or failed takes its request with
/// it. The Task is open, not archived and not being deleted.
pub fn standing(task: *const Task) ?u64 {
    const request = task.office_request orelse return null;
    if (request.state != .open or request.run_id != task_policy.runHistoryHighWater(task)) return null;
    if (task.read_only_history != null or task.durable.archived or task.deletion != .idle) return null;
    if (task_policy.taskLifecycle(task) != .open) return null;
    const run = task_state.findRunConst(task.durable.runs, request.run_id) orelse return null;
    if (!task_policy.runProjected(task, run)) return null;
    if (task.runtime.active_run_id == request.run_id and task.runtime.cancel_requested) return null;
    return switch (task_state.runPhase(run)) {
        .queued, .running, .waiting_ui, .completed => request.run_id,
        .stopping, .stopped, .cancelled, .interrupted, .failed => null,
    };
}

/// Whether the request still stands for the component's own actions.
pub fn standsFor(task: *const Task, run_id: u64) bool {
    return standing(task) == run_id;
}

/// Why the request for `run_id` does not admit `answer`.
pub const Refusal = enum {
    /// The request does not stand: answered, withdrawn, or not this Run's.
    request_unavailable,
    /// Declining is offered only while nothing is installed and nothing runs.
    not_offered,
    component_not_ready,
    run_not_completed,
    task_busy,
};

/// Null when the request for `run_id` admits `answer`. Declining is offered
/// while nothing is installed and nothing runs, so a download never runs
/// for a declined request. Continuing needs the component ready, the Run
/// that asked to have completed and the Task to be idle; whether the Task
/// then takes the input is its input's acceptance.
pub fn refusal(task: *const Task, run_id: u64, answer: Answer, facts: Facts) ?Refusal {
    if (standing(task) != run_id) return .request_unavailable;
    return switch (answer) {
        .decline => if (facts.not_installed and !facts.busy) null else .not_offered,
        .@"continue" => if (!facts.ready)
            .component_not_ready
        else if (!runCompleted(task, run_id))
            .run_not_completed
        else if (task_policy.hasActiveOperation(task))
            .task_busy
        else
            null,
    };
}

pub fn admits(task: *const Task, run_id: u64, answer: Answer, facts: Facts) bool {
    return refusal(task, run_id, answer, facts) == null;
}

fn continuable(task: *const Task, run_id: u64, facts: Facts) bool {
    return admits(task, run_id, .@"continue", facts);
}

/// The card. `input_blocker` is why the Task's input acceptance would
/// refuse a message now, as the Composer is told; it counts only once the
/// request could otherwise continue.
pub fn projection(task: *const Task, facts: Facts, input_blocker: ?task_state.SendInputReason) ?Projection {
    const run_id = standing(task) orelse return null;
    const blocker = if (continuable(task, run_id, facts)) input_blocker else null;
    return .{
        .run_id = run_id,
        .can_decline = admits(task, run_id, .decline, facts),
        .can_continue = admits(task, run_id, .@"continue", facts) and blocker == null,
        .continue_blocker = blocker,
    };
}

/// Ends the request with the user's answer; only an admitted one.
pub fn settle(task: *Task, answer: Answer) void {
    task.office_request.?.state = switch (answer) {
        .decline => .declined,
        .@"continue" => .continued,
    };
}

fn runCompleted(task: *const Task, run_id: u64) bool {
    const run = task_state.findRunConst(task.durable.runs, run_id) orelse return false;
    return task_state.runPhase(run) == .completed;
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
            .core_received_input = true,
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

fn testTask(runs: []?task_state.RunRecord) Task {
    return .{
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
            .runs = runs,
            .compacts = &.{},
            .ui_history = &.{},
        },
        .runtime = .{},
    };
}

const ready: Facts = .{ .ready = true };
const absent: Facts = .{ .not_installed = true };

fn runningRun(id: u64) task_state.RunRecord {
    var run = completedRun(id);
    run.terminal_publication = .init(.open);
    run.terminal_observed = false;
    run.active_phase = .running;
    return run;
}

test "an Office request is raised only by the Task's latest Run, and a Run asking again keeps its answer" {
    var runs = [_]?task_state.RunRecord{ completedRun(1), completedRun(2) };
    var task = testTask(&runs);
    try std.testing.expect(!raise(&task, 1));
    try std.testing.expect(!raise(&task, 3));
    try std.testing.expect(raise(&task, 2));
    try std.testing.expect(!raise(&task, 2));
    settle(&task, .decline);
    try std.testing.expect(declined(&task, 2));
    try std.testing.expect(!raise(&task, 2));
    try std.testing.expectEqual(State.declined, task.office_request.?.state);
    try std.testing.expectEqual(@as(?Projection, null), projection(&task, absent, null));
    // A request withdrawn by what the user did instead opens when its Run,
    // still the latest, asks again.
    task.office_request = .{ .run_id = 2 };
    withdraw(&task);
    try std.testing.expectEqual(@as(?u64, null), standing(&task));
    try std.testing.expect(raise(&task, 2));
    try std.testing.expectEqual(@as(?u64, 2), standing(&task));
}

test "an Office request offers to decline only a download, and to continue once the Task would take the input" {
    var runs = [_]?task_state.RunRecord{completedRun(4)};
    var task = testTask(&runs);
    try std.testing.expect(raise(&task, 4));
    try std.testing.expectEqual(Projection{ .run_id = 4, .can_decline = true, .can_continue = false, .continue_blocker = null }, projection(&task, absent, null).?);
    // Nothing to decline while it downloads, once it failed, or once ready.
    try std.testing.expectEqual(Projection{ .run_id = 4, .can_decline = false, .can_continue = false, .continue_blocker = null }, projection(&task, .{ .busy = true }, null).?);
    try std.testing.expectEqual(Projection{ .run_id = 4, .can_decline = false, .can_continue = false, .continue_blocker = null }, projection(&task, .{}, null).?);
    try std.testing.expectEqual(Projection{ .run_id = 4, .can_decline = false, .can_continue = true, .continue_blocker = null }, projection(&task, ready, null).?);
    // Why the Task would refuse the message shows, and only then.
    try std.testing.expectEqual(Projection{ .run_id = 4, .can_decline = false, .can_continue = false, .continue_blocker = .workspace_unavailable }, projection(&task, ready, .workspace_unavailable).?);
    try std.testing.expectEqual(Projection{ .run_id = 4, .can_decline = true, .can_continue = false, .continue_blocker = null }, projection(&task, absent, .workspace_unavailable).?);
    try std.testing.expect(!admits(&task, 3, .@"continue", ready));
    // A Task that is busy cannot continue.
    task.verifying_run_id = 4;
    try std.testing.expect(!admits(&task, 4, .@"continue", ready));
    task.verifying_run_id = null;
    try std.testing.expect(admits(&task, 4, .@"continue", ready));
    // Continuing ends the request: a second continue is refused.
    settle(&task, .@"continue");
    try std.testing.expect(!admits(&task, 4, .@"continue", ready));
    try std.testing.expectEqual(@as(?Projection, null), projection(&task, ready, null));
}

test "an Office request stands while its Run runs or completed, and goes with a Run that ended any other way" {
    var runs = [_]?task_state.RunRecord{runningRun(6)};
    var task = testTask(&runs);
    task.runtime.active_run_id = 6;
    try std.testing.expect(raise(&task, 6));
    try std.testing.expectEqual(@as(?u64, 6), standing(&task));
    try std.testing.expect(!admits(&task, 6, .@"continue", ready));
    // A Stop the user asked for takes it at once.
    task.runtime.cancel_requested = true;
    try std.testing.expectEqual(@as(?u64, null), standing(&task));
    task.runtime.cancel_requested = false;
    for ([_]task_state.RunPhase{ .stopped, .cancelled, .interrupted, .failed }) |phase| {
        runs[0] = completedRun(6);
        runs[0].?.terminal_payload.phase = phase;
        runs[0].?.terminal_payload.outcome = switch (phase) {
            .stopped => .stopped,
            .cancelled => .cancelled,
            .interrupted => .interrupted,
            else => .failed,
        };
        try std.testing.expectEqual(@as(?u64, null), standing(&task));
        try std.testing.expect(!admits(&task, 6, .decline, absent));
        try std.testing.expectEqual(@as(?Projection, null), projection(&task, ready, null));
    }
    runs[0] = completedRun(6);
    try std.testing.expectEqual(@as(?u64, 6), standing(&task));
    // A Run an edited message replaced is shown nowhere, its card neither.
    runs[0].?.superseded_by_run_id = 9;
    try std.testing.expectEqual(@as(?u64, null), standing(&task));
}

test "an Office request is withdrawn for good by an archive, a deletion or a message" {
    var runs = [_]?task_state.RunRecord{ completedRun(5), null };
    var task = testTask(&runs);
    try std.testing.expect(raise(&task, 5));
    // Archived, then restored: the request does not come back.
    task.durable.archived = true;
    withdraw(&task);
    task.durable.archived = false;
    try std.testing.expectEqual(@as(?u64, null), standing(&task));
    try std.testing.expectEqual(State.withdrawn, task.office_request.?.state);
    // A deletion that fails does not bring it back either.
    task.office_request = .{ .run_id = 5 };
    task.deletion = .deleting;
    try std.testing.expectEqual(@as(?u64, null), standing(&task));
    withdraw(&task);
    task.deletion = .idle;
    try std.testing.expectEqual(@as(?u64, null), standing(&task));
    // An answered request stays answered.
    task.office_request = .{ .run_id = 5, .state = .declined };
    withdraw(&task);
    try std.testing.expectEqual(State.declined, task.office_request.?.state);
    // The user's next Run makes an older Run's request stale.
    task.office_request = .{ .run_id = 5 };
    runs[1] = completedRun(6);
    try std.testing.expectEqual(@as(?u64, null), standing(&task));
    try std.testing.expect(!admits(&task, 5, .decline, absent));
}
