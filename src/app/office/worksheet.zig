//! SpreadsheetML: shared strings, styles and worksheets. A worksheet is read
//! twice per page: once for its merged ranges, which follow the cells, and
//! once for the rows. Rows are rendered only when they reach the page.
const std = @import("std");
const xml = @import("xml.zig");
const pages = @import("page.zig");
const Page = pages.Page;
const Position = pages.Position;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub const max_rows = 1048576;
pub const max_columns = 16384;
pub const max_merges = 65536;
const max_styles = 65536;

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

pub const DateKind = enum { none, date, time, datetime };

/// Built-in number formats that show a date or time. 27–36 and 50–58 are the
/// East Asian built-ins; 46 is an elapsed duration and stays a number.
fn builtinFormat(id: u32) DateKind {
    return switch (id) {
        14...17, 27...31, 36, 50...54, 57, 58 => .date,
        18...21, 32...35, 45, 47, 55, 56 => .time,
        22 => .datetime,
        else => .none,
    };
}

/// Classifies the first section of a custom number format. Quoted text,
/// escapes, padding and bracketed colours or locales are not format tokens.
pub fn classifyFormat(code: []const u8) DateKind {
    var date = false;
    var time = false;
    var month = false;
    var i: usize = 0;
    while (i < code.len) : (i += 1) {
        switch (code[i]) {
            ';' => break,
            '"' => {
                i += 1;
                while (i < code.len and code[i] != '"') i += 1;
            },
            '\\', '_', '*' => i += 1,
            '[' => {
                const close = std.mem.indexOfScalarPos(u8, code, i, ']') orelse break;
                const inner = code[i + 1 .. close];
                // [h], [mm], [ss]: an elapsed duration, not a point in time.
                if (inner.len != 0) for (inner) |c| {
                    if (std.mem.indexOfScalar(u8, "hHmMsS", c) == null) break;
                } else return .none;
                i = close;
            },
            else => |c| switch (std.ascii.toLower(c)) {
                'y', 'd' => date = true,
                'h', 's' => time = true,
                'm' => month = true,
                'a' => if (std.ascii.startsWithIgnoreCase(code[i..], "am/pm") or std.ascii.startsWithIgnoreCase(code[i..], "a/p")) {
                    time = true;
                },
                else => {},
            },
        }
    }
    // m is minutes next to hours or seconds, otherwise months.
    if (month and !time) date = true;
    return if (date and time) .datetime else if (date) .date else if (time) .time else .none;
}

pub const Styles = struct {
    a: Allocator,
    custom: std.AutoHashMapUnmanaged(u32, DateKind) = .empty,
    xfs: std.ArrayList(DateKind) = .empty,
    cell_xfs: ?usize = null,

    pub fn start(s: *Styles, el: xml.Element, depth: usize) !void {
        if (depth == 3 and el.name.is(.sheet, "numFmt")) {
            const id = std.fmt.parseUnsigned(u32, el.attr(.none, "numFmtId") orelse return, 10) catch return;
            try s.custom.put(s.a, id, classifyFormat(el.attr(.none, "formatCode") orelse ""));
        }
        if (depth == 2 and el.name.is(.sheet, "cellXfs")) s.cell_xfs = depth;
        if (s.cell_xfs != null and depth == s.cell_xfs.? + 1 and el.name.is(.sheet, "xf") and s.xfs.items.len < max_styles) {
            const id = std.fmt.parseUnsigned(u32, el.attr(.none, "numFmtId") orelse "0", 10) catch 0;
            try s.xfs.append(s.a, s.custom.get(id) orelse builtinFormat(id));
        }
    }
    pub fn end(s: *Styles, _: xml.Name, depth: usize) !void {
        if (s.cell_xfs == depth) s.cell_xfs = null;
    }
    fn of(s: *const Styles, style: u32) DateKind {
        return if (style < s.xfs.items.len) s.xfs.items[style] else .none;
    }
};

const Civil = struct { y: i64, m: u32, d: u32 };
fn civil(days: i64) Civil {
    // Days since 1970-01-01 to a proleptic Gregorian date (Hinnant).
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{ .y = yoe + era * 400 + @intFromBool(m <= 2), .m = @intCast(m), .d = @intCast(d) };
}

