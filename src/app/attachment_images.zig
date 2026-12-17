//! Application owns the Native image decoder. The SDK lets any thread call
//! it, several at once, so Product's workers decode without the loop.
const std = @import("std");
const image_pixels = @import("metawork_image_pixels");
const app_platform = @import("platform.zig");

/// Decodes into `buffer` and returns pixels as they are meant to be displayed:
/// the SDK's decoder turns them upright by the original's Exif orientation on
/// every platform. Product's workers call this until Product Control has shut
/// their executors down, which the Application does before it stops the
/// platform services read here.
pub fn decode(context: ?*anyopaque, bytes: []const u8, buffer: []u8, max_pixels: usize) anyerror!image_pixels.Size {
    const self: *app_platform.Adapter = @ptrCast(@alignCast(context orelse return error.RuntimeUnavailable));
    const svc = self.services() orelse return error.RuntimeUnavailable;
    const decoded = try svc.decodeImage(bytes, buffer, max_pixels);
    if (decoded.rgba8.ptr != buffer.ptr or decoded.rgba8.len != decoded.width * decoded.height * 4) return error.InvalidImage;
    return .{ .width = @intCast(decoded.width), .height = @intCast(decoded.height) };
}

test "attachment image decode calls Native exactly once from any thread" {
    const sdk = @import("native_sdk");
    const Probe = struct {
        calls: std.atomic.Value(usize) = .init(0),
        fn call(ctx: ?*anyopaque, _: []const u8, pixels: []u8, _: usize) anyerror!sdk.platform.DecodedImage {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = self.calls.fetchAdd(1, .monotonic);
            @memset(pixels[0..4], 0);
            return .{ .width = 1, .height = 1, .rgba8 = pixels[0..4] };
        }
        fn worker(adapter: *app_platform.Adapter, result: *anyerror!image_pixels.Size) void {
            var pixels: [4]u8 = undefined;
            result.* = decode(adapter, "image", &pixels, 1);
        }
    };
    var probe: Probe = .{};
    var adapter = app_platform.Adapter.init(std.testing.io, std.Thread.getCurrentId());
    adapter.platform_services = .{ .context = &probe, .decode_image_fn = Probe.call };
    var pixels: [4]u8 = undefined;
    _ = try decode(&adapter, "image", &pixels, 1);
    try std.testing.expectEqual(@as(usize, 1), probe.calls.load(.monotonic));
    var result: anyerror!image_pixels.Size = error.NotRun;
    const thread = try std.Thread.spawn(.{}, Probe.worker, .{ &adapter, &result });
    thread.join();
    try std.testing.expectEqual(image_pixels.Size{ .width = 1, .height = 1 }, try result);
    try std.testing.expectEqual(@as(usize, 2), probe.calls.load(.monotonic));
    // Without the platform services there is no decoder to call.
    adapter.platform_services = null;
    try std.testing.expectError(error.RuntimeUnavailable, decode(&adapter, "image", &pixels, 1));
}

/// A structurally complete baseline JPEG header with a JFIF APP0 and an Exif
/// APP1 carrying `orientation`; enough for the metadata reader, not a decoder.
fn exifJpeg(comptime orientation: u8) []const u8 {
    const tiff = "MM\x00*\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00" ++ [_]u8{orientation} ++ "\x00\x00\x00\x00\x00\x00";
    return "\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x02\x00\x00\x01\x00\x01\x00\x00" ++
        "\xff\xe1" ++ [_]u8{ 0, 2 + 6 + tiff.len } ++ "Exif\x00\x00" ++ tiff ++
        "\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x01\xff\xd9";
}

test "attachment image decode hands the SDK's pixels on as decoded, whatever the Exif orientation" {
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
    // The SDK's decoder has already turned the pixels upright, on Windows as
    // on macOS; the adapter must not turn them a second time.
    const size = try decode(&adapter, exifJpeg(6), &buffer, 6);
    try std.testing.expectEqual(image_pixels.Size{ .width = 3, .height = 2 }, size);
    try std.testing.expectEqualSlices(u8, "ABCD", &.{ buffer[0], buffer[4], buffer[8], buffer[12] });
}
