//! A Task's Office request: the Run whose LoadOfficeDependencies found the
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
};

/// What the user may do on the card. `install`, `repair` and `cancel` are
/// the component's to carry out; the Task only says whether its request
/// still stands for them.
pub const Answer = enum { install, repair, cancel, decline, @"continue" };

/// What the Renderer shows, or null for no card.
pub const Projection = struct {
    run_id: u64,
    can_decline: bool,
    can_continue: bool,
};

/// The Run a request was raised by. A Run that is not the Task's latest
/// raises nothing, and a Run asking again leaves its request as it is, as
/// does an older Run's; a newer Run's replaces it. False when nothing
/// changed.
pub fn raise(task: *Task, run_id: u64) bool {
    if (run_id == 0 or run_id != task_policy.runHistoryHighWater(task)) return false;
    if (task.office_request) |request| if (request.run_id >= run_id) return false;
    task.office_request = .{ .run_id = run_id };
    return true;
}

/// The Run of the request that still stands: it is the Task's latest Run's,
/// the user has not answered it, and the Task is open, not archived, not
/// being deleted and holds no waiting input. A message the user sends, an
/// archive or a deletion ends it at once.
pub fn standing(task: *const Task) ?u64 {
    const request = task.office_request orelse return null;
    if (request.state != .open or request.run_id != task_policy.runHistoryHighWater(task)) return null;
    if (task.read_only_history != null or task.durable.archived or task.deletion != .idle) return null;
    if (task_policy.taskLifecycle(task) != .open) return null;
    for (task.input_submissions.items) |submission| if (submission.state == .waiting) return null;
    return request.run_id;
}

/// Whether the request for `run_id` admits `answer`. Declining waits while
/// the component is busy, so a download never runs for a declined request.
/// Continuing needs the component ready, the Run that asked to have ended
/// normally and the Task to be idle.
pub fn admits(task: *const Task, run_id: u64, answer: Answer, facts: Facts) bool {
    if (standing(task) != run_id) return false;
    return switch (answer) {
        .install, .repair, .cancel => true,
        .decline => !facts.busy,
        .@"continue" => facts.ready and runCompleted(task, run_id) and !task_policy.hasActiveOperation(task),
    };
}

pub fn projection(task: *const Task, facts: Facts) ?Projection {
    const run_id = standing(task) orelse return null;
    return .{
        .run_id = run_id,
        .can_decline = admits(task, run_id, .decline, facts),
        .can_continue = admits(task, run_id, .@"continue", facts),
    };
}

/// Ends the request with the user's answer; only an admitted one.
pub fn settle(task: *Task, answer: Answer) void {
    const request = &task.office_request.?;
    request.state = switch (answer) {
        .decline => .declined,
        .@"continue" => .continued,
        .install, .repair, .cancel => unreachable,
    };
}

fn runCompleted(task: *const Task, run_id: u64) bool {
    const run = task_state.findRun(task.durable.runs, run_id) orelse return false;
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

test "an Office request is raised only by the Task's latest Run, once" {
    var runs = [_]?task_state.RunRecord{ completedRun(1), completedRun(2) };
    var task = testTask(&runs);
    try std.testing.expect(!raise(&task, 1));
    try std.testing.expect(!raise(&task, 3));
    try std.testing.expect(raise(&task, 2));
    try std.testing.expect(!raise(&task, 2));
    // An answer is not reopened by the same Run asking again.
    settle(&task, .decline);
    try std.testing.expect(!raise(&task, 2));
    try std.testing.expectEqual(State.declined, task.office_request.?.state);
    try std.testing.expectEqual(@as(?Projection, null), projection(&task, ready));
}

test "an Office request continues only when the component is ready, its Run completed and the Task idle" {
    var runs = [_]?task_state.RunRecord{completedRun(4)};
    var task = testTask(&runs);
    try std.testing.expect(raise(&task, 4));
    try std.testing.expectEqual(Projection{ .run_id = 4, .can_decline = true, .can_continue = false }, projection(&task, .{}).?);
    try std.testing.expectEqual(Projection{ .run_id = 4, .can_decline = false, .can_continue = false }, projection(&task, .{ .busy = true }).?);
    try std.testing.expectEqual(Projection{ .run_id = 4, .can_decline = true, .can_continue = true }, projection(&task, ready).?);
    // The wrong Run, or one that did not end normally, cannot continue.
    try std.testing.expect(!admits(&task, 3, .@"continue", ready));
    runs[0].?.terminal_payload.phase = .failed;
    runs[0].?.terminal_payload.outcome = .failed;
    try std.testing.expect(!admits(&task, 4, .@"continue", ready));
    try std.testing.expect(admits(&task, 4, .install, .{}));
    runs[0] = completedRun(4);
    // A Task that is busy cannot continue.
    task.verifying_run_id = 4;
    try std.testing.expect(!admits(&task, 4, .@"continue", ready));
    task.verifying_run_id = null;
    try std.testing.expect(admits(&task, 4, .@"continue", ready));
    // Continuing ends the request: a second continue is refused.
    settle(&task, .@"continue");
    try std.testing.expect(!admits(&task, 4, .@"continue", ready));
    try std.testing.expectEqual(@as(?Projection, null), projection(&task, ready));
}

test "an Office request ends with a new Run, an archive, a deletion or a waiting input" {
    var runs = [_]?task_state.RunRecord{ completedRun(5), null };
    var task = testTask(&runs);
    try std.testing.expect(raise(&task, 5));
    try std.testing.expectEqual(@as(?u64, 5), standing(&task));
    task.durable.archived = true;
    try std.testing.expectEqual(@as(?u64, null), standing(&task));
    task.durable.archived = false;
    task.deletion = .deleting;
    try std.testing.expectEqual(@as(?u64, null), standing(&task));
    try std.testing.expect(!admits(&task, 5, .install, .{}));
    task.deletion = .idle;
    task.runtime.close_requested = true;
    try std.testing.expectEqual(@as(?u64, null), standing(&task));
    task.runtime.close_requested = false;
    try std.testing.expectEqual(@as(?u64, 5), standing(&task));
    // A message waiting to start its Run ends it too.
    try task.input_submissions.append(std.testing.allocator, .{
        .submission = .{ .operation_id_len = 1 },
        .input = .{ .text = .{ .value = @constCast("next") } },
        .payload = null,
    });
    defer task.input_submissions.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, null), standing(&task));
    task.input_submissions.items[0].state = .failed;
    try std.testing.expectEqual(@as(?u64, 5), standing(&task));
    // The user's next message starts a newer Run.
    runs[1] = completedRun(6);
    try std.testing.expectEqual(@as(?u64, null), standing(&task));
    try std.testing.expect(!admits(&task, 5, .decline, .{}));
}
