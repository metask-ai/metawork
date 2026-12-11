//! Pure encoded-image container facts. Callers own admission and EOF policy.
//! No pixel decoder, platform effects, credentials, or Product/Agent authority.
const std = @import("std");

test "container termination is a fact and trailing bytes do not repair truncation" {
    // Structurally bounded JPEG; this fixture does not assert pixel decodability.
    const jpeg = "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00" ++
        "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x01\xff\xd9";
    const info = try inspect(jpeg ++ "appended-motion-data");
    try std.testing.expectEqual(Format.jpeg, info.format);
    try std.testing.expectEqual(@as(u32, 3), info.width);
    try std.testing.expectEqual(@as(u32, 2), info.height);
    try std.testing.expectEqual(jpeg.len, info.container_end);
    try std.testing.expectEqual(@as(usize, 20), info.trailingBytes(jpeg.len + 20));
    for (0..jpeg.len) |len| {
        if (inspect(jpeg[0..len])) |_| return error.TruncatedContainerAccepted else |_| {}
    }
}

test "WebP RIFF bounds remain strict inside a file with trailing data" {
    const webp = "RIFF\x12\x00\x00\x00WEBPVP8L\x05\x00\x00\x00\x2f\x02\x40\x00\x00\x00";
    const info = try inspect(webp ++ "tail");
    try std.testing.expectEqual(Format.webp, info.format);
    try std.testing.expectEqual(webp.len, info.container_end);
    try std.testing.expectEqual(@as(u64, 6), info.pixels());
    var damaged = webp.*;
    damaged[16] = 0xff;
    try std.testing.expectError(error.InvalidImage, inspect(&damaged));
    damaged = webp.*;
    damaged[4] = 0xff;
    try std.testing.expectError(error.InvalidImage, inspect(&damaged));
}

pub const Format = enum { png, jpeg, webp };

/// Exif Orientation (TIFF tag 0x0112). Each value names what to do to the
/// stored pixels to display them; `width` and `height` stay the stored size.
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

pub const Info = struct {
    format: Format,
    width: u32,
    height: u32,
    animated: bool = false,
    /// From the container's Exif. Absent or damaged Exif reads as `.normal`:
    /// metadata never invalidates the image.
    orientation: Orientation = .normal,
    container_end: usize,

    pub fn pixels(self: Info) u64 {
        return @as(u64, self.width) * self.height;
    }
    pub fn trailingBytes(self: Info, length: usize) usize {
        return length - self.container_end;
    }
    pub fn mediaType(self: Info) []const u8 {
        return switch (self.format) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .webp => "image/webp",
        };
    }
};

pub fn inspect(bytes: []const u8) error{ InvalidImage, UnsupportedFormat }!Info {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return inspectPng(bytes);
    if (std.mem.startsWith(u8, bytes, "\xff\xd8")) return inspectJpeg(bytes);
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return inspectWebp(bytes);
    return error.UnsupportedFormat;
}

fn inspectJpeg(bytes: []const u8) !Info {
    var width: u32 = 0;
    var height: u32 = 0;
    var offset: usize = 2;
    var frame = false;
    var scan = false;
    var entropy = false;
    var orientation: ?Orientation = null;
    while (offset < bytes.len) {
        if (entropy) {
            while (offset < bytes.len and bytes[offset] != 0xff) : (offset += 1) {}
        }
        if (offset >= bytes.len or bytes[offset] != 0xff) return error.InvalidImage;
        while (offset < bytes.len and bytes[offset] == 0xff) : (offset += 1) {}
        if (offset >= bytes.len) return error.InvalidImage;
        const marker = bytes[offset];
        offset += 1;
        if (entropy and (marker == 0 or (marker >= 0xd0 and marker <= 0xd7))) continue;
        entropy = false;
        if (marker == 0xd9) {
            if (!frame or !scan or width == 0 or height == 0) return error.InvalidImage;
            return .{ .format = .jpeg, .width = width, .height = height, .orientation = orientation orelse .normal, .container_end = offset };
        }
        if (marker == 0 or marker == 0xd8 or (marker >= 0xd0 and marker <= 0xd7)) return error.InvalidImage;
        if (marker == 0x01) continue;
        if (bytes.len - offset < 2) return error.InvalidImage;
        const length: usize = std.mem.readInt(u16, bytes[offset..][0..2], .big);
        if (length < 2 or length > bytes.len - offset) return error.InvalidImage;
        const segment = bytes[offset..][0..length];
        // Only the first Exif APP1 ahead of the first scan counts.
        if (marker == 0xe1 and !scan and orientation == null and std.mem.startsWith(u8, segment[2..], exif_identifier))
            orientation = exifOrientation(segment[2 + exif_identifier.len ..]);
        const is_frame = marker >= 0xc0 and marker <= 0xcf and marker != 0xc4 and marker != 0xc8 and marker != 0xcc;
        if (is_frame) {
            if (frame or length < 8) return error.InvalidImage;
            const components: usize = segment[7];
            if (components == 0 or components > 4 or length != 8 + 3 * components) return error.InvalidImage;
            width = std.mem.readInt(u16, segment[5..7], .big);
            height = std.mem.readInt(u16, segment[3..5], .big);
            frame = true;
        }
        if (marker == 0xda) {
            if (!frame or length < 6) return error.InvalidImage;
            const components: usize = segment[2];
            if (components == 0 or components > 4 or length != 6 + 2 * components) return error.InvalidImage;
            scan = true;
            entropy = true;
        }
        offset += length;
    }
    return error.InvalidImage;
}

