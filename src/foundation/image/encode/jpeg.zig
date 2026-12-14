//! Baseline sequential JFIF from opaque 8-bit RGBA: YCbCr 4:2:0, the example
//! quantization and Huffman tables of ITU-T T.81 Annex K, quantization scaled
//! by `quality` with the IJG formula. No Exif, ICC, XMP or restart markers.
//! Integer arithmetic only, so the same input gives the same bytes on every
//! platform. Edge handling, chroma averaging and the integer DCT follow IJG
//! libjpeg's default (islow) path.
const std = @import("std");
const pixels = @import("metawork_image_pixels");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// 1 to 100 as in IJG libjpeg. No default: the caller chooses.
    quality: u8,
};

pub const Error = error{ InvalidImage, InvalidQuality, NotOpaque, OutOfMemory, WriteFailed };

/// T.81 allows 65535 pixels per side, but IJG libjpeg and libjpeg-turbo, the
/// decoder behind most readers, reject anything over 65500 (JPEG_MAX_DIMENSION).
pub const max_side = 65500;

/// Every alpha must be 255: transparent pixels hide RGB the encoder would
/// expose. Input is checked before anything is allocated; the caller owns
/// the returned bytes.
pub fn encode(allocator: Allocator, image: pixels.Image, options: Options) Error![]u8 {
    try image.validate();
    const width = image.size.width;
    const height = image.size.height;
    const rgba = image.bytes;
    const quality = options.quality;
    if (width > max_side or height > max_side) return error.InvalidImage;
    if (quality < 1 or quality > 100) return error.InvalidQuality;
    var alpha: usize = 3;
    while (alpha < rgba.len) : (alpha += 4) if (rgba[alpha] != 255) return error.NotOpaque;

    const tables: Tables = .init(quality);
    var scratch: Scratch = .{ .backing = allocator };
    var output = try std.Io.Writer.Allocating.initCapacity(scratch.allocator(), 1024 + rgba.len / 8);
    defer output.deinit();
    try writeHeaders(&output.writer, &tables, @intCast(width), @intCast(height));
    var scan: Scan = .{ .image = .{ .rgba = rgba, .width = width, .height = height }, .tables = &tables, .out = &output.writer };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&scan.work));
    try scan.encode();
    try output.writer.writeAll(&.{ 0xff, 0xd9 });
    return output.toOwnedSlice();
}

// Writer.Allocating can grow several times, or fail with a partial scan.
// Wipe each discarded allocation, including those replaced on growth.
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

/// Natural (row-major) index of the k-th coefficient in zigzag order.
const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

/// T.81 Table K.1, luminance, natural order.
const luminance_quantization = [64]u8{
    16, 11, 10, 16, 24,  40,  51,  61,
    12, 12, 14, 19, 26,  58,  60,  55,
    14, 13, 16, 24, 40,  57,  69,  56,
    14, 17, 22, 29, 51,  87,  80,  62,
    18, 22, 37, 56, 68,  109, 103, 77,
    24, 35, 55, 64, 81,  104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101,
    72, 92, 95, 98, 112, 100, 103, 99,
};

/// T.81 Table K.2, chrominance, natural order.
const chrominance_quantization = [64]u8{
    17, 18, 24, 47, 99, 99, 99, 99,
    18, 21, 26, 66, 99, 99, 99, 99,
    24, 26, 56, 99, 99, 99, 99, 99,
    47, 66, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
};

/// Code-length counts for lengths 1 to 16, then symbols in code order.
const HuffmanSpec = struct { bits: [16]u8, values: []const u8 };

/// T.81 Table K.3.
const luminance_dc: HuffmanSpec = .{
    .bits = .{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 },
    .values = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 },
};
/// T.81 Table K.4.
const chrominance_dc: HuffmanSpec = .{
    .bits = .{ 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 },
    .values = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 },
};
/// T.81 Table K.5.
const luminance_ac: HuffmanSpec = .{
    .bits = .{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d },
    .values = &.{
        0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
        0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
        0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
        0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
        0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
        0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
        0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
        0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
        0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
        0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
        0xf9, 0xfa,
    },
};
/// T.81 Table K.6.
const chrominance_ac: HuffmanSpec = .{
    .bits = .{ 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77 },
    .values = &.{
        0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
        0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0,
        0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
        0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
        0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
        0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
        0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5,
        0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
        0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
        0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
        0xf9, 0xfa,
    },
};

