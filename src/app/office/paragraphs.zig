//! WordprocessingML: paragraphs and table rows in document order. Paragraphs
//! are numbered on their start event, inside tables and text boxes too, and
//! a table row takes the number of its first paragraph. Text boxes inside a
//! paragraph follow it in opening order once the outer text is complete.
const std = @import("std");
const xml = @import("xml.zig");
const pages = @import("page.zig");
const Page = pages.Page;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub const max_headings = 200;
pub const max_outline_bytes = 8192;

/// Paragraph styles by id: the outline level each one gives, directly or
/// through the style it is based on.
pub const Styles = struct {
    a: Allocator,
    own: std.StringHashMapUnmanaged(?u8) = .empty,
    based: std.StringHashMapUnmanaged([]const u8) = .empty,
    style: ?[]const u8 = null,
    style_depth: ?usize = null,

    pub fn start(s: *Styles, el: xml.Element, depth: usize) !void {
        if (depth == 2 and el.name.is(.word, "style")) {
            s.style_depth = depth;
            s.style = if (el.attr(.word, "styleId")) |id| try s.a.dupe(u8, id) else null;
            return;
        }
        const id = s.style orelse return;
        if (s.style_depth == null) return;
        const base = s.style_depth.?;
        if (depth == base + 1 and el.name.is(.word, "name")) {
            // Built-in heading names stay English in every UI language.
            const name = el.attr(.word, "val") orelse return;
            if (name.len == 9 and std.ascii.startsWithIgnoreCase(name, "heading ") and name[8] >= '1' and name[8] <= '9') {
                const slot = try s.own.getOrPut(s.a, id);
                if (!slot.found_existing) slot.value_ptr.* = name[8] - '0';
            }
        }
        if (depth == base + 1 and el.name.is(.word, "basedOn")) {
            if (el.attr(.word, "val")) |parent| try s.based.put(s.a, id, try s.a.dupe(u8, parent));
        }
        if (depth == base + 2 and el.name.is(.word, "outlineLvl")) {
            try s.own.put(s.a, id, outlineLevel(el));
        }
    }
    pub fn end(s: *Styles, _: xml.Name, depth: usize) !void {
        if (s.style_depth == depth) {
            s.style_depth = null;
            s.style = null;
        }
    }

    fn level(s: *const Styles, id: []const u8) ?u8 {
        var current = id;
        for (0..16) |_| {
            if (s.own.get(current)) |value| return value;
            current = s.based.get(current) orelse return null;
        }
        return null;
    }
};

/// `w:outlineLvl` counts from 0; 9 is body text.
fn outlineLevel(el: xml.Element) ?u8 {
    const value = std.fmt.parseUnsigned(u8, el.attr(.word, "val") orelse return null, 10) catch return null;
    return if (value < 9) value + 1 else null;
}

/// Inclusive 1-based numbers, as `range` gives paragraphs or slides.
pub const Span = struct { first: u32 = 1, last: u32 = std.math.maxInt(u32) };

pub fn parseSpan(text: []const u8) !Span {
    const dash = std.mem.indexOfScalar(u8, text, '-');
    const first = std.fmt.parseUnsigned(u32, if (dash) |d| text[0..d] else text, 10) catch return error.InvalidRange;
    const last = if (dash) |d| std.fmt.parseUnsigned(u32, text[d + 1 ..], 10) catch return error.InvalidRange else first;
    if (first == 0 or first > last) return error.InvalidRange;
    return .{ .first = first, .last = last };
}

pub const Filter = struct {
    span: Span = .{},
    find: ?[]const u8 = null,
};

pub const Outline = struct {
    a: Allocator,
    headings: std.ArrayList(u8) = .empty,
    count: usize = 0,
    truncated: bool = false,

    fn add(o: *Outline, p: u32, h: u8, text: []const u8) !void {
        var entry: std.ArrayList(u8) = .empty;
        try entry.print(o.a, "{{\"p\":{d},\"h\":{d},\"t\":", .{ p, h });
        try pages.writeString(&entry, o.a, text);
        try entry.append(o.a, '}');
        if (o.count == max_headings or o.headings.items.len + entry.items.len + 1 > max_outline_bytes) {
            o.truncated = true;
            return;
        }
        if (o.count != 0) try o.headings.append(o.a, ',');
        try o.headings.appendSlice(o.a, entry.items);
        o.count += 1;
    }
};