fn inspectWebp(input: []const u8) !Info {
    const declared: usize = std.mem.readInt(u32, input[4..8], .little);
    if (declared < 4 or declared > input.len - 8) return error.InvalidImage;
    const bytes = input[0 .. declared + 8];
    var animated = false;
    var offset: usize = 12;
    var image = false;
    var width: u32 = 0;
    var height: u32 = 0;
    var canvas_width: u32 = 0;
    var canvas_height: u32 = 0;
    var extended = false;
    var orientation: ?Orientation = null;
    while (bytes.len - offset >= 8) {
        const kind = bytes[offset..][0..4];
        const length: usize = std.mem.readInt(u32, bytes[offset + 4 ..][0..4], .little);
        if (length > bytes.len - offset - 8) return error.InvalidImage;
        const data = bytes[offset + 8 ..][0..length];
        if (std.mem.eql(u8, kind, "ANIM") or std.mem.eql(u8, kind, "ANMF")) animated = true;
        if (std.mem.eql(u8, kind, "VP8X")) {
            if (offset != 12 or length != 10) return error.InvalidImage;
            if (data[0] & 2 != 0) animated = true;
            extended = true;
            canvas_width = 1 + @as(u32, std.mem.readInt(u24, data[4..7], .little));
            canvas_height = 1 + @as(u32, std.mem.readInt(u24, data[7..10], .little));
        } else if (std.mem.eql(u8, kind, "VP8 ")) {
            if (image or length < 10 or data[0] & 1 != 0 or !std.mem.eql(u8, data[3..6], "\x9d\x01\x2a")) return error.InvalidImage;
            width = std.mem.readInt(u16, data[6..8], .little) & 0x3fff;
            height = std.mem.readInt(u16, data[8..10], .little) & 0x3fff;
            image = true;
        } else if (std.mem.eql(u8, kind, "EXIF")) {
            // RFC 9649 lets metadata chunks sit anywhere and readers keep the
            // first. It does not say whether the payload carries the JPEG
            // APP1 identifier, so both spellings are read.
            if (extended and orientation == null)
                orientation = exifOrientation(if (std.mem.startsWith(u8, data, exif_identifier)) data[exif_identifier.len..] else data);
        } else if (std.mem.eql(u8, kind, "VP8L")) {
            if (image or length < 5 or data[0] != 0x2f) return error.InvalidImage;
            const packed_size = std.mem.readInt(u32, data[1..5], .little);
            if (packed_size >> 29 != 0) return error.InvalidImage;
            width = (packed_size & 0x3fff) + 1;
            height = ((packed_size >> 14) & 0x3fff) + 1;
            image = true;
        }
        offset += 8 + length;
        if (length & 1 != 0) {
            if (offset >= bytes.len) return error.InvalidImage;
            offset += 1;
        }
    }
    if ((!image and !animated) or offset != bytes.len) return error.InvalidImage;
    if (image and canvas_width != 0 and (canvas_width != width or canvas_height != height)) return error.InvalidImage;
    if (!image) {
        width = canvas_width;
        height = canvas_height;
    }
    if (width == 0 or height == 0) return error.InvalidImage;
    return .{ .format = .webp, .width = width, .height = height, .animated = animated, .orientation = orientation orelse .normal, .container_end = bytes.len };
}

