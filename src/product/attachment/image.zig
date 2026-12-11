const std = @import("std");
const container = @import("metawork_image_container");
const png = @import("metawork_image_png");
const attachment = @import("../attachment.zig");
const Allocator = std.mem.Allocator;

pub const Size = struct {
    width: u32,
    height: u32,

    pub fn pixels(self: Size) usize {
        return @as(usize, self.width) * self.height;
    }

    fn limitSide(self: Size, limit: u32) Size {
        const longest = @max(self.width, self.height);
        if (longest <= limit) return self;
        return .{
            .width = @intCast(@max(1, @as(u64, self.width) * limit / longest)),
            .height = @intCast(@max(1, @as(u64, self.height) * limit / longest)),
        };
    }

    fn fit(self: Size, budget: usize) Size {
        if (self.pixels() <= budget) return self;
        const factor = @sqrt(@as(f64, @floatFromInt(budget)) / @as(f64, @floatFromInt(self.pixels())));
        const width: u32 = @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(self.width)) * factor)));
        const scaled_height: u32 = @intFromFloat(@as(f64, @floatFromInt(self.height)) * factor);
        const height: u32 = @intCast(std.math.clamp(@as(usize, scaled_height), 1, budget));
        return .{ .width = @intCast(@min(width, budget / height)), .height = height };
    }
};

pub const Decoder = struct {
    context: ?*anyopaque = null,
    worker_fn: ?*const fn (?*anyopaque, []const u8, []u8, usize, *const std.atomic.Value(u32)) anyerror!Size = null,
    cancellation: ?*const std.atomic.Value(u32) = null,
    decode_fn: ?*const fn (?*anyopaque, []const u8, []u8, usize) anyerror!Size = null,
};

pub fn visionFormat(original: []const u8) !attachment.Format {
    const format = attachment.detectFormat(original) orelse return error.UnsupportedType;
    if (format == .webp) {
        const facts = container.inspect(original) catch return error.UnsupportedType;
        if (facts.animated) return error.UnsupportedType;
    }
    return format;
}

pub fn wipe(allocator: Allocator, bytes: []u8) void {
    if (bytes.len == 0) return;
    std.crypto.secureZero(u8, bytes);
    // Allocator.free may overwrite the zeros with its debug poison.
    allocator.rawFree(bytes, .of(u8), @returnAddress());
}

const Encoded = struct { bytes: []u8 = &.{}, size: Size = .{ .width = 0, .height = 0 } };

/// Only containers whose full extent is verified may contribute original bytes.
fn passthroughPixelBudget(original: []const u8) ?usize {
    const facts = container.inspect(original) catch return null;
    if (facts.container_end != original.len or facts.animated or
        @max(facts.width, facts.height) > attachment.max_image_preview_side or
        facts.pixels() > attachment.max_image_preview_pixels or original.len > attachment.max_image_preview_bytes) return null;
    return attachment.thumbnailPixelBudget(facts.width, facts.height);
}

