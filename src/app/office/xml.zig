//! A bounded view of one OOXML part. Expat resolves namespace declarations,
//! decodes Unicode and character references, and validates nesting.
const std = @import("std");
const Parser = *opaque {};
extern fn XML_ParserCreateNS(?[*:0]const u8, u8) ?Parser;
extern fn XML_ParserFree(Parser) void;
extern fn XML_SetUserData(Parser, *anyopaque) void;
extern fn XML_SetElementHandler(Parser, *const fn (*Builder, [*:0]const u8, [*]const ?[*:0]const u8) callconv(.c) void, *const fn (*Builder, [*:0]const u8) callconv(.c) void) void;
extern fn XML_SetCharacterDataHandler(Parser, *const fn (*Builder, [*]const u8, c_int) callconv(.c) void) void;
extern fn XML_SetStartDoctypeDeclHandler(Parser, *const fn (*Builder, [*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, c_int) callconv(.c) void) void;
extern fn XML_Parse(Parser, [*]const u8, c_int, c_int) c_int;
extern fn XML_StopParser(Parser, u8) c_int;

pub const Ns = enum { none, word, sheet, presentation, drawing, package_rel, rel, other };
const eq = std.mem.eql;
const Name = struct {
    ns: Ns,
    local: []const u8,
    fn decode(raw: []const u8) Name {
        const at = std.mem.indexOfScalar(u8, raw, '|') orelse return .{ .ns = .none, .local = raw };
        const uri = raw[0..at];
        const families = .{
            .{ Ns.word, "wordprocessingml/2006/main", "wordprocessingml/main" },
            .{ Ns.sheet, "spreadsheetml/2006/main", "spreadsheetml/main" },
            .{ Ns.presentation, "presentationml/2006/main", "presentationml/main" },
            .{ Ns.drawing, "drawingml/2006/main", "drawingml/main" },
            .{ Ns.rel, "officeDocument/2006/relationships", "officeDocument/relationships" },
        };
        inline for (families) |family| if (eq(u8, uri, "http://schemas.openxmlformats.org/" ++ family[1]) or eq(u8, uri, "http://purl.oclc.org/ooxml/" ++ family[2])) return .{ .ns = family[0], .local = raw[at + 1 ..] };
        return .{ .ns = if (eq(u8, uri, "http://schemas.openxmlformats.org/package/2006/relationships")) .package_rel else .other, .local = raw[at + 1 ..] };
    }
};
pub const Node = struct {
    name: Name,
    end: usize,
    parent: ?usize,
    attrs: []const Attr,
    text: std.ArrayList(u8) = .empty,

    const Attr = struct { name: Name, value: []const u8 };
    pub fn is(n: Node, ns: Ns, local: []const u8) bool {
        return n.name.ns == ns and eq(u8, n.name.local, local);
    }
    pub fn attr(n: Node, ns: Ns, key: []const u8) ?[]const u8 {
        for (n.attrs) |a| if (a.name.ns == ns and eq(u8, a.name.local, key)) return a.value;
        return null;
    }
};
const Builder = struct {
    a: std.mem.Allocator,
    parser: Parser,
    nodes: std.ArrayList(Node) = .empty,
    top: ?usize = null,
    depth: usize = 0,
    budget: *usize,
    failure: ?anyerror = null,

    fn fail(b: *Builder, err: anyerror) void {
        b.failure = err;
        _ = XML_StopParser(b.parser, 0);
    }
    fn saveName(b: *Builder, name: Name) !Name {
        if (name.local.len > 256) return error.SizeLimit;
        return .{ .ns = name.ns, .local = try b.a.dupe(u8, name.local) };
    }
    fn add(b: *Builder, raw: [*:0]const u8, attrs: [*]const ?[*:0]const u8) !void {
        if (b.depth >= 64 or b.budget.* == 0) return error.SizeLimit;
        b.budget.* -= 1;
        var list: std.ArrayList(Node.Attr) = .empty;
        var i: usize = 0;
        while (attrs[i]) |key| : (i += 2) {
            if (i >= 256 or b.budget.* == 0) return error.SizeLimit;
            b.budget.* -= 1;
            const name = Name.decode(std.mem.span(key));
            if (name.ns != .none and name.ns != .rel) continue;
            try list.append(b.a, .{ .name = try b.saveName(name), .value = try b.a.dupe(u8, std.mem.span(attrs[i + 1].?)) });
        }
        try b.nodes.append(b.a, .{ .name = try b.saveName(Name.decode(std.mem.span(raw))), .end = 0, .parent = b.top, .attrs = list.items });
        b.top = b.nodes.items.len - 1;
        b.depth += 1;
    }
    fn start(b: *Builder, raw: [*:0]const u8, attrs: [*]const ?[*:0]const u8) callconv(.c) void {
        if (b.failure == null) b.add(raw, attrs) catch |e| b.fail(e);
    }
    fn end(b: *Builder, _: [*:0]const u8) callconv(.c) void {
        if (b.failure != null) return;
        const n = &b.nodes.items[b.top.?];
        n.end = b.nodes.items.len;
        b.top = n.parent;
        b.depth -= 1;
    }
    fn data(b: *Builder, raw: [*]const u8, len: c_int) callconv(.c) void {
        if (b.failure != null) return;
        const n = &b.nodes.items[b.top orelse return];
        if (n.is(.word, "t") or n.is(.drawing, "t") or n.is(.sheet, "t") or n.is(.sheet, "f") or n.is(.sheet, "v"))
            n.text.appendSlice(b.a, raw[0..@intCast(len)]) catch |e| b.fail(e);
    }
    fn doctype(b: *Builder, _: [*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, _: c_int) callconv(.c) void {
        b.fail(error.InvalidDocument);
    }
};

pub fn parse(a: std.mem.Allocator, bytes: []const u8, budget: *usize, cancel: *const std.atomic.Value(bool)) ![]Node {
    const parser = XML_ParserCreateNS(null, '|') orelse return error.OutOfMemory;
    defer XML_ParserFree(parser);
    var b: Builder = .{ .a = a, .parser = parser, .budget = budget };
    XML_SetUserData(parser, &b);
    XML_SetElementHandler(parser, Builder.start, Builder.end);
    XML_SetCharacterDataHandler(parser, Builder.data);
    XML_SetStartDoctypeDeclHandler(parser, Builder.doctype);
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (cancel.load(.acquire)) return error.Cancelled;
        const chunk = bytes[offset..][0..@min(16384, bytes.len - offset)];
        offset += chunk.len;
        if (XML_Parse(parser, chunk.ptr, @intCast(chunk.len), @intFromBool(offset == bytes.len)) == 0) return b.failure orelse error.InvalidDocument;
    }
    if (b.nodes.items.len == 0 or b.top != null) return error.InvalidDocument;
    return b.nodes.items;
}
