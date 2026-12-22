//! Test executable for process-boundary acceptance.
const std = @import("std");
const component = @import("office_component.zig");
const data_directories = @import("data_directories.zig");
const download = @import("office_component_download.zig");
const model = @import("metawork_product_office_component");
const instance_lease = @import("instance_lease.zig");
const Engine = @import("metawork_http_transport").Engine;

// Count outgoing file requests at the boundary of the real HTTPS downloads.
const Meter = struct {
    inner: download.Fetcher,
    mirror: std.atomic.Value(usize) = .init(0),
    upstream: std.atomic.Value(usize) = .init(0),

    fn fetcher(self: *Meter) download.Fetcher {
        return .{ .context = self, .fetch_fn = fetch };
    }
    fn fetch(context: *anyopaque, input: *const model.Input, source: download.Source, sink: *std.Io.Writer, cancel: *std.Io.Event) download.Error!u16 {
        const meter: *Meter = @ptrCast(@alignCast(context));
        _ = (if (source == .mirror) &meter.mirror else &meter.upstream).fetchAdd(1, .monotonic);
        return meter.inner.fetch(input, source, sink, cancel);
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const io = init.io;
    // The data root's lease, as a MetaWork that owned it would hold it.
    var lease = (try instance_lease.tryAcquire(io, args[1])) orelse return error.PrimaryRequired;
    defer lease.deinit();
    var engine: Engine = undefined;
    engine.init(init.gpa, io);
    defer engine.deinit();
    var downloads: download.Http = .{ .engine = &engine };
    var local: component.TestFetcher = .{ .input_dir = if (args.len == 3) args[2] else null };
    var meter: Meter = .{ .inner = downloads.fetcher() };
    const components = try data_directories.path(a, args[1], .components);
    // Product's Runtime stands alone here, in place of Product Control.
    // Without a wake, reports are collected before each answer.
    const office = try component.TestHarness.create(init.gpa, io, components, @embedFile("office_input_lock"), if (local.input_dir != null) local.fetcher() else meter.fetcher(), null);
    defer office.destroy();
    office.start();
    var buffer: [1024]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(io, &buffer);
    while (try input.interface.takeDelimiter('\n')) |line| {
        office.drain();
        if (std.mem.eql(u8, line, "snapshot")) {
            const bytes = try std.json.Stringify.valueAlloc(init.gpa, office.snapshot(), .{});
            defer init.gpa.free(bytes);
            try std.Io.File.stdout().writeStreamingAll(io, bytes);
        } else if (std.mem.eql(u8, line, "diagnostics")) {
            const bytes = try std.json.Stringify.valueAlloc(init.gpa, .{
                .appVersion = @import("metawork_app_identity").version,
                .inputDigest = office.coordinator.installer.spec.sha256,
                .mirror = meter.mirror.load(.monotonic),
                .upstream = meter.upstream.load(.monotonic),
            }, .{});
            defer init.gpa.free(bytes);
            try std.Io.File.stdout().writeStreamingAll(io, bytes);
        } else {
            const request = try std.json.parseFromSlice(struct { revision: u32, action: model.Action }, init.gpa, line, .{});
            defer request.deinit();
            try std.Io.File.stdout().writeStreamingAll(io, if (office.request(request.value.revision, request.value.action)) "true" else "false");
        }
        try std.Io.File.stdout().writeStreamingAll(io, "\n");
    }
}
