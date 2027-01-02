//! Product Control's part in a Run's SeparateTask calls: what starting a Task
//! or reading one comes to, and what its card shows. A call comes in and is
//! answered where ManageScheduledTasks' calls are
//! (`scheduled_task_requests.zig`). Task owns who started whom, and which turn
//! may ask; the Agent contract owns the tool's text.

const std = @import("std");
const control = @import("runtime.zig");
const Runtime = control.Runtime;
const requests = @import("scheduled_task_requests.zig");
const tool = @import("metawork_agent_contract").separate_task;
const product_task = @import("metawork_product_task");

/// What a call comes to, or null for one of another tool's. `answerable` says
/// whether there is room to tell what was done: without it nothing is.
pub fn respond(self: *Runtime, a: std.mem.Allocator, call: *const requests.Call, answerable: bool) std.mem.Allocator.Error!?tool.Outcome {
    const request = try decode(a, call.arguments.bytes) orelse return null;
    if (!answerable) return .{ .refused = .unavailable };
    const run = self.task_runtime.scheduledTasksRun(call.task_id, call.run_id) orelse return .{ .refused = .cancelled };
    if (!run.sent_by_user) return .{ .refused = .not_available };
    if (run.stopping or self.shutting_down) return .{ .refused = .cancelled };
    switch (request) {
        .start => |start| {
            const selection = requests.selectionFor(self, run.source_id, run.model_id) orelse return .{ .refused = .model_unavailable };
            // As the card shows them: a credential it hides does not go along.
            const title = try requests.projected(self, a, start.title);
            const instruction = try requests.projected(self, a, start.instruction);
            const id = self.createSeparateTask(selection, run.cap, .{
                .by_task = call.task_id,
                .by_run = call.run_id,
                .reasoning_effort = run.reasoning_effort,
                .title = title,
                .first = .{ .quoted = &.{.{ .text = product_task.quote.briefMessage(title), .quotes = &.{.{ .source = .brief, .text = instruction }} }} },
            }) catch |err| return .{ .refused = refusedFor(err) };
            // Nothing that can fail comes after: a refusal says nothing started.
            return .{ .started = if (self.task_runtime.startedTask(call.task_id, id)) |task| shown(task) else .{ .id = id, .title = title, .state = "queued", .folder = "" } };
        },
        .read => |id| {
            const task = self.task_runtime.startedTask(call.task_id, id) orelse return .{ .refused = .not_found };
            var replies: std.ArrayList([]const u8) = .empty;
            var left: usize = tool.max_replies_bytes;
            var before: ?u64 = null;
            const more = while (self.task_runtime.finalReplyBefore(task.id, before)) |reply| {
                before = reply.run_id;
                const text = try requests.projected(self, a, reply.text);
                const size = (try std.json.Stringify.valueAlloc(a, text, .{})).len + 1;
                if (size > left) {
                    // The newest alone may be cut: the others are whole or not there.
                    if (replies.items.len == 0) try replies.append(a, text[0..product_task.quote.jsonPrefix(text, left - 3)]);
                    break true;
                }
                left -= size;
                try replies.append(a, text);
            } else false;
            return .{ .read = .{ .task = shown(task), .replies = replies.items, .more = more } };
        },
    }
}

/// Writes the card of a call that waits on the user, which only a start does.
pub fn writePreview(self: *Runtime, a: std.mem.Allocator, call: product_task.Runtime.ScheduledTasksPreviewWanted, card: *std.Io.Writer) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    const start = switch (try decode(a, call.arguments) orelse return error.WriteFailed) {
        .start => |start| start,
        .read => return error.WriteFailed,
    };
    const folder = self.workspace.facts(self.task_runtime.taskWorkspaceId(call.task_id) orelse return error.WriteFailed) orelse return error.WriteFailed;
    const text = self.liveViewText();
    try card.writeAll("{\"kind\":\"separate_task\",\"title\":");
    text.writeJson(card, start.title) catch return error.WriteFailed;
    try card.writeAll(",\"instruction\":");
    text.writeJson(card, start.instruction) catch return error.WriteFailed;
    // Null: a new folder is made for it.
    try card.writeAll(",\"folder\":");
    if (folder.kind == .manual) (text.writeJson(card, folder.canonical_root) catch return error.WriteFailed) else try card.writeAll("null");
    try card.writeByte('}');
}

fn decode(a: std.mem.Allocator, arguments: []const u8) std.mem.Allocator.Error!?tool.Request {
    var refusal: tool.Refusal = .unavailable;
    const parsed = tool.parse(a, arguments, &refusal) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return parsed.request;
}

/// The Task keeps both texts without the credentials MetaWork knows.
fn shown(task: product_task.Runtime.StartedTask) tool.Task {
    return .{ .id = task.id, .title = task.title, .state = if (task.state) |state| @tagName(state) else null, .folder = task.folder };
}

fn refusedFor(err: control.Error) tool.Refusal {
    return switch (err) {
        error.InvalidTaskTitle => .title,
        error.ExecutorShuttingDown => .cancelled,
        error.ModelSelectionChanged, error.ExecutionUnavailable, error.InvalidTaskModel => .model_unavailable,
        error.UnknownWorkspace,
        error.InvalidWorkspace,
        error.WorkspaceUnavailable,
        error.WorkspaceCapacity,
        error.WorkspaceEpochMismatch,
        error.WorkspaceRemovalInProgress,
        => .workspace_unavailable,
        else => .unavailable,
    };
}
