//! Delimited text (.csv, .tsv): the file's encoding, and its records.
//!
//! The encoding is decided from the whole file before anything is read from
//! it, the same way on every page: a byte order mark (UTF-8 or UTF-16),
//! otherwise UTF-8 if every byte is valid UTF-8, otherwise GB18030, which is
//! what Excel on Chinese Windows saves as "CSV". GB18030 is decoded by the
//! system's converter (code page 54936 on Windows, CoreFoundation on macOS).
//! A file that is none of these is not read.
//!
//! Records follow RFC 4180 as Excel reads it: a field in double quotes may
//! hold the delimiter, line breaks and `""` for a quote; a quote inside an
//! unquoted field is text; text after a closing quote is kept; CRLF, LF and
//! CR all end a record; a line break after the last record adds none.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Cancel = std.atomic.Value(bool);

pub const Encoding = enum {
    utf8,
    utf8_bom,
    utf16le,
    utf16be,
    gb18030,

    /// How a page names it: Python codec names, so a script opens the file
    /// the same way.
    pub fn label(e: Encoding) []const u8 {
        return switch (e) {
            .utf8 => "utf-8",
            .utf8_bom => "utf-8-sig",
            .utf16le, .utf16be => "utf-16",
            .gb18030 => "gb18030",
        };
    }

    fn bom(e: Encoding) usize {
        return switch (e) {
            .utf8_bom => 3,
            .utf16le, .utf16be => 2,
            .utf8, .gb18030 => 0,
        };
    }
};

/// The bytes one record may hold, and the fields, as Excel's columns.
pub const max_record_bytes = 16 * 1024 * 1024;
pub const max_fields = 16384;

const chunk_bytes = 16 * 1024;

/// The file's encoding, checked over all of it.
pub fn detect(a: Allocator, reader: *std.Io.File.Reader, cancel: *const Cancel) !Encoding {
    var head: [3]u8 = undefined;
    try reader.seekTo(0);
    const n = try reader.interface.readSliceShort(&head);
    const marked: ?Encoding = if (n >= 3 and std.mem.eql(u8, head[0..3], "\xEF\xBB\xBF"))
        .utf8_bom
    else if (n >= 2 and std.mem.eql(u8, head[0..2], "\xFF\xFE"))
        .utf16le
    else if (n >= 2 and std.mem.eql(u8, head[0..2], "\xFE\xFF"))
        .utf16be
    else
        null;
    var ignore: Discard = .{};
    if (marked) |encoding| {
        try decode(a, reader, cancel, encoding, &ignore);
        return encoding;
    }
    decode(a, reader, cancel, .utf8, &ignore) catch |err| switch (err) {
        error.InvalidDocument => {
            try decode(a, reader, cancel, .gb18030, &ignore);
            return .gb18030;
        },
        else => return err,
    };
    return .utf8;
}

/// Calls `sink.record(number, fields)` for every record, numbered from 1.
/// An error from the sink ends the reading and is returned.
pub fn records(a: Allocator, reader: *std.Io.File.Reader, cancel: *const Cancel, encoding: Encoding, delimiter: u8, sink: anytype) !void {
    var parser: Parser(@TypeOf(sink)) = .{ .a = a, .delimiter = delimiter, .sink = sink };
    try decode(a, reader, cancel, encoding, &parser);
    try parser.finish();
}

const Discard = struct {
    pub fn feed(_: *Discard, _: []const u8) !void {}
};

/// Streams the file from its start, after any byte order mark, as UTF-8.
fn decode(a: Allocator, reader: *std.Io.File.Reader, cancel: *const Cancel, encoding: Encoding, sink: anytype) !void {
    try reader.seekTo(encoding.bom());
    const input = try a.alloc(u8, chunk_bytes + 4);
    defer a.free(input);
    // UTF-8 from UTF-16 or GB18030 is at most one and a half times as long.
    const output = try a.alloc(u8, 2 * input.len);
    defer a.free(output);
    var carried: usize = 0;
    while (true) {
        if (cancel.load(.acquire)) return error.Cancelled;
        const n = try reader.interface.readSliceShort(input[carried..][0..chunk_bytes]);
        const filled = carried + n;
        const end = n == 0;
        const whole = complete(encoding, input[0..filled]);
        // The file must not end inside a character.
        if (end and whole != filled) return error.InvalidDocument;
        const text = try convert(encoding, input[0..whole], output);
        try sink.feed(text);
        std.mem.copyForwards(u8, input, input[whole..filled]);
        carried = filled - whole;
        if (end) return;
        // A complete character is never longer than what is carried.
        if (carried > 3) return error.InvalidDocument;
    }
}