/// Canonical codes (T.81 Annex C) indexed by symbol.
const Huffman = struct {
    codes: [256]u16 = @splat(0),
    lengths: [256]u5 = @splat(0),

    fn init(comptime spec: HuffmanSpec) Huffman {
        @setEvalBranchQuota(10_000);
        var table: Huffman = .{};
        var code: u16 = 0;
        var symbol: usize = 0;
        for (spec.bits, 1..) |count, length| {
            for (0..count) |_| {
                table.codes[spec.values[symbol]] = code;
                table.lengths[spec.values[symbol]] = @intCast(length);
                code += 1;
                symbol += 1;
            }
            code <<= 1;
        }
        return table;
    }
};

const huffman = struct {
    const dc = [2]Huffman{ .init(luminance_dc), .init(chrominance_dc) };
    const ac = [2]Huffman{ .init(luminance_ac), .init(chrominance_ac) };
};

const Tables = struct {
    /// Quantization values in natural order, luminance then chrominance.
    quantization: [2][64]u8,

    fn init(quality: u8) Tables {
        const factor: u32 = if (quality < 50) 5000 / @as(u32, quality) else 200 - @as(u32, quality) * 2;
        var tables: Tables = undefined;
        for ([_]*const [64]u8{ &luminance_quantization, &chrominance_quantization }, &tables.quantization) |base, *scaled| {
            for (base, scaled) |value, *out| out.* = @intCast(std.math.clamp((@as(u32, value) * factor + 50) / 100, 1, 255));
        }
        return tables;
    }
};

fn writeHeaders(out: *std.Io.Writer, tables: *const Tables, width: u16, height: u16) !void {
    // SOI, then JFIF 1.02 APP0: no units, 1:1 density, no thumbnail.
    try out.writeAll("\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x02\x00\x00\x01\x00\x01\x00\x00");
    for (tables.quantization, 0..) |table, id| {
        try out.writeAll(&.{ 0xff, 0xdb, 0x00, 0x43, @intCast(id) });
        for (zigzag) |natural| try out.writeByte(table[natural]);
    }
    // SOF0: 8-bit, three components: Y 2x2 on table 0, Cb and Cr 1x1 on table 1.
    try out.writeAll(&.{ 0xff, 0xc0, 0x00, 0x11, 0x08 });
    try out.writeInt(u16, height, .big);
    try out.writeInt(u16, width, .big);
    try out.writeAll(&.{ 0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01 });
    for ([_]struct { u8, HuffmanSpec }{ .{ 0x00, luminance_dc }, .{ 0x10, luminance_ac }, .{ 0x01, chrominance_dc }, .{ 0x11, chrominance_ac } }) |entry| {
        try out.writeAll(&.{ 0xff, 0xc4 });
        try out.writeInt(u16, @intCast(2 + 1 + 16 + entry[1].values.len), .big);
        try out.writeByte(entry[0]);
        try out.writeAll(&entry[1].bits);
        try out.writeAll(entry[1].values);
    }
    // SOS: all three components interleaved, full spectral range.
    try out.writeAll(&.{ 0xff, 0xda, 0x00, 0x0c, 0x03, 0x01, 0x00, 0x02, 0x11, 0x03, 0x11, 0x00, 0x3f, 0x00 });
}

const Source = struct {
    rgba: []const u8,
    width: u32,
    height: u32,

    /// Full-range JFIF YCbCr of the pixel at (x, y), with both coordinates
    /// clamped to the image, in IJG's 16-bit fixed point.
    fn ycc(self: Source, x: usize, y: usize) [3]i32 {
        const row: usize = @min(y, self.height - 1);
        const column: usize = @min(x, self.width - 1);
        const at = (row * self.width + column) * 4;
        const r: i32 = self.rgba[at];
        const g: i32 = self.rgba[at + 1];
        const b: i32 = self.rgba[at + 2];
        const half = 1 << 15;
        const offset = 128 << 16;
        return .{
            (19595 * r + 38470 * g + 7471 * b + half) >> 16,
            (-11059 * r - 21709 * g + 32768 * b + offset + half - 1) >> 16,
            (32768 * r - 27439 * g - 5329 * b + offset + half - 1) >> 16,
        };
    }
};

