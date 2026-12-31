//! RGBA8 pixel images and their geometry. Named pixels rather than bitmap,
//! since bitmap also names the BMP file format. Pure: functions allocate only
//! the image they return and have no platform effects.
//!
//! Memory: a returned `Owned` belongs to the caller, and `Owned.deinit`
//! wipes it before freeing. Nothing here keeps a temporary buffer.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Size = struct {
    width: u32,
    height: u32,

    pub fn pixels(self: Size) u64 {
        return @as(u64, self.width) * self.height;
    }

    /// The same shape with its longest side at most `limit`, or the size
    /// itself when it already fits. No side drops below 1.
    pub fn limitSide(self: Size, limit: u32) Size {
        const longest = @max(self.width, self.height);
        if (longest <= limit) return self;
        return .{
            .width = @intCast(@max(1, @as(u64, self.width) * limit / longest)),
            .height = @intCast(@max(1, @as(u64, self.height) * limit / longest)),
        };
    }

    /// The same shape within `budget` pixels, or the size itself when it
    /// already fits. Sides round to the nearest pixel, so a budget that is
    /// an exact scale of the shape is met exactly; a side that rounding
    /// pushed over the budget is cut back. No side drops below 1, and a
    /// budget below 1 counts as 1.
    pub fn fit(self: Size, budget: u64) Size {
        const bound = @max(1, budget);
        if (self.pixels() <= bound) return self;
        const factor = @sqrt(@as(f64, @floatFromInt(bound)) / @as(f64, @floatFromInt(self.pixels())));
        const width = std.math.clamp(@as(u64, @intFromFloat(@round(@as(f64, @floatFromInt(self.width)) * factor))), 1, self.width);
        const height = std.math.clamp(@as(u64, @intFromFloat(@round(@as(f64, @floatFromInt(self.height)) * factor))), 1, @min(bound, self.height));
        return .{ .width = @intCast(@max(1, @min(width, bound / height))), .height = @intCast(height) };
    }

    /// RGBA8 byte length; empty sides and sizes past the address space are invalid.
    fn byteLength(self: Size) error{InvalidImage}!usize {
        if (self.width == 0 or self.height == 0) return error.InvalidImage;
        const count = std.math.cast(usize, self.pixels()) orelse return error.InvalidImage;
        return std.math.mul(usize, count, 4) catch error.InvalidImage;
    }
};

/// Exif Orientation (TIFF tag 0x0112). Each value names what to do to the
/// stored pixels to display them.
pub const Orientation = enum(u16) {
    normal = 1,
    flip_horizontal = 2,
    rotate_180 = 3,
    flip_vertical = 4,
    transpose = 5,
    /// Clockwise.
    rotate_90 = 6,
    transverse = 7,
    /// Clockwise.
    rotate_270 = 8,
};

/// Borrowed straight (non-premultiplied) RGBA8, row by row, no padding.
pub const Image = struct {
    size: Size,
    bytes: []const u8,

    pub fn init(bytes: []const u8, size: Size) error{InvalidImage}!Image {
        const image: Image = .{ .size = size, .bytes = bytes };
        try image.validate();
        return image;
    }

    /// Rejects an empty side, a byte count that overflows, and a length
    /// other than width times height times four. Every function taking an
    /// Image runs it first, so a literal cannot skip it.
    pub fn validate(self: Image) error{InvalidImage}!void {
        if (self.bytes.len != try self.size.byteLength()) return error.InvalidImage;
    }

    /// Whether no pixel is even partly transparent.
    pub fn isOpaque(self: Image) bool {
        var alpha: usize = 3;
        while (alpha < self.bytes.len) : (alpha += 4) if (self.bytes[alpha] != 255) return false;
        return true;
    }
};