/// The length of the longest prefix of `bytes` that ends between characters.
fn complete(encoding: Encoding, bytes: []const u8) usize {
    switch (encoding) {
        .utf8, .utf8_bom => {
            var back: usize = 1;
            while (back <= @min(3, bytes.len)) : (back += 1) {
                const b = bytes[bytes.len - back];
                if (b & 0xC0 == 0x80) continue;
                const length: usize = if (b < 0x80) 1 else if (b & 0xE0 == 0xC0) 2 else if (b & 0xF0 == 0xE0) 3 else if (b & 0xF8 == 0xF0) 4 else 1;
                return if (length > back) bytes.len - back else bytes.len;
            }
            return bytes.len;
        },
        .utf16le, .utf16be => {
            var len = bytes.len & ~@as(usize, 1);
            if (len >= 2) {
                const unit = unitAt(encoding, bytes[len - 2 ..][0..2]);
                if (unit >= 0xD800 and unit <= 0xDBFF) len -= 2;
            }
            return len;
        },
        .gb18030 => {
            var i: usize = 0;
            while (i < bytes.len) {
                const length: usize = if (bytes[i] < 0x80) 1 else if (i + 1 < bytes.len and bytes[i + 1] >= 0x30 and bytes[i + 1] <= 0x39) 4 else 2;
                if (i + length > bytes.len) return i;
                i += length;
            }
            return i;
        },
    }
}

fn unitAt(encoding: Encoding, pair: *const [2]u8) u16 {
    return std.mem.readInt(u16, pair, if (encoding == .utf16le) .little else .big);
}

/// Whole characters of `bytes` as UTF-8 in `output`, which holds at least
/// twice as many bytes.
fn convert(encoding: Encoding, bytes: []const u8, output: []u8) ![]const u8 {
    switch (encoding) {
        .utf8, .utf8_bom => {
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidDocument;
            return bytes;
        },
        .utf16le, .utf16be => {
            var written: usize = 0;
            var i: usize = 0;
            while (i < bytes.len) : (i += 2) {
                const unit = unitAt(encoding, bytes[i..][0..2]);
                const code: u21 = switch (unit) {
                    0xD800...0xDBFF => blk: {
                        if (i + 4 > bytes.len) return error.InvalidDocument;
                        const low = unitAt(encoding, bytes[i + 2 ..][0..2]);
                        if (low < 0xDC00 or low > 0xDFFF) return error.InvalidDocument;
                        i += 2;
                        break :blk 0x10000 + (@as(u21, unit - 0xD800) << 10) + (low - 0xDC00);
                    },
                    0xDC00...0xDFFF => return error.InvalidDocument,
                    else => unit,
                };
                written += std.unicode.utf8Encode(code, output[written..]) catch return error.InvalidDocument;
            }
            return output[0..written];
        },
        .gb18030 => return gb18030(bytes, output),
    }
}

const kernel32 = struct {
    extern "kernel32" fn MultiByteToWideChar(u32, u32, [*]const u8, i32, ?[*]u16, i32) callconv(.winapi) i32;
};

const core_foundation = struct {
    const String = *opaque {};
    const Range = extern struct { location: isize, length: isize };
    const gb18030_2000: u32 = 0x0632;
    const utf8: u32 = 0x08000100;
    extern "CoreFoundation" fn CFStringCreateWithBytes(?*const anyopaque, [*]const u8, isize, u32, u8) ?String;
    extern "CoreFoundation" fn CFStringGetLength(String) isize;
    extern "CoreFoundation" fn CFStringGetBytes(String, Range, u32, u8, u8, ?[*]u8, isize, *isize) isize;
    extern "CoreFoundation" fn CFRelease(*anyopaque) void;
};

/// Whole GB18030 characters as UTF-8, by the system's converter. Bytes that
/// are not GB18030 fail the whole file.
fn gb18030(bytes: []const u8, output: []u8) ![]const u8 {
    if (bytes.len == 0) return output[0..0];
    switch (builtin.os.tag) {
        .windows => {
            // UTF-16 never takes more units than GB18030 takes bytes, and its
            // UTF-8 fits `output`, twice the bytes.
            var wide: [chunk_bytes + 4]u16 = undefined;
            const code_page = 54936;
            const invalid_characters_fail = 0x8;
            const units = kernel32.MultiByteToWideChar(code_page, invalid_characters_fail, bytes.ptr, @intCast(bytes.len), &wide, wide.len);
            if (units <= 0) return error.InvalidDocument;
            const written = std.unicode.utf16LeToUtf8(output, wide[0..@intCast(units)]) catch return error.InvalidDocument;
            return output[0..written];
        },
        .macos => {
            const cf = core_foundation;
            const string = cf.CFStringCreateWithBytes(null, bytes.ptr, @intCast(bytes.len), cf.gb18030_2000, 0) orelse return error.InvalidDocument;
            defer cf.CFRelease(string);
            const length = cf.CFStringGetLength(string);
            var used: isize = 0;
            const converted = cf.CFStringGetBytes(string, .{ .location = 0, .length = length }, cf.utf8, 0, 0, output.ptr, @intCast(output.len), &used);
            if (converted != length) return error.InvalidDocument;
            return output[0..@intCast(used)];
        },
        else => return error.InvalidDocument,
    }
}

