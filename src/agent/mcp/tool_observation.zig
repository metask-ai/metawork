//! What MetaWork learns of a server's tools by watching the `tools/list`
//! responses AgentCore receives through MetaWork's own connector.
//!
//! AgentCore parses the annotations a server declares but exports none of
//! them. The connector already carries every byte of each listing, so it
//! reads the listing alongside, never in place of, AgentCore: the response
//! still goes to AgentCore unchanged. For each tool MetaWork keeps two facts:
//! the read-only and destructive hints the server declared, and a digest of
//! the definition (name, title, description, input and output schema,
//! annotations, execution) in a canonical form, so a reordered or respaced
//! listing digests the same and any change to what the tool says it is
//! digests differently.
//!
//! A listing spans pages on one connection. Its pages are gathered apart and
//! the server's table is replaced only once the listing ends: a lookup sees
//! the previous table or the next one, never a listing half received.
//!
//! Only a failed exchange leaves the previous table in place: no response, an
//! HTTP error status, or a JSON-RPC error, where AgentCore keeps its catalog
//! too. A listing that answered but that this module cannot keep (malformed,
//! more tools or pages than it follows, a cursor it cannot read or follow)
//! replaces the table with an empty one: AgentCore may publish such a listing
//! by truncating it, so the previous table would describe a catalog that is
//! gone. An empty table only means nothing is observed, and MetaWork then asks
//! as it would without this module. An entry that is not an object or has no
//! name is only left out: it is no tool a call could name.
//!
//! These are the server's own statements: AgentCore trusts none of them
//! (#473) and neither does this module. It records what was said; Product
//! decides what a declaration is worth.

const std = @import("std");

/// One hint as the server declared it.
pub const Hint = enum {
    /// No annotations, or no such hint in them, or null for it.
    absent,
    yes,
    no,
    /// Annotations that are not an object, or a hint that is not a boolean.
    invalid,
};

/// What one listed tool declares, and the digest of its definition.
pub const Definition = struct {
    read_only: Hint,
    destructive: Hint,
    digest: [32]u8,

    pub fn digestHex(self: *const Definition) [64]u8 {
        return std.fmt.bytesToHex(self.digest, .lower);
    }
};

/// Most tools one listing may hold and be kept. AgentCore keeps at most 1024
/// per server and cuts a longer listing short, so this module cannot know
/// which it kept.
pub const max_tools: usize = 1024;
/// Deepest JSON nesting a definition may have and still be digested.
pub const max_depth: usize = 64;
/// Most pages one listing may span and be kept: AgentCore's own bound for a
/// Host connector, one page per tool and one more.
pub const max_pages: usize = max_tools + 1;
const max_cursor_bytes: usize = 4096;

/// The tools a server listed last, shared by the connector that writes them
/// and the Sessions that read them. Reference counted: a Session keeps the
/// tables of the servers it selected as long as it holds the selection.
pub const Observations = struct {
    allocator: std.mem.Allocator,
    references: std.atomic.Value(usize) = .init(1),
    /// Guards `table`. Held only to swap the table or to copy one entry out,
    /// never across an allocation or a parse: the connector has no `Io`.
    lock: std.atomic.Mutex = .unlocked,
    table: ?*Table = null,

    pub fn create(allocator: std.mem.Allocator) std.mem.Allocator.Error!*Observations {
        const self = try allocator.create(Observations);
        self.* = .{ .allocator = allocator };
        return self;
    }

    pub fn retain(self: *Observations) void {
        const previous = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(previous != 0 and previous != std.math.maxInt(usize));
    }

    pub fn release(self: *Observations) void {
        const previous = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
        if (previous != 1) return;
        if (self.table) |table| table.destroy();
        self.allocator.destroy(self);
    }

    /// The definition the last complete listing gave `name`. Null when no
    /// complete listing has named it, or when that listing named it twice
    /// with different definitions.
    pub fn lookup(self: *Observations, name: []const u8) ?Definition {
        self.acquire();
        defer self.lock.unlock();
        const table = self.table orelse return null;
        return table.find(name);
    }

    fn acquire(self: *Observations) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }

    /// Takes `table`; the one it replaces is freed after the swap, outside
    /// the lock, since a lookup copies what it reads. Null leaves nothing
    /// observed.
    fn publish(self: *Observations, table: ?*Table) void {
        self.acquire();
        const previous = self.table;
        self.table = table;
        self.lock.unlock();
        if (previous) |value| value.destroy();
    }
};

const Entry = struct {
    name: []const u8,
    /// Null when one listing named the tool twice with different definitions.
    definition: ?Definition,
};

const Table = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry,

    fn find(self: *const Table, name: []const u8) ?Definition {
        for (self.entries) |entry| if (std.mem.eql(u8, entry.name, name)) return entry.definition;
        return null;
    }

    fn destroy(self: *Table) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// What one request is to the observer.
