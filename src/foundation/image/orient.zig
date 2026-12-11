//! Exif-orientation transforms of RGBA8 pixels. Pure: it allocates only the
//! result and has no platform effects. Pixels move unchanged; whether to
//! honour a container's orientation stays with the caller.
const std = @import("std");
const container = @import("metawork_image_container");
const scale = @import("metawork_image_scale");
const Allocator = std.mem.Allocator;
const Orientation = container.Orientation;

pub const Oriented = struct { pixels: []u8, size: scale.Size };

/// Returns the pixels as they are meant to be displayed. `rgba` holds
/// `size.pixels()` straight RGBA8 values, row by row. Orientations 5 to 8
/// swap width and height, and `.normal` returns a copy. The only allocation
/// is the returned `pixels`, which the caller owns and wipes.
pub fn apply(allocator: Allocator, rgba: []const u8, size: scale.Size, orientation: Orientation) error{ InvalidImage, OutOfMemory }!Oriented {
    if (size.width == 0 or size.height == 0) return error.InvalidImage;
    const count = std.math.mul(usize, size.width, size.height) catch return error.InvalidImage;
    const len = std.math.mul(usize, count, 4) catch return error.InvalidImage;
    if (rgba.len != len) return error.InvalidImage;
    const out = try allocator.alloc(u8, len);
    const result: scale.Size = if (@intFromEnum(orientation) >= 5) .{ .width = size.height, .height = size.width } else size;
    switch (orientation) {
        inline else => |known| {
            for (0..size.height) |y| {
                for (0..size.width) |x| {
                    const at = target(known, x, y, size.width, size.height);
                    @memcpy(out[(at[1] * result.width + at[0]) * 4 ..][0..4], rgba[(y * size.width + x) * 4 ..][0..4]);
                }
            }
        },
    }
    return .{ .pixels = out, .size = result };
}

/// Where the stored pixel at (x, y) of a w by h image lands for display,
/// following the TIFF Orientation meaning of row 0 and column 0.
fn target(comptime orientation: Orientation, x: usize, y: usize, w: usize, h: usize) [2]usize {
    return switch (orientation) {
        .normal => .{ x, y },
        .flip_horizontal => .{ w - 1 - x, y },
        .rotate_180 => .{ w - 1 - x, h - 1 - y },
        .flip_vertical => .{ x, h - 1 - y },
        .transpose => .{ y, x },
        .rotate_90 => .{ h - 1 - y, x },
        .transverse => .{ h - 1 - y, w - 1 - x },
        .rotate_270 => .{ y, w - 1 - x },
    };
}

/// A 3x2 image whose six pixels are told apart by their red channel:
///   A B C
///   D E F
const letters = "ABCDEF";
const sample: [24]u8 = blk: {
    var bytes: [24]u8 = undefined;
    for (letters, 0..) |letter, index| bytes[index * 4 ..][0..4].* = .{ letter, 0x40, 0x80, 0xff };
    break :blk bytes;
};

fn spell(pixels: []const u8) [6]u8 {
    var out: [6]u8 = undefined;
    for (&out, 0..) |*letter, index| letter.* = pixels[index * 4];
    return out;
}

test "each orientation places every pixel where the TIFF definition puts it" {
    // Written out by hand from row 0 / column 0 of each Orientation value,
    // row by row, not derived from `target`.
    const cases = [_]struct { orientation: Orientation, width: u32, height: u32, rows: *const [6]u8 }{
        .{ .orientation = .normal, .width = 3, .height = 2, .rows = "ABCDEF" },
        .{ .orientation = .flip_horizontal, .width = 3, .height = 2, .rows = "CBAFED" },
        .{ .orientation = .rotate_180, .width = 3, .height = 2, .rows = "FEDCBA" },
        .{ .orientation = .flip_vertical, .width = 3, .height = 2, .rows = "DEFABC" },
        .{ .orientation = .transpose, .width = 2, .height = 3, .rows = "ADBECF" },
        .{ .orientation = .rotate_90, .width = 2, .height = 3, .rows = "DAEBFC" },
        .{ .orientation = .transverse, .width = 2, .height = 3, .rows = "FCEBDA" },
        .{ .orientation = .rotate_270, .width = 2, .height = 3, .rows = "CFBEAD" },
    };
    for (cases) |case| {
        const oriented = try apply(std.testing.allocator, &sample, .{ .width = 3, .height = 2 }, case.orientation);
        defer std.testing.allocator.free(oriented.pixels);
        try std.testing.expectEqual(scale.Size{ .width = case.width, .height = case.height }, oriented.size);
        try std.testing.expectEqualSlices(u8, case.rows, &spell(oriented.pixels));
        // Pixels move whole; no channel is touched.
        for (0..6) |index| try std.testing.expectEqualSlices(u8, &.{ 0x40, 0x80, 0xff }, oriented.pixels[index * 4 + 1 ..][0..3]);
    }
}

test "applying an orientation and then its inverse restores the stored pixels" {
    const a = std.testing.allocator;
    const inverse = [_]Orientation{ .normal, .flip_horizontal, .rotate_180, .flip_vertical, .transpose, .rotate_270, .transverse, .rotate_90 };
    for ([_]scale.Size{ .{ .width = 5, .height = 3 }, .{ .width = 1, .height = 1 }, .{ .width = 1, .height = 7 }, .{ .width = 7, .height = 1 } }) |size| {
        const pixels = try a.alloc(u8, size.pixels() * 4);
        defer a.free(pixels);
        for (pixels, 0..) |*byte, offset| byte.* = @truncate(offset *% 37);
        for (std.enums.values(Orientation), inverse) |orientation, back| {
            const turned = try apply(a, pixels, size, orientation);
            defer a.free(turned.pixels);
            const restored = try apply(a, turned.pixels, turned.size, back);
            defer a.free(restored.pixels);
            try std.testing.expectEqual(size, restored.size);
            try std.testing.expectEqualSlices(u8, pixels, restored.pixels);
        }
    }
}

test "invalid input is rejected before anything is allocated" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = counting.allocator();
    const cases = [_]struct { rgba: []const u8, size: scale.Size }{
        .{ .rgba = &sample, .size = .{ .width = 0, .height = 2 } },
        .{ .rgba = &sample, .size = .{ .width = 3, .height = 0 } },
        .{ .rgba = sample[0..20], .size = .{ .width = 3, .height = 2 } },
        .{ .rgba = &(sample ++ sample), .size = .{ .width = 3, .height = 2 } },
        .{ .rgba = &sample, .size = .{ .width = std.math.maxInt(u32), .height = std.math.maxInt(u32) } },
    };
    for (cases) |case| {
        for (std.enums.values(Orientation)) |orientation| {
            try std.testing.expectError(error.InvalidImage, apply(a, case.rgba, case.size, orientation));
        }
    }
    try std.testing.expectEqual(@as(usize, 0), counting.allocations);
}

test "the result is the only allocation, and a failed one leaves nothing behind" {
    for (std.enums.values(Orientation)) |orientation| {
        var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const oriented = try apply(counting.allocator(), &sample, .{ .width = 3, .height = 2 }, orientation);
        try std.testing.expectEqual(@as(usize, 1), counting.allocations);
        try std.testing.expectEqual(sample.len, counting.allocated_bytes);
        // `.normal` hands back a copy the caller can wipe, never the input.
        try std.testing.expect(oriented.pixels.ptr != &sample);
        counting.allocator().free(oriented.pixels);
        try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);

        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, apply(failing.allocator(), &sample, .{ .width = 3, .height = 2 }, orientation));
        try std.testing.expectEqual(@as(usize, 0), failing.allocated_bytes);
    }
}
