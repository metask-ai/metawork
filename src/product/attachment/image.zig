const std = @import("std");
const metadata = @import("metawork_image_metadata");
const encode = @import("metawork_image_encode");
const pixels = @import("metawork_image_pixels");
const attachment = @import("../attachment.zig");
const Allocator = std.mem.Allocator;

const Size = pixels.Size;

/// The Application's platform decoder, which any worker may call.
pub const Decoder = pixels.Decoder;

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
        self.decoded = decoder.decode(self.original, self.buffer, self.buffer.len / 4) catch return error.UnsupportedType;
    }

    /// Decodes and renders in one go, for a worker that does both.
    pub fn prepare(self: *Work, allocator: Allocator, decoder: Decoder) !void {
        try self.decode(allocator, decoder);
        try self.render(allocator);
    }

    pub fn renderModel(self: *Work, allocator: Allocator) !void {
        if (self.passthrough) {
            self.model = self.original;
            self.original = &.{};
            self.model_format = self.format;
        } else {
            const decoded = try pixels.Image.init(self.buffer[0..@intCast(self.decoded.pixels() * 4)], self.decoded);
            const encoded = try encodeModel(allocator, decoded, self.decoded.limitSide(attachment.max_image_preview_side), attachment.max_image_preview_bytes, attachment.model_image_jpeg_quality);
            self.model = encoded.bytes;
            self.model_format = encoded.format;
        }
    }

    pub fn render(self: *Work, allocator: Allocator) !void {
        defer {
            wipe(allocator, self.buffer);
            self.buffer = &.{};
        }
        const decoded = try pixels.Image.init(self.buffer[0..@intCast(self.decoded.pixels() * 4)], self.decoded);
        try self.renderModel(allocator);
        const chip = self.decoded.limitSide(attachment.max_image_thumbnail_side);
        self.thumbnail = encodeBounded(allocator, decoded, chip, attachment.max_image_thumbnail_bytes, .{ .png = .{} }) catch .{};
    }

    pub fn deinit(self: *Work, allocator: Allocator) void {
        for ([_][]u8{ self.original, self.buffer, self.model, self.thumbnail.bytes }) |bytes| wipe(allocator, bytes);
    }
};

/// A picture for an image model to edit or follow: always decoded, upright,
/// and encoded again, so nothing the file says beside its pixels, such as
/// where it was taken, goes along. Takes `original` and gives it back to
/// `allocator` as soon as it is decoded; the caller owns the result's bytes.
pub fn encodeForGeneration(allocator: Allocator, original: []u8, decoder: Decoder) !Encoded {
    var file = original;
    defer wipe(allocator, file);
    const buffer = try allocator.alloc(u8, 4 * attachment.max_generation_image_pixels);
    defer wipe(allocator, buffer);
    const size = decoder.decode(file, buffer, attachment.max_generation_image_pixels) catch return error.UnsupportedType;
    wipe(allocator, file);
    file = &.{};
    const decoded = try pixels.Image.init(buffer[0..@intCast(size.pixels() * 4)], size);
    return encodeModel(allocator, decoded, size.limitSide(attachment.max_generation_image_side), attachment.max_generation_image_bytes, attachment.generation_image_jpeg_quality);
}

/// Model images keep PNG while it fits the byte budget at the target size,
/// so screenshots and diagrams stay lossless. An opaque image that does not
/// fit is sent as JPEG at `jpeg_quality` instead; one with transparency,
/// which JPEG cannot carry, keeps shrinking as PNG.
fn encodeModel(allocator: Allocator, image: pixels.Image, initial: Size, limit: usize, jpeg_quality: u8) !Encoded {
    if (image.isOpaque()) {
        const png = try encode.encodeScaled(allocator, image, initial, .{ .png = .{} });
        if (png.len <= limit) return .{ .bytes = png, .size = initial, .format = .png };
        wipe(allocator, png);
        return encodeBounded(allocator, image, initial, limit, .{ .jpeg = .{ .quality = jpeg_quality } });
    }
    return encodeBounded(allocator, image, initial, limit, .{ .png = .{} });
}

fn encodeBounded(allocator: Allocator, image: pixels.Image, initial: Size, limit: usize, options: encode.Options) !Encoded {
    const bounded = try encode.encodeBounded(allocator, image, initial, limit, options);
    return .{ .bytes = bounded.bytes, .size = bounded.size, .format = switch (options) {
        .png => .png,
        .jpeg => .jpeg,
    } };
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

        // For an image model every one is encoded again, as the decoder
        // turned it, and says nothing else of the original.
        const Upright = struct {
            fn decode(_: ?*anyopaque, bytes: []const u8, buffer: []u8, _: usize) anyerror!Size {
                const turned = (try metadata.read(bytes)).orientation == .rotate_90;
                @memset(buffer[0 .. 64 * 32 * 4], 200);
                return if (turned) .{ .width = 32, .height = 64 } else .{ .width = 64, .height = 32 };
            }
        };
        const sent = try encodeForGeneration(a, try a.dupe(u8, work.original), .{ .decode_fn = Upright.decode });
        defer a.free(sent.bytes);
        const facts = try metadata.read(sent.bytes);
        try std.testing.expectEqual(metadata.Format.png, facts.format);
        try std.testing.expectEqual(.normal, facts.orientation);
        try std.testing.expectEqual(@as(u32, if (case.orientation == 6) 32 else 64), facts.size.width);
        try std.testing.expect(std.mem.indexOf(u8, sent.bytes, "Exif") == null);
    }
}

const texture = struct {
    /// Photo-like value noise with grain, one 16-pixel lattice per channel;
    /// flat alpha unless `alpha` says otherwise.
    fn decode(context: ?*anyopaque, _: []const u8, buffer: []u8, _: usize) anyerror!Size {
        return fill(buffer, .{ .width = 1200, .height = 900 }, @as(*const u8, @ptrCast(context.?)).*);
    }

    /// The size a generated picture has.
    fn decodeGenerated(_: ?*anyopaque, _: []const u8, buffer: []u8, _: usize) anyerror!Size {
        return fill(buffer, .{ .width = 2048, .height = 2048 }, 255);
    }

    fn fill(buffer: []u8, size: Size, alpha: u8) Size {
        for (0..size.height) |y| for (0..size.width) |x| {
            buffer[(y * size.width + x) * 4 ..][0..4].* = .{ value(x, y, 1), value(x, y, 2), value(x, y, 3), alpha };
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

test "a picture for an image model keeps a generated picture's size, within the memory one read holds" {
    // The reservation of the Agent's `view_image.read_bytes`.
    var limited: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .{ .requested_memory_limit = 112 * 1024 * 1024 };
    defer std.debug.assert(limited.deinit() == .ok);
    const a = limited.allocator();
    const sent = try encodeForGeneration(a, try a.alloc(u8, attachment.max_generation_file_bytes), .{ .decode_fn = texture.decodeGenerated });
    defer a.free(sent.bytes);
    // It does not fit as PNG: JPEG keeps every pixel.
    try std.testing.expectEqual(attachment.Format.jpeg, sent.format);
    try std.testing.expectEqual(Size{ .width = 2048, .height = 2048 }, (try metadata.read(sent.bytes)).size);
    try std.testing.expect(sent.bytes.len <= attachment.max_generation_image_bytes);
}
