//! Native, offline extraction of OOXML documents and delimited text. All input
//! comes from an already-authorized open file. No document member is
//! extracted to disk, and no macro a document carries is ever run.
const std = @import("std");
const output = @import("app_output_file");
const tool = @import("metawork_agent_contract").read_office;
const xml = @import("xml.zig");
const pages = @import("page.zig");
const sheets = @import("worksheet.zig");
const paras = @import("paragraphs.zig");
const slides = @import("slides.zig");
const delimited = @import("delimited.zig");
const Page = pages.Page;
const Allocator = std.mem.Allocator;
const Cancel = std.atomic.Value(bool);
const eq = std.mem.eql;

/// What ReadOffice reads, by the path's extension.
const Format = enum {
    docx,
    docm,
    xlsx,
    xlsm,
    pptx,
    pptm,
    csv,
    tsv,

    const Kind = enum { word, excel, powerpoint, table };

    fn of(path: []const u8) ?Format {
        const extension = std.fs.path.extension(path);
        if (extension.len < 2) return null;
        inline for (std.meta.fields(Format)) |f| if (std.ascii.eqlIgnoreCase(extension[1..], f.name)) return @enumFromInt(f.value);
        return null;
    }

    fn kind(f: Format) Kind {
        return switch (f) {
            .docx, .docm => .word,
            .xlsx, .xlsm => .excel,
            .pptx, .pptm => .powerpoint,
            .csv, .tsv => .table,
        };
    }

    /// The main part's content type. Macro-enabled packages declare their
    /// own, and Office opens no other under their extensions.
    fn contentType(f: Format) []const u8 {
        return switch (f) {
            .docx => output.OfficeKind.word.contentType(),
            .xlsx => output.OfficeKind.excel.contentType(),
            .pptx => output.OfficeKind.powerpoint.contentType(),
            .docm => "application/vnd.ms-word.document.macroEnabled.main+xml",
            .xlsm => "application/vnd.ms-excel.sheet.macroEnabled.main+xml",
            .pptm => "application/vnd.ms-powerpoint.presentation.macroEnabled.main+xml",
            .csv, .tsv => unreachable,
        };
    }
};

/// A compound file: how Office stores a password-protected document, under
/// its usual extension, and how the legacy binary formats are stored.
const compound_file_signature = [_]u8{ 0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1 };

pub fn read(io: std.Io, allocator: Allocator, file: std.Io.File, args: tool.Arguments, key: [32]u8, cancel: *const Cancel) tool.Outcome {
    const page = extract(io, allocator, file, args, key, cancel) catch |err| return .{ .failed = switch (err) {
        error.InvalidArguments, error.InvalidRange => .invalid_arguments,
        error.UnsupportedFormat => .unsupported_format,
        error.ZipEncryptionUnsupported, error.Encrypted => .encrypted,
        error.SizeLimit => .size_limit,
        error.NotFound => .not_found,
        error.InvalidCursor => .invalid_cursor,
        error.SourceChanged => .source_changed,
        error.OutOfMemory => .out_of_memory,
        error.Cancelled => .cancelled,
        error.ReadFailed => .read_failed,
        else => .invalid_document,
    } };
    return .{ .page = page };
}