fn inspectPng(bytes: []const u8) !Info {
    var width: u32 = 0;
    var height: u32 = 0;
    var animated = false;
    if (bytes.len < 45 or !std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return error.InvalidImage;
    var offset: usize = 8;
    var saw_data = false;
    // PNG-3 allows one eXIf, before IDAT; any other placement is not trusted.
    var exif_chunks: usize = 0;
    var orientation: Orientation = .normal;
    while (bytes.len - offset >= 12) {
        const len: usize = std.mem.readInt(u32, bytes[offset..][0..4], .big);
        if (len > bytes.len - offset - 12) return error.InvalidImage;
        const kind = bytes[offset + 4 ..][0..4];
        const payload = bytes[offset + 8 ..][0..len];
        const crc = std.mem.readInt(u32, bytes[offset + 8 + len ..][0..4], .big);
        if (std.hash.Crc32.hash(bytes[offset + 4 ..][0 .. len + 4]) != crc) return error.InvalidImage;
        if (offset == 8) {
            if (!std.mem.eql(u8, kind, "IHDR") or len != 13) return error.InvalidImage;
            width = std.mem.readInt(u32, payload[0..4], .big);
            height = std.mem.readInt(u32, payload[4..8], .big);
            if (width == 0 or height == 0) return error.InvalidImage;
        } else if (std.mem.eql(u8, kind, "IHDR")) return error.InvalidImage;
        if (std.mem.eql(u8, kind, "acTL") or std.mem.eql(u8, kind, "fcTL") or std.mem.eql(u8, kind, "fdAT")) animated = true;
        if (std.mem.eql(u8, kind, "eXIf")) {
            exif_chunks += 1;
            orientation = if (exif_chunks == 1 and !saw_data) exifOrientation(payload) else .normal;
        }
        if (std.mem.eql(u8, kind, "IDAT")) saw_data = true;
        offset += len + 12;
        if (std.mem.eql(u8, kind, "IEND")) {
            if (len != 0 or !saw_data) return error.InvalidImage;
            return .{ .format = .png, .width = width, .height = height, .animated = animated, .orientation = orientation, .container_end = offset };
        }
    }
    return error.InvalidImage;
}

const exif_identifier = "Exif\x00\x00";

/// Reads Orientation from a TIFF-structured Exif payload: the byte-order
/// header, then IFD0 only. Any structure that does not hold reads as normal.
fn exifOrientation(tiff: []const u8) Orientation {
    if (tiff.len < 8) return .normal;
    const endian: std.builtin.Endian = if (std.mem.eql(u8, tiff[0..4], "II*\x00"))
        .little
    else if (std.mem.eql(u8, tiff[0..4], "MM\x00*"))
        .big
    else
        return .normal;
    const ifd: usize = std.mem.readInt(u32, tiff[4..8], endian);
    if (ifd < 8 or ifd > tiff.len or tiff.len - ifd < 2) return .normal;
    const entries: usize = std.mem.readInt(u16, tiff[ifd..][0..2], endian);
    if (entries > (tiff.len - ifd - 2) / 12) return .normal;
    for (0..entries) |index| {
        const entry = tiff[ifd + 2 + index * 12 ..][0..12];
        if (std.mem.readInt(u16, entry[0..2], endian) != 0x0112) continue;
        // SHORT (type 3), one value, left-justified in the value field.
        if (std.mem.readInt(u16, entry[2..4], endian) != 3 or std.mem.readInt(u32, entry[4..8], endian) != 1) return .normal;
        return std.enums.fromInt(Orientation, std.mem.readInt(u16, entry[8..10], endian)) orelse .normal;
    }
    return .normal;
}

const sample = struct {
    const width_entry_tag = 0x0100;

    /// TIFF header and an IFD0 holding ImageWidth before Orientation, so the
    /// reader has to pass over an entry that is not the one it wants.
    fn tiff(endian: std.builtin.Endian, value: u16) [38]u8 {
        var out: [38]u8 = @splat(0);
        @memcpy(out[0..4], if (endian == .little) "II*\x00" else "MM\x00*");
        std.mem.writeInt(u32, out[4..8], 8, endian);
        std.mem.writeInt(u16, out[8..10], 2, endian);
        std.mem.writeInt(u16, out[10..12], width_entry_tag, endian);
        std.mem.writeInt(u16, out[12..14], 4, endian);
        std.mem.writeInt(u32, out[14..18], 1, endian);
        std.mem.writeInt(u32, out[18..22], 3, endian);
        std.mem.writeInt(u16, out[22..24], 0x0112, endian);
        std.mem.writeInt(u16, out[24..26], 3, endian);
        std.mem.writeInt(u32, out[26..30], 1, endian);
        std.mem.writeInt(u16, out[30..32], value, endian);
        return out;
    }

    /// JFIF APP0, the given APP1 payloads, a 3x2 baseline frame and one scan,
    /// then `after_scan` APP1 payloads before EOI.
    fn jpeg(buffer: []u8, app1: []const []const u8, after_scan: []const []const u8) ![]const u8 {
        var out: std.Io.Writer = .fixed(buffer);
        try out.writeAll("\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x02\x00\x00\x01\x00\x01\x00\x00");
        for (app1) |payload| try segment(&out, payload);
        try out.writeAll("\xff\xc0\x00\x0b\x08\x00\x02\x00\x03\x01\x01\x11\x00");
        try out.writeAll("\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x01");
        for (after_scan) |payload| try segment(&out, payload);
        try out.writeAll("\xff\xd9");
        return out.buffered();
    }

    fn segment(out: *std.Io.Writer, payload: []const u8) !void {
        try out.writeAll("\xff\xe1");
        try out.writeInt(u16, @intCast(payload.len + 2), .big);
        try out.writeAll(payload);
    }

    const Chunk = struct { kind: *const [4]u8, data: []const u8 };

    /// A 3x2 RGBA PNG with `before` chunks ahead of IDAT and `after` chunks
    /// behind it. IDAT is not a real zlib stream: inspect never inflates.
    fn png(buffer: []u8, before: []const Chunk, after: []const Chunk) ![]const u8 {
        var out: std.Io.Writer = .fixed(buffer);
        try out.writeAll("\x89PNG\r\n\x1a\n");
        try pngChunk(&out, .{ .kind = "IHDR", .data = "\x00\x00\x00\x03\x00\x00\x00\x02\x08\x06\x00\x00\x00" });
        for (before) |chunk| try pngChunk(&out, chunk);
        try pngChunk(&out, .{ .kind = "IDAT", .data = "\x78\x01\x01\x00\x00\xff\xff" });
        for (after) |chunk| try pngChunk(&out, chunk);
        try pngChunk(&out, .{ .kind = "IEND", .data = "" });
        return out.buffered();
    }

    fn pngChunk(out: *std.Io.Writer, chunk: Chunk) !void {
        try out.writeInt(u32, @intCast(chunk.data.len), .big);
        try out.writeAll(chunk.kind);
        try out.writeAll(chunk.data);
        var crc = std.hash.Crc32.init();
        crc.update(chunk.kind);
        crc.update(chunk.data);
        try out.writeInt(u32, crc.final(), .big);
    }

    /// A RIFF WebP holding `chunks` in order, each padded to an even length.
    fn webp(buffer: []u8, chunks: []const Chunk) ![]const u8 {
        var out: std.Io.Writer = .fixed(buffer);
        try out.writeAll("RIFF\x00\x00\x00\x00WEBP");
        for (chunks) |chunk| {
            try out.writeAll(chunk.kind);
            try out.writeInt(u32, @intCast(chunk.data.len), .little);
            try out.writeAll(chunk.data);
            if (chunk.data.len & 1 != 0) try out.writeByte(0);
        }
        const bytes = out.buffered();
        std.mem.writeInt(u32, bytes[4..8], @intCast(bytes.len - 8), .little);
        return bytes;
    }

    /// Extended format: EXIF flag set, 3x2 canvas matching the VP8L image.
    const vp8x: Chunk = .{ .kind = "VP8X", .data = "\x08\x00\x00\x00\x02\x00\x00\x01\x00\x00" };
    const vp8l: Chunk = .{ .kind = "VP8L", .data = "\x2f\x02\x40\x00\x00" };

    /// Asserts the container still parses as a 3x2 image ending at its last
    /// byte, then returns the orientation it reports.
    fn orientationOf(bytes: []const u8) !Orientation {
        const info = try inspect(bytes);
        try std.testing.expectEqual(@as(u32, 3), info.width);
        try std.testing.expectEqual(@as(u32, 2), info.height);
        try std.testing.expectEqual(bytes.len, info.container_end);
        return info.orientation;
    }
};

test "Exif orientation is read from JPEG, PNG and WebP in both byte orders" {
    for ([_]std.builtin.Endian{ .little, .big }) |endian| {
        for (1..9) |raw| {
            const value: u16 = @intCast(raw);
            const expected: Orientation = @enumFromInt(value);
            const tiff = sample.tiff(endian, value);
            var buffers: [4][256]u8 = undefined;
            const jpeg = try sample.jpeg(&buffers[0], &.{exif_identifier ++ tiff}, &.{});
            try std.testing.expectEqual(expected, try sample.orientationOf(jpeg));
            const png = try sample.png(&buffers[1], &.{.{ .kind = "eXIf", .data = &tiff }}, &.{});
            try std.testing.expectEqual(expected, try sample.orientationOf(png));
            const webp = try sample.webp(&buffers[2], &.{ sample.vp8x, sample.vp8l, .{ .kind = "EXIF", .data = &tiff } });
            try std.testing.expectEqual(expected, try sample.orientationOf(webp));
            // RFC 9649 does not say whether the APP1 identifier precedes the
            // payload, so a prefixed WebP EXIF chunk reads the same.
            const prefixed = try sample.webp(&buffers[3], &.{ sample.vp8x, sample.vp8l, .{ .kind = "EXIF", .data = exif_identifier ++ tiff } });
            try std.testing.expectEqual(expected, try sample.orientationOf(prefixed));
            // Every truncation is still rejected with Exif present.
            for ([_][]const u8{ jpeg, png, webp, prefixed }) |bytes| {
                for (0..bytes.len) |len| {
                    if (inspect(bytes[0..len])) |_| return error.TruncatedContainerAccepted else |_| {}
                }
            }
        }
    }
}

test "damaged Exif reads as normal orientation and leaves the container valid" {
    const good = sample.tiff(.big, 6);
    var storage: [8][38]u8 = @splat(good);
    storage[0][0] = 'I'; // byte-order mark is neither II nor MM
    std.mem.writeInt(u32, storage[1][4..8], 4, .big); // IFD0 inside the header
    std.mem.writeInt(u32, storage[2][4..8], 200, .big); // IFD0 past the payload
    std.mem.writeInt(u16, storage[3][8..10], 3, .big); // more entries than fit
    std.mem.writeInt(u16, storage[4][24..26], 4, .big); // LONG instead of SHORT
    std.mem.writeInt(u32, storage[5][26..30], 2, .big); // two values
    std.mem.writeInt(u16, storage[6][30..32], 0, .big); // below the range
    std.mem.writeInt(u16, storage[7][30..32], 9, .big); // above the range
    var damaged: [9][]const u8 = undefined;
    for (&storage, damaged[0..8]) |*bytes, *slice| slice.* = bytes;
    damaged[8] = good[0..7]; // header cut short
    for (damaged) |tiff| {
        var app1: [exif_identifier.len + good.len]u8 = undefined;
        @memcpy(app1[0..exif_identifier.len], exif_identifier);
        @memcpy(app1[exif_identifier.len..][0..tiff.len], tiff);
        var buffers: [3][256]u8 = undefined;
        const jpeg = try sample.jpeg(&buffers[0], &.{app1[0 .. exif_identifier.len + tiff.len]}, &.{});
        try std.testing.expectEqual(Orientation.normal, try sample.orientationOf(jpeg));
        const png = try sample.png(&buffers[1], &.{.{ .kind = "eXIf", .data = tiff }}, &.{});
        try std.testing.expectEqual(Orientation.normal, try sample.orientationOf(png));
        const webp = try sample.webp(&buffers[2], &.{ sample.vp8x, sample.vp8l, .{ .kind = "EXIF", .data = tiff } });
        try std.testing.expectEqual(Orientation.normal, try sample.orientationOf(webp));
    }
}

test "JPEG reads the first Exif APP1 of the header only" {
    const rotate_180 = exif_identifier ++ sample.tiff(.little, 3);
    const rotate_90 = exif_identifier ++ sample.tiff(.little, 6);
    const xmp = "http://ns.adobe.com/xap/1.0/\x00<x:xmpmeta tiff:Orientation=\"8\"/>";
    const cases = [_]struct { app1: []const []const u8, after_scan: []const []const u8, expected: Orientation }{
        // APP1 that is not Exif is skipped; the Exif one behind it counts.
        .{ .app1 = &.{ xmp, rotate_90 }, .after_scan = &.{}, .expected = .rotate_90 },
        // The first Exif APP1 wins over a later one.
        .{ .app1 = &.{ rotate_180, rotate_90 }, .after_scan = &.{}, .expected = .rotate_180 },
        // A damaged first Exif APP1 is not replaced by a later one.
        .{ .app1 = &.{ exif_identifier ++ "MM", rotate_90 }, .after_scan = &.{}, .expected = .normal },
        // Exif after the first scan is not header metadata.
        .{ .app1 = &.{}, .after_scan = &.{rotate_90}, .expected = .normal },
        .{ .app1 = &.{}, .after_scan = &.{}, .expected = .normal },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        const jpeg = try sample.jpeg(&buffer, case.app1, case.after_scan);
        try std.testing.expectEqual(case.expected, try sample.orientationOf(jpeg));
    }
}

test "PNG trusts a single eXIf before IDAT only" {
    const rotate_90 = sample.tiff(.big, 6);
    const rotate_180 = sample.tiff(.big, 3);
    const exif: sample.Chunk = .{ .kind = "eXIf", .data = &rotate_90 };
    const other: sample.Chunk = .{ .kind = "eXIf", .data = &rotate_180 };
    const cases = [_]struct { before: []const sample.Chunk, after: []const sample.Chunk, expected: Orientation }{
        .{ .before = &.{exif}, .after = &.{}, .expected = .rotate_90 },
        // PNG-3: eXIf belongs before IDAT.
        .{ .before = &.{}, .after = &.{exif}, .expected = .normal },
        // PNG-3: only one eXIf is allowed.
        .{ .before = &.{ exif, other }, .after = &.{}, .expected = .normal },
        .{ .before = &.{exif}, .after = &.{other}, .expected = .normal },
        // PNG-3: the payload starts at the TIFF header, without the APP1 identifier.
        .{ .before = &.{.{ .kind = "eXIf", .data = exif_identifier ++ rotate_90 }}, .after = &.{}, .expected = .normal },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        const png = try sample.png(&buffer, case.before, case.after);
        try std.testing.expectEqual(case.expected, try sample.orientationOf(png));
    }
}

test "WebP reads the first EXIF chunk of the extended format wherever it sits" {
    const rotate_90 = sample.tiff(.little, 6);
    const rotate_180 = sample.tiff(.little, 3);
    const exif: sample.Chunk = .{ .kind = "EXIF", .data = &rotate_90 };
    const other: sample.Chunk = .{ .kind = "EXIF", .data = &rotate_180 };
    const cases = [_]struct { chunks: []const sample.Chunk, expected: Orientation }{
        .{ .chunks = &.{ sample.vp8x, exif, sample.vp8l }, .expected = .rotate_90 },
        .{ .chunks = &.{ sample.vp8x, sample.vp8l, exif, other }, .expected = .rotate_90 },
        // The simple format carries no metadata chunks.
        .{ .chunks = &.{ sample.vp8l, exif }, .expected = .normal },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        const webp = try sample.webp(&buffer, case.chunks);
        try std.testing.expectEqual(case.expected, try sample.orientationOf(webp));
    }
}

test "inspect takes only the bytes, so it cannot allocate" {
    // Zig has no implicit allocation: without an allocator parameter, and with
    // no allocator or heap reference in this file (the architecture guard
    // checks the source), inspect can only read the slice it is given.
    const params = @typeInfo(@TypeOf(inspect)).@"fn".params;
    try std.testing.expectEqual(1, params.len);
    try std.testing.expectEqual([]const u8, params[0].type.?);
}
