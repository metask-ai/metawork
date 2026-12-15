//! Product Control's part in a Task's Office request: handing the requests
//! Runs raised to their Tasks, carrying the user's answer on the card to the
//! Task and, for the component's own actions, to the component, and
//! publishing the component's state.
//!
//! The request and every rule about it are the Task's (task/office_request.zig);
//! the component's state and which actions it takes are the component's.
//! Control decides neither: it gives the Task the component's facts by
//! value, asks the component, and runs the command the component starts
//! through Application's port.

const std = @import("std");
const control = @import("runtime.zig");
const Runtime = control.Runtime;
const product_task = @import("metawork_product_task");
const office_component = @import("metawork_product_office_component");
const office_handoff = @import("office_handoff.zig");

/// The component's facts a Task's request rules read.
pub fn facts(self: *const Runtime) product_task.OfficeFacts {
    const view = self.office_python.snapshot();
    return .{ .ready = view.phase == .ready, .busy = view.busy(), .not_installed = view.phase == .not_installed };
}

/// Hands each request Runs raised since the last pass to its Task, which
/// keeps it only for its latest Run. True when a Task's request changed.
pub fn takeRaised(self: *Runtime) bool {
    var buffer: [office_handoff.capacity]office_handoff.Request = undefined;
    var changed = false;
    for (self.office_handoff.take(self.io, &buffer)) |request|
        changed = self.task_runtime.raiseOfficeRequest(request.task_id, request.run_id) or changed;
    return changed;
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
