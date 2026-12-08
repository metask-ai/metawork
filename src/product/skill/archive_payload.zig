//! Read a ZIP entry's data independently of its filename. The Skill importer
//! chooses the destination from the decoded, preflighted central directory.
const std = @import("std");

offset: u64,
method: std.zip.CompressionMethod,
compressed_size: u64,
size: u64,

pub fn inspect(reader: *std.Io.File.Reader, entry: std.zip.Iterator.Entry) !@This() {
    try reader.seekTo(entry.file_offset);
    const local = try reader.interface.takeStruct(std.zip.LocalFileHeader, .little);
    if (!std.mem.eql(u8, &local.signature, &std.zip.local_file_header_sig) or
        local.version_needed_to_extract != entry.version_needed_to_extract or
        local.last_modification_time != entry.last_modification_time or
        local.last_modification_date != entry.last_modification_date or
        @as(u16, @bitCast(local.flags)) != @as(u16, @bitCast(entry.flags)) or
        (local.crc32 != 0 and local.crc32 != entry.crc32) or
        local.filename_len != entry.filename_len) return error.ArchiveCorrupt;
    try reader.interface.discardAll(local.filename_len);

    var size: u64 = local.uncompressed_size;
    var compressed: u64 = local.compressed_size;
    var extra_len: usize = local.extra_len;
    while (extra_len >= 4) {
        const kind = try reader.interface.takeEnum(std.zip.ExtraHeader, .little);
        var len: usize = try reader.interface.takeInt(u16, .little);
        if (len > extra_len - 4) return error.ArchiveCorrupt;
        extra_len -= 4 + len;
        if (kind == .zip64_info) {
            if (local.uncompressed_size == std.math.maxInt(u32)) {
                if (len < 8) return error.ArchiveCorrupt;
                size = try reader.interface.takeInt(u64, .little);
                len -= 8;
            }
            if (local.compressed_size == std.math.maxInt(u32)) {
                if (len < 8) return error.ArchiveCorrupt;
                compressed = try reader.interface.takeInt(u64, .little);
                len -= 8;
            }
        }
        try reader.interface.discardAll(len);
    }
    try reader.interface.discardAll(extra_len);
    // Entries with a data descriptor may leave the local sizes at zero.
    if ((size != 0 and size != entry.uncompressed_size) or
        (compressed != 0 and compressed != entry.compressed_size)) return error.ArchiveCorrupt;
    return .{
        .offset = reader.logicalPos(),
        .method = entry.compression_method,
        .compressed_size = entry.compressed_size,
        .size = entry.uncompressed_size,
    };
}

pub fn writeTo(self: @This(), reader: *std.Io.File.Reader, output: *std.Io.Writer) !void {
    try reader.seekTo(self.offset);
    var input_buffer: [4096]u8 = undefined;
    var input = reader.interface.limited(.limited64(self.compressed_size), &input_buffer);
    switch (self.method) {
        .store => try input.interface.streamExact64(output, self.size),
        .deflate => {
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var decoder: std.compress.flate.Decompress = .init(&input.interface, .raw, &window);
            try decoder.reader.streamExact64(output, self.size);
        },
        else => unreachable, // Checked during preflight.
    }
}

test "local ZIP64 sizes are checked and data descriptors may supply missing sizes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "local-header", .{ .read = true });
    defer file.close(io);
    for ([_]bool{ false, true }) |zip64| {
        var entry = std.mem.zeroes(std.zip.Iterator.Entry);
        entry.filename_len = "guide".len;
        entry.flags = @bitCast(@as(u16, if (zip64) 0 else 1 << 3));
        entry.uncompressed_size = 4;
        entry.compressed_size = 4;

        var local = std.mem.zeroes(std.zip.LocalFileHeader);
        local.signature = std.zip.local_file_header_sig;
        local.flags = entry.flags;
        local.filename_len = @intCast(entry.filename_len);
        if (zip64) {
            local.extra_len = 20;
            local.uncompressed_size = std.math.maxInt(u32);
            local.compressed_size = std.math.maxInt(u32);
        }
        var output_buffer: [128]u8 = undefined;
        var writer = file.writer(io, &output_buffer);
        try writer.interface.writeStruct(local, .little);
        try writer.interface.writeAll("guide");
        if (zip64) {
            try writer.interface.writeInt(u16, @intFromEnum(std.zip.ExtraHeader.zip64_info), .little);
            try writer.interface.writeInt(u16, 16, .little);
            try writer.interface.writeInt(u64, entry.uncompressed_size, .little);
            try writer.interface.writeInt(u64, entry.compressed_size, .little);
        }
        try writer.interface.writeAll("data");
        try writer.interface.flush();

        var buffer: [64]u8 = undefined;
        var reader = file.reader(io, &buffer);
        const data = try inspect(&reader, entry);
        var result: [4]u8 = undefined;
        var output = std.Io.Writer.fixed(&result);
        try data.writeTo(&reader, &output);
        try std.testing.expectEqualStrings("data", output.buffered());
        if (zip64) {
            entry.uncompressed_size += 1;
            try std.testing.expectError(error.ArchiveCorrupt, inspect(&reader, entry));
        }
    }
}
