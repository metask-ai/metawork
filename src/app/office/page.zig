const std = @import("std");
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
pub const Position = struct { item: u32 = 0, offset: u32 = 0 };
pub const Cursor = struct {
    key: [32]u8,
    identity: [16]u8,
    pub fn init(key: [32]u8, path: []const u8, stat: std.Io.File.Stat) Cursor {
        var digest = std.crypto.hash.sha2.Sha256.init(.{});
        // Timestamp uses i96, whose in-memory representation has padding.
        inline for (.{ stat.inode, stat.size, stat.mtime.nanoseconds, stat.ctime.nanoseconds }) |v| {
            var encoded: [16]u8 = undefined;
            std.mem.writeInt(i128, &encoded, v, .little);
            digest.update(&encoded);
        }
        var scoped: [32]u8 = undefined;
        Hmac.create(&scoped, path, &key);
        return .{ .key = scoped, .identity = digest.finalResult()[0..16].* };
    }
    pub fn encode(c: Cursor, pos: Position) [80]u8 {
        var bytes: [40]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], pos.item, .little);
        std.mem.writeInt(u32, bytes[4..8], pos.offset, .little);
        bytes[8..24].* = c.identity;
        var tag: [32]u8 = undefined;
        Hmac.create(&tag, bytes[0..24], &c.key);
        bytes[24..40].* = tag[0..16].*;
        return std.fmt.bytesToHex(bytes, .lower);
    }
    pub fn decode(c: Cursor, raw: []const u8) !Position {
        var bytes: [40]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, raw) catch return error.InvalidCursor;
        if (raw.len != 80) return error.InvalidCursor;
        var tag: [32]u8 = undefined;
        Hmac.create(&tag, bytes[0..24], &c.key);
        if (!std.crypto.timing_safe.eql([16]u8, bytes[24..40].*, tag[0..16].*)) return error.InvalidCursor;
        if (!std.mem.eql(u8, bytes[8..24], &c.identity)) return error.SourceChanged;
        return .{ .item = std.mem.readInt(u32, bytes[0..4], .little), .offset = std.mem.readInt(u32, bytes[4..8], .little) };
    }
};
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
pub const Page = struct {
    allocator: std.mem.Allocator,
    start: Position,
    limit: u16,
    ordinal: u32 = 0,
    next: ?Position = null,
    items: std.ArrayList(Item) = .empty,
    bytes: usize = 0,

    pub fn add(p: *Page, item: Item) !void {
        const id = p.ordinal;
        p.ordinal += 1;
        try p.addAt(id, item);
    }
    pub fn addAt(p: *Page, id: u32, item: Item) !void {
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