const Parts = struct {
    a: Allocator,
    reader: *std.Io.File.Reader,
    cancel: *const Cancel,
    directory: std.zip.Iterator,
    index: std.StringHashMapUnmanaged(std.zip.Iterator.Entry) = .empty,
    compressed_left: u64 = 100_000_000,
    bytes_left: u64 = 64 * 1024 * 1024,

    fn indexDirectory(p: *Parts) !void {
        var iter = p.directory;
        if (iter.cd_record_count > 4096) return error.SizeLimit;
        while (try iter.next()) |entry| {
            if (p.cancel.load(.acquire)) return error.Cancelled;
            if (entry.filename_len == 0 or entry.filename_len > output.max_path_bytes) return error.InvalidDocument;
            try p.reader.seekTo(entry.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader));
            const name = try p.a.alloc(u8, entry.filename_len);
            try p.reader.interface.readSliceAll(name);
            const directory_entry = name[name.len - 1] == '/';
            try packagePath(if (directory_entry) name[0 .. name.len - 1] else name);
            _ = try output.officeEntryData(p.reader, entry, name, iter.cd_zip_offset);
            const lower = try std.ascii.allocLowerString(p.a, name);
            const slot = try p.index.getOrPut(p.a, lower);
            if (slot.found_existing) return error.InvalidDocument;
            slot.value_ptr.* = entry;
        }
    }
    fn has(p: *Parts, name: []const u8) !bool {
        return p.index.contains(try std.ascii.allocLowerString(p.a, name));
    }
    /// Whether the package carries a VBA project, wherever it is stored.
    fn macros(p: *const Parts) bool {
        var it = p.index.keyIterator();
        while (it.next()) |name| if (std.mem.endsWith(u8, name.*, "vbaproject.bin")) return true;
        return false;
    }
    fn open(p: *Parts, name: []const u8) !std.zip.Iterator.Entry {
        if (p.cancel.load(.acquire)) return error.Cancelled;
        const entry = p.index.get(try std.ascii.allocLowerString(p.a, name)) orelse return error.InvalidDocument;
        const limit = 16 * 1024 * 1024;
        if (entry.uncompressed_size > limit or entry.compressed_size > limit or entry.uncompressed_size > p.bytes_left or entry.compressed_size > p.compressed_left) return error.SizeLimit;
        p.compressed_left -= entry.compressed_size;
        p.bytes_left -= entry.uncompressed_size;
        try p.reader.seekTo(try output.officeEntryData(p.reader, entry, name, p.directory.cd_zip_offset));
        return entry;
    }

    fn stream(p: *Parts, name: []const u8, sink: anytype) !void {
        const entry = try p.open(name);
        var limited_buf: [4096]u8 = undefined;
        var source = p.reader.interface.limited(.limited64(entry.compressed_size), &limited_buf);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var decoder: std.compress.flate.Decompress = .init(&source.interface, .raw, &window);
        const input = switch (entry.compression_method) {
            .store => &source.interface,
            .deflate => &decoder.reader,
            else => return error.InvalidDocument,
        };
        var remaining = entry.uncompressed_size;
        var crc = std.hash.Crc32.init();
        var buf: [16384]u8 = undefined;
        // Even after the visitor has its page, verify the ZIP member's length
        // and CRC. Only decompression continues, no more XML callbacks run.
        while (remaining > 0) {
            if (p.cancel.load(.acquire)) return error.Cancelled;
            const chunk = buf[0..@min(buf.len, remaining)];
            try input.readSliceAll(chunk);
            remaining -= chunk.len;
            crc.update(chunk);
            try sink.feed(chunk, false);
        }
        _ = input.takeByte() catch |err| switch (err) {
            error.EndOfStream => {
                if (crc.final() != entry.crc32) return error.InvalidDocument;
                return sink.feed("", true);
            },
            else => return err,
        };
        return error.InvalidDocument;
    }
    fn bytes(p: *Parts, name: []const u8) ![]const u8 {
        const Collector = struct {
            a: Allocator,
            data: std.ArrayList(u8) = .empty,
            fn feed(c: *@This(), chunk: []const u8, _: bool) !void {
                try c.data.appendSlice(c.a, chunk);
            }
        };
        var c: Collector = .{ .a = p.a };
        try p.stream(name, &c);
        return c.data.items;
    }
    fn visit(p: *Parts, path: []const u8, ns: xml.Ns, root: []const u8, visitor: anytype) !void {
        var parser = try xml.Stream(@TypeOf(visitor.*)).init(visitor, .{ .ns = ns, .local = root });
        defer parser.deinit();
        try p.stream(path, &parser);
    }
};
fn packagePath(path: []const u8) !void {
    if (path.len == 0 or path.len > output.max_path_bytes or std.mem.indexOfAny(u8, path, "\\:\x00?#") != null or !std.unicode.utf8ValidateSlice(path)) return error.InvalidDocument;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (part.len == 0 or eq(u8, part, ".") or eq(u8, part, "..")) return error.InvalidDocument;
}