pub const Page = union(enum) {
    /// The first page of a new listing: `tools/list` without a cursor.
    first,
    /// A later page, asked for with the cursor the previous page gave.
    next: []u8,

    pub fn deinit(self: *Page, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .first => {},
            .next => |cursor| allocator.free(cursor),
        }
        self.* = .first;
    }
};

/// The page a request asks for, when it is a `tools/list` request; null for
/// any other request, and for one this module cannot read. Owned by the
/// caller. A request is read only when it names the method at all, so a
/// tool call's arguments are never parsed here.
pub fn pageOf(allocator: std.mem.Allocator, request: []const u8) std.mem.Allocator.Error!?Page {
    if (std.mem.indexOf(u8, request, "tools/list") == null) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, request, .{
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };
    const method = switch (object.get("method") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    if (!std.mem.eql(u8, method, "tools/list") or object.get("id") == null) return null;
    const params = switch (object.get("params") orelse return .first) {
        .object => |value| value,
        .null => return .first,
        else => return null,
    };
    return switch (params.get("cursor") orelse return .first) {
        .null => .first,
        .string => |cursor| if (cursor.len > max_cursor_bytes) null else .{ .next = try allocator.dupe(u8, cursor) },
        else => null,
    };
}

/// One connection's listing in progress. Pages of one listing arrive in
/// order on one connection; another connection gathers its own.
pub const Listing = struct {
    lock: std.atomic.Mutex = .unlocked,
    pending: ?*Pending = null,

    pub fn deinit(self: *Listing) void {
        if (self.pending) |pending| pending.destroy();
        self.* = .{};
    }

    /// The exchange for `page` failed without a response: the listing it
    /// belonged to cannot be completed.
    pub fn abandon(self: *Listing) void {
        if (self.take()) |pending| pending.destroy();
    }

    /// Reads one `tools/list` response. A listing that ends replaces
    /// `observations`' table; a failed exchange abandons the listing and
    /// keeps the table; anything else empties it.
    pub fn observe(
        self: *Listing,
        allocator: std.mem.Allocator,
        observations: *Observations,
        page: Page,
        http_status: u32,
        body: []const u8,
    ) std.mem.Allocator.Error!void {
        var current: ?*Pending = self.take();
        defer if (current) |pending| pending.destroy();
        // An HTTP error status is a failed exchange.
        if (http_status != 0 and (http_status < 200 or http_status > 299)) return;
        const follows = switch (page) {
            .first => first: {
                if (current) |pending| pending.destroy();
                current = null;
                break :first true;
            },
            .next => |cursor| if (current) |pending|
                if (pending.next_cursor) |expected| std.mem.eql(u8, expected, cursor) else false
            else
                false,
        };
        if (current == null) current = try Pending.create(allocator);
        const pending = current.?;
        const next = try pending.read(body);
        switch (next) {
            .failed => {},
            // A page of a listing this module lost track of describes a
            // catalog it cannot reconstruct.
            .more, .complete, .unkeepable => if (!follows) {
                observations.publish(null);
                return;
            },
        }
        switch (next) {
            .more => {
                // Kept for the page that follows.
                self.put(pending);
                current = null;
            },
            .complete => observations.publish(try pending.finish(allocator)),
            .unkeepable => observations.publish(null),
            .failed => {},
        }
    }

    fn take(self: *Listing) ?*Pending {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        const pending = self.pending;
        self.pending = null;
        return pending;
    }

    fn put(self: *Listing, pending: *Pending) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        const previous = self.pending;
        self.pending = pending;
        self.lock.unlock();
        if (previous) |value| value.destroy();
    }
};

