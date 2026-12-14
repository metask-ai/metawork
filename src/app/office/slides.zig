//! PresentationML: one unit per slide with its title, other text, tables and
//! speaker notes. A slide is split only when it cannot fit on an empty page;
//! its pieces are then the title, each paragraph, each table row and notes.
const std = @import("std");
const xml = @import("xml.zig");
const pages = @import("page.zig");
const Page = pages.Page;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

const Cell = struct { text: std.ArrayList(u8) = .empty, span: u32 = 1, merged: bool = false };
const Row = struct { table: u32, cells: []const Cell };

const Role = enum { title, text, skip };

/// The text of one slide part, or of a notes part when `notes` is set.
pub const Reader = struct {
    a: Allocator,
    notes: bool = false,
    hidden: bool = false,
    title: std.ArrayList(u8) = .empty,
    texts: std.ArrayList([]const u8) = .empty,
    rows: std.ArrayList(Row) = .empty,
    tables: u32 = 0,

    shapes: std.ArrayList(struct { depth: usize, role: Role }) = .empty,
    paragraph: ?usize = null,
    buffer: std.ArrayList(u8) = .empty,
    table: ?usize = null,
    row: ?usize = null,
    cells: std.ArrayList(Cell) = .empty,
    cell: ?usize = null,
    text_depth: ?usize = null,

    pub fn start(s: *Reader, el: xml.Element, depth: usize) !void {
        const n = el.name;
        if (depth == 1 and n.is(.presentation, "sld")) s.hidden = eq(u8, el.attr(.none, "show") orelse "1", "0");
        if (n.is(.presentation, "sp")) try s.shapes.append(s.a, .{ .depth = depth, .role = if (s.notes) .skip else .text });
        if (n.is(.presentation, "ph") and s.shapes.items.len != 0) {
            const shape = &s.shapes.items[s.shapes.items.len - 1];
            if (depth == shape.depth + 3) {
                const kind = el.attr(.none, "type") orelse "body";
                shape.role = if (s.notes)
                    (if (eq(u8, kind, "body")) .text else .skip)
                else if (eq(u8, kind, "title") or eq(u8, kind, "ctrTitle"))
                    .title
                else if (eq(u8, kind, "sldNum"))
                    .skip
                else
                    .text;
            }
        }
        if (n.is(.drawing, "tbl") and s.table == null) {
            s.table = depth;
            s.tables += 1;
        }
        if (s.table) |table| {
            if (depth == table + 1 and n.is(.drawing, "tr")) {
                s.row = depth;
                s.cells = .empty;
            }
            if (s.row != null and depth == s.row.? + 1 and n.is(.drawing, "tc")) {
                s.cell = depth;
                try s.cells.append(s.a, .{
                    .span = std.fmt.parseUnsigned(u32, el.attr(.none, "gridSpan") orelse "1", 10) catch 1,
                    .merged = eq(u8, el.attr(.none, "hMerge") orelse "0", "1") or eq(u8, el.attr(.none, "vMerge") orelse "0", "1"),
                });
            }
        }
        if (n.is(.drawing, "p") and s.paragraph == null) {
            s.paragraph = depth;
            s.buffer.clearRetainingCapacity();
        }
        if (s.paragraph != null) {
            if (n.is(.drawing, "t")) s.text_depth = depth;
            if (n.is(.drawing, "br")) try s.buffer.append(s.a, '\n');
        }
    }

    pub fn text(s: *Reader, data: []const u8, depth: usize) !void {
        if (s.text_depth == depth) try s.buffer.appendSlice(s.a, data);
    }

    pub fn end(s: *Reader, _: xml.Name, depth: usize) !void {
        if (s.text_depth == depth) s.text_depth = null;
        if (s.paragraph == depth) {
            s.paragraph = null;
            try s.endParagraph();
        }
        if (s.cell == depth) s.cell = null;
        if (s.row == depth) {
            s.row = null;
            for (s.cells.items) |c| if (!pages.blank(c.text.items)) {
                try s.rows.append(s.a, .{ .table = s.tables, .cells = s.cells.items });
                break;
            };
        }
        if (s.table == depth) s.table = null;
        if (s.shapes.items.len != 0 and s.shapes.items[s.shapes.items.len - 1].depth == depth) _ = s.shapes.pop();
    }

    fn endParagraph(s: *Reader) !void {
        const value = s.buffer.items;
        if (pages.blank(value)) return;
        if (s.cell != null) {
            const cell = &s.cells.items[s.cells.items.len - 1].text;
            if (cell.items.len != 0) try cell.append(s.a, '\n');
            try cell.appendSlice(s.a, value);
            return;
        }
        const role: Role = if (s.shapes.items.len != 0) s.shapes.items[s.shapes.items.len - 1].role else if (s.notes) .skip else .text;
        switch (role) {
            .skip => {},
            .title => {
                if (s.title.items.len != 0) try s.title.append(s.a, '\n');
                try s.title.appendSlice(s.a, value);
            },
            .text => try s.texts.append(s.a, try s.a.dupe(u8, value)),
        }
    }

    /// Notes are one text: their paragraphs joined by line breaks.
    pub fn joined(s: *const Reader) ![]const u8 {
        return std.mem.join(s.a, "\n", s.texts.items);
    }
};

