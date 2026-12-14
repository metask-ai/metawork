//! Encodes RGBA8 pixel images, with the format chosen by the options: one
//! entry with the format as a parameter, as image libraries commonly offer.
//! Each format keeps its options and errors in its own file under encode/,
//! which is not a module of its own. Pure: the result belongs to the
//! caller, and every buffer an encoder allocates and does not return is
//! wiped before it is freed.
const std = @import("std");
const pixels = @import("metawork_image_pixels");
const png = @import("encode/png.zig");
const jpeg = @import("encode/jpeg.zig");

pub const Options = union(enum) {
    png: png.Options,
    jpeg: jpeg.Options,
};

pub const Error = error{ InvalidImage, InvalidQuality, NotOpaque, OutOfMemory, WriteFailed };

pub fn encode(allocator: std.mem.Allocator, image: pixels.Image, options: Options) Error![]u8 {
    return switch (options) {
        .png => |format| png.encode(allocator, image, format),
        .jpeg => |format| jpeg.encode(allocator, image, format),
    };
}

test {
    _ = png;
    _ = jpeg;
}

test "the options pick the format" {
    const rgba: [16]u8 = @splat(255);
    const image = try pixels.Image.init(&rgba, .{ .width = 2, .height = 2 });
    const as_png = try encode(std.testing.allocator, image, .{ .png = .{} });
    defer std.testing.allocator.free(as_png);
    try std.testing.expectEqual(.png, (try @import("metawork_image_metadata").read(as_png)).format);
    const as_jpeg = try encode(std.testing.allocator, image, .{ .jpeg = .{ .quality = 85 } });
    defer std.testing.allocator.free(as_jpeg);
    try std.testing.expectEqual(.jpeg, (try @import("metawork_image_metadata").read(as_jpeg)).format);
}