/// A date-formatted serial as ISO text, or null to keep the stored number.
pub fn formatSerial(buf: *[32]u8, raw: []const u8, kind: DateKind, date1904: bool) ?[]const u8 {
    const serial = std.fmt.parseFloat(f64, raw) catch return null;
    if (!(serial >= 0 and serial < 2958466)) return null;
    var whole = @floor(serial);
    var seconds = @round((serial - whole) * 86400);
    if (seconds >= 86400) {
        whole += 1;
        seconds -= 86400;
    }
    const day: i64 = @intFromFloat(whole);
    const s: u32 = @intFromFloat(seconds);
    var w = std.Io.Writer.fixed(buf);
    const show_date = kind == .date or kind == .datetime or (kind == .time and day != 0);
    if (show_date) {
        if (!date1904 and day == 0) return null; // Excel's 1900-01-00
        if (!date1904 and day == 60) {
            w.print("1900-02-29", .{}) catch return null;
        } else {
            // The 1900 system counts a nonexistent 1900-02-29.
            const unix = if (date1904) day - 24107 else if (day < 60) day + 1 - 25569 else day - 25569;
            const c = civil(unix);
            w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u64, @intCast(c.y)), c.m, c.d }) catch return null;
        }
    }
    if (kind != .date) {
        if (show_date) w.writeByte(' ') catch return null;
        w.print("{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60 }) catch return null;
        if (s % 60 != 0) w.print(":{d:0>2}", .{s % 60}) catch return null;
    }
    return w.buffered();
}

/// A rectangle of rows and columns, 1-based and inclusive.
pub const Area = struct {
    r1: u32 = 1,
    r2: u32 = max_rows,
    c1: u32 = 1,
    c2: u32 = max_columns,

    pub fn hasRow(self: Area, r: u32) bool {
        return r >= self.r1 and r <= self.r2;
    }
    pub fn hasColumn(self: Area, c: u32) bool {
        return c >= self.c1 and c <= self.c2;
    }
    fn overlapsColumns(self: Area, other: Area) bool {
        return self.c1 <= other.c2 and other.c1 <= self.c2;
    }
};

const End = struct { column: ?u32 = null, row: ?u32 = null };
fn parseEnd(text: []const u8) !End {
    var i: usize = 0;
    var end: End = .{};
    if (i < text.len and text[i] == '$') i += 1;
    var column: u32 = 0;
    const letters = i;
    while (i < text.len and std.ascii.isAlphabetic(text[i])) : (i += 1) {
        column = column * 26 + std.ascii.toUpper(text[i]) - 'A' + 1;
        if (column > max_columns) return error.InvalidRange;
    }
    if (i > letters) end.column = column;
    if (i < text.len and text[i] == '$') i += 1;
    if (i < text.len) {
        const row = std.fmt.parseUnsigned(u32, text[i..], 10) catch return error.InvalidRange;
        if (row == 0 or row > max_rows) return error.InvalidRange;
        end.row = row;
    }
    if (end.column == null and end.row == null) return error.InvalidRange;
    return end;
}

/// `A1`, `A1:L40`, `3`, `3:40`, `B` or `B:D`; both ends take the same form.
pub fn parseArea(text: []const u8) !Area {
    const colon = std.mem.indexOfScalar(u8, text, ':');
    const first = try parseEnd(if (colon) |c| text[0..c] else text);
    const last = if (colon) |c| try parseEnd(text[c + 1 ..]) else first;
    if ((first.column == null) != (last.column == null) or (first.row == null) != (last.row == null)) return error.InvalidRange;
    var area: Area = .{};
    if (first.row) |r| {
        area.r1 = r;
        area.r2 = last.row.?;
    }
    if (first.column) |c| {
        area.c1 = c;
        area.c2 = last.column.?;
    }
    if (area.r1 > area.r2 or area.c1 > area.c2) return error.InvalidRange;
    return area;
}

pub fn columnName(buf: *[3]u8, column: u32) []const u8 {
    var pos: usize = buf.len;
    var col = column;
    while (col != 0) {
        pos -= 1;
        buf[pos] = 'A' + @as(u8, @intCast((col - 1) % 26));
        col = (col - 1) / 26;
    }
    return buf[pos..];
}

fn writeArea(out: *std.ArrayList(u8), a: Allocator, area: Area) !void {
    var buf: [3]u8 = undefined;
    try out.print(a, "\"{s}{d}", .{ columnName(&buf, area.c1), area.r1 });
    if (area.r1 != area.r2 or area.c1 != area.c2) try out.print(a, ":{s}{d}", .{ columnName(&buf, area.c2), area.r2 });
    try out.append(a, '"');
}

