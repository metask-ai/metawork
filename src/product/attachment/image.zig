const std = @import("std");
const metadata = @import("metawork_image_metadata");
const encode = @import("metawork_image_encode");
const pixels = @import("metawork_image_pixels");
const attachment = @import("../attachment.zig");
const Allocator = std.mem.Allocator;

const Size = pixels.Size;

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

pub const Decoder = struct {
    context: ?*anyopaque = null,
    worker_fn: ?*const fn (?*anyopaque, []const u8, []u8, usize, *const std.atomic.Value(u32)) anyerror!Size = null,
    cancellation: ?*const std.atomic.Value(u32) = null,
    decode_fn: ?*const fn (?*anyopaque, []const u8, []u8, usize) anyerror!Size = null,
};

pub fn visionFormat(original: []const u8) !attachment.Format {
    const format = attachment.detectFormat(original) orelse return error.UnsupportedType;
    if (format == .webp) {
        const facts = metadata.read(original) catch return error.UnsupportedType;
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

const Encoded = struct { bytes: []u8 = &.{}, size: Size = .{ .width = 0, .height = 0 }, format: attachment.Format = .png };

/// Only containers whose full extent is verified may contribute original
/// bytes, and only when they display as stored: a non-normal Exif
/// orientation is decoded upright and re-encoded instead.
fn passthroughPixelBudget(original: []const u8) ?usize {
    const facts = metadata.read(original) catch return null;
    if (facts.encoded_len != original.len or facts.animated or facts.orientation != .normal or
        @max(facts.size.width, facts.size.height) > attachment.max_image_preview_side or
        facts.size.pixels() > attachment.max_image_preview_pixels or original.len > attachment.max_image_preview_bytes) return null;
    return attachment.thumbnailPixelBudget(facts.size.width, facts.size.height);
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
    /// The format of `model`: the original's when it passes through.
    model_format: attachment.Format = .png,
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
            self.model_format = self.format;
        } else {
            const rgba = self.buffer[0..@intCast(self.decoded.pixels() * 4)];
            const encoded = try encodeModel(allocator, rgba, self.decoded, limitSide(self.decoded, attachment.max_image_preview_side), attachment.max_image_preview_bytes);
            self.model = encoded.bytes;
            self.model_format = encoded.format;
        }
    }

    pub fn render(self: *Work, allocator: Allocator) !void {
        defer {
            wipe(allocator, self.buffer);
            self.buffer = &.{};
        }
        const rgba = self.buffer[0..@intCast(self.decoded.pixels() * 4)];
        try self.renderModel(allocator);
        const chip = limitSide(self.decoded, attachment.max_image_thumbnail_side);
        self.thumbnail = encodeBounded(allocator, rgba, self.decoded, chip, attachment.max_image_thumbnail_bytes, .{ .png = .{} }) catch .{};
    }

    pub fn deinit(self: *Work, allocator: Allocator) void {
        for ([_][]u8{ self.original, self.buffer, self.model, self.thumbnail.bytes }) |bytes| wipe(allocator, bytes);
    }
};

/// Model images keep PNG while it fits the byte budget at the target size,
/// so screenshots and diagrams stay lossless. An opaque image that does not
/// fit is sent as JPEG at `model_image_jpeg_quality` instead; one with
/// transparency, which JPEG cannot carry, keeps shrinking as PNG.
fn encodeModel(allocator: Allocator, rgba: []const u8, source: Size, initial: Size, limit: usize) !Encoded {
    if (isOpaque(rgba)) {
        const png = try encodeAt(allocator, try pixels.Image.init(rgba, source), initial, .{ .png = .{} });
        if (png.len <= limit) return .{ .bytes = png, .size = initial, .format = .png };
        wipe(allocator, png);
        return encodeBounded(allocator, rgba, source, initial, limit, .{ .jpeg = .{ .quality = attachment.model_image_jpeg_quality } });
    }
    return encodeBounded(allocator, rgba, source, initial, limit, .{ .png = .{} });
}

