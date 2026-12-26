//! Sessions AgentCore saves where another product can continue them: where
//! that is, how a refusal reads, and one way to make the JSON calls about
//! them. Nothing here reaches the ABI entry point; the caller brings the API.

const std = @import("std");
const sdk = @import("metask_agentcore");
const wire = sdk.types;
const surface = @import("surface.zig");

/// Why AgentCore refused a call on a saved Session, as far as sharing it is
/// concerned.
pub const Refusal = enum {
    /// Someone else has it. Also what a status this build does not know means:
    /// AgentCore's contract is that the Session is then shown read-only and
    /// the write is not retried.
    in_use,
    /// It is being handed over, by this product or to another one.
    handing_over,
    /// The saved conversation is no longer the one this checkpoint was taken
    /// from. Nothing was written; the saved one is the one to open.
    superseded,
    /// A newer product saved it in a format this build cannot read.
    newer_format,
    /// Nothing about sharing: an ordinary failure.
    other,
};

/// What a status other than OK says about sharing.
pub fn refusalOf(status_code: u32) Refusal {
    std.debug.assert(status_code != wire.STATUS_OK);
    const status = sdk.Status.fromCode(status_code) catch return .in_use;
    return switch (status) {
        .logical_session_conflict => .in_use,
        .session_handoff_in_progress => .handing_over,
        .checkpoint_superseded => .superseded,
        .transcript_format_unsupported => .newer_format,
        else => .other,
    };
}

pub const Refused = struct {
    /// As AgentCore gave it. Statuses alone do not tell every refusal apart;
    /// `kind` does.
    status_code: u32,
    refusal: Refusal,
    /// AgentCore's `{"error":"<kind>",…}`, or empty when it gave none.
    body: []u8,

    /// The `<kind>`, in `scratch`'s memory. Null without one.
    pub fn kind(self: *const Refused, scratch: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
        const Body = struct { @"error": []const u8 };
        const parsed = std.json.parseFromSliceLeaky(Body, scratch, self.body, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
        return parsed.@"error";
    }
};

/// The answer to one JSON call. Its bytes are the caller's.
pub const Reply = union(enum) {
    ok: []u8,
    refused: Refused,
    /// AgentCore broke its own contract. A write may or may not have happened.
    contract_violation,

    pub fn deinit(self: *Reply, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |bytes| allocator.free(bytes),
            .refused => |refused| allocator.free(refused.body),
            .contract_violation => {},
        }
        self.* = undefined;
    }
};

/// Makes one JSON call and copies its answer. `handle` is the Runtime's for
/// `types.JsonRequestFnV1` and the Session's for `types.SessionJsonRequestFnV1`.
/// Blocks for as long as AgentCore does, so never on the window's main thread.
/// Out of memory after the call leaves unsaid what AgentCore answered.
pub fn call(
    allocator: std.mem.Allocator,
    api: sdk.Api,
    function: anytype,
    handle: anytype,
    request_json: []const u8,
) std.mem.Allocator.Error!Reply {
    var result: wire.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    var diagnostic: wire.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    const status_code = function(handle, sdk.bytesView(request_json), &result, &diagnostic);
    defer for ([_]*wire.OwnedBytesV1{ &result, &diagnostic }) |buffer| {
        if (buffer.ptr != null or buffer.len != 0) api.bufferRelease()(buffer);
    };
    _ = sdk.borrowedBytes(.{ .ptr = diagnostic.ptr, .len = diagnostic.len }) catch return .contract_violation;
    const bytes = sdk.borrowedBytes(.{ .ptr = result.ptr, .len = result.len }) catch return .contract_violation;
    if (status_code != wire.STATUS_OK) return .{ .refused = .{
        .status_code = status_code,
        .refusal = refusalOf(status_code),
        .body = try allocator.dupe(u8, bytes),
    } };
    if (bytes.len == 0) return .contract_violation;
    return .{ .ok = try allocator.dupe(u8, bytes) };
}

/// What tells one message of a saved Session from another: SHA-256 over its
/// role and blocks. Where it stands, how it was delivered and who it came
/// from are left out, as AgentCore leaves them out when it compares messages.
/// `message` is one entry of `read_messages`, always read without image data.
pub fn messageDigest(allocator: std.mem.Allocator, message: std.json.Value) error{ OutOfMemory, InvalidMessage }![32]u8 {
    if (message != .object) return error.InvalidMessage;
    const role = message.object.get("role") orelse return error.InvalidMessage;
    const blocks = message.object.get("blocks") orelse return error.InvalidMessage;
    if (role != .string or blocks != .array) return error.InvalidMessage;
    const text = std.json.Stringify.valueAlloc(allocator, .{ .role = role, .blocks = Unmarked{ .blocks = blocks.array.items } }, .{}) catch return error.OutOfMemory;
    defer allocator.free(text);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return digest;
}