const Paragraph = struct {
    p: u32,
    h: ?u8 = null,
    list: ?u8 = null,
    text: std.ArrayList(u8) = .empty,
};

const Frame = struct {
    depth: usize,
    /// Index into `pending`, or null for paragraphs inside a table cell.
    record: ?usize,
    style: ?u8 = null,
    direct: ?u8 = null,
    has_direct: bool = false,
    list: ?u8 = null,
    text: std.ArrayList(u8) = .empty,
};

const Cell = struct { text: std.ArrayList(u8) = .empty, span: u32 = 1, merged: bool = false };

pub const Document = struct {
    a: Allocator,
    styles: *const Styles,
    /// Null while only the outline is collected.
    page: ?*Page = null,
    outline: ?*Outline = null,
    filter: Filter = .{},

    ordinal: u32 = 0,
    tables: u32 = 0,
    frames: std.ArrayList(Frame) = .empty,
    pending: std.ArrayList(Paragraph) = .empty,
    table_depths: std.ArrayList(usize) = .empty,
    /// The outermost table of the body, whose rows become units.
    top: ?usize = null,
    row_depth: ?usize = null,
    row_number: u32 = 0,
    row_p: ?u32 = null,
    cells: std.ArrayList(Cell) = .empty,
    cell_depth: ?usize = null,
    text_depth: ?usize = null,
    deleted: ?usize = null,

    pub fn start(s: *Document, el: xml.Element, depth: usize) !void {
        const n = el.name;
        if (n.is(.word, "tbl")) {
            if (s.table_depths.items.len == 0 and s.frames.items.len == 0) {
                s.top = depth;
                s.tables += 1;
                s.row_number = 0;
            }
            try s.table_depths.append(s.a, depth);
        }
        if (s.top) |top| {
            if (depth == top + 1 and n.is(.word, "tr")) {
                s.row_depth = depth;
                s.row_number += 1;
                s.row_p = null;
                s.cells.clearRetainingCapacity();
            }
            if (s.row_depth != null and depth == s.row_depth.? + 1 and n.is(.word, "tc")) {
                s.cell_depth = depth;
                try s.cells.append(s.a, .{});
            }
            if (s.cell_depth) |cell| if (depth == cell + 2) {
                const current = &s.cells.items[s.cells.items.len - 1];
                if (n.is(.word, "gridSpan")) current.span = std.fmt.parseUnsigned(u32, el.attr(.word, "val") orelse "1", 10) catch 1;
                if (n.is(.word, "vMerge")) current.merged = !eq(u8, el.attr(.word, "val") orelse "continue", "restart");
            };
        }
        if (n.is(.word, "p")) {
            s.ordinal += 1;
            const in_cell = s.cell_depth != null;
            if (in_cell and s.row_p == null) s.row_p = s.ordinal;
            var record: ?usize = null;
            if (!in_cell) {
                record = s.pending.items.len;
                try s.pending.append(s.a, .{ .p = s.ordinal });
            }
            try s.frames.append(s.a, .{ .depth = depth, .record = record });
        }
        if (s.frames.items.len != 0) {
            const frame = &s.frames.items[s.frames.items.len - 1];
            if (depth == frame.depth + 2) {
                if (n.is(.word, "pStyle")) if (el.attr(.word, "val")) |id| {
                    frame.style = s.styles.level(id);
                };
                if (n.is(.word, "outlineLvl")) {
                    frame.direct = outlineLevel(el);
                    frame.has_direct = true;
                }
                if (n.is(.word, "numPr") and frame.list == null) frame.list = 1;
            }
            if (depth == frame.depth + 3 and n.is(.word, "ilvl")) {
                const value = std.fmt.parseUnsigned(u8, el.attr(.word, "val") orelse "0", 10) catch 0;
                frame.list = @min(value, 8) + 1;
            }
            if (depth == frame.depth + 3 and n.is(.word, "numId") and eq(u8, el.attr(.word, "val") orelse "", "0")) frame.list = 0;
        }
        if (n.is(.word, "del") and s.deleted == null) s.deleted = depth;
        if (n.is(.word, "t")) s.text_depth = depth;
        if (n.is(.word, "tab")) try s.append("\t");
        if (n.is(.word, "br") or n.is(.word, "cr")) try s.append("\n");
    }

    fn append(s: *Document, data: []const u8) !void {
        if (s.frames.items.len == 0) return;
        const frame = &s.frames.items[s.frames.items.len - 1];
        if (s.deleted) |d| if (d > frame.depth) return;
        try frame.text.appendSlice(s.a, data);
    }

    pub fn text(s: *Document, data: []const u8, depth: usize) !void {
        if (s.text_depth == depth) try s.append(data);
    }

    pub fn end(s: *Document, _: xml.Name, depth: usize) !void {
        if (s.frames.items.len != 0 and s.frames.items[s.frames.items.len - 1].depth == depth) {
            const frame = s.frames.pop().?;
            if (frame.record) |i| {
                const pending = &s.pending.items[i];
                pending.text = frame.text;
                pending.h = if (frame.has_direct) frame.direct else frame.style;
                pending.list = if (frame.list) |l| (if (l == 0) null else l) else null;
            } else if (s.cells.items.len != 0 and !pages.blank(frame.text.items)) {
                const cell = &s.cells.items[s.cells.items.len - 1].text;
                if (cell.items.len != 0) try cell.append(s.a, '\n');
                try cell.appendSlice(s.a, frame.text.items);
            }
            if (s.frames.items.len == 0) {
                for (s.pending.items) |*pending| try s.paragraph(pending);
                s.pending.clearRetainingCapacity();
            }
        }
        if (s.cell_depth == depth) s.cell_depth = null;
        if (s.row_depth == depth) {
            s.row_depth = null;
            try s.row();
        }
        if (s.table_depths.items.len != 0 and s.table_depths.items[s.table_depths.items.len - 1] == depth) {
            _ = s.table_depths.pop();
            if (s.top == depth) s.top = null;
        }
        if (s.text_depth == depth) s.text_depth = null;
        if (s.deleted == depth) s.deleted = null;
    }

    fn paragraph(s: *Document, p: *Paragraph) !void {
        if (pages.blank(p.text.items)) return;
        if (s.outline) |outline| if (p.h) |h| try outline.add(p.p, h, p.text.items);
        const page = s.page orelse return;
        if (!s.selected(p.p) or !s.found(&.{p.text.items})) return;
        const resume_at = page.start;
        if (p.p < resume_at.unit) return;
        const offset: usize = if (p.p == resume_at.unit) resume_at.offset else 0;
        if (offset > p.text.items.len) return error.InvalidCursor;
        if (!page.unitAllowed()) return page.stop(.{ .unit = p.p });
        const whole = try s.paragraphJson(p, offset, p.text.items.len);
        if (whole.len <= page.room()) {
            try page.push(whole);
            page.units += 1;
            return;
        }
        if (page.units != 0) return page.stop(.{ .unit = p.p });
        const base = try s.paragraphJson(p, offset, offset);
        const cut = pages.fitEnd(p.text.items, offset, page.room() -| base.len);
        if (cut == offset) return error.SizeLimit;
        try page.push(try s.paragraphJson(p, offset, cut));
        page.units += 1;
        return page.stop(.{ .unit = p.p, .offset = @intCast(cut) });
    }

    fn paragraphJson(s: *Document, p: *const Paragraph, offset: usize, upto: usize) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.print(s.a, "{{\"p\":{d}", .{p.p});
        if (p.h) |h| try out.print(s.a, ",\"h\":{d}", .{h});
        if (p.list) |l| try out.print(s.a, ",\"list\":{d}", .{l});
        try out.appendSlice(s.a, ",\"t\":");
        try pages.writeString(&out, s.a, p.text.items[offset..upto]);
        const whole = offset == 0 and upto == p.text.items.len;
        if (!whole) try out.print(s.a, ",\"offset\":{d}", .{offset});
        if (upto < p.text.items.len) try out.appendSlice(s.a, ",\"continued\":true");
        try out.append(s.a, '}');
        return out.items;
    }

    fn selected(s: *const Document, p: u32) bool {
        return p >= s.filter.span.first and p <= s.filter.span.last;
    }

    fn found(s: *const Document, texts: []const []const u8) bool {
        const needle = s.filter.find orelse return true;
        for (texts) |t| if (pages.containsFold(t, needle)) return true;
        return false;
    }

    fn row(s: *Document) !void {
        const page = s.page orelse return;
        const p = s.row_p orelse return;
        const cells = s.cells.items;
        var texts = try s.a.alloc([]const u8, cells.len);
        var any = false;
        for (cells, 0..) |c, i| {
            texts[i] = c.text.items;
            any = any or !pages.blank(c.text.items);
        }
        if (!any or !s.selected(p) or !s.found(texts)) return;
        const resume_at = page.start;
        if (p < resume_at.unit) return;
        const from: usize = if (p == resume_at.unit) resume_at.piece else 0;
        const offset: usize = if (p == resume_at.unit) resume_at.offset else 0;
        if (from >= cells.len or offset > cells[from].text.items.len) return error.InvalidCursor;
        if (!page.unitAllowed()) return page.stop(.{ .unit = p });
        const whole = try s.rowJson(p, from, cells.len, offset, null);
        if (whole.len <= page.room()) {
            try page.push(whole);
            page.units += 1;
            return;
        }
        if (page.units != 0) return page.stop(.{ .unit = p });
        // Cells stay whole when at least one fits; only a cell that cannot
        // fit alone is cut.
        var count: usize = 0;
        while (from + count < cells.len) : (count += 1) {
            if ((try s.rowJson(p, from, from + count + 1, offset, null)).len > page.room()) break;
        }
        if (count != 0) {
            try page.push(try s.rowJson(p, from, from + count, offset, null));
            page.units += 1;
            return page.stop(.{ .unit = p, .piece = @intCast(from + count) });
        }
        const base = try s.rowJson(p, from, from + 1, offset, offset);
        const cut = pages.fitEnd(cells[from].text.items, offset, page.room() -| base.len);
        if (cut == offset) return error.SizeLimit;
        try page.push(try s.rowJson(p, from, from + 1, offset, cut));
        page.units += 1;
        return page.stop(.{ .unit = p, .piece = @intCast(from), .offset = @intCast(cut) });
    }

    /// Cells `from..to` of the current row; `cut` ends the first cell's text.
    fn rowJson(s: *Document, p: u32, from: usize, to: usize, offset: usize, cut: ?usize) ![]const u8 {
        const cells = s.cells.items;
        var out: std.ArrayList(u8) = .empty;
        try out.print(s.a, "{{\"p\":{d},\"table\":{d},\"r\":{d}", .{ p, s.tables, s.row_number });
        if (from != 0) try out.print(s.a, ",\"from\":{d}", .{from});
        try out.appendSlice(s.a, ",\"cells\":[");
        var continued = to < cells.len;
        for (cells[from..to], from..) |c, i| {
            if (i != from) try out.append(s.a, ',');
            const start_at = if (i == from) offset else 0;
            const upto = if (i == from) cut orelse c.text.items.len else c.text.items.len;
            const part = start_at != 0 or upto != c.text.items.len;
            if (upto < c.text.items.len) continued = true;
            if (c.merged and !part) {
                try out.appendSlice(s.a, "null");
            } else if (c.span == 1 and !part) {
                try pages.writeString(&out, s.a, c.text.items);
            } else {
                try out.appendSlice(s.a, "{\"t\":");
                try pages.writeString(&out, s.a, c.text.items[start_at..upto]);
                if (c.span != 1) try out.print(s.a, ",\"span\":{d}", .{c.span});
                if (part) try out.print(s.a, ",\"offset\":{d}", .{start_at});
                if (upto < c.text.items.len) try out.appendSlice(s.a, ",\"continued\":true");
                try out.append(s.a, '}');
            }
        }
        try out.append(s.a, ']');
        if (continued) try out.appendSlice(s.a, ",\"continued\":true");
        try out.append(s.a, '}');
        return out.items;
    }
};

test "spans parse single numbers and inclusive ranges" {
    try std.testing.expectEqual(Span{ .first = 5, .last = 8 }, try parseSpan("5-8"));
    try std.testing.expectEqual(Span{ .first = 7, .last = 7 }, try parseSpan("7"));
    for ([_][]const u8{ "", "0", "8-5", "a", "1-", "-3", "1-2-3", "1:2" }) |bad|
        try std.testing.expectError(error.InvalidRange, parseSpan(bad));
}
