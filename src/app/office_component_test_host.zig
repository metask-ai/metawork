//! Test executable for process-boundary and Settings acceptance.
const std = @import("std");
pub const component = @import("office_component.zig");
const model = @import("metawork_product_office_component");
const instance = @import("single_instance_coordinator.zig");
const Engine = @import("metawork_http_transport").Engine;
const Adapter = @import("update_http_transport.zig").Adapter;

pub const manifest = @embedFile("office_component_manifest");
pub const app_version = @import("metawork_product_identity").version;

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
        } else if (std.mem.indexOf(u8, line, "\"command\"") != null) {
            try taskFixture(&coordinator, io, init.gpa, line, &local);
        } else {
            const request = try std.json.parseFromSlice(struct { revision: u32, action: model.Action }, init.gpa, line, .{});
            defer request.deinit();
            try std.Io.File.stdout().writeStreamingAll(io, if (coordinator.request(request.value.revision, request.value.action)) "true" else "false");
        }
        try std.Io.File.stdout().writeStreamingAll(io, "\n");
    }
}

fn taskFixture(c: *component.Coordinator, io: std.Io, a: std.mem.Allocator, line: []const u8, downloads: *component.TestDownload) !void {
    const req = try std.json.parseFromSlice(struct {
        command: enum { query, card, act, calls },
        task: u64,
        run: u64 = 1,
        ticket: []const u8 = "",
        revision: u32 = 0,
        action: ?model.TaskAction = null,
    }, a, line, .{});
    defer req.deinit();
    const r = req.value;
    const bytes = switch (r.command) {
        .query => try c.dependencies(a, r.task, r.run, true),
        .card => if (c.taskCard(r.task)) |card| try std.json.Stringify.valueAlloc(a, .{
            .requestId = @as([]const u8, &card.ticket),
            .canContinue = card.component.phase == .ready,
            .component = card.component,
        }, .{}) else try a.dupe(u8, "null"),
        .act => try std.json.Stringify.valueAlloc(a, c.taskAction(r.task, r.ticket, r.revision, r.action orelse return error.MissingAction), .{}),
        .calls => try std.json.Stringify.valueAlloc(a, downloads.calls.load(.acquire), .{}),
    };
    defer a.free(bytes);
    try std.Io.File.stdout().writeStreamingAll(io, bytes);
}