fn resolvePart(a: Allocator, source: []const u8, target: []const u8) ![]const u8 {
    if (target.len == 0 or target.len > output.max_path_bytes or std.mem.startsWith(u8, target, "//")) return error.InvalidDocument;
    var result: std.ArrayList(u8) = .empty;
    if (target[0] != '/') if (std.mem.lastIndexOfScalar(u8, source, '/')) |slash| try result.appendSlice(a, source[0..slash]);
    var it = std.mem.splitScalar(u8, if (target[0] == '/') target[1..] else target, '/');
    while (it.next()) |segment| {
        if (eq(u8, segment, ".")) continue;
        if (eq(u8, segment, "..")) {
            if (result.items.len == 0) return error.InvalidDocument;
            result.shrinkRetainingCapacity(std.mem.lastIndexOfScalar(u8, result.items, '/') orelse 0);
        } else {
            try packagePath(segment);
            if (result.items.len != 0) try result.append(a, '/');
            try result.appendSlice(a, segment);
        }
    }
    try packagePath(result.items);
    return result.items;
}
const Relation = struct { kind: []const u8, target: []const u8 };
const Relations = std.StringHashMapUnmanaged(Relation);
const RelationReader = struct {
    a: Allocator,
    source: []const u8,
    rels: Relations = .empty,

    pub fn start(self: *@This(), el: xml.Element, depth: usize) !void {
        if (depth != 2 or !el.name.is(.package_rel, "Relationship")) return;
        const kind = el.attr(.none, "Type") orelse return error.InvalidDocument;
        const local = for ([_][]const u8{
            "http://schemas.openxmlformats.org/officeDocument/2006/relationships/",
            "http://purl.oclc.org/ooxml/officeDocument/relationships/",
        }) |prefix| {
            if (std.mem.startsWith(u8, kind, prefix)) break kind[prefix.len..];
        } else return;
        if (!eq(u8, el.attr(.none, "TargetMode") orelse "Internal", "Internal")) return;
        if (!eq(u8, local, "worksheet") and !eq(u8, local, "chartsheet") and !eq(u8, local, "slide") and !eq(u8, local, "sharedStrings") and !eq(u8, local, "styles") and !eq(u8, local, "notesSlide")) return;
        const key = el.attr(.none, "Id") orelse return error.InvalidDocument;
        if (self.rels.contains(key)) return error.InvalidDocument;
        try self.rels.put(self.a, try self.a.dupe(u8, key), .{ .kind = try self.a.dupe(u8, local), .target = try resolvePart(self.a, self.source, el.attr(.none, "Target") orelse return error.InvalidDocument) });
    }
};

/// The relationships of `source`, or none when it has no relationship part.
fn relations(a: Allocator, parts: *Parts, source: []const u8) !Relations {
    const slash = if (std.mem.lastIndexOfScalar(u8, source, '/')) |i| i + 1 else 0;
    const path = try std.fmt.allocPrint(a, "{s}_rels/{s}.rels", .{ source[0..slash], source[slash..] });
    var rels: RelationReader = .{ .a = a, .source = source };
    if (try parts.has(path)) try parts.visit(path, .package_rel, "Relationships", &rels);
    return rels.rels;
}

fn related(rels: Relations, kind: []const u8) ?[]const u8 {
    var it = rels.valueIterator();
    while (it.next()) |r| if (eq(u8, r.kind, kind)) return r.target;
    return null;
}

const Listing = struct {
    a: Allocator,
    slides: bool,
    rels: Relations,
    parts: std.ArrayList(struct { path: []const u8, name: []const u8, hidden: bool }) = .empty,
    date1904: bool = false,

    pub fn start(self: *@This(), el: xml.Element, depth: usize) !void {
        if (!self.slides and depth == 2 and el.name.is(.sheet, "workbookPr")) {
            const value = el.attr(.none, "date1904") orelse "0";
            self.date1904 = eq(u8, value, "1") or eq(u8, value, "true");
        }
        if (!(if (self.slides) el.name.is(.presentation, "sldId") else el.name.is(.sheet, "sheet"))) return;
        const rel = self.rels.get(el.attr(.rel, "id") orelse return error.InvalidDocument) orelse return error.InvalidDocument;
        if (!self.slides and eq(u8, rel.kind, "chartsheet")) return;
        if (!eq(u8, rel.kind, if (self.slides) "slide" else "worksheet")) return error.InvalidDocument;
        const name = if (self.slides) "" else el.attr(.none, "name") orelse return error.InvalidDocument;
        if (name.len > 256) return error.InvalidDocument;
        const state = el.attr(.none, "state") orelse "visible";
        try self.parts.append(self.a, .{ .path = rel.target, .name = try self.a.dupe(u8, name), .hidden = !eq(u8, state, "visible") });
    }
};

