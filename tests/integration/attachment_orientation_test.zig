//! Decodes Exif-oriented JPEG, PNG and WebP through the Application
//! attachment decoder with the platform's own decoder (WIC on Windows,
//! ImageIO on macOS). The Native SDK turns the pixels upright, and the
//! Application must not turn them again.
//!
//! One known gap: WIC does not report a PNG eXIf orientation, so on Windows
//! the SDK hands such a PNG on as stored. The test pins that, so it fails
//! the day the SDK turns those upright too.
//!
//! A system without a WebP decoder, such as Windows Server, skips the WebP
//! group and says so; JPEG and PNG always run.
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

/// A big-endian TIFF IFD0 holding only Orientation: the payload of JPEG's
/// APP1 after its identifier, of PNG's eXIf and of WebP's EXIF.
fn tiff(orientation: u8) [26]u8 {
    var bytes: [26]u8 = "MM\x00*\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00".*;
    bytes[19] = orientation;
    return bytes;
}

/// The quadrants as a lossless WebP in the simple format (one VP8L chunk),
/// made once with libwebp (`ffmpeg -c:v libwebp -lossless 1`) from the same
/// RGBA pixels. Foundation has no WebP encoder.
const plain_webp = "\x52\x49\x46\x46\x48\x00\x00\x00\x57\x45\x42\x50\x56\x50\x38\x4c\x3b\x00\x00\x00\x2f\x3f\xc0\x07\x00\x1f\x20\x24\x20\xba\x31\x36\x9b\x68\x8e\x42\xb6\x11\xa0\xb1\x9d\x3f\xca\x8b\x20\x10\x20\x8e\x94\x68\xd6\x24\x61\xfe\xe3\x5f\x03\x25\x04\x22\x01\x12\x4f\x7a\xd2\x93\x26\x32\x35\xa2\xff\x13\x50\x3c\xfa\x1a\x06\x7d\x01\x00";

const Format = enum { jpeg, png, webp };

/// `jpeg` with an APP1 Exif segment after its JFIF APP0.
fn orientedJpeg(a: std.mem.Allocator, jpeg: []const u8, orientation: u8) ![]u8 {
    // Foundation's JPEG starts with SOI and a 16-byte JFIF APP0; Exif follows.
    try std.testing.expectEqualSlices(u8, "\xff\xd8\xff\xe0\x00\x10JFIF\x00", jpeg[0..11]);
    return std.mem.concat(a, u8, &.{ jpeg[0..20], "\xff\xe1\x00\x22Exif\x00\x00", &tiff(orientation), jpeg[20..] });
}

/// `png` with an eXIf chunk right after IHDR, before IDAT as PNG-3 requires.
fn orientedPng(a: std.mem.Allocator, png: []const u8, orientation: u8) ![]u8 {
    try std.testing.expectEqualSlices(u8, "IHDR", png[12..16]);
    const after_ihdr = 8 + 12 + 13;
    var chunk: [12 + 26]u8 = undefined;
    std.mem.writeInt(u32, chunk[0..4], 26, .big);
    @memcpy(chunk[4..8], "eXIf");
    chunk[8..34].* = tiff(orientation);
    std.mem.writeInt(u32, chunk[34..38], std.hash.Crc32.hash(chunk[4..34]), .big);
    return std.mem.concat(a, u8, &.{ png[0..after_ihdr], &chunk, png[after_ihdr..] });
}

/// The plain WebP in the extended format: VP8X announcing Exif, the image,
/// then an EXIF chunk of bare TIFF, as libwebp's muxer writes it.
fn orientedWebp(a: std.mem.Allocator, orientation: u8) ![]u8 {
    var vp8x: [18]u8 = "VP8X\x0a\x00\x00\x00\x08\x00\x00\x00\x00\x00\x00\x00\x00\x00".*;
    std.mem.writeInt(u24, vp8x[12..15], width - 1, .little);
    std.mem.writeInt(u24, vp8x[15..18], height - 1, .little);
    const image = plain_webp[12..];
    var exif_chunk: [8 + 26]u8 = undefined;
    @memcpy(exif_chunk[0..4], "EXIF");
    std.mem.writeInt(u32, exif_chunk[4..8], 26, .little);
    exif_chunk[8..34].* = tiff(orientation);
    var header: [12]u8 = "RIFF\x00\x00\x00\x00WEBP".*;
    std.mem.writeInt(u32, header[4..8], @intCast(4 + vp8x.len + image.len + exif_chunk.len), .little);
    return std.mem.concat(a, u8, &.{ &header, &vp8x, image, &exif_chunk });
}

