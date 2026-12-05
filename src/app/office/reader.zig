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
        if (!eq(u8, local, "worksheet") and !eq(u8, local, "chartsheet") and !eq(u8, local, "slide") and !eq(u8, local, "sharedStrings")) return;
        const key = el.attr(.none, "Id") orelse return error.InvalidDocument;
        if (self.rels.contains(key)) return error.InvalidDocument;
        try self.rels.put(self.a, try self.a.dupe(u8, key), .{ .kind = try self.a.dupe(u8, local), .target = try resolvePart(self.a, self.source, el.attr(.none, "Target") orelse return error.InvalidDocument) });
    }
};

const Listing = struct {
    a: Allocator,
    slides: bool,
    rels: Relations,
    parts: std.ArrayList(struct { path: []const u8, name: []const u8 }) = .empty,

    pub fn start(self: *@This(), el: xml.Element, _: usize) !void {
        if (!(if (self.slides) el.name.is(.presentation, "sldId") else el.name.is(.sheet, "sheet"))) return;
        const rel = self.rels.get(el.attr(.rel, "id") orelse return error.InvalidDocument) orelse return error.InvalidDocument;
        if (!self.slides and eq(u8, rel.kind, "chartsheet")) return;
        if (!eq(u8, rel.kind, if (self.slides) "slide" else "worksheet")) return error.InvalidDocument;
        const name = if (self.slides) "" else el.attr(.none, "name") orelse return error.InvalidDocument;
        if (name.len > 256) return error.InvalidDocument;
        try self.parts.append(self.a, .{ .path = rel.target, .name = try self.a.dupe(u8, name) });
    }
};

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
    const paras = @import("paragraphs.zig");
    const sheets = @import("worksheet.zig");
    switch (kind) {
        .word => {
            var body = paras.Paragraphs.init(a, &page, null);
            try parts.visit(main, .word, "document", &body);
        },
        .powerpoint, .excel => {
            const slides = kind == .powerpoint;
            const start = if (std.mem.lastIndexOfScalar(u8, main, '/')) |i| i + 1 else 0;
            var rels: RelationReader = .{ .a = a, .source = main };
            try parts.visit(try std.fmt.allocPrint(a, "{s}_rels/{s}.rels", .{ main[0..start], main[start..] }), .package_rel, "Relationships", &rels);
            var listing: Listing = .{ .a = a, .slides = slides, .rels = rels.rels };
            try parts.visit(main, if (slides) .presentation else .sheet, if (slides) "presentation" else "workbook", &listing);
            var strings: sheets.Strings = .{ .a = a };
            if (!slides) {
                var it = rels.rels.valueIterator();
                while (it.next()) |r| if (eq(u8, r.kind, "sharedStrings")) {
                    try parts.visit(r.target, .sheet, "sst", &strings);
                };
            }
            for (listing.parts.items, 0..) |part, i| {
                if (page.next != null) break;
                if (slides) {
                    var body = paras.Paragraphs.init(a, &page, i + 1);
                    try parts.visit(part.path, .presentation, "sld", &body);
                } else {
                    var sheet: sheets.Worksheet = .{ .a = a, .page = &page, .sheet = part.name, .strings = &strings };
                    try parts.visit(part.path, .sheet, "worksheet", &sheet);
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
    const scope = switch (kind) {
        .word => "Headers, footers, footnotes, endnotes and comments are omitted.",
        .excel => "Dates and numbers are returned as stored. Comments are omitted.",
        .powerpoint => "Speaker notes and comments are omitted.",
    };
    // Keep null nextCursor explicit while omitting unused per-format item fields.
    const items = try std.json.Stringify.valueAlloc(a, page.items.items, .{ .emit_null_optional_fields = false });
    const response = try std.fmt.allocPrint(allocator, "{{\"status\":\"ok\",\"format\":\"{s}\",\"items\":{s},\"nextCursor\":{s},\"warnings\":[\"Text and stored values only. Images and embedded objects are omitted.\",\"{s}\"]}}", .{ format, items, if (next) |token| try std.json.Stringify.valueAlloc(a, @as([]const u8, &token), .{}) else "null", scope });
    std.debug.assert(response.len <= 32768);
    return response;
}

fn fixtures() !std.Io.Dir {
    const path = try std.process.Environ.getAlloc(std.testing.environ, std.testing.allocator, "METAWORK_READ_OFFICE_FIXTURES");
    defer std.testing.allocator.free(path);
    return std.Io.Dir.openDirAbsolute(std.testing.io, path, .{});
}

const TestPage = struct {
    items: []const struct { address: []const u8, text: []const u8 },
    nextCursor: ?[]const u8,
};

fn expectCells(a: Allocator, file: std.Io.File, args: tool.Arguments, key: [32]u8, cells: []const [2][]const u8) !?[]const u8 {
    const result = read(std.testing.io, a, file, args, key, &.init(false));
    try std.testing.expect(result == .page);
    const page = try std.json.parseFromSliceLeaky(TestPage, a, result.page, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(cells.len, page.items.len);
    for (cells, page.items) |expected, item| {
        try std.testing.expectEqualStrings(expected[0], item.address);
        try std.testing.expectEqualStrings(expected[1], item.text);
    }
    return page.nextCursor;
}

test "ReadOffice reads a dense 5000 by 20 worksheet before and after the cursor" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var dir = try fixtures();
    defer dir.close(io);
    const file = try dir.openFile(io, "dense.xlsx", .{});
    defer file.close(io);
    const key: [32]u8 = @splat(19);
    var args: tool.Arguments = .{ .path = "dense.xlsx", .limit = 2 };
    try std.testing.expect(try expectCells(arena.allocator(), file, args, key, &.{
        .{ "A1", "text-A1" }, .{ "B1", "102" },
    }) != null);
    // Seed the penultimate page to keep this regression linear in sheet size.
    // The actual reader issues the cursor used to reach the last page.
    const near_end = pages.Cursor.init(key, args.path, try file.stat(io)).encode(.{ .item = 99996 });
    args.cursor = &near_end;
    args.cursor = (try expectCells(arena.allocator(), file, args, key, &.{
        .{ "Q5000", "text-Q5000" }, .{ "R5000", "500018" },
    })) orelse return error.MissingCursor;
    try std.testing.expect(try expectCells(arena.allocator(), file, args, key, &.{
        .{ "S5000", "text-S5000" }, .{ "T5000", "500020" },
    }) == null);
}

test "ReadOffice enforces per-part and aggregate decompressed byte limits" {
    const io = std.testing.io;
    var dir = try fixtures();
    defer dir.close(io);
    for ([_][]const u8{ "over-part-limit.xlsx", "over-total-limit.xlsx" }) |name| {
        const file = try dir.openFile(io, name, .{});
        defer file.close(io);
        const result = read(io, std.testing.allocator, file, .{ .path = name }, @splat(17), &.init(false));
        try std.testing.expectEqual(tool.Failure.size_limit, result.failed);
    }
}

test "ReadOffice warnings name the omitted parts and stored number semantics" {
    const io = std.testing.io;
    var dir = try fixtures();
    defer dir.close(io);
    for ([_][2][]const u8{
        .{ "pages.docx", "Headers, footers, footnotes, endnotes and comments are omitted." },
        .{ "pages.xlsx", "Dates and numbers are returned as stored. Comments are omitted." },
        .{ "pages.pptx", "Speaker notes and comments are omitted." },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const file = try dir.openFile(io, case[0], .{});
        defer file.close(io);
        const result = read(io, arena.allocator(), file, .{ .path = case[0], .limit = 1 }, @splat(5), &.init(false));
        try std.testing.expect(result == .page);
        const parsed = try std.json.parseFromSliceLeaky(struct { warnings: []const []const u8 }, arena.allocator(), result.page, .{ .ignore_unknown_fields = true });
        for (parsed.warnings) |warning| {
            if (eq(u8, warning, case[1])) break;
        } else return error.MissingScopeWarning;
    }
}