pub const run_context_head = "<system-reminder>\nThe host application provided the following context for this request:\n";
pub const run_context_foot = "\n      IMPORTANT: this context may or may not be relevant to your tasks. You should not respond to this context unless it is highly relevant to your task.\n</system-reminder>";

/// The blocks of a user's message without the context a Host gave its Run, such
/// as today's date. AgentCore keeps that in a block of its own, before the
/// input and in an envelope it alone writes, and does not report it as added.
/// The same text anywhere else, or with nothing after it, was typed.
pub fn typedBlocks(blocks: []const std.json.Value) []const std.json.Value {
    if (blocks.len < 2 or blocks[0] != .object) return blocks;
    const kind = blocks[0].object.get("type") orelse return blocks;
    const text = blocks[0].object.get("text") orelse return blocks;
    if (kind != .string or text != .string or !std.mem.eql(u8, kind.string, "text")) return blocks;
    const whole = text.string.len >= run_context_head.len + run_context_foot.len and
        std.mem.startsWith(u8, text.string, run_context_head) and std.mem.endsWith(u8, text.string, run_context_foot);
    return if (whole) blocks[1..] else blocks;
}

/// Blocks without AgentCore's own word on which text the Host added. It works
/// that out as it reads, not every version does, and the conversation is the
/// same with it and without.
const Unmarked = struct {
    blocks: []const std.json.Value,

    pub fn jsonStringify(self: Unmarked, writer: anytype) !void {
        try writer.beginArray();
        for (self.blocks) |block| {
            if (block != .object) {
                try writer.write(block);
                continue;
            }
            try writer.beginObject();
            var fields = block.object.iterator();
            while (fields.next()) |field| {
                if (std.mem.eql(u8, field.key_ptr.*, "host_injected")) continue;
                try writer.objectField(field.key_ptr.*);
                try writer.write(field.value_ptr.*);
            }
            try writer.endObject();
        }
        try writer.endArray();
    }
};

/// What tells one input from another: SHA-256 over the text a person or the
/// Host typed as it. Null for a message that starts no turn: a reply, a tool
/// result, or text the Host added.
pub fn inputDigest(message: std.json.Value) ?[32]u8 {
    if (message != .object) return null;
    const role = message.object.get("role") orelse return null;
    const blocks = message.object.get("blocks") orelse return null;
    if (role != .string or !std.mem.eql(u8, role.string, "user") or blocks != .array) return null;
    if (message.object.get("origin")) |origin| if (origin == .string and std.mem.eql(u8, origin.string, "host")) return null;
    if (answersTools(blocks.array.items)) return null;
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var typed = false;
    for (typedBlocks(blocks.array.items)) |block| {
        if (block != .object) continue;
        const kind = block.object.get("type") orelse continue;
        if (kind != .string) continue;
        if (std.mem.eql(u8, kind.string, "image")) typed = true;
        if (!std.mem.eql(u8, kind.string, "text")) continue;
        if (block.object.get("host_injected")) |injected| if (injected == .bool and injected.bool) continue;
        const text = block.object.get("text") orelse continue;
        if (text != .string) continue;
        hash.update(text.string);
        typed = true;
    }
    if (!typed) return null;
    return hash.finalResult();
}

/// Whether something was said here that has no digest: AgentCore takes a text
/// for one it added itself also by how it begins, and somebody may have typed
/// just that. Not so for a message AgentCore names as the Host's.
pub fn inputUnclear(message: std.json.Value) bool {
    if (inputDigest(message) != null or message != .object) return false;
    const role = message.object.get("role") orelse return false;
    const blocks = message.object.get("blocks") orelse return false;
    if (role != .string or !std.mem.eql(u8, role.string, "user") or blocks != .array) return false;
    if (message.object.get("origin")) |origin| if (origin == .string and std.mem.eql(u8, origin.string, "host")) return false;
    if (answersTools(blocks.array.items)) return false;
    for (typedBlocks(blocks.array.items)) |block| if (isKind(block, "text")) return true;
    return false;
}

/// Whether a user's message is what tools answered. Nobody typed the text
/// beside that: a hook said it, or AgentCore, and not always as its own.
pub fn answersTools(blocks: []const std.json.Value) bool {
    for (blocks) |block| if (isKind(block, "tool_result")) return true;
    return false;
}

