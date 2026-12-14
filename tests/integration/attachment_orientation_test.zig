//! Decodes Exif-oriented JPEG through the Application attachment decoder
//! with the platform's own decoder (WIC on Windows, ImageIO on macOS).
//! Whichever side applies the orientation, Product must get upright pixels.
const std = @import("std");
const builtin = @import("builtin");
const sdk = @import("native_sdk");
const app = @import("metawork_app");
const encode = @import("metawork_image_encode");
const pixels = @import("metawork_image_pixels");
pub const std_options = @import("desktop").std_options;

const width = 64;
const height = 32;

/// Four flat quadrants of 32x16, so every 16x16 JPEG MCU holds one colour.
const quadrants = [4][3]u8{ .{ 220, 30, 30 }, .{ 30, 200, 40 }, .{ 30, 40, 220 }, .{ 240, 240, 240 } };

fn quadrant(x: usize, y: usize) usize {
    return @as(usize, @intFromBool(x >= width / 2)) + 2 * @as(usize, @intFromBool(y >= height / 2));
}

/// Where the stored pixel (x, y) is displayed, from the TIFF Orientation
/// meaning of row 0 and column 0.
fn displayed(orientation: u8, x: usize, y: usize) [2]usize {
    const w = width;
    const h = height;
    return switch (orientation) {
        1 => .{ x, y },
        2 => .{ w - 1 - x, y },
        3 => .{ w - 1 - x, h - 1 - y },
        4 => .{ x, h - 1 - y },
        5 => .{ y, x },
        6 => .{ h - 1 - y, x },
        7 => .{ h - 1 - y, w - 1 - x },
        else => .{ y, w - 1 - x },
    };
}

/// APP1 Exif with a big-endian IFD0 holding only Orientation.
fn exif(orientation: u8) [36]u8 {
    var segment: [36]u8 = undefined;
    @memcpy(segment[0..10], "\xff\xe1\x00\x22Exif\x00\x00");
    @memcpy(segment[10..36], "MM\x00*\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00");
    segment[29] = orientation;
    return segment;
}

test "attachment decode hands Product upright pixels for every Exif orientation" {
    const a = std.testing.allocator;
    const headless = try a.create(sdk.platform.NullPlatform);
    defer a.destroy(headless);
    headless.* = .init(.{});
    var services: sdk.platform.PlatformServices = .{};
    sdk.platform.installHeadlessImageCodec(@tagName(builtin.os.tag), headless, &services);

    var stored: [width * height * 4]u8 = undefined;
    for (0..height) |y| for (0..width) |x| {
        const colour = quadrants[quadrant(x, y)];
        stored[(y * width + x) * 4 ..][0..4].* = .{ colour[0], colour[1], colour[2], 255 };
    };
    const jpeg = try encode.encode(a, try pixels.Image.init(&stored, .{ .width = width, .height = height }), .{ .jpeg = .{ .quality = 95 } });
    defer a.free(jpeg);
    // Foundation's JPEG starts with SOI and a 16-byte JFIF APP0; Exif follows.
    try std.testing.expectEqualSlices(u8, "\xff\xd8\xff\xe0\x00\x10JFIF\x00", jpeg[0..11]);

    for (1..9) |raw| {
        const orientation: u8 = @intCast(raw);
        const file = try std.mem.concat(a, u8, &.{ jpeg[0..20], &exif(orientation), jpeg[20..] });
        defer a.free(file);
        var buffer: [width * height * 4]u8 = undefined;
        const size = try app.testDecodeAttachmentImage(std.testing.io, services, file, &buffer, width * height);
        const expected: pixels.Size = if (orientation >= 5) .{ .width = height, .height = width } else .{ .width = width, .height = height };
        try std.testing.expectEqual(expected, size);
        // The centre of each stored quadrant must show its colour where the
        // orientation puts it.
        for ([_][2]usize{ .{ 16, 8 }, .{ 48, 8 }, .{ 16, 24 }, .{ 48, 24 } }) |centre| {
            const at = displayed(orientation, centre[0], centre[1]);
            const pixel = buffer[(at[1] * size.width + at[0]) * 4 ..][0..3];
            const colour = quadrants[quadrant(centre[0], centre[1])];
            for (pixel, colour) |got, want| {
                if (@abs(@as(i16, got) - want) > 24) {
                    std.debug.print("{s} orientation {d}: quadrant at {any} shows {any}, want {any}\n", .{ @tagName(builtin.os.tag), orientation, at, pixel.*, colour });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}
