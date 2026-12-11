//! Pages are measured in bytes of the final tool result. A cursor names the
//! next unit to emit and is bound to the file, its path and every argument
//! that selects content, so it cannot be replayed against other arguments.
const std = @import("std");
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;

/// The whole tool result, including its envelope.
pub const max_response_bytes = 32768;

/// Where the next page starts. `part` is a sheet or slide index, `unit` a row
/// number or paragraph ordinal, `piece` a column or cell index inside that
/// unit and `offset` a byte offset into that piece's text.
pub const Position = struct { part: u32 = 0, unit: u32 = 0, piece: u32 = 0, offset: u32 = 0 };

/// The arguments that select content. A cursor issued for one scope is not
/// valid for another.
pub const Scope = struct {
    sheet: ?[]const u8 = null,
    range: ?[]const u8 = null,
    find: ?[]const u8 = null,
    limit: ?u16 = null,

    fn digest(s: Scope) [8]u8 {
        var h = Sha256.init(.{});
        inline for (.{ s.sheet, s.range, s.find }) |field| {
            if (field) |value| {
                var len: [5]u8 = undefined;
                len[0] = 1;
                std.mem.writeInt(u32, len[1..5], @intCast(value.len), .little);
                h.update(&len);
                h.update(value);
            } else h.update(&.{0});
        }
        var limit: [3]u8 = .{ @intFromBool(s.limit != null), 0, 0 };
        std.mem.writeInt(u16, limit[1..3], s.limit orelse 0, .little);
        h.update(&limit);
        return h.finalResult()[0..8].*;
    }
};

pub const cursor_len = 2 * cursor_bytes;
const cursor_bytes = 57;
const cursor_version: u8 = 2;

pub const Cursor = struct {
    key: [32]u8,
    identity: [16]u8,
    scope: [8]u8,

    pub fn init(key: [32]u8, path: []const u8, stat: std.Io.File.Stat, scope: Scope) Cursor {
        var digest = Sha256.init(.{});
        // Timestamp uses i96, whose in-memory representation has padding.
        inline for (.{ stat.inode, stat.size, stat.mtime.nanoseconds, stat.ctime.nanoseconds }) |v| {
            var encoded: [16]u8 = undefined;
            std.mem.writeInt(i128, &encoded, v, .little);
            digest.update(&encoded);
        }
        var scoped: [32]u8 = undefined;
        Hmac.create(&scoped, path, &key);
        return .{ .key = scoped, .identity = digest.finalResult()[0..16].*, .scope = scope.digest() };
    }

    pub fn encode(c: Cursor, pos: Position) [cursor_len]u8 {
        var bytes: [cursor_bytes]u8 = undefined;
        bytes[0] = cursor_version;
        inline for (.{ pos.part, pos.unit, pos.piece, pos.offset }, 0..) |v, i|
            std.mem.writeInt(u32, bytes[1 + 4 * i ..][0..4], v, .little);
        bytes[17..33].* = c.identity;
        bytes[33..41].* = c.scope;
        var tag: [32]u8 = undefined;
        Hmac.create(&tag, bytes[0..41], &c.key);
        bytes[41..57].* = tag[0..16].*;
        return std.fmt.bytesToHex(bytes, .lower);
    }

    pub fn decode(c: Cursor, raw: []const u8) error{ InvalidCursor, SourceChanged }!Position {
        if (raw.len != cursor_len) return error.InvalidCursor;
        var bytes: [cursor_bytes]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, raw) catch return error.InvalidCursor;
        var tag: [32]u8 = undefined;
        Hmac.create(&tag, bytes[0..41], &c.key);
        if (!std.crypto.timing_safe.eql([16]u8, bytes[41..57].*, tag[0..16].*)) return error.InvalidCursor;
        if (bytes[0] != cursor_version or !std.mem.eql(u8, bytes[33..41], &c.scope)) return error.InvalidCursor;
        if (!std.mem.eql(u8, bytes[17..33], &c.identity)) return error.SourceChanged;
        return .{
            .part = std.mem.readInt(u32, bytes[1..5], .little),
            .unit = std.mem.readInt(u32, bytes[5..9], .little),
            .piece = std.mem.readInt(u32, bytes[9..13], .little),
            .offset = std.mem.readInt(u32, bytes[13..17], .little),
        };
    }
};