/// What a first page reports for one sheet.
pub const Summary = struct {
    rows: u32 = 0,
    used: ?Area = null,
    /// Rows with content that are hidden.
    hidden_rows: u32 = 0,
};

/// At most this many hidden column ranges are listed in an overview.
pub const max_listed_hidden_columns = 16;

/// Writes `,"hiddenColumns":[…]` for the hidden columns inside `used`.
pub fn writeHiddenColumns(out: *std.ArrayList(u8), a: Allocator, hidden: []const Area, used: Area) !void {
    var listed: usize = 0;
    var truncated = false;
    for (hidden) |h| {
        if (!h.overlapsColumns(used)) continue;
        if (listed == max_listed_hidden_columns) {
            truncated = true;
            break;
        }
        try out.appendSlice(a, if (listed == 0) ",\"hiddenColumns\":[" else ",");
        var first: [3]u8 = undefined;
        var last: [3]u8 = undefined;
        const c1 = @max(h.c1, used.c1);
        const c2 = @min(h.c2, used.c2);
        if (c1 == c2) try out.print(a, "\"{s}\"", .{columnName(&first, c1)}) else try out.print(a, "\"{s}:{s}\"", .{ columnName(&first, c1), columnName(&last, c2) });
        listed += 1;
    }
    if (listed != 0) try out.append(a, ']');
    if (truncated) try out.appendSlice(a, ",\"hiddenColumnsTruncated\":true");
}

fn on(value: ?[]const u8) bool {
    const v = value orelse return false;
    return eq(u8, v, "1") or eq(u8, v, "true");
}

const Shared = struct { ref: []const u8, formula: []const u8, fragment: ?[]const u8 = null };

pub const Cell = struct {
    column: u32,
    value: []const u8,
    formula: ?[]const u8 = null,
    shared: ?u32 = null,
};

pub const Filter = struct {
    area: Area = .{},
    find: ?[]const u8 = null,
};

/// The block of one sheet on this page: its name, the merged and shared
/// formula ranges that touch its rows, and the rows themselves. A delimited
/// text file's only table has no name.
const Block = struct {
    /// The name as JSON, or empty for a table without one.
    name: []const u8,
    merged: std.ArrayList([]const u8) = .empty,
    shared: std.ArrayList([]const u8) = .empty,
    rows: std.ArrayList([]const u8) = .empty,
    merged_bytes: usize = 0,
    shared_bytes: usize = 0,
    rows_bytes: usize = 0,

    fn listSize(count: usize, bytes: usize, key: usize) usize {
        return if (count == 0) 0 else key + bytes + count - 1 + 1;
    }
    fn size(b: *const Block, extra_merged: usize, extra_merged_bytes: usize, extra_shared: usize, extra_shared_bytes: usize, row_bytes: usize) usize {
        const rows = b.rows.items.len + 1;
        // Without a name, the first list has no comma before it; only rows
        // are listed then.
        const head = if (b.name.len == 0) "{".len - ",".len else "{\"sheet\":".len + b.name.len;
        return head +
            listSize(b.merged.items.len + extra_merged, b.merged_bytes + extra_merged_bytes, ",\"merged\":[".len) +
            listSize(b.shared.items.len + extra_shared, b.shared_bytes + extra_shared_bytes, ",\"sharedFormulas\":[".len) +
            ",\"rows\":[".len + b.rows_bytes + row_bytes + rows - 1 + "]}".len;
    }
    fn render(b: *const Block, a: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.append(a, '{');
        if (b.name.len != 0) {
            try out.appendSlice(a, "\"sheet\":");
            try out.appendSlice(a, b.name);
        }
        inline for (.{ .{ "merged", &b.merged }, .{ "sharedFormulas", &b.shared }, .{ "rows", &b.rows } }) |list| {
            if (list[1].items.len != 0) {
                if (out.items.len != 1) try out.append(a, ',');
                try out.appendSlice(a, "\"" ++ list[0] ++ "\":[");
                for (list[1].items, 0..) |item, i| {
                    if (i != 0) try out.append(a, ',');
                    try out.appendSlice(a, item);
                }
                try out.append(a, ']');
            }
        }
        try out.append(a, '}');
        return out.items;
    }
};

pub const Mode = enum { scan, content };

