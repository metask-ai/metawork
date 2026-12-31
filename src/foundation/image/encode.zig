//! Encodes RGBA8 pixel images, with the format chosen by the options: one
//! entry with the format as a parameter, as image libraries commonly offer.
//! Each format keeps its options and errors in its own file under encode/,
//! which is not a module of its own. Pure: the result belongs to the
//! caller, and every buffer an encoder allocates and does not return is
//! wiped before it is freed.
//!
//! How large an image may be is never decided here: the caller names the
//! size and the byte budget, and this only keeps to them.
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

/// Encodes at `size`, scaling the image down to it first when the two
/// differ. A size larger than the image on either side is invalid: this
/// never scales up. The scaled copy is wiped.
pub fn encodeScaled(allocator: std.mem.Allocator, image: pixels.Image, size: pixels.Size, options: Options) Error![]u8 {
    try image.validate();
    if (size.width > image.size.width or size.height > image.size.height) return error.InvalidImage;
    if (std.meta.eql(size, image.size)) return encode(allocator, image, options);
    const scaled = try pixels.downsample(allocator, image, size);
    defer scaled.deinit(allocator);
    return encode(allocator, scaled.image(), options);
}

pub const Bounded = struct {
    bytes: []u8,
    /// What the bytes hold: `size`, or smaller when that did not fit.
    size: pixels.Size,
};

/// Encodes at `size` and, while the result is over `max_bytes`, shrinks it
/// in proportion to the overshoot and encodes again. Each attempt that does
/// not fit is wiped. `error.ImageTooLarge` when even one pixel does not fit.
pub fn encodeBounded(allocator: std.mem.Allocator, image: pixels.Image, size: pixels.Size, max_bytes: usize, options: Options) (Error || error{ImageTooLarge})!Bounded {
    var target = size;
    while (true) {
        const bytes = try encodeScaled(allocator, image, target, options);
        if (bytes.len <= max_bytes) return .{ .bytes = bytes, .size = target };
        // Encoded bytes grow roughly with the pixel count; aim a tenth under.
        const budget = target.pixels() * @as(u64, max_bytes) / @as(u64, bytes.len) * 9 / 10;
        wipe(allocator, bytes);
        if (target.pixels() == 1) return error.ImageTooLarge;
        target = target.fit(budget);
    }
}

fn wipe(allocator: std.mem.Allocator, bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    // Allocator.free may overwrite the zeros with its debug poison.
    allocator.rawFree(bytes, .of(u8), @returnAddress());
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

/// Value noise with grain: compresses like a photograph, not like a flat fill.
fn noise(allocator: std.mem.Allocator, size: pixels.Size) ![]u8 {
    const rgba = try allocator.alloc(u8, @intCast(size.pixels() * 4));
    for (0..size.height) |y| for (0..size.width) |x| {
        const seed: u64 = (@as(u64, x / 8) *% 73856093) ^ (@as(u64, y / 8) *% 19349663);
        const grain: u64 = (@as(u64, x) *% 2654435761) ^ (@as(u64, y) *% 40503);
        const value: u8 = @truncate((seed *% 0x9e3779b97f4a7c15 >> 56) +% (grain & 31));
        rgba[(y * size.width + x) * 4 ..][0..4].* = .{ value, value +% 40, value +% 90, 255 };
    };
    return rgba;
}

test "a scaled encoding never scales up and leaves the image alone at its own size" {
    const a = std.testing.allocator;
    const size: pixels.Size = .{ .width = 40, .height = 30 };
    const rgba = try noise(a, size);
    defer a.free(rgba);
    const image = try pixels.Image.init(rgba, size);
    const metadata = @import("metawork_image_metadata");
    const same = try encodeScaled(a, image, size, .{ .png = .{} });
    defer a.free(same);
    const direct = try encode(a, image, .{ .png = .{} });
    defer a.free(direct);
    try std.testing.expectEqualSlices(u8, direct, same);
    const smaller = try encodeScaled(a, image, .{ .width = 20, .height = 15 }, .{ .png = .{} });
    defer a.free(smaller);
    try std.testing.expectEqual(pixels.Size{ .width = 20, .height = 15 }, (try metadata.read(smaller)).size);
    try std.testing.expectError(error.InvalidImage, encodeScaled(a, image, .{ .width = 41, .height = 30 }, .{ .png = .{} }));
    try std.testing.expectError(error.InvalidImage, encodeScaled(a, image, .{ .width = 40, .height = 31 }, .{ .png = .{} }));
}

test "a bounded encoding shrinks until it fits and says what it holds" {
    const a = std.testing.allocator;
    const metadata = @import("metawork_image_metadata");
    const size: pixels.Size = .{ .width = 300, .height = 200 };
    const rgba = try noise(a, size);
    defer a.free(rgba);
    const image = try pixels.Image.init(rgba, size);
    for ([_]Options{ .{ .png = .{} }, .{ .jpeg = .{ .quality = 85 } } }) |options| {
        const whole = try encode(a, image, options);
        defer a.free(whole);
        // Room for all of it: one attempt at the size asked for.
        const roomy = try encodeBounded(a, image, size, whole.len, options);
        defer a.free(roomy.bytes);
        try std.testing.expectEqual(size, roomy.size);
        try std.testing.expectEqualSlices(u8, whole, roomy.bytes);
        // A quarter of the room: smaller, the same shape, and within it.
        const tight = try encodeBounded(a, image, size, whole.len / 4, options);
        defer a.free(tight.bytes);
        try std.testing.expect(tight.bytes.len <= whole.len / 4);
        try std.testing.expect(tight.size.pixels() < size.pixels());
        try std.testing.expectEqual(tight.size, (try metadata.read(tight.bytes)).size);
        const ratio = @as(f64, @floatFromInt(tight.size.width)) / @as(f64, @floatFromInt(tight.size.height));
        try std.testing.expect(@abs(ratio - 1.5) < 0.1);
    }
    try std.testing.expectError(error.ImageTooLarge, encodeBounded(a, image, size, 8, .{ .png = .{} }));
}

test "a bounded encoding leaves nothing allocated when it gives up or runs out of memory" {
    const rgba = try noise(std.testing.allocator, .{ .width = 24, .height = 16 });
    defer std.testing.allocator.free(rgba);
    const image = try pixels.Image.init(rgba, .{ .width = 24, .height = 16 });
    const Case = struct {
        fn run(allocator: std.mem.Allocator, value: pixels.Image) !void {
            const bounded = encodeBounded(allocator, value, value.size, 400, .{ .png = .{} }) catch |err| switch (err) {
                error.ImageTooLarge => return,
                else => return err,
            };
            allocator.free(bounded.bytes);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{image});
}