fn isKind(block: std.json.Value, name: []const u8) bool {
    if (block != .object) return false;
    const kind = block.object.get("type") orelse return false;
    return kind == .string and std.mem.eql(u8, kind.string, name);
}

/// The same for an input that is only text.
pub fn textInputDigest(text: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return digest;
}

/// The turn message `at` begins, if it does. One whose text AgentCore takes for
/// its own by how it begins is a turn too, of which only the place is known:
/// left out, it would pass for the rest of the turn before. What AgentCore names
/// as the Host's own begins none.
pub fn turnAt(message: std.json.Value, at: u64) ?surface.SavedTurns.Turn {
    const input = inputDigest(message);
    if (input == null and !inputUnclear(message)) return null;
    return .{ .at = at, .input = input };
}

const turns_page = 500;

/// Reads where the turns of a saved Conversation begin, from message `from`
/// on. Null when AgentCore refused, or when another version was there on one
/// page than on the first.
pub fn readTurns(
    allocator: std.mem.Allocator,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    cwd: []const u8,
    session_id: []const u8,
    from: u64,
) std.mem.Allocator.Error!?surface.SavedTurns {
    var turns: std.ArrayList(surface.SavedTurns.Turn) = .empty;
    defer turns.deinit(allocator);
    var result: surface.SavedTurns = .{ .content_id = undefined, .count = 0, .before_digest = null, .last_digest = null, .turns = &.{} };
    // One message earlier, whose digest says whether what is before is kept.
    var offset = from -| 1;
    var first = true;
    while (true) {
        const request = std.json.Stringify.valueAlloc(allocator, .{
            .cwd = cwd,
            .session_id = session_id,
            .offset = offset,
            .limit = turns_page,
            .include_image_data = false,
        }, .{}) catch return error.OutOfMemory;
        defer allocator.free(request);
        var reply = try call(allocator, api, api.transcript().readMessages(), @as(?*wire.RuntimeHandle, runtime), request);
        defer reply.deinit(allocator);
        if (reply != .ok) return null;
        const Page = struct { content_id: []const u8, total: u64, next_offset: ?u64, messages: []const std.json.Value };
        const parsed = std.json.parseFromSlice(Page, allocator, reply.ok, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
        defer parsed.deinit();
        const page = parsed.value;
        const content_id = surface.SyncConfirmation.ContentId.from(page.content_id) orelse return null;
        if (first) {
            result.content_id = content_id;
            result.count = page.total;
        } else if (page.total != result.count or !std.mem.eql(u8, content_id.slice(), result.content_id.slice())) return null;
        first = false;
        for (page.messages, offset..) |message, at| {
            if (at + 1 == from or at + 1 == result.count) {
                const digest = messageDigest(allocator, message) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
                if (at + 1 == from) result.before_digest = digest;
                if (at + 1 == result.count) result.last_digest = digest;
            }
            if (at == from) result.first_unclear = inputUnclear(message);
            if (at >= from) if (turnAt(message, at)) |turn| try turns.append(allocator, turn);
        }
        const next = page.next_offset orelse break;
        if (next <= offset) return null;
        offset = next;
    }
    result.turns = try turns.toOwnedSlice(allocator);
    return result;
}

/// The digest of the last of `count` messages, read back from the version
/// `content_id` names. Null when it cannot be had: AgentCore refused, or the
/// saved copy is another version by now.
pub fn readTailDigest(
    allocator: std.mem.Allocator,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    cwd: []const u8,
    session_id: []const u8,
    count: u64,
    content_id: []const u8,
) std.mem.Allocator.Error!?[32]u8 {
    if (count == 0) return null;
    const request = std.json.Stringify.valueAlloc(allocator, .{
        .cwd = cwd,
        .session_id = session_id,
        .offset = count - 1,
        .limit = 1,
        .include_image_data = false,
    }, .{}) catch return error.OutOfMemory;
    defer allocator.free(request);
    var reply = try call(allocator, api, api.transcript().readMessages(), @as(?*wire.RuntimeHandle, runtime), request);
    defer reply.deinit(allocator);
    if (reply != .ok) return null;
    return tailDigest(allocator, reply.ok, count, content_id) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}

fn tailDigest(allocator: std.mem.Allocator, page: []const u8, count: u64, content_id: []const u8) error{ OutOfMemory, InvalidMessage }!?[32]u8 {
    const Page = struct { content_id: ?[]const u8 = null, total: u64, messages: []const std.json.Value };
    const parsed = std.json.parseFromSlice(Page, allocator, page, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidMessage,
    };
    defer parsed.deinit();
    const value = parsed.value;
    if (value.total != count or value.messages.len != 1 or !std.mem.eql(u8, value.content_id orelse return null, content_id)) return null;
    return try messageDigest(allocator, value.messages[0]);
}

/// Whether nobody has made the folder at `path` yet: the system says that it is
/// not there, and the nearest place above it that is there is a directory that
/// can be read. A link is never followed: one that leads nowhere stands for a
/// folder that is elsewhere, not for one still to be made.
pub fn isUnmade(io: std.Io, path: []const u8) bool {
    var place = path;
    while (true) {
        const stat = std.Io.Dir.cwd().statFile(io, place, .{ .follow_symlinks = false }) catch |err| {
            if (err != error.FileNotFound) return false;
            place = std.fs.path.dirname(place) orelse return false;
            continue;
        };
        if (place.len == path.len or stat.kind != .directory) return false;
        var directory = std.Io.Dir.openDirAbsolute(io, place, .{ .iterate = true }) catch return false;
        directory.close(io);
        return true;
    }
}

/// Whether the shared directory at `path` can take a new session. Making the
/// first one makes the directory; one that was `used` and is not there is gone,
/// and what would be made now in its place is another.
pub fn canBegin(io: std.Io, path: []const u8, used: bool) bool {
    var directory = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return !used and isUnmade(io, path);
    directory.close(io);
    return true;
}

/// Where sessions are kept on this machine, by AgentCore's own account.
pub const Directories = struct {
    arena: std.heap.ArenaAllocator.State,
    allocator: std.mem.Allocator,
    /// What every product shares: METASK_HOME's, else the default.
    shared: Place,
    /// What the configuration names for MetaCodes in this environment. Not
    /// what it uses: that is `in_use`.
    metacodes: Place,
    in_use: InUse,
    /// Whether MetaCodes' earlier directory has sessions the shared one lacks.
    unmoved: Unmoved,

    pub const Place = union(enum) {
        found: struct { path: []const u8, source: Source },
        failed: Failure,
    };

    pub const Source = enum {
        metask_home,
        default_shared,
        /// METACODES_SESSIONS_DIR.
        env,
        /// METACODES_HOME.
        state_env,
        /// MetaCodes' install record.
        state_install,
        /// One this build does not know.
        other,
    };

    pub const Failure = enum {
        no_home,
        not_absolute,
        /// The path cannot be told exactly: AgentCore's JSON replaces what is
        /// not UTF-8.
        not_utf8,
        unsupported_path,
        path_too_long,
        other,
    };

    pub const Unmoved = enum { some, none, unknown };

    /// Where MetaCodes really keeps its sessions, as far as AgentCore can tell
    /// from this process.
    pub const InUse = union(enum) {
        /// The directory configured for it, whether or not a start of
        /// MetaCodes has confirmed it.
        configured: []const u8,
        /// Its earlier directory, because the configured one cannot be
        /// written. Null when AgentCore does not name it.
        fell_back: ?[]const u8,
        /// It could not be told, or this AgentCore does not say.
        unknown,
    };

    pub fn deinit(self: *Directories) void {
        self.arena.promote(self.allocator).deinit();
        self.* = undefined;
    }
};

pub const DirectoriesError = error{ OutOfMemory, DirectoriesUnavailable };

/// Asks AgentCore for the directories. It needs no Runtime, creates nothing,
/// and reads the environment of this process. It can wait on a disk that does
/// not answer: call it from a background thread.
pub fn describeDirectories(allocator: std.mem.Allocator, api: sdk.Api) DirectoriesError!Directories {
    var reply = try call(allocator, api, api.runtime().describeDirectories(), @as(?*wire.RuntimeHandle, null), "{}");
    defer reply.deinit(allocator);
    return switch (reply) {
        .ok => |bytes| decodeDirectories(allocator, bytes),
        .refused, .contract_violation => error.DirectoriesUnavailable,
    };
}

pub fn decodeDirectories(allocator: std.mem.Allocator, encoded: []const u8) DirectoriesError!Directories {
    const Wire = struct {
        const Root = struct { path: ?[]const u8, source: ?[]const u8, @"error": ?[]const u8 };
        shared_sessions_root: Root,
        metacodes_sessions_root: Root,
        unmoved_legacy_sessions: []const u8,
        /// Read leniently: without it the directories still stand.
        metacodes_sessions_in_use: ?std.json.Value = null,

        fn text(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
            const value = object.get(name) orelse return null;
            return if (value == .string) value.string else null;
        }

        fn inUse(told: ?std.json.Value) Directories.InUse {
            const object = if (told) |value| (if (value == .object) value.object else return .unknown) else return .unknown;
            const state = std.meta.stringToEnum(enum { confirmed, unverified, fallback }, text(object, "state") orelse "") orelse return .unknown;
            const path = if (text(object, "path")) |value| (if (exact(value)) value else null) else null;
            return switch (state) {
                .confirmed, .unverified => .{ .configured = path orelse return .unknown },
                .fallback => .{ .fell_back = path },
            };
        }

        /// AgentCore writes U+FFFD for each byte that is not UTF-8.
        fn exact(path: []const u8) bool {
            return std.mem.indexOf(u8, path, &std.unicode.replacement_character_utf8) == null;
        }

        fn place(root: Root) Directories.Place {
            const path = root.path orelse return .{ .failed = failureOf(root.@"error" orelse "") };
            if (!exact(path)) return .{ .failed = .not_utf8 };
            return .{ .found = .{ .path = path, .source = std.meta.stringToEnum(Directories.Source, root.source orelse "") orelse .other } };
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena_state.deinit();
    const value = std.json.parseFromSliceLeaky(Wire, arena_state.allocator(), encoded, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.DirectoriesUnavailable,
    };
    return .{
        .arena = arena_state.state,
        .allocator = allocator,
        .shared = Wire.place(value.shared_sessions_root),
        .metacodes = Wire.place(value.metacodes_sessions_root),
        .in_use = Wire.inUse(value.metacodes_sessions_in_use),
        .unmoved = std.meta.stringToEnum(Directories.Unmoved, value.unmoved_legacy_sessions) orelse .unknown,
    };
}

fn failureOf(name: []const u8) Directories.Failure {
    const names = std.StaticStringMap(Directories.Failure).initComptime(.{
        .{ "NoStateRoot", .no_home },
        .{ "StateRootNotAbsolute", .not_absolute },
        .{ "StateRootVerbatimUnsupported", .unsupported_path },
        .{ "PathTooLong", .path_too_long },
    });
    return names.get(name) orelse .other;
}

test "what a status says about sharing, unknown ones included" {
    for ([_]struct { u32, Refusal }{
        .{ wire.STATUS_LOGICAL_SESSION_CONFLICT, .in_use },
        .{ wire.STATUS_SESSION_HANDOFF_IN_PROGRESS, .handing_over },
        .{ wire.STATUS_CHECKPOINT_SUPERSEDED, .superseded },
        .{ wire.STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED, .newer_format },
        .{ wire.STATUS_BUSY, .other },
        .{ wire.STATUS_CORE_ERROR, .other },
        .{ wire.STATUS_SESSION_HANDOFF_IN_PROGRESS + 1, .in_use },
        .{ std.math.maxInt(u32), .in_use },
    }) |case| try std.testing.expectEqual(case[1], refusalOf(case[0]));
}

test "a message is told by its role and blocks alone, and only in the version asked for" {
    const allocator = std.testing.allocator;
    const page = struct {
        fn text(comptime message: []const u8) []const u8 {
            return "{\"session_id\":\"s\",\"content_id\":\"9:a:b\",\"total\":3,\"offset\":2,\"next_offset\":null,\"messages\":[" ++ message ++ "]}";
        }
    };
    const blocks = "\"blocks\":[{\"type\":\"text\",\"text\":\"h\\u00e9llo\"},{\"type\":\"tool_use\",\"input\":{\"n\":1.50,\"big\":123456789012345678901}}]";
    const first = (try tailDigest(allocator, page.text("{\"index\":2,\"role\":\"user\",\"origin\":\"human\"," ++ blocks ++ "}"), 3, "9:a:b")).?;
    // Read again from another place, by another writer.
    try std.testing.expectEqual(first, (try tailDigest(allocator, page.text("{\"role\":\"user\"," ++ blocks ++ ",\"index\":7,\"origin\":null}"), 3, "9:a:b")).?);
    try std.testing.expect(!std.mem.eql(u8, &first, &(try tailDigest(allocator, page.text("{\"role\":\"assistant\"," ++ blocks ++ "}"), 3, "9:a:b")).?));
    try std.testing.expect(!std.mem.eql(u8, &first, &(try tailDigest(allocator, page.text("{\"role\":\"user\",\"blocks\":[]}"), 3, "9:a:b")).?));
    // Another version, another length, or no message at all says nothing.
    try std.testing.expectEqual(null, try tailDigest(allocator, page.text("{\"role\":\"user\",\"blocks\":[]}"), 3, "9:a:c"));
    try std.testing.expectEqual(null, try tailDigest(allocator, page.text("{\"role\":\"user\",\"blocks\":[]}"), 4, "9:a:b"));
    try std.testing.expectEqual(null, try tailDigest(allocator, page.text(""), 3, "9:a:b"));
    try std.testing.expectError(error.InvalidMessage, tailDigest(allocator, page.text("{\"role\":\"user\"}"), 3, "9:a:b"));
    try std.testing.expectError(error.InvalidMessage, tailDigest(allocator, "[]", 3, "9:a:b"));
}

test "an input is told by what was typed, without the context the Host gave with it" {
    const context = run_context_head ++ "# currentDate\nToday's date is 2026-12-24.\n" ++ run_context_foot;
    const Case = struct { texts: []const []const u8, input: []const u8 };
    for ([_]Case{
        .{ .texts = &.{"hi"}, .input = "hi" },
        .{ .texts = &.{ context, "hi" }, .input = "hi" },
        // The very same text, typed: alone, after the Host's, or after more.
        .{ .texts = &.{context}, .input = context },
        .{ .texts = &.{ context, context }, .input = context },
        .{ .texts = &.{ "hi", context }, .input = "hi" ++ context },
        // Not the whole envelope.
        .{ .texts = &.{ "look: " ++ context, "hi" }, .input = "look: " ++ context ++ "hi" },
        .{ .texts = &.{ context ++ " ok?", "hi" }, .input = context ++ " ok?hi" },
        .{ .texts = &.{ "<system-reminder>\nmine\n</system-reminder>", "hi" }, .input = "<system-reminder>\nmine\n</system-reminder>hi" },
        .{ .texts = &.{ run_context_head ++ "</system-reminder>", "hi" }, .input = run_context_head ++ "</system-reminder>hi" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.input});
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Block = struct { type: []const u8 = "text", text: []const u8, host_injected: bool = false };
        const blocks = try arena.alloc(Block, case.texts.len);
        for (blocks, case.texts) |*block, text| block.* = .{ .text = text };
        const message = try std.json.parseFromSliceLeaky(std.json.Value, arena, try std.json.Stringify.valueAlloc(arena, .{ .role = "user", .origin = "participant", .blocks = blocks }, .{}), .{});
        try std.testing.expectEqual(textInputDigest(case.input), inputDigest(message).?);
    }
}

test "a text AgentCore takes for its own is unclear, unless the message is the Host's" {
    const marked = "{\"type\":\"text\",\"text\":\"[progress update] and?\",\"host_injected\":true}";
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const with_context = try std.fmt.allocPrint(arena.allocator(), "{{\"role\":\"user\",\"origin\":\"participant\",\"blocks\":[{{\"type\":\"text\",\"text\":{f},\"host_injected\":true}},{s}]}}", .{ std.json.fmt(@as([]const u8, run_context_head ++ "# currentDate" ++ run_context_foot), .{}), marked });
    for ([_]struct { message: []const u8, unclear: bool }{
        .{ .message = "{\"role\":\"user\",\"origin\":\"participant\",\"blocks\":[" ++ marked ++ "]}", .unclear = true },
        .{ .message = "{\"role\":\"user\",\"blocks\":[" ++ marked ++ "]}", .unclear = true },
        .{ .message = with_context, .unclear = true },
        .{ .message = "{\"role\":\"user\",\"origin\":\"host\",\"blocks\":[" ++ marked ++ "]}", .unclear = false },
        .{ .message = "{\"role\":\"assistant\",\"blocks\":[" ++ marked ++ "]}", .unclear = false },
        .{ .message = "{\"role\":\"user\",\"blocks\":[{\"type\":\"tool_result\",\"content\":\"\"}," ++ marked ++ "]}", .unclear = false },
        .{ .message = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"hi\",\"host_injected\":false}," ++ marked ++ "]}", .unclear = false },
        .{ .message = "{\"role\":\"user\",\"blocks\":[]}", .unclear = false },
        .{ .message = "7", .unclear = false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.message});
        const message = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.message, .{});
        defer message.deinit();
        try std.testing.expectEqual(case.unclear, inputUnclear(message.value));
    }
}

test "a turn begins where somebody said something, also where it cannot be told what" {
    const typed = "{\"role\":\"user\",\"origin\":\"participant\",\"blocks\":[{\"type\":\"text\",\"text\":\"go on\",\"host_injected\":false}]}";
    const unclear = struct {
        fn after(comptime start: []const u8) []const u8 {
            return "{\"role\":\"user\",\"origin\":\"participant\",\"blocks\":[{\"type\":\"text\",\"text\":\"" ++ start ++ " go on\",\"host_injected\":true}]}";
        }
    }.after;
    const Turn = surface.SavedTurns.Turn;
    for ([_]struct { message: []const u8, turn: ?Turn }{
        .{ .message = typed, .turn = .{ .at = 7, .input = textInputDigest("go on") } },
        .{ .message = unclear("[progress update]"), .turn = .{ .at = 7, .input = null } },
        .{ .message = unclear("[delivery cadence]"), .turn = .{ .at = 7, .input = null } },
        .{ .message = unclear("[test integrity]"), .turn = .{ .at = 7, .input = null } },
        // What AgentCore says itself, in the middle of a turn or to begin one.
        .{ .message = "{\"role\":\"user\",\"origin\":\"host\",\"blocks\":[{\"type\":\"text\",\"text\":\"<task-notification>\",\"host_injected\":true}]}", .turn = null },
        .{ .message = "{\"role\":\"user\",\"origin\":\"participant\",\"blocks\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":\"\",\"is_error\":false}]}", .turn = null },
        .{ .message = "{\"role\":\"user\",\"origin\":\"participant\",\"blocks\":[{\"type\":\"later\",\"a\":1}]}", .turn = null },
        .{ .message = "{\"role\":\"assistant\",\"origin\":\"participant\",\"blocks\":[{\"type\":\"text\",\"text\":\"go on\",\"host_injected\":false}]}", .turn = null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.message});
        const message = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.message, .{});
        defer message.deinit();
        try std.testing.expectEqual(case.turn, turnAt(message.value, 7));
    }
}

test "a message has one digest whether or not AgentCore says what the Host added" {
    const allocator = std.testing.allocator;
    const digest = struct {
        fn of(comptime blocks: []const u8) ![32]u8 {
            const message = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"role\":\"user\",\"blocks\":" ++ blocks ++ "}", .{});
            defer message.deinit();
            return messageDigest(std.testing.allocator, message.value);
        }
    }.of;
    // What was stored for one before AgentCore said so.
    const stored = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"Today\"},{\"type\":\"text\",\"text\":\"hi\"},\"odd\"]}";
    const plain = try digest("[{\"type\":\"text\",\"text\":\"Today\"},{\"type\":\"text\",\"text\":\"hi\"},\"odd\"]");
    try std.testing.expectEqual(textInputDigest(stored), plain);
    try std.testing.expectEqual(plain, try digest("[{\"type\":\"text\",\"text\":\"Today\",\"host_injected\":true},{\"host_injected\":false,\"type\":\"text\",\"text\":\"hi\"},\"odd\"]"));
    // Everything else still counts, and so does the word in a text or deeper.
    for ([_][32]u8{
        try digest("[{\"type\":\"text\",\"text\":\"host_injected\"}]"),
        try digest("[{\"type\":\"text\",\"text\":\"\"}]"),
        try digest("[{\"type\":\"tool_use\",\"input\":{\"host_injected\":true}}]"),
        try digest("[{\"type\":\"tool_use\",\"input\":{}}]"),
    }, 0..) |one, index| for ([_][32]u8{ plain, try digest("[]") }) |other| {
        errdefer std.debug.print("{d}\n", .{index});
        try std.testing.expect(!std.mem.eql(u8, &one, &other));
    };
    try std.testing.expect(!std.mem.eql(u8, &try digest("[{\"input\":{\"host_injected\":true}}]"), &try digest("[{\"input\":{}}]")));
    try std.testing.expectError(error.InvalidMessage, messageDigest(allocator, .null));
}

