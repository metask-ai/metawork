//! Reads Foundation JPEG output back through the platform's own decoder
//! (WIC on Windows, ImageIO on macOS). Foundation cannot decode, so this
//! lives on the test side and links the SDK's desktop configuration.
const std = @import("std");
const builtin = @import("builtin");
const sdk = @import("native_sdk");
const encode = @import("metawork_image_encode");
const pixels = @import("metawork_image_pixels");
pub const std_options = @import("desktop").std_options;

const Content = enum { gradient, texture, edges };

/// Deterministic opaque pixels: a smooth gradient, photo-like value noise
/// with fine grain, and hard-edged blocks like text or a chart.
fn fill(rgba: []u8, width: usize, height: usize, content: Content) void {
    for (0..height) |y| for (0..width) |x| {
        const pixel = rgba[(y * width + x) * 4 ..][0..4];
        pixel.* = switch (content) {
            .gradient => .{ @intCast(x * 255 / (width - 1)), @intCast(y * 255 / (height - 1)), @intCast((x + y) * 255 / (width + height - 2)), 255 },
            .texture => .{ texture(x, y, 1), texture(x, y, 2), texture(x, y, 3), 255 },
            .edges => if ((x / 6 + y / 9) % 3 == 0) .{ 250, 250, 250, 255 } else if ((x / 6 + y / 9) % 3 == 1) .{ 20, 30, 40, 255 } else .{ 200, 40, 30, 255 },
        };
    };
}

fn hash(x: usize, y: usize, seed: u64) u8 {
    return @truncate(((@as(u64, x) *% 73856093) ^ (@as(u64, y) *% 19349663) ^ (seed *% 83492791)) *% 0x9e3779b97f4a7c15 >> 56);
}

/// Bilinear value noise on a 16-pixel lattice plus up to ±8 of grain.
fn texture(x: usize, y: usize, seed: u64) u8 {
    const cell = 16;
    const fx = x % cell;
    const fy = y % cell;
    const top = @as(i32, hash(x / cell, y / cell, seed)) * @as(i32, @intCast(cell - fx)) + @as(i32, hash(x / cell + 1, y / cell, seed)) * @as(i32, @intCast(fx));
    const bottom = @as(i32, hash(x / cell, y / cell + 1, seed)) * @as(i32, @intCast(cell - fx)) + @as(i32, hash(x / cell + 1, y / cell + 1, seed)) * @as(i32, @intCast(fx));
    const smooth = @divTrunc(top * @as(i32, @intCast(cell - fy)) + bottom * @as(i32, @intCast(fy)), cell * cell);
    const grain = @as(i32, hash(x, y, seed + 7) & 15) - 8;
    return @intCast(std.math.clamp(smooth + grain, 0, 255));
}

fn psnr(original: []const u8, decoded: []const u8) f64 {
    var squared: u64 = 0;
    var index: usize = 0;
    while (index < original.len) : (index += 4) {
        for (0..3) |channel| {
            const difference = @as(i64, original[index + channel]) - decoded[index + channel];
            squared += @intCast(difference * difference);
        }
    }
    const mse = @as(f64, @floatFromInt(squared)) / @as(f64, @floatFromInt(original.len / 4 * 3));
    return 10 * std.math.log10(255.0 * 255.0 / mse);
}

test "the system decoder reads Foundation JPEG back at the expected size and fidelity" {
    const a = std.testing.allocator;
    const headless = try a.create(sdk.platform.NullPlatform);
    defer a.destroy(headless);
    headless.* = .init(.{});
    var services: sdk.platform.PlatformServices = .{};
    sdk.platform.installHeadlessImageCodec(@tagName(builtin.os.tag), headless, &services);

    // Floors are 3 dB under what Windows WIC measured on 2026-12-11 (within
    // 0.1 dB of libjpeg-turbo decoding the same files), rounded down, to
    // leave room for other platform decoders. 4:2:0 caps the coloured grain
    // of `texture` and the coloured edges of `edges` well below `gradient`.
    // Measured: gradient 43.91, 49.32, 50.86; texture 32.63, 34.17, 34.93;
    // edges 21.29, 24.63, 25.61 dB at quality 50, 85, 95.
    const cases = [_]struct { content: Content, width: usize, height: usize, quality: u8, floor: f64 }{
        .{ .content = .gradient, .width = 256, .height = 192, .quality = 50, .floor = 40 },
        .{ .content = .gradient, .width = 256, .height = 192, .quality = 85, .floor = 46 },
        .{ .content = .gradient, .width = 256, .height = 192, .quality = 95, .floor = 47 },
        .{ .content = .texture, .width = 321, .height = 239, .quality = 50, .floor = 29 },
        .{ .content = .texture, .width = 321, .height = 239, .quality = 85, .floor = 31 },
        .{ .content = .texture, .width = 321, .height = 239, .quality = 95, .floor = 31 },
        .{ .content = .edges, .width = 160, .height = 120, .quality = 50, .floor = 18 },
        .{ .content = .edges, .width = 160, .height = 120, .quality = 85, .floor = 21 },
        .{ .content = .edges, .width = 160, .height = 120, .quality = 95, .floor = 22 },
    };
    for (cases) |case| {
        const rgba = try a.alloc(u8, case.width * case.height * 4);
        defer a.free(rgba);
        fill(rgba, case.width, case.height, case.content);
        const image = try pixels.Image.init(rgba, .{ .width = @intCast(case.width), .height = @intCast(case.height) });
        const bytes = try encode.encode(a, image, .{ .jpeg = .{ .quality = case.quality } });
        defer a.free(bytes);
        const buffer = try a.alloc(u8, rgba.len);
        defer a.free(buffer);
        const decoded = try services.decodeImage(bytes, buffer, case.width * case.height);
        try std.testing.expectEqual(case.width, decoded.width);
        try std.testing.expectEqual(case.height, decoded.height);
        var alpha: usize = 3;
        while (alpha < decoded.rgba8.len) : (alpha += 4) try std.testing.expectEqual(@as(u8, 255), decoded.rgba8[alpha]);
        const measured = psnr(rgba, decoded.rgba8);
        if (measured < case.floor) std.debug.print("{s} {s} q{d}: PSNR {d:.2} dB under the {d} dB floor\n", .{ @tagName(builtin.os.tag), @tagName(case.content), case.quality, measured, case.floor });
        try std.testing.expect(measured >= case.floor);
    }
}
