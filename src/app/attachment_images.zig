//! Application owns the loop-thread Native image decoder.
const std = @import("std");
const product_control = @import("metawork_product_control");
const app_platform = @import("platform.zig");

pub fn decode(context: ?*anyopaque, bytes: []const u8, buffer: []u8, max_pixels: usize) anyerror!product_control.AttachmentImageSize {
    const self: *app_platform.Adapter = @ptrCast(@alignCast(context orelse return error.RuntimeUnavailable));
    if (std.Thread.getCurrentId() != self.main_thread_id) return error.WrongThread;
    const svc = self.services() orelse return error.RuntimeUnavailable;
    const decoded = try svc.decodeImage(bytes, buffer, max_pixels);
    if (decoded.rgba8.ptr != buffer.ptr or decoded.rgba8.len != decoded.width * decoded.height * 4) return error.InvalidImage;
    return .{ .width = @intCast(decoded.width), .height = @intCast(decoded.height) };
}

/// A worker owns its buffers until the loop finishes decoding or the worker
/// removes its pending request. The mutex covers both removal and decode.
pub const Queue = struct {
    adapter: *app_platform.Adapter = undefined,
    mutex: std.Io.Mutex = .init,
    first: ?*Job = null,
    closed: bool = false,

    const Job = struct {
        next: ?*Job,
        bytes: []const u8,
        buffer: []u8,
        pixels: usize,
        ready: std.Io.Event = .unset,
        result: ?product_control.AttachmentImageSize = null,
    };

    pub fn worker(ctx: ?*anyopaque, bytes: []const u8, buffer: []u8, pixels: usize, cancelled: *const std.atomic.Value(u32)) anyerror!product_control.AttachmentImageSize {
        const self: *Queue = @ptrCast(@alignCast(ctx.?));
        const io = self.adapter.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed or !app_platform.Adapter.notifyAgentEvents(self.adapter)) return error.RuntimeUnavailable;
        var job: Job = .{ .next = self.first, .bytes = bytes, .buffer = buffer, .pixels = pixels };
        self.first = &job;
        while (!job.ready.isSet()) {
            if (cancelled.load(.acquire) != 0) {
                var link = &self.first;
                while (link.* != &job) link = &link.*.?.next;
                link.* = job.next;
                return error.Cancelled;
            }
            self.mutex.unlock(io);
            job.ready.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(25) } }) catch {};
            self.mutex.lockUncancelable(io);
        }
        return job.result orelse error.InvalidImage;
    }

    pub fn drain(self: *Queue, adapter: *app_platform.Adapter, closing: bool) void {
        self.mutex.lockUncancelable(adapter.io);
        defer self.mutex.unlock(adapter.io);
        self.closed = self.closed or closing;
        while (self.first) |job| {
            self.first = job.next;
            if (!self.closed) job.result = decode(adapter, job.bytes, job.buffer, job.pixels) catch null;
            job.ready.set(adapter.io);
        }
    }
};

test "attachment image decode calls Native exactly once on the loop thread" {
    const sdk = @import("native_sdk");
    const Probe = struct {
        calls: usize = 0,
        fn call(ctx: ?*anyopaque, _: []const u8, pixels: []u8, _: usize) anyerror!sdk.platform.DecodedImage {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            @memset(pixels, 0);
            return .{ .width = 1, .height = 1, .rgba8 = pixels };
        }
    };
    var probe: Probe = .{};
    var adapter = app_platform.Adapter.init(std.testing.io, std.Thread.getCurrentId());
    adapter.platform_services = .{ .context = &probe, .decode_image_fn = Probe.call };
    var pixels: [4]u8 = undefined;
    _ = try decode(&adapter, "image", &pixels, 1);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    adapter.main_thread_id +%= 1;
    try std.testing.expectError(error.WrongThread, decode(&adapter, "image", &pixels, 1));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}