test "a refusal's kind is read when there is one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "{\"error\":\"content_changed\",\"content_id\":\"none\"}", "content_changed" },
        .{ "", null },
        .{ "{\"error\":7}", null },
        .{ "not json", null },
    }) |case| {
        const refused: Refused = .{ .status_code = wire.STATUS_LOGICAL_SESSION_CONFLICT, .refusal = .in_use, .body = @constCast(case[0]) };
        const kind = try refused.kind(arena.allocator());
        if (case[1]) |expected| try std.testing.expectEqualStrings(expected, kind.?) else try std.testing.expect(kind == null);
    }
}

test "the directories as AgentCore tells them" {
    var told = try decodeDirectories(std.testing.allocator,
        \\{"shared_sessions_root":{"path":"/home/me/.metask/sessions","source":"default_shared","error":null},
        \\ "metacodes_sessions_root":{"path":"/srv/sessions","source":"env","error":null},
        \\ "unmoved_legacy_sessions":"some","added_later":{"a":1}}
    );
    defer told.deinit();
    try std.testing.expectEqualStrings("/home/me/.metask/sessions", told.shared.found.path);
    try std.testing.expectEqual(Directories.Source.default_shared, told.shared.found.source);
    try std.testing.expectEqualStrings("/srv/sessions", told.metacodes.found.path);
    try std.testing.expectEqual(Directories.Source.env, told.metacodes.found.source);
    try std.testing.expectEqual(Directories.Unmoved.some, told.unmoved);
}

