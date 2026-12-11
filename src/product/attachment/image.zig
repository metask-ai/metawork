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

const Encoded = struct { bytes: []u8 = &.{}, size: Size = .{ .width = 0, .height = 0 } };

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
            const rgba = self.buffer[0..@intCast(self.decoded.pixels() * 4)];
            self.model = (try encodeBounded(allocator, rgba, self.decoded, limitSide(self.decoded, attachment.max_image_preview_side), attachment.max_image_preview_bytes)).bytes;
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
        self.thumbnail = encodeBounded(allocator, rgba, self.decoded, chip, attachment.max_image_thumbnail_bytes) catch .{};
    }

    pub fn deinit(self: *Work, allocator: Allocator) void {
        for ([_][]u8{ self.original, self.buffer, self.model, self.thumbnail.bytes }) |bytes| wipe(allocator, bytes);
    }
};

fn encodeBounded(allocator: Allocator, rgba: []const u8, source: Size, initial: Size, limit: usize) !Encoded {
    const image = try pixels.Image.init(rgba, source);
    var size = initial;
    while (true) {
        const scaled = if (size.pixels() == source.pixels()) null else try pixels.downsample(allocator, image, size);
        defer if (scaled) |owned| owned.deinit(allocator);
        const bytes = try encode.encode(allocator, if (scaled) |owned| owned.image() else image, .{ .png = .{} });
        if (bytes.len <= limit) return .{ .bytes = bytes, .size = size };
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
