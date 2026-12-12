//! Application owns the loop-thread Native image decoder.
const std = @import("std");
const builtin = @import("builtin");
const image_metadata = @import("metawork_image_metadata");
const image_pixels = @import("metawork_image_pixels");
const app_platform = @import("platform.zig");

/// Decodes into `buffer` and returns pixels as they are meant to be displayed.
pub fn decode(context: ?*anyopaque, bytes: []const u8, buffer: []u8, max_pixels: usize) anyerror!image_pixels.Size {
    const self: *app_platform.Adapter = @ptrCast(@alignCast(context orelse return error.RuntimeUnavailable));
    if (std.Thread.getCurrentId() != self.main_thread_id) return error.WrongThread;
    const svc = self.services() orelse return error.RuntimeUnavailable;
    const decoded = try svc.decodeImage(bytes, buffer, max_pixels);
    if (decoded.rgba8.ptr != buffer.ptr or decoded.rgba8.len != decoded.width * decoded.height * 4) return error.InvalidImage;
    const size: image_pixels.Size = .{ .width = @intCast(decoded.width), .height = @intCast(decoded.height) };
    return if (decoder_keeps_stored_orientation) upright(std.heap.page_allocator, bytes, buffer, size) else size;
}

/// Compatibility `attachment_image_orientation.windows`: WIC hands back the
/// stored pixels and ignores Exif Orientation, while ImageIO on macOS
/// applies it. Product expects upright pixels on every platform.
const decoder_keeps_stored_orientation = builtin.os.tag == .windows;

/// Turns decoded stored pixels in `buffer` upright by the original's Exif
/// orientation and returns the displayed size. Metadata that cannot be read
/// leaves the pixels as decoded. The turned copy is wiped before it is freed.
fn upright(allocator: std.mem.Allocator, bytes: []const u8, buffer: []u8, size: image_pixels.Size) !image_pixels.Size {
    const orientation = (image_metadata.read(bytes) catch return size).orientation;
    if (orientation == .normal) return size;
    const stored = buffer[0..@intCast(size.pixels() * 4)];
    const turned = try image_pixels.orient(allocator, try .init(stored, size), orientation);
    defer turned.deinit(allocator);
    @memcpy(stored, turned.bytes);
    return turned.size;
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
        result: ?image_pixels.Size = null,
    };

    pub fn worker(ctx: ?*anyopaque, bytes: []const u8, buffer: []u8, pixels: usize, cancelled: *const std.atomic.Value(u32)) anyerror!image_pixels.Size {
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

/// A structurally complete baseline JPEG header with a JFIF APP0 and an Exif
/// APP1 carrying `orientation`; enough for the metadata reader, not a decoder.
fn exifJpeg(comptime orientation: u8) []const u8 {
    const tiff = "MM\x00*\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00" ++ [_]u8{orientation} ++ "\x00\x00\x00\x00\x00\x00";
    return "\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x02\x00\x00\x01\x00\x01\x00\x00" ++
        "\xff\xe1" ++ [_]u8{ 0, 2 + 6 + tiff.len } ++ "Exif\x00\x00" ++ tiff ++
        "\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x01\xff\xd9";
}

test "attachment image decode turns pixels upright by the original's Exif orientation" {
    // Stored 3x2, told apart by red:  A B C / D E F.
    var buffer: [4 * 6 + 8]u8 = @splat(0x55);
    for ("ABCDEF", 0..) |letter, index| buffer[index * 4 ..][0..4].* = .{ letter, 1, 2, 255 };
    const size = try upright(std.testing.allocator, exifJpeg(6), &buffer, .{ .width = 3, .height = 2 });
    try std.testing.expectEqual(image_pixels.Size{ .width = 2, .height = 3 }, size);
    var rows: [6]u8 = undefined;
    for (&rows, 0..) |*letter, index| letter.* = buffer[index * 4];
    try std.testing.expectEqualSlices(u8, "DAEBFC", &rows);
    // The rest of the caller's buffer is untouched.
    try std.testing.expect(std.mem.allEqual(u8, buffer[24..], 0x55));

    // Normal, missing or unreadable orientation leaves the pixels alone.
    for ([_][]const u8{ exifJpeg(1), "not an image" }) |bytes| {
        var plain: [24]u8 = undefined;
        for ("ABCDEF", 0..) |letter, index| plain[index * 4 ..][0..4].* = .{ letter, 1, 2, 255 };
        try std.testing.expectEqual(image_pixels.Size{ .width = 3, .height = 2 }, try upright(std.testing.allocator, bytes, &plain, .{ .width = 3, .height = 2 }));
        try std.testing.expectEqual(@as(u8, 'A'), plain[0]);
    }
}

test "attachment image decode turns pixels upright itself only on Windows" {
    const sdk = @import("native_sdk");
    const Probe = struct {
        fn call(_: ?*anyopaque, _: []const u8, pixels: []u8, _: usize) anyerror!sdk.platform.DecodedImage {
            for ("ABCDEF", 0..) |letter, index| pixels[index * 4 ..][0..4].* = .{ letter, 1, 2, 255 };
            return .{ .width = 3, .height = 2, .rgba8 = pixels[0..24] };
        }
    };
    var adapter = app_platform.Adapter.init(std.testing.io, std.Thread.getCurrentId());
    adapter.platform_services = .{ .decode_image_fn = Probe.call };
    var buffer: [24]u8 = undefined;
    const size = try decode(&adapter, exifJpeg(6), &buffer, 6);
    // The probe returns stored pixels, as WIC does. ImageIO applies the
    // orientation itself, so on macOS the adapter must not turn them again.
    const expected: image_pixels.Size = if (builtin.os.tag == .windows) .{ .width = 2, .height = 3 } else .{ .width = 3, .height = 2 };
    try std.testing.expectEqual(expected, size);
    try std.testing.expectEqual(@as(u8, if (builtin.os.tag == .windows) 'D' else 'A'), buffer[0]);
}