/// One original and one decode buffer per active batch. The lane passes this
/// value between its worker and the Native thread at completion boundaries.
pub const Work = struct {
    original: []u8,
    buffer: []u8,
    format: attachment.Format,
    passthrough: bool,
    decoded: Size = undefined,
    model: []u8 = &.{},
    thumbnail: Encoded = .{},

    pub fn load(allocator: Allocator, store: *attachment.FileStore, file: attachment.store.File) !?Work {
        var prefix: [12]u8 = undefined;
        const n = try store.read(file, 0, &prefix);
        const format = attachment.detectFormat(prefix[0..n]) orelse return null;
        const original = try store.readAlloc(allocator, file);
        errdefer wipe(allocator, original);
        return try fromOriginal(allocator, original, format);
    }

    /// Takes ownership on success; the caller owns the bytes on error.
    pub fn fromOriginal(allocator: Allocator, original: []u8, format: attachment.Format) !Work {
        const thumbnail_budget = passthroughPixelBudget(original);
        return .{
            .original = original,
            .format = format,
            .passthrough = thumbnail_budget != null,
            .buffer = try allocator.alloc(u8, 4 * (thumbnail_budget orelse attachment.max_image_preview_pixels)),
        };
    }

    pub fn decode(self: *Work, allocator: Allocator, decoder: Decoder) error{UnsupportedType}!void {
        defer if (!self.passthrough) {
            wipe(allocator, self.original);
            self.original = &.{};
        };
        const size = if (decoder.worker_fn) |call|
            call(decoder.context, self.original, self.buffer, self.buffer.len / 4, decoder.cancellation orelse return error.UnsupportedType) catch return error.UnsupportedType
        else
            (decoder.decode_fn orelse return error.UnsupportedType)(decoder.context, self.original, self.buffer, self.buffer.len / 4) catch return error.UnsupportedType;
        if (size.width == 0 or size.height == 0 or @as(u64, size.width) * size.height > self.buffer.len / 4) return error.UnsupportedType;
        self.decoded = size;
    }

    pub fn renderModel(self: *Work, allocator: Allocator) !void {
        if (self.passthrough) {
            self.model = self.original;
            self.original = &.{};
        } else {
            const pixels = self.buffer[0 .. self.decoded.pixels() * 4];
            self.model = (try encodeBounded(allocator, pixels, self.decoded, self.decoded.limitSide(attachment.max_image_preview_side), attachment.max_image_preview_bytes)).bytes;
        }
    }

    pub fn render(self: *Work, allocator: Allocator) !void {
        defer {
            wipe(allocator, self.buffer);
            self.buffer = &.{};
        }
        const pixels = self.buffer[0 .. self.decoded.pixels() * 4];
        try self.renderModel(allocator);
        const chip = self.decoded.limitSide(attachment.max_image_thumbnail_side);
        self.thumbnail = encodeBounded(allocator, pixels, self.decoded, chip, attachment.max_image_thumbnail_bytes) catch .{};
    }

    pub fn deinit(self: *Work, allocator: Allocator) void {
        for ([_][]u8{ self.original, self.buffer, self.model, self.thumbnail.bytes }) |bytes| wipe(allocator, bytes);
    }
};

fn encodeBounded(allocator: Allocator, pixels: []const u8, source: Size, initial: Size, limit: usize) !Encoded {
    var size = initial;
    while (true) {
        const scaled = if (size.pixels() == source.pixels()) null else try downsample(allocator, pixels, source, size);
        defer if (scaled) |bytes| wipe(allocator, bytes);
        const bytes = try png.encode(allocator, scaled orelse pixels, size.width, size.height);
        if (bytes.len <= limit) return .{ .bytes = bytes, .size = size };
        const budget = @max(1, size.pixels() * limit / bytes.len * 9 / 10);
        wipe(allocator, bytes);
        if (size.pixels() == 1) return error.ImageTooLarge;
        size = size.fit(budget);
    }
}

/// Box filter with exact fractional edge coverage. Coordinates are integers
/// in units of 1/destination dimension, so odd sizes keep their edge pixels.
fn downsample(allocator: Allocator, pixels: []const u8, src: Size, dst: Size) ![]u8 {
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
    defer wipe(std.testing.allocator, scaled);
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

test "attachment model PNG preserves pixels within limits and bounds thin images on either axis" {
    const a = std.testing.allocator;
    for ([_]Size{ .{ .width = 2000, .height = 1 }, .{ .width = 2001, .height = 1 }, .{ .width = 1, .height = 2001 } }) |size| {
        const pixels = try a.alloc(u8, 4 * size.pixels());
        defer a.free(pixels);
        @memset(pixels, 128);
        const original = try png.encode(a, pixels, size.width, size.height);
        defer a.free(original);
        var work = try Work.fromOriginal(a, try a.dupe(u8, original), .png);
        defer work.deinit(a);
        try std.testing.expectEqual(@max(size.width, size.height) <= 2000, work.passthrough);
        if (!work.passthrough) try work.decode(a, .{ .decode_fn = attachment.testing.decode });
        try work.renderModel(a);
        const result = try container.inspect(work.model);
        try std.testing.expectEqual(@min(2000, size.width), result.width);
        try std.testing.expectEqual(@min(2000, size.height), result.height);
        try std.testing.expect(work.model.len <= attachment.max_image_preview_bytes);
        if (work.passthrough) try std.testing.expectEqualSlices(u8, original, work.model);
    }
}