/// The shape of a platform image decoder: it writes straight RGBA8 into
/// `buffer`, turned upright by the image's Exif orientation and shrunk in
/// its own shape to at most `max_pixels`, and returns the size it wrote.
/// This family decodes nothing itself; the Application supplies the codec.
/// A decoder may be called from any thread, several at once.
pub const Decoder = struct {
    context: ?*anyopaque = null,
    decode_fn: ?*const fn (?*anyopaque, []const u8, []u8, usize) anyerror!Size = null,

    /// The size written, checked against the budget and the buffer.
    pub fn decode(self: Decoder, bytes: []const u8, buffer: []u8, max_pixels: usize) anyerror!Size {
        const call = self.decode_fn orelse return error.DecoderUnavailable;
        const size = try call(self.context, bytes, buffer, max_pixels);
        if (size.width == 0 or size.height == 0 or size.pixels() > max_pixels or size.pixels() > buffer.len / 4) return error.InvalidImage;
        return size;
    }
};

/// Pixels allocated for the caller.
pub const Owned = struct {
    size: Size,
    bytes: []u8,

    pub fn image(self: Owned) Image {
        return .{ .size = self.size, .bytes = self.bytes };
    }

    /// Wipes, then frees.
    pub fn deinit(self: Owned, allocator: Allocator) void {
        if (self.bytes.len == 0) return;
        std.crypto.secureZero(u8, self.bytes);
        // Allocator.free may overwrite the zeros with its debug poison.
        allocator.rawFree(self.bytes, .of(u8), @returnAddress());
    }
};

/// Box filter with exact fractional edge coverage. Coordinates are integers
/// in units of 1/destination dimension, so odd sizes keep their edge pixels.
pub fn downsample(allocator: Allocator, image: Image, target: Size) error{ InvalidImage, OutOfMemory }!Owned {
    try image.validate();
    const src = image.size;
    const dst = target;
    const pixels = image.bytes;
    const out = try allocator.alloc(u8, try dst.byteLength());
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
    return .{ .size = dst, .bytes = out };
}

/// Returns the image as it is meant to be displayed. Orientations 5 to 8
/// swap width and height, and `.normal` returns a copy. Pixels move whole
/// and no value changes.
pub fn orient(allocator: Allocator, image: Image, orientation: Orientation) error{ InvalidImage, OutOfMemory }!Owned {
    try image.validate();
    const size = image.size;
    const rgba = image.bytes;
    const out = try allocator.alloc(u8, rgba.len);
    const result: Size = if (@intFromEnum(orientation) >= 5) .{ .width = size.height, .height = size.width } else size;
    switch (orientation) {
        inline else => |known| {
            for (0..size.height) |y| {
                for (0..size.width) |x| {
                    const at = landing(known, x, y, size.width, size.height);
                    @memcpy(out[(at[1] * result.width + at[0]) * 4 ..][0..4], rgba[(y * size.width + x) * 4 ..][0..4]);
                }
            }
        },
    }
    return .{ .size = result, .bytes = out };
}

