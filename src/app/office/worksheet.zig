//! SpreadsheetML values are assembled one cell at a time. Shared strings
//! use offsets into a single text buffer, independent of the worksheet size.
const std = @import("std");
const xml = @import("xml.zig");
const Page = @import("page.zig").Page;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

const RichText = struct {
    phonetic: ?usize = null,
    run: ?usize = null,

    fn start(self: *RichText, n: xml.Name, depth: usize) void {
        if (self.phonetic != null) return;
        if (n.is(.sheet, "rPh")) self.phonetic = depth;
        if (n.is(.sheet, "t")) self.run = depth;
    }
    fn end(self: *RichText, depth: usize) void {
        if (self.run == depth) self.run = null;
        if (self.phonetic == depth) self.phonetic = null;
    }
};

pub const Strings = struct {
    a: Allocator,
    data: std.ArrayList(u8) = .empty,
    ends: std.ArrayList(u32) = .empty,
    item: ?usize = null,
    rich: RichText = .{},

    pub fn start(s: *Strings, el: xml.Element, depth: usize) !void {
        if (depth == 2 and el.name.is(.sheet, "si")) s.item = depth;
        if (s.item != null) s.rich.start(el.name, depth);
    }
    pub fn text(s: *Strings, value: []const u8, depth: usize) !void {
        if (s.rich.run == depth) try s.data.appendSlice(s.a, value);
    }
    pub fn end(s: *Strings, _: xml.Name, depth: usize) !void {
        s.rich.end(depth);
        if (s.item == depth) {
            try s.ends.append(s.a, @intCast(s.data.items.len));
            s.item = null;
        }
    }
    fn get(s: *const Strings, raw: []const u8) ![]const u8 {
        const i = try std.fmt.parseUnsigned(usize, raw, 10);
        if (i >= s.ends.items.len) return error.InvalidDocument;
        return s.data.items[if (i == 0) 0 else s.ends.items[i - 1]..s.ends.items[i]];
    }
};

pub const Worksheet = struct {
    a: Allocator,
    page: *Page,
    sheet: []const u8,
    strings: *const Strings,

    data_depth: ?usize = null,
    row_depth: ?usize = null,
    cell_depth: ?usize = null,
    row: u32 = 0,
    column: u32 = 0,
    address: [12]u8 = undefined,
    address_len: usize = 0,
    kind: [32]u8 = undefined,
    kind_len: usize = 0,
    formula: std.ArrayList(u8) = .empty,
    value: std.ArrayList(u8) = .empty,
    has_formula: bool = false,
    has_value: bool = false,
    value_nonempty: bool = false,
    keep: bool = false,
    field: enum { none, formula, value } = .none,
    rich: RichText = .{},

    pub fn start(s: *Worksheet, el: xml.Element, depth: usize) !void {
        const n = el.name;
        if (depth == 2 and n.is(.sheet, "sheetData")) s.data_depth = depth;
        if (s.data_depth == depth - 1 and n.is(.sheet, "row")) {
            s.row = if (el.attr(.none, "r")) |r| try std.fmt.parseUnsigned(u32, r, 10) else s.row + 1;
            if (s.row == 0 or s.row > 1048576) return error.InvalidDocument;
            s.column = 0;
            s.row_depth = depth;
        }
        if (s.row_depth == depth - 1 and n.is(.sheet, "c")) {
            if (s.page.items.items.len == s.page.limit) {
                s.page.next = .{ .item = s.page.ordinal };
                return error.PageFull;
            }
            try s.cellAddress(el.attr(.none, "r"));
            const t = el.attr(.none, "t") orelse "n";
            if (t.len > s.kind.len) return error.InvalidDocument;
            @memcpy(s.kind[0..t.len], t);
            s.kind_len = t.len;
            s.cell_depth = depth;
            // A formula with a stored result occupies two logical items.
            s.keep = s.page.ordinal + 1 >= s.page.start.item;
            s.has_formula = false;
            s.has_value = false;
            s.value_nonempty = false;
            s.formula.clearRetainingCapacity();
            s.value.clearRetainingCapacity();
        }
        const cell = s.cell_depth orelse return;
        if (depth == cell + 1 and n.is(.sheet, "f")) {
            s.field = .formula;
            s.has_formula = true;
        }
        if (depth == cell + 1 and n.is(.sheet, "v")) {
            s.field = .value;
            s.has_value = true;
        }
        if (s.is("inlineStr")) s.rich.start(n, depth);
    }

    fn is(s: *const Worksheet, kind: []const u8) bool {
        return eq(u8, s.kind[0..s.kind_len], kind);
    }

    fn cellAddress(s: *Worksheet, reference: ?[]const u8) !void {
        if (reference) |address| {
            if (address.len > 10) return error.InvalidDocument;
            s.column = 0;
            var i: usize = 0;
            while (i < address.len and std.ascii.isUpper(address[i])) : (i += 1) {
                s.column = s.column * 26 + address[i] - 'A' + 1;
                if (s.column > 16384) return error.InvalidDocument;
            }
            if (s.column == 0 or try std.fmt.parseUnsigned(u32, address[i..], 10) != s.row) return error.InvalidDocument;
            @memcpy(s.address[0..address.len], address);
            s.address_len = address.len;
        } else {
            s.column += 1;
            if (s.column > 16384) return error.InvalidDocument;
            var letters: [3]u8 = undefined;
            var pos = letters.len;
            var col = s.column;
            while (col != 0) {
                pos -= 1;
                letters[pos] = 'A' + @as(u8, @intCast((col - 1) % 26));
                col = (col - 1) / 26;
            }
            s.address_len = (try std.fmt.bufPrint(&s.address, "{s}{d}", .{ letters[pos..], s.row })).len;
        }
    }
    pub fn text(s: *Worksheet, data: []const u8, depth: usize) !void {
        const cell = s.cell_depth orelse return;
        if (depth == cell + 1 and s.field == .formula) {
            if (s.keep) try s.formula.appendSlice(s.a, data);
        } else if ((depth == cell + 1 and s.field == .value) or s.rich.run == depth) {
            s.value_nonempty = s.value_nonempty or data.len != 0;
            // Even before the cursor a shared index determines whether a
            // formula has a nonempty cache. Its referenced text stays shared.
            if (s.keep or s.is("s")) try s.value.appendSlice(s.a, data);
        }
    }
    pub fn end(s: *Worksheet, _: xml.Name, depth: usize) !void {
        s.rich.end(depth);
        if (s.cell_depth) |cell| {
            if (depth == cell + 1) s.field = .none;
            if (depth == cell) {
                var stored: []const u8 = s.value.items;
                if (s.is("inlineStr")) s.has_value = true;
                if (s.is("s")) {
                    stored = try s.strings.get(stored);
                    s.value_nonempty = stored.len != 0;
                }
                if (s.has_formula and !s.value_nonempty and !s.is("str")) s.has_value = false;
                const address = s.address[0..s.address_len];
                if (s.has_formula) try s.page.add(.{ .kind = .formula, .sheet = s.sheet, .address = address, .text = s.formula.items, .hasCachedValue = s.has_value });
                if (s.has_value or !s.has_formula) try s.page.add(.{ .kind = if (s.has_formula) .cached_value else .cell, .sheet = s.sheet, .address = address, .text = stored, .valueType = s.kind[0..s.kind_len] });
                s.cell_depth = null;
            }
        }
        if (s.row_depth == depth) s.row_depth = null;
        if (s.data_depth == depth) s.data_depth = null;
    }
};