fn isOpaque(rgba: []const u8) bool {
    var alpha: usize = 3;
    while (alpha < rgba.len) : (alpha += 4) if (rgba[alpha] != 255) return false;
    return true;
}

/// Encodes at `size`, scaling first when it differs from the source; the
/// scaled copy is wiped.
fn encodeAt(allocator: Allocator, image: pixels.Image, size: Size, options: encode.Options) ![]u8 {
    const scaled = if (size.pixels() == image.size.pixels()) null else try pixels.downsample(allocator, image, size);
    defer if (scaled) |owned| owned.deinit(allocator);
    return encode.encode(allocator, if (scaled) |owned| owned.image() else image, options);
}

fn encodeBounded(allocator: Allocator, rgba: []const u8, source: Size, initial: Size, limit: usize, options: encode.Options) !Encoded {
    const image = try pixels.Image.init(rgba, source);
    const format: attachment.Format = switch (options) {
        .png => .png,
        .jpeg => .jpeg,
    };
    var size = initial;
    while (true) {
        const bytes = try encodeAt(allocator, image, size, options);
        if (bytes.len <= limit) return .{ .bytes = bytes, .size = size, .format = format };
        const budget: usize = @intCast(@max(1, size.pixels() * limit / bytes.len * 9 / 10));
        wipe(allocator, bytes);
        if (size.pixels() == 1) return error.ImageTooLarge;
        size = fit(size, budget);
    }
}

test "attachment model PNG preserves pixels within limits and bounds thin images on either axis" {
    const a = std.testing.allocator;
    for ([_]Size{ .{ .width = 2000, .height = 1 }, .{ .width = 2001, .height = 1 }, .{ .width = 1, .height = 2001 } }) |size| {
        const rgba = try a.alloc(u8, @intCast(4 * size.pixels()));
        defer a.free(rgba);
        @memset(rgba, 128);
        const original = try encode.encode(a, try pixels.Image.init(rgba, size), .{ .png = .{} });
        defer a.free(original);
        var work = try Work.fromOriginal(a, try a.dupe(u8, original), .png);
        defer work.deinit(a);
        try std.testing.expectEqual(@max(size.width, size.height) <= 2000, work.passthrough);
        if (!work.passthrough) try work.decode(a, .{ .decode_fn = attachment.testing.decode });
        try work.renderModel(a);
        const result = try metadata.read(work.model);
        try std.testing.expectEqual(@min(2000, size.width), result.size.width);
        try std.testing.expectEqual(@min(2000, size.height), result.size.height);
        try std.testing.expect(work.model.len <= attachment.max_image_preview_bytes);
        if (work.passthrough) try std.testing.expectEqualSlices(u8, original, work.model);
        try std.testing.expectEqual(attachment.Format.png, work.model_format);
    }
}

test "an original with a non-normal Exif orientation is re-encoded, not sent as stored" {
    const a = std.testing.allocator;
    var rgba: [64 * 32 * 4]u8 = undefined;
    for (0..rgba.len / 4) |index| rgba[index * 4 ..][0..4].* = .{ @truncate(index), 90, 160, 255 };
    const jpeg = try encode.encode(a, try pixels.Image.init(&rgba, .{ .width = 64, .height = 32 }), .{ .jpeg = .{ .quality = 85 } });
    defer a.free(jpeg);
    for ([_]struct { orientation: u8, passthrough: bool }{ .{ .orientation = 0, .passthrough = true }, .{ .orientation = 1, .passthrough = true }, .{ .orientation = 6, .passthrough = false }, .{ .orientation = 3, .passthrough = false } }) |case| {
        // Orientation 0 here means no Exif at all; otherwise an APP1 after APP0.
        var app1: [36]u8 = undefined;
        @memcpy(app1[0..10], "\xff\xe1\x00\x22Exif\x00\x00");
        @memcpy(app1[10..36], "MM\x00*\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00");
        app1[29] = case.orientation;
        const original = if (case.orientation == 0) try a.dupe(u8, jpeg) else try std.mem.concat(a, u8, &.{ jpeg[0..20], &app1, jpeg[20..] });
        var work = Work.fromOriginal(a, original, .jpeg) catch |err| {
            a.free(original);
            return err;
        };
        defer work.deinit(a);
        try std.testing.expectEqual(case.passthrough, work.passthrough);
    }
}

