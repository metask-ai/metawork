//! Paragraphs are numbered on their start event. Overlapping paragraphs in
//! text boxes are flushed in opening order once the outer text is complete.
const std = @import("std");
const xml = @import("xml.zig");
const pages = @import("page.zig");

pub const Paragraphs = struct {
    a: std.mem.Allocator,
    page: *pages.ItemPage,
    slide: ?usize,
    ns: xml.Ns,
    paragraph: usize = 0,
    shape: usize = 0,
    table_count: usize = 0,
    tables: std.ArrayList(Table) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    pending: std.ArrayList(Record) = .empty,
    text_depth: ?usize = null,
    deleted: ?usize = null,

    const Table = struct { depth: usize, id: usize, row: usize = 0, column: usize = 0, cell_depth: ?usize = null };
    const Frame = struct { depth: usize, record: ?usize };
    const Record = struct { ordinal: u32, item: pages.Item, value: std.ArrayList(u8) = .empty };

    pub fn init(a: std.mem.Allocator, page: *pages.ItemPage, slide: ?usize) Paragraphs {
        return .{ .a = a, .page = page, .slide = slide, .ns = if (slide != null) .drawing else .word };
    }

    pub fn start(s: *Paragraphs, el: xml.Element, depth: usize) !void {
        const n = el.name;
        if (n.is(.presentation, "sp") or n.is(.presentation, "graphicFrame")) s.shape += 1;
        if (n.is(s.ns, "tbl")) {
            s.table_count += 1;
            try s.tables.append(s.a, .{ .depth = depth, .id = s.table_count });
        }
        const table = if (s.tables.getLastOrNull() != null) &s.tables.items[s.tables.items.len - 1] else null;
        if (table) |t| {
            if (n.is(s.ns, "tr")) {
                t.row += 1;
                t.column = 0;
            }
            if (n.is(s.ns, "tc")) {
                t.column += 1;
                t.cell_depth = depth;
            }
        }
        if (n.is(s.ns, "p")) {
            const ordinal = s.page.ordinal;
            s.page.ordinal += 1;
            s.paragraph += 1;
            var index: ?usize = null;
            if (ordinal >= s.page.start.item and s.pending.items.len <= s.page.limit - s.page.items.items.len) {
                if (s.page.items.items.len == s.page.limit) {
                    s.page.next = .{ .item = ordinal };
                    return error.PageFull;
                }
                index = s.pending.items.len;
                const in_cell = table != null and table.?.cell_depth != null;
                try s.pending.append(s.a, .{ .ordinal = ordinal, .item = .{
                    .kind = if (in_cell) .table_paragraph else if (s.slide != null) .slide_paragraph else .paragraph,
                    .text = "",
                    .paragraph = s.paragraph,
                    .table = if (in_cell) table.?.id else null,
                    .row = if (in_cell) table.?.row else null,
                    .column = if (in_cell) table.?.column else null,
                    .slide = s.slide,
                    .shape = if (s.slide != null) s.shape else null,
                } });
            }
            try s.frames.append(s.a, .{ .depth = depth, .record = index });
        }
        if (n.is(.word, "del") and s.deleted == null) s.deleted = depth;
        if (n.is(s.ns, "t")) s.text_depth = depth;
        if (n.is(s.ns, "tab")) try s.append("\t");
        if (n.is(s.ns, "br") or n.is(s.ns, "cr")) try s.append("\n");
    }

    fn append(s: *Paragraphs, data: []const u8) !void {
        const frame = s.frames.getLastOrNull() orelse return;
        if (s.deleted) |d| if (d > frame.depth) return;
        if (frame.record) |i| try s.pending.items[i].value.appendSlice(s.a, data);
    }

    pub fn text(s: *Paragraphs, data: []const u8, depth: usize) !void {
        if (s.text_depth == depth) try s.append(data);
    }

    pub fn end(s: *Paragraphs, _: xml.Name, depth: usize) !void {
        if (s.frames.getLastOrNull()) |frame| if (frame.depth == depth) {
            _ = s.frames.pop();
            if (frame.record == 0) {
                for (s.pending.items) |*record| {
                    record.item.text = record.value.items;
                    try s.page.addAt(record.ordinal, record.item);
                }
                s.pending.clearRetainingCapacity();
            }
        };
        if (s.tables.items.len > 0) {
            const t = &s.tables.items[s.tables.items.len - 1];
            if (t.cell_depth == depth) t.cell_depth = null;
            if (t.depth == depth) _ = s.tables.pop();
        }
        if (s.text_depth == depth) s.text_depth = null;
        if (s.deleted == depth) s.deleted = null;
    }
};