const Scan = struct {
    image: Source,
    tables: *const Tables,
    out: *std.Io.Writer,
    work: Work = .{},

    /// Everything derived from pixels lives here, so one wipe clears it.
    const Work = struct {
        samples: [64]i32 = @splat(0),
        blocks: [6][64]i32 = @splat(@splat(0)),
        last_dc: [3]i32 = @splat(0),
        bits: u64 = 0,
        bit_count: u6 = 0,
    };

    fn encode(self: *Scan) !void {
        const blocks_wide = (self.image.width + 7) / 8;
        const blocks_high = (self.image.height + 7) / 8;
        // Chroma rows that exist before IJG pads the bottom by repetition.
        const chroma_rows = (self.image.height + 1) / 2;
        const mcus_wide = (self.image.width + 15) / 16;
        const mcus_high = (self.image.height + 15) / 16;
        for (0..mcus_high) |my| {
            for (0..mcus_wide) |mx| {
                // Luminance: 2x2 blocks. Blocks past the image edge are
                // IJG's dummy blocks: no AC, the DC of the block before.
                for (0..4) |index| {
                    const bx = mx * 2 + index % 2;
                    const by = my * 2 + index / 2;
                    const block = &self.work.blocks[index];
                    if (by >= blocks_high) {
                        block.* = @splat(0);
                        block[0] = self.work.blocks[1][0];
                    } else if (bx >= blocks_wide) {
                        block.* = @splat(0);
                        block[0] = self.work.blocks[index - 1][0];
                    } else {
                        for (0..8) |row| {
                            for (0..8) |column| self.work.samples[row * 8 + column] = self.image.ycc(bx * 8 + column, by * 8 + row)[0];
                        }
                        self.transform(block, 0);
                    }
                }
                // Chrominance: each sample averages a 2x2 pixel square with
                // IJG's alternating 1, 2 rounding bias; rows past the image
                // repeat the last chroma row.
                for (1..3) |channel| {
                    for (0..8) |row| {
                        for (0..8) |column| {
                            const cx = mx * 8 + column;
                            const cy = @min(my * 8 + row, chroma_rows - 1);
                            var sum: i32 = @intCast(1 + column % 2);
                            for ([_][2]usize{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |d| sum += self.image.ycc(cx * 2 + d[0], cy * 2 + d[1])[channel];
                            self.work.samples[row * 8 + column] = sum >> 2;
                        }
                    }
                    self.transform(&self.work.blocks[3 + channel], 1);
                }
                for (&self.work.blocks, [_]usize{ 0, 0, 0, 0, 1, 2 }) |*block, component| {
                    try self.entropy(block, component, @min(component, 1));
                }
            }
        }
        // Pad the last byte with one-bits.
        try self.put(0x7f, 7);
    }

    /// Level shift, IJG islow forward DCT and quantization of `samples`.
    fn transform(self: *Scan, block: *[64]i32, table: usize) void {
        for (&self.work.samples) |*value| value.* -= 128;
        fdct(&self.work.samples);
        for (block, self.work.samples, self.tables.quantization[table]) |*coefficient, value, quant| {
            const divisor: i32 = @as(i32, quant) << 3;
            const magnitude = @divTrunc(@as(i32, @intCast(@abs(value))) + (divisor >> 1), divisor);
            coefficient.* = if (value < 0) -magnitude else magnitude;
        }
    }

    fn entropy(self: *Scan, block: *const [64]i32, component: usize, table: usize) !void {
        const difference = block[0] - self.work.last_dc[component];
        self.work.last_dc[component] = block[0];
        const dc_size = magnitudeBits(difference);
        try self.code(huffman.dc[table], dc_size);
        try self.amplitude(difference, dc_size);
        var run: u8 = 0;
        for (zigzag[1..]) |natural| {
            const value = block[natural];
            if (value == 0) {
                run += 1;
                continue;
            }
            while (run > 15) : (run -= 16) try self.code(huffman.ac[table], 0xf0);
            const size = magnitudeBits(value);
            try self.code(huffman.ac[table], (run << 4) | size);
            try self.amplitude(value, size);
            run = 0;
        }
        if (run > 0) try self.code(huffman.ac[table], 0x00);
    }

    fn code(self: *Scan, table: Huffman, symbol: u8) !void {
        try self.put(table.codes[symbol], table.lengths[symbol]);
    }

    /// Appends the low `size` bits of the value, ones' complement when negative.
    fn amplitude(self: *Scan, value: i32, size: u8) !void {
        if (size == 0) return;
        const bits: u32 = @bitCast(if (value < 0) value - 1 else value);
        try self.put(bits & ((@as(u32, 1) << @intCast(size)) - 1), @intCast(size));
    }

    /// Emits bits most significant first, stuffing a zero byte after 0xFF.
    fn put(self: *Scan, bits: u32, count: u6) !void {
        self.work.bits = (self.work.bits << count) | bits;
        self.work.bit_count += count;
        while (self.work.bit_count >= 8) {
            self.work.bit_count -= 8;
            const byte: u8 = @truncate(self.work.bits >> self.work.bit_count);
            try self.out.writeByte(byte);
            if (byte == 0xff) try self.out.writeByte(0x00);
        }
    }
};

/// Bits needed for the magnitude category of a coefficient or DC difference.
fn magnitudeBits(value: i32) u8 {
    return @intCast(32 - @clz(@abs(value)));
}

/// IJG jfdctint (islow): Loeffler-Ligtenberg-Moschytz with 13-bit constants,
/// rows then columns, leaving the output scaled up by 8.
fn fdct(data: *[64]i32) void {
    const const_bits = 13;
    const pass1_bits = 2;
    inline for (.{ .{ 1, 8, const_bits - pass1_bits, pass1_bits, 0 }, .{ 8, 1, const_bits + pass1_bits, 0, pass1_bits } }) |pass| {
        const step = pass[0];
        const stride = pass[1];
        const shift = pass[2];
        const even_shift_up = pass[3];
        const even_shift_down = pass[4];
        for (0..8) |line| {
            const d = data[line * stride ..];
            const tmp0 = d[0] + d[7 * step];
            const tmp7 = d[0] - d[7 * step];
            const tmp1 = d[step] + d[6 * step];
            const tmp6 = d[step] - d[6 * step];
            const tmp2 = d[2 * step] + d[5 * step];
            const tmp5 = d[2 * step] - d[5 * step];
            const tmp3 = d[3 * step] + d[4 * step];
            const tmp4 = d[3 * step] - d[4 * step];

            const tmp10 = tmp0 + tmp3;
            const tmp13 = tmp0 - tmp3;
            const tmp11 = tmp1 + tmp2;
            const tmp12 = tmp1 - tmp2;
            if (even_shift_up != 0) {
                d[0] = (tmp10 + tmp11) << even_shift_up;
                d[4 * step] = (tmp10 - tmp11) << even_shift_up;
            } else {
                d[0] = descale(tmp10 + tmp11, even_shift_down);
                d[4 * step] = descale(tmp10 - tmp11, even_shift_down);
            }
            const z1 = (tmp12 + tmp13) * 4433;
            d[2 * step] = descale(z1 + tmp13 * 6270, shift);
            d[6 * step] = descale(z1 + tmp12 * -15137, shift);

            const z5 = (tmp4 + tmp6 + tmp5 + tmp7) * 9633;
            const o1 = (tmp4 + tmp7) * -7373;
            const o2 = (tmp5 + tmp6) * -20995;
            const o3 = (tmp4 + tmp6) * -16069 + z5;
            const o4 = (tmp5 + tmp7) * -3196 + z5;
            d[7 * step] = descale(tmp4 * 2446 + o1 + o3, shift);
            d[5 * step] = descale(tmp5 * 16819 + o2 + o4, shift);
            d[3 * step] = descale(tmp6 * 25172 + o2 + o3, shift);
            d[step] = descale(tmp7 * 12299 + o1 + o4, shift);
        }
    }
}

fn descale(value: i32, comptime shift: comptime_int) i32 {
    return (value + (1 << (shift - 1))) >> shift;
}

const sample = struct {
    const Pattern = enum { gradient, noise, checker };

    /// Deterministic opaque test pixels; the same formulas made the
    /// libjpeg-turbo reference below.
    fn fill(rgba: []u8, width: u32, height: u32, pattern: Pattern) void {
        for (0..height) |y| for (0..width) |x| {
            const pixel = rgba[(y * width + x) * 4 ..][0..4];
            pixel.* = switch (pattern) {
                .gradient => .{
                    @intCast(x * 255 / @max(1, width - 1)),
                    @intCast(y * 255 / @max(1, height - 1)),
                    @intCast((x + y) * 127 / @max(1, width + height - 2)),
                    255,
                },
                .noise => blk: {
                    const hash = (@as(u64, y) * 65599 + x) *% 0x9e3779b97f4a7c15;
                    break :blk .{ @truncate(hash >> 56), @truncate(hash >> 48), @truncate(hash >> 40), 255 };
                },
                .checker => if ((x / 3 + y / 3) % 2 == 0) .{ 255, 255, 255, 255 } else .{ @truncate(x * 7), 0, @truncate(y * 11), 255 },
            };
        };
    }

    fn encodeAlloc(width: u32, height: u32, pattern: Pattern, quality: u8) ![]u8 {
        const rgba = try std.testing.allocator.alloc(u8, @as(usize, width) * height * 4);
        defer std.testing.allocator.free(rgba);
        fill(rgba, width, height, pattern);
        return encode(std.testing.allocator, try .init(rgba, .{ .width = width, .height = height }), .{ .quality = quality });
    }

    /// The entropy-coded segment: from the end of the SOS header to EOI.
    fn scan(bytes: []const u8) []const u8 {
        const sos = std.mem.indexOf(u8, bytes, "\xff\xda").?;
        const start = sos + 2 + std.mem.readInt(u16, bytes[sos + 2 ..][0..2], .big);
        return bytes[start .. bytes.len - 2];
    }
};

test "output is a baseline JFIF the container parser accepts end to end" {
    const bytes = try sample.encodeAlloc(17, 33, .gradient, 85);
    defer std.testing.allocator.free(bytes);
    const info = try @import("metawork_image_metadata").read(bytes);
    try std.testing.expectEqual(.jpeg, info.format);
    try std.testing.expectEqual(@as(u32, 17), info.size.width);
    try std.testing.expectEqual(@as(u32, 33), info.size.height);
    try std.testing.expectEqual(bytes.len, info.encoded_len);

    // Marker by marker: SOI, APP0, two DQT, SOF0, four DHT, SOS, scan, EOI.
    try std.testing.expectEqualSlices(u8, "\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x02\x00\x00\x01\x00\x01\x00\x00", bytes[0..20]);
    const tables: Tables = .init(85);
    var offset: usize = 20;
    for (0..2) |id| {
        try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xdb, 0x00, 0x43, @intCast(id) }, bytes[offset..][0..5]);
        for (zigzag, bytes[offset + 5 ..][0..64]) |natural, value| try std.testing.expectEqual(tables.quantization[id][natural], value);
        offset += 69;
    }
    try std.testing.expectEqualSlices(u8, "\xff\xc0\x00\x11\x08\x00\x21\x00\x11\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01", bytes[offset..][0..19]);
    offset += 19;
    for ([_]struct { u8, HuffmanSpec }{ .{ 0x00, luminance_dc }, .{ 0x10, luminance_ac }, .{ 0x01, chrominance_dc }, .{ 0x11, chrominance_ac } }) |entry| {
        const length = std.mem.readInt(u16, bytes[offset + 2 ..][0..2], .big);
        try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xc4 }, bytes[offset..][0..2]);
        try std.testing.expectEqual(entry[0], bytes[offset + 4]);
        try std.testing.expectEqualSlices(u8, &entry[1].bits, bytes[offset + 5 ..][0..16]);
        try std.testing.expectEqualSlices(u8, entry[1].values, bytes[offset + 21 .. offset + 2 + length]);
        offset += 2 + length;
    }
    try std.testing.expectEqualSlices(u8, "\xff\xda\x00\x0c\x03\x01\x00\x02\x11\x03\x11\x00\x3f\x00", bytes[offset..][0..14]);
    try std.testing.expectEqualSlices(u8, "\xff\xd9", bytes[bytes.len - 2 ..]);
    // Nothing else is written: no Exif, ICC, XMP or restart marker.
    const segment = sample.scan(bytes);
    for (segment, 0..) |byte, index| {
        if (byte == 0xff) try std.testing.expectEqual(@as(u8, 0x00), segment[index + 1]);
    }
}