/// What a page says it leaves out or how it shows its content, as fixed text.
const Warning = enum {
    common,
    xlsx,
    shared_formulas,
    docx,
    pptx,
    revisions,
    macros,

    fn text(w: Warning) []const u8 {
        return switch (w) {
            .common => "Text and saved values only. Images and embedded objects are omitted.",
            .xlsx => "Empty cells are skipped. Numbers are returned as stored; cells formatted as dates are shown as dates. A merged range shows its value in its first cell. Comments are omitted.",
            .shared_formulas => "In each sharedFormulas range, the first cell's formula is filled down; the other cells show saved values only.",
            .docx => "Empty paragraphs are skipped. Headers, footers, footnotes, endnotes and comments are omitted.",
            .pptx => "Comments are omitted.",
            .revisions => "The document has tracked changes; its text is shown with all of them accepted.",
            .macros => "The file contains macros, which ReadOffice never runs.",
        };
    }
};

/// A page's warnings, in the order they are added.
const Warnings = struct {
    items: [std.meta.fields(Warning).len]Warning = undefined,
    len: usize = 0,

    fn of(list: []const Warning) Warnings {
        var w: Warnings = .{};
        for (list) |item| w.add(item);
        return w;
    }
    fn add(w: *Warnings, item: Warning) void {
        w.items[w.len] = item;
        w.len += 1;
    }
    fn json(w: *const Warnings, a: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.append(a, '[');
        for (w.items[0..w.len], 0..) |item, i| {
            if (i != 0) try out.append(a, ',');
            try pages.writeString(&out, a, item.text());
        }
        try out.append(a, ']');
        return out.items;
    }
};

/// The envelope around a page's main array, reserved before entries.
const Envelope = struct {
    format: []const u8,
    head: []const u8,
    key: []const u8,
    /// The warnings as JSON. Before the entries it holds the longest set the
    /// page can end with, so the reservation covers whichever it gets.
    warnings: []const u8,

    fn reserved(e: Envelope) usize {
        // {"status":"ok","format":"F",HEAD"KEY":[ ... ],"nextCursor":"…","warnings":[…]}
        return "{\"status\":\"ok\",\"format\":\"\",".len + e.format.len + e.head.len + e.key.len + "\"\":[".len +
            "],\"nextCursor\":\"\"".len + pages.cursor_len + ",\"warnings\":".len + e.warnings.len + "}".len;
    }

    fn write(e: Envelope, allocator: Allocator, page: *const Page, next: ?[pages.cursor_len]u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.print(allocator, "{{\"status\":\"ok\",\"format\":\"{s}\",{s}\"{s}\":[", .{ e.format, e.head, e.key });
        try page.writeEntries(&out, allocator);
        try out.appendSlice(allocator, "],\"nextCursor\":");
        if (next) |token| try out.print(allocator, "\"{s}\"", .{&token}) else try out.appendSlice(allocator, "null");
        try out.print(allocator, ",\"warnings\":{s}}}", .{e.warnings});
        std.debug.assert(out.items.len <= pages.max_response_bytes);
        return out.toOwnedSlice(allocator);
    }
};

const max_overview_entries = 256;
const max_overview_bytes = 8192;

/// What a package's warnings depend on besides its format.
const Package = struct { format: Format, macros: bool };