test "a directory AgentCore cannot tell is not guessed" {
    for ([_]struct { []const u8, Directories.Failure }{
        .{ "NoStateRoot", .no_home },
        .{ "StateRootNotAbsolute", .not_absolute },
        .{ "StateRootVerbatimUnsupported", .unsupported_path },
        .{ "PathTooLong", .path_too_long },
        .{ "SomethingNew", .other },
    }) |case| {
        const encoded = try std.fmt.allocPrint(std.testing.allocator,
            \\{{"shared_sessions_root":{{"path":null,"source":null,"error":"{s}"}},
            \\ "metacodes_sessions_root":{{"path":"/new","source":"a_new_one","error":null}},"unmoved_legacy_sessions":"later"}}
        , .{case[0]});
        defer std.testing.allocator.free(encoded);
        var told = try decodeDirectories(std.testing.allocator, encoded);
        defer told.deinit();
        try std.testing.expectEqual(case[1], told.shared.failed);
        try std.testing.expectEqual(Directories.Source.other, told.metacodes.found.source);
        try std.testing.expectEqual(Directories.Unmoved.unknown, told.unmoved);
    }
    // AgentCore writes U+FFFD for each byte that is not UTF-8.
    var replaced = try decodeDirectories(std.testing.allocator,
        \\{"shared_sessions_root":{"path":"/home/\ufffd/.metask/sessions","source":"metask_home","error":null},
        \\ "metacodes_sessions_root":{"path":null,"source":null,"error":null},"unmoved_legacy_sessions":"none"}
    );
    defer replaced.deinit();
    try std.testing.expectEqual(Directories.Failure.not_utf8, replaced.shared.failed);
    try std.testing.expectEqual(Directories.Failure.other, replaced.metacodes.failed);
    for ([_][]const u8{ "", "[]", "{}", "{\"shared_sessions_root\":null}" }) |encoded|
        try std.testing.expectError(error.DirectoriesUnavailable, decodeDirectories(std.testing.allocator, encoded));
}