/// One worksheet. In `.scan` it collects merged ranges and, when asked, the
/// used range. In `.content` it renders the selected rows onto the page.
pub const Sheet = struct {
    a: Allocator,
    mode: Mode,
    strings: *const Strings,
    styles: *const Styles,
    date1904: bool,
    summarize: bool = false,
    summary: Summary = .{},
    merges: std.ArrayList(Area) = .empty,

    // Content only.
    page: ?*Page = null,
    index: u32 = 0,
    name_json: []const u8 = "",
    filter: Filter = .{},
    origins: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    valued: []bool = &.{},
    shared: std.AutoHashMapUnmanaged(u32, Shared) = .empty,
    block: ?Block = null,
    merged_in_block: []bool = &.{},
    shared_in_block: std.AutoHashMapUnmanaged(u32, void) = .empty,
    used_shared: bool = false,

    /// Column ranges the sheet hides, in file order, and the same columns as
    /// a set once the content pass has them.
    hidden_columns: std.ArrayList(Area) = .empty,
    hidden_set: ?std.DynamicBitSetUnmanaged = null,
    row_hidden: bool = false,

    data_depth: ?usize = null,
    cols_depth: ?usize = null,
    row_depth: ?usize = null,
    cell_depth: ?usize = null,
    merge_depth: ?usize = null,
    row: u32 = 0,
    column: u32 = 0,
    kind: [32]u8 = undefined,
    kind_len: usize = 0,
    style: u32 = 0,
    formula: std.ArrayList(u8) = .empty,
    value: std.ArrayList(u8) = .empty,
    has_formula: bool = false,
    shared_si: ?u32 = null,
    shared_ref: ?[]const u8 = null,
    field: enum { none, formula, value } = .none,
    rich: RichText = .{},
    cells: std.ArrayList(Cell) = .empty,
    row_counted: bool = false,
    date_buf: [32]u8 = undefined,

    /// Readies a content pass with the merged ranges a scan found.
    pub fn prepare(s: *Sheet, merges: []const Area) !void {
        s.merges = .empty;
        try s.merges.appendSlice(s.a, merges);
        s.valued = try s.a.alloc(bool, merges.len);
        @memset(s.valued, false);
        s.merged_in_block = try s.a.alloc(bool, merges.len);
        @memset(s.merged_in_block, false);
        for (merges, 0..) |m, i| try s.origins.put(s.a, key(m.r1, m.c1), @intCast(i));
    }

    fn key(r: u32, c: u32) u64 {
        return @as(u64, r) << 16 | c;
    }

    pub fn start(s: *Sheet, el: xml.Element, depth: usize) !void {
        const n = el.name;
        if (depth == 2 and n.is(.sheet, "sheetData")) s.data_depth = depth;
        if (depth == 2 and n.is(.sheet, "mergeCells")) s.merge_depth = depth;
        if (depth == 2 and n.is(.sheet, "cols")) s.cols_depth = depth;
        if (s.cols_depth != null and depth == s.cols_depth.? + 1 and n.is(.sheet, "col") and on(el.attr(.none, "hidden"))) {
            const first = std.fmt.parseUnsigned(u32, el.attr(.none, "min") orelse return error.InvalidDocument, 10) catch return error.InvalidDocument;
            const last = std.fmt.parseUnsigned(u32, el.attr(.none, "max") orelse return error.InvalidDocument, 10) catch return error.InvalidDocument;
            if (first == 0 or first > last or last > max_columns) return error.InvalidDocument;
            const items = s.hidden_columns.items;
            if (items.len != 0 and items[items.len - 1].c2 + 1 == first) {
                items[items.len - 1].c2 = last;
            } else try s.hidden_columns.append(s.a, .{ .c1 = first, .c2 = last });
        }
        if (s.mode == .scan and s.merge_depth != null and depth == s.merge_depth.? + 1 and n.is(.sheet, "mergeCell")) {
            if (s.merges.items.len == max_merges) return error.SizeLimit;
            const area = parseArea(el.attr(.none, "ref") orelse return error.InvalidDocument) catch return error.InvalidDocument;
            try s.merges.append(s.a, area);
        }
        if (s.data_depth != null and depth == s.data_depth.? + 1 and n.is(.sheet, "row")) {
            s.row = if (el.attr(.none, "r")) |r| try std.fmt.parseUnsigned(u32, r, 10) else s.row + 1;
            if (s.row == 0 or s.row > max_rows) return error.InvalidDocument;
            s.column = 0;
            s.row_depth = depth;
            s.row_counted = false;
            s.row_hidden = on(el.attr(.none, "hidden"));
            s.cells.clearRetainingCapacity();
        }
        if (s.row_depth != null and depth == s.row_depth.? + 1 and n.is(.sheet, "c")) {
            try s.cellAddress(el.attr(.none, "r"));
            const t = el.attr(.none, "t") orelse "n";
            if (t.len > s.kind.len) return error.InvalidDocument;
            @memcpy(s.kind[0..t.len], t);
            s.kind_len = t.len;
            s.style = std.fmt.parseUnsigned(u32, el.attr(.none, "s") orelse "0", 10) catch return error.InvalidDocument;
            s.cell_depth = depth;
            s.has_formula = false;
            s.shared_si = null;
            s.shared_ref = null;
            s.formula.clearRetainingCapacity();
            s.value.clearRetainingCapacity();
        }
        const cell = s.cell_depth orelse return;
        if (depth == cell + 1 and n.is(.sheet, "f")) {
            s.field = .formula;
            s.has_formula = true;
            if (eq(u8, el.attr(.none, "t") orelse "", "shared")) {
                s.shared_si = std.fmt.parseUnsigned(u32, el.attr(.none, "si") orelse return error.InvalidDocument, 10) catch return error.InvalidDocument;
                if (el.attr(.none, "ref")) |ref| s.shared_ref = try s.a.dupe(u8, ref);
            }
        }
        if (depth == cell + 1 and n.is(.sheet, "v")) s.field = .value;
        if (s.is("inlineStr")) s.rich.start(n, depth);
    }

    fn is(s: *const Sheet, kind: []const u8) bool {
        return eq(u8, s.kind[0..s.kind_len], kind);
    }

    fn cellAddress(s: *Sheet, reference: ?[]const u8) !void {
        if (reference) |address| {
            if (address.len > 10) return error.InvalidDocument;
            s.column = 0;
            var i: usize = 0;
            while (i < address.len and std.ascii.isUpper(address[i])) : (i += 1) {
                s.column = s.column * 26 + address[i] - 'A' + 1;
                if (s.column > max_columns) return error.InvalidDocument;
            }
            if (s.column == 0 or try std.fmt.parseUnsigned(u32, address[i..], 10) != s.row) return error.InvalidDocument;
        } else {
            s.column += 1;
            if (s.column > max_columns) return error.InvalidDocument;
        }
    }

    pub fn text(s: *Sheet, data: []const u8, depth: usize) !void {
        const cell = s.cell_depth orelse return;
        if (depth == cell + 1 and s.field == .formula) {
            try s.formula.appendSlice(s.a, data);
        } else if ((depth == cell + 1 and s.field == .value) or s.rich.run == depth) {
            try s.value.appendSlice(s.a, data);
        }
    }

    fn rendered(s: *Sheet) ![]const u8 {
        const raw = s.value.items;
        if (s.is("s")) return if (raw.len == 0) "" else s.strings.get(raw);
        if (s.is("b")) return if (eq(u8, raw, "1")) "TRUE" else if (eq(u8, raw, "0")) "FALSE" else raw;
        if (s.is("n")) {
            const kind = s.styles.of(s.style);
            if (kind != .none and raw.len != 0) if (formatSerial(&s.date_buf, raw, kind, s.date1904)) |date| return date;
        }
        return raw;
    }

    pub fn end(s: *Sheet, _: xml.Name, depth: usize) !void {
        s.rich.end(depth);
        if (s.cell_depth) |cell| {
            if (depth == cell + 1) s.field = .none;
            if (depth == cell) {
                s.cell_depth = null;
                try s.endCell();
            }
        }
        if (s.row_depth == depth) {
            s.row_depth = null;
            if (s.mode == .content) try s.endRow();
        }
        if (s.data_depth == depth) s.data_depth = null;
        if (s.merge_depth == depth) s.merge_depth = null;
        if (s.cols_depth == depth) s.cols_depth = null;
    }

    fn columnHidden(s: *Sheet, column: u32) !bool {
        if (s.hidden_columns.items.len == 0) return false;
        const set = s.hidden_set orelse blk: {
            var set = try std.DynamicBitSetUnmanaged.initEmpty(s.a, max_columns + 1);
            for (s.hidden_columns.items) |h| set.setRangeValue(.{ .start = h.c1, .end = h.c2 + 1 }, true);
            s.hidden_set = set;
            break :blk set;
        };
        return set.isSet(column);
    }

    /// One record of a delimited text file, numbered as its row: its
    /// non-empty fields become cells in column order.
    pub fn addRecord(s: *Sheet, row: u32, fields: []const []const u8) !void {
        s.row = row;
        s.cells.clearRetainingCapacity();
        for (fields, 1..) |value, column| {
            if (value.len == 0 or !s.filter.area.hasColumn(@intCast(column))) continue;
            try s.cells.append(s.a, .{ .column = @intCast(column), .value = value });
        }
        try s.endRow();
    }

    fn endCell(s: *Sheet) !void {
        // A shared formula's followers carry no text of their own; its
        // range and text are listed once with the block instead.
        if (s.mode == .scan and !s.summarize) return;
        const own_formula = s.has_formula and s.formula.items.len != 0;
        const value = try s.rendered();
        if (value.len == 0 and !own_formula) return;
        if (s.mode == .scan) {
            const used = &s.summary.used;
            if (used.*) |*area| {
                area.c1 = @min(area.c1, s.column);
                area.c2 = @max(area.c2, s.column);
                area.r2 = s.row;
            } else used.* = .{ .r1 = s.row, .r2 = s.row, .c1 = s.column, .c2 = s.column };
            if (!s.row_counted) {
                s.summary.rows += 1;
                if (s.row_hidden) s.summary.hidden_rows += 1;
            }
            s.row_counted = true;
            return;
        }
        if (s.origins.get(key(s.row, s.column))) |i| s.valued[i] = true;
        if (s.shared_si) |si| if (own_formula and s.shared_ref != null) {
            try s.shared.put(s.a, si, .{ .ref = s.shared_ref.?, .formula = try s.a.dupe(u8, s.formula.items) });
        };
        if (!s.filter.area.hasColumn(s.column)) return;
        try s.cells.append(s.a, .{
            .column = s.column,
            .value = try s.a.dupe(u8, value),
            .formula = if (own_formula) try s.a.dupe(u8, s.formula.items) else null,
            .shared = if (own_formula) null else s.shared_si,
        });
    }

    fn endRow(s: *Sheet) !void {
        const page = s.page.?;
        const resume_at = page.start;
        const resuming = s.index == resume_at.part and s.row == resume_at.unit;
        if (s.index == resume_at.part and s.row < resume_at.unit) return;
        if (!s.filter.area.hasRow(s.row) or s.cells.items.len == 0) return;
        if (s.filter.find) |needle| {
            for (s.cells.items) |c| {
                if (pages.containsFold(c.value, needle)) break;
            } else return;
        }
        var cells = s.cells.items;
        var offset: usize = 0;
        if (resuming) {
            while (cells.len != 0 and cells[0].column < resume_at.piece) cells = cells[1..];
            if (cells.len != 0 and cells[0].column == resume_at.piece) {
                offset = resume_at.offset;
                if (offset > cells[0].value.len) return error.InvalidCursor;
            }
            if (cells.len == 0) return;
        }
        if (!page.unitAllowed()) return page.stop(.{ .part = s.index, .unit = s.row });
        try s.addRow(cells, offset);
    }

    fn cellFragment(s: *Sheet, out: *std.ArrayList(u8), c: Cell, offset: usize, upto: usize) !void {
        var buf: [3]u8 = undefined;
        try out.print(s.a, ",\"{s}\":", .{columnName(&buf, c.column)});
        const whole = offset == 0 and upto == c.value.len;
        const hidden = try s.columnHidden(c.column);
        if (whole and c.formula == null and !hidden) return pages.writeString(out, s.a, c.value);
        try out.append(s.a, '{');
        var first = true;
        if (offset == 0 and c.formula != null) {
            try out.appendSlice(s.a, "\"f\":");
            try pages.writeString(out, s.a, c.formula.?);
            first = false;
        }
        // A part of a value always names its text, even when empty, so the
        // size of a part grows exactly by its escaped text.
        if (!whole or c.value.len != 0) {
            if (!first) try out.append(s.a, ',');
            try out.appendSlice(s.a, "\"v\":");
            try pages.writeString(out, s.a, c.value[offset..upto]);
            first = false;
        }
        if (hidden) try out.appendSlice(s.a, if (first) "\"hidden\":true" else ",\"hidden\":true");
        if (!whole) try out.print(s.a, ",\"offset\":{d}", .{offset});
        if (upto < c.value.len) try out.appendSlice(s.a, ",\"continued\":true");
        try out.append(s.a, '}');
    }

    /// Bytes this row adds to the block for merged and shared formula ranges
    /// it introduces, and how many of each.
    const Lists = struct { merged: usize = 0, merged_bytes: usize = 0, shared: usize = 0, shared_bytes: usize = 0 };

    fn rowLists(s: *Sheet, cells: []const Cell, commit: bool) !Lists {
        var lists: Lists = .{};
        for (s.merges.items, 0..) |m, i| {
            if (s.merged_in_block[i] or !s.valued[i] or !m.hasRow(s.row) or !m.overlapsColumns(s.filter.area)) continue;
            var out: std.ArrayList(u8) = .empty;
            try writeArea(&out, s.a, m);
            lists.merged += 1;
            lists.merged_bytes += out.items.len;
            if (commit) {
                s.merged_in_block[i] = true;
                try s.block.?.merged.append(s.a, out.items);
                s.block.?.merged_bytes += out.items.len;
            }
        }
        for (cells) |c| {
            const si = c.shared orelse continue;
            if (s.shared_in_block.contains(si)) continue;
            const shared = s.shared.getPtr(si) orelse continue;
            if (shared.fragment == null) {
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(s.a, "{\"ref\":");
                try pages.writeString(&out, s.a, shared.ref);
                try out.appendSlice(s.a, ",\"f\":");
                try pages.writeString(&out, s.a, shared.formula);
                try out.append(s.a, '}');
                shared.fragment = out.items;
            }
            lists.shared += 1;
            lists.shared_bytes += shared.fragment.?.len;
            if (commit) {
                try s.shared_in_block.put(s.a, si, {});
                try s.block.?.shared.append(s.a, shared.fragment.?);
                s.block.?.shared_bytes += shared.fragment.?.len;
                s.used_shared = true;
            }
        }
        return lists;
    }

    fn rowFragment(s: *Sheet, cells: []const Cell, first_offset: usize, last_end: ?usize, continued: bool) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.print(s.a, "{{\"r\":{d}", .{s.row});
        if (s.row_hidden) try out.appendSlice(s.a, ",\"hidden\":true");
        for (cells, 0..) |c, i| {
            const offset = if (i == 0) first_offset else 0;
            const upto = if (i == cells.len - 1) last_end orelse c.value.len else c.value.len;
            try s.cellFragment(&out, c, offset, upto);
        }
        if (continued) try out.appendSlice(s.a, ",\"continued\":true");
        try out.append(s.a, '}');
        return out.items;
    }

    fn fits(s: *Sheet, lists: Lists, row_bytes: usize) bool {
        const block = &s.block.?;
        return block.size(lists.merged, lists.merged_bytes, lists.shared, lists.shared_bytes, row_bytes) <= s.page.?.room();
    }

    fn addRow(s: *Sheet, cells: []const Cell, offset: usize) !void {
        const page = s.page.?;
        if (s.block == null) s.block = .{ .name = s.name_json };
        const lists = try s.rowLists(cells, false);
        const whole = try s.rowFragment(cells, offset, null, false);
        if (s.fits(lists, whole.len)) return s.commitRow(cells, whole);
        if (page.units != 0) return page.stop(.{ .part = s.index, .unit = s.row });
        // The first row of a page may not fit at all. Cells stay whole when
        // at least one fits; only a cell that cannot fit alone is cut.
        var count: usize = 0;
        while (count < cells.len) : (count += 1) {
            const part = try s.rowFragment(cells[0 .. count + 1], offset, null, true);
            if (!s.fits(lists, part.len)) break;
        }
        if (count != 0) {
            const part = try s.rowFragment(cells[0..count], offset, null, true);
            try s.commitRow(cells[0..count], part);
            return page.stop(.{ .part = s.index, .unit = s.row, .piece = cells[count].column });
        }
        // Room left for the escaped text of the first cell's value.
        const base = try s.rowFragment(cells[0..1], offset, offset, true);
        const room = page.room() -| s.block.?.size(lists.merged, lists.merged_bytes, lists.shared, lists.shared_bytes, base.len);
        const value = cells[0].value;
        const cut = pages.fitEnd(value, offset, room);
        if (cut == offset) return error.SizeLimit;
        const part = try s.rowFragment(cells[0..1], offset, cut, true);
        if (!s.fits(lists, part.len)) return error.SizeLimit;
        try s.commitRow(cells[0..1], part);
        return page.stop(.{ .part = s.index, .unit = s.row, .piece = cells[0].column, .offset = @intCast(cut) });
    }

    fn commitRow(s: *Sheet, cells: []const Cell, fragment: []const u8) !void {
        _ = try s.rowLists(cells, true);
        const block = &s.block.?;
        try block.rows.append(s.a, fragment);
        block.rows_bytes += fragment.len;
        s.page.?.units += 1;
    }

    /// Moves this sheet's block onto the page.
    pub fn finish(s: *Sheet) !void {
        const block = s.block orelse return;
        if (block.rows.items.len == 0) return;
        try s.page.?.push(try block.render(s.a));
        s.block = null;
    }
};

