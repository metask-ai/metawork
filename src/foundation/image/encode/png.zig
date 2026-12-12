//! Lossless 8-bit RGBA PNG with an Up filter and a single zlib stream.
const std = @import("std");
const pixels = @import("metawork_image_pixels");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

// Writer.Allocating can grow several times, or fail with a partially written
// IDAT. Wipe each discarded allocation, including those replaced on growth.
const Scratch = struct {
    backing: Allocator,

    fn allocator(self: *Scratch) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Scratch = @ptrCast(@alignCast(ctx));
        return self.backing.rawAlloc(len, alignment, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Scratch = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, memory);
        self.backing.rawFree(memory, alignment, ra);
    }
};

/// PNG has nothing to choose yet.
pub const Options = struct {};

/// InvalidImage also covers compressed data past one IDAT chunk's 4 GiB.
pub const Error = error{ InvalidImage, OutOfMemory, WriteFailed };

pub fn encode(allocator: Allocator, image: pixels.Image, options: Options) Error![]u8 {
    _ = options;
    try image.validate();
    const width = image.size.width;
    const height = image.size.height;
    const rgba = image.bytes;
    const stride = @as(usize, width) * 4;
    var scratch: Scratch = .{ .backing = allocator };
    var png = try std.Io.Writer.Allocating.initCapacity(scratch.allocator(), 4096);
    defer png.deinit();
    const out = &png.writer;
    try out.writeAll("\x89PNG\r\n\x1a\n");
    try out.writeInt(u32, 13, .big);
    try out.writeAll("IHDR");
    try out.writeInt(u32, width, .big);
    try out.writeInt(u32, height, .big);
    try out.writeAll(&.{ 8, 6, 0, 0, 0 });
    try out.writeInt(u32, std.hash.Crc32.hash(png.written()[12..]), .big);

    const idat = out.end;
    try out.writeAll("\x00\x00\x00\x00IDAT");
    const window = try allocator.alloc(u8, 2 * flate.max_window_len);
    defer {
        std.crypto.secureZero(u8, window);
        allocator.free(window);
    }
    var compressor = try flate.Compress.init(out, window, .zlib, .level_1);
    // The compressor keeps literal tokens in addition to the filtered rows in window.
    defer std.crypto.secureZero(u8, std.mem.asBytes(&compressor));
    for (0..height) |y| {
        const row = rgba[y * stride ..][0..stride];
        try compressor.writer.writeByte(2);
        if (y == 0) {
            try compressor.writer.writeAll(row);
        } else {
            const above = rgba[(y - 1) * stride ..][0..stride];
            var offset: usize = 0;
            while (offset < stride) {
                const count = @min(stride - offset, 4096);
                const filtered = try compressor.writer.writableSlice(count);
                for (filtered, row[offset..][0..count], above[offset..][0..count]) |*dst, value, predictor| dst.* = value -% predictor;
                offset += count;
            }
        }
    }
    try compressor.finish();
    const length = std.math.cast(u32, out.end - idat - 8) orelse return error.InvalidImage;
    std.mem.writeInt(u32, png.written()[idat..][0..4], length, .big);
    try out.writeInt(u32, std.hash.Crc32.hash(png.written()[idat + 4 ..]), .big);
    try out.writeAll("\x00\x00\x00\x00IEND\xae\x42\x60\x82");
    return png.toOwnedSlice();
}

test "discarded PNG output is wiped on writer growth and on encoding failure" {
    var memory: [4096]u8 = @splat(0xab);
    var backing = std.heap.FixedBufferAllocator.init(&memory);
    var scratch: Scratch = .{ .backing = backing.allocator() };
    var output = try std.Io.Writer.Allocating.initCapacity(scratch.allocator(), 16);
    defer output.deinit();
    try output.writer.writeAll(&([_]u8{0x55} ** 16));
    try output.writer.writeAll(&([_]u8{0x77} ** 16));
    try std.testing.expect(std.mem.allEqual(u8, memory[0..16], 0));

    var limited: [4096]u8 = @splat(0xab);
    var failing = std.heap.FixedBufferAllocator.init(&limited);
    // The PNG header fits but allocating the compression window fails.
    try std.testing.expectError(error.OutOfMemory, encode(failing.allocator(), try .init(&.{ 0, 0, 0, 255 }, .{ .width = 1, .height = 1 }), .{}));
    try std.testing.expect(std.mem.allEqual(u8, &limited, 0));
}

test "encoded PNG has valid chunks and Up-filtered zlib rows" {
    const allocator = std.testing.allocator;
    const bytes = try encode(allocator, try .init(&.{ 10, 30, 50, 255, 5, 60, 50, 255 }, .{ .width = 1, .height = 2 }), .{});
    defer allocator.free(bytes);
    const info = try @import("metawork_image_metadata").read(bytes);
    try std.testing.expectEqual(@as(u32, 2), info.size.height);
    const length = std.mem.readInt(u32, bytes[33..37], .big);
    var input = std.Io.Reader.fixed(bytes[41..][0..length]);
    var window: [flate.max_window_len]u8 = undefined;
    var decompressor = flate.Decompress.init(&input, .zlib, &window);
    var rows: [11]u8 = undefined;
    const count = try decompressor.reader.readSliceShort(&rows);
    try std.testing.expectEqualSlices(u8, &.{ 2, 10, 30, 50, 255, 2, 251, 30, 0, 0 }, rows[0..count]);
}

test "PNG output is pinned byte for byte" {
    // A single pixel, odd sizes, thin strips and a size past one deflate
    // window of rows; flat, gradient and noisy pixels with varying alpha.
    const a = std.testing.allocator;
    const sizes = [_][2]u32{ .{ 1, 1 }, .{ 7, 9 }, .{ 16, 16 }, .{ 17, 33 }, .{ 255, 3 }, .{ 3, 255 }, .{ 300, 200 } };
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    for (sizes) |size| {
        for (0..3) |pattern| {
            const rgba = try a.alloc(u8, @as(usize, size[0]) * size[1] * 4);
            defer a.free(rgba);
            for (0..size[1]) |y| for (0..size[0]) |x| {
                const hash = (@as(u64, y) * 65599 + x) *% 0x9e3779b97f4a7c15;
                rgba[(y * size[0] + x) * 4 ..][0..4].* = switch (pattern) {
                    0 => .{ 40, 80, 120, 255 },
                    1 => .{ @truncate(x * 255 / @max(1, size[0] - 1)), @truncate(y * 255 / @max(1, size[1] - 1)), @truncate(x + y), @truncate(255 - y % 256) },
                    else => .{ @truncate(hash >> 56), @truncate(hash >> 48), @truncate(hash >> 40), @truncate(hash >> 32) },
                };
            };
            const bytes = try encode(a, try .init(rgba, .{ .width = size[0], .height = size[1] }), .{});
            defer a.free(bytes);
            digest.update(bytes);
        }
    }
    try std.testing.expectEqualStrings("3c31e9f571b2b50afcc3844a6c59b8df30141f249867d266015fc13763776568", &std.fmt.bytesToHex(digest.finalResult(), .lower));
}
