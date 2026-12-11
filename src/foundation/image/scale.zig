//! Area-average RGBA8 scaling. Pure: it allocates only the result and has no
//! platform effects. Target sizes and byte budgets stay with the caller.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Size = struct {
    width: u32,
    height: u32,

    pub fn pixels(self: Size) usize {
        return @as(usize, self.width) * self.height;
    }
};

/// Box filter with exact fractional edge coverage. Coordinates are integers
/// in units of 1/destination dimension, so odd sizes keep their edge pixels.
/// `pixels` holds `src.pixels()` straight RGBA8 values and neither size is
/// empty. The caller owns the returned `dst.pixels() * 4` bytes.
pub fn downsample(allocator: Allocator, pixels: []const u8, src: Size, dst: Size) ![]u8 {
    const out = try allocator.alloc(u8, dst.pixels() * 4);
    const area = src.pixels();
    for (0..dst.height) |y| {
        const top = y * src.height;
        const bottom = top + src.height;
        for (0..dst.width) |x| {
            const left = x * src.width;
            const right = left + src.width;
            var sums = [_]u64{0} ** 4;
            for (top / dst.height..(bottom - 1) / dst.height + 1) |sy| {
                const dy = @min(bottom, (sy + 1) * dst.height) - @max(top, sy * dst.height);
                for (left / dst.width..(right - 1) / dst.width + 1) |sx| {
                    const dx = @min(right, (sx + 1) * dst.width) - @max(left, sx * dst.width);
                    const offset = (sy * src.width + sx) * 4;
                    inline for (0..4) |channel| sums[channel] += pixels[offset + channel] * (dx * dy);
                }
            }
            inline for (0..4) |channel| out[(y * dst.width + x) * 4 + channel] = @intCast((sums[channel] + area / 2) / area);
        }
    }
    return out;
}

test "area downsampling weights partial pixels in odd-size images" {
    const rgba = [_]u8{0} ** 4 ++ [_]u8{60} ** 4 ++ [_]u8{150} ** 4;
    const scaled = try downsample(std.testing.allocator, &rgba, .{ .width = 3, .height = 1 }, .{ .width = 2, .height = 1 });
    defer std.testing.allocator.free(scaled);
    try std.testing.expectEqualSlices(u8, &([_]u8{20} ** 4 ++ [_]u8{120} ** 4), scaled);
}

test "area downsampling output is pinned byte for byte" {
    // These bytes become model images and chip thumbnails. Covers odd and
    // thin sizes, exact and fractional factors and both Product side limits.
    const a = std.testing.allocator;
    const cases = [_][2]Size{
        .{ .{ .width = 5, .height = 3 }, .{ .width = 2, .height = 2 } },
        .{ .{ .width = 7, .height = 5 }, .{ .width = 3, .height = 2 } },
        .{ .{ .width = 13, .height = 7 }, .{ .width = 1, .height = 1 } },
        .{ .{ .width = 1, .height = 9 }, .{ .width = 1, .height = 4 } },
        .{ .{ .width = 9, .height = 1 }, .{ .width = 4, .height = 1 } },
        .{ .{ .width = 64, .height = 48 }, .{ .width = 17, .height = 13 } },
        .{ .{ .width = 100, .height = 100 }, .{ .width = 50, .height = 50 } },
        .{ .{ .width = 640, .height = 480 }, .{ .width = 256, .height = 192 } },
        .{ .{ .width = 1037, .height = 611 }, .{ .width = 256, .height = 150 } },
        .{ .{ .width = 1200, .height = 800 }, .{ .width = 1000, .height = 666 } },
        .{ .{ .width = 2001, .height = 1 }, .{ .width = 2000, .height = 1 } },
        .{ .{ .width = 1, .height = 2001 }, .{ .width = 1, .height = 2000 } },
    };
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    for (cases, 0..) |case, index| {
        const pixels = try a.alloc(u8, case[0].pixels() * 4);
        defer a.free(pixels);
        for (pixels, 0..) |*byte, offset| byte.* = @truncate((@as(u64, offset) *% 0x9e3779b97f4a7c15) >> 56);
        const scaled = try downsample(a, pixels, case[0], case[1]);
        defer a.free(scaled);
        try std.testing.expectEqual(case[1].pixels() * 4, scaled.len);
        if (index == 0) try std.testing.expectEqualSlices(u8, &.{ 110, 132, 102, 141, 161, 114, 85, 124, 131, 152, 157, 93, 114, 135, 140, 144 }, scaled);
        digest.update(scaled);
    }
    try std.testing.expectEqualStrings("61b26bc3f138755886438d3027f40a6163c2da8efb4c0dc8b5f51952fc462aa8", &std.fmt.bytesToHex(digest.finalResult(), .lower));
}
