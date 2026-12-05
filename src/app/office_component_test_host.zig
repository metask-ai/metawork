//! Test executable for process-boundary and Settings acceptance.
const std = @import("std");
const component = @import("office_component.zig");
const model = @import("metawork_product_office_component");
const instance = @import("single_instance_coordinator.zig");
const Engine = @import("metawork_http_transport").Engine;
const Adapter = @import("update_http_transport.zig").Adapter;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const io = init.io;
    var primary: instance.Coordinator = undefined;
    var report: instance.LaunchReport = .{};
    if (try primary.init(io, a, init.minimal.args, args[1], "office-component-fixture", false, true, &report) != .primary)
        return error.PrimaryRequired;
    defer primary.deinit();
    var engine: Engine = undefined;
    engine.init(init.gpa, io);
    defer engine.deinit();
    var adapter: Adapter = .{ .http = &engine, .download_consumer = .office_component };
    var local: component.TestDownload = .{ .archive = if (args.len == 3) args[2] else null };
    var coordinator = try component.Coordinator.init(init.gpa, io, args[1], @embedFile("office_component_manifest"), @import("metawork_product_identity").version, if (local.archive != null) local.transport() else adapter.transport(), null);
    defer coordinator.deinit();
    var buffer: [1024]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(io, &buffer);
    while (try input.interface.takeDelimiter('\n')) |line| {
        if (std.mem.eql(u8, line, "snapshot")) {
            const bytes = try std.json.Stringify.valueAlloc(init.gpa, coordinator.snapshot(), .{});
            defer init.gpa.free(bytes);
            try std.Io.File.stdout().writeStreamingAll(io, bytes);
        } else {
            const request = try std.json.parseFromSlice(struct { revision: u32, action: model.Action }, init.gpa, line, .{});
            defer request.deinit();
            try std.Io.File.stdout().writeStreamingAll(io, if (coordinator.request(request.value.revision, request.value.action)) "true" else "false");
        }
        try std.Io.File.stdout().writeStreamingAll(io, "\n");
    }
}