/// Where the stored pixel at (x, y) of a w by h image lands for display,
/// following the TIFF Orientation meaning of row 0 and column 0.
fn landing(comptime orientation: Orientation, x: usize, y: usize, w: usize, h: usize) [2]usize {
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

test "an image is a validated view of width times height RGBA8 pixels" {
    const rgba: [24]u8 = @splat(7);
    const image = try Image.init(&rgba, .{ .width = 3, .height = 2 });
    try std.testing.expectEqual(@as(u64, 6), image.size.pixels());
    try std.testing.expectError(error.InvalidImage, Image.init(&rgba, .{ .width = 0, .height = 2 }));
    try std.testing.expectError(error.InvalidImage, Image.init(&rgba, .{ .width = 3, .height = 0 }));
    try std.testing.expectError(error.InvalidImage, Image.init(rgba[0..20], .{ .width = 3, .height = 2 }));
    try std.testing.expectError(error.InvalidImage, Image.init(&rgba, .{ .width = std.math.maxInt(u32), .height = std.math.maxInt(u32) }));
}

test "a size shrinks to a side or a pixel budget in its own shape, never below one pixel" {
    const photo: Size = .{ .width = 6016, .height = 4000 };
    try std.testing.expectEqual(Size{ .width = 1024, .height = 680 }, photo.limitSide(1024));
    try std.testing.expectEqual(photo, photo.limitSide(6016));
    try std.testing.expectEqual(Size{ .width = 1, .height = 1024 }, (Size{ .width = 1, .height = 2001 }).limitSide(1024));
    try std.testing.expectEqual(Size{ .width = 1024, .height = 1 }, (Size{ .width = 20000, .height = 3 }).limitSide(1024));
    for ([_]Size{ photo, .{ .width = 6016, .height = 6016 }, .{ .width = 16384, .height = 1000 }, .{ .width = 1, .height = 2001 }, .{ .width = 2001, .height = 1 }, .{ .width = 3, .height = 2 } }) |size| {
        for ([_]u64{ 0, 1, 2, 1_048_576, 8_294_400 }) |budget| {
            const fitted = size.fit(budget);
            try std.testing.expect(fitted.width >= 1 and fitted.height >= 1);
            try std.testing.expect(fitted.width <= size.width and fitted.height <= size.height);
            try std.testing.expect(fitted.pixels() <= @max(1, budget) or fitted.pixels() == size.pixels());
            if (size.pixels() <= @max(1, budget)) try std.testing.expectEqual(size, fitted);
        }
    }
    // A budget that is an exact scale of the shape is met exactly.
    try std.testing.expectEqual(Size{ .width = 1024, .height = 1024 }, (Size{ .width = 6016, .height = 6016 }).fit(1_048_576));
    try std.testing.expectEqual(Size{ .width = 2880, .height = 2880 }, (Size{ .width = 6016, .height = 6016 }).fit(8_294_400));
    try std.testing.expectEqual(Size{ .width = 1024, .height = 576 }, (Size{ .width = 3840, .height = 2160 }).fit(589_824));
}

test "an image is opaque only when every alpha is full" {
    var rgba: [16]u8 = @splat(255);
    try std.testing.expect((try Image.init(&rgba, .{ .width = 2, .height = 2 })).isOpaque());
    rgba[11] = 254;
    try std.testing.expect(!(try Image.init(&rgba, .{ .width = 2, .height = 2 })).isOpaque());
}

test "area downsampling weights partial pixels in odd-size images" {
    const rgba = [_]u8{0} ** 4 ++ [_]u8{60} ** 4 ++ [_]u8{150} ** 4;
    const scaled = try downsample(std.testing.allocator, try .init(&rgba, .{ .width = 3, .height = 1 }), .{ .width = 2, .height = 1 });
    defer scaled.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &([_]u8{20} ** 4 ++ [_]u8{120} ** 4), scaled.bytes);
}

test "area downsampling output is pinned byte for byte" {
    // Covers odd and thin sizes, exact and fractional factors, a 1x1 result
    // and 2000 pixels on either side.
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
        const rgba = try a.alloc(u8, try case[0].byteLength());
        defer a.free(rgba);
        for (rgba, 0..) |*byte, offset| byte.* = @truncate((@as(u64, offset) *% 0x9e3779b97f4a7c15) >> 56);
        const scaled = try downsample(a, try .init(rgba, case[0]), case[1]);
        defer scaled.deinit(a);
        try std.testing.expectEqual(case[1], scaled.size);
        try std.testing.expectEqual(try case[1].byteLength(), scaled.bytes.len);
        if (index == 0) try std.testing.expectEqualSlices(u8, &.{ 110, 132, 102, 141, 161, 114, 85, 124, 131, 152, 157, 93, 114, 135, 140, 144 }, scaled.bytes);
        digest.update(scaled.bytes);
    }
    try std.testing.expectEqualStrings("61b26bc3f138755886438d3027f40a6163c2da8efb4c0dc8b5f51952fc462aa8", &std.fmt.bytesToHex(digest.finalResult(), .lower));
}

test "downsampling rejects an invalid image or an empty target before allocating" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const rgba: [24]u8 = @splat(7);
    try std.testing.expectError(error.InvalidImage, downsample(counting.allocator(), .{ .size = .{ .width = 3, .height = 3 }, .bytes = &rgba }, .{ .width = 1, .height = 1 }));
    try std.testing.expectError(error.InvalidImage, downsample(counting.allocator(), try .init(&rgba, .{ .width = 3, .height = 2 }), .{ .width = 0, .height = 1 }));
    try std.testing.expectEqual(@as(usize, 0), counting.allocations);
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
const sample_size: Size = .{ .width = 3, .height = 2 };

fn spell(rgba: []const u8) [6]u8 {
    var out: [6]u8 = undefined;
    for (&out, 0..) |*letter, index| letter.* = rgba[index * 4];
    return out;
}