test "quantization follows the IJG scaling of Annex K and stays baseline" {
    try std.testing.expectEqualSlices(u8, &luminance_quantization, &Tables.init(50).quantization[0]);
    try std.testing.expectEqualSlices(u8, &chrominance_quantization, &Tables.init(50).quantization[1]);
    for (Tables.init(100).quantization) |table| try std.testing.expect(std.mem.allEqual(u8, &table, 1));
    for (Tables.init(1).quantization) |table| try std.testing.expect(std.mem.allEqual(u8, &table, 255));
    // q=85: factor 30, so K.1's 16 becomes (16 * 30 + 50) / 100 = 5.
    try std.testing.expectEqual(@as(u8, 5), Tables.init(85).quantization[0][0]);
}

test "the Huffman tables are complete Annex K tables" {
    for ([_]HuffmanSpec{ luminance_dc, chrominance_dc }) |spec| {
        var count: usize = 0;
        for (spec.bits) |bits| count += bits;
        try std.testing.expectEqual(count, spec.values.len);
        for (spec.values, 0..) |value, index| try std.testing.expectEqual(index, value);
    }
    for ([_]HuffmanSpec{ luminance_ac, chrominance_ac }) |spec| {
        var count: usize = 0;
        for (spec.bits) |bits| count += bits;
        try std.testing.expectEqual(count, spec.values.len);
        // Every (run, size) symbol of baseline AC coding, EOB and ZRL, once.
        var seen: [256]bool = @splat(false);
        for (spec.values) |value| {
            try std.testing.expect(!seen[value]);
            seen[value] = true;
        }
        for (0..256) |symbol| {
            const size = symbol & 0x0f;
            try std.testing.expectEqual(symbol == 0x00 or symbol == 0xf0 or (size >= 1 and size <= 10), seen[symbol]);
        }
    }
}