/// The entries of the result's main array. `budget` excludes the envelope,
/// which the reader reserves before any entry is added.
pub const Page = struct {
    a: Allocator,
    start: Position,
    limit: ?u16,
    budget: usize,
    used: usize = 0,
    units: u32 = 0,
    entries: std.ArrayList([]const u8) = .empty,
    next: ?Position = null,

    /// Bytes available to one more entry, after its separating comma.
    pub fn room(p: *const Page) usize {
        const separator: usize = @intFromBool(p.entries.items.len != 0);
        return p.budget -| (p.used + separator);
    }

    pub fn unitAllowed(p: *const Page) bool {
        return if (p.limit) |limit| p.units < limit else true;
    }

    pub fn push(p: *Page, entry: []const u8) !void {
        std.debug.assert(entry.len <= p.room());
        p.used += entry.len + @intFromBool(p.entries.items.len != 0);
        try p.entries.append(p.a, entry);
    }

    pub fn stop(p: *Page, pos: Position) error{PageFull} {
        p.next = pos;
        return error.PageFull;
    }

    pub fn writeEntries(p: *const Page, out: *std.ArrayList(u8), a: Allocator) !void {
        for (p.entries.items, 0..) |entry, i| {
            if (i != 0) try out.append(a, ',');
            try out.appendSlice(a, entry);
        }
    }
};

/// Length of `text` as a JSON string body, matching `writeString`.
pub fn escapedLen(text: []const u8) usize {
    var n: usize = 0;
    for (text) |b| n += escapedByteLen(b);
    return n;
}

fn escapedByteLen(b: u8) usize {
    return switch (b) {
        '"', '\\', '\n', '\r', '\t', 0x08, 0x0c => 2,
        0...0x07, 0x0b, 0x0e...0x1f => 6,
        else => 1,
    };
}

/// Writes `text` as a quoted JSON string. Document text is only ever written
/// through here, so it can only appear inside a string value.
pub fn writeString(out: *std.ArrayList(u8), a: Allocator, text: []const u8) !void {
    try out.ensureUnusedCapacity(a, escapedLen(text) + 2);
    out.appendAssumeCapacity('"');
    for (text) |b| switch (b) {
        '"' => out.appendSliceAssumeCapacity("\\\""),
        '\\' => out.appendSliceAssumeCapacity("\\\\"),
        '\n' => out.appendSliceAssumeCapacity("\\n"),
        '\r' => out.appendSliceAssumeCapacity("\\r"),
        '\t' => out.appendSliceAssumeCapacity("\\t"),
        0x08 => out.appendSliceAssumeCapacity("\\b"),
        0x0c => out.appendSliceAssumeCapacity("\\f"),
        0...0x07, 0x0b, 0x0e...0x1f => {
            const hex = "0123456789abcdef";
            out.appendSliceAssumeCapacity("\\u00");
            out.appendAssumeCapacity(hex[b >> 4]);
            out.appendAssumeCapacity(hex[b & 15]);
        },
        else => out.appendAssumeCapacity(b),
    };
    out.appendAssumeCapacity('"');
}

pub fn stringAlloc(a: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try writeString(&out, a, text);
    return out.items;
}

/// The end of the longest prefix of `text[offset..]` whose escaped form fits
/// in `room` bytes and ends on a UTF-8 boundary. Returns `offset` when not
/// even one character fits.
pub fn fitEnd(text: []const u8, offset: usize, room: usize) usize {
    var used: usize = 0;
    var end = offset;
    var last_boundary = offset;
    while (end < text.len) {
        const size = escapedByteLen(text[end]);
        if (used + size > room) break;
        used += size;
        end += 1;
        if (end == text.len or text[end] & 0xc0 != 0x80) last_boundary = end;
    }
    return last_boundary;
}

/// ASCII letters compare without case; every other byte must match exactly.
pub fn containsFold(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        for (needle, haystack[i..][0..needle.len]) |n, h| {
            if (std.ascii.toLower(n) != std.ascii.toLower(h)) break;
        } else return true;
    }
    return false;
}

/// Empty or only whitespace, including the ideographic and no-break spaces
/// Office documents use for indentation.
pub fn blank(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], "\u{3000}")) {
            i += 3;
        } else if (std.mem.startsWith(u8, text[i..], "\u{a0}")) {
            i += 2;
        } else if (std.ascii.isWhitespace(text[i])) {
            i += 1;
        } else return false;
    }
    return true;
}