fn readWorkbook(a: Allocator, parts: *Parts, main: []const u8, args: tool.Arguments, start: pages.Position, package: Package) !Result {
    const slash = if (std.mem.lastIndexOfScalar(u8, main, '/')) |i| i + 1 else 0;
    var rels: RelationReader = .{ .a = a, .source = main };
    try parts.visit(try std.fmt.allocPrint(a, "{s}_rels/{s}.rels", .{ main[0..slash], main[slash..] }), .package_rel, "Relationships", &rels);
    var listing: Listing = .{ .a = a, .slides = false, .rels = rels.rels };
    try parts.visit(main, .sheet, "workbook", &listing);
    var strings: sheets.Strings = .{ .a = a };
    var styles: sheets.Styles = .{ .a = a };
    var it = rels.rels.valueIterator();
    while (it.next()) |r| {
        if (eq(u8, r.kind, "sharedStrings")) try parts.visit(r.target, .sheet, "sst", &strings);
        if (eq(u8, r.kind, "styles")) try parts.visit(r.target, .sheet, "styleSheet", &styles);
    }
    const list = listing.parts.items;
    var selected: ?u32 = null;
    if (args.sheet) |name| {
        for (list, 0..) |part, i| if (eq(u8, part.name, name)) {
            selected = @intCast(i);
            break;
        };
        if (selected == null) for (list, 0..) |part, i| if (std.ascii.eqlIgnoreCase(part.name, name)) {
            selected = @intCast(i);
            break;
        };
        if (selected == null) return error.NotFound;
        if (args.cursor != null and start.part != selected.?) return error.InvalidCursor;
    }
    const filter: sheets.Filter = .{ .area = if (args.range) |range| try sheets.parseArea(range) else .{}, .find = args.find };
    const overview = args.cursor == null and args.sheet == null and args.range == null and args.find == null;

    // A first page lists every sheet, so it scans them all once and keeps
    // their merged ranges for the content pass.
    var head: std.ArrayList(u8) = .empty;
    const merges = try a.alloc(?[]const sheets.Area, list.len);
    @memset(merges, null);
    if (overview) {
        var entries: std.ArrayList(u8) = .empty;
        var truncated = false;
        for (list, 0..) |part, i| {
            var scan: sheets.Sheet = .{ .a = a, .mode = .scan, .summarize = true, .strings = &strings, .styles = &styles, .date1904 = listing.date1904 };
            try parts.visit(part.path, .sheet, "worksheet", &scan);
            merges[i] = scan.merges.items;
            if (truncated) continue;
            var entry: std.ArrayList(u8) = .empty;
            try entry.appendSlice(a, "{\"name\":");
            try pages.writeString(&entry, a, part.name);
            if (scan.summary.used) |used| {
                var range: [32]u8 = undefined;
                var w = std.Io.Writer.fixed(&range);
                try writeAreaText(&w, used);
                try entry.print(a, ",\"range\":\"{s}\"", .{w.buffered()});
            }
            try entry.print(a, ",\"rows\":{d}", .{scan.summary.rows});
            if (scan.summary.hidden_rows != 0) try entry.print(a, ",\"hiddenRows\":{d}", .{scan.summary.hidden_rows});
            if (scan.summary.used) |used| try sheets.writeHiddenColumns(&entry, a, scan.hidden_columns.items, used);
            if (part.hidden) try entry.appendSlice(a, ",\"hidden\":true");
            try entry.append(a, '}');
            if (i >= max_overview_entries or entries.items.len + entry.items.len + 1 > max_overview_bytes) {
                truncated = true;
                continue;
            }
            if (entries.items.len != 0) try entries.append(a, ',');
            try entries.appendSlice(a, entry.items);
        }
        try head.print(a, "\"sheets\":[{s}],", .{entries.items});
        if (truncated) try head.appendSlice(a, "\"sheetsTruncated\":true,");
    }
    // Reserve room for the longer warnings; the shorter set replaces them
    // when no block lists shared formulas.
    var warnings = Warnings.of(&.{ .common, .xlsx });
    if (package.macros) warnings.add(.macros);
    var longest = warnings;
    longest.add(.shared_formulas);
    var env: Envelope = .{ .format = @tagName(package.format), .head = head.items, .key = "blocks", .warnings = try longest.json(a) };
    var page: Page = .{ .a = a, .start = start, .limit = args.limit, .budget = pages.max_response_bytes - env.reserved() };
    var shared = false;
    const first: u32 = selected orelse start.part;
    const last: usize = if (selected) |i| i + 1 else list.len;
    var i: usize = first;
    while (i < last and page.next == null) : (i += 1) {
        const part = list[i];
        const merged = merges[i] orelse blk: {
            var scan: sheets.Sheet = .{ .a = a, .mode = .scan, .strings = &strings, .styles = &styles, .date1904 = listing.date1904 };
            try parts.visit(part.path, .sheet, "worksheet", &scan);
            break :blk scan.merges.items;
        };
        var sheet: sheets.Sheet = .{
            .a = a,
            .mode = .content,
            .strings = &strings,
            .styles = &styles,
            .date1904 = listing.date1904,
            .page = &page,
            .index = @intCast(i),
            .name_json = try pages.stringAlloc(a, part.name),
            .filter = filter,
        };
        try sheet.prepare(merged);
        try parts.visit(part.path, .sheet, "worksheet", &sheet);
        try sheet.finish();
        shared = shared or sheet.used_shared;
    }
    if (!shared) env.warnings = try warnings.json(a);
    return .{ .page = page, .env = env };
}