test "custom and built-in number formats classify as dates only when they show one" {
    try std.testing.expectEqual(DateKind.date, classifyFormat("yyyy/m/d"));
    try std.testing.expectEqual(DateKind.date, classifyFormat("[$-804]yyyy\"年\"m\"月\"d\"日\""));
    try std.testing.expectEqual(DateKind.datetime, classifyFormat("yyyy-mm-dd hh:mm"));
    try std.testing.expectEqual(DateKind.time, classifyFormat("mm:ss"));
    try std.testing.expectEqual(DateKind.time, classifyFormat("h:mm AM/PM"));
    try std.testing.expectEqual(DateKind.none, classifyFormat("[h]:mm:ss"));
    try std.testing.expectEqual(DateKind.none, classifyFormat("General"));
    try std.testing.expectEqual(DateKind.none, classifyFormat("0.00E+00"));
    try std.testing.expectEqual(DateKind.none, classifyFormat("#,##0.00_);[Red](#,##0.00)"));
    try std.testing.expectEqual(DateKind.none, classifyFormat("\"days\" 0"));
    try std.testing.expectEqual(DateKind.date, builtinFormat(14));
    try std.testing.expectEqual(DateKind.date, builtinFormat(31));
    try std.testing.expectEqual(DateKind.none, builtinFormat(46));
}