// The per-item page below serves DOCX and PPTX until they move to units.
pub const Item = struct {
    kind: enum { paragraph, table_paragraph, slide_paragraph, cell, formula, cached_value },
    text: []const u8,
    paragraph: ?usize = null,
    table: ?usize = null,
    row: ?usize = null,
    column: ?usize = null,
    sheet: ?[]const u8 = null,
    address: ?[]const u8 = null,
    valueType: ?[]const u8 = null,
    hasCachedValue: ?bool = null,
    slide: ?usize = null,
    shape: ?usize = null,
    offset: u32 = 0,
    continued: bool = false,
};
pub const ItemPosition = struct { item: u32 = 0, offset: u32 = 0 };
pub const ItemPage = struct {
    allocator: std.mem.Allocator,
    start: ItemPosition,
    limit: u16,
    ordinal: u32 = 0,
    next: ?ItemPosition = null,
    items: std.ArrayList(Item) = .empty,
    bytes: usize = 0,

    pub fn add(p: *ItemPage, item: Item) !void {
        const id = p.ordinal;
        p.ordinal += 1;
        try p.addAt(id, item);
    }
    pub fn addAt(p: *ItemPage, id: u32, item: Item) !void {
        if (id < p.start.item) return;
        if (p.next != null) return error.PageFull;
        var offset: usize = if (id == p.start.item) p.start.offset else 0;
        if (offset > item.text.len) return error.InvalidCursor;
        while (true) {
            if (p.items.items.len >= p.limit) {
                p.next = .{ .item = id, .offset = @intCast(offset) };
                return error.PageFull;
            }
            // Even control characters escaped to six bytes fit in one page.
            var end = @min(item.text.len, offset + 4096);
            while (end < item.text.len and item.text[end] & 0xc0 == 0x80) end -= 1;
            var part = item;
            part.text = item.text[offset..end];
            part.offset = @intCast(offset);
            part.continued = end < item.text.len;
            const size = try std.json.Stringify.valueAlloc(p.allocator, part, .{ .emit_null_optional_fields = false });
            if (p.bytes + size.len + 1 > 31 * 1024) {
                if (p.items.items.len == 0) return error.SizeLimit;
                p.next = .{ .item = id, .offset = @intCast(offset) };
                return error.PageFull;
            }
            p.bytes += size.len + 1;
            part.text = try p.allocator.dupe(u8, part.text);
            if (part.address) |v| part.address = try p.allocator.dupe(u8, v);
            if (part.valueType) |v| part.valueType = try p.allocator.dupe(u8, v);
            try p.items.append(p.allocator, part);
            if (end == item.text.len) return;
            offset = end;
        }
    }
};

test "cursor binds scope, file identity and path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a", .data = "x" });
    const file = try tmp.dir.openFile(std.testing.io, "a", .{});
    defer file.close(std.testing.io);
    const stat = try file.stat(std.testing.io);
    const key: [32]u8 = @splat(3);
    const c = Cursor.init(key, "a.xlsx", stat, .{ .sheet = "S" });
    const token = c.encode(.{ .part = 1, .unit = 7, .piece = 2, .offset = 9 });
    try std.testing.expectEqual(Position{ .part = 1, .unit = 7, .piece = 2, .offset = 9 }, try c.decode(&token));
    try std.testing.expectError(error.InvalidCursor, Cursor.init(key, "a.xlsx", stat, .{ .sheet = "T" }).decode(&token));
    try std.testing.expectError(error.InvalidCursor, Cursor.init(key, "a.xlsx", stat, .{ .sheet = "S", .limit = 5 }).decode(&token));
    try std.testing.expectError(error.InvalidCursor, Cursor.init(key, "b.xlsx", stat, .{ .sheet = "S" }).decode(&token));
    var changed = stat;
    changed.size += 1;
    try std.testing.expectError(error.SourceChanged, Cursor.init(key, "a.xlsx", changed, .{ .sheet = "S" }).decode(&token));
    try std.testing.expectError(error.InvalidCursor, c.decode(token[0..80]));
    var tampered = token;
    tampered[3] = if (tampered[3] == '0') '1' else '0';
    try std.testing.expectError(error.InvalidCursor, c.decode(&tampered));
}

test "escaping, fitting and folding" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const text = "a\"b\\\n\x01字";
    try writeString(&out, a, text);
    try std.testing.expectEqual(out.items.len, escapedLen(text) + 2);
    const parsed = try std.json.parseFromSlice([]const u8, a, out.items, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(text, parsed.value);
    // "字" is three bytes and never split.
    try std.testing.expectEqual(@as(usize, 1), fitEnd("a字", 0, 3));
    try std.testing.expectEqual(@as(usize, 4), fitEnd("a字", 0, 4));
    try std.testing.expectEqual(@as(usize, 0), fitEnd("\x01", 0, 5));
    try std.testing.expect(containsFold("Hello TC-05-020", "tc-05"));
    try std.testing.expect(!containsFold("abc", "abcd"));
    try std.testing.expect(blank(" \u{3000}\t\u{a0}"));
    try std.testing.expect(!blank(" x"));
}
