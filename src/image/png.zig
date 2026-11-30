//! Lossless 8-bit RGBA PNG with an Up filter and a single zlib stream.
const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub fn encode(allocator: Allocator, rgba: []const u8, width: u32, height: u32) ![]u8 {
    const stride = try std.math.mul(usize, width, 4);
    if (stride == 0 or height == 0 or rgba.len != try std.math.mul(usize, stride, height)) return error.InvalidImage;
    var png = try std.Io.Writer.Allocating.initCapacity(allocator, 4096);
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

test "encoded PNG has valid chunks and Up-filtered zlib rows" {
    const allocator = std.testing.allocator;
    const bytes = try encode(allocator, &.{ 10, 30, 50, 255, 5, 60, 50, 255 }, 1, 2);
    defer allocator.free(bytes);
    const info = try @import("image_container").inspect(bytes);
    try std.testing.expectEqual(@as(u32, 2), info.height);
    const length = std.mem.readInt(u32, bytes[33..37], .big);
    var input = std.Io.Reader.fixed(bytes[41..][0..length]);
    var window: [flate.max_window_len]u8 = undefined;
    var decompressor = flate.Decompress.init(&input, .zlib, &window);
    var rows: [11]u8 = undefined;
    const count = try decompressor.reader.readSliceShort(&rows);
    try std.testing.expectEqualSlices(u8, &.{ 2, 10, 30, 50, 255, 2, 251, 30, 0, 0 }, rows[0..count]);
}