fn Parser(comptime Sink: type) type {
    return struct {
        a: Allocator,
        delimiter: u8,
        sink: Sink,
        state: enum { field, unquoted, quoted, closing, after_cr } = .field,
        /// Whether anything of the current record has been read.
        open: bool = false,
        text: std.ArrayList(u8) = .empty,
        ends: std.ArrayList(u32) = .empty,
        fields: std.ArrayList([]const u8) = .empty,
        number: u32 = 0,

        const Self = @This();

        pub fn feed(p: *Self, chunk: []const u8) !void {
            for (chunk) |c| try p.byte(c);
        }

        fn byte(p: *Self, c: u8) !void {
            if (p.state == .after_cr) {
                p.state = .field;
                if (c == '\n') return;
            }
            p.open = true;
            switch (p.state) {
                .field => if (c == '"') {
                    p.state = .quoted;
                } else try p.plain(c),
                .unquoted => try p.plain(c),
                .quoted => if (c == '"') {
                    p.state = .closing;
                } else try p.append(c),
                .closing => if (c == '"') {
                    try p.append('"');
                    p.state = .quoted;
                } else try p.plain(c),
                .after_cr => unreachable,
            }
        }

        /// A byte outside quotes.
        fn plain(p: *Self, c: u8) !void {
            if (c == p.delimiter) {
                try p.endField();
                p.state = .field;
            } else if (c == '\r' or c == '\n') {
                try p.endRecord();
                p.state = if (c == '\r') .after_cr else .field;
            } else {
                try p.append(c);
                p.state = .unquoted;
            }
        }

        fn append(p: *Self, c: u8) !void {
            if (p.text.items.len == max_record_bytes) return error.SizeLimit;
            try p.text.append(p.a, c);
        }

        fn endField(p: *Self) !void {
            if (p.ends.items.len == max_fields) return error.SizeLimit;
            try p.ends.append(p.a, @intCast(p.text.items.len));
        }

        fn endRecord(p: *Self) !void {
            try p.endField();
            p.fields.clearRetainingCapacity();
            var start: usize = 0;
            for (p.ends.items) |end| {
                try p.fields.append(p.a, p.text.items[start..end]);
                start = end;
            }
            p.number = std.math.add(u32, p.number, 1) catch return error.SizeLimit;
            try p.sink.record(p.number, p.fields.items);
            p.text.clearRetainingCapacity();
            p.ends.clearRetainingCapacity();
            p.open = false;
        }

        pub fn finish(p: *Self) !void {
            if (p.open) try p.endRecord();
        }
    };
}

test "records split on delimiters and line breaks outside quotes" {
    const Collect = struct {
        a: Allocator,
        rows: std.ArrayList([]const u8) = .empty,
        pub fn record(c: *@This(), number: u32, fields: []const []const u8) !void {
            var line: std.ArrayList(u8) = .empty;
            try line.print(c.a, "{d}:", .{number});
            for (fields, 0..) |f, i| {
                if (i != 0) try line.append(c.a, '|');
                try line.appendSlice(c.a, f);
            }
            try c.rows.append(c.a, line.items);
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { input: []const u8, delimiter: u8 = ',', rows: []const []const u8 }{
        .{ .input = "a,b\r\nc,d\r\n", .rows = &.{ "1:a|b", "2:c|d" } },
        .{ .input = "a,\"b,1\",\"say \"\"hi\"\"\"\n\"two\nlines\",x", .rows = &.{ "1:a|b,1|say \"hi\"", "2:two\nlines|x" } },
        .{ .input = "a\r\rb\n\nc", .rows = &.{ "1:a", "2:", "3:b", "4:", "5:c" } },
        .{ .input = "x\"y,\"q\"z,\"open", .rows = &.{"1:x\"y|qz|open"} },
        .{ .input = ",\n", .rows = &.{"1:|"} },
        .{ .input = "", .rows = &.{} },
        .{ .input = "a\tb,c\t\"d\te\"", .delimiter = '\t', .rows = &.{"1:a|b,c|d\te"} },
    }) |case| {
        var sink: Collect = .{ .a = a };
        var parser: Parser(*Collect) = .{ .a = a, .delimiter = case.delimiter, .sink = &sink };
        // Byte by byte, so no chunk boundary is special.
        for (case.input) |c| try parser.feed(&.{c});
        try parser.finish();
        try std.testing.expectEqual(case.rows.len, sink.rows.items.len);
        for (case.rows, sink.rows.items) |want, got| try std.testing.expectEqualStrings(want, got);
    }
}

test "complete prefixes never end inside a character" {
    try std.testing.expectEqual(@as(usize, 1), complete(.utf8, "a\xE5\xAD"));
    try std.testing.expectEqual(@as(usize, 4), complete(.utf8, "a\xE5\xAD\x97"));
    try std.testing.expectEqual(@as(usize, 2), complete(.utf16le, "a\x00\x3D\xD8"));
    try std.testing.expectEqual(@as(usize, 2), complete(.utf16le, "a\x00b"));
    try std.testing.expectEqual(@as(usize, 3), complete(.gb18030, "a\xD6\xD0\x81\x30\x81"));
    try std.testing.expectEqual(@as(usize, 7), complete(.gb18030, "a\xD6\xD0\x81\x30\x81\x30"));
    try std.testing.expectEqual(@as(usize, 1), complete(.gb18030, "a\xD6"));
}