test "attachment decode hands Product upright pixels for every Exif orientation of JPEG, PNG and WebP" {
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
    const image = try pixels.Image.init(&stored, .{ .width = width, .height = height });
    const jpeg = try encode.encode(a, image, .{ .jpeg = .{ .quality = 95 } });
    defer a.free(jpeg);
    const png = try encode.encode(a, image, .{ .png = .{} });
    defer a.free(png);

    // Whether this system decodes each format at all, from the same image
    // without any orientation. JPEG and PNG must always decode. Not every
    // system has a WebP decoder (Windows Server ships none for WIC), so the
    // WebP group is skipped, with the reason printed, only when its image
    // without orientation fails as undecodable; any other failure fails.
    var decodable = std.EnumArray(Format, bool).initFill(true);
    for (std.enums.values(Format)) |format| {
        const plain: []const u8 = switch (format) {
            .jpeg => jpeg,
            .png => png,
            .webp => plain_webp,
        };
        var buffer: [width * height * 4]u8 = undefined;
        if (app.testDecodeAttachmentImage(std.testing.io, services, plain, &buffer, width * height)) |size| {
            std.debug.print("{s} {s} without orientation decodes to {d}x{d}\n", .{ @tagName(builtin.os.tag), @tagName(format), size.width, size.height });
        } else |err| {
            std.debug.print("{s} {s} without orientation does not decode: {s}\n", .{ @tagName(builtin.os.tag), @tagName(format), @errorName(err) });
            if (format != .webp or err != error.ImageDecodeFailed) return err;
            std.debug.print("{s}: skipping the WebP orientations, this system has no WebP decoder\n", .{@tagName(builtin.os.tag)});
            decodable.set(format, false);
        }
    }

    for (std.enums.values(Format)) |format| for (1..9) |raw| {
        if (!decodable.get(format)) continue;
        const orientation: u8 = @intCast(raw);
        const file = switch (format) {
            .jpeg => try orientedJpeg(a, jpeg, orientation),
            .png => try orientedPng(a, png, orientation),
            .webp => try orientedWebp(a, orientation),
        };
        defer a.free(file);
        var buffer: [width * height * 4]u8 = undefined;
        const size = app.testDecodeAttachmentImage(std.testing.io, services, file, &buffer, width * height) catch |err| {
            std.debug.print("{s} {s} orientation {d}: decode failed: {s}\n", .{ @tagName(builtin.os.tag), @tagName(format), orientation, @errorName(err) });
            return err;
        };
        const applied: u8 = if (format == .png and builtin.os.tag == .windows) 1 else orientation;
        const expected: pixels.Size = if (applied >= 5) .{ .width = height, .height = width } else .{ .width = width, .height = height };
        if (!std.meta.eql(expected, size)) {
            std.debug.print("{s} {s} orientation {d}: decoded {d}x{d}, want {d}x{d}\n", .{ @tagName(builtin.os.tag), @tagName(format), orientation, size.width, size.height, expected.width, expected.height });
            return error.TestUnexpectedResult;
        }
        // The centre of each stored quadrant must show its colour where the
        // orientation puts it.
        for ([_][2]usize{ .{ 16, 8 }, .{ 48, 8 }, .{ 16, 24 }, .{ 48, 24 } }) |centre| {
            const at = displayed(applied, centre[0], centre[1]);
            const pixel = buffer[(at[1] * size.width + at[0]) * 4 ..][0..3];
            const colour = quadrants[quadrant(centre[0], centre[1])];
            for (pixel, colour) |got, want| {
                if (@abs(@as(i16, got) - want) > 24) {
                    std.debug.print("{s} {s} orientation {d}: quadrant at {any} shows {any}, want {any}\n", .{ @tagName(builtin.os.tag), @tagName(format), orientation, at, pixel.*, colour });
                    return error.TestUnexpectedResult;
                }
            }
        }
    };
}