test "serials format in both date systems" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("2025-12-14", formatSerial(&buf, "46005", .date, false).?);
    try std.testing.expectEqualStrings("1900-01-01", formatSerial(&buf, "1", .date, false).?);
    try std.testing.expectEqualStrings("1900-02-28", formatSerial(&buf, "59", .date, false).?);
    try std.testing.expectEqualStrings("1900-02-29", formatSerial(&buf, "60", .date, false).?);
    try std.testing.expectEqualStrings("1900-03-01", formatSerial(&buf, "61", .date, false).?);
    try std.testing.expectEqualStrings("1960-05-17", formatSerial(&buf, "22053", .date, false).?);
    try std.testing.expectEqualStrings("1904-01-01", formatSerial(&buf, "0", .date, true).?);
    try std.testing.expectEqualStrings("2025-12-14 14:30", formatSerial(&buf, "46005.604166666664", .datetime, false).?);
    try std.testing.expectEqualStrings("14:30:15", formatSerial(&buf, "0.6043402777777778", .time, false).?);
    try std.testing.expect(formatSerial(&buf, "0", .date, false) == null);
    try std.testing.expect(formatSerial(&buf, "-1", .date, false) == null);
    try std.testing.expect(formatSerial(&buf, "abc", .date, false) == null);
}

test "areas parse every accepted form and reject mixed ends" {
    try std.testing.expectEqual(Area{ .r1 = 1, .r2 = 40, .c1 = 1, .c2 = 12 }, try parseArea("A1:L40"));
    try std.testing.expectEqual(Area{ .r1 = 2, .r2 = 2, .c1 = 2, .c2 = 2 }, try parseArea("$b$2"));
    try std.testing.expectEqual(Area{ .r1 = 3, .r2 = 40 }, try parseArea("3:40"));
    try std.testing.expectEqual(Area{ .r1 = 3, .r2 = 3 }, try parseArea("3"));
    try std.testing.expectEqual(Area{ .c1 = 2, .c2 = 4 }, try parseArea("B:D"));
    for ([_][]const u8{ "", "A1:3", "B:4", "0", "A0", "L40:A1", "XFE1", "1048577", "A1:B2:C3", "A-1", ":" }) |bad|
        try std.testing.expectError(error.InvalidRange, parseArea(bad));
}
