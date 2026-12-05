//! Native, offline OOXML extraction. All input comes from an already-authorized
//! open file. No document member is extracted to disk.
const std = @import("std");
const output = @import("app_output_file");
const tool = @import("metawork_agent_contract").read_office;
const xml = @import("xml.zig");
const pages = @import("page.zig");
const Page = pages.Page;
const Allocator = std.mem.Allocator;
const Cancel = std.atomic.Value(bool);
const eq = std.mem.eql;

pub fn read(io: std.Io, allocator: Allocator, file: std.Io.File, args: tool.Arguments, key: [32]u8, cancel: *const Cancel) tool.Outcome {
    const page = extract(io, allocator, file, args, key, cancel) catch |err| return .{ .failed = switch (err) {
        error.InvalidArguments => .invalid_arguments,
        error.UnsupportedFormat => .unsupported_format,
        error.ZipEncryptionUnsupported => .encrypted,
        error.SizeLimit => .size_limit,
        error.InvalidCursor => .invalid_cursor,
        error.SourceChanged => .source_changed,
        error.OutOfMemory => .capacity,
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
    xml_budget: usize = 300_000,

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
    fn bytes(p: *Parts, name: []const u8) ![]const u8 {
        if (p.cancel.load(.acquire)) return error.Cancelled;
        const entry = p.index.get(try std.ascii.allocLowerString(p.a, name)) orelse return error.InvalidDocument;
        const limit = 16 * 1024 * 1024;
        if (entry.uncompressed_size > limit or entry.compressed_size > limit or entry.uncompressed_size > p.bytes_left or entry.compressed_size > p.compressed_left) return error.SizeLimit;
        p.compressed_left -= entry.compressed_size;
        p.bytes_left -= entry.uncompressed_size;
        try p.reader.seekTo(try output.officeEntryData(p.reader, entry, name, p.directory.cd_zip_offset));
        const data = try output.readOfficeXml(p.a, &p.reader.interface, entry);
        if (data.len != entry.uncompressed_size or std.hash.Crc32.hash(data) != entry.crc32) return error.InvalidDocument;
        return data;
    }
    fn nodes(p: *Parts, path: []const u8) ![]xml.Node {
        return xml.parse(p.a, try p.bytes(path), &p.xml_budget, p.cancel);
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
fn relations(p: *Parts, source: []const u8) !Relations {
    const start = if (std.mem.lastIndexOfScalar(u8, source, '/')) |i| i + 1 else 0;
    const path = try std.fmt.allocPrint(p.a, "{s}_rels/{s}.rels", .{ source[0..start], source[start..] });
    const nodes = try p.nodes(path);
    if (!nodes[0].is(.package_rel, "Relationships")) return error.InvalidDocument;
    var rels: Relations = .empty;
    for (nodes) |n| {
        if (n.parent != 0 or !n.is(.package_rel, "Relationship")) continue;
        const kind = n.attr(.none, "Type") orelse return error.InvalidDocument;
        const local = for ([_][]const u8{
            "http://schemas.openxmlformats.org/officeDocument/2006/relationships/",
            "http://purl.oclc.org/ooxml/officeDocument/relationships/",
        }) |prefix| {
            if (std.mem.startsWith(u8, kind, prefix)) break kind[prefix.len..];
        } else continue;
        if (!eq(u8, n.attr(.none, "TargetMode") orelse "Internal", "Internal")) continue;
        if (!eq(u8, local, "worksheet") and !eq(u8, local, "chartsheet") and !eq(u8, local, "slide") and !eq(u8, local, "sharedStrings")) continue;
        const slot = try rels.getOrPut(p.a, n.attr(.none, "Id") orelse return error.InvalidDocument);
        if (slot.found_existing) return error.InvalidDocument;
        slot.value_ptr.* = .{ .kind = local, .target = try resolvePart(p.a, source, n.attr(.none, "Target") orelse return error.InvalidDocument) };
    }
    return rels;
}
fn targetOf(rels: Relations, node: xml.Node, kind: []const u8) ![]const u8 {
    const r = rels.get(node.attr(.rel, "id") orelse return error.InvalidDocument) orelse return error.InvalidDocument;
    if (!eq(u8, r.kind, kind)) return error.InvalidDocument;
    return r.target;
}
fn textOf(a: Allocator, nodes: []const xml.Node, index: usize, ns: xml.Ns) ![]const u8 {
    var value: std.ArrayList(u8) = .empty;
    var i = index + 1;
    while (i < nodes[index].end) : (i += 1) {
        const n = nodes[i];
        // Phonetic runs annotate the cell's display string.
        if (n.is(.sheet, "rPh") or n.is(.word, "del") or n.is(ns, "p") or n.is(.sheet, "c") or n.is(.sheet, "si")) {
            i = n.end - 1;
            continue;
        }
        if (n.is(ns, "t")) try value.appendSlice(a, n.text.items) else if (n.is(ns, "tab")) try value.append(a, '\t') else if (n.is(ns, "br") or n.is(ns, "cr")) try value.append(a, '\n');
    }
    return value.items;
}
fn paragraphs(p: *Parts, nodes: []const xml.Node, slide: ?usize, page: *Page) !void {
    const ns: xml.Ns = if (slide != null) .drawing else .word;
    // Each nested table keeps its own row and column position.
    const Table = struct { id: usize, end: usize, row: usize = 0, column: usize = 0, cell_end: usize = 0 };
    var tables: [64]Table = undefined;
    var depth: usize = 0;
    var table_count: usize = 0;
    var shape: usize = 0;
    var paragraph: usize = 0;
    for (nodes, 0..) |n, i| {
        if (page.next != null) return;
        if (p.cancel.load(.acquire)) return error.Cancelled;
        while (depth > 0 and tables[depth - 1].end <= i) depth -= 1;
        if (n.is(.presentation, "sp") or n.is(.presentation, "graphicFrame")) shape += 1;
        if (n.is(ns, "tbl")) {
            table_count += 1;
            if (depth == tables.len) return error.SizeLimit;
            tables[depth] = .{ .id = table_count, .end = n.end };
            depth += 1;
        }
        const table = if (depth > 0) &tables[depth - 1] else null;
        if (table) |t| {
            if (n.is(ns, "tr")) {
                t.row += 1;
                t.column = 0;
            }
            if (n.is(ns, "tc")) {
                t.column += 1;
                t.cell_end = n.end;
            }
        }
        if (!n.is(ns, "p")) continue;
        paragraph += 1;
        const cell = table != null and i < table.?.cell_end;
        try page.add(.{
            .kind = if (cell) .table_paragraph else if (slide != null) .slide_paragraph else .paragraph,
            .text = try textOf(p.a, nodes, i, ns),
            .paragraph = paragraph,
            .table = if (cell) table.?.id else null,
            .row = if (cell) table.?.row else null,
            .column = if (cell) table.?.column else null,
            .slide = slide,
            .shape = if (slide != null) shape else null,
        });
    }
}
fn worksheet(p: *Parts, nodes: []const xml.Node, sheet: []const u8, strings: []const []const u8, page: *Page) !void {
    if (!nodes[0].is(.sheet, "worksheet")) return error.InvalidDocument;
    var row: u32 = 0;
    var column: u32 = 0;
    for (nodes, 0..) |n, i| {
        if (page.next != null) return;
        if (p.cancel.load(.acquire)) return error.Cancelled;
        const parent = nodes[n.parent orelse continue];
        if (n.is(.sheet, "row") and parent.is(.sheet, "sheetData")) {
            row = if (n.attr(.none, "r")) |r| try std.fmt.parseUnsigned(u32, r, 10) else row + 1;
            if (row == 0 or row > 1048576) return error.InvalidDocument;
            column = 0;
        }
        if (!n.is(.sheet, "c") or !parent.is(.sheet, "row")) continue;
        // Both row and cell references are optional in SpreadsheetML.
        const address = if (n.attr(.none, "r")) |address| explicit: {
            if (address.len > 10) return error.InvalidDocument;
            column = 0;
            var i_letter: usize = 0;
            while (i_letter < address.len and std.ascii.isUpper(address[i_letter])) : (i_letter += 1) {
                column = column * 26 + address[i_letter] - 'A' + 1;
                if (column > 16384) return error.InvalidDocument;
            }
            if (column == 0 or try std.fmt.parseUnsigned(u32, address[i_letter..], 10) != row) return error.InvalidDocument;
            break :explicit address;
        } else implicit: {
            column += 1;
            if (column > 16384 or row == 0) return error.InvalidDocument;
            var letters: [3]u8 = undefined;
            var pos = letters.len;
            var c = column;
            while (c != 0) {
                pos -= 1;
                letters[pos] = 'A' + @as(u8, @intCast((c - 1) % 26));
                c = (c - 1) / 26;
            }
            break :implicit try std.fmt.allocPrint(p.a, "{s}{d}", .{ letters[pos..], row });
        };
        const t = n.attr(.none, "t") orelse "n";
        if (t.len > 32) return error.InvalidDocument;
        var formula: ?[]const u8 = null;
        var value: ?[]const u8 = null;
        for (nodes[i + 1 .. n.end]) |child| {
            if (child.parent != i) continue;
            if (child.is(.sheet, "f")) formula = child.text.items;
            if (child.is(.sheet, "v")) value = child.text.items;
        }
        if (eq(u8, t, "inlineStr")) value = try textOf(p.a, nodes, i, .sheet);
        if (eq(u8, t, "s")) {
            const id = try std.fmt.parseUnsigned(usize, value orelse return error.InvalidDocument, 10);
            if (id >= strings.len) return error.InvalidDocument;
            value = strings[id];
        }
        if (formula != null and value != null and value.?.len == 0 and !eq(u8, t, "str")) value = null;
        if (formula) |f| try page.add(.{ .kind = .formula, .sheet = sheet, .address = address, .text = f, .hasCachedValue = value != null });
        if (value != null or formula == null) try page.add(.{ .kind = if (formula != null) .cached_value else .cell, .sheet = sheet, .address = address, .text = value orelse "", .valueType = t });
    }
}
fn extract(io: std.Io, allocator: Allocator, file: std.Io.File, args: tool.Arguments, key: [32]u8, cancel: *const Cancel) ![]u8 {
    if (!args.valid()) return error.InvalidArguments;
    if (cancel.load(.acquire)) return error.Cancelled;
    const kind = output.OfficeKind.fromPath(args.path) orelse return error.UnsupportedFormat;
    const stat = file.stat(io) catch return error.ReadFailed;
    if (stat.kind != .file or stat.size > 100_000_000) return error.SizeLimit;
    const cursor = pages.Cursor.init(key, args.path, stat);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var page: Page = .{ .allocator = a, .start = if (args.cursor) |token| try cursor.decode(token) else .{}, .limit = args.limit };
    var storage: [4096]u8 = undefined;
    var reader = file.reader(io, &storage);
    var parts: Parts = .{ .a = a, .reader = &reader, .cancel = cancel, .directory = try std.zip.Iterator.init(&reader) };
    if (parts.directory.cd_zip_offset > stat.size or parts.directory.cd_size > stat.size - parts.directory.cd_zip_offset) return error.InvalidDocument;
    try parts.indexDirectory();
    const main = try output.officeMainPart(try parts.bytes("_rels/.rels"));
    const content_type = try output.officeContentType(try parts.bytes("[Content_Types].xml"), main);
    if (!eq(u8, content_type, kind.contentType())) return error.UnsupportedFormat;
    const nodes = try parts.nodes(main);
    switch (kind) {
        .word => {
            if (!nodes[0].is(.word, "document")) return error.InvalidDocument;
            try paragraphs(&parts, nodes, null, &page);
        },
        .powerpoint, .excel => {
            const slides = kind == .powerpoint;
            if (!(if (slides) nodes[0].is(.presentation, "presentation") else nodes[0].is(.sheet, "workbook"))) return error.InvalidDocument;
            const rels = try relations(&parts, main);
            var strings: std.ArrayList([]const u8) = .empty;
            if (!slides) {
                var it = rels.valueIterator();
                while (it.next()) |r| if (eq(u8, r.kind, "sharedStrings")) {
                    const shared = try parts.nodes(r.target);
                    if (!shared[0].is(.sheet, "sst")) return error.InvalidDocument;
                    for (shared, 0..) |n, i| if (n.is(.sheet, "si")) try strings.append(a, try textOf(a, shared, i, .sheet));
                };
            }
            var slide: usize = 0;
            for (nodes) |n| {
                if (page.next != null) break;
                if (slides and n.is(.presentation, "sldId")) {
                    slide += 1;
                    const content = try parts.nodes(try targetOf(rels, n, "slide"));
                    if (!content[0].is(.presentation, "sld")) return error.InvalidDocument;
                    try paragraphs(&parts, content, slide, &page);
                }
                if (!slides and n.is(.sheet, "sheet")) {
                    const name = n.attr(.none, "name") orelse return error.InvalidDocument;
                    if (name.len > 256) return error.InvalidDocument;
                    const r = rels.get(n.attr(.rel, "id") orelse return error.InvalidDocument) orelse return error.InvalidDocument;
                    if (eq(u8, r.kind, "chartsheet")) continue;
                    if (!eq(u8, r.kind, "worksheet")) return error.InvalidDocument;
                    try worksheet(&parts, try parts.nodes(r.target), name, strings.items, &page);
                }
            }
        },
    }
    const current = file.stat(io) catch return error.ReadFailed;
    if (!std.mem.eql(u8, &cursor.identity, &pages.Cursor.init(key, args.path, current).identity)) return error.SourceChanged;
    if (cancel.load(.acquire)) return error.Cancelled;
    const next = if (page.next) |pos| cursor.encode(pos) else null;
    const format = switch (kind) {
        .word => "docx",
        .powerpoint => "pptx",
        .excel => "xlsx",
    };
    // Keep null nextCursor explicit while omitting unused per-format item fields.
    const items = try std.json.Stringify.valueAlloc(a, page.items.items, .{ .emit_null_optional_fields = false });
    const response = try std.fmt.allocPrint(allocator, "{{\"status\":\"ok\",\"format\":\"{s}\",\"items\":{s},\"nextCursor\":{s},\"warnings\":[\"Text and stored values only; images and embedded objects are omitted.\"]}}", .{ format, items, if (next) |token| try std.json.Stringify.valueAlloc(a, @as([]const u8, &token), .{}) else "null" });
    std.debug.assert(response.len <= 32768);
    return response;
}