test "the scan matches libjpeg-turbo for a size that needs dummy blocks" {
    // 17x17 needs a dummy luminance block on the right and a dummy block row
    // at the bottom. Reference: Pillow 12.2 with libjpeg-turbo 3.1.4, the
    // same gradient, quality 75, 4:2:0, standard tables, no optimization.
    // The whole file was also byte-identical apart from the JFIF version.
    const bytes = try sample.encodeAlloc(17, 17, .gradient, 75);
    defer std.testing.allocator.free(bytes);
    var reference: [82]u8 = undefined;
    _ = try std.fmt.hexToBytes(&reference, "f33d3f41e9f25755a7e83d3e4ae974fd07a7c95d569fa0f4f93f4af1278df334c833cdb5387fec1ff63f4a2bd3ff00b07fd8a2b2faef99f75fdb9e66569fdabaad3fb514579733f10c83a1af45145647dd1f");
    try std.testing.expectEqualSlices(u8, &reference, sample.scan(bytes));
}

test "output is pinned byte for byte across sizes, content and quality" {
    // Integer arithmetic only, so every platform must produce these bytes.
    // Each of the 54 outputs was also checked byte for byte against
    // libjpeg-turbo 3.1.4 (through Pillow 12.2) apart from the JFIF version.
    const sizes = [_][2]u32{ .{ 1, 1 }, .{ 7, 9 }, .{ 16, 16 }, .{ 17, 33 }, .{ max_side, 1 }, .{ 1, 300 } };
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    var stuffed: usize = 0;
    for (sizes) |size| for (std.enums.values(sample.Pattern)) |pattern| for ([_]u8{ 50, 85, 100 }) |quality| {
        const bytes = try sample.encodeAlloc(size[0], size[1], pattern, quality);
        defer std.testing.allocator.free(bytes);
        stuffed += std.mem.count(u8, sample.scan(bytes), "\xff\x00");
        digest.update(bytes);
    };
    // The set exercises byte stuffing, not only the happy path.
    try std.testing.expect(stuffed > 0);
    try std.testing.expectEqualStrings("6c7cb22f2253fee2d48998f675295e614993927fc6b025c7f13a26fe7bcb5c6b", &std.fmt.bytesToHex(digest.finalResult(), .lower));
}