fn writeAreaText(w: *std.Io.Writer, area: sheets.Area) !void {
    var a: [3]u8 = undefined;
    var b: [3]u8 = undefined;
    try w.print("{s}{d}:{s}{d}", .{ sheets.columnName(&a, area.c1), area.r1, sheets.columnName(&b, area.c2), area.r2 });
}

const Result = struct { page: Page, env: Envelope };

fn readDocument(a: Allocator, parts: *Parts, main: []const u8, args: tool.Arguments, start: pages.Position, package: Package) !Result {
    var styles: paras.Styles = .{ .a = a };
    if (related(try relations(a, parts, main), "styles")) |path| try parts.visit(path, .word, "styles", &styles);
    const filter: paras.Filter = .{ .span = if (args.range) |range| try paras.parseSpan(range) else .{}, .find = args.find };
    var head: std.ArrayList(u8) = .empty;
    // Tracked changes anywhere in the document, when a first page reads it
    // all, or before the end of this page otherwise.
    var revised = false;
    if (args.cursor == null and args.range == null and args.find == null) {
        // A first page carries the outline, so the body is read once more.
        var outline: paras.Outline = .{ .a = a };
        var scan: paras.Document = .{ .a = a, .styles = &styles, .outline = &outline };
        try parts.visit(main, .word, "document", &scan);
        try head.print(a, "\"outline\":{{\"paragraphs\":{d},\"tables\":{d},\"headings\":[{s}]", .{ scan.ordinal, scan.tables, outline.headings.items });
        if (outline.truncated) try head.appendSlice(a, ",\"truncated\":true");
        try head.appendSlice(a, "},");
        revised = scan.revised;
    }
    var warnings = Warnings.of(&.{ .common, .docx });
    var longest = warnings;
    longest.add(.revisions);
    if (package.macros) {
        warnings.add(.macros);
        longest.add(.macros);
    }
    var env: Envelope = .{ .format = @tagName(package.format), .head = head.items, .key = "items", .warnings = try longest.json(a) };
    var page: Page = .{ .a = a, .start = start, .limit = args.limit, .budget = pages.max_response_bytes - env.reserved() };
    var body: paras.Document = .{ .a = a, .styles = &styles, .page = &page, .filter = filter };
    try parts.visit(main, .word, "document", &body);
    env.warnings = try (if (revised or body.revised) longest else warnings).json(a);
    return .{ .page = page, .env = env };
}

