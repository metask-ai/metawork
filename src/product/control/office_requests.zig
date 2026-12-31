//! Product Control's part in a Task's Office request: giving the Tasks the
//! component as it is now, so that each answers its waiting call, and
//! publishing the component's state.
//!
//! The request and every rule about it are the Task's (task/office_request.zig);
//! the component's state and which actions it takes are the component's.

const std = @import("std");
const control = @import("runtime.zig");
const Runtime = control.Runtime;
const product_task = @import("metawork_product_task");
const office_component = @import("metawork_product_office_component");

/// Lets each Task answer the call its Run waits with, if the component or
/// the user decided it. True when a Task's request changed.
pub fn settle(self: *Runtime) bool {
    // Shutting down, every wait ends with its Run.
    if (self.shutting_down) return false;
    var buffer: [4096]u8 = undefined;
    const settled = self.task_runtime.settleOfficeRequests(component(self, &buffer));
    // Nothing else may wake this thread again: look once more.
    if (settled.undelivered) _ = self.change_notifier.notify();
    return settled.changed;
}

/// The user's no on a Task's card.
pub fn decline(self: *Runtime, task_id: u64, run_id: u64, request_id: u64) bool {
    var buffer: [4096]u8 = undefined;
    return self.task_runtime.declineOfficeRequest(task_id, run_id, request_id, component(self, &buffer));
}

/// The component's facts a waiting call goes by. `buffer` holds the
/// interpreter's path.
fn component(self: *const Runtime, buffer: *[4096]u8) product_task.OfficeComponent {
    const jobs = self.office_jobs orelse return .unavailable;
    const view = self.office_python.snapshot();
    if (self.office_python.ready()) |generation| {
        const python = jobs.interpreter_fn(jobs.context, generation, buffer) orelse return .unavailable;
        return .{ .ready = .{ .python = python, .version = view.version } };
    }
    return if (view.busy()) .working else .asks;
}

/// `context.officeComponent`: the component's state and the actions it
/// offers a Task's card, which are all the card shows. Without Application's
/// installer there is nothing to offer: any action would be refused.
pub fn writeComponent(self: *const Runtime, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const view = self.office_python.snapshot();
    const installer = self.office_jobs != null;
    try writer.print("{{\"phase\":\"{s}\",\"reason\":", .{@tagName(view.phase)});
    if (view.reason) |why| try writer.print("\"{s}\"", .{@tagName(why)}) else try writer.writeAll("null");
    try writer.print(",\"revision\":{d},\"version\":", .{view.revision});
    try std.json.Stringify.value(view.version, .{}, writer);
    try writer.writeAll(",\"python\":");
    try std.json.Stringify.value(view.python, .{}, writer);
    try writer.print(",\"bytes\":\"{d}\",\"installedBytes\":\"{d}\",\"received\":\"{d}\",\"cancelledStage\":", .{ view.bytes, view.installedBytes, view.received });
    if (view.cancelled_stage) |stage| try writer.print("\"{s}\"", .{@tagName(stage)}) else try writer.writeAll("null");
    try writer.writeAll(",\"actions\":[");
    var first = true;
    for ([_]office_component.Action{ .install, .repair, .cancel }) |offered| {
        if (!installer or !self.office_python.offers(offered)) continue;
        if (!first) try writer.writeByte(',');
        first = false;
        try writer.print("\"{s}\"", .{@tagName(offered)});
    }
    try writer.writeAll("]}");
}