const Piece = union(enum) { title: []const u8, text: []const u8, row: Row, notes: []const u8 };

/// One slide ready for the page.
pub const Slide = struct {
    a: Allocator,
    number: u32,
    hidden: bool,
    pieces: []const Piece,

    pub fn init(a: Allocator, number: u32, body: *const Reader, notes: ?[]const u8) !Slide {
        var list: std.ArrayList(Piece) = .empty;
        if (body.title.items.len != 0) try list.append(a, .{ .title = body.title.items });
        for (body.texts.items) |t| try list.append(a, .{ .text = t });
        for (body.rows.items) |r| try list.append(a, .{ .row = r });
        if (notes) |n| if (!pages.blank(n)) try list.append(a, .{ .notes = n });
        return .{ .a = a, .number = number, .hidden = body.hidden, .pieces = list.items };
    }

    pub fn contains(s: *const Slide, needle: []const u8) bool {
        for (s.pieces) |piece| switch (piece) {
            .title, .text, .notes => |t| if (pages.containsFold(t, needle)) return true,
            .row => |r| for (r.cells) |c| if (pages.containsFold(c.text.items, needle)) return true,
        };
        return false;
    }

    /// Pieces `from..to`; `cut` ends the first piece's text there.
    fn json(s: *const Slide, from: usize, to: usize, offset: usize, cut: ?usize) ![]const u8 {
        const a = s.a;
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "{{\"slide\":{d}", .{s.number});
        if (s.hidden) try out.appendSlice(a, ",\"hidden\":true");
        if (from != 0) try out.print(a, ",\"from\":{d}", .{from});
        const chosen = s.pieces[from..to];
        const Part = struct {
            fn write(o: *std.ArrayList(u8), al: Allocator, t: []const u8, start_at: usize, upto: usize) !void {
                if (start_at == 0 and upto == t.len) return pages.writeString(o, al, t);
                try o.appendSlice(al, "{\"t\":");
                try pages.writeString(o, al, t[start_at..upto]);
                try o.print(al, ",\"offset\":{d}", .{start_at});
                if (upto < t.len) try o.appendSlice(al, ",\"continued\":true");
                try o.append(al, '}');
            }
        };
        var continued = to < s.pieces.len;
        const bounds = struct {
            fn of(i: usize, first: usize, off: usize, c: ?usize, len: usize) [2]usize {
                return if (i == first) .{ off, c orelse len } else .{ 0, len };
            }
        };
        for (chosen, from..) |piece, i| if (piece == .title) {
            const b = bounds.of(i, from, offset, cut, piece.title.len);
            if (b[1] < piece.title.len) continued = true;
            try out.appendSlice(a, ",\"title\":");
            try Part.write(&out, a, piece.title, b[0], b[1]);
        };
        var first = true;
        for (chosen, from..) |piece, i| if (piece == .text) {
            try out.appendSlice(a, if (first) ",\"text\":[" else ",");
            first = false;
            const b = bounds.of(i, from, offset, cut, piece.text.len);
            if (b[1] < piece.text.len) continued = true;
            try Part.write(&out, a, piece.text, b[0], b[1]);
        };
        if (!first) try out.append(a, ']');
        first = true;
        var table: u32 = 0;
        for (chosen) |piece| if (piece == .row) {
            const r = piece.row;
            if (first) try out.appendSlice(a, ",\"tables\":[[") else if (r.table != table) try out.appendSlice(a, "],[") else try out.append(a, ',');
            first = false;
            table = r.table;
            try out.append(a, '[');
            for (r.cells, 0..) |c, j| {
                if (j != 0) try out.append(a, ',');
                if (c.merged) {
                    try out.appendSlice(a, "null");
                } else if (c.span == 1) {
                    try pages.writeString(&out, a, c.text.items);
                } else {
                    try out.appendSlice(a, "{\"t\":");
                    try pages.writeString(&out, a, c.text.items);
                    try out.print(a, ",\"span\":{d}}}", .{c.span});
                }
            }
            try out.append(a, ']');
        };
        if (!first) try out.appendSlice(a, "]]");
        for (chosen, from..) |piece, i| if (piece == .notes) {
            const b = bounds.of(i, from, offset, cut, piece.notes.len);
            if (b[1] < piece.notes.len) continued = true;
            try out.appendSlice(a, ",\"notes\":");
            try Part.write(&out, a, piece.notes, b[0], b[1]);
        };
        if (continued) try out.appendSlice(a, ",\"continued\":true");
        try out.append(a, '}');
        return out.items;
    }

    /// Adds this slide, or as much of it as fits on an empty page.
    pub fn add(s: *const Slide, page: *Page, index: u32) !void {
        const resume_at = page.start;
        const resuming = index == resume_at.part and (resume_at.piece != 0 or resume_at.offset != 0);
        const from: usize = if (resuming) resume_at.piece else 0;
        const offset: usize = if (resuming) resume_at.offset else 0;
        if (from > s.pieces.len or (from < s.pieces.len and offset > pieceLen(s.pieces[from]))) return error.InvalidCursor;
        if (!page.unitAllowed()) return page.stop(.{ .part = index });
        const whole = try s.json(from, s.pieces.len, offset, null);
        if (whole.len <= page.room()) {
            try page.push(whole);
            page.units += 1;
            return;
        }
        if (page.units != 0) return page.stop(.{ .part = index });
        var count: usize = 0;
        while (from + count < s.pieces.len) : (count += 1) {
            if ((try s.json(from, from + count + 1, offset, null)).len > page.room()) break;
        }
        if (count != 0) {
            try page.push(try s.json(from, from + count, offset, null));
            page.units += 1;
            return page.stop(.{ .part = index, .piece = @intCast(from + count) });
        }
        // A table row is never cut; only text can continue on the next page.
        const piece = s.pieces[from];
        if (piece == .row) return error.SizeLimit;
        const base = try s.json(from, from + 1, offset, offset);
        const cut = pages.fitEnd(pieceText(piece), offset, page.room() -| base.len);
        if (cut == offset) return error.SizeLimit;
        try page.push(try s.json(from, from + 1, offset, cut));
        page.units += 1;
        return page.stop(.{ .part = index, .piece = @intCast(from), .offset = @intCast(cut) });
    }
};

fn pieceText(piece: Piece) []const u8 {
    return switch (piece) {
        .title, .text, .notes => |t| t,
        .row => "",
    };
}

fn pieceLen(piece: Piece) usize {
    return pieceText(piece).len;
}