test "invalid input is rejected before anything is allocated" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = counting.allocator();
    var rgba: [4 * 6]u8 = @splat(255);
    // Literals skip Image.init, so the encoder must check them itself.
    const q85: Options = .{ .quality = 85 };
    try std.testing.expectError(error.InvalidImage, encode(a, .{ .size = .{ .width = 0, .height = 6 }, .bytes = &rgba }, q85));
    try std.testing.expectError(error.InvalidImage, encode(a, .{ .size = .{ .width = 6, .height = 0 }, .bytes = &rgba }, q85));
    var wide: [4 * (max_side + 1)]u8 = @splat(255);
    try std.testing.expectError(error.InvalidImage, encode(a, try .init(&wide, .{ .width = max_side + 1, .height = 1 }), q85));
    try std.testing.expectError(error.InvalidImage, encode(a, try .init(&wide, .{ .width = 1, .height = max_side + 1 }), q85));
    try std.testing.expectError(error.InvalidImage, encode(a, .{ .size = .{ .width = 3, .height = 2 }, .bytes = rgba[0..20] }, q85));
    try std.testing.expectError(error.InvalidQuality, encode(a, try .init(&rgba, .{ .width = 3, .height = 2 }), .{ .quality = 0 }));
    try std.testing.expectError(error.InvalidQuality, encode(a, try .init(&rgba, .{ .width = 3, .height = 2 }), .{ .quality = 101 }));
    rgba[23] = 254;
    try std.testing.expectError(error.NotOpaque, encode(a, try .init(&rgba, .{ .width = 3, .height = 2 }), q85));
    try std.testing.expectEqual(@as(usize, 0), counting.allocations);
}

