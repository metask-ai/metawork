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
