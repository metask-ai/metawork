//! A search of one knowledge space: what is asked of the service, and what of
//! its answer the model and the interface read. A question finds passages; an
//! item also finds the whole rows of the space's spreadsheets that hold it.
//!
//! What the service found is cut down to a few thousand characters, most
//! relevant first, and says how much it left out. No row is shown in part.

const std = @import("std");
const service = @import("service.zig");
const CredentialCheck = @import("../knowledge.zig").CredentialCheck;

const Allocator = std.mem.Allocator;

/// What an answer holds, in characters as the model reads them.
const max_characters = 5000;
const max_service_bytes = 2 * 1024 * 1024;

/// Slices are borrowed.
pub const Query = struct {
    space: service.Id,
    /// The space's name, which the answer gives.
    name: []const u8,
    text: []const u8,
    /// What a spreadsheet row must hold.
    item: ?[]const u8,

    pub fn clone(self: Query, arena: Allocator) Allocator.Error!Query {
        return .{
            .space = self.space,
            .name = try arena.dupe(u8, self.name),
            .text = try arena.dupe(u8, self.text),
            .item = if (self.item) |item| try arena.dupe(u8, item) else null,
        };
    }
};

const Passage = struct { file: []const u8, section: ?[]const u8, page: ?i64, text: []const u8, cut: ?bool = null };
const Row = struct { table: []const u8, row: std.json.Value };

/// What the service found.
pub const Found = struct {
    name: []const u8,
    passages: []const Passage,
    /// Null when no item was asked for.
    rows: ?[]const Row,
    /// The rows that hold the item, those the service left out included.
    matched: u64 = 0,
};

/// The service says so, and nothing else, when its search of a space it has
/// not finished organizing is down.
const search_down = "快速检索暂不可用";

pub fn perform(worker: *service.Worker, query: Query) service.Error!Found {
    const answer = try worker.ask(struct {
        results: []const struct {
            text: []const u8,
            source_file: ?[]const u8 = null,
            section_title: ?[]const u8 = null,
            page: ?std.json.Value = null,
        },
        notice: ?[]const u8 = null,
    }, .search, .{
        .method = .post,
        .url = try worker.print(service.origin ++ "/api/v2/kb/{s}/search", .{&query.space}),
        .body = .{ .json = try worker.json(.{ .query = query.text }) },
        .max_bytes = max_service_bytes,
    });
    if (answer.results.len == 0 and std.mem.eql(u8, answer.notice orelse "", search_down)) return worker.fault(.search, error.Unavailable);
    var passages: std.ArrayList(Passage) = .empty;
    for (answer.results) |result| try passages.append(worker.arena, .{
        .file = result.source_file orelse "",
        .section = if (result.section_title) |title| if (title.len != 0) title else null else null,
        .page = if (result.page) |page| if (page == .integer) page.integer else null else null,
        .text = result.text,
    });
    var found: Found = .{ .name = query.name, .passages = passages.items, .rows = null };
    const item = query.item orelse return found;
    // Without the rows the answer would read as if there were none, so this
    // failure is the search's.
    const tables = try worker.ask(struct { results: []const struct {
        name: ?[]const u8 = null,
        rows: []const std.json.Value,
        matched: ?service.Count = null,
    } }, .table_rows, .{
        .url = try worker.print(service.origin ++ "/api/v2/kb/{s}/query-table?item={f}", .{ &query.space, service.Escaped{ .text = item } }),
        .max_bytes = max_service_bytes,
    });
    var rows: std.ArrayList(Row) = .empty;
    for (tables.results) |table| {
        for (table.rows) |row| {
            if (row != .object) return worker.fault(.table_rows, error.InvalidResponse);
            try rows.append(worker.arena, .{ .table = table.name orelse "", .row = row });
        }
        found.matched +|= @max(table.matched orelse 0, table.rows.len);
    }
    found.rows = rows.items;
    return found;
}

/// Writes what fits of `found`. A passage or a row with a key the Host knows
/// is left out, and counts among those left out. `arena` is for scratch.
pub fn write(writer: *std.Io.Writer, arena: Allocator, found: Found, credentials: CredentialCheck) (std.Io.Writer.Error || Allocator.Error)!void {
    var left: usize = max_characters;
    var rows: std.ArrayList([]const u8) = .empty;
    if (found.rows) |all| {
        // The other half stays for the passages.
        var room = left / 2;
        for (all) |row| {
            const text = try std.json.Stringify.valueAlloc(arena, row, .{});
            const size = characters(text);
            if (size > room or try holdsKey(arena, credentials, text)) continue;
            room -= size;
            left -= size;
            try rows.append(arena, text);
        }
    }
    var passages: std.ArrayList([]const u8) = .empty;
    for (found.passages) |passage| {
        var text = try encode(arena, passage);
        if (try holdsKey(arena, credentials, text)) continue;
        var size = characters(text);
        if (size > left) {
            // Only one that is longer than any answer is shown in part.
            if (passages.items.len != 0) break;
            var part = passage;
            part.cut = true;
            part.text = first(part.text, left);
            while (true) {
                text = try encode(arena, part);
                size = characters(text);
                if (size <= left or part.text.len == 0) break;
                part.text = first(part.text, characters(part.text) -| (size - left));
            }
            if (size > left) continue;
        }
        left -= size;
        try passages.append(arena, text);
    }
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("knowledge_base");
    try json.write(found.name);
    try list(&json, "passages", "more_passages", passages.items, found.passages.len);
    if (found.rows != null) try list(&json, "rows", "more_rows", rows.items, found.matched);
    if (found.passages.len == 0 and found.matched == 0) {
        try json.objectField("message");
        try json.write("No passages found in this knowledge base.");
    }
    try json.endObject();
}