const texture = struct {
    /// Photo-like value noise with grain, one 16-pixel lattice per channel;
    /// flat alpha unless `alpha` says otherwise.
    fn decode(context: ?*anyopaque, _: []const u8, buffer: []u8, _: usize) anyerror!Size {
        const alpha: *const u8 = @ptrCast(context.?);
        const size: Size = .{ .width = 1200, .height = 900 };
        for (0..size.height) |y| for (0..size.width) |x| {
            buffer[(y * size.width + x) * 4 ..][0..4].* = .{ value(x, y, 1), value(x, y, 2), value(x, y, 3), alpha.* };
        };
        return size;
    }

    fn hash(x: usize, y: usize, seed: u64) u8 {
        return @truncate(((@as(u64, x) *% 73856093) ^ (@as(u64, y) *% 19349663) ^ (seed *% 83492791)) *% 0x9e3779b97f4a7c15 >> 56);
    }

    fn value(x: usize, y: usize, seed: u64) u8 {
        const cell = 16;
        const fx: i32 = @intCast(x % cell);
        const fy: i32 = @intCast(y % cell);
        const top = @as(i32, hash(x / cell, y / cell, seed)) * (cell - fx) + @as(i32, hash(x / cell + 1, y / cell, seed)) * fx;
        const bottom = @as(i32, hash(x / cell, y / cell + 1, seed)) * (cell - fx) + @as(i32, hash(x / cell + 1, y / cell + 1, seed)) * fx;
        const grain = @as(i32, hash(x, y, seed + 7) & 15) - 8;
        return @intCast(std.math.clamp(@divTrunc(top * (cell - fy) + bottom * fy, cell * cell) + grain, 0, 255));
    }
};

test "an opaque photo that does not fit as PNG is sent as JPEG at its full size" {
    const a = std.testing.allocator;
    var alpha: u8 = 255;
    var work = try Work.fromOriginal(a, try a.dupe(u8, "decoded by the test"), .png);
    defer work.deinit(a);
    try work.decode(a, .{ .context = &alpha, .decode_fn = texture.decode });
    try work.render(a);
    try std.testing.expectEqual(attachment.Format.jpeg, work.model_format);
    const model = try metadata.read(work.model);
    try std.testing.expectEqual(metadata.Format.jpeg, model.format);
    try std.testing.expectEqual(work.decoded, model.size);
    try std.testing.expect(work.model.len <= attachment.max_image_preview_bytes);
    // Chip thumbnails stay PNG.
    try std.testing.expectEqual(metadata.Format.png, (try metadata.read(work.thumbnail.bytes)).format);
}

test "a photo with transparency keeps shrinking as PNG" {
    const a = std.testing.allocator;
    var alpha: u8 = 254;
    var work = try Work.fromOriginal(a, try a.dupe(u8, "decoded by the test"), .png);
    defer work.deinit(a);
    try work.decode(a, .{ .context = &alpha, .decode_fn = texture.decode });
    try work.renderModel(a);
    try std.testing.expectEqual(attachment.Format.png, work.model_format);
    const model = try metadata.read(work.model);
    try std.testing.expectEqual(metadata.Format.png, model.format);
    try std.testing.expect(model.size.pixels() < work.decoded.pixels());
    try std.testing.expect(work.model.len <= attachment.max_image_preview_bytes);
}