test "each orientation places every pixel where the TIFF definition puts it" {
    // Written out by hand from row 0 / column 0 of each Orientation value,
    // row by row, not derived from `landing`.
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
        const oriented = try orient(std.testing.allocator, try .init(&sample, sample_size), case.orientation);
        defer oriented.deinit(std.testing.allocator);
        try std.testing.expectEqual(Size{ .width = case.width, .height = case.height }, oriented.size);
        try std.testing.expectEqualSlices(u8, case.rows, &spell(oriented.bytes));
        // Pixels move whole; no channel is touched.
        for (0..6) |index| try std.testing.expectEqualSlices(u8, &.{ 0x40, 0x80, 0xff }, oriented.bytes[index * 4 + 1 ..][0..3]);
    }
}

test "applying an orientation and then its inverse restores the stored pixels" {
    const a = std.testing.allocator;
    const inverse = [_]Orientation{ .normal, .flip_horizontal, .rotate_180, .flip_vertical, .transpose, .rotate_270, .transverse, .rotate_90 };
    for ([_]Size{ .{ .width = 5, .height = 3 }, .{ .width = 1, .height = 1 }, .{ .width = 1, .height = 7 }, .{ .width = 7, .height = 1 } }) |size| {
        const rgba = try a.alloc(u8, try size.byteLength());
        defer a.free(rgba);
        for (rgba, 0..) |*byte, offset| byte.* = @truncate(offset *% 37);
        for (std.enums.values(Orientation), inverse) |orientation, back| {
            const turned = try orient(a, try .init(rgba, size), orientation);
            defer turned.deinit(a);
            const restored = try orient(a, turned.image(), back);
            defer restored.deinit(a);
            try std.testing.expectEqual(size, restored.size);
            try std.testing.expectEqualSlices(u8, rgba, restored.bytes);
        }
    }
}

test "invalid input is rejected before anything is allocated" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = counting.allocator();
    const cases = [_]struct { rgba: []const u8, size: Size }{
        .{ .rgba = &sample, .size = .{ .width = 0, .height = 2 } },
        .{ .rgba = &sample, .size = .{ .width = 3, .height = 0 } },
        .{ .rgba = sample[0..20], .size = .{ .width = 3, .height = 2 } },
        .{ .rgba = &(sample ++ sample), .size = .{ .width = 3, .height = 2 } },
        .{ .rgba = &sample, .size = .{ .width = std.math.maxInt(u32), .height = std.math.maxInt(u32) } },
    };
    for (cases) |case| {
        for (std.enums.values(Orientation)) |orientation| {
            // A literal skips Image.init, so the function must check it.
            try std.testing.expectError(error.InvalidImage, orient(a, .{ .size = case.size, .bytes = case.rgba }, orientation));
        }
    }
    try std.testing.expectEqual(@as(usize, 0), counting.allocations);
}

test "the result is the only allocation, and a failed one leaves nothing behind" {
    for (std.enums.values(Orientation)) |orientation| {
        var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const oriented = try orient(counting.allocator(), try .init(&sample, sample_size), orientation);
        try std.testing.expectEqual(@as(usize, 1), counting.allocations);
        try std.testing.expectEqual(sample.len, counting.allocated_bytes);
        // `.normal` hands back a copy the caller can wipe, never the input.
        try std.testing.expect(oriented.bytes.ptr != &sample);
        oriented.deinit(counting.allocator());
        try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);

        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, orient(failing.allocator(), try .init(&sample, sample_size), orientation));
        try std.testing.expectEqual(@as(usize, 0), failing.allocated_bytes);
    }
}

test "Owned.deinit wipes the pixels before freeing them" {
    var memory: [64]u8 = @splat(0xab);
    var backing = std.heap.FixedBufferAllocator.init(&memory);
    const oriented = try orient(backing.allocator(), try .init(&sample, sample_size), .rotate_90);
    const at = @intFromPtr(oriented.bytes.ptr) - @intFromPtr(&memory);
    oriented.deinit(backing.allocator());
    try std.testing.expect(std.mem.allEqual(u8, memory[at..][0..sample.len], 0));
}