fn encode(arena: Allocator, passage: Passage) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, passage, .{ .emit_null_optional_fields = false });
}

fn list(json: *std.json.Stringify, name: []const u8, more: []const u8, items: []const []const u8, total: u64) std.Io.Writer.Error!void {
    try json.objectField(name);
    try json.beginArray();
    for (items) |item| {
        try json.beginWriteRaw();
        try json.writer.writeAll(item);
        json.endWriteRaw();
    }
    try json.endArray();
    if (total <= items.len) return;
    try json.objectField(more);
    try json.write(total - items.len);
}

/// Whether the JSON `text` holds a key the Host knows. JSON puts a backslash
/// before a quote or a backslash, which would hide a key that has one.
fn holdsKey(arena: Allocator, credentials: CredentialCheck, text: []const u8) Allocator.Error!bool {
    const plain = try arena.alloc(u8, text.len);
    defer arena.free(plain);
    var len: usize = 0;
    var at: usize = 0;
    while (at < text.len) : (at += 1) {
        if (text[at] == '\\') at += 1;
        plain[len] = text[at];
        len += 1;
    }
    return credentials.contains(plain[0..len]);
}

/// The service's text was decoded from JSON, so it is UTF-8.
fn characters(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

fn first(text: []const u8, count: usize) []const u8 {
    var end: usize = 0;
    for (0..count) |_| {
        if (end >= text.len) break;
        end += std.unicode.utf8ByteSequenceLength(text[end]) catch 1;
    }
    return text[0..@min(end, text.len)];
}

/// What the model names a space by: the start of its id.
pub fn shortId(id: *const service.Id) []const u8 {
    return id[service.id_prefix.len..][0..8];
}

/// One space a Run may search.
pub const Space = struct {
    id: service.Id,
    name: []const u8,
    /// What it is about, for the model to choose by.
    subject: []const u8,
    /// Who shares it; empty for the user's own.
    shared_by: []const u8,
};

/// The spaces that carry their subject; the rest are only named. They keep the
/// service's order: one by when they changed would alter the prompt, and what
/// it costs, with every upload.
const max_subjects = 20;
const max_subject_characters = 80;
const max_list_bytes = 16 * 1024;

/// One line for each space, as many as fit, and those spaces: no other may be
/// searched. A name with a key the Host knows is no line, and such a subject is
/// left out.
pub fn writeList(writer: *std.Io.Writer, arena: Allocator, spaces: []Space, credentials: CredentialCheck) (std.Io.Writer.Error || Allocator.Error)![]const Space {
    var bytes: usize = 0;
    var written: usize = 0;
    for (spaces) |*space| {
        const about = written < max_subjects;
        const subject = first(space.subject, max_subject_characters);
        const line = try std.json.Stringify.valueAlloc(arena, .{
            .id = shortId(&space.id),
            .name = space.name,
            .subject = if (about and subject.len != 0 and !credentials.contains(space.subject)) subject else @as(?[]const u8, null),
            .shared_by = if (about and space.shared_by.len != 0) space.shared_by else @as(?[]const u8, null),
        }, .{ .emit_null_optional_fields = false });
        if (bytes + line.len + 1 > max_list_bytes or try holdsKey(arena, credentials, line)) continue;
        try writer.print("{s}\n", .{line});
        bytes += line.len + 1;
        spaces[written] = space.*;
        written += 1;
    }
    return spaces[0..written];
}

/// The one space of `spaces` that `kb` names.
pub fn named(spaces: []const Space, kb: []const u8) ?*const Space {
    var match: ?*const Space = null;
    for (spaces) |*space| if (std.mem.eql(u8, shortId(&space.id), kb)) {
        if (match != null) return null;
        match = space;
    };
    return match;
}

const testing = std.testing;
const known = @import("../knowledge.zig").testing;

/// The answer's JSON for what the service says, or the failure.
fn searched(arena: Allocator, answers: []const service.testing.Answer, item: ?[]const u8) ![]const u8 {
    var script: service.testing.Service = .{ .answers = answers };
    var cancellation: std.Io.Event = .unset;
    var worker = service.testing.worker(&script, arena, &cancellation);
    const result = worker.perform(.{ .search = .{ .space = service.parseId(service.testing.own_id).?, .name = "产品资料", .text = "保修多久", .item = item } });
    if (result == .failed) return result.failed;
    var output: std.Io.Writer.Allocating = .init(arena);
    try write(&output.writer, arena, result.found, known.credentials);
    return output.written();
}

const rows_path = "/query-table?item=X%201";
const two_rows = "{\"success\":true,\"data\":{\"results\":[{\"name\":\"报价\",\"matched\":40,\"rows\":[{\"型号\":\"X 1\",\"价格\":\"199\"},{\"型号\":\"X 10\",\"备注\":\"" ++ known.quoted_json ++ "\"}]}]}}";

test "knowledge search: passages and whole rows come with where they are, and what is left out is counted" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // scripts/knowledge-host.test.mjs shows the step from this file.
    try testing.expectEqualStrings(std.mem.trimEnd(u8, @embedFile("search.fixture"), "\r\n"), try searched(arena, &.{
        .{ .path = "/search", .when = "{\"query\":\"保修多久\"}", .body =
        \\{"success":true,"data":{"results":[{"text":"两年","source_file":"手册.pdf","section_title":"保修","page":12,"score":9.1},
        \\{"text":"见 \"手册\"","source_file":"b.md","section_title":"","page":null},{"text":"
        ++ known.key ++ "\",\"source_file\":\"c.md\"}],\"images\":[]}}" },
        .{ .path = rows_path, .body = two_rows },
    }, "X 1"));
    // Nothing found is said so; a search that is down is not that.
    try testing.expectEqualStrings(
        \\{"knowledge_base":"产品资料","passages":[],"message":"No passages found in this knowledge base."}
    , try searched(arena, &.{.{ .path = "/search", .body = "{\"success\":true,\"data\":{\"results\":[]}}" }}, null));
    try testing.expectError(error.Unavailable, searched(arena, &.{.{ .path = "/search", .body = "{\"success\":true,\"data\":{\"results\":[],\"notice\":\"" ++ search_down ++ "\"}}" }}, null));
    // Nor is an answer that is not one, or one whose rows could not be read.
    try testing.expectError(error.InvalidResponse, searched(arena, &.{.{ .path = "/search", .body = "{\"success\":true,\"data\":{\"results\":[{}]}}" }}, null));
    try testing.expectError(error.Unavailable, searched(arena, &.{
        .{ .path = "/search", .body = "{\"success\":true,\"data\":{\"results\":[]}}" },
        .{ .path = rows_path, .status = 502 },
    }, "X 1"));
}

test "knowledge search: an answer stays within its characters, and only a passage longer than it is cut" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var output: std.Io.Writer.Allocating = .init(arena);
    const long: Passage = .{ .file = "a.md", .section = null, .page = null, .text = "资料\n" ** 1000 };
    try write(&output.writer, arena, .{ .name = "n", .passages = &.{ long, long }, .rows = null }, known.credentials);
    try testing.expect(std.mem.indexOf(u8, output.written(), "\"more_passages\":1") != null);
    output.clearRetainingCapacity();
    try write(&output.writer, arena, .{ .name = "n", .passages = &.{.{ .file = "a.md", .section = null, .page = null, .text = "资料\n" ** 4000 }}, .rows = &.{.{ .table = "t", .row = .{ .string = "行" ** 3000 } }}, .matched = 1 }, known.credentials);
    const text = output.written();
    try testing.expect(characters(text) > 4000 and characters(text) < max_characters + 120);
    try testing.expect(std.mem.indexOf(u8, text, "\"cut\":true") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"rows\":[],\"more_rows\":1") != null);
}

test "knowledge search: the list names spaces by a short id, tells of at most twenty and shows no key" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var spaces: [22]Space = undefined;
    for (&spaces, 0..) |*space, index| {
        const id = try std.fmt.allocPrint(arena, "{s}{d:0>8}{s}", .{ service.id_prefix, index, "0" ** 24 });
        space.* = .{ .id = service.parseId(id).?, .name = "资料\n", .subject = "说" ** 100, .shared_by = "" };
    }
    spaces[0].shared_by = "Bo";
    spaces[1].name = known.key;
    spaces[2].subject = known.key;
    var output: std.Io.Writer.Allocating = .init(arena);
    const listed = try writeList(&output.writer, arena, &spaces, known.credentials);
    const text = output.written();
    try testing.expect(std.mem.startsWith(u8, text, "{\"id\":\"00000000\",\"name\":\"资料\\n\",\"subject\":\"" ++ "说" ** 80 ++ "\",\"shared_by\":\"Bo\"}\n{\"id\":\"00000002\",\"name\":\"资料\\n\"}\n"));
    try testing.expect(std.mem.endsWith(u8, text, "{\"id\":\"00000021\",\"name\":\"资料\\n\"}\n"));
    try testing.expect(std.mem.indexOf(u8, text, known.key) == null);
    // Only what is listed may be searched.
    try testing.expect(named(listed, "00000002").? == &listed[1] and named(listed, "00000001") == null);
    spaces[2].id = spaces[1].id;
    try testing.expect(named(listed, "00000002") == null);
}