test "discarded output is wiped on growth and on failure" {
    const width = 64;
    const height = 64;
    var rgba: [width * height * 4]u8 = undefined;
    sample.fill(&rgba, width, height, .noise);

    // The first buffer holds the headers but not the scan, so growth fails.
    var limited: [1024 + rgba.len / 8]u8 = @splat(0xab);
    var failing = std.heap.FixedBufferAllocator.init(&limited);
    try std.testing.expectError(error.WriteFailed, encode(failing.allocator(), try .init(&rgba, .{ .width = width, .height = height }), .{ .quality = 100 }));
    try std.testing.expect(std.mem.allEqual(u8, &limited, 0));

    // With room to grow, every copy left behind is zero; only the returned
    // bytes remain.
    var roomy: [256 * 1024]u8 = @splat(0xab);
    var growing = std.heap.FixedBufferAllocator.init(&roomy);
    const bytes = try encode(growing.allocator(), try .init(&rgba, .{ .width = width, .height = height }), .{ .quality = 100 });
    try std.testing.expect(bytes.len > 1024 + rgba.len / 8);
    const start = @intFromPtr(bytes.ptr) - @intFromPtr(&roomy);
    for (roomy, 0..) |byte, index| {
        if (index >= start and index < start + bytes.len) continue;
        try std.testing.expect(byte == 0 or byte == 0xab);
    }
}