const Pending = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    next_cursor: ?[]const u8 = null,
    pages: usize = 0,

    fn create(allocator: std.mem.Allocator) std.mem.Allocator.Error!*Pending {
        const self = try allocator.create(Pending);
        self.* = .{ .arena = .init(allocator) };
        return self;
    }

    fn destroy(self: *Pending) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }

    const Next = enum {
        /// Another page follows.
        more,
        /// The listing ends here.
        complete,
        /// A JSON-RPC error: the exchange failed, and AgentCore keeps its
        /// catalog as it was.
        failed,
        /// A response this module cannot keep, which AgentCore may still
        /// publish by truncating it or stopping early.
        unkeepable,
    };

    /// Adds one page.
    fn read(self: *Pending, body: []const u8) std.mem.Allocator.Error!Next {
        const arena = self.arena.allocator();
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        const value = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), body, .{
            .duplicate_field_behavior = .@"error",
            .parse_numbers = false,
        }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .unkeepable;
        const message = switch (value) {
            .object => |object| object,
            else => return .unkeepable,
        };
        if (message.get("error") != null) return .failed;
        self.pages += 1;
        if (self.pages > max_pages) return .unkeepable;
        const result = switch (message.get("result") orelse return .unkeepable) {
            .object => |object| object,
            else => return .unkeepable,
        };
        const tools = switch (result.get("tools") orelse return .unkeepable) {
            .array => |array| array,
            else => return .unkeepable,
        };
        if (self.entries.items.len + tools.items.len > max_tools) return .unkeepable;
        for (tools.items) |tool| {
            // No tool a call could name; the others stand.
            const object = switch (tool) {
                .object => |object| object,
                else => continue,
            };
            const name = switch (object.get("name") orelse continue) {
                .string => |text| text,
                else => continue,
            };
            const definition = try define(scratch.allocator(), object);
            try self.add(name, definition);
        }
        const next = switch (result.get("nextCursor") orelse return .complete) {
            .null => return .complete,
            .string => |cursor| cursor,
            else => return .unkeepable,
        };
        if (next.len > max_cursor_bytes) return .unkeepable;
        self.next_cursor = try arena.dupe(u8, next);
        return .more;
    }

    /// A name listed twice keeps a definition only if both say the same.
    fn add(self: *Pending, name: []const u8, definition: ?Definition) std.mem.Allocator.Error!void {
        for (self.entries.items) |*entry| if (std.mem.eql(u8, entry.name, name)) {
            const same = if (entry.definition) |known| if (definition) |new| std.meta.eql(known, new) else false else false;
            if (!same) entry.definition = null;
            return;
        };
        const arena = self.arena.allocator();
        try self.entries.append(arena, .{ .name = try arena.dupe(u8, name), .definition = definition });
    }

    fn finish(self: *Pending, allocator: std.mem.Allocator) std.mem.Allocator.Error!*Table {
        const table = try allocator.create(Table);
        errdefer allocator.destroy(table);
        table.* = .{ .arena = .init(allocator), .entries = &.{} };
        errdefer table.arena.deinit();
        const arena = table.arena.allocator();
        const entries = try arena.alloc(Entry, self.entries.items.len);
        for (self.entries.items, entries) |source, *target|
            target.* = .{ .name = try arena.dupe(u8, source.name), .definition = source.definition };
        table.entries = entries;
        return table;
    }
};

const digested_fields = [_][]const u8{ "name", "title", "description", "inputSchema", "outputSchema", "annotations", "execution" };

/// What one listed tool declares. Null when its definition is nested
/// deeper than `max_depth`, and so is not digested.
pub fn define(scratch: std.mem.Allocator, tool: std.json.ObjectMap) std.mem.Allocator.Error!?Definition {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("metawork.mcp.tool-definition/v1\x00");
    var canonical: std.Io.Writer.Allocating = .init(scratch);
    defer canonical.deinit();
    for (digested_fields) |field| {
        hash.update(field);
        hash.update("\x00");
        const value = tool.get(field) orelse {
            hash.update("\x00");
            continue;
        };
        canonical.clearRetainingCapacity();
        writeCanonical(scratch, &canonical.writer, value, 0) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            error.TooDeep => return null,
        };
        const bytes = canonical.written();
        hash.update("\x01");
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, bytes.len, .little);
        hash.update(&length);
        hash.update(bytes);
    }
    var definition: Definition = .{ .read_only = .absent, .destructive = .absent, .digest = undefined };
    hash.final(&definition.digest);
    if (tool.get("annotations")) |annotations| switch (annotations) {
        .object => |object| {
            definition.read_only = hint(object.get("readOnlyHint"));
            definition.destructive = hint(object.get("destructiveHint"));
        },
        else => {
            definition.read_only = .invalid;
            definition.destructive = .invalid;
        },
    };
    return definition;
}

fn hint(value: ?std.json.Value) Hint {
    return switch (value orelse return .absent) {
        .bool => |flag| if (flag) .yes else .no,
        .null => .absent,
        else => .invalid,
    };
}

/// One JSON value in a single spelling: object keys in byte order, no
/// whitespace, strings escaped one way, numbers as the server wrote them.
fn writeCanonical(
    scratch: std.mem.Allocator,
    writer: *std.Io.Writer,
    value: std.json.Value,
    depth: usize,
) (std.mem.Allocator.Error || std.Io.Writer.Error || error{TooDeep})!void {
    if (depth > max_depth) return error.TooDeep;
    switch (value) {
        .null => try writer.writeAll("null"),
        .bool => |flag| try writer.writeAll(if (flag) "true" else "false"),
        .integer => |number| try writer.print("{d}", .{number}),
        .float => |number| try writer.print("{e}", .{number}),
        .number_string => |text| try writer.writeAll(text),
        .string => |text| try std.json.Stringify.encodeJsonString(text, .{}, writer),
        .array => |array| {
            try writer.writeByte('[');
            for (array.items, 0..) |item, index| {
                if (index != 0) try writer.writeByte(',');
                try writeCanonical(scratch, writer, item, depth + 1);
            }
            try writer.writeByte(']');
        },
        .object => |object| {
            const keys = try scratch.dupe([]const u8, object.keys());
            defer scratch.free(keys);
            std.mem.sort([]const u8, keys, {}, struct {
                fn less(_: void, left: []const u8, right: []const u8) bool {
                    return std.mem.order(u8, left, right) == .lt;
                }
            }.less);
            try writer.writeByte('{');
            for (keys, 0..) |key, index| {
                if (index != 0) try writer.writeByte(',');
                try std.json.Stringify.encodeJsonString(key, .{}, writer);
                try writer.writeByte(':');
                try writeCanonical(scratch, writer, object.get(key).?, depth + 1);
            }
            try writer.writeByte('}');
        },
    }
}