fn readPresentation(a: Allocator, parts: *Parts, main: []const u8, args: tool.Arguments, start: pages.Position, package: Package) !Result {
    var listing: Listing = .{ .a = a, .slides = true, .rels = try relations(a, parts, main) };
    try parts.visit(main, .presentation, "presentation", &listing);
    const list = listing.parts.items;
    const span: paras.Span = if (args.range) |range| try paras.parseSpan(range) else .{};
    var head: std.ArrayList(u8) = .empty;
    if (args.cursor == null and args.range == null and args.find == null) try head.print(a, "\"slideCount\":{d},", .{list.len});
    var warnings = Warnings.of(&.{ .common, .pptx });
    if (package.macros) warnings.add(.macros);
    const env: Envelope = .{ .format = @tagName(package.format), .head = head.items, .key = "slides", .warnings = try warnings.json(a) };
    var page: Page = .{ .a = a, .start = start, .limit = args.limit, .budget = pages.max_response_bytes - env.reserved() };
    var i: usize = start.part;
    while (i < list.len and page.next == null) : (i += 1) {
        const number: u32 = @intCast(i + 1);
        if (number < span.first or number > span.last) continue;
        var body: slides.Reader = .{ .a = a };
        try parts.visit(list[i].path, .presentation, "sld", &body);
        var notes: ?[]const u8 = null;
        if (related(try relations(a, parts, list[i].path), "notesSlide")) |path| {
            var reader: slides.Reader = .{ .a = a, .notes = true };
            try parts.visit(path, .presentation, "notes", &reader);
            notes = try reader.joined();
        }
        const slide = try slides.Slide.init(a, number, &body, notes);
        if (args.find) |needle| if (!slide.contains(needle)) continue;
        slide.add(&page, @intCast(i)) catch |err| switch (err) {
            error.PageFull => break,
            else => return err,
        };
    }
    return .{ .page = page, .env = env };
}

/// A delimited text file reads as one sheet without a name: its records are
/// rows, numbered as Excel numbers them, and its fields are cells. Every page
/// names the encoding the file was decoded from.
fn readTable(a: Allocator, reader: *std.Io.File.Reader, cancel: *const Cancel, args: tool.Arguments, start: pages.Position, format: Format) !Result {
    const encoding = try delimited.detect(a, reader, cancel);
    const delimiter: u8 = if (format == .tsv) '\t' else ',';
    var head: std.ArrayList(u8) = .empty;
    try head.print(a, "\"encoding\":\"{s}\",", .{encoding.label()});
    if (args.cursor == null and args.range == null and args.find == null) {
        var survey: Survey = .{};
        try delimited.records(a, reader, cancel, encoding, delimiter, &survey);
        try head.appendSlice(a, "\"sheets\":[{");
        if (survey.used) |used| {
            var range: [32]u8 = undefined;
            var w = std.Io.Writer.fixed(&range);
            try writeAreaText(&w, used);
            try head.print(a, "\"range\":\"{s}\",", .{w.buffered()});
        }
        try head.print(a, "\"rows\":{d}}}],", .{survey.rows});
    }
    const filter: sheets.Filter = .{ .area = if (args.range) |range| try sheets.parseArea(range) else .{}, .find = args.find };
    const env: Envelope = .{ .format = @tagName(format), .head = head.items, .key = "blocks", .warnings = "[]" };
    var page: Page = .{ .a = a, .start = start, .limit = args.limit, .budget = pages.max_response_bytes - env.reserved() };
    var strings: sheets.Strings = .{ .a = a };
    var styles: sheets.Styles = .{ .a = a };
    var sheet: sheets.Sheet = .{ .a = a, .mode = .content, .strings = &strings, .styles = &styles, .date1904 = false, .page = &page, .filter = filter };
    try sheet.prepare(&.{});
    var rows: Rows = .{ .sheet = &sheet };
    delimited.records(a, reader, cancel, encoding, delimiter, &rows) catch |err| switch (err) {
        error.PageFull => {},
        else => return err,
    };
    try sheet.finish();
    return .{ .page = page, .env = env };
}

/// What a first page reports for a delimited text file, as for a sheet.
const Survey = struct {
    rows: u32 = 0,
    used: ?sheets.Area = null,

    pub fn record(s: *Survey, number: u32, fields: []const []const u8) !void {
        if (number > sheets.max_rows) return error.SizeLimit;
        var first: ?u32 = null;
        var last: u32 = 0;
        for (fields, 1..) |value, column| if (value.len != 0) {
            if (first == null) first = @intCast(column);
            last = @intCast(column);
        };
        const c1 = first orelse return;
        s.rows += 1;
        if (s.used) |*used| {
            used.c1 = @min(used.c1, c1);
            used.c2 = @max(used.c2, last);
            used.r2 = number;
        } else s.used = .{ .r1 = number, .r2 = number, .c1 = c1, .c2 = last };
    }
};