test "which directory MetaCodes uses is told, or unknown" {
    const InUse = Directories.InUse;
    for ([_]struct { []const u8, InUse }{
        .{ "", .unknown },
        .{ ",\"metacodes_sessions_in_use\":null", .unknown },
        .{ ",\"metacodes_sessions_in_use\":\"confirmed\"", .unknown },
        .{ ",\"metacodes_sessions_in_use\":{\"state\":\"unknown\",\"path\":null,\"basis\":null,\"reason\":null}", .unknown },
        .{ ",\"metacodes_sessions_in_use\":{\"state\":\"moved\",\"path\":\"/a\"}", .unknown },
        .{ ",\"metacodes_sessions_in_use\":{\"state\":\"confirmed\",\"path\":null}", .unknown },
        .{ ",\"metacodes_sessions_in_use\":{\"state\":\"confirmed\",\"path\":\"/\\ufffd\"}", .unknown },
        .{ ",\"metacodes_sessions_in_use\":{\"state\":\"confirmed\",\"path\":\"/a\",\"basis\":\"configuration\",\"reason\":null}", .{ .configured = "/a" } },
        .{ ",\"metacodes_sessions_in_use\":{\"state\":\"unverified\",\"path\":\"/a\",\"basis\":\"permissions\",\"reason\":null}", .{ .configured = "/a" } },
        .{ ",\"metacodes_sessions_in_use\":{\"state\":\"fallback\",\"path\":\"/b\",\"basis\":\"permissions\",\"reason\":\"not_writable\"}", .{ .fell_back = "/b" } },
        .{ ",\"metacodes_sessions_in_use\":{\"state\":\"fallback\",\"path\":null}", .{ .fell_back = null } },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const encoded = try std.mem.concat(std.testing.allocator, u8, &.{
            \\{"shared_sessions_root":{"path":"/a","source":"default_shared","error":null},
            \\ "metacodes_sessions_root":{"path":"/a","source":"default_shared","error":null},"unmoved_legacy_sessions":"none"
            ,
            case[0],
            "}",
        });
        defer std.testing.allocator.free(encoded);
        var told = try decodeDirectories(std.testing.allocator, encoded);
        defer told.deinit();
        try std.testing.expectEqualDeep(case[1], told.in_use);
        try std.testing.expectEqualStrings("/a", told.shared.found.path);
    }
}