/// The MCP tools one Session selected, each with the server it belongs to
/// and that server's observations. Built when the selection is applied,
/// while the Session is idle; read by the permission callback without any
/// Runtime lock.
pub const SessionTools = struct {
    pub const Tool = struct {
        /// AgentCore's permission binding for the tool, as its requests name it.
        permission_binding: []const u8,
        name: []const u8,
        /// MetaWork's registry identity of the server.
        server_id: []const u8,
        /// Null when the server's member was not found.
        observations: ?*Observations,
    };

    arena: ?std.heap.ArenaAllocator = null,
    storage: []Tool = &.{},
    count: usize = 0,

    /// Room for `capacity` tools.
    pub fn init(allocator: std.mem.Allocator, capacity: usize) std.mem.Allocator.Error!SessionTools {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const storage = try arena.allocator().alloc(Tool, capacity);
        return .{ .arena = arena, .storage = storage };
    }

    pub fn tools(self: *const SessionTools) []const Tool {
        return self.storage[0..self.count];
    }

    /// Adds one tool, retaining its observations. Within `init`'s capacity.
    pub fn add(
        self: *SessionTools,
        permission_binding: []const u8,
        name: []const u8,
        server_id: []const u8,
        observations: ?*Observations,
    ) std.mem.Allocator.Error!void {
        const arena = self.arena.?.allocator();
        const tool: Tool = .{
            .permission_binding = try arena.dupe(u8, permission_binding),
            .name = try arena.dupe(u8, name),
            .server_id = try arena.dupe(u8, server_id),
            .observations = observations,
        };
        std.debug.assert(self.count < self.storage.len);
        if (observations) |value| value.retain();
        self.storage[self.count] = tool;
        self.count += 1;
    }

    pub fn deinit(self: *SessionTools) void {
        for (self.tools()) |tool| if (tool.observations) |observations| observations.release();
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    pub const Found = struct {
        server_id: []const u8,
        /// Null when the server's last complete listing did not give one.
        definition: ?Definition,
    };

    /// The selected tool AgentCore asks about, by the binding and name its
    /// request names. Null when this Session selected no such tool.
    pub fn find(self: *const SessionTools, permission_binding: []const u8, name: []const u8) ?Found {
        for (self.tools()) |tool| {
            if (!std.mem.eql(u8, tool.permission_binding, permission_binding) or !std.mem.eql(u8, tool.name, name)) continue;
            return .{
                .server_id = tool.server_id,
                .definition = if (tool.observations) |observations| observations.lookup(name) else null,
            };
        }
        return null;
    }
};

const testing = std.testing;

fn listResponse(comptime tools: []const u8, comptime next: ?[]const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[" ++ tools ++ "]" ++
        (if (next) |cursor| ",\"nextCursor\":\"" ++ cursor ++ "\"" else "") ++ "}}";
}

fn observeOnce(observations: *Observations, listing: *Listing, page: Page, body: []const u8) !void {
    try listing.observe(testing.allocator, observations, page, 0, body);
}

test "a request is a listing page only when it is tools/list, with the cursor it names" {
    const a = testing.allocator;
    try testing.expectEqual(@as(?Page, .first), try pageOf(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}"));
    try testing.expectEqual(@as(?Page, .first), try pageOf(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"_meta\":{}}}"));
    var next = (try pageOf(a, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{\"cursor\":\"c-1\"}}")).?;
    defer next.deinit(a);
    try testing.expectEqualStrings("c-1", next.next);
    try testing.expect(try pageOf(a, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"tools/list\"}}") == null);
    // A notification is not an exchange, and a request this module cannot read is ignored.
    try testing.expect(try pageOf(a, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\"}") == null);
    try testing.expect(try pageOf(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"cursor\":7}}") == null);
    try testing.expect(try pageOf(a, "not json tools/list") == null);
}

test "hints are read from the annotations as declared" {
    const observations = try Observations.create(testing.allocator);
    defer observations.release();
    var listing: Listing = .{};
    defer listing.deinit();
    try observeOnce(observations, &listing, .first, listResponse(
        \\{"name":"plain","inputSchema":{"type":"object"}},
        \\{"name":"read","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true}},
        \\{"name":"write","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":false,"destructiveHint":true}},
        \\{"name":"both","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true,"destructiveHint":true}},
        \\{"name":"null","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":null,"destructiveHint":null}},
        \\{"name":"text","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":"true","destructiveHint":0}},
        \\{"name":"list","inputSchema":{"type":"object"},"annotations":[true]}
    , null));
    try testing.expectEqual(Hint.absent, observations.lookup("plain").?.read_only);
    try testing.expectEqual(Hint.yes, observations.lookup("read").?.read_only);
    try testing.expectEqual(Hint.absent, observations.lookup("read").?.destructive);
    try testing.expectEqual(Hint.no, observations.lookup("write").?.read_only);
    try testing.expectEqual(Hint.yes, observations.lookup("write").?.destructive);
    try testing.expectEqual(Hint.yes, observations.lookup("both").?.read_only);
    try testing.expectEqual(Hint.yes, observations.lookup("both").?.destructive);
    // Written as null, a hint is not declared.
    try testing.expectEqual(Hint.absent, observations.lookup("null").?.read_only);
    try testing.expectEqual(Hint.absent, observations.lookup("null").?.destructive);
    try testing.expectEqual(Hint.invalid, observations.lookup("text").?.read_only);
    try testing.expectEqual(Hint.invalid, observations.lookup("text").?.destructive);
    try testing.expectEqual(Hint.invalid, observations.lookup("list").?.read_only);
    try testing.expectEqual(Hint.invalid, observations.lookup("list").?.destructive);
    try testing.expect(observations.lookup("missing") == null);
}

fn digestOf(json: []const u8) !?Definition {
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{ .parse_numbers = false });
    defer parsed.deinit();
    return define(testing.allocator, parsed.value.object);
}

test "a definition digests the same however it is spelled" {
    const base = (try digestOf(
        \\{"name":"echo","description":"Return text","inputSchema":{"type":"object","properties":{"text":{"type":"string","maxLength":256}}},"annotations":{"readOnlyHint":true}}
    )).?;
    // Keys in another order, other whitespace, other escapes for the same text.
    const respelled = (try digestOf(
        \\{ "annotations" : { "readOnlyHint" : true } ,
        \\  "inputSchema" : { "properties" : { "text" : { "maxLength" : 256 , "type" : "string" } } , "type" : "object" } ,
        \\  "description" : "Return \u0074ext" , "name" : "\u0065cho" }
    )).?;
    try testing.expectEqual(base.digest, respelled.digest);
    const slashed = (try digestOf(
        \\{"name":"echo","description":"a/b","inputSchema":{"type":"object"}}
    )).?;
    const escaped_slash = (try digestOf(
        \\{"name":"echo","description":"a\/b","inputSchema":{"type":"object"}}
    )).?;
    try testing.expectEqual(slashed.digest, escaped_slash.digest);
}

test "any change to what a tool says it is digests differently" {
    const base_json =
        \\{"name":"echo","description":"Return text","inputSchema":{"type":"object","properties":{"text":{"type":"string","description":"The text"}}},"annotations":{"readOnlyHint":true}}
    ;
    const base = (try digestOf(base_json)).?;
    const variants = [_][]const u8{
        // Description.
        \\{"name":"echo","description":"Return any text","inputSchema":{"type":"object","properties":{"text":{"type":"string","description":"The text"}}},"annotations":{"readOnlyHint":true}}
        ,
        // A parameter's description.
        \\{"name":"echo","description":"Return text","inputSchema":{"type":"object","properties":{"text":{"type":"string","description":"Any text"}}},"annotations":{"readOnlyHint":true}}
        ,
        // A parameter's name.
        \\{"name":"echo","description":"Return text","inputSchema":{"type":"object","properties":{"body":{"type":"string","description":"The text"}}},"annotations":{"readOnlyHint":true}}
        ,
        // The schema.
        \\{"name":"echo","description":"Return text","inputSchema":{"type":"object","properties":{"text":{"type":"string","description":"The text"}},"required":["text"]},"annotations":{"readOnlyHint":true}}
        ,
        // The annotations.
        \\{"name":"echo","description":"Return text","inputSchema":{"type":"object","properties":{"text":{"type":"string","description":"The text"}}},"annotations":{"readOnlyHint":false}}
        ,
        // No annotations at all.
        \\{"name":"echo","description":"Return text","inputSchema":{"type":"object","properties":{"text":{"type":"string","description":"The text"}}}}
        ,
        // An output schema.
        \\{"name":"echo","description":"Return text","inputSchema":{"type":"object","properties":{"text":{"type":"string","description":"The text"}}},"outputSchema":{"type":"object"},"annotations":{"readOnlyHint":true}}
        ,
        // A title.
        \\{"name":"echo","title":"Echo","description":"Return text","inputSchema":{"type":"object","properties":{"text":{"type":"string","description":"The text"}}},"annotations":{"readOnlyHint":true}}
        ,
        // A number spelled otherwise is another definition.
        \\{"name":"echo","description":"Return text","inputSchema":{"type":"object","properties":{"text":{"type":"string","description":"The text","maxLength":1.0}}},"annotations":{"readOnlyHint":true}}
        ,
    };
    for (variants) |variant| {
        const changed = (try digestOf(variant)).?;
        try testing.expect(!std.mem.eql(u8, &base.digest, &changed.digest));
    }
    // An empty description is not an absent one.
    const empty = (try digestOf(
        \\{"name":"echo","description":"","inputSchema":{"type":"object"}}
    )).?;
    const absent = (try digestOf(
        \\{"name":"echo","inputSchema":{"type":"object"}}
    )).?;
    try testing.expect(!std.mem.eql(u8, &empty.digest, &absent.digest));
    // `_meta` and `icons` say nothing of what the tool is.
    const meta = (try digestOf(
        \\{"name":"echo","inputSchema":{"type":"object"},"_meta":{"x":1},"icons":[]}
    )).?;
    try testing.expectEqual(absent.digest, meta.digest);
}

test "a definition nested too deep is not digested" {
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(testing.allocator);
    try json.appendSlice(testing.allocator, "{\"name\":\"deep\",\"inputSchema\":");
    for (0..max_depth + 2) |_| try json.appendSlice(testing.allocator, "{\"a\":");
    try json.appendSlice(testing.allocator, "1");
    for (0..max_depth + 2) |_| try json.append(testing.allocator, '}');
    try json.append(testing.allocator, '}');
    try testing.expect(try digestOf(json.items) == null);
}

test "pages are kept apart until the listing is complete" {
    const observations = try Observations.create(testing.allocator);
    defer observations.release();
    var listing: Listing = .{};
    defer listing.deinit();
    try observeOnce(observations, &listing, .first, listResponse(
        \\{"name":"a","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":false}}
    , null));
    try testing.expectEqual(Hint.no, observations.lookup("a").?.read_only);
    // A new listing's first page names `a` read-only; until its last page
    // arrives the previous table stands.
    try observeOnce(observations, &listing, .first, listResponse(
        \\{"name":"a","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true}}
    , "c-1"));
    try testing.expectEqual(Hint.no, observations.lookup("a").?.read_only);
    try testing.expect(observations.lookup("b") == null);
    var cursor: Page = .{ .next = try testing.allocator.dupe(u8, "c-1") };
    defer cursor.deinit(testing.allocator);
    try observeOnce(observations, &listing, cursor, listResponse(
        \\{"name":"b","inputSchema":{"type":"object"}}
    , null));
    try testing.expectEqual(Hint.yes, observations.lookup("a").?.read_only);
    try testing.expectEqual(Hint.absent, observations.lookup("b").?.read_only);
    // The previous listing's tools are gone with it.
    try observeOnce(observations, &listing, .first, listResponse(
        \\{"name":"c","inputSchema":{"type":"object"}}
    , null));
    try testing.expect(observations.lookup("a") == null);
    try testing.expect(observations.lookup("c") != null);
}

const kept_listing = listResponse(
    \\{"name":"a","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":false}}
, null);
const read_only_listing = listResponse(
    \\{"name":"a","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true}}
, null);

test "an exchange that failed leaves the previous table: AgentCore keeps its catalog too" {
    const a = testing.allocator;
    const observations = try Observations.create(a);
    defer observations.release();
    var listing: Listing = .{};
    defer listing.deinit();
    try observeOnce(observations, &listing, .first, kept_listing);
    // A JSON-RPC error.
    try observeOnce(observations, &listing, .first, "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"x\"}}");
    try testing.expectEqual(Hint.no, observations.lookup("a").?.read_only);
    // An HTTP error status, whatever the body says.
    try listing.observe(a, observations, .first, 500, read_only_listing);
    try testing.expectEqual(Hint.no, observations.lookup("a").?.read_only);
    // No response: a first page, then the next exchange fails.
    try observeOnce(observations, &listing, .first, listResponse(
        \\{"name":"a","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true}}
    , "c-1"));
    listing.abandon();
    try testing.expect(listing.pending == null);
    try testing.expectEqual(Hint.no, observations.lookup("a").?.read_only);
    // A JSON-RPC error on a later page abandons the listing in progress.
    try observeOnce(observations, &listing, .first, listResponse(
        \\{"name":"a","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true}}
    , "c-1"));
    var cursor: Page = .{ .next = try a.dupe(u8, "c-1") };
    defer cursor.deinit(a);
    try observeOnce(observations, &listing, cursor, "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32000,\"message\":\"x\"}}");
    try testing.expectEqual(Hint.no, observations.lookup("a").?.read_only);
    try testing.expect(listing.pending == null);
}

/// After a kept listing, `body` arrives as the page `page`; nothing is then
/// observed of the server.
fn expectEmptied(page: []const u8, body: []const u8) !void {
    const a = testing.allocator;
    const observations = try Observations.create(a);
    defer observations.release();
    var listing: Listing = .{};
    defer listing.deinit();
    try observeOnce(observations, &listing, .first, kept_listing);
    try testing.expect(observations.lookup("a") != null);
    if (std.mem.eql(u8, page, "first")) {
        try observeOnce(observations, &listing, .first, body);
    } else {
        // A later page: of a listing in progress whose cursor was `c-1`.
        try observeOnce(observations, &listing, .first, listResponse(
            \\{"name":"a","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true}}
        , "c-1"));
        var cursor: Page = .{ .next = try a.dupe(u8, page) };
        defer cursor.deinit(a);
        try observeOnce(observations, &listing, cursor, body);
    }
    try testing.expect(observations.lookup("a") == null);
}

test "a listing that answered but cannot be kept leaves nothing observed: AgentCore may still publish it" {
    const a = testing.allocator;
    // Not JSON, or JSON that is not a listing.
    try expectEmptied("first", "not json");
    try expectEmptied("first", "[]");
    try expectEmptied("first", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}");
    try expectEmptied("first", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":{}}}");
    try expectEmptied("first", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[],\"tools\":[]}}");
    // A cursor that is not a string: AgentCore ends the listing there.
    try expectEmptied("first", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"a\",\"inputSchema\":{}}],\"nextCursor\":7}}");
    // A later page asked for with another cursor than the previous page gave,
    // or of a listing this module never saw begin.
    try expectEmptied("c-2", listResponse("", null));
    {
        const observations = try Observations.create(a);
        defer observations.release();
        var listing: Listing = .{};
        defer listing.deinit();
        try observeOnce(observations, &listing, .first, kept_listing);
        var cursor: Page = .{ .next = try a.dupe(u8, "c-9") };
        defer cursor.deinit(a);
        try observeOnce(observations, &listing, cursor, listResponse("", null));
        try testing.expect(observations.lookup("a") == null);
    }
    // More tools than AgentCore keeps: it cuts the listing short.
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(a);
    try many.appendSlice(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[");
    // The first of them is the tool the previous table had.
    try many.appendSlice(a, "{\"name\":\"a\",\"inputSchema\":{},\"annotations\":{\"readOnlyHint\":true}}");
    for (1..max_tools + 1) |index| try many.print(a, ",{{\"name\":\"t{d}\",\"inputSchema\":{{}},\"annotations\":{{\"readOnlyHint\":true}}}}", .{index});
    try many.appendSlice(a, "]}}");
    try expectEmptied("first", many.items);
    // More pages than AgentCore follows.
    {
        const observations = try Observations.create(a);
        defer observations.release();
        var listing: Listing = .{};
        defer listing.deinit();
        try observeOnce(observations, &listing, .first, kept_listing);
        try observeOnce(observations, &listing, .first, listResponse("", "c"));
        for (1..max_pages) |_| {
            var cursor: Page = .{ .next = try a.dupe(u8, "c") };
            defer cursor.deinit(a);
            try observeOnce(observations, &listing, cursor, listResponse("", "c"));
        }
        // Up to the bound the listing is still in progress and the previous
        // table stands; one page more and nothing is observed.
        try testing.expect(observations.lookup("a") != null);
        var cursor: Page = .{ .next = try a.dupe(u8, "c") };
        defer cursor.deinit(a);
        try observeOnce(observations, &listing, cursor, listResponse("", "c"));
        try testing.expect(observations.lookup("a") == null);
    }
}

test "an entry that is not an object or has no name is skipped, and the rest of the listing is kept" {
    const observations = try Observations.create(testing.allocator);
    defer observations.release();
    var listing: Listing = .{};
    defer listing.deinit();
    try observeOnce(observations, &listing, .first, kept_listing);
    try observeOnce(observations, &listing, .first, listResponse(
        \\1,null,["a"],
        \\{"inputSchema":{"type":"object"}},
        \\{"name":7,"inputSchema":{"type":"object"}},
        \\{"name":null,"inputSchema":{"type":"object"}},
        \\{"name":"b","inputSchema":{"type":"object"},"annotations":{"destructiveHint":true}}
    , "c-1"));
    var cursor: Page = .{ .next = try testing.allocator.dupe(u8, "c-1") };
    defer cursor.deinit(testing.allocator);
    try observeOnce(observations, &listing, cursor, listResponse(
        \\{},
        \\{"name":"c","inputSchema":{"type":"object"}}
    , null));
    try testing.expectEqual(Hint.yes, observations.lookup("b").?.destructive);
    try testing.expectEqual(Hint.absent, observations.lookup("c").?.destructive);
    // What only the previous listing had is gone, and nothing stands in for
    // an entry that was skipped.
    try testing.expect(observations.lookup("a") == null);
    try testing.expect(observations.lookup("") == null);
}

test "a tool listed twice keeps a definition only when both agree" {
    const observations = try Observations.create(testing.allocator);
    defer observations.release();
    var listing: Listing = .{};
    defer listing.deinit();
    try observeOnce(observations, &listing, .first, listResponse(
        \\{"name":"same","inputSchema":{"type":"object"}},
        \\{"name":"same","inputSchema":{"type":"object"}},
        \\{"name":"split","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true}},
        \\{"name":"split","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":false}}
    , null));
    try testing.expect(observations.lookup("same") != null);
    try testing.expect(observations.lookup("split") == null);
}

test "a Session finds a selected tool by its binding and name" {
    const a = testing.allocator;
    const observations = try Observations.create(a);
    defer observations.release();
    var listing: Listing = .{};
    defer listing.deinit();
    try observeOnce(observations, &listing, .first, listResponse(
        \\{"name":"echo","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true}}
    , null));
    var tools = try SessionTools.init(a, 2);
    defer tools.deinit();
    try tools.add("b1", "echo", "mcp-1", observations);
    try tools.add("b2", "gone", "mcp-2", null);
    const found = tools.find("b1", "echo").?;
    try testing.expectEqualStrings("mcp-1", found.server_id);
    try testing.expectEqual(Hint.yes, found.definition.?.read_only);
    // Another binding is another tool, whatever its name.
    try testing.expect(tools.find("b9", "echo") == null);
    try testing.expect(tools.find("b2", "gone").?.definition == null);
}

test "a lookup sees the previous complete table or the next one, never a listing half received" {
    const rounds = 200;
    const Shared = struct {
        observations: *Observations,
        /// The version whose last page the writer is about to send.
        completing: std.atomic.Value(u32) = .init(0),
        /// The last version whose listing returned complete.
        complete: std.atomic.Value(u32) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        violations: std.atomic.Value(u32) = .init(0),
        lookups: std.atomic.Value(u32) = .init(0),

        fn reader(self: *@This(), versions: *const [rounds + 1][2][32]u8) void {
            while (!self.stop.load(.acquire)) {
                for ([_][]const u8{ "first", "second" }, 0..) |name, which| {
                    const low = self.complete.load(.acquire);
                    const seen = self.observations.lookup(name);
                    const high = self.completing.load(.acquire);
                    _ = self.lookups.fetchAdd(1, .monotonic);
                    const definition = seen orelse {
                        if (low != 0) _ = self.violations.fetchAdd(1, .monotonic);
                        continue;
                    };
                    var matched: ?u32 = null;
                    for (versions, 0..) |digests, index| {
                        if (std.mem.eql(u8, &digests[which], &definition.digest)) matched = @intCast(index);
                    }
                    const at = matched orelse {
                        _ = self.violations.fetchAdd(1, .monotonic);
                        continue;
                    };
                    if (at < low or at > high) _ = self.violations.fetchAdd(1, .monotonic);
                }
            }
        }
    };
    const a = testing.allocator;
    const observations = try Observations.create(a);
    defer observations.release();
    var listing: Listing = .{};
    defer listing.deinit();
    // Version `round` describes both tools as `v<round>`: each digest names
    // the listing it came from.
    var bodies: [rounds + 1][2][]u8 = undefined;
    var versions: [rounds + 1][2][32]u8 = undefined;
    for (0..rounds + 1) |round| {
        bodies[round][0] = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"tools\":[{{\"name\":\"first\",\"description\":\"v{d}\",\"inputSchema\":{{}}}}],\"nextCursor\":\"c\"}}}}", .{round});
        bodies[round][1] = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{{\"tools\":[{{\"name\":\"second\",\"description\":\"v{d}\",\"inputSchema\":{{}}}}]}}}}", .{round});
        for (0..2) |which| {
            const tool = try std.fmt.allocPrint(a, "{{\"name\":\"{s}\",\"description\":\"v{d}\",\"inputSchema\":{{}}}}", .{ if (which == 0) "first" else "second", round });
            defer a.free(tool);
            versions[round][which] = (try digestOf(tool)).?.digest;
        }
    }
    defer for (bodies) |pair| for (pair) |body| a.free(body);
    var shared: Shared = .{ .observations = observations };
    var readers: [7]std.Thread = undefined;
    for (&readers) |*thread| thread.* = try std.Thread.spawn(.{}, Shared.reader, .{ &shared, &versions });
    for (1..rounds + 1) |round| {
        try listing.observe(a, observations, .first, 0, bodies[round][0]);
        // A reader is free to run between the pages.
        std.Thread.yield() catch {};
        var cursor: Page = .{ .next = try a.dupe(u8, "c") };
        defer cursor.deinit(a);
        shared.completing.store(@intCast(round), .release);
        try listing.observe(a, observations, cursor, 0, bodies[round][1]);
        shared.complete.store(@intCast(round), .release);
    }
    shared.stop.store(true, .release);
    for (readers) |thread| thread.join();
    try testing.expectEqual(@as(u32, 0), shared.violations.load(.acquire));
    try testing.expect(shared.lookups.load(.acquire) > 0);
    try testing.expect(observations.lookup("first") != null);
}