const Rows = struct {
    sheet: *sheets.Sheet,

    pub fn record(r: *Rows, number: u32, fields: []const []const u8) !void {
        if (number > sheets.max_rows) return error.SizeLimit;
        try r.sheet.addRecord(number, fields);
    }
};

fn readPackage(a: Allocator, reader: *std.Io.File.Reader, size: u64, cancel: *const Cancel, args: tool.Arguments, start: pages.Position, format: Format) !Result {
    var signature: [compound_file_signature.len]u8 = undefined;
    if (try reader.interface.readSliceShort(&signature) == signature.len and eq(u8, &signature, &compound_file_signature)) return error.Encrypted;
    var parts: Parts = .{ .a = a, .reader = reader, .cancel = cancel, .directory = try std.zip.Iterator.init(reader) };
    if (parts.directory.cd_zip_offset > size or parts.directory.cd_size > size - parts.directory.cd_zip_offset) return error.InvalidDocument;
    try parts.indexDirectory();
    const main = try output.officeMainPart(try parts.bytes("_rels/.rels"));
    const content_type = try output.officeContentType(try parts.bytes("[Content_Types].xml"), main);
    if (!eq(u8, content_type, format.contentType())) return error.UnsupportedFormat;
    const package: Package = .{ .format = format, .macros = parts.macros() };
    return switch (format.kind()) {
        .excel => readWorkbook(a, &parts, main, args, start, package),
        .word => readDocument(a, &parts, main, args, start, package),
        .powerpoint => readPresentation(a, &parts, main, args, start, package),
        .table => unreachable,
    };
}

fn extract(io: std.Io, allocator: Allocator, file: std.Io.File, args: tool.Arguments, key: [32]u8, cancel: *const Cancel) ![]u8 {
    if (!args.valid()) return error.InvalidArguments;
    if (cancel.load(.acquire)) return error.Cancelled;
    const format = Format.of(args.path) orelse return error.UnsupportedFormat;
    const kind = format.kind();
    // A sheet belongs to a workbook, and a cell range to a sheet. A delimited
    // text file is one table, so its cells need no sheet.
    if (args.sheet != null and kind != .excel) return error.InvalidArguments;
    if (args.range != null and kind == .excel and args.sheet == null) return error.InvalidArguments;
    const stat = file.stat(io) catch return error.ReadFailed;
    if (stat.kind != .file or stat.size > 100_000_000) return error.SizeLimit;
    const scope: pages.Scope = .{ .sheet = args.sheet, .range = args.range, .find = args.find, .limit = args.limit };
    const cursor = pages.Cursor.init(key, args.path, stat, scope);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start: pages.Position = if (args.cursor) |token| try cursor.decode(token) else .{};
    var storage: [4096]u8 = undefined;
    var reader = file.reader(io, &storage);
    const result = if (kind == .table)
        try readTable(a, &reader, cancel, args, start, format)
    else
        try readPackage(a, &reader, stat.size, cancel, args, start, format);
    try unchanged(io, file, key, args.path, scope, cursor, cancel);
    return result.env.write(allocator, &result.page, if (result.page.next) |pos| cursor.encode(pos) else null);
}

/// The file must not have changed while it was read.
fn unchanged(io: std.Io, file: std.Io.File, key: [32]u8, path: []const u8, scope: pages.Scope, cursor: pages.Cursor, cancel: *const Cancel) !void {
    const current = file.stat(io) catch return error.ReadFailed;
    if (!eq(u8, &cursor.identity, &pages.Cursor.init(key, path, current, scope).identity)) return error.SourceChanged;
    if (cancel.load(.acquire)) return error.Cancelled;
}

test {
    _ = pages;
    _ = sheets;
    _ = paras;
    _ = delimited;
    _ = xml;
    _ = @import("reader_test.zig");
}
