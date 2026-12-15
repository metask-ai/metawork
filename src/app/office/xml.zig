//! Namespace-aware Expat events. Names, attributes and text are borrowed only
//! for the duration of a callback.
const std = @import("std");
const Parser = *opaque {};
extern fn XML_ParserCreateNS(?[*:0]const u8, u8) ?Parser;
extern fn XML_ParserFree(Parser) void;
extern fn XML_SetUserData(Parser, *anyopaque) void;
extern fn XML_SetElementHandler(Parser, *const fn (*anyopaque, [*:0]const u8, [*]const ?[*:0]const u8) callconv(.c) void, *const fn (*anyopaque, [*:0]const u8) callconv(.c) void) void;
extern fn XML_SetCharacterDataHandler(Parser, *const fn (*anyopaque, [*]const u8, c_int) callconv(.c) void) void;
extern fn XML_SetStartDoctypeDeclHandler(Parser, *const fn (*anyopaque, [*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, c_int) callconv(.c) void) void;
extern fn XML_Parse(Parser, [*]const u8, c_int, c_int) c_int;
extern fn XML_StopParser(Parser, u8) c_int;

pub const Ns = enum { none, word, sheet, presentation, drawing, package_rel, rel, compatibility, other };
pub const Name = struct {
    ns: Ns,
    local: []const u8,

    pub fn is(n: Name, ns: Ns, local: []const u8) bool {
        return n.ns == ns and std.mem.eql(u8, n.local, local);
    }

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
        inline for (families) |family| if (std.mem.eql(u8, uri, "http://schemas.openxmlformats.org/" ++ family[1]) or std.mem.eql(u8, uri, "http://purl.oclc.org/ooxml/" ++ family[2])) return .{ .ns = family[0], .local = raw[at + 1 ..] };
        if (std.mem.eql(u8, uri, "http://schemas.openxmlformats.org/markup-compatibility/2006")) return .{ .ns = .compatibility, .local = raw[at + 1 ..] };
        return .{ .ns = if (std.mem.eql(u8, uri, "http://schemas.openxmlformats.org/package/2006/relationships")) .package_rel else .other, .local = raw[at + 1 ..] };
    }
};

pub const Element = struct {
    name: Name,
    attributes: [*]const ?[*:0]const u8,
    pub fn attr(e: Element, ns: Ns, local: []const u8) ?[]const u8 {
        var i: usize = 0;
        while (e.attributes[i]) |key| : (i += 2) {
            if (Name.decode(std.mem.span(key)).is(ns, local)) return std.mem.span(e.attributes[i + 1].?);
        }
        return null;
    }
};

/// Markup compatibility (ECMA-376 Part 3): an `mc:AlternateContent` holds the
/// same content more than once, in `mc:Choice` branches and an `mc:Fallback`.
/// Only its first branch reaches a visitor; the others are skipped whole, as a
/// consumer that understands the first one does.
const max_alternates = 32;

pub fn Stream(comptime Visitor: type) type {
    return struct {
        parser: Parser,
        visitor: *Visitor,
        root: Name,
        depth: usize = 0,
        stopped: bool = false,
        failure: ?anyerror = null,
        /// Depths of the open `mc:AlternateContent` elements, and whether
        /// each has already passed one branch on.
        alternates: [max_alternates]struct { depth: usize, taken: bool } = undefined,
        open_alternates: usize = 0,
        /// The depth of a skipped branch, while inside it.
        skipping: ?usize = null,

        const Self = @This();
        pub fn init(visitor: *Visitor, root: Name) !Self {
            const parser = XML_ParserCreateNS(null, '|') orelse return error.OutOfMemory;
            XML_SetElementHandler(parser, start, end);
            XML_SetCharacterDataHandler(parser, text);
            XML_SetStartDoctypeDeclHandler(parser, doctype);
            return .{ .parser = parser, .visitor = visitor, .root = root };
        }
        pub fn deinit(self: *Self) void {
            XML_ParserFree(self.parser);
        }
        pub fn feed(self: *Self, chunk: []const u8, final: bool) !void {
            if (self.stopped) return;
            XML_SetUserData(self.parser, self);
            if (XML_Parse(self.parser, chunk.ptr, @intCast(chunk.len), @intFromBool(final)) == 0) {
                if (self.failure) |err| return err;
                if (!self.stopped) return error.InvalidDocument;
            }
        }
        fn stop(self: *Self, err: anyerror) void {
            if (err != error.PageFull) self.failure = err;
            self.stopped = true;
            _ = XML_StopParser(self.parser, 0);
        }
        fn start(ctx: *anyopaque, raw: [*:0]const u8, attrs: [*]const ?[*:0]const u8) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.stopped) return;
            self.depth += 1;
            if (self.skipping != null) return;
            const name = Name.decode(std.mem.span(raw));
            if (self.depth == 1 and !name.is(self.root.ns, self.root.local)) return self.stop(error.InvalidDocument);
            if (name.ns == .compatibility) {
                if (std.mem.eql(u8, name.local, "AlternateContent")) {
                    if (self.open_alternates == max_alternates) return self.stop(error.SizeLimit);
                    self.alternates[self.open_alternates] = .{ .depth = self.depth, .taken = false };
                    self.open_alternates += 1;
                } else if (self.open_alternates != 0 and (std.mem.eql(u8, name.local, "Choice") or std.mem.eql(u8, name.local, "Fallback"))) {
                    const parent = &self.alternates[self.open_alternates - 1];
                    if (parent.depth + 1 == self.depth) {
                        if (parent.taken) {
                            self.skipping = self.depth;
                            return;
                        }
                        parent.taken = true;
                    }
                }
            }
            self.visitor.start(.{ .name = name, .attributes = attrs }, self.depth) catch |err| self.stop(err);
        }
        fn end(ctx: *anyopaque, raw: [*:0]const u8) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.stopped) return;
            defer self.depth -= 1;
            if (self.skipping) |depth| {
                if (depth == self.depth) self.skipping = null;
                return;
            }
            if (self.open_alternates != 0 and self.alternates[self.open_alternates - 1].depth == self.depth) self.open_alternates -= 1;
            if (@hasDecl(Visitor, "end")) self.visitor.end(Name.decode(std.mem.span(raw)), self.depth) catch |err| self.stop(err);
        }
        fn text(ctx: *anyopaque, raw: [*]const u8, len: c_int) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.stopped and self.skipping == null and @hasDecl(Visitor, "text")) self.visitor.text(raw[0..@intCast(len)], self.depth) catch |err| self.stop(err);
        }
        fn doctype(ctx: *anyopaque, _: [*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, _: c_int) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.stop(error.InvalidDocument);
        }
    };
}
