//! Product-owned MetaTeam inbox facts and policy. The inbox reads MetaTeam's
//! open API with the device authorization of the installed MetaTeam MCP
//! connection, into a device-local mirror kept per account scope. Reading
//! marks nothing read: only `POST /read` for what the user saw does.
//! Application resolves the authorization and runs the timer, the workers,
//! the mirror and HTTP; this aggregate owns which connection is MetaTeam, the
//! connection state, the identity, the unread facts, the sync work and when
//! it runs, and the conversation list. It never holds the device key.
const std = @import("std");
const log = @import("metawork_log_contract");
const http = @import("metawork_http_contract");
const sse = @import("metawork_http_sse");

/// The device-local mirror of the open API.
pub const cache_database_name = "message.sqlite";
pub const cache_schema = @embedFile("message/cache.sql");

pub const Limits = struct {
    /// Response bodies are parsed whole. These bound what is read from the
    /// network, not what the user can see: a page that does not fit is asked
    /// for again with a smaller `limit`.
    pub const unread_bytes = 256 * 1024;
    pub const messages_bytes = 4 * 1024 * 1024;
    /// A shared text file brings up to 200 KB of content, escaped.
    pub const detail_bytes = 1024 * 1024;
    /// Every member with their projects and current work.
    pub const people_bytes = 1024 * 1024;
    pub const json_depth = 16;
    /// Local conversation summaries per page, ordered by their latest activity.
    pub const list_page: u32 = 200;
    /// One screen of a conversation plus scrollback; earlier pages on request.
    pub const conversation_page: u32 = 50;
    pub const id_bytes = 128;
    pub const name_bytes = 256;
    /// A list row shows one line; the preview never carries a whole message
    /// into the snapshot.
    pub const preview_codepoints = 160;
    /// A message's text kept for display; the rest is read and dropped.
    pub const message_text_bytes = 1024 * 1024;
    /// One message on the wire, everything included. Past this a read stops
    /// for real: the only message that can hold a sync up.
    pub const entry_wire_bytes: u64 = 64 * 1024 * 1024;
    /// A read to the end commits this many messages, or this many kept bytes,
    /// at a time.
    pub const batch_entries = 200;
    pub const batch_retained_bytes = 1024 * 1024;
    /// A page asked for with `limit` is kept whole before it is committed;
    /// past either bound it is asked for again with half the limit.
    pub const page_retained_bytes = messages_bytes;
    pub const page_wire_bytes: u64 = 16 * 1024 * 1024;
    /// More recipients or linked ids than this make a message unreadable.
    pub const message_recipients = 1024;
    pub const message_links = 256;
    /// The first sync takes the newest this many; earlier ones come when
    /// the list or a conversation goes back.
    pub const first_sync_page: u32 = 500;
    /// The global list goes back this many at a time, halved while a page
    /// does not fit.
    pub const backfill_page: u32 = 500;
    /// What the user saw last in one conversation, kept until one of them
    /// is marked: the newest of them in conversation order is sent.
    pub const read_candidates = 4;
    pub const poll_interval_ms: u64 = 10_000;
    /// Returning to the foreground asks again only when the last answer is at
    /// least this old, so focus flapping cannot become a request loop.
    pub const resume_after_ms: u64 = 15_000;
    /// Background retry delays after consecutive failures; the last repeats.
    pub const retry_ms = [_]u64{ 30_000, 60_000, 120_000, 300_000 };
    /// A server's Retry-After counts up to this.
    pub const retry_after_max_ms: u64 = 300_000;
    /// One event of the long connection, its data. A hello carries the whole
    /// count and a read every message it marked; one past this is skipped
    /// and acted on by its type alone.
    pub const event_bytes = 256 * 1024;
    /// Room for the longest event type this client acts on.
    pub const event_type_bytes = 16;
    /// Read events waiting for the mirror. Past this the mirror is brought in
    /// line by syncing and reading the count instead.
    pub const read_queue = 32;
    /// Delays before the long connection is opened again after it ended;
    /// the last repeats.
    pub const stream_retry_ms = [_]u64{ 1_000, 2_000, 5_000, 10_000, 30_000 };
    /// A connection that stayed live this long starts the delays over when
    /// it ends. A shorter one goes on to the next delay, so a client pushed
    /// out by the account's connection limit does not push back every second.
    pub const stream_reset_after_ms: u64 = 60_000;
};

fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        pub const max = capacity;

        pub fn jsonStringify(self: @This(), writer: *std.json.Stringify) !void {
            try writer.write(self.slice());
        }

        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            const value = try std.json.innerParse([]const u8, allocator, source, options);
            if (value.len > capacity) return error.InvalidCharacter;
            return truncated(value);
        }

        /// Exact copy; an identity that does not fit is not this identity.
        pub fn init(value: []const u8) error{InvalidResponse}!@This() {
            if (value.len == 0 or value.len > capacity) return error.InvalidResponse;
            var result: @This() = .{ .len = value.len };
            @memcpy(result.bytes[0..value.len], value);
            return result;
        }

        /// Display text: cut at a UTF-8 boundary when it does not fit.
        pub fn truncated(value: []const u8) @This() {
            const cut = utf8Prefix(value, capacity);
            var result: @This() = .{ .len = cut.len };
            @memcpy(result.bytes[0..cut.len], cut);
            return result;
        }

        pub fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }

        pub fn eql(self: *const @This(), other: []const u8) bool {
            return std.mem.eql(u8, self.slice(), other);
        }
    };
}

/// The longest prefix of `value` that is at most `bytes` long and ends on a
/// UTF-8 boundary. `value` is valid UTF-8 (the JSON parser guarantees it).
pub fn utf8Prefix(value: []const u8, bytes: usize) []const u8 {
    if (value.len <= bytes) return value;
    var end = bytes;
    while (end > 0 and value[end] & 0xc0 == 0x80) end -= 1;
    return value[0..end];
}

/// `bytes` without an incomplete last UTF-8 sequence: what is left of a
/// valid string cut at a byte count.
pub fn utf8Whole(bytes: []const u8) []const u8 {
    var start = bytes.len;
    var back: usize = 0;
    while (start > 0 and back < 4) : (back += 1) {
        start -= 1;
        if (bytes[start] & 0xc0 != 0x80) break;
    }
    if (start == bytes.len) return bytes;
    const length = std.unicode.utf8ByteSequenceLength(bytes[start]) catch return bytes[0..start];
    return if (start + length <= bytes.len) bytes else bytes[0..start];
}

pub const Id = Text(Limits.id_bytes);
pub const Name = Text(Limits.name_bytes);
pub const Preview = Text(Limits.preview_codepoints * 4);

/// A u64 published as a decimal string; JSON numbers lose precision in JS.
pub const U64 = struct {
    value: u64,
    pub const wire_scalar = "u64WireInteger";

    pub fn jsonStringify(self: @This(), json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.print("\"{d}\"", .{self.value});
    }
};

// ---------------------------------------------------------------------------
// Which installed connection is MetaTeam.

/// MetaTeam's published MCP endpoint format is `<service>/agent/v1/mcp/k/<key>`.
/// The service may sit under a base path; its open API is `<base>/open/v1/...`.
pub const device_path = "/agent/v1/mcp/k/";

pub const DeviceEndpoint = struct {
    /// Scheme, authority and base path, without a trailing slash. Borrowed
    /// from the input URL.
    base: []const u8,
    /// The percent-decoded device key, written into the caller's buffer.
    key: []const u8,
};

/// Exact match against MetaTeam's own endpoint format. Host names and display
/// names take no part: a URL either has this shape or is not MetaTeam. The
/// caller owns and clears both the URL and the key buffer.
pub fn matchDeviceEndpoint(url: []const u8, key_buffer: []u8) ?DeviceEndpoint {
    for (url) |byte| if (byte <= 0x20 or byte >= 0x7f) return null;
    const uri = std.Uri.parse(url) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return null;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return null;
    const host = uri.host orelse return null;
    if (host.isEmpty()) return null;
    const authority = (std.mem.indexOf(u8, url, "://") orelse return null) + 3;
    const path_start = std.mem.indexOfScalarPos(u8, url, authority, '/') orelse return null;
    var path = url[path_start..];
    if (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
    const marker = std.mem.lastIndexOf(u8, path, device_path) orelse return null;
    const segment = path[marker + device_path.len ..];
    if (segment.len == 0 or std.mem.indexOfScalar(u8, segment, '/') != null) return null;
    const key = percentDecode(segment, key_buffer) orelse return null;
    // Sent as an Authorization header: visible ASCII only.
    for (key) |byte| if (byte < 0x21 or byte > 0x7e) {
        std.crypto.secureZero(u8, key_buffer);
        return null;
    };
    return .{ .base = url[0 .. path_start + marker], .key = key };
}

fn percentDecode(value: []const u8, output: []u8) ?[]const u8 {
    var length: usize = 0;
    var index: usize = 0;
    while (index < value.len) : (length += 1) {
        if (length >= output.len) return null;
        if (value[index] == '%') {
            if (index + 2 >= value.len) return null;
            const high = std.fmt.charToDigit(value[index + 1], 16) catch return null;
            const low = std.fmt.charToDigit(value[index + 2], 16) catch return null;
            output[length] = high * 16 + low;
            index += 3;
        } else {
            output[length] = value[index];
            index += 1;
        }
    }
    if (length == 0) return null;
    return output[0..length];
}

// ---------------------------------------------------------------------------
// Requests: MetaTeam's open API, `<base>/open/v1/...`.

/// `GET /open/v1/messages`. Without `peer`, every conversation; without
/// `limit`, everything in range, oldest first. With `limit`, the newest
/// that many in range, still oldest first. Bounds are strict.
pub const MessagesQuery = struct {
    peer: ?[]const u8 = null,
    after_id: ?[]const u8 = null,
    before_id: ?[]const u8 = null,
    after_ms: ?u64 = null,
    before_ms: ?u64 = null,
    limit: ?u32 = null,
};

/// A JSON body and, for a send, the request identity MetaTeam deduplicates
/// by. Borrowed for the call.
pub const Post = struct {
    body: []const u8,
    request_key: ?[]const u8 = null,
};

pub const Request = union(enum) {
    unread,
    me,
    /// The organization's current members, the user included.
    people,
    messages: MessagesQuery,
    task: []const u8,
    /// `POST /open/v1/messages`. Never resent by this client on its own:
    /// only the user's retry sends it again, under the same request key.
    send: Post,
    /// `POST /open/v1/read`: the only request that marks anything read.
    read: Post,
    /// `GET /open/v1/events`: the long connection. Its events are hints;
    /// what they tell is synced, never taken as it is.
    events,
};

/// `{"to":["<member id>"|"me"],"text":"..."}`.
pub fn writeSendBody(writer: *std.Io.Writer, to: []const u8, text: []const u8) std.Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("to");
    try json.beginArray();
    try json.write(to);
    try json.endArray();
    try json.objectField("text");
    try json.write(text);
    try json.endObject();
}

/// `{"peer":"<member id>"|"me","upTo":"<message id>"}`.
pub fn writeReadBody(writer: *std.Io.Writer, peer: []const u8, up_to: []const u8) std.Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("peer");
    try json.write(peer);
    try json.objectField("upTo");
    try json.write(up_to);
    try json.endObject();
}

/// A request key becomes the `X-Request-Id` header: a UUID or any other
/// short run of letters, digits and dashes.
pub fn validRequestKey(key: []const u8) bool {
    if (key.len < 8 or key.len > 64) return false;
    for (key) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
    return true;
}

/// A message is sent only with something in it.
pub fn sendableText(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len != 0 and std.unicode.utf8ValidateSlice(text);
}

/// The full request URL: the base of the bound connection plus the open API
/// path and query. Never carries the key; it travels as a Bearer header.
pub fn writeUrl(writer: *std.Io.Writer, base: []const u8, request: Request) std.Io.Writer.Error!void {
    try writer.writeAll(base);
    switch (request) {
        .unread => try writer.writeAll("/open/v1/unread"),
        .me => try writer.writeAll("/open/v1/me"),
        .people => try writer.writeAll("/open/v1/people"),
        .send => try writer.writeAll("/open/v1/messages"),
        .read => try writer.writeAll("/open/v1/read"),
        .events => try writer.writeAll("/open/v1/events"),
        .task => |id| {
            try writer.writeAll("/open/v1/tasks/");
            try writeComponent(writer, id);
        },
        .messages => |query| {
            try writer.writeAll("/open/v1/messages");
            var separator: u8 = '?';
            inline for (.{ .{ "peer", "peer" }, .{ "afterId", "after_id" }, .{ "beforeId", "before_id" } }) |param| {
                if (@field(query, param[1])) |value| {
                    try writer.print("{c}{s}=", .{ separator, param[0] });
                    try writeComponent(writer, value);
                    separator = '&';
                }
            }
            inline for (.{ .{ "after", "after_ms" }, .{ "before", "before_ms" } }) |param| {
                if (@field(query, param[1])) |value| {
                    try writer.print("{c}{s}={d}", .{ separator, param[0], value });
                    separator = '&';
                }
            }
            if (query.limit) |limit| try writer.print("{c}limit={d}", .{ separator, limit });
        },
    }
}

fn writeComponent(writer: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "-._~", byte) != null)
            try writer.writeByte(byte)
        else
            try writer.print("%{X:0>2}", .{byte});
    }
}

/// What one task, member or conversation read answered. It is that
/// request's outcome only: a task the key may not see says nothing about the
/// connection.
pub const RequestFailure = enum { forbidden, not_found, failed };

pub fn requestFailure(status: ?u16) RequestFailure {
    const value = status orelse return .failed;
    return switch (value) {
        401, 403 => .forbidden,
        404, 410 => .not_found,
        else => .failed,
    };
}

/// What one send's answer means. MetaTeam keeps the answer to a request key
/// and replays it for the same key, except a server error: so only `failed`
/// (no answer, or a server error) can turn out differently when the same
/// request is sent again. A refusal is the request's own outcome and never
/// the connection's.
pub fn sendState(status: ?u16) SendState {
    const value = status orelse return .failed;
    return switch (value) {
        200...299 => .sent,
        401, 403 => .forbidden,
        404, 410 => .not_found,
        400, 402, 405...409, 411...499 => .rejected,
        else => .failed,
    };
}

/// One member of the organization.
pub const Member = struct {
    id: Id,
    username: ?Name,
    name: Name,
};

/// `GET /open/v1/me`: the user in the current organization. A different
/// organization gives the same person another id.
pub fn parseMe(allocator: std.mem.Allocator, bytes: []const u8) ParseError!Member {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const data = try parseData(arena.allocator(), bytes, Limits.unread_bytes);
    if (data != .object) return error.InvalidResponse;
    const peer = try peerValue(data);
    return .{ .id = peer.id, .username = peer.username, .name = peer.name };
}

/// `GET /open/v1/people`: everyone but the user, once each by id.
pub fn parsePeople(allocator: std.mem.Allocator, bytes: []const u8, me: ?[]const u8) ParseError![]Member {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const data = try parseData(arena.allocator(), bytes, Limits.people_bytes);
    if (data != .object) return error.InvalidResponse;
    const list = data.object.get("people") orelse return error.InvalidResponse;
    if (list != .array) return error.InvalidResponse;
    var members: std.ArrayList(Member) = .empty;
    errdefer members.deinit(allocator);
    for (list.array.items) |entry| {
        const peer = peerValue(entry) catch continue;
        if (me) |id| if (peer.id.eql(id)) continue;
        for (members.items) |*seen| {
            if (seen.id.eql(peer.id.slice())) break;
        } else try members.append(allocator, .{ .id = peer.id, .username = peer.username, .name = peer.name });
    }
    return members.toOwnedSlice(allocator);
}

/// A task id becomes one path segment. Every byte is percent-encoded except
/// the unreserved ones, so only the dot segments could still move the path.
pub fn validTaskId(id: []const u8) bool {
    return id.len != 0 and !std.mem.eql(u8, id, ".") and !std.mem.eql(u8, id, "..");
}

// ---------------------------------------------------------------------------
// Responses. MetaTeam publishes no response schema: only the fields used here
// are read, by the names the development client used against the real
// service, and unknown fields are ignored. A missing or mistyped required
// field makes the whole response unusable.

/// `self` is a message the user sent to themself: from one of their own
/// agents to another, or a group message that also went to them.
pub const Direction = enum { in, out, self };

/// The conversation of what the user sent to themself. MetaTeam's own name
/// for it as a `peer`; never a member id.
pub const self_peer_id = "me";

pub const Peer = struct {
    id: Id,
    name: Name,
    /// The only name MetaTeam addresses a message to exactly; absent when
    /// the service did not report it or it does not fit.
    username: ?Name = null,
};

pub const PeerUnread = struct {
    peer: Peer,
    unread: u64,
    /// When their latest unread message arrived.
    last_at_ms: ?u64 = null,
};

/// One recipient of a message the user sent, and whether they read it.
pub const Recipient = struct {
    peer: Peer,
    read: bool,
    /// Null when unread, or read at a time this client cannot parse.
    read_at_ms: ?u64,
};

pub const Unread = struct {
    total: u64,
    by_peer: []PeerUnread,

    pub fn deinit(self: *Unread, allocator: std.mem.Allocator) void {
        allocator.free(self.by_peer);
        self.* = undefined;
    }
};

pub const Message = struct {
    id: Id,
    sent_at_ms: u64,
    direction: Direction,
    from: Peer,
    recipients: []const Recipient,
    text: []const u8,
    task_ids: []const Id,
    /// The text was longer than `Limits.message_text_bytes` and was cut.
    truncated: bool = false,
    /// Whether the user read a message they received, as MetaTeam said in
    /// this answer: `readAt: null` is unread, any other value read. Absent
    /// says nothing.
    read_state: ReadState = .unknown,
    /// The agent that sent it, as MetaTeam names it ("client@host").
    from_agent: ?Name = null,
    /// The conversations this message belongs to, seen from this user: what
    /// came in belongs to its sender, what went out to every recipient, and
    /// what went to the user themself to `me` and every other recipient.
    conversations: []const Peer,

    pub fn peers(self: *const Message) []const Peer {
        return self.conversations;
    }
};

/// The `me` conversation, named after the user as MetaTeam reports them.
pub fn selfPeer(from: Peer) Peer {
    return .{ .id = Id.init(self_peer_id) catch unreachable, .name = from.name, .username = from.username };
}

pub fn conversationPeers(a: std.mem.Allocator, kind: Direction, from: Peer, recipients: []const Recipient) ![]const Peer {
    if (kind == .in) return try a.dupe(Peer, &.{from});
    var peers: std.ArrayList(Peer) = .empty;
    if (kind == .self) try peers.append(a, selfPeer(from));
    for (recipients) |recipient| {
        const peer = recipient.peer;
        if (kind == .self and (peer.id.eql(from.id.slice()) or peer.id.eql(self_peer_id))) continue;
        try peers.append(a, peer);
    }
    return peers.items;
}

pub const Note = struct {
    text: []const u8,
    at_ms: ?u64,
    by: ?[]const u8,
};

pub const Child = struct {
    id: Id,
    name: []const u8,
    progress: ?[]const u8,
};

pub const TaskFacts = struct {
    id: ?Id,
    verified_kind: bool = false,
    name: []const u8,
    progress: ?[]const u8,
    state: ?[]const u8,
    path: ?[]const u8,
    description: ?[]const u8,
    assignees: []const []const u8,
    created_by: ?[]const u8,
    updated_at_ms: ?u64,
    last_note: ?Note,
    /// MetaTeam's latest notes, oldest first.
    notes: []const Note,
    children: []const Child,
};

pub const FileFacts = struct {
    id: ?Id,
    name: []const u8,
    tag: ?[]const u8,
    size: ?u64,
    mime: ?[]const u8,
    description: ?[]const u8,
    by: ?[]const u8,
    updated_at_ms: ?u64,
    path: ?[]const u8,
    /// Only for a small text file.
    content: ?[]const u8,
    /// A short-lived signed address. Application opens it in the system
    /// browser; it never reaches the Renderer.
    download_url: ?[]const u8,
};

pub const ProjectFile = struct {
    id: Id,
    name: []const u8,
    tag: ?[]const u8,
    size: ?u64,
    mime: ?[]const u8,
    by: ?[]const u8,
    updated_at_ms: ?u64,
};

pub const TagCount = struct {
    tag: []const u8,
    count: u64,
};

pub const ProjectFacts = struct {
    id: ?Id,
    name: []const u8,
    description: ?[]const u8,
    path: ?[]const u8,
    updated_at_ms: ?u64,
    files: []const ProjectFile,
    file_tags: []const TagCount,
};

/// What `/open/v1/tasks/{id}` answered: a message's linked id may name a
/// task, a shared file or a project.
pub const Detail = struct {
    arena: std.heap.ArenaAllocator,
    kind: union(enum) {
        task: TaskFacts,
        file: FileFacts,
        project: ProjectFacts,
    },

    /// The display view tolerates absent metadata. Linking a local Task needs
    /// positive evidence of both the kind and the current remote identifier.
    pub fn verifiedTaskId(self: *const Detail) ?Id {
        if (self.kind != .task or !self.kind.task.verified_kind) return null;
        const id = self.kind.task.id orelse return null;
        return if (validTaskId(id.slice())) id else null;
    }

    pub fn deinit(self: *Detail) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const ParseError = error{ InvalidResponse, OutOfMemory };

// Bound nesting before building the tree; the parser keeps grammar, escapes,
// Unicode and duplicate keys.
fn boundedJson(bytes: []const u8, max: usize) bool {
    if (bytes.len == 0 or bytes.len > max) return false;
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (bytes) |byte| {
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') quoted = false;
        } else switch (byte) {
            '"' => quoted = true,
            '{', '[' => {
                depth += 1;
                if (depth > Limits.json_depth) return false;
            },
            '}', ']' => {
                if (depth == 0) return false;
                depth -= 1;
            },
            else => {},
        }
    }
    return !quoted and depth == 0;
}

/// Numbers stay as their JSON text so an identifier is never routed through
/// a float: ids only compare equal and travel back verbatim.
fn parseData(arena: std.mem.Allocator, bytes: []const u8, max: usize) ParseError!std.json.Value {
    if (!boundedJson(bytes, max)) return error.InvalidResponse;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{
        .parse_numbers = false,
        .max_value_len = max,
        // Every string is copied: the response buffer is reused.
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    if (root != .object) return error.InvalidResponse;
    return root.object.get("data") orelse error.InvalidResponse;
}

/// MetaTeam ids may be JSON strings or numbers. Both become the same text:
/// a string as written, a number as its integer digits, never a float. The
/// Renderer receives ids only as strings, so a large numeric id cannot lose
/// precision in JavaScript and two messages are never confused.
fn idValue(value: std.json.Value) error{InvalidResponse}!Id {
    switch (value) {
        .string => |text| {
            for (text) |byte| if (byte < 0x21 or byte > 0x7e) return error.InvalidResponse;
            return Id.init(text);
        },
        .number_string => |text| {
            if (!integerText(text)) return error.InvalidResponse;
            return Id.init(text);
        },
        else => return error.InvalidResponse,
    }
}

fn integerText(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (byte < '0' or byte > '9') return false;
    return true;
}

fn countValue(value: std.json.Value) error{InvalidResponse}!u64 {
    const text = switch (value) {
        .number_string => |text| text,
        else => return error.InvalidResponse,
    };
    if (!integerText(text)) return error.InvalidResponse;
    return std.fmt.parseInt(u64, text, 10) catch error.InvalidResponse;
}

fn field(object: std.json.ObjectMap, name: []const u8) ?std.json.Value {
    const value = object.get(name) orelse return null;
    return if (value == .null) null else value;
}

fn nonEmptyString(value: ?std.json.Value) ?[]const u8 {
    const present = value orelse return null;
    if (present != .string or present.string.len == 0) return null;
    return present.string;
}

fn peerValue(value: std.json.Value) error{InvalidResponse}!Peer {
    if (value != .object) return error.InvalidResponse;
    const id = try idValue(value.object.get("id") orelse return error.InvalidResponse);
    // The development client showed `name`, then `username`.
    const username = nonEmptyString(field(value.object, "username"));
    const name = nonEmptyString(field(value.object, "name")) orelse username orelse id.slice();
    // A username is an address: kept exactly or not at all.
    return .{ .id = id, .name = .truncated(name), .username = if (username) |text| Name.init(text) catch null else null };
}

/// An optional instant: absent, null or unreadable is no time at all.
fn optionalTime(object: std.json.ObjectMap, names: []const []const u8) ?u64 {
    for (names) |name| if (field(object, name)) |value| return timeValue(value) catch null;
    return null;
}

/// The latest instant JavaScript can represent; a later one would break the
/// Renderer's dates.
pub const max_time_ms: u64 = 8_640_000_000_000_000;

fn timeValue(value: std.json.Value) error{InvalidResponse}!u64 {
    const at = try timeOf(value);
    return if (at > max_time_ms) error.InvalidResponse else at;
}

fn timeOf(value: std.json.Value) error{InvalidResponse}!u64 {
    return switch (value) {
        // MetaTeam reports instants as Unix milliseconds elsewhere.
        .number_string => |text| if (integerText(text))
            std.fmt.parseInt(u64, text, 10) catch error.InvalidResponse
        else
            error.InvalidResponse,
        .string => |text| parseIsoMilliseconds(text) orelse error.InvalidResponse,
        else => error.InvalidResponse,
    };
}

pub fn parseUnread(allocator: std.mem.Allocator, bytes: []const u8) ParseError!Unread {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return unreadValue(allocator, try parseData(arena.allocator(), bytes, Limits.unread_bytes));
}

/// `/unread`'s data, or a hello's `unread`: the same shape.
fn unreadValue(allocator: std.mem.Allocator, data: std.json.Value) ParseError!Unread {
    if (data != .object) return error.InvalidResponse;
    const total = try countValue(data.object.get("unread") orelse return error.InvalidResponse);
    const list = field(data.object, "byPeer");
    const items: []const std.json.Value = if (list) |value| switch (value) {
        .array => |array| array.items,
        else => return error.InvalidResponse,
    } else &.{};
    var by_peer: std.ArrayList(PeerUnread) = .empty;
    errdefer by_peer.deinit(allocator);
    try by_peer.ensureTotalCapacity(allocator, items.len);
    for (items) |item| {
        if (item != .object) return error.InvalidResponse;
        const peer = try peerValue(item.object.get("peer") orelse return error.InvalidResponse);
        const unread = try countValue(item.object.get("unread") orelse return error.InvalidResponse);
        const last_at = optionalTime(item.object, &.{ "lastAt", "lastTime" });
        // Ids are compared as text, so `7` and `"7"` are one member: one row,
        // its counts added, rather than two rows with the same key.
        for (by_peer.items) |*existing| {
            if (existing.peer.id.eql(peer.id.slice())) {
                existing.unread +|= unread;
                if (last_at) |at| existing.last_at_ms = @max(at, existing.last_at_ms orelse 0);
                break;
            }
        } else by_peer.appendAssumeCapacity(.{ .peer = peer, .unread = unread, .last_at_ms = last_at });
    }
    return .{ .total = total, .by_peer = try by_peer.toOwnedSlice(allocator) };
}

// ---------------------------------------------------------------------------
// Messages read entry by entry, as the answer arrives.

pub const ReadState = enum { unread, read, unknown };

/// The version of these reading rules. Every row records the version that
/// read it, so a later version can find the invalid rows an older one left.
pub const parser_version: u32 = 1;

/// Why a message with an id cannot be shown: its fields are missing,
/// mistyped or new to this client, or it carries the device key.
pub const UnusableReason = enum { invalid, credential };

/// A message kept without its content: the user sees one fixed line for it,
/// and it counts as seen like any other.
pub const Unusable = struct {
    id: Id,
    sent_at_ms: u64,
    reason: UnusableReason,
    /// As for a message: whether the user read it, when that could be read.
    read_state: ReadState = .unknown,
    /// Where it shows. Empty when neither its sender nor any recipient could
    /// be read: then it shows nowhere.
    conversations: []const Peer,
};

/// One element of `data.messages`, in the order MetaTeam sent it.
pub const Entry = union(enum) {
    message: Message,
    unusable: Unusable,
    /// No readable id: nothing can be kept or shown. Counted only.
    unidentified,

    pub fn id(self: *const Entry) ?[]const u8 {
        return switch (self.*) {
            .message => |*message| message.id.slice(),
            .unusable => |*unusable| unusable.id.slice(),
            .unidentified => null,
        };
    }

    pub fn sentAt(self: *const Entry) ?u64 {
        return switch (self.*) {
            .message => |message| message.sent_at_ms,
            .unusable => |unusable| unusable.sent_at_ms,
            .unidentified => null,
        };
    }

    pub fn conversations(self: *const Entry) []const Peer {
        return switch (self.*) {
            .message => |message| message.conversations,
            .unusable => |unusable| unusable.conversations,
            .unidentified => &.{},
        };
    }
};

/// Application's check for its device key inside every decoded string.
/// Product only learns whether a string matched, never the key.
pub const Screen = struct {
    context: *anyopaque,
    /// A new string starts: forget the overlap kept from the last one.
    reset_fn: *const fn (*anyopaque) void,
    /// The next decoded bytes of the current string, dropped ones included;
    /// true once the key appeared in the string so far.
    feed_fn: *const fn (*anyopaque, []const u8) bool,
};

/// Completed entries, owned by their arena.
pub const Batch = struct {
    arena: std.heap.ArenaAllocator,
    entries: []Entry,
    /// What these entries keep in memory, roughly: text and names.
    retained: usize,

    pub fn deinit(self: *Batch) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Reads `{"data":{"messages":[...]}}`, or the single `{"data":{"message":
/// {...}}}` a send answers with, from bytes as they arrive. Each element is
/// judged alone: a malformed one or one carrying the key becomes an
/// `Unusable` row, one without an id is counted and dropped, and only the
/// JSON grammar, the shape around the list, or a bound can fail the read.
pub const MessageStream = struct {
    pub const Shape = enum { list, single };
    pub const Options = struct {
        shape: Shape = .list,
        /// The member the answer belongs to: what they sent is no
        /// conversation of theirs.
        me: ?Id = null,
        screen: ?Screen = null,
        /// When an unusable entry's own time cannot be read and no other
        /// entry has one: the request's anchor, such as the cursor it
        /// continued from.
        anchor_ms: ?u64 = null,
        /// A page asked for with `limit` is kept whole: past these the read
        /// stops as `PageTooLarge`. A read to the end has none.
        page: ?struct { retained: usize, wire: u64 } = null,
        entry_wire: u64 = Limits.entry_wire_bytes,
    };
    pub const Error = error{
        OutOfMemory,
        /// Not JSON, or not the shape around the list.
        InvalidResponse,
        /// One message on the wire is larger than `entry_wire`.
        EntryTooLarge,
        /// The page as a whole is over its bounds.
        PageTooLarge,
    };

    allocator: std.mem.Allocator,
    options: Options,
    scanner: std.json.Scanner,
    frames: [Limits.json_depth]Frame = undefined,
    depth: usize = 0,
    /// Containers open inside a skipped one. They take no frame, so however
    /// deep a value nobody reads goes, it never ends the read.
    skipped: usize = 0,
    /// Bytes of earlier inputs; the scanner's cursor counts the current one.
    consumed: u64 = 0,
    done: bool = false,
    /// The shape around the list was there: `data` and its list or message.
    found: bool = false,

    batch: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    batch_retained: usize = 0,
    /// Leading entries waiting for a later entry's time.
    unresolved: usize = 0,
    last_time: ?u64 = null,

    /// Every element of the list, whatever it held.
    raw: usize = 0,
    unidentified: usize = 0,
    invalid: usize = 0,
    credential: usize = 0,

    /// The element being read.
    entry: std.heap.ArenaAllocator,
    builder: Builder = .{},
    entry_start: u64 = 0,
    /// The string or number being read, bounded by what it is for.
    value: std.ArrayList(u8) = .empty,
    value_cap: usize = 0,
    value_over: bool = false,
    value_is_key: bool = false,
    /// A string or number is being read; its first fragment starts it.
    in_value: bool = false,

    const Kind = enum { root, data, list, entry, from, recipients, recipient, task_ids, skip };
    const Key = enum { none, other, data, messages, message, id, at, time, direction, from, text, taskIds, recipients, readAt, fromAgent, username, name };
    const Frame = struct { kind: Kind, object: bool, key: Key = .none, expect_key: bool = true };

    const PeerBuilder = struct {
        id: ?Id = null,
        bad: bool = false,
        name: ?Name = null,
        username: ?Name = null,
        read_state: ReadState = .unknown,
        read_at_ms: ?u64 = null,

        fn peer(self: *const PeerBuilder) ?Peer {
            if (self.bad) return null;
            const id = self.id orelse return null;
            return .{ .id = id, .name = self.name orelse self.username orelse .truncated(id.slice()), .username = self.username };
        }
    };

    const Builder = struct {
        id: ?Id = null,
        at_ms: ?u64 = null,
        time_ms: ?u64 = null,
        direction: ?Direction = null,
        from: ?Peer = null,
        text: ?[]const u8 = null,
        truncated: bool = false,
        recipients: std.ArrayList(Recipient) = .empty,
        task_ids: std.ArrayList(Id) = .empty,
        read_state: ReadState = .unknown,
        from_agent: ?Name = null,
        /// A required field is missing or mistyped, or a value is new.
        invalid: bool = false,
        credential: bool = false,
        retained: usize = 0,
        peer: PeerBuilder = .{},
    };

    pub fn init(allocator: std.mem.Allocator, options: Options) MessageStream {
        return .{
            .allocator = allocator,
            .options = options,
            .scanner = .initStreaming(allocator),
            .batch = .init(allocator),
            .entry = .init(allocator),
        };
    }

    pub fn deinit(self: *MessageStream) void {
        self.scanner.deinit();
        self.batch.deinit();
        self.entry.deinit();
        self.value.deinit(self.allocator);
        self.* = undefined;
    }

    /// The next bytes of the answer. Completed entries wait for `take`.
    pub fn feed(self: *MessageStream, bytes: []const u8) Error!void {
        self.scanner.feedInput(bytes);
        try self.drain();
        self.consumed += bytes.len;
    }

    /// The answer ended. It must have been one whole document of the shape.
    pub fn finish(self: *MessageStream) Error!void {
        self.scanner.endInput();
        try self.drain();
        if (!self.done or !self.found) return error.InvalidResponse;
        self.resolve(self.options.anchor_ms orelse 0);
    }

    /// Entries completed so far, oldest first. Empty while the leading ones
    /// still wait for a time from a later entry.
    pub fn pending(self: *const MessageStream) usize {
        return if (self.unresolved != 0) 0 else self.entries.items.len;
    }

    /// What the pending entries keep in memory.
    pub fn retained(self: *const MessageStream) usize {
        return self.batch_retained;
    }

    /// Moves the completed entries out.
    pub fn take(self: *MessageStream) Batch {
        if (self.unresolved != 0) return .{ .arena = .init(self.allocator), .entries = &.{}, .retained = 0 };
        const result: Batch = .{ .arena = self.batch, .entries = self.entries.items, .retained = self.batch_retained };
        self.batch = .init(self.allocator);
        self.entries = .empty;
        self.batch_retained = 0;
        return result;
    }

    fn position(self: *const MessageStream) u64 {
        return self.consumed + self.scanner.cursor;
    }

    fn drain(self: *MessageStream) Error!void {
        while (!self.done) {
            const token = self.scanner.next() catch |err| switch (err) {
                error.BufferUnderrun => break,
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidResponse,
            };
            if (token == .end_of_document) {
                self.done = true;
                break;
            }
            try self.handle(token);
            try self.bounds();
        }
        try self.bounds();
    }

    fn bounds(self: *const MessageStream) Error!void {
        const at = self.position();
        if (self.inEntry() and at - self.entry_start > self.options.entry_wire) return error.EntryTooLarge;
        if (self.options.page) |page| {
            if (at > page.wire) return error.PageTooLarge;
            if (self.batch_retained + self.builder.retained + self.value.items.len > page.retained) return error.PageTooLarge;
        }
    }

    fn inEntry(self: *const MessageStream) bool {
        for (self.frames[0..self.depth]) |frame| if (frame.kind == .entry) return true;
        return false;
    }

    fn top(self: *MessageStream) ?*Frame {
        return if (self.depth == 0) null else &self.frames[self.depth - 1];
    }

    fn push(self: *MessageStream, frame: Frame) Error!void {
        if (self.depth == self.frames.len) return error.InvalidResponse;
        self.frames[self.depth] = frame;
        self.depth += 1;
    }

    fn handle(self: *MessageStream, token: std.json.Token) Error!void {
        if (self.skipped != 0) return self.skipNested(token);
        switch (token) {
            .object_begin, .array_begin => {
                if (self.top()) |parent| if (parent.kind == .skip) {
                    self.skipped = 1;
                    return;
                };
                const object = token == .object_begin;
                const kind = try self.open(object);
                if (kind == .entry) self.beginEntry();
                if (kind == .from or kind == .recipient) self.builder.peer = .{};
                try self.push(.{ .kind = kind, .object = object });
            },
            .object_end, .array_end => {
                const frame = self.frames[self.depth - 1];
                self.depth -= 1;
                try self.close(frame.kind);
                self.valueDone();
            },
            .partial_string, .partial_number => |bytes| try self.fragment(bytes),
            inline .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => |bytes| try self.fragment(&bytes),
            .string, .number => |bytes| {
                try self.fragment(bytes);
                try self.scalar(if (token == .string) .string else .number);
            },
            .true, .false => try self.literal(if (token == .true) .true else .false),
            .null => try self.literal(.null),
            else => return error.InvalidResponse,
        }
    }

    /// Inside a container nested in a skipped one: only its depth counts,
    /// and its text still passes the key screen.
    fn skipNested(self: *MessageStream, token: std.json.Token) Error!void {
        switch (token) {
            .object_begin, .array_begin => self.skipped += 1,
            .object_end, .array_end => {
                self.skipped -= 1;
                // The nested container was one value of the skipped one.
                if (self.skipped == 0) self.valueDone();
            },
            .partial_string, .partial_number => |bytes| self.screenNested(bytes),
            inline .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => |bytes| self.screenNested(&bytes),
            .string, .number => |bytes| {
                self.screenNested(bytes);
                self.in_value = false;
            },
            .true, .false, .null => {},
            else => return error.InvalidResponse,
        }
    }

    fn screenNested(self: *MessageStream, bytes: []const u8) void {
        const screen = self.options.screen orelse return;
        if (!self.inEntry()) return;
        if (!self.in_value) {
            self.in_value = true;
            screen.reset_fn(screen.context);
        }
        if (screen.feed_fn(screen.context, bytes)) self.builder.credential = true;
    }

    /// What a container opened here is, from where it opened.
    fn open(self: *MessageStream, object: bool) Error!Kind {
        const parent = self.top() orelse return if (object) .root else error.InvalidResponse;
        if (parent.object and parent.expect_key) return error.InvalidResponse;
        return switch (parent.kind) {
            .root => if (parent.key == .data) (if (object) .data else error.InvalidResponse) else .skip,
            .data => switch (parent.key) {
                .messages => if (self.options.shape == .list) (if (object) error.InvalidResponse else found: {
                    self.found = true;
                    break :found .list;
                }) else .skip,
                .message => if (self.options.shape == .single) (if (object) found: {
                    self.found = true;
                    break :found .entry;
                } else error.InvalidResponse) else .skip,
                else => .skip,
            },
            .list => {
                self.raw += 1;
                if (object) return .entry;
                // An element that is no object has no id.
                self.unidentified += 1;
                return .skip;
            },
            .entry => switch (parent.key) {
                .from => if (object) .from else invalid: {
                    self.builder.invalid = true;
                    break :invalid .skip;
                },
                .recipients => if (!object) .recipients else invalid: {
                    self.builder.invalid = true;
                    break :invalid .skip;
                },
                .taskIds => if (!object) .task_ids else invalid: {
                    self.builder.invalid = true;
                    break :invalid .skip;
                },
                // Present means an agent sent it, whatever its value.
                .fromAgent => agent: {
                    self.builder.from_agent = .truncated("agent");
                    break :agent .skip;
                },
                .text, .id, .at, .time, .direction => invalid: {
                    self.builder.invalid = true;
                    break :invalid .skip;
                },
                else => .skip,
            },
            .recipients => if (object) .recipient else invalid: {
                self.builder.invalid = true;
                break :invalid .skip;
            },
            .task_ids => invalid: {
                self.builder.invalid = true;
                break :invalid .skip;
            },
            .from, .recipient => bad: {
                if (parent.key == .id) self.builder.peer.bad = true;
                break :bad .skip;
            },
            .skip => .skip,
        };
    }

    fn close(self: *MessageStream, kind: Kind) Error!void {
        switch (kind) {
            .entry => try self.endEntry(),
            .from => {
                const peer = self.builder.peer.peer();
                if (peer == null) self.builder.invalid = true;
                self.builder.from = peer;
            },
            .recipient => {
                const b = &self.builder;
                const peer = b.peer.peer() orelse {
                    b.invalid = true;
                    return;
                };
                const read = b.peer.read_state == .read;
                // The same member twice is one recipient, read if either says so.
                for (b.recipients.items) |*seen| if (seen.peer.id.eql(peer.id.slice())) {
                    if (read and !seen.read) seen.* = .{ .peer = seen.peer, .read = true, .read_at_ms = b.peer.read_at_ms };
                    return;
                };
                if (b.recipients.items.len == Limits.message_recipients) {
                    b.invalid = true;
                    return;
                }
                try b.recipients.append(self.entry.allocator(), .{ .peer = peer, .read = read, .read_at_ms = if (read) b.peer.read_at_ms else null });
                b.retained += @sizeOf(Recipient);
            },
            else => {},
        }
    }

    /// A value ended in the current container: the next string of an object
    /// is a key again.
    fn valueDone(self: *MessageStream) void {
        if (self.top()) |frame| if (frame.object) {
            frame.expect_key = true;
            frame.key = .none;
        };
    }

    fn startValue(self: *MessageStream) void {
        const frame = self.top() orelse return;
        self.value_is_key = frame.object and frame.expect_key;
        self.value_over = false;
        self.value.clearRetainingCapacity();
        self.value_cap = if (self.value_is_key) 16 else switch (frame.kind) {
            .entry => switch (frame.key) {
                .text => Limits.message_text_bytes,
                .id => Id.max,
                .fromAgent => Name.max,
                .at, .time, .direction, .readAt => 64,
                else => 0,
            },
            .from, .recipient => switch (frame.key) {
                .id => Id.max,
                .name, .username => Name.max,
                .readAt => 64,
                else => 0,
            },
            .task_ids => Id.max,
            else => 0,
        };
        if (self.options.screen) |screen| if (self.inEntry()) screen.reset_fn(screen.context);
    }

    fn fragment(self: *MessageStream, bytes: []const u8) Error!void {
        if (!self.in_value) {
            self.in_value = true;
            self.startValue();
        }
        if (self.options.screen) |screen| if (self.inEntry() and screen.feed_fn(screen.context, bytes)) {
            self.builder.credential = true;
        };
        const room = self.value_cap -| self.value.items.len;
        if (bytes.len > room) self.value_over = true;
        try self.value.appendSlice(self.allocator, bytes[0..@min(room, bytes.len)]);
    }

    const Scalar = enum { string, number };

    fn scalar(self: *MessageStream, kind: Scalar) Error!void {
        defer self.in_value = false;
        const frame = self.top() orelse return error.InvalidResponse;
        const bytes = self.value.items;
        if (self.value_is_key) {
            frame.key = if (self.value_over) .other else std.meta.stringToEnum(Key, bytes) orelse .other;
            if (frame.key == .none) frame.key = .other;
            frame.expect_key = false;
            return;
        }
        defer self.valueDone();
        const b = &self.builder;
        switch (frame.kind) {
            .entry => switch (frame.key) {
                .id => b.id = self.idOf(kind, bytes),
                .at => b.at_ms = self.timeOf(kind, bytes),
                .time => b.time_ms = self.timeOf(kind, bytes),
                .direction => {
                    b.direction = if (kind == .string and !self.value_over) std.meta.stringToEnum(Direction, bytes) else null;
                    if (b.direction == null) b.invalid = true;
                },
                .text => {
                    if (kind != .string) {
                        b.invalid = true;
                        return;
                    }
                    b.text = try self.entry.allocator().dupe(u8, if (self.value_over) utf8Whole(bytes) else bytes);
                    b.truncated = self.value_over;
                    b.retained += b.text.?.len;
                },
                .readAt => b.read_state = .read,
                .fromAgent => b.from_agent = .truncated(if (bytes.len == 0) "agent" else utf8Whole(bytes)),
                else => {},
            },
            .from, .recipient => switch (frame.key) {
                .id => {
                    b.peer.id = self.idOf(kind, bytes);
                    if (b.peer.id == null) b.peer.bad = true;
                },
                .name => if (kind == .string and bytes.len != 0) {
                    b.peer.name = .truncated(utf8Whole(bytes));
                },
                // A username is an address: kept exactly or not at all.
                .username => if (kind == .string and bytes.len != 0 and !self.value_over) {
                    b.peer.username = Name.init(bytes) catch null;
                },
                .readAt => {
                    b.peer.read_state = .read;
                    b.peer.read_at_ms = self.timeOf(kind, bytes);
                },
                else => {},
            },
            .task_ids => {
                const id = self.idOf(kind, bytes) orelse {
                    b.invalid = true;
                    return;
                };
                for (b.task_ids.items) |*seen| if (seen.eql(id.slice())) return;
                if (b.task_ids.items.len == Limits.message_links) {
                    b.invalid = true;
                    return;
                }
                try b.task_ids.append(self.entry.allocator(), id);
            },
            .list => {
                // A bare string or number in the list has no id.
                self.raw += 1;
                self.unidentified += 1;
            },
            else => {},
        }
    }

    const Literal = enum { true, false, null };

    fn literal(self: *MessageStream, value: Literal) Error!void {
        const frame = self.top() orelse return error.InvalidResponse;
        if (frame.object and frame.expect_key) return error.InvalidResponse;
        defer self.valueDone();
        const b = &self.builder;
        switch (frame.kind) {
            .entry => switch (frame.key) {
                .readAt => b.read_state = if (value == .null) .unread else .read,
                .fromAgent => if (value != .null) {
                    b.from_agent = .truncated("agent");
                },
                // Absent and null lists are empty.
                .recipients, .taskIds => if (value != .null) {
                    b.invalid = true;
                },
                .id, .at, .time, .direction, .text, .from => b.invalid = true,
                else => {},
            },
            .from, .recipient => switch (frame.key) {
                .id => b.peer.bad = true,
                .readAt => b.peer.read_state = if (value == .null) .unread else .read,
                else => {},
            },
            .task_ids => b.invalid = true,
            .list => {
                self.raw += 1;
                self.unidentified += 1;
            },
            else => {},
        }
    }

    /// A string as written, or a number as its integer digits; never a float.
    fn idOf(self: *const MessageStream, kind: Scalar, bytes: []const u8) ?Id {
        if (self.value_over or bytes.len == 0) return null;
        switch (kind) {
            .string => for (bytes) |byte| if (byte < 0x21 or byte > 0x7e) return null,
            .number => if (!integerText(bytes)) return null,
        }
        return Id.init(bytes) catch null;
    }

    fn timeOf(self: *const MessageStream, kind: Scalar, bytes: []const u8) ?u64 {
        if (self.value_over) return null;
        const at = switch (kind) {
            .number => if (integerText(bytes)) std.fmt.parseInt(u64, bytes, 10) catch return null else return null,
            .string => parseIsoMilliseconds(bytes) orelse return null,
        };
        return if (at > max_time_ms) null else at;
    }

    fn beginEntry(self: *MessageStream) void {
        _ = self.entry.reset(.retain_capacity);
        self.builder = .{};
        self.entry_start = self.position();
    }

    fn endEntry(self: *MessageStream) Error!void {
        const b = &self.builder;
        const time = b.at_ms orelse b.time_ms;
        if (time) |at| self.last_time = at;
        const id = b.id orelse {
            self.unidentified += 1;
            return self.timed(time);
        };
        const a = self.batch.allocator();
        if (!b.credential and !b.invalid) usable: {
            const direction = b.direction orelse break :usable;
            const from = b.from orelse break :usable;
            const text = b.text orelse break :usable;
            const sent_at = time orelse break :usable;
            // What went out belongs to its recipients; without any, nowhere.
            if (direction == .out and b.recipients.items.len == 0) break :usable;
            const recipients = try a.dupe(Recipient, b.recipients.items);
            try self.entries.append(a, .{ .message = .{
                .id = id,
                .sent_at_ms = sent_at,
                .direction = direction,
                .from = from,
                .recipients = recipients,
                .text = try a.dupe(u8, text),
                .truncated = b.truncated,
                .task_ids = try a.dupe(Id, b.task_ids.items),
                .read_state = if (direction == .out) .unknown else b.read_state,
                .from_agent = b.from_agent,
                .conversations = try conversationPeers(a, direction, from, recipients),
            } });
            self.batch_retained += b.retained + @sizeOf(Entry);
            return self.timed(time);
        }
        const reason: UnusableReason = if (b.credential) .credential else .invalid;
        if (reason == .credential) self.credential += 1 else self.invalid += 1;
        try self.entries.append(a, .{ .unusable = .{
            .id = id,
            .sent_at_ms = time orelse self.last_time orelse 0,
            .reason = reason,
            .read_state = b.read_state,
            .conversations = try self.unusablePeers(a),
        } });
        self.batch_retained += @sizeOf(Entry);
        if (time == null and self.last_time == null) self.unresolved += 1 else self.timed(time);
    }

    /// An entry with this time completed: leading entries waiting for one
    /// take it.
    fn timed(self: *MessageStream, time: ?u64) void {
        if (time) |at| self.resolve(at);
    }

    fn resolve(self: *MessageStream, at: u64) void {
        if (self.unresolved == 0) return;
        for (self.entries.items) |*entry| switch (entry.*) {
            .unusable => |*unusable| if (unusable.sent_at_ms == 0) {
                unusable.sent_at_ms = at;
            },
            else => {},
        };
        self.unresolved = 0;
    }

    /// Where an unusable message shows. A readable direction places it as
    /// any message; otherwise it goes to its sender, unless that is the
    /// user, and to every readable recipient who is not the user.
    fn unusablePeers(self: *MessageStream, a: std.mem.Allocator) Error![]const Peer {
        const b = &self.builder;
        if (b.direction) |direction| if (b.from) |from| {
            if (direction == .in or b.recipients.items.len != 0) return conversationPeers(a, direction, from, b.recipients.items);
        };
        var peers: std.ArrayList(Peer) = .empty;
        const me = if (self.options.me) |*id| id.slice() else null;
        if (b.from) |from| if (me == null or !from.id.eql(me.?)) try peers.append(a, from);
        for (b.recipients.items) |recipient| {
            if (me != null and recipient.peer.id.eql(me.?)) continue;
            for (peers.items) |seen| {
                if (seen.id.eql(recipient.peer.id.slice())) break;
            } else try peers.append(a, recipient.peer);
        }
        return peers.items;
    }
};

// ---------------------------------------------------------------------------
// The long connection: `GET /open/v1/events`. Every event is a hint: what it
// tells is synced, and only `hello` and `read` say anything taken as given.

/// The event types this client acts on. MetaTeam sends each with an
/// `event:` line and one `data:` line holding JSON.
pub const EventKind = enum { hello, message, read, org };

/// One event as the stream framed it.
pub const Framed = struct {
    kind: EventKind,
    /// Null when it did not fit `Limits.event_bytes`: only its kind counts.
    data: ?[]const u8,
};

/// Frames the long connection by the HTML Standard's event stream rules,
/// from bytes as they arrive. An event whose data does not fit is skipped to
/// its end and reported by its kind alone; an event of any other type, or of
/// a type longer than any here, is not reported. `id` and `retry` are not
/// used: MetaTeam replays nothing, and the delays before opening it again
/// are the ones it publishes.
pub const EventStream = struct {
    decoder: sse.Decoder,
    data: []u8,
    event_type: []u8,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!EventStream {
        const data = try allocator.alloc(u8, Limits.event_bytes);
        errdefer allocator.free(data);
        const event_type = try allocator.alloc(u8, Limits.event_type_bytes);
        return .{ .decoder = .init(.{ .data = data, .event_type = event_type }), .data = data, .event_type = event_type };
    }

    pub fn deinit(self: *EventStream, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
        allocator.free(self.event_type);
        self.* = undefined;
    }

    /// The next byte; an event when it completed one. Its data stays valid
    /// until the next call.
    pub fn feed(self: *EventStream, byte: u8) ?Framed {
        return switch (self.decoder.feed(byte)) {
            .pending, .last_event_id, .retry => null,
            .overflow => {
                self.decoder.skipEvent();
                return null;
            },
            .event => |event| framed(event.event_type, event.data),
            .skipped => |skipped| framed(skipped.event_type, null),
        };
    }

    fn framed(event_type: ?[]const u8, data: ?[]const u8) ?Framed {
        const kind = std.meta.stringToEnum(EventKind, event_type orelse return null) orelse return null;
        return .{ .kind = kind, .data = data };
    }
};

/// The connection is up: who the user is in the current organization and
/// what MetaTeam counts unread.
pub const Hello = struct {
    me: Member,
    unread: Unread,
};

/// Who read: the user, anywhere, or the conversation's member.
pub const Reader = enum { me, peer };

/// A `read` event: these messages were read.
pub const ReadFact = struct {
    who: Reader,
    /// For `me`, the conversation the user read; for `peer`, who read what
    /// the user sent.
    peer: Id,
    at_ms: ?u64,
    ids: []const []const u8,
};

/// What one event says, owned by its arena.
pub const Event = struct {
    arena: std.heap.ArenaAllocator,
    value: union(enum) {
        /// Null when it could not be read, as when it did not fit or held
        /// the key: the identity and the count are asked for instead.
        hello: ?Hello,
        /// Something to sync, whatever it held.
        message,
        /// Null when it could not be read: what changed is synced instead.
        read: ?ReadFact,
        /// The current organization changed or was disabled: the identity
        /// is gone, and MetaTeam ends the connection.
        org,
    },

    pub fn deinit(self: *Event) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Reads one framed event. Application passes null data for an event that
/// held the device key, so only its kind counts.
pub fn readEvent(allocator: std.mem.Allocator, framed: Framed) error{OutOfMemory}!Event {
    var event: Event = .{ .arena = .init(allocator), .value = .message };
    errdefer event.arena.deinit();
    const a = event.arena.allocator();
    event.value = switch (framed.kind) {
        .message => .message,
        .org => .org,
        .hello => .{ .hello = helloOf(a, framed.data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidResponse => null,
        } },
        .read => .{ .read = readOf(a, framed.data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidResponse => null,
        } },
    };
    return event;
}

/// An event's data is the JSON object itself, not wrapped in `data`.
fn eventRoot(a: std.mem.Allocator, data: ?[]const u8) ParseError!std.json.ObjectMap {
    const bytes = data orelse return error.InvalidResponse;
    if (!boundedJson(bytes, Limits.event_bytes)) return error.InvalidResponse;
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{
        .parse_numbers = false,
        .max_value_len = Limits.event_bytes,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    if (root != .object) return error.InvalidResponse;
    return root.object;
}

/// `{"me":{...},"unread":{...},"serverTime":...}`: `me` as `/me` answers
/// it, `unread` as `/unread` does.
fn helloOf(a: std.mem.Allocator, data: ?[]const u8) ParseError!Hello {
    const root = try eventRoot(a, data);
    const me = try peerValue(root.get("me") orelse return error.InvalidResponse);
    const unread = try unreadValue(a, root.get("unread") orelse return error.InvalidResponse);
    return .{ .me = .{ .id = me.id, .username = me.username, .name = me.name }, .unread = unread };
}

/// `{"who":"me"|"peer","peer":{...},"ids":[...],"at":...}`.
fn readOf(a: std.mem.Allocator, data: ?[]const u8) ParseError!ReadFact {
    const root = try eventRoot(a, data);
    const who_value = root.get("who") orelse return error.InvalidResponse;
    if (who_value != .string) return error.InvalidResponse;
    const who = std.meta.stringToEnum(Reader, who_value.string) orelse return error.InvalidResponse;
    const peer = try peerValue(root.get("peer") orelse return error.InvalidResponse);
    const list = root.get("ids") orelse return error.InvalidResponse;
    if (list != .array) return error.InvalidResponse;
    const ids = try a.alloc([]const u8, list.array.items.len);
    for (list.array.items, ids) |item, *id| {
        const value = try idValue(item);
        id.* = try a.dupe(u8, value.slice());
    }
    return .{ .who = who, .peer = peer.id, .at_ms = optionalTime(root, &.{"at"}), .ids = ids };
}

/// The name, which every kind needs, is the only required field. Optional
/// fields and list entries that are missing or mistyped are left out: they
/// never make the rest unusable.
pub fn parseDetail(allocator: std.mem.Allocator, bytes: []const u8) ParseError!Detail {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var data = try parseData(a, bytes, Limits.detail_bytes);
    if (data != .object) return error.InvalidResponse;
    if (field(data.object, "task")) |inner| {
        if (inner == .object) data = inner;
    }
    const object = data.object;
    const name = nonEmptyString(field(object, "name")) orelse return error.InvalidResponse;
    const id = if (field(object, "id")) |value| idValue(value) catch null else null;
    const updated = optionalTime(object, &.{"updatedAt"});
    const path = nonEmptyString(field(object, "path"));
    const description = nonEmptyString(field(object, "description")) orelse nonEmptyString(field(object, "desc"));
    // A declared type decides. Without one, MetaTeam tells them apart by
    // their fields: a file has a tag or a MIME type, a task a progress, a
    // project its files.
    const Kind = enum { task, file, project };
    const declared: ?Kind = if (nonEmptyString(field(object, "type"))) |kind| std.meta.stringToEnum(Kind, kind) else null;
    const resolved: Kind = declared orelse if (field(object, "tag") != null or field(object, "mime") != null)
        .file
    else if (field(object, "progress") != null)
        .task
    else if (field(object, "files") != null or field(object, "fileTags") != null)
        .project
    else
        .task;
    if (resolved == .file) return .{ .arena = arena, .kind = .{ .file = .{
        .id = id,
        .name = name,
        .tag = nonEmptyString(field(object, "tag")),
        .size = if (field(object, "size")) |value| countValue(value) catch null else null,
        .mime = nonEmptyString(field(object, "mime")),
        .description = description,
        .by = nonEmptyString(field(object, "by")),
        .updated_at_ms = updated,
        .path = path,
        .content = if (field(object, "content")) |value| if (value == .string) value.string else null else null,
        .download_url = nonEmptyString(field(object, "downloadUrl")),
    } } };
    if (resolved == .project) {
        // Allocated before the arena's state is copied into the result.
        const files = try projectFiles(a, field(object, "files"));
        const file_tags = try tagCounts(a, field(object, "fileTags"));
        return .{ .arena = arena, .kind = .{ .project = .{
            .id = id,
            .name = name,
            .description = description,
            .path = path,
            .updated_at_ms = updated,
            .files = files,
            .file_tags = file_tags,
        } } };
    }
    var assignees: std.ArrayList([]const u8) = .empty;
    if (field(object, "assignees")) |value| {
        if (value == .array) for (value.array.items) |entry| {
            const text = switch (entry) {
                .string => |text| if (text.len != 0) text else continue,
                .object => |item| nonEmptyString(field(item, "name")) orelse nonEmptyString(field(item, "username")) orelse continue,
                else => continue,
            };
            try assignees.append(a, text);
        };
    }
    var notes: std.ArrayList(Note) = .empty;
    if (field(object, "notes")) |value| if (value == .array) for (value.array.items) |entry| {
        if (noteValue(entry)) |note| try notes.append(a, note);
    };
    var children: std.ArrayList(Child) = .empty;
    if (field(object, "children")) |value| if (value == .array) for (value.array.items) |entry| {
        if (entry != .object) continue;
        const child_id = idValue(entry.object.get("id") orelse continue) catch continue;
        const child_name = nonEmptyString(field(entry.object, "name")) orelse continue;
        // Each child is a key on the Renderer side: kept once.
        for (children.items) |*seen| {
            if (seen.id.eql(child_id.slice())) break;
        } else try children.append(a, .{ .id = child_id, .name = child_name, .progress = nonEmptyString(field(entry.object, "progress")) });
    };
    const progress = nonEmptyString(field(object, "progress"));
    const Progress = enum { plan, todo, doing, done };
    const verified_kind = if (field(object, "type") != null)
        declared == .task
    else
        progress != null and std.meta.stringToEnum(Progress, progress.?) != null and
            field(object, "files") == null and field(object, "fileTags") == null;
    return .{ .arena = arena, .kind = .{ .task = .{
        .verified_kind = verified_kind,
        .id = id,
        .name = name,
        .progress = nonEmptyString(field(object, "progress")),
        .state = nonEmptyString(field(object, "state")),
        .path = path,
        .description = description,
        .assignees = assignees.items,
        .created_by = nonEmptyString(field(object, "createdBy")),
        .updated_at_ms = updated,
        .last_note = if (field(object, "lastNote")) |value| noteValue(value) else null,
        .notes = notes.items,
        .children = children.items,
    } } };
}

fn noteValue(value: std.json.Value) ?Note {
    if (value != .object) return null;
    const text = nonEmptyString(field(value.object, "text")) orelse return null;
    return .{ .text = text, .at_ms = optionalTime(value.object, &.{ "at", "time" }), .by = nonEmptyString(field(value.object, "by")) };
}

fn projectFiles(arena: std.mem.Allocator, value: ?std.json.Value) ParseError![]const ProjectFile {
    const list = value orelse return &.{};
    if (list != .array) return &.{};
    var files: std.ArrayList(ProjectFile) = .empty;
    for (list.array.items) |entry| {
        if (entry != .object) continue;
        const object = entry.object;
        const id = idValue(object.get("id") orelse continue) catch continue;
        const name = nonEmptyString(field(object, "name")) orelse continue;
        for (files.items) |*seen| {
            if (seen.id.eql(id.slice())) break;
        } else try files.append(arena, .{
            .id = id,
            .name = name,
            .tag = nonEmptyString(field(object, "tag")),
            .size = if (field(object, "size")) |size| countValue(size) catch null else null,
            .mime = nonEmptyString(field(object, "mime")),
            .by = nonEmptyString(field(object, "by")),
            .updated_at_ms = optionalTime(object, &.{"updatedAt"}),
        });
    }
    return files.items;
}

/// Counts by category, as an object of counts or a list of `{tag, count}`.
/// A category named twice is one, its counts added.
fn tagCounts(arena: std.mem.Allocator, value: ?std.json.Value) ParseError![]const TagCount {
    const present = value orelse return &.{};
    var tags: std.ArrayList(TagCount) = .empty;
    switch (present) {
        .object => |object| {
            var entries = object.iterator();
            while (entries.next()) |entry| {
                if (entry.key_ptr.len == 0) continue;
                const count = countValue(entry.value_ptr.*) catch continue;
                try addTag(arena, &tags, entry.key_ptr.*, count);
            }
        },
        .array => |array| for (array.items) |entry| {
            if (entry != .object) continue;
            const tag = nonEmptyString(field(entry.object, "tag")) orelse nonEmptyString(field(entry.object, "name")) orelse continue;
            const count = countValue(entry.object.get("count") orelse continue) catch continue;
            try addTag(arena, &tags, tag, count);
        },
        else => {},
    }
    return tags.items;
}

fn addTag(arena: std.mem.Allocator, tags: *std.ArrayList(TagCount), tag: []const u8, count: u64) !void {
    for (tags.items) |*seen| if (std.mem.eql(u8, seen.tag, tag)) {
        seen.count +|= count;
        return;
    };
    try tags.append(arena, .{ .tag = tag, .count = count });
}

/// Whether a file's download address may be handed to the system browser:
/// an absolute web address without credentials, and never one that carries
/// the device key.
pub fn validDownloadUrl(url: []const u8, key: []const u8) bool {
    if (url.len == 0) return false;
    for (url) |byte| if (byte <= 0x20 or byte >= 0x7f or byte == '\\') return false;
    if (key.len != 0 and std.mem.indexOf(u8, url, key) != null) return false;
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return false;
    const host = uri.host orelse return false;
    if (host.isEmpty()) return false;
    return uri.user == null and uri.password == null and uri.fragment == null;
}

/// `YYYY-MM-DD[T ]HH:MM:SS[.fraction][Z|±HH:MM|±HHMM]`. A missing zone is UTC.
pub fn parseIsoMilliseconds(text: []const u8) ?u64 {
    if (text.len < 19) return null;
    const year = digits(text[0..4]) orelse return null;
    const month = digits(text[5..7]) orelse return null;
    const day = digits(text[8..10]) orelse return null;
    const hour = digits(text[11..13]) orelse return null;
    const minute = digits(text[14..16]) orelse return null;
    const second = digits(text[17..19]) orelse return null;
    if (text[4] != '-' or text[7] != '-' or text[13] != ':' or text[16] != ':') return null;
    if (text[10] != 'T' and text[10] != 't' and text[10] != ' ') return null;
    if (month < 1 or month > 12 or day < 1 or day > daysInMonth(year, month) or
        hour > 23 or minute > 59 or second > 60) return null;
    var index: usize = 19;
    var millis: u64 = 0;
    if (index < text.len and text[index] == '.') {
        index += 1;
        const start = index;
        while (index < text.len and std.ascii.isDigit(text[index])) : (index += 1) {
            if (index - start < 3) millis = millis * 10 + (text[index] - '0');
        }
        if (index == start) return null;
        var scale = index - start;
        while (scale < 3) : (scale += 1) millis *= 10;
    }
    var offset_seconds: i64 = 0;
    if (index < text.len) {
        const sign = text[index];
        if (sign == 'Z' or sign == 'z') {
            index += 1;
        } else if (sign == '+' or sign == '-') {
            const rest = text[index + 1 ..];
            const hours, const minutes, const used = if (rest.len >= 5 and rest[2] == ':')
                .{ digits(rest[0..2]) orelse return null, digits(rest[3..5]) orelse return null, @as(usize, 5) }
            else if (rest.len >= 4)
                .{ digits(rest[0..2]) orelse return null, digits(rest[2..4]) orelse return null, @as(usize, 4) }
            else
                return null;
            if (hours > 23 or minutes > 59) return null;
            offset_seconds = @intCast(hours * 3600 + minutes * 60);
            if (sign == '-') offset_seconds = -offset_seconds;
            index += 1 + used;
        } else return null;
    }
    if (index != text.len) return null;
    const days = daysFromCivil(@intCast(year), @intCast(month), @intCast(day));
    const seconds = days * 86_400 + @as(i64, @intCast(hour * 3600 + minute * 60 + second)) - offset_seconds;
    if (seconds < 0) return null;
    return @as(u64, @intCast(seconds)) * 1000 + millis;
}

fn digits(text: []const u8) ?u32 {
    var value: u32 = 0;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
        value = value * 10 + (byte - '0');
    }
    return value;
}

fn daysInMonth(year: u32, month: u32) u32 {
    return switch (month) {
        2 => if ((year % 4 == 0 and year % 100 != 0) or year % 400 == 0) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// Days since 1970-01-01 in the proleptic Gregorian calendar.
fn daysFromCivil(year_in: i64, month: i64, day: i64) i64 {
    const year = if (month <= 2) year_in - 1 else year_in;
    const era = @divFloor(year, 400);
    const yoe = year - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146_097 + doe - 719_468;
}

/// The first line of a message, cut to what one list row can show.
pub fn preview(text: []const u8) Preview {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const line = trimmed[0 .. std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len];
    var end: usize = 0;
    var codepoints: usize = 0;
    while (end < line.len and codepoints < Limits.preview_codepoints) : (codepoints += 1)
        end += std.unicode.utf8ByteSequenceLength(line[end]) catch 1;
    return .truncated(line[0..@min(end, line.len)]);
}

// ---------------------------------------------------------------------------
// State.

/// The connection's health, from the sync work below and nothing else: the
/// forward sync, the unread count and the identity. A conversation, task,
/// member or send that fails shows only in its own answer.
pub const State = enum { unavailable, checking, ready, reauthorize, @"unreachable" };

/// The local mirror, apart from the connection: a full disk is not an
/// unreachable MetaTeam.
pub const Storage = enum {
    persistent,
    /// In memory for this run; the next start syncs again.
    temporary,
    /// Writes were refused for space and rolled back; they pause and retry.
    full,
    /// Not even memory works: nothing syncs.
    failed,
};

/// How long the failed attempt took. Buckets, not a measurement: enough to
/// separate a refused connection from a silent one, with nothing to track.
pub const Elapsed = enum {
    under_1s,
    under_5s,
    under_15s,
    over_15s,

    pub fn fromMilliseconds(value: u32) Elapsed {
        if (value < 1000) return .under_1s;
        if (value < 5000) return .under_5s;
        if (value < 15000) return .under_15s;
        return .over_15s;
    }
};

/// Where a failed request stopped and why. Only when the request itself
/// failed; an answered request that could not be used carries none.
pub const Diagnostic = struct {
    phase: http.Phase,
    cause: http.Cause,
    elapsed: Elapsed,
};

comptime {
    // Closed vocabularies only: a diagnostic cannot carry a URL, host,
    // header, body or key even by mistake.
    for (@typeInfo(Diagnostic).@"struct".fields) |item| switch (@typeInfo(item.type)) {
        .@"enum" => {},
        else => @compileError("an inbox diagnostic must stay typed facts, never text"),
    };
}

/// The connection Application found to be MetaTeam: the MCP server and the
/// exact connection it had when found. A different fingerprint is a different
/// binding even for the same server.
pub const BindingKey = struct {
    /// Digest of the service base only. Device replacement preserves this.
    service: ?[32]u8 = null,
    server_id: []const u8,
    fingerprint: [64]u8,
};

pub fn serviceIdentity(base: []const u8) ?[32]u8 {
    const uri = std.Uri.parse(base) catch return null;
    const address = uri.host orelse return null;
    const tls = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!tls and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return null;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return null;
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    digest.update(if (tls) "https:" else "http:");
    const host = switch (address) {
        inline else => |value| value,
    };
    for (host) |c| digest.update(&.{std.ascii.toLower(c)});
    var port: [2]u8 = undefined;
    std.mem.writeInt(u16, &port, uri.port orelse if (tls) @as(u16, 443) else 80, .big);
    digest.update(&.{0});
    digest.update(&port);
    digest.update(switch (uri.path) {
        inline else => |value| value,
    });
    return digest.finalResult();
}

pub const VerifiedTask = struct { requested: Id, canonical: Id };

/// The local mirror's partition: the service and the member, as hex.
pub const Scope = [64]u8;

pub fn accountScope(service: [32]u8, member: []const u8) Scope {
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    digest.update(&service);
    digest.update(member);
    return std.fmt.bytesToHex(digest.finalResult(), .lower);
}

/// The work that keeps the mirror and the counts current. Each has a
/// pending flag its triggers set and its start clears, so a trigger during a
/// run runs it once more; after a failure it stays pending until a success.
pub const Work = enum {
    /// `GET /me`, for the causes below. Runs before anything else.
    me_check,
    /// The scope starts over: its afterId cursor is gone on MetaTeam.
    rebuild,
    /// The long connection's `read` events, into the mirror: what the user
    /// read anywhere becomes read here, what a member read becomes their
    /// receipt. Local only.
    apply_reads,
    /// `POST /read` for what the user saw.
    read,
    /// `GET /unread`.
    unread_refresh,
    /// The global list one page back, on the user's request.
    list_backfill,
    /// The first or a forward sync, on its own lane.
    head_pull,
};

/// Why the identity is checked; what to do when `/me` answers with the same
/// member. A different member is an identity change, whatever the cause.
pub const MeCause = enum {
    /// Every polling round checks first.
    poll_tick,
    /// The forward cursor is unknown: rebuild.
    head_404,
    /// The backward cursor is unknown: go back by time instead.
    tail_404,
    /// The user's messages came under another sender id: keep those as
    /// invalid rows and sync again at once.
    sender_mismatch,
    /// The long connection's hello could not be read: nothing more to do.
    hello_oversized,
};

/// Why a request failed.
pub const Failure = union(enum) {
    /// 401 or 403: the device key was refused.
    refused,
    /// 404 for this request's subject.
    not_found,
    /// No answer, a server error or 429, or no byte for too long. Retried
    /// after the next delay, at least `retry_after_s`; any success on the
    /// binding clears the delay.
    transport: struct { diagnostic: ?Diagnostic = null, retry_after_s: ?u32 = null, http_status: ?u16 = null },
    /// 400, an answer this client cannot use, or one message past its
    /// bound: a success elsewhere does not clear it.
    content: ?Diagnostic,
    /// The local mirror failed; Application reports what it did about the
    /// mirror itself. The work waits its next delay, so a failed write never
    /// sends its request again at once, and only its own success or the
    /// user's retry clears that delay: connectivity says nothing about the
    /// mirror.
    storage,
};

/// The identity a job works for. Its result is dropped if the identity
/// changed before it arrived.
pub const JobIdentity = struct {
    epoch: u64,
    scope: Scope,
    owner: Id,
    /// The highest revision this run has seen for the scope.
    floor: u64,
};

/// `POST /read` for one conversation.
pub const ReadStart = struct {
    peer: Id,
    /// What the user saw, in the order accepted; the latest of them in
    /// conversation order is marked.
    candidates: [Limits.read_candidates]Id = undefined,
    count: usize = 0,
    /// MetaTeam's count for this conversation when the job started.
    server_unread: u64,
    /// The last mark that took here, and MetaTeam's count then.
    last: ?struct { up_to: Id, server_unread: u64 } = null,
};

pub const ReadOutcome = union(enum) {
    /// Sent and taken: read through this message.
    marked: Id,
    /// Nothing unread up to it, or the same mark as last time with nothing
    /// changed since: not sent.
    skipped,
    /// Later than the forward cursor: it waits for the forward sync.
    waiting,
};

pub const SyncStart = struct {
    id: u64,
    /// Null only for `/me` before any identity is known.
    identity: ?JobIdentity,
    work: union(enum) {
        me_check,
        rebuild,
        /// Borrowed until the next call: a job copies them.
        apply_reads: []const ReadFact,
        read: ReadStart,
        unread_refresh,
        list_backfill: struct {
            limit: u32,
            /// The backward cursor was unknown: use `before=<tail time + 1>`.
            by_time: bool,
        },
    },
};

pub const ForwardStart = struct {
    id: u64,
    identity: JobIdentity,
};

/// What a commit did, as the store reported it.
pub const CommitFacts = struct {
    revision: u64 = 0,
    /// Something was committed.
    stored: bool = false,
    /// Dropped: made before a rebuild or a new store.
    stale: bool = false,
    /// Dropped: these messages of the user came under another sender id.
    mismatch: []const Id = &.{},
    /// A member page held messages only a forward sync may bring.
    ahead: bool = false,
    /// A forward sync brought something addressed to the user.
    received: bool = false,
};

pub const SyncResult = union(enum) {
    me: Member,
    read: ReadOutcome,
    rebuilt: u64,
    /// The read events are in the mirror.
    applied,
    unread: *const Unread,
    backfill: struct {
        /// Elements in the page, readable or not.
        raw: usize,
        /// The limit the page was read with, after halving.
        limit: u32,
        commit: CommitFacts,
    },
    failed: Failure,
};

pub const ForwardResult = struct {
    /// Everything its batches committed.
    commit: CommitFacts = .{},
    /// The read reached the end of the answer.
    complete: bool = false,
    failure: ?Failure = null,
};

pub const ListStart = struct {
    id: u64,
    epoch: u64,
    /// Null before an identity: only the connection's last known member is read.
    scope: ?Scope,
    k: u32,
    viewing: ?Id,
};

pub const ListRow = struct {
    peer: Peer,
    latest_id: Id,
    latest_at_ms: u64,
    direction: ?Direction,
    unusable: ?UnusableReason,
    preview: Preview,
    revision: u64,
};

pub const ListResult = union(enum) {
    /// The member this connection had when last confirmed.
    owner: ?Id,
    list: struct {
        rows: []const ListRow,
        total: usize,
        head_known: bool,
        history_complete: bool,
        revision: u64,
        reset_revision: u64,
        /// The open conversation's own revision, when it is kept.
        viewing_revision: ?u64,
    },
    failed,
};

/// Whether a Renderer read of a conversation may run now.
pub const Admission = enum {
    run,
    /// The mirror has nothing yet: the first sync answers it.
    hold,
    stale_binding,
    unknown_peer,
    unavailable,
    forbidden,
    failed,
};

pub const CommandOutcome = enum { accepted, rejected, unavailable };

/// The long connection may open: one at a time per binding, the previous one
/// ended and joined first.
pub const StreamStart = struct { id: u64 };

/// How the long connection ended.
pub const StreamEnd = union(enum) {
    /// 401 or 403: nothing opens again until the binding changes or the user
    /// retries.
    refused,
    /// Anything else: the end of the answer, a break, an answer that is no
    /// event stream, no hello or no byte in time, `org`, or a cancel. The
    /// server's Retry-After, in whole seconds, when it gave one.
    ended: ?u32,
};

/// A Product inbox call from Application, with its answer, if any, written
/// through the pointer it carries. A call that cannot run leaves the answer
/// as the caller set it.
pub const Call = union(enum) {
    start: bool,
    stop,
    bind: struct { now_ms: u64, key: ?BindingKey },
    binding_failed,
    current_binding: *?u64,
    accepts: struct { binding: u64, out: *bool },
    set_active: struct { now_ms: u64, active: bool },
    /// When something becomes due without a new event.
    deadline: struct { now_ms: u64, out: *?u64 },
    tick: u64,
    begin_sync: struct { now_ms: u64, out: *?SyncStart },
    complete_sync: struct { now_ms: u64, wall_ms: u64, id: u64, result: SyncResult },
    begin_forward: struct { now_ms: u64, out: *?ForwardStart },
    /// A batch of the running forward sync committed.
    forward_committed: struct { id: u64, revision: u64 },
    complete_forward: struct { now_ms: u64, wall_ms: u64, id: u64, result: ForwardResult },
    begin_list: *?ListStart,
    complete_list: struct { id: u64, result: ListResult },
    set_storage: Storage,
    /// Writes were refused for space: they pause until this time.
    storage_full: u64,
    /// The identity epoch: a change means every job of the old one goes.
    epoch: *u64,
    retry: struct { now_ms: u64, binding: u64, out: *CommandOutcome },
    load_earlier: struct { binding: u64, out: *CommandOutcome },
    admit_conversation: struct { binding: u64, peer: []const u8, out: *Admission },
    /// The Renderer opened this conversation.
    view_conversation: struct { binding: u64, peer: []const u8 },
    identity: *?JobIdentity,
    /// Message ids already confirmed as from someone else, for every
    /// commit: borrowed until the next call, so a job copies them.
    confirmed: *[]const Id,
    /// A local read or a member page committed: the scope reached this revision.
    observed: struct { epoch: u64, commit: CommitFacts },
    send_target: struct { binding: u64, peer: []const u8, out: *?Id },
    /// A send was taken, or may have been: only a forward sync brings it.
    sent: u64,
    record_people: struct { binding: u64, members: []const Member },
    /// The user saw this conversation through `up_to`.
    mark_read: struct { binding: u64, peer: []const u8, up_to: []const u8, out: *CommandOutcome },
    knows_peer: struct { binding: u64, peer: []const u8, out: *bool },
    /// The long connection may open now.
    begin_stream: struct { now_ms: u64, out: *?StreamStart },
    /// Whether the running long connection is still wanted. Application
    /// ends one that is not.
    stream_wanted: struct { id: u64, out: *bool },
    /// The connection's first event: it is live. Null when it could not be
    /// read.
    stream_hello: struct { now_ms: u64, wall_ms: u64, id: u64, hello: ?*const Hello },
    stream_message: u64,
    /// Null when it could not be read, or did not fit Application's queue.
    stream_read: struct { id: u64, read: ?*const ReadFact },
    stream_org: u64,
    complete_stream: struct { now_ms: u64, id: u64, end: StreamEnd },
};

/// Application receives only this capability, never the Control owner or a
/// mutable aggregate pointer. Main thread only.
pub const Management = struct {
    context: *anyopaque,
    call_fn: *const fn (*anyopaque, Call) void,
    record_detail_fn: *const fn (*anyopaque, u64, Id, ?Id) bool,

    pub fn call(self: Management, value: Call) void {
        self.call_fn(self.context, value);
    }
};

pub const Runtime = struct {
    log_sink: ?log.Sink = null,
    allocator: std.mem.Allocator,
    available: bool = false,
    /// The current binding, or none. Bumped on every change so a result or a
    /// Renderer request made against an earlier connection is recognised.
    binding: u64 = 0,
    server_id: Id = .{},
    fingerprint: [64]u8 = @splat(0),
    bound: bool = false,
    service: ?[32]u8 = null,
    /// A refusal holds until the binding changes or the user retries.
    refused: bool = false,
    active: bool = false,
    storage: Storage = .persistent,
    /// When a paused write may try again.
    storage_retry_ms: ?u64 = null,
    /// What the mirror was before writes paused for space: what it is again
    /// once a write takes after the pause.
    storage_resume: Storage = .persistent,

    owner_id: ?Id = null,
    account_scope: ?Scope = null,
    /// Bumped on every identity change; results of an older one are dropped.
    identity_epoch: u64 = 0,
    verified_task: ?VerifiedTask = null,

    items: std.EnumArray(Work, Item) = .initFill(.{}),
    causes: std.EnumSet(MeCause) = .initEmpty(),
    /// Message ids awaiting `/me`, then confirmed as from someone else.
    suspect: std.ArrayList(Id) = .empty,
    confirmed: std.ArrayList(Id) = .empty,
    health: std.EnumArray(Health, Result) = .initFill(.unknown),
    diagnostic: ?Diagnostic = null,
    next_poll_ms: ?u64 = null,
    last_pull_ms: ?u64 = null,
    synced_at_ms: ?u64 = null,
    sequence: u64 = 0,
    forward_id: ?u64 = null,
    /// The first sync failed while the mirror had nothing.
    initial_failed: bool = false,
    backfill_by_time: bool = false,
    backfill_limit: u32 = Limits.backfill_page,
    revision_floor: u64 = 0,

    unread_total: ?u64 = null,
    by_peer: std.ArrayList(PeerUnread) = .empty,
    /// The sequence of the unread fact shown: a hello's when Application
    /// handed it to Product on the main thread, a `/unread`'s when it was
    /// asked for. Only a newer one replaces it.
    unread_seq: u64 = 0,

    stream: Stream = .{},
    /// Read events waiting for the mirror, then the ones being written.
    reads_in: ReadBatch,
    reads_applying: ReadBatch,

    list_id: ?u64 = null,
    list_dirty: bool = false,
    list_loaded: bool = false,
    owner_probed: bool = false,
    k: u32 = Limits.list_page,
    summaries: std.ArrayList(ListRow) = .empty,
    total: usize = 0,
    head_known: bool = false,
    history_complete: bool = false,
    reset_revision: u64 = 0,
    viewing: ?Id = null,
    viewing_revision: ?u64 = null,
    directory: std.ArrayList(Member) = .empty,
    rows: std.ArrayList(ConversationView) = .empty,
    /// What the user saw and is not marked yet, per conversation.
    reads: std.ArrayList(PendingRead) = .empty,
    /// The last mark that took per conversation, and MetaTeam's count then.
    read_done: std.ArrayList(ReadDone) = .empty,
    /// A mark later than the forward cursor waits for the forward sync.
    read_waiting: bool = false,
    read_generation: u32 = 0,
    /// The acceptance the running mark was started from.
    read_started: u32 = 0,

    const PendingRead = struct {
        peer: Id,
        candidates: [Limits.read_candidates]Id = undefined,
        count: usize = 0,
        /// Bumped on every acceptance: a mark sent before one keeps it pending.
        generation: u32 = 0,
    };
    const ReadDone = struct { peer: Id, up_to: Id, server_unread: u64 };

    /// The long connection. It is wanted while the binding is usable, in the
    /// foreground and in the background alike.
    const Stream = struct {
        phase: enum { off, connecting, live, waiting } = .off,
        /// The job of the connection that opened last, until it ends.
        id: ?u64 = null,
        /// Index of the next delay; see `Limits.stream_retry_ms`.
        attempt: usize = 0,
        live_since_ms: ?u64 = null,
        /// While waiting: when it opens again.
        until_ms: u64 = 0,
    };

    /// Read events copied out of the call that brought them.
    const ReadBatch = struct {
        arena: std.heap.ArenaAllocator,
        facts: std.ArrayList(ReadFact) = .empty,

        fn init(allocator: std.mem.Allocator) ReadBatch {
            return .{ .arena = .init(allocator) };
        }

        fn add(self: *ReadBatch, fact: ReadFact) std.mem.Allocator.Error!void {
            const a = self.arena.allocator();
            const ids = try a.alloc([]const u8, fact.ids.len);
            for (fact.ids, ids) |id, *copy| copy.* = try a.dupe(u8, id);
            try self.facts.append(a, .{ .who = fact.who, .peer = fact.peer, .at_ms = fact.at_ms, .ids = ids });
        }

        fn clear(self: *ReadBatch) void {
            _ = self.arena.reset(.free_all);
            self.facts = .empty;
        }
    };

    const Health = enum { me, unread, pull };
    const Result = enum { unknown, ok, failed };

    const Item = struct {
        pending: bool = false,
        running: ?u64 = null,
        failures: u8 = 0,
        /// The last failure was not the connection's (the request's content,
        /// or the mirror): neither a success elsewhere nor a fresh trigger
        /// clears its delay.
        content: bool = false,
        retry_at: ?u64 = null,
    };

    pub fn init(allocator: std.mem.Allocator) Runtime {
        return .{ .allocator = allocator, .reads_in = .init(allocator), .reads_applying = .init(allocator) };
    }

    pub fn deinit(self: *Runtime) void {
        self.reads_in.arena.deinit();
        self.reads_applying.arena.deinit();
        self.suspect.deinit(self.allocator);
        self.confirmed.deinit(self.allocator);
        self.by_peer.deinit(self.allocator);
        self.summaries.deinit(self.allocator);
        self.directory.deinit(self.allocator);
        self.rows.deinit(self.allocator);
        self.reads.deinit(self.allocator);
        self.read_done.deinit(self.allocator);
        self.* = undefined;
    }

    /// One call from Application, where running out of memory stops the
    /// Inbox: a projection that cannot be rebuilt is cleared rather than
    /// left describing an older binding. Whether the projection changed.
    pub fn dispatchOrStop(self: *Runtime, value: Call) bool {
        return self.dispatch(value) catch {
            self.stop();
            return true;
        };
    }

    /// One call from Application; whether the projection changed.
    pub fn dispatch(self: *Runtime, value: Call) std.mem.Allocator.Error!bool {
        const previous = self.state();
        defer if (self.log_sink) |sink| self.recordTransition(sink, previous, value);
        switch (value) {
            .start => |active| self.start(active),
            .stop => {
                self.stop();
                return true;
            },
            .bind => |call| return self.bind(call.now_ms, call.key),
            .binding_failed => return self.bindingFailed(),
            .current_binding => |out| out.* = self.currentBinding(),
            .accepts => |call| call.out.* = self.accepts(call.binding),
            .set_active => |call| return self.setActive(call.now_ms, call.active),
            .deadline => |call| call.out.* = self.deadline(call.now_ms),
            .tick => |now_ms| return self.tick(now_ms),
            .begin_sync => |call| {
                call.out.* = self.beginSync(call.now_ms);
                return call.out.* != null;
            },
            .complete_sync => |call| return self.completeSync(call.now_ms, call.wall_ms, call.id, call.result),
            .begin_forward => |call| {
                call.out.* = self.beginForward(call.now_ms);
                return call.out.* != null;
            },
            .forward_committed => |call| return self.forwardCommitted(call.id, call.revision),
            .complete_forward => |call| return self.completeForward(call.now_ms, call.wall_ms, call.id, call.result),
            .begin_list => |out| out.* = self.beginList(),
            .complete_list => |call| return self.completeList(call.id, call.result),
            .set_storage => |storage| return self.setStorage(storage),
            .storage_full => |until_ms| {
                const changed = self.storage != .full;
                self.pauseWrites(until_ms);
                return changed;
            },
            .epoch => |out| out.* = self.identity_epoch,
            .retry => |call| {
                call.out.* = self.retry(call.now_ms, call.binding);
                return call.out.* == .accepted;
            },
            .load_earlier => |call| {
                call.out.* = self.loadEarlier(call.binding);
                return call.out.* == .accepted;
            },
            .admit_conversation => |call| call.out.* = self.admitConversation(call.binding, call.peer),
            .view_conversation => |call| return self.viewConversation(call.binding, call.peer),
            .identity => |out| out.* = self.jobIdentity(),
            .confirmed => |out| out.* = self.confirmed.items,
            .observed => |call| return self.observed(call.epoch, call.commit),
            .send_target => |call| call.out.* = self.sendTarget(call.binding, call.peer),
            .sent => |binding| if (self.accepts(binding)) self.want(.head_pull, true),
            .record_people => |call| return self.recordPeople(call.binding, call.members),
            .knows_peer => |call| call.out.* = self.knowsPeer(call.binding, call.peer),
            .mark_read => |call| call.out.* = self.markRead(call.binding, call.peer, call.up_to),
            .begin_stream => |call| call.out.* = self.beginStream(call.now_ms),
            .stream_wanted => |call| call.out.* = self.stream.id == call.id and self.streamWanted(),
            .stream_hello => |call| return self.streamHello(call.now_ms, call.wall_ms, call.id, call.hello),
            .stream_message => |id| if (self.ofStream(id)) self.want(.head_pull, true),
            .stream_read => |call| try self.streamRead(call.id, call.read),
            .stream_org => |id| return self.streamOrg(id),
            .complete_stream => |call| return self.completeStream(call.now_ms, call.id, call.end),
        }
        return false;
    }

    fn recordTransition(self: *const Runtime, sink: log.Sink, previous: State, call: Call) void {
        const current = self.state();
        if (current == previous) return;
        const level: log.Level = switch (current) {
            .reauthorize => .@"error",
            .@"unreachable" => .warn,
            else => .info,
        };
        const origin: ?log.Origin = switch (current) {
            .reauthorize => .external_service,
            .@"unreachable" => switch (call) {
                .binding_failed => .environment,
                .complete_sync => |c| if (c.result == .failed) failureOrigin(c.result.failed) else .unknown,
                .complete_forward => |c| if (c.result.failure) |failure| failureOrigin(failure) else .unknown,
                else => .unknown,
            },
            else => null,
        };
        sink.record(level, .@"inbox.state_changed", .{ .from = previous, .to = current, .storage = self.storage, .origin = origin });
    }

    fn failureOrigin(failure: Failure) log.Origin {
        return switch (failure) {
            .transport => |fact| if (fact.http_status != null) .external_service else if (fact.diagnostic) |d| log.httpFailureOrigin(d.cause, d.phase) orelse .user else .environment,
            .content => |diagnostic| if (diagnostic) |d| log.httpFailureOrigin(d.cause, d.phase) orelse .user else .external_service,
            .refused, .not_found => .external_service,
            .storage => .unknown,
        };
    }

    pub fn start(self: *Runtime, active: bool) void {
        self.available = true;
        self.active = active;
    }

    pub fn stop(self: *Runtime) void {
        self.available = false;
        self.unbind();
    }

    fn nextId(self: *Runtime) ?u64 {
        if (self.sequence == std.math.maxInt(u64)) return null;
        self.sequence += 1;
        return self.sequence;
    }

    /// Everything that belongs to one identity in one binding.
    fn clearIdentity(self: *Runtime) void {
        self.identity_epoch +%= 1;
        self.owner_id = null;
        self.account_scope = null;
        self.verified_task = null;
        self.items = .initFill(.{});
        self.causes = .initEmpty();
        self.suspect.clearRetainingCapacity();
        self.confirmed.clearRetainingCapacity();
        self.health = .initFill(.unknown);
        self.diagnostic = null;
        self.forward_id = null;
        self.initial_failed = false;
        self.backfill_by_time = false;
        self.backfill_limit = Limits.backfill_page;
        self.revision_floor = 0;
        self.unread_total = null;
        self.by_peer.clearRetainingCapacity();
        self.list_id = null;
        self.list_dirty = false;
        self.list_loaded = false;
        self.k = Limits.list_page;
        self.summaries.clearRetainingCapacity();
        self.total = 0;
        self.head_known = false;
        self.history_complete = false;
        self.reset_revision = 0;
        self.viewing_revision = null;
        self.directory.clearRetainingCapacity();
        self.reads.clearRetainingCapacity();
        self.read_done.clearRetainingCapacity();
        self.read_waiting = false;
        self.reads_in.clear();
        self.reads_applying.clear();
    }

    fn clearBinding(self: *Runtime) void {
        self.clearIdentity();
        // A replaced connection starts its long connection over, delays and all.
        self.stream = .{};
        self.refused = false;
        self.service = null;
        self.next_poll_ms = null;
        self.last_pull_ms = null;
        self.synced_at_ms = null;
        self.owner_probed = false;
        self.viewing = null;
        self.storage_retry_ms = null;
    }

    /// Installs the connection Application identified, or clears it. The same
    /// key keeps everything; a different one starts over.
    pub fn bind(self: *Runtime, now_ms: u64, key: ?BindingKey) std.mem.Allocator.Error!bool {
        if (!self.available) return false;
        const value = key orelse return self.unbindChanged();
        if (self.bound and self.server_id.eql(value.server_id) and std.mem.eql(u8, &self.fingerprint, &value.fingerprint)) return false;
        const server_id = Id.init(value.server_id) catch return self.unbindChanged();
        self.clearBinding();
        self.bound = true;
        self.server_id = server_id;
        self.fingerprint = value.fingerprint;
        self.service = value.service;
        self.binding +%= 1;
        self.next_poll_ms = now_ms;
        // The member this connection had shows its mirror until /me answers.
        self.list_dirty = true;
        try self.rebuildRows();
        return true;
    }

    fn unbindChanged(self: *Runtime) bool {
        if (!self.bound) return false;
        self.unbind();
        return true;
    }

    fn unbind(self: *Runtime) void {
        const was = self.bound;
        self.clearBinding();
        self.bound = false;
        self.rows.clearRetainingCapacity();
        if (was) self.binding +%= 1;
    }

    /// A binding attempt that could not read the connection's credential.
    fn bindingFailed(self: *Runtime) bool {
        if (!self.available) return false;
        self.unbind();
        self.health.set(.me, .failed);
        return true;
    }

    pub fn currentBinding(self: *const Runtime) ?u64 {
        return if (self.available and self.bound) self.binding else null;
    }

    pub fn accepts(self: *const Runtime, binding: u64) bool {
        return self.available and self.bound and binding == self.binding;
    }

    /// Whether a handoff on this binding may act for `account`: the binding
    /// is current, not waiting to be reauthorized, and scoped to it.
    pub fn handoffAccount(self: *const Runtime, binding: u64, account: []const u8) bool {
        if (!self.accepts(binding) or self.state() == .reauthorize) return false;
        const scope = self.account_scope orelse return false;
        return std.mem.eql(u8, &scope, account);
    }

    /// The account scope of the current binding.
    pub fn boundAccountScope(self: *const Runtime) ?Scope {
        return self.account_scope;
    }

    /// The Task detail `recordDetail` last verified, while it holds.
    pub fn verifiedTask(self: *const Runtime) ?VerifiedTask {
        return self.verified_task;
    }

    /// The handoff that observed the verified detail did not take it.
    pub fn forgetVerifiedTask(self: *Runtime) void {
        self.verified_task = null;
    }

    pub fn state(self: *const Runtime) State {
        if (!self.available) return .unavailable;
        if (!self.bound) return if (self.health.get(.me) == .failed) .@"unreachable" else .unavailable;
        if (self.refused) return .reauthorize;
        var known: usize = 0;
        for (std.enums.values(Health)) |item| switch (self.health.get(item)) {
            .failed => return .@"unreachable",
            .ok => known += 1,
            .unknown => {},
        };
        return if (known == std.enums.values(Health).len) .ready else .checking;
    }

    /// Returning to the foreground syncs again when the last forward sync
    /// is old enough, so focus flapping cannot become a request loop.
    fn setActive(self: *Runtime, now_ms: u64, active: bool) bool {
        if (self.active == active) return false;
        self.active = active;
        if (active and self.bound and !self.refused) {
            const stale = if (self.last_pull_ms) |at| now_ms -| at >= Limits.resume_after_ms else true;
            if (stale) {
                self.want(.head_pull, true);
                self.want(.unread_refresh, true);
            }
        }
        return true;
    }

    /// The fallback poll runs while no long connection is live, connecting
    /// included, and only in the foreground.
    fn polling(self: *const Runtime) bool {
        return self.available and self.bound and self.active and !self.refused and self.storage != .failed and self.stream.phase != .live;
    }

    /// The fallback poll: while no long connection is live, every ten
    /// seconds in the foreground, `/me` first, then a forward sync and the
    /// count. Automatic: it waits out every retry delay.
    fn tick(self: *Runtime, now_ms: u64) bool {
        if (!self.polling()) return false;
        const at = self.next_poll_ms orelse now_ms;
        if (now_ms < at) return false;
        self.next_poll_ms = now_ms +| Limits.poll_interval_ms;
        self.causes.insert(.poll_tick);
        self.want(.me_check, false);
        self.want(.head_pull, false);
        self.want(.unread_refresh, false);
        return false;
    }

    /// A trigger. A fresh one, an event rather than the poll's own schedule,
    /// runs at once unless the last failure was the request's content.
    fn want(self: *Runtime, work: Work, fresh: bool) void {
        const item = self.items.getPtr(work);
        item.pending = true;
        if (fresh and !item.content) item.retry_at = null;
    }

    fn due(self: *const Runtime, work: Work, now_ms: u64) bool {
        const item = self.items.get(work);
        if (!item.pending or item.running != null) return false;
        if (item.retry_at) |at| if (now_ms < at) return false;
        return true;
    }

    fn writable(self: *const Runtime, now_ms: u64) bool {
        return switch (self.storage) {
            .persistent, .temporary => true,
            .full => if (self.storage_retry_ms) |at| now_ms >= at else true,
            .failed => false,
        };
    }

    fn deadline(self: *const Runtime, now_ms: u64) ?u64 {
        if (!self.available or !self.bound or self.refused) return null;
        var next: ?u64 = if (self.polling()) self.next_poll_ms else null;
        for (std.enums.values(Work)) |work| {
            const item = self.items.get(work);
            if (!item.pending or item.running != null) continue;
            if (item.retry_at) |at| next = if (next) |value| @min(value, at) else at;
        }
        if (self.storage == .full) if (self.storage_retry_ms) |at| {
            next = if (next) |value| @min(value, at) else at;
        };
        if (self.streamWanted() and self.stream.id == null and self.stream.phase == .waiting) {
            const at = self.stream.until_ms;
            next = if (next) |value| @min(value, at) else at;
        }
        if (next) |at| return @max(at, now_ms);
        return null;
    }

    pub fn jobIdentity(self: *const Runtime) ?JobIdentity {
        const owner = self.owner_id orelse return null;
        const scope = self.account_scope orelse return null;
        return .{ .epoch = self.identity_epoch, .scope = scope, .owner = owner, .floor = self.revision_floor };
    }

    fn syncAllowed(self: *const Runtime) bool {
        return self.available and self.bound and !self.refused and self.storage != .failed;
    }

    /// The next sync-lane request, one at a time, in this order.
    fn beginSync(self: *Runtime, now_ms: u64) ?SyncStart {
        if (!self.syncAllowed()) return null;
        for ([_]Work{ .me_check, .rebuild, .apply_reads, .read, .unread_refresh, .list_backfill }) |work| {
            if (!self.due(work, now_ms)) continue;
            const identity = self.jobIdentity();
            if (work != .me_check and identity == null) continue;
            if (work != .me_check and work != .unread_refresh and !self.writable(now_ms)) continue;
            if (work == .apply_reads and self.reads_in.facts.items.len == 0) {
                self.items.getPtr(work).pending = false;
                continue;
            }
            // Marks are the user's, and only for what they saw in front.
            if (work == .read and (!self.active or self.read_waiting or self.reads.items.len == 0)) {
                if (self.reads.items.len == 0) self.items.getPtr(work).pending = false;
                continue;
            }
            if (work == .list_backfill and !self.head_known) {
                self.items.getPtr(work).pending = false;
                continue;
            }
            const id = self.nextId() orelse return null;
            const item = self.items.getPtr(work);
            item.pending = false;
            item.running = id;
            if (work == .apply_reads) std.mem.swap(ReadBatch, &self.reads_in, &self.reads_applying);
            return .{ .id = id, .identity = identity, .work = switch (work) {
                .me_check => .me_check,
                .rebuild => .rebuild,
                .apply_reads => .{ .apply_reads = self.reads_applying.facts.items },
                .read => .{ .read = self.readStart() },
                .unread_refresh => .unread_refresh,
                .list_backfill => .{ .list_backfill = .{ .limit = self.backfill_limit, .by_time = self.backfill_by_time } },
                else => unreachable,
            } };
        }
        return null;
    }

    fn runningWork(self: *const Runtime, id: u64) ?Work {
        for (std.enums.values(Work)) |work| if (self.items.get(work).running == id) return work;
        return null;
    }

    fn succeed(self: *Runtime, work: Work) void {
        self.items.getPtr(work).* = .{ .pending = self.items.get(work).pending };
        self.connected();
        switch (work) {
            .me_check => self.health.set(.me, .ok),
            .unread_refresh => self.health.set(.unread, .ok),
            .head_pull => self.health.set(.pull, .ok),
            else => {},
        }
        if (self.healthy()) self.diagnostic = null;
    }

    /// Connectivity is back: every transport delay goes, a content one stays.
    fn connected(self: *Runtime) void {
        for (std.enums.values(Work)) |other| {
            const item = self.items.getPtr(other);
            if (!item.content) {
                item.failures = 0;
                item.retry_at = null;
            }
        }
    }

    fn healthy(self: *const Runtime) bool {
        for (std.enums.values(Health)) |item| if (self.health.get(item) == .failed) return false;
        return true;
    }

    fn fail(self: *Runtime, now_ms: u64, work: Work, failure: Failure) void {
        const item = self.items.getPtr(work);
        switch (failure) {
            .refused => {
                self.refused = true;
                self.next_poll_ms = null;
                return;
            },
            .storage => {
                // The mirror's own trouble: the work backs off, at least
                // until writes resume, and the connection state is untouched.
                item.pending = true;
                item.failures +|= 1;
                item.content = true;
                var at = now_ms +| Limits.retry_ms[@min(item.failures, Limits.retry_ms.len) - 1];
                if (self.storage == .full) if (self.storage_retry_ms) |until| {
                    at = @max(at, until);
                };
                item.retry_at = at;
                return;
            },
            else => {},
        }
        // The user asked for one page back; asking again is theirs.
        if (work == .list_backfill) {
            item.pending = false;
            return;
        }
        item.pending = true;
        item.failures +|= 1;
        item.content = failure == .content;
        var delay = Limits.retry_ms[@min(item.failures, Limits.retry_ms.len) - 1];
        if (failure == .transport) if (failure.transport.retry_after_s) |seconds| {
            delay = @max(delay, @min(@as(u64, seconds) * 1000, Limits.retry_after_max_ms));
        };
        item.retry_at = now_ms +| delay;
        const diagnostic: ?Diagnostic = switch (failure) {
            .transport => |value| value.diagnostic,
            .content => |value| value,
            else => null,
        };
        switch (work) {
            .me_check => self.health.set(.me, .failed),
            .unread_refresh => self.health.set(.unread, .failed),
            .head_pull => self.health.set(.pull, .failed),
            else => return,
        }
        self.diagnostic = diagnostic;
    }

    fn completeSync(self: *Runtime, now_ms: u64, wall_ms: u64, id: u64, result: SyncResult) std.mem.Allocator.Error!bool {
        const work = self.runningWork(id) orelse return false;
        self.items.getPtr(work).running = null;
        if (work == .apply_reads) {
            // Written or not, the events are done with. What the user read
            // is reflected in MetaTeam's count, which is read again; one
            // that could not be written is brought in line by that count.
            for (self.reads_applying.facts.items) |fact| {
                if (fact.who == .me or result == .failed) self.want(.unread_refresh, true);
            }
            self.reads_applying.clear();
            self.items.getPtr(work).* = .{ .pending = self.items.get(work).pending };
            if (result == .applied) self.list_dirty = true;
            try self.rebuildRows();
            return true;
        }
        switch (result) {
            .applied => {},
            .failed => |failure| {
                // A mark MetaTeam refuses or cannot place is dropped: the
                // next one the user sees is sent fresh.
                if (work == .read and (failure == .not_found or failure == .content)) {
                    self.settleRead(false);
                    if (self.reads.items.len != 0) self.want(.read, true);
                } else self.fail(now_ms, work, failure);
                // An unknown cursor: is this still the same member?
                if (failure == .not_found and work == .list_backfill) {
                    self.causes.insert(.tail_404);
                    self.want(.me_check, true);
                }
            },
            .me => |me| {
                self.succeed(work);
                try self.confirm(me.id);
            },
            .read => |outcome| {
                // A mark that took is a request that worked, like any other.
                if (outcome == .marked) {
                    self.succeed(work);
                    self.writeTook(now_ms);
                }
                self.items.getPtr(work).* = .{};
                switch (outcome) {
                    .marked => |up_to| {
                        const peer = self.reads.items[0].peer;
                        const count = if (self.unreadOf(peer.slice())) |entry| entry.unread else 0;
                        try self.recordRead(peer, up_to, count);
                        self.settleRead(true);
                        self.want(.unread_refresh, true);
                        self.list_dirty = true;
                    },
                    .skipped => self.settleRead(true),
                    .waiting => self.read_waiting = true,
                }
                if (self.reads.items.len != 0 and !self.read_waiting) self.want(.read, true);
            },
            .rebuilt => |revision| {
                self.succeed(work);
                self.writeTook(now_ms);
                self.revision_floor = @max(self.revision_floor, revision);
                self.head_known = false;
                self.history_complete = false;
                // A list read before the rebuild shows what it emptied,
                // and would make the old head known again.
                self.list_id = null;
                self.want(.head_pull, true);
                self.list_dirty = true;
            },
            .unread => |unread| {
                self.succeed(work);
                try self.takeUnread(id, wall_ms, unread);
            },
            .backfill => |page| {
                self.succeed(work);
                if (page.commit.stored) self.writeTook(now_ms);
                _ = try self.noteCommit(page.commit);
                self.backfill_limit = page.limit;
                self.k +|= Limits.list_page;
                self.list_dirty = true;
            },
        }
        try self.rebuildRows();
        return true;
    }

    /// MetaTeam's count, unless the one shown is newer: a hello counts from
    /// when Application handed it over, a `/unread` from when it was asked
    /// for. A `/unread` asked for between a hello's arrival and its handing
    /// over counts as older; the one the hello asks for right after makes
    /// up for it.
    fn takeUnread(self: *Runtime, sequence: u64, wall_ms: u64, unread: *const Unread) std.mem.Allocator.Error!void {
        if (sequence <= self.unread_seq) return;
        self.unread_seq = sequence;
        self.synced_at_ms = wall_ms;
        try self.by_peer.resize(self.allocator, unread.by_peer.len);
        @memcpy(self.by_peer.items, unread.by_peer);
        self.normalizeSelfUnread();
        self.unread_total = unread.total;
        self.list_dirty = true;
    }

    /// The member `/me` answered with: the same one settles the causes it
    /// was asked for, another one is an identity change.
    pub fn confirmMember(self: *Runtime, binding: u64, member: Id) std.mem.Allocator.Error!bool {
        if (!self.accepts(binding) or self.refused) return false;
        try self.confirm(member);
        try self.rebuildRows();
        return true;
    }

    fn confirm(self: *Runtime, member: Id) std.mem.Allocator.Error!void {
        const same = if (self.owner_id) |*owner| owner.eql(member.slice()) else false;
        if (same) self.settleCauses() else try self.establish(member);
        self.causes = .initEmpty();
    }

    /// `/me` answered with the member already known.
    fn settleCauses(self: *Runtime) void {
        if (self.causes.contains(.head_404)) self.want(.rebuild, true);
        if (self.causes.contains(.tail_404)) self.backfill_by_time = true;
        if (self.causes.contains(.sender_mismatch)) {
            for (self.suspect.items) |id| {
                for (self.confirmed.items) |*seen| {
                    if (seen.eql(id.slice())) break;
                } else self.confirmed.append(self.allocator, id) catch {};
            }
            self.suspect.clearRetainingCapacity();
            self.want(.head_pull, true);
        }
    }

    /// The member is new to this binding, or another one: everything of the
    /// previous identity goes, and the new one syncs at once.
    fn establish(self: *Runtime, owner: Id) std.mem.Allocator.Error!void {
        const pull_ok = self.health.get(.me);
        self.clearIdentity();
        self.health.set(.me, pull_ok);
        self.owner_id = owner;
        if (self.service) |service| self.account_scope = accountScope(service, owner.slice());
        self.list_dirty = true;
        self.want(.head_pull, true);
        self.want(.unread_refresh, true);
        self.normalizeSelfUnread();
    }

    fn beginForward(self: *Runtime, now_ms: u64) ?ForwardStart {
        if (!self.syncAllowed() or !self.writable(now_ms)) return null;
        if (!self.due(.head_pull, now_ms)) return null;
        // `/me` first: after a poll tick, a 404 or a sender mismatch.
        const me = self.items.get(.me_check);
        if (me.pending or me.running != null) return null;
        // Then a rebuild the 404 asked for: the head it replaces would only
        // be refused again.
        const rebuild = self.items.get(.rebuild);
        if (rebuild.pending or rebuild.running != null) return null;
        const identity = self.jobIdentity() orelse return null;
        const id = self.nextId() orelse return null;
        const item = self.items.getPtr(.head_pull);
        item.pending = false;
        item.running = id;
        self.forward_id = id;
        return .{ .id = id, .identity = identity };
    }

    fn forwardCommitted(self: *Runtime, id: u64, revision: u64) std.mem.Allocator.Error!bool {
        if (self.forward_id != id) return false;
        self.revision_floor = @max(self.revision_floor, revision);
        const first = !self.head_known;
        self.head_known = true;
        self.initial_failed = false;
        self.list_dirty = true;
        self.releaseReads();
        return first;
    }

    fn completeForward(self: *Runtime, now_ms: u64, wall_ms: u64, id: u64, result: ForwardResult) std.mem.Allocator.Error!bool {
        if (self.forward_id != id) return false;
        self.forward_id = null;
        self.items.getPtr(.head_pull).running = null;
        const advanced = try self.noteCommit(result.commit);
        if (advanced or (result.failure == null and result.commit.mismatch.len == 0)) self.writeTook(now_ms);
        if (result.commit.received) self.want(.unread_refresh, true);
        if (result.commit.mismatch.len != 0) {
            // No progress, and no delay: `/me` decides, then this runs again.
            self.items.getPtr(.head_pull).pending = true;
        } else if (result.failure) |failure| {
            if (failure == .not_found) {
                self.causes.insert(.head_404);
                self.want(.me_check, true);
                self.items.getPtr(.head_pull).pending = true;
            } else if (advanced and (failure == .transport)) {
                // Progress before the break: go on at once.
                self.items.getPtr(.head_pull).pending = true;
            } else {
                self.fail(now_ms, .head_pull, failure);
                if (!self.head_known) self.initial_failed = true;
            }
        } else {
            self.succeed(.head_pull);
            self.last_pull_ms = now_ms;
            self.synced_at_ms = wall_ms;
            self.releaseReads();
            if (result.complete) {
                // An empty answer on an empty mirror: there is no history.
                self.head_known = true;
                self.initial_failed = false;
            }
        }
        if (result.commit.stored or result.commit.mismatch.len != 0) self.list_dirty = true;
        try self.rebuildRows();
        return true;
    }

    /// What a commit says about the scope. Returns whether it stored anything.
    fn noteCommit(self: *Runtime, commit: CommitFacts) std.mem.Allocator.Error!bool {
        self.revision_floor = @max(self.revision_floor, commit.revision);
        if (commit.ahead) self.want(.head_pull, true);
        if (commit.mismatch.len != 0) {
            for (commit.mismatch) |id| {
                for (self.suspect.items) |*seen| {
                    if (seen.eql(id.slice())) break;
                } else try self.suspect.append(self.allocator, id);
            }
            self.causes.insert(.sender_mismatch);
            self.want(.me_check, true);
        }
        if (commit.stored) self.list_dirty = true;
        return commit.stored;
    }

    fn observed(self: *Runtime, epoch: u64, commit: CommitFacts) std.mem.Allocator.Error!bool {
        if (epoch != self.identity_epoch) return false;
        _ = try self.noteCommit(commit);
        return false;
    }

    /// The user saw a conversation through `up_to`. Accepted only in the
    /// foreground, for the current binding and member, while authorized, and
    /// for a conversation Product can name; whether `up_to` is kept there
    /// is the mark's own check.
    fn markRead(self: *Runtime, binding: u64, peer: []const u8, up_to: []const u8) CommandOutcome {
        if (!self.available) return .unavailable;
        if (!self.active or !self.accepts(binding) or self.refused or self.owner_id == null) return .rejected;
        if (!self.knowsPeer(binding, peer)) return .rejected;
        const member = Id.init(peer) catch return .rejected;
        const message = Id.init(up_to) catch return .rejected;
        const entry = for (self.reads.items) |*item| {
            if (item.peer.eql(peer)) break item;
        } else blk: {
            self.reads.append(self.allocator, .{ .peer = member }) catch return .rejected;
            break :blk &self.reads.items[self.reads.items.len - 1];
        };
        // The latest seen goes last: seen again, a candidate moves there; a
        // new one past the limit drops the oldest.
        var index: usize = 0;
        while (index < entry.count) : (index += 1) if (entry.candidates[index].eql(up_to)) break;
        if (index == entry.count and entry.count == Limits.read_candidates) index = 0;
        if (index < entry.count) {
            std.mem.copyForwards(Id, entry.candidates[index .. entry.count - 1], entry.candidates[index + 1 .. entry.count]);
            entry.count -= 1;
        }
        entry.candidates[entry.count] = message;
        entry.count += 1;
        self.read_generation +%= 1;
        entry.generation = self.read_generation;
        self.want(.read, true);
        return .accepted;
    }

    fn readStart(self: *Runtime) ReadStart {
        const entry = &self.reads.items[0];
        var read: ReadStart = .{
            .peer = entry.peer,
            .count = entry.count,
            .server_unread = if (self.unreadOf(entry.peer.slice())) |unread| unread.unread else 0,
            .last = null,
        };
        @memcpy(read.candidates[0..entry.count], entry.candidates[0..entry.count]);
        for (self.read_done.items) |*done| if (done.peer.eql(entry.peer.slice())) {
            read.last = .{ .up_to = done.up_to, .server_unread = done.server_unread };
        };
        self.read_started = entry.generation;
        return read;
    }

    /// The first conversation's mark is done; one accepted since stays.
    fn settleRead(self: *Runtime, keep_newer: bool) void {
        if (self.reads.items.len == 0) return;
        if (keep_newer and self.reads.items[0].generation != self.read_started) {
            // Another acceptance came in while this one ran: send again.
            const entry = self.reads.orderedRemove(0);
            self.reads.append(self.allocator, entry) catch {};
            return;
        }
        _ = self.reads.orderedRemove(0);
    }

    fn recordRead(self: *Runtime, peer: Id, up_to: Id, count: u64) std.mem.Allocator.Error!void {
        for (self.read_done.items) |*done| if (done.peer.eql(peer.slice())) {
            done.* = .{ .peer = peer, .up_to = up_to, .server_unread = count };
            return;
        };
        try self.read_done.append(self.allocator, .{ .peer = peer, .up_to = up_to, .server_unread = count });
    }

    fn releaseReads(self: *Runtime) void {
        if (!self.read_waiting) return;
        self.read_waiting = false;
        if (self.reads.items.len != 0) self.want(.read, true);
    }

    fn beginList(self: *Runtime) ?ListStart {
        if (!self.available or !self.bound or self.list_id != null or !self.list_dirty) return null;
        if (self.account_scope == null and self.owner_probed) {
            self.list_dirty = false;
            return null;
        }
        const id = self.nextId() orelse return null;
        self.list_id = id;
        self.list_dirty = false;
        if (self.account_scope == null) self.owner_probed = true;
        return .{ .id = id, .epoch = self.identity_epoch, .scope = self.account_scope, .k = self.k, .viewing = self.viewing };
    }

    fn completeList(self: *Runtime, id: u64, result: ListResult) std.mem.Allocator.Error!bool {
        if (self.list_id != id) return false;
        self.list_id = null;
        switch (result) {
            .failed => {},
            .owner => |owner| {
                // The member this connection had: its mirror shows, and
                // nothing syncs until /me confirms or replaces it.
                if (owner) |member| if (self.owner_id == null) {
                    try self.establish(member);
                    self.causes.insert(.poll_tick);
                    self.want(.me_check, true);
                };
            },
            .list => |list| {
                try self.summaries.resize(self.allocator, list.rows.len);
                @memcpy(self.summaries.items, list.rows);
                self.total = list.total;
                self.head_known = list.head_known or self.head_known;
                self.history_complete = list.history_complete;
                self.reset_revision = list.reset_revision;
                self.revision_floor = @max(self.revision_floor, list.revision);
                self.viewing_revision = list.viewing_revision;
                self.list_loaded = true;
            },
        }
        try self.rebuildRows();
        return true;
    }

    fn setStorage(self: *Runtime, storage: Storage) bool {
        if (self.storage == storage) return false;
        self.storage = storage;
        self.storage_retry_ms = null;
        return true;
    }

    /// Application paused writes for space until this time.
    pub fn pauseWrites(self: *Runtime, until_ms: u64) void {
        if (self.storage != .full) self.storage_resume = self.storage;
        self.storage = .full;
        self.storage_retry_ms = until_ms;
    }

    /// A write that waited for the pause took: there is space again. One
    /// that failed for space renewed the pause before its result came, so it
    /// is still ahead.
    fn writeTook(self: *Runtime, now_ms: u64) void {
        if (self.storage != .full) return;
        if (self.storage_retry_ms) |at| if (now_ms < at) return;
        self.storage = self.storage_resume;
        self.storage_retry_ms = null;
    }

    /// The user's retry: every delay goes, content ones too, and the
    /// identity, the forward sync and the count run at once.
    fn retry(self: *Runtime, now_ms: u64, binding: u64) CommandOutcome {
        if (!self.available) return .unavailable;
        if (!self.accepts(binding)) return .rejected;
        self.refused = false;
        for (std.enums.values(Work)) |work| {
            const item = self.items.getPtr(work);
            item.failures = 0;
            item.content = false;
            item.retry_at = null;
        }
        self.causes.insert(.poll_tick);
        self.want(.me_check, true);
        self.want(.head_pull, true);
        self.want(.unread_refresh, true);
        self.next_poll_ms = now_ms +| Limits.poll_interval_ms;
        if (self.storage == .full) self.storage_retry_ms = now_ms;
        // The long connection opens again at once, its delays from the start.
        self.stream.attempt = 0;
        if (self.stream.phase == .waiting) self.stream.until_ms = now_ms;
        return .accepted;
    }

    /// The long connection is wanted while the binding is usable, in the
    /// foreground and in the background alike: there it keeps the count and
    /// the list current, and marks nothing read.
    fn streamWanted(self: *const Runtime) bool {
        return self.available and self.bound and !self.refused and self.storage != .failed;
    }

    fn ofStream(self: *const Runtime, id: u64) bool {
        return self.stream.id == id and self.streamWanted();
    }

    fn beginStream(self: *Runtime, now_ms: u64) ?StreamStart {
        if (!self.streamWanted() or self.stream.id != null) return null;
        if (self.stream.phase == .waiting and now_ms < self.stream.until_ms) return null;
        const id = self.nextId() orelse return null;
        self.stream = .{ .phase = .connecting, .id = id, .attempt = self.stream.attempt };
        return .{ .id = id };
    }

    /// The connection is live. A hello is `/me` and `/unread` answering at
    /// once; one that could not be read asks `/me` instead. Either way the
    /// connection works: transport delays go, and the forward sync from
    /// `head` and the count run at once.
    fn streamHello(self: *Runtime, now_ms: u64, wall_ms: u64, id: u64, hello: ?*const Hello) std.mem.Allocator.Error!bool {
        if (!self.ofStream(id)) return false;
        if (self.stream.phase != .live) self.stream.live_since_ms = now_ms;
        self.stream.phase = .live;
        self.connected();
        if (hello) |value| {
            try self.confirm(value.me.id);
            // `/me` answered: nothing asked for it is left.
            const me = self.items.getPtr(.me_check);
            if (me.running == null) me.* = .{};
            self.health.set(.me, .ok);
            try self.takeUnread(self.nextId() orelse self.unread_seq, wall_ms, &value.unread);
            self.health.set(.unread, .ok);
            if (self.healthy()) self.diagnostic = null;
        } else {
            self.causes.insert(.hello_oversized);
            self.want(.me_check, true);
        }
        self.want(.head_pull, true);
        self.want(.unread_refresh, true);
        try self.rebuildRows();
        return true;
    }

    /// A read event waits for the mirror. One that could not be read, or
    /// more than wait, is brought in line by syncing and reading the count:
    /// the forward sync brings what is new with its read state, the count
    /// clears what MetaTeam no longer counts, and opening a conversation
    /// reads its newest page again.
    fn streamRead(self: *Runtime, id: u64, read: ?*const ReadFact) std.mem.Allocator.Error!void {
        if (!self.ofStream(id)) return;
        if (read) |fact| if (self.owner_id != null and self.reads_in.facts.items.len < Limits.read_queue) {
            try self.reads_in.add(fact.*);
            self.want(.apply_reads, true);
            return;
        };
        self.want(.head_pull, true);
        self.want(.unread_refresh, true);
    }

    /// The current organization changed or was disabled: the identity is
    /// gone, and MetaTeam ends the connection. It is not opened again at
    /// once: a disabled organization would make that a tight loop. Taken
    /// even from a connection no longer wanted, as after a refusal: its
    /// worker fenced the identity's commits off already, and only a new
    /// identity lets work go on.
    fn streamOrg(self: *Runtime, id: u64) std.mem.Allocator.Error!bool {
        if (!self.available or !self.bound or self.stream.id != id) return false;
        self.clearIdentity();
        try self.rebuildRows();
        return true;
    }

    fn completeStream(self: *Runtime, now_ms: u64, id: u64, end: StreamEnd) bool {
        if (self.stream.id != id) return false;
        const lived = if (self.stream.live_since_ms) |since| now_ms -| since >= Limits.stream_reset_after_ms else false;
        self.stream.id = null;
        self.stream.live_since_ms = null;
        switch (end) {
            .refused => {
                self.refused = true;
                self.next_poll_ms = null;
                self.stream.phase = .off;
                return true;
            },
            .ended => |retry_after_s| {
                if (!self.streamWanted()) {
                    self.stream.phase = .off;
                    return false;
                }
                if (lived) self.stream.attempt = 0;
                var delay = Limits.stream_retry_ms[@min(self.stream.attempt, Limits.stream_retry_ms.len - 1)];
                self.stream.attempt +|= 1;
                if (retry_after_s) |seconds| delay = @max(delay, @min(@as(u64, seconds) * 1000, Limits.retry_after_max_ms));
                self.stream.phase = .waiting;
                self.stream.until_ms = now_ms +| delay;
                return false;
            },
        }
    }

    /// More conversations: the next rows kept locally, else one page of the
    /// global list going back.
    fn loadEarlier(self: *Runtime, binding: u64) CommandOutcome {
        if (!self.available) return .unavailable;
        if (!self.accepts(binding) or self.refused or !self.head_known) return .rejected;
        if (self.total > self.k) {
            self.k +|= Limits.list_page;
            self.list_dirty = true;
            return .accepted;
        }
        if (self.history_complete) return .rejected;
        self.want(.list_backfill, true);
        return .accepted;
    }

    fn hasEarlier(self: *const Runtime) bool {
        return self.head_known and (self.total > self.k or !self.history_complete);
    }

    fn admitConversation(self: *const Runtime, binding: u64, peer: []const u8) Admission {
        if (!self.available or !self.bound) return .unavailable;
        if (binding != self.binding) return .stale_binding;
        if (self.refused) return .forbidden;
        if (self.storage == .failed) return .failed;
        if (!self.knowsPeer(binding, peer)) return .unknown_peer;
        if (self.head_known) return .run;
        return if (self.initial_failed) .failed else .hold;
    }

    fn viewConversation(self: *Runtime, binding: u64, peer: []const u8) std.mem.Allocator.Error!bool {
        if (!self.accepts(binding)) return false;
        const id = Id.init(peer) catch return false;
        if (self.viewing) |*current| if (current.eql(peer)) return false;
        self.viewing = id;
        self.viewing_revision = null;
        self.list_dirty = true;
        try self.rebuildRows();
        return true;
    }

    /// Whether a Renderer request about this conversation may name it: one
    /// the list shows, an unread sender, a member of the directory, or `me`.
    pub fn knowsPeer(self: *const Runtime, binding: u64, peer: []const u8) bool {
        if (!self.accepts(binding)) return false;
        if (std.mem.eql(u8, peer, self_peer_id)) return true;
        for (self.summaries.items) |*row| if (row.peer.id.eql(peer)) return true;
        for (self.by_peer.items) |*entry| if (entry.peer.id.eql(peer)) return true;
        for (self.directory.items) |*member| if (member.id.eql(peer)) return true;
        if (self.viewing) |*viewing| if (viewing.eql(peer)) return true;
        return false;
    }

    /// Where a message to this conversation goes: `me` or the member's id.
    fn sendTarget(self: *const Runtime, binding: u64, peer: []const u8) ?Id {
        if (!self.knowsPeer(binding, peer) or self.refused) return null;
        if (self.owner_id) |*owner| if (owner.eql(peer)) return Id.init(self_peer_id) catch unreachable;
        return Id.init(peer) catch null;
    }

    fn recordPeople(self: *Runtime, binding: u64, members: []const Member) std.mem.Allocator.Error!bool {
        if (!self.accepts(binding)) return false;
        try self.directory.resize(self.allocator, 0);
        for (members) |member| {
            if (self.owner_id) |*owner| if (owner.eql(member.id.slice())) continue;
            try self.directory.append(self.allocator, member);
        }
        return false;
    }

    pub fn recordDetail(self: *Runtime, binding: u64, requested: Id, canonical: ?Id) bool {
        if (!self.accepts(binding)) return false;
        self.verified_task = if (self.account_scope != null and !self.refused and canonical != null)
            .{ .requested = requested, .canonical = canonical.? }
        else
            null;
        return self.verified_task != null;
    }

    /// MetaTeam counts what the user sent themself under their own id;
    /// here it is the `me` conversation.
    fn normalizeSelfUnread(self: *Runtime) void {
        const owner = self.owner_id orelse return;
        if (owner.eql(self_peer_id)) return;
        for (self.by_peer.items, 0..) |*entry, i| {
            if (!entry.peer.id.eql(owner.slice())) continue;
            for (self.by_peer.items) |*other| {
                if (!other.peer.id.eql(self_peer_id)) continue;
                other.unread +|= entry.unread;
                if (entry.last_at_ms) |at| other.last_at_ms = @max(other.last_at_ms orelse 0, at);
                _ = self.by_peer.swapRemove(i);
                return;
            }
            entry.peer = selfPeer(entry.peer);
            return;
        }
    }

    fn unreadOf(self: *const Runtime, peer: []const u8) ?*const PeerUnread {
        for (self.by_peer.items) |*entry| if (entry.peer.id.eql(peer)) return entry;
        return null;
    }

    /// The local rows, the unread senders without one, and the open
    /// conversation, by latest activity.
    fn rebuildRows(self: *Runtime) std.mem.Allocator.Error!void {
        self.rows.clearRetainingCapacity();
        if (!self.bound) return;
        for (self.summaries.items) |*row| {
            const unread = self.unreadOf(row.peer.id.slice());
            const viewing = if (self.viewing) |*id| id.eql(row.peer.id.slice()) else false;
            try self.rows.append(self.allocator, .{
                .peerId = row.peer.id.slice(),
                .name = row.peer.name.slice(),
                .username = if (row.peer.username) |*name| name.slice() else if (unread) |entry| if (entry.peer.username) |*name| name.slice() else null else null,
                .unread = .{ .value = if (unread) |entry| entry.unread else 0 },
                .latest = .{
                    .id = row.latest_id.slice(),
                    .direction = row.direction,
                    .preview = row.preview.slice(),
                    .sentAtMs = .{ .value = row.latest_at_ms },
                    .unavailable = row.unusable,
                },
                .lastAtMs = if (unread) |entry| if (entry.last_at_ms) |at| U64{ .value = at } else null else null,
                .revision = .{ .value = @max(if (viewing) self.viewing_revision orelse row.revision else row.revision, self.reset_revision) },
            });
        }
        for (self.by_peer.items) |*entry| {
            if (entry.unread == 0 or self.rowIndex(entry.peer.id.slice()) != null) continue;
            try self.rows.append(self.allocator, .{
                .peerId = entry.peer.id.slice(),
                .name = entry.peer.name.slice(),
                .username = if (entry.peer.username) |*name| name.slice() else null,
                .unread = .{ .value = entry.unread },
                .latest = null,
                .lastAtMs = if (entry.last_at_ms) |at| .{ .value = at } else null,
                .revision = .{ .value = self.viewedRevision(entry.peer.id.slice()) },
            });
        }
        // The open conversation is always there, kept locally or not.
        if (self.viewing) |*viewing| if (self.rowIndex(viewing.slice()) == null) {
            const member = self.memberOf(viewing.slice());
            try self.rows.append(self.allocator, .{
                .peerId = viewing.slice(),
                .name = if (member) |m| m.name.slice() else viewing.slice(),
                .username = if (member) |m| if (m.username) |*name| name.slice() else null else null,
                .unread = .{ .value = 0 },
                .latest = null,
                .lastAtMs = null,
                .revision = .{ .value = self.viewedRevision(viewing.slice()) },
            });
        };
        std.mem.sort(ConversationView, self.rows.items, {}, struct {
            fn time(row: ConversationView) u64 {
                return @max(if (row.lastAtMs) |v| v.value else 0, if (row.latest) |v| v.sentAtMs.value else 0);
            }
            fn less(_: void, a: ConversationView, b: ConversationView) bool {
                const left = time(a);
                const right = time(b);
                if (left != right) return left > right;
                return std.mem.order(u8, a.peerId, b.peerId) == .lt;
            }
        }.less);
    }

    fn viewedRevision(self: *const Runtime, peer: []const u8) u64 {
        const viewing = if (self.viewing) |*id| id.eql(peer) else false;
        return @max(if (viewing) self.viewing_revision orelse 0 else 0, self.reset_revision);
    }

    fn memberOf(self: *const Runtime, peer: []const u8) ?*const Member {
        for (self.directory.items) |*member| if (member.id.eql(peer)) return member;
        return null;
    }

    fn rowIndex(self: *const Runtime, peer: []const u8) ?usize {
        for (self.rows.items, 0..) |*row, index| if (std.mem.eql(u8, row.peerId, peer)) return index;
        return null;
    }

    pub fn view(self: *const Runtime) View {
        const current = self.state();
        const counted = self.bound and (current == .ready or current == .@"unreachable" or current == .checking);
        return .{
            .binding = .{ .value = self.binding },
            .state = current,
            .storage = self.storage,
            .foreground = self.active,
            .accountScope = if (self.account_scope) |*scope| scope else null,
            .unreadTotal = if (counted) if (self.unread_total) |total| U64{ .value = total } else null else null,
            .syncedAtMs = if (self.synced_at_ms) |at| U64{ .value = at } else null,
            .conversations = self.rows.items,
            .conversationsLoaded = self.list_loaded,
            .loadingConversations = self.items.get(.list_backfill).running != null or self.items.get(.list_backfill).pending,
            .hasEarlier = self.hasEarlier(),
            .diagnostic = if (current == .@"unreachable") self.diagnostic else null,
        };
    }
};

// ---------------------------------------------------------------------------
// The Renderer projection and command results.

pub const LatestView = struct {
    id: []const u8,
    /// Null for a message this client cannot show.
    direction: ?Direction,
    preview: []const u8,
    sentAtMs: U64,
    unavailable: ?UnusableReason,
};

pub const ConversationView = struct {
    peerId: []const u8,
    username: ?[]const u8,
    name: []const u8,
    /// MetaTeam's own count, never a local one.
    unread: U64,
    latest: ?LatestView,
    /// When their latest unread message arrived, from the unread facts.
    lastAtMs: ?U64,
    /// Grows whenever anything shown in this conversation changes; the
    /// open conversation reads `changes` from the revision it holds.
    revision: U64,
};

/// Borrowed, key-free and URL-free projection; serialize from the main thread.
pub const View = struct {
    accountScope: ?[]const u8 = null,
    binding: U64,
    state: State,
    storage: Storage,
    /// The application is in the foreground: only then is anything marked read.
    foreground: bool,
    unreadTotal: ?U64,
    syncedAtMs: ?U64,
    conversations: []const ConversationView,
    conversationsLoaded: bool,
    loadingConversations: bool,
    hasEarlier: bool,
    diagnostic: ?Diagnostic,
};

pub const PageKind = enum { latest, before, changes };

/// A Renderer read of one conversation page. Borrowed for the call.
pub const ConversationRequest = struct {
    binding: u64,
    request_id: u64,
    peer: []const u8,
    kind: PageKind,
    /// For `before`: the oldest message the Renderer holds.
    anchor: ?[]const u8 = null,
    /// For `changes`: the revision the Renderer holds.
    since: ?u64 = null,
};

/// A Renderer read of one linked task. Borrowed for the call.
pub const TaskRequest = struct {
    binding: u64,
    request_id: u64,
    task: []const u8,
};

pub const RecipientView = struct {
    peerId: []const u8,
    name: []const u8,
    read: bool,
    readAtMs: ?U64,
};

pub const MessageKind = enum { message, unavailable };

pub const MessageView = struct {
    id: []const u8,
    kind: MessageKind,
    /// For `unavailable`: why it cannot be shown. It has no content.
    unavailableReason: ?UnusableReason,
    direction: ?Direction,
    fromPeerId: ?[]const u8,
    fromName: ?[]const u8,
    /// The agent that sent it ("client@host"), when an agent did.
    fromAgent: ?[]const u8,
    /// Received and not read, as last known here.
    unread: bool,
    recipients: []const RecipientView,
    text: []const u8,
    /// The text was cut: longer than one message's display bound, or than
    /// one Bridge result.
    truncated: bool,
    sentAtMs: U64,
    taskIds: []const []const u8,
};

pub const ConversationState = enum { ready, stale_binding, unknown_peer, superseded, unavailable, forbidden, not_found, failed };

pub const ConversationPage = struct {
    binding: U64,
    requestId: U64,
    state: ConversationState,
    peerId: []const u8,
    /// For `changes`, everything up to this revision is in; for the other
    /// pages, the conversation's revision to read `changes` from.
    revision: U64,
    /// Oldest first.
    messages: []const MessageView,
    /// More messages exist before the first one returned, here or on MetaTeam.
    hasEarlier: bool,
    /// False when the Renderer must read `latest` again instead: the mirror
    /// started over since its revision.
    complete: bool,
};

pub const NoteView = struct {
    text: []const u8,
    atMs: ?U64,
    by: ?[]const u8,
};

pub const ChildView = struct {
    id: []const u8,
    name: []const u8,
    progress: ?[]const u8,
};

pub const TaskView = struct {
    id: []const u8,
    canLink: bool = false,
    name: []const u8,
    progress: ?[]const u8,
    state: ?[]const u8,
    path: ?[]const u8,
    description: ?[]const u8,
    assignees: []const []const u8,
    createdBy: ?[]const u8,
    updatedAtMs: ?U64,
    lastNote: ?NoteView,
    /// Oldest first. Older ones are left out when the detail does not fit.
    notes: []const NoteView,
    children: []const ChildView,
};

/// A shared file. Its download address stays in Application; `downloadable`
/// only says whether there is one to open.
pub const FileView = struct {
    id: []const u8,
    name: []const u8,
    tag: ?[]const u8,
    sizeBytes: ?U64,
    mime: ?[]const u8,
    description: ?[]const u8,
    by: ?[]const u8,
    updatedAtMs: ?U64,
    path: ?[]const u8,
    content: ?[]const u8,
    /// The content was cut to fit one Bridge result.
    contentTruncated: bool,
    downloadable: bool,
};

pub const ProjectFileView = struct {
    id: []const u8,
    name: []const u8,
    tag: ?[]const u8,
    sizeBytes: ?U64,
    mime: ?[]const u8,
    by: ?[]const u8,
    updatedAtMs: ?U64,
};

pub const TagCountView = struct {
    tag: []const u8,
    count: U64,
};

pub const ProjectView = struct {
    id: []const u8,
    name: []const u8,
    description: ?[]const u8,
    path: ?[]const u8,
    updatedAtMs: ?U64,
    files: []const ProjectFileView,
    /// More files exist than fit one Bridge result.
    filesTruncated: bool,
    fileTags: []const TagCountView,
};

pub const TaskState = enum { ready, stale_binding, superseded, unavailable, forbidden, not_found, failed };

/// One linked id's detail: when `ready`, exactly one of `task`, `file` and
/// `project` is present.
pub const TaskDetail = struct {
    binding: U64,
    requestId: U64,
    state: TaskState,
    task: ?TaskView,
    file: ?FileView,
    project: ?ProjectView,
};

pub const FileOpenRequest = struct {
    binding: u64,
    request_id: u64,
    file: []const u8,
};

/// `not_downloadable`: the id is not a file, or MetaTeam gave no usable
/// download address. `failed` includes the system refusing to open it.
pub const FileOpenState = enum { opened, stale_binding, superseded, unavailable, forbidden, not_found, not_downloadable, failed };

pub const FileOpen = struct {
    binding: U64,
    requestId: U64,
    state: FileOpenState,
};

/// A Renderer request to send one message to a conversation it can name:
/// one in the list, a member of the directory, or `me`. Borrowed for the call.
pub const SendRequest = struct {
    binding: u64,
    request_id: u64,
    peer: []const u8,
    text: []const u8,
    /// The `X-Request-Id`; the Renderer sends it again only for a retry.
    request_key: []const u8,
};

/// - `sent`: MetaTeam took the message.
/// - `failed`: no answer, or a server error; the same request may be sent
///   again under the same key.
/// - `forbidden`, `not_found`, `rejected`: MetaTeam refused it; it keeps
///   that answer for the same key.
/// - `busy`: another message is still being sent; nothing was sent.
/// - `unknown_peer`: the conversation has no address to send to.
/// - `superseded`: the Bridge connection ended before the answer.
pub const SendState = enum { sent, stale_binding, unknown_peer, busy, superseded, unavailable, forbidden, not_found, rejected, failed };

pub const SendResult = struct {
    binding: U64,
    requestId: U64,
    state: SendState,
    /// The message as MetaTeam took it, to show at once. It is not kept:
    /// only the forward sync brings it into the mirror.
    message: ?MessageView,
};

pub const MemberView = struct {
    peerId: []const u8,
    username: ?[]const u8,
    name: []const u8,
};

pub const PeopleState = enum { ready, stale_binding, superseded, unavailable, forbidden, not_found, failed };

pub const PeopleRequest = struct {
    binding: u64,
    request_id: u64,
};

pub const PeopleList = struct {
    binding: U64,
    requestId: U64,
    state: PeopleState,
    people: []const MemberView,
};

// ---------------------------------------------------------------------------
// Tests.

const testing = std.testing;

test "MetaTeam is recognised only by its published endpoint format" {
    var key: [256]u8 = undefined;
    const accepted = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "https://team.example.test/agent/v1/mcp/k/abc123", "https://team.example.test", "abc123" },
        .{ "http://192.0.2.10:8080/agent/v1/mcp/k/abc", "http://192.0.2.10:8080", "abc" },
        .{ "https://example.test/metateam/agent/v1/mcp/k/k-1_2.3~/", "https://example.test/metateam", "k-1_2.3~" },
        .{ "HTTPS://example.test/agent/v1/mcp/k/a%2Bb", "HTTPS://example.test", "a+b" },
        .{ "http://[::1]:9/agent/v1/mcp/k/x", "http://[::1]:9", "x" },
    };
    for (accepted) |case| {
        const match = matchDeviceEndpoint(case[0], &key) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(case[1], match.base);
        try testing.expectEqualStrings(case[2], match.key);
    }
    const rejected = [_][]const u8{
        "ftp://example.test/agent/v1/mcp/k/abc",
        "https://user@example.test/agent/v1/mcp/k/abc",
        "https://example.test/agent/v1/mcp/k/abc?x=1",
        "https://example.test/agent/v1/mcp/k/abc#f",
        "https://example.test/agent/v1/mcp/k/",
        "https://example.test/agent/v1/mcp/k/a/b",
        "https://example.test/agent/v1/mcp/abc",
        "https://example.test/mcp/k/abc",
        "https://metateam.example.test/mcp",
        "https://example.test/agent/v1/mcp/k/a%20b",
        "https://example.test/agent/v1/mcp/k/a%zz",
        "https://example.test/agent/v1/mcp/k/a b",
        "https:///agent/v1/mcp/k/abc",
        "/agent/v1/mcp/k/abc",
    };
    for (rejected) |url| try testing.expect(matchDeviceEndpoint(url, &key) == null);
}

test "request URLs keep the key out and encode every value" {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeUrl(&writer, "http://h.test/base", .unread);
    try testing.expectEqualStrings("http://h.test/base/open/v1/unread", writer.buffered());
    const cases = [_]struct { Request, []const u8 }{
        .{ .{ .messages = .{} }, "/open/v1/messages" },
        .{ .{ .messages = .{ .after_id = "a b&c" } }, "/open/v1/messages?afterId=a%20b%26c" },
        .{ .{ .messages = .{ .limit = 500 } }, "/open/v1/messages?limit=500" },
        .{ .{ .messages = .{ .before_id = "9", .limit = 250 } }, "/open/v1/messages?beforeId=9&limit=250" },
        .{ .{ .messages = .{ .before_ms = 1001, .limit = 500 } }, "/open/v1/messages?before=1001&limit=500" },
        .{ .{ .messages = .{ .peer = "me", .limit = 50 } }, "/open/v1/messages?peer=me&limit=50" },
        .{ .{ .messages = .{ .peer = "u 1", .after_ms = 9, .before_ms = 21, .limit = 50 } }, "/open/v1/messages?peer=u%201&after=9&before=21&limit=50" },
        .{ .me, "/open/v1/me" },
        .{ .people, "/open/v1/people" },
        .{ .{ .send = .{ .body = "{}", .request_key = "k" } }, "/open/v1/messages" },
        .{ .{ .read = .{ .body = "{}" } }, "/open/v1/read" },
        .{ .{ .task = "13066" }, "/open/v1/tasks/13066" },
    };
    for (cases) |case| {
        writer = .fixed(&buffer);
        try writeUrl(&writer, "http://h.test", case[0]);
        try testing.expectEqualStrings(case[1], writer.buffered()["http://h.test".len..]);
    }
}

test "a message goes to one member id or to me, and is marked read up to one message" {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeSendBody(&writer, "u-1", "hi");
    try testing.expectEqualStrings(
        \\{"to":["u-1"],"text":"hi"}
    , writer.buffered());
    writer = .fixed(&buffer);
    try writeReadBody(&writer, self_peer_id, "m-9");
    try testing.expectEqualStrings(
        \\{"peer":"me","upTo":"m-9"}
    , writer.buffered());
    try testing.expectEqual(SendState.sent, sendState(201));
    try testing.expectEqual(SendState.failed, sendState(null));
    try testing.expectEqual(SendState.rejected, sendState(400));
}

test "the user and the members are read by id; the user is not a member to write to" {
    const me = try parseMe(testing.allocator,
        \\{"data":{"id":"b970","username":"wenlin","name":"Lin","org":{"id":"o1","name":"Team"}}}
    );
    try testing.expectEqualStrings("b970", me.id.slice());
    try testing.expectEqualStrings("wenlin", me.username.?.slice());
    try testing.expectError(error.InvalidResponse, parseMe(testing.allocator,
        \\{"data":{"name":"no id"}}
    ));
    const people = try parsePeople(testing.allocator,
        \\{"data":{"people":[{"id":"b970","username":"wenlin","name":"Lin"},{"id":"3c1f","username":"zhujian","name":"Zhu"},{"id":"3c1f","name":"again"},{"name":"no id"},{"id":7}]}}
    , "b970");
    defer testing.allocator.free(people);
    try testing.expectEqual(@as(usize, 2), people.len);
    try testing.expectEqualStrings("3c1f", people[0].id.slice());
    try testing.expectEqualStrings("Zhu", people[0].name.slice());
    try testing.expectEqualStrings("7", people[1].id.slice());
}

test "responses keep numeric and string ids as exact text" {
    var unread = try parseUnread(testing.allocator,
        \\{"data":{"unread":3,"byPeer":[{"peer":{"id":"u-1","name":"Ann","extra":1},"unread":2},{"peer":{"id":18446744073709551615,"username":"bob"},"unread":1}],"more":true}}
    );
    defer unread.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 3), unread.total);
    try testing.expectEqualStrings("u-1", unread.by_peer[0].peer.id.slice());
    try testing.expectEqualStrings("Ann", unread.by_peer[0].peer.name.slice());
    try testing.expectEqualStrings("18446744073709551615", unread.by_peer[1].peer.id.slice());
    try testing.expectEqualStrings("bob", unread.by_peer[1].peer.name.slice());
}

test "unusable responses are rejected as a whole" {
    const bad = [_][]const u8{
        "",
        "[]",
        "{\"error\":{\"code\":\"401\"}}",
        "{\"data\":{\"byPeer\":[]}}",
        "{\"data\":{\"unread\":1.5}}",
        "{\"data\":{\"unread\":-1}}",
        "{\"data\":{\"unread\":1,\"byPeer\":[{\"peer\":{\"id\":1.5},\"unread\":1}]}}",
        "{\"data\":{\"unread\":1,\"byPeer\":{}}}",
    };
    for (bad) |body| try testing.expectError(error.InvalidResponse, parseUnread(testing.allocator, body));
}

test "task details read only the fields shown" {
    var detail = try parseDetail(testing.allocator,
        \\{"data":{"id":13066,"name":"Inbox","progress":"doing","path":"metawork / Inbox","assignees":[{"name":"Ann"},"Bob",3],"desc":"Read only","updatedAt":1795428968292,"other":[1]}}
    );
    defer detail.deinit();
    const task = detail.kind.task;
    try testing.expectEqualStrings("13066", task.id.?.slice());
    try testing.expectEqualStrings("Inbox", task.name);
    try testing.expectEqualStrings("doing", task.progress.?);
    try testing.expectEqual(@as(usize, 2), task.assignees.len);
    try testing.expectEqualStrings("Read only", task.description.?);
    try testing.expectEqual(@as(?u64, 1795428968292), task.updated_at_ms);
    try testing.expect(task.last_note == null and task.notes.len == 0 and task.children.len == 0);
    try testing.expectError(error.InvalidResponse, parseDetail(testing.allocator, "{\"data\":{\"id\":1}}"));
}

test "a linked id is a task, a shared file or a project, told apart by its fields" {
    var task = try parseDetail(testing.allocator,
        \\{"data":{"id":9801,"name":"API","type":"task","progress":"doing","state":"closed","createdBy":"Lin",
        \\ "lastNote":{"text":"deployed","at":1795242000000,"by":"Lin"},
        \\ "notes":[{"text":"found it","at":"2026-11-21T03:00:00Z","by":"Lin"},{"at":1},"bad",{"text":"deployed","at":1795242000000}],
        \\ "children":[{"id":9802,"name":"Docs","progress":"todo"},{"id":"9802","name":"Docs again"},{"name":"no id"},{"id":9803,"name":"Tests"}]}}
    );
    defer task.deinit();
    const facts = task.kind.task;
    try testing.expectEqualStrings("closed", facts.state.?);
    try testing.expectEqualStrings("Lin", facts.created_by.?);
    try testing.expectEqualStrings("deployed", facts.last_note.?.text);
    try testing.expectEqual(@as(?u64, 1795242000000), facts.last_note.?.at_ms);
    // Unusable entries are left out; the rest keep MetaTeam's order.
    try testing.expectEqual(@as(usize, 2), facts.notes.len);
    try testing.expectEqualStrings("found it", facts.notes[0].text);
    try testing.expectEqual(@as(usize, 2), facts.children.len);
    try testing.expectEqualStrings("9802", facts.children[0].id.slice());
    try testing.expectEqualStrings("todo", facts.children[0].progress.?);
    try testing.expectEqualStrings("9803", facts.children[1].id.slice());

    var file = try parseDetail(testing.allocator,
        \\{"data":{"id":9830,"name":"metawork-api.md","tag":"API","size":12034,"mime":"text/markdown","desc":"","by":"Lin",
        \\ "updatedAt":1795245000000,"projectId":1131,"path":"space / metawork-api.md","content":"# Title","downloadUrl":"https://h.test/dl?exp=1&sig=2","webUrl":"https://h.test/web"}}
    );
    defer file.deinit();
    const shared = file.kind.file;
    try testing.expectEqualStrings("API", shared.tag.?);
    try testing.expectEqual(@as(?u64, 12034), shared.size);
    try testing.expectEqualStrings("# Title", shared.content.?);
    try testing.expectEqualStrings("https://h.test/dl?exp=1&sig=2", shared.download_url.?);
    try testing.expect(shared.description == null);

    var project = try parseDetail(testing.allocator,
        \\{"data":{"id":740,"name":"metawork","type":"project","desc":"Desktop",
        \\ "files":[{"id":1,"name":"a.md","tag":"Docs","size":10},{"id":"1","name":"dup"},{"name":"no id"},{"id":2,"name":"b.png","mime":"image/png"}],
        \\ "fileTags":{"Docs":1,"Images":"x","":3}}}
    );
    defer project.deinit();
    const space = project.kind.project;
    try testing.expectEqualStrings("Desktop", space.description.?);
    try testing.expectEqual(@as(usize, 2), space.files.len);
    try testing.expectEqualStrings("b.png", space.files[1].name);
    try testing.expectEqual(@as(usize, 1), space.file_tags.len);
    try testing.expectEqual(@as(u64, 1), space.file_tags[0].count);

    var listed = try parseDetail(testing.allocator,
        \\{"data":{"id":740,"name":"metawork","fileTags":[{"tag":"Docs","count":2},{"name":"Docs","count":1},{"tag":"Other"}]}}
    );
    defer listed.deinit();
    try testing.expectEqual(@as(usize, 1), listed.kind.project.file_tags.len);
    try testing.expectEqual(@as(u64, 3), listed.kind.project.file_tags[0].count);
}

test "an instant JavaScript cannot represent drops an optional time and refuses a message time" {
    var unread = try parseUnread(testing.allocator,
        \\{"data":{"unread":1,"byPeer":[{"peer":{"id":"a"},"unread":1,"lastAt":8640000000000001}]}}
    );
    defer unread.deinit(testing.allocator);
    try testing.expect(unread.by_peer[0].last_at_ms == null);
    var result = try streamBody(.{},
        \\{"data":{"messages":[{"id":1,"at":8640000000000000,"direction":"out","from":{"id":"me"},"recipients":[{"id":"a","readAt":99999999999999999}],"text":"x"},
        \\{"id":2,"at":8640000000000001,"direction":"in","from":{"id":"a"},"text":"x"}]}}
    , 4096);
    defer result.stream.deinit();
    defer result.batch.deinit();
    try testing.expect(result.batch.entries[0].message.recipients[0].read);
    try testing.expect(result.batch.entries[0].message.recipients[0].read_at_ms == null);
    try testing.expectEqual(UnusableReason.invalid, result.batch.entries[1].unusable.reason);
    var detail = try parseDetail(testing.allocator, "{\"data\":{\"name\":\"t\",\"progress\":\"doing\",\"updatedAt\":18446744073709551615,\"lastNote\":{\"text\":\"n\",\"at\":9000000000000000}}}");
    defer detail.deinit();
    try testing.expect(detail.kind.task.updated_at_ms == null);
    try testing.expect(detail.kind.task.last_note.?.at_ms == null);
}

test "a declared type decides what a linked id is" {
    for ([_]struct { []const u8, std.meta.Tag(@FieldType(Detail, "kind")) }{
        .{ "{\"data\":{\"name\":\"n\",\"type\":\"task\",\"tag\":\"x\",\"mime\":\"text/plain\",\"progress\":\"doing\"}}", .task },
        .{ "{\"data\":{\"name\":\"n\",\"type\":\"file\"}}", .file },
        .{ "{\"data\":{\"name\":\"n\",\"type\":\"project\",\"progress\":\"doing\"}}", .project },
        .{ "{\"data\":{\"name\":\"n\",\"type\":\"other\",\"mime\":\"text/plain\"}}", .file },
        .{ "{\"data\":{\"name\":\"n\",\"progress\":\"doing\",\"files\":[]}}", .task },
    }) |case| {
        var detail = try parseDetail(testing.allocator, case[0]);
        defer detail.deinit();
        try testing.expectEqual(case[1], std.meta.activeTag(detail.kind));
    }
}

test "only a credential-free web address without the key is handed to the browser" {
    try testing.expect(validDownloadUrl("http://192.0.2.10:8080/agent/v1/files/9/dl?exp=1&sig=ab", "mtk-key"));
    try testing.expect(validDownloadUrl("https://cdn.example.test/f?sig=1", "mtk-key"));
    for ([_][]const u8{
        "",
        "ftp://h.test/f",
        "file:///C:/x",
        "javascript:alert(1)",
        "https://user:pw@h.test/f",
        "https://h.test/f#frag",
        "https://h.test/f?k=mtk-key",
        "https://h.test/f g",
        "/relative/f",
    }) |url| try testing.expect(!validDownloadUrl(url, "mtk-key"));
}

test "ISO instants become Unix milliseconds" {
    try testing.expectEqual(@as(?u64, 0), parseIsoMilliseconds("1970-01-01T00:00:00Z"));
    try testing.expectEqual(@as(?u64, 951782400000), parseIsoMilliseconds("2000-02-29 00:00:00"));
    try testing.expectEqual(@as(?u64, 1795428968292), parseIsoMilliseconds("2026-11-23T10:16:08.292Z"));
    try testing.expectEqual(@as(?u64, 1795428968292), parseIsoMilliseconds("2026-11-23T18:16:08.292+0800"));
    try testing.expect(parseIsoMilliseconds("2026-02-30T00:00:00Z") == null);
    try testing.expect(parseIsoMilliseconds("2026-11-23T08:16:08Q") == null);
}

test "the preview is the first line, cut on a character boundary" {
    try testing.expectEqualStrings("first", preview("  first\nsecond").slice());
    const long = "你" ** 200;
    const cut = preview(long);
    try testing.expectEqual(@as(usize, Limits.preview_codepoints * 3), cut.len);
    try testing.expect(std.unicode.utf8ValidateSlice(cut.slice()));
}

/// A rolling match of one key across the fragments of a string.
const TestScreen = struct {
    key: []const u8,
    tail: [64]u8 = undefined,
    tail_len: usize = 0,
    strings: usize = 0,

    fn screen(self: *TestScreen) Screen {
        return .{ .context = self, .reset_fn = reset, .feed_fn = feed };
    }
    fn reset(context: *anyopaque) void {
        const self: *TestScreen = @ptrCast(@alignCast(context));
        self.tail_len = 0;
        self.strings += 1;
    }
    fn feed(context: *anyopaque, bytes: []const u8) bool {
        const self: *TestScreen = @ptrCast(@alignCast(context));
        if (std.mem.indexOf(u8, bytes, self.key) != null) return true;
        for (1..self.key.len) |split| {
            if (split > self.tail_len or self.key.len - split > bytes.len) continue;
            if (std.mem.endsWith(u8, self.tail[0..self.tail_len], self.key[0..split]) and std.mem.startsWith(u8, bytes, self.key[split..])) return true;
        }
        var joined: [128]u8 = undefined;
        const kept = @min(bytes.len, self.key.len - 1);
        const from_tail = @min(self.tail_len, self.key.len - 1 - kept);
        @memcpy(joined[0..from_tail], self.tail[self.tail_len - from_tail .. self.tail_len]);
        @memcpy(joined[from_tail..][0..kept], bytes[bytes.len - kept ..]);
        @memcpy(self.tail[0 .. from_tail + kept], joined[0 .. from_tail + kept]);
        self.tail_len = from_tail + kept;
        return false;
    }
};

/// Feeds `body` in pieces of `chunk` bytes and takes everything.
fn streamBody(options: MessageStream.Options, body: []const u8, chunk: usize) !struct { stream: MessageStream, batch: Batch } {
    var stream: MessageStream = .init(testing.allocator, options);
    errdefer stream.deinit();
    var index: usize = 0;
    while (index < body.len) : (index += chunk) try stream.feed(body[index..@min(body.len, index + chunk)]);
    try stream.finish();
    const batch = stream.take();
    return .{ .stream = stream, .batch = batch };
}

const stream_page =
    \\{"data":{"messages":[
    \\{"id":"m1","at":1000,"time":"x","direction":"in","from":{"id":"ann","username":"ann_u","name":"Ann"},"text":"hi","taskIds":[9749,"o2-1",9749],"readAt":null},
    \\{"id":7,"at":2000,"direction":"out","from":{"id":"me-id","name":"Me"},"text":"sent","recipients":[{"id":"ann","name":"Ann","readAt":2100},{"id":"bob","name":"Bob","readAt":null}],"fromAgent":"cli@host"},
    \\{"id":"m3","time":"1970-01-01T00:00:03Z","direction":"self","from":{"id":"me-id","name":"Me"},"text":"note","recipients":[{"id":"me-id"},{"id":"bob"}],"readAt":1,"extra":{"deep":[1,{"x":"y"}]}}
    \\],"next":null}}
;

test "the message stream reads each entry alone, however the answer is split" {
    for ([_]usize{ 1, 7, 64, stream_page.len }) |chunk| {
        var result = try streamBody(.{ .me = try .init("me-id") }, stream_page, chunk);
        defer result.stream.deinit();
        defer result.batch.deinit();
        const entries = result.batch.entries;
        try testing.expectEqual(@as(usize, 3), entries.len);
        try testing.expectEqual(@as(usize, 3), result.stream.raw);
        const first = entries[0].message;
        try testing.expectEqualStrings("m1", first.id.slice());
        try testing.expectEqual(@as(u64, 1000), first.sent_at_ms);
        try testing.expectEqual(ReadState.unread, first.read_state);
        try testing.expectEqual(@as(usize, 2), first.task_ids.len);
        try testing.expectEqualStrings("o2-1", first.task_ids[1].slice());
        try testing.expectEqualStrings("ann", first.conversations[0].id.slice());
        try testing.expectEqualStrings("ann_u", first.from.username.?.slice());
        const sent = entries[1].message;
        try testing.expectEqualStrings("7", sent.id.slice());
        try testing.expectEqual(ReadState.unknown, sent.read_state);
        try testing.expect(sent.recipients[0].read and sent.recipients[0].read_at_ms.? == 2100);
        try testing.expect(!sent.recipients[1].read);
        try testing.expectEqualStrings("cli@host", sent.from_agent.?.slice());
        try testing.expectEqual(@as(usize, 2), sent.conversations.len);
        const note = entries[2].message;
        try testing.expectEqual(@as(u64, 3000), note.sent_at_ms);
        try testing.expectEqual(ReadState.read, note.read_state);
        try testing.expectEqualStrings(self_peer_id, note.conversations[0].id.slice());
        try testing.expectEqualStrings("bob", note.conversations[1].id.slice());
    }
}

test "a malformed message or one with the key is kept as unusable; one without an id is only counted" {
    const body =
        \\{"data":{"messages":[
        \\{"id":"a","at":1,"direction":"in","from":{"id":"ann"},"text":"ok"},
        \\{"id":"b","at":2,"direction":"in","from":{"id":"ann"}},
        \\{"id":"c","at":3,"direction":"sideways","from":{"id":"ann"},"text":"new kind"},
        \\{"id":"d","at":4,"direction":"out","from":{"id":"me-id"},"text":"nobody"},
        \\{"at":5,"direction":"in","from":{"id":"ann"},"text":"no id"},
        \\"stray",
        \\{"id":"e","at":6,"direction":"in","from":{"id":"ann"},"text":"carries mtk-SECRET-key here"},
        \\{"id":"f","at":7,"direction":"in","from":{"id":"ann"},"text":"fine","taskIds":{"not":"a list"}}
        \\]}}
    ;
    for ([_]usize{ 3, body.len }) |chunk| {
        var screen: TestScreen = .{ .key = "mtk-SECRET-key" };
        var result = try streamBody(.{ .me = try .init("me-id"), .screen = screen.screen() }, body, chunk);
        defer result.stream.deinit();
        defer result.batch.deinit();
        const entries = result.batch.entries;
        try testing.expectEqual(@as(usize, 8), result.stream.raw);
        try testing.expectEqual(@as(usize, 2), result.stream.unidentified);
        try testing.expectEqual(@as(usize, 6), entries.len);
        try testing.expect(entries[0] == .message);
        for (entries[1..4]) |entry| try testing.expectEqual(UnusableReason.invalid, entry.unusable.reason);
        try testing.expectEqualStrings("e", entries[4].unusable.id.slice());
        try testing.expectEqual(UnusableReason.credential, entries[4].unusable.reason);
        try testing.expectEqual(UnusableReason.invalid, entries[5].unusable.reason);
        // An unreadable direction still places it with its sender; what the
        // user sent to nobody shows nowhere.
        try testing.expectEqualStrings("ann", entries[2].unusable.conversations[0].id.slice());
        try testing.expectEqual(@as(usize, 0), entries[3].unusable.conversations.len);
        try testing.expectEqual(@as(usize, 1), result.stream.credential);
        try testing.expectEqual(@as(usize, 4), result.stream.invalid);
    }
}

test "a value nested past any depth is skipped inside its message, and still screened for the key" {
    const deep = "[" ** 40 ++ "\"mtk-SECRET-key\"" ++ "]" ** 40;
    const body = "{\"data\":{\"messages\":[" ++
        "{\"id\":\"a\",\"at\":1,\"direction\":\"in\",\"from\":{\"id\":\"ann\"},\"text\":\"ok\",\"extra\":{\"x\":" ++ ("[" ** 40) ++ "1" ++ ("]" ** 40) ++ "}}," ++
        "{\"id\":\"b\",\"at\":2,\"direction\":\"in\",\"from\":{\"id\":\"ann\"},\"text\":\"hidden\",\"extra\":" ++ deep ++ "}," ++
        "{\"id\":\"c\",\"at\":3,\"direction\":\"in\",\"from\":{\"id\":\"ann\"},\"text\":\"after\"}" ++
        "]}}";
    for ([_]usize{ 5, body.len }) |chunk| {
        var screen: TestScreen = .{ .key = "mtk-SECRET-key" };
        var result = try streamBody(.{ .me = try .init("me-id"), .screen = screen.screen() }, body, chunk);
        defer result.stream.deinit();
        defer result.batch.deinit();
        const entries = result.batch.entries;
        try testing.expectEqual(@as(usize, 3), entries.len);
        try testing.expectEqualStrings("ok", entries[0].message.text);
        try testing.expectEqual(UnusableReason.credential, entries[1].unusable.reason);
        try testing.expectEqualStrings("after", entries[2].message.text);
    }
}

test "an unusable message without a time takes the previous entry's, else the next one's, else the anchor" {
    const body =
        \\{"data":{"messages":[
        \\{"id":"x","direction":"in","from":{"id":"ann"},"text":"?","at":"soon"},
        \\{"at":50},
        \\{"id":"y","direction":"in","from":{"id":"ann"},"text":"?"},
        \\{"id":"z","at":70,"direction":"in","from":{"id":"ann"},"text":"ok"}
        \\]}}
    ;
    var stream: MessageStream = .init(testing.allocator, .{});
    defer stream.deinit();
    // Until a later entry brings a time, the leading one cannot be taken.
    try stream.feed(body[0..std.mem.indexOf(u8, body, "{\"at\":50}").?]);
    try testing.expectEqual(@as(usize, 0), stream.pending());
    try stream.feed(body[std.mem.indexOf(u8, body, "{\"at\":50}").?..]);
    try stream.finish();
    var batch = stream.take();
    defer batch.deinit();
    try testing.expectEqual(@as(u64, 50), batch.entries[0].unusable.sent_at_ms);
    try testing.expectEqual(@as(u64, 50), batch.entries[1].unusable.sent_at_ms);
    try testing.expectEqual(@as(u64, 70), batch.entries[2].message.sent_at_ms);

    const alone =
        \\{"data":{"messages":[{"id":"x","direction":"in"}]}}
    ;
    for ([_]?u64{ 42, null }) |anchor| {
        var result = try streamBody(.{ .anchor_ms = anchor }, alone, alone.len);
        defer result.stream.deinit();
        defer result.batch.deinit();
        try testing.expectEqual(anchor orelse 0, result.batch.entries[0].unusable.sent_at_ms);
    }
}

test "an unusable message without a direction belongs to its readable sender and recipients other than the user" {
    const body =
        \\{"data":{"messages":[
        \\{"id":"g","at":1,"from":{"id":"ann"},"recipients":[{"id":"me-id"},{"id":"bob"},{"name":"no id"}],"text":"group"},
        \\{"id":"h","at":2,"from":{"id":"me-id"},"recipients":[{"id":"me-id"}],"text":"to myself, unreadable"}
        \\]}}
    ;
    var result = try streamBody(.{ .me = try .init("me-id") }, body, body.len);
    defer result.stream.deinit();
    defer result.batch.deinit();
    const group = result.batch.entries[0].unusable;
    try testing.expectEqual(@as(usize, 2), group.conversations.len);
    try testing.expectEqualStrings("ann", group.conversations[0].id.slice());
    try testing.expectEqualStrings("bob", group.conversations[1].id.slice());
    try testing.expectEqual(@as(usize, 0), result.batch.entries[1].unusable.conversations.len);
}

test "a long text is cut on a character boundary, read to its end and screened whole" {
    const allocator = testing.allocator;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try body.appendSlice(allocator, "{\"data\":{\"messages\":[{\"id\":\"long\",\"at\":1,\"direction\":\"in\",\"from\":{\"id\":\"ann\"},\"text\":\"a");
    // Two-byte characters from an odd offset: the bound falls inside one.
    for (0..Limits.message_text_bytes / 2 + 8) |_| try body.appendSlice(allocator, "é");
    try body.appendSlice(allocator, "\"},{\"id\":\"past\",\"at\":2,\"direction\":\"in\",\"from\":{\"id\":\"ann\"},\"text\":\"");
    // The key straddles the display bound: only its dropped half is past it.
    for (0..Limits.message_text_bytes - 4) |_| try body.append(allocator, 'b');
    try body.appendSlice(allocator, "mtk-SECRET-key\"}]}}");
    var screen: TestScreen = .{ .key = "mtk-SECRET-key" };
    var result = try streamBody(.{ .screen = screen.screen() }, body.items, 4096);
    defer result.stream.deinit();
    defer result.batch.deinit();
    const long = result.batch.entries[0].message;
    try testing.expect(long.truncated);
    try testing.expect(long.text.len <= Limits.message_text_bytes and long.text.len >= Limits.message_text_bytes - 1);
    try testing.expect(std.unicode.utf8ValidateSlice(long.text));
    try testing.expectEqual(UnusableReason.credential, result.batch.entries[1].unusable.reason);
}

test "one message past the wire bound stops the read; a page past its own bounds asks to be halved" {
    const body =
        \\{"data":{"messages":[{"id":"a","at":1,"direction":"in","from":{"id":"ann"},"text":"short"},{"id":"b","at":2,"direction":"in","from":{"id":"ann"},"text":"this one is far longer than the bound"}]}}
    ;
    var stream: MessageStream = .init(testing.allocator, .{ .entry_wire = 90 });
    defer stream.deinit();
    try testing.expectError(error.EntryTooLarge, stream.feed(body));
    // What completed before it stands.
    try testing.expectEqual(@as(usize, 1), stream.pending());

    var page: MessageStream = .init(testing.allocator, .{ .page = .{ .retained = 1024, .wire = 100 } });
    defer page.deinit();
    try testing.expectError(error.PageTooLarge, page.feed(body));
    var kept: MessageStream = .init(testing.allocator, .{ .page = .{ .retained = 8, .wire = 1 << 20 } });
    defer kept.deinit();
    try testing.expectError(error.PageTooLarge, kept.feed(body));
}

test "a send answers with one message; the shape around a list is required" {
    const answer =
        \\{"data":{"message":{"id":"s1","at":5,"direction":"out","from":{"id":"me-id"},"text":"hi","recipients":[{"id":"ann","readAt":null}]}}}
    ;
    var result = try streamBody(.{ .shape = .single }, answer, 5);
    defer result.stream.deinit();
    defer result.batch.deinit();
    try testing.expectEqualStrings("s1", result.batch.entries[0].message.id.slice());
    try testing.expectEqualStrings("ann", result.batch.entries[0].message.conversations[0].id.slice());

    for ([_][]const u8{
        "{\"data\":{}}",
        "{\"data\":{\"messages\":{}}}",
        "{\"data\":{\"messages\":null}}",
        "{\"data\":{\"messages\":[]",
        "not json",
        "[]",
    }) |bad| {
        var stream: MessageStream = .init(testing.allocator, .{});
        defer stream.deinit();
        const outcome = stream.feed(bad) catch |err| err;
        if (outcome) |_| try testing.expectError(error.InvalidResponse, stream.finish()) else |err| try testing.expectEqual(error.InvalidResponse, err);
    }
    // Entries without ids are a page with no progress, not a failure.
    var empty = try streamBody(.{}, "{\"data\":{\"messages\":[{\"at\":1},{}]}}", 4);
    defer empty.stream.deinit();
    defer empty.batch.deinit();
    try testing.expectEqual(@as(usize, 0), empty.batch.entries.len);
    try testing.expectEqual(@as(usize, 2), empty.stream.unidentified);
}

/// Every event a stream framed: its kind and whether its data was kept.
fn framedEvents(bytes: []const u8, out: []struct { EventKind, bool }) !usize {
    var events = try EventStream.init(testing.allocator);
    defer events.deinit(testing.allocator);
    var count: usize = 0;
    for (bytes) |byte| if (events.feed(byte)) |framed| {
        out[count] = .{ framed.kind, framed.data != null };
        count += 1;
    };
    return count;
}

test "the long connection is framed by event type; pings and other types report nothing, and an event too large counts by its type alone" {
    var large: std.ArrayList(u8) = .empty;
    defer large.deinit(testing.allocator);
    try large.appendSlice(testing.allocator, ": ping\n\nevent: hello\r\ndata: {\"me\":{\"id\":\"u-1\"}}\r\n\r\n");
    try large.appendSlice(testing.allocator, "event: somethingelse\ndata: {}\n\nevent: a-type-far-past-sixteen-bytes\ndata: {}\n\n");
    try large.appendSlice(testing.allocator, "event: read\ndata: \"");
    try large.appendNTimes(testing.allocator, 'x', Limits.event_bytes);
    try large.appendSlice(testing.allocator, "\"\n\n: ping\n\nevent: message\ndata: {\"message\":{}}\n\nevent: org\ndata: {\"org\":{\"id\":\"o2\"}}\n\n");
    var out: [8]struct { EventKind, bool } = undefined;
    const count = try framedEvents(large.items, &out);
    try testing.expectEqual(@as(usize, 4), count);
    try testing.expectEqual(EventKind.hello, out[0][0]);
    try testing.expect(out[0][1]);
    // Past its bound: skipped to its end, and the next events decode as usual.
    try testing.expectEqual(EventKind.read, out[1][0]);
    try testing.expect(!out[1][1]);
    try testing.expectEqual(EventKind.message, out[2][0]);
    try testing.expectEqual(EventKind.org, out[3][0]);
    try testing.expect(out[3][1]);
}

test "a hello, a read and the rest are read from their JSON; one that cannot be read counts by its kind" {
    {
        var event = try readEvent(testing.allocator, .{ .kind = .hello, .data =
            \\{"me":{"id":"u-1","username":"me_u","name":"Me"},"unread":{"unread":2,"byPeer":[{"peer":{"id":"ann","name":"Ann"},"unread":2}]},"serverTime":1795771360171}
        });
        defer event.deinit();
        const hello = event.value.hello.?;
        try testing.expectEqualStrings("u-1", hello.me.id.slice());
        try testing.expectEqual(@as(u64, 2), hello.unread.total);
        try testing.expectEqualStrings("ann", hello.unread.by_peer[0].peer.id.slice());
    }
    {
        var event = try readEvent(testing.allocator, .{ .kind = .read, .data =
            \\{"who":"me","peer":{"id":"ann","name":"Ann"},"ids":["m1",7],"at":1795771360171}
        });
        defer event.deinit();
        const read = event.value.read.?;
        try testing.expectEqual(Reader.me, read.who);
        try testing.expectEqualStrings("ann", read.peer.slice());
        try testing.expectEqual(@as(usize, 2), read.ids.len);
        try testing.expectEqualStrings("7", read.ids[1]);
        try testing.expectEqual(@as(?u64, 1795771360171), read.at_ms);
    }
    // Too large, holding the key, or not the shape: the kind alone.
    for ([_]Framed{
        .{ .kind = .hello, .data = null },
        .{ .kind = .hello, .data = "{\"me\":{\"id\":\"u-1\"}}" },
        .{ .kind = .read, .data = null },
        .{ .kind = .read, .data = "{\"who\":\"someone\",\"peer\":{\"id\":\"ann\"},\"ids\":[]}" },
        .{ .kind = .read, .data = "{\"who\":\"peer\",\"peer\":{\"id\":\"ann\"},\"ids\":[1.5]}" },
        .{ .kind = .read, .data = "not json" },
    }) |framed| {
        var event = try readEvent(testing.allocator, framed);
        defer event.deinit();
        switch (event.value) {
            .hello => |hello| try testing.expect(hello == null),
            .read => |read| try testing.expect(read == null),
            else => return error.TestUnexpectedResult,
        }
    }
    // A message and an org say only that something happened.
    var message = try readEvent(testing.allocator, .{ .kind = .message, .data = null });
    defer message.deinit();
    try testing.expect(message.value == .message);
    var org = try readEvent(testing.allocator, .{ .kind = .org, .data = "not json" });
    defer org.deinit();
    try testing.expect(org.value == .org);
}

const fingerprint_a: [64]u8 = @splat('a');
const fingerprint_b: [64]u8 = @splat('b');
const test_service: [32]u8 = @splat(7);

/// A Product inbox driven only through its Application calls.
const Driver = struct {
    runtime: Runtime,
    now: u64 = 1000,

    fn init() Driver {
        var driver: Driver = .{ .runtime = .init(testing.allocator) };
        _ = driver.call(.{ .start = true });
        return driver;
    }
    fn deinit(self: *Driver) void {
        self.runtime.deinit();
    }
    fn call(self: *Driver, value: Call) bool {
        return self.runtime.dispatch(value) catch unreachable;
    }
    fn bind(self: *Driver, fingerprint: [64]u8) u64 {
        _ = self.call(.{ .bind = .{ .now_ms = self.now, .key = .{ .server_id = "s", .fingerprint = fingerprint, .service = test_service } } });
        return self.runtime.binding;
    }
    fn tick(self: *Driver) void {
        _ = self.call(.{ .tick = self.now });
    }
    fn sync(self: *Driver) ?SyncStart {
        var out: ?SyncStart = null;
        _ = self.call(.{ .begin_sync = .{ .now_ms = self.now, .out = &out } });
        return out;
    }
    fn forward(self: *Driver) ?ForwardStart {
        var out: ?ForwardStart = null;
        _ = self.call(.{ .begin_forward = .{ .now_ms = self.now, .out = &out } });
        return out;
    }
    fn completeSync(self: *Driver, start: SyncStart, result: SyncResult) void {
        _ = self.call(.{ .complete_sync = .{ .now_ms = self.now, .wall_ms = 5, .id = start.id, .result = result } });
    }
    fn completeForward(self: *Driver, start: ForwardStart, result: ForwardResult) void {
        _ = self.call(.{ .complete_forward = .{ .now_ms = self.now, .wall_ms = 5, .id = start.id, .result = result } });
    }
    fn me(self: *Driver, id: []const u8) void {
        const start = self.sync().?;
        std.debug.assert(start.work == .me_check);
        self.completeSync(start, .{ .me = .{ .id = Id.init(id) catch unreachable, .username = null, .name = .truncated(id) } });
    }
    fn admit(self: *Driver, peer: []const u8) Admission {
        var out: Admission = .unavailable;
        _ = self.call(.{ .admit_conversation = .{ .binding = self.runtime.binding, .peer = peer, .out = &out } });
        return out;
    }
    fn state(self: *const Driver) State {
        return self.runtime.state();
    }
    fn beginStream(self: *Driver) ?StreamStart {
        var out: ?StreamStart = null;
        _ = self.call(.{ .begin_stream = .{ .now_ms = self.now, .out = &out } });
        return out;
    }
    fn wanted(self: *Driver, start: StreamStart) bool {
        var out = false;
        _ = self.call(.{ .stream_wanted = .{ .id = start.id, .out = &out } });
        return out;
    }
    /// A hello from `member` counting `unread` from Ann; none when it could
    /// not be read.
    fn hello(self: *Driver, start: StreamStart, member: ?[]const u8, unread: u64) void {
        const id = member orelse {
            _ = self.call(.{ .stream_hello = .{ .now_ms = self.now, .wall_ms = 5, .id = start.id, .hello = null } });
            return;
        };
        var fact = unreadFact(unread, "ann", unread);
        defer fact.deinit(testing.allocator);
        const value: Hello = .{ .me = .{ .id = Id.init(id) catch unreachable, .username = null, .name = .truncated(id) }, .unread = fact };
        _ = self.call(.{ .stream_hello = .{ .now_ms = self.now, .wall_ms = 5, .id = start.id, .hello = &value } });
    }
    fn endStream(self: *Driver, start: StreamStart, end: StreamEnd) void {
        _ = self.call(.{ .complete_stream = .{ .now_ms = self.now, .id = start.id, .end = end } });
    }
    fn readFact(self: *Driver, start: StreamStart, who: Reader, ids: []const []const u8) void {
        const fact: ReadFact = .{ .who = who, .peer = Id.init("ann") catch unreachable, .at_ms = 9, .ids = ids };
        _ = self.call(.{ .stream_read = .{ .id = start.id, .read = &fact } });
    }
    fn pending(self: *const Driver, work: Work) bool {
        return self.runtime.items.get(work).pending;
    }
};

fn unreadFact(total: u64, peer: []const u8, count: u64) Unread {
    const entries = testing.allocator.alloc(PeerUnread, 1) catch unreachable;
    entries[0] = .{ .peer = .{ .id = Id.init(peer) catch unreachable, .name = .truncated(peer) }, .unread = count };
    return .{ .total = total, .by_peer = entries };
}

test "a poll checks the identity first, then syncs forward and reads the count; ready once all three answered" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    try testing.expectEqual(State.checking, d.state());
    d.tick();
    // Nothing forward before /me.
    try testing.expect(d.forward() == null);
    d.me("u-1");
    try testing.expect(d.runtime.account_scope != null);
    const pull = d.forward().?;
    try testing.expectEqualStrings("u-1", pull.identity.owner.slice());
    var fact = unreadFact(2, "ann", 2);
    defer fact.deinit(testing.allocator);
    const unread = d.sync().?;
    try testing.expect(unread.work == .unread_refresh);
    d.completeSync(unread, .{ .unread = &fact });
    try testing.expectEqual(State.checking, d.state());
    d.completeForward(pull, .{ .complete = true });
    try testing.expectEqual(State.ready, d.state());
    try testing.expectEqual(@as(u64, 2), d.runtime.view().unreadTotal.?.value);
    // The next round waits for the interval.
    d.tick();
    try testing.expect(d.sync() == null);
    d.now += Limits.poll_interval_ms;
    d.tick();
    try testing.expect(d.sync().?.work == .me_check);
}

test "a failed health item makes the state unreachable, waits its delay and stays pending; any success clears transport delays only" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    d.tick();
    d.me("u-1");
    const pull = d.forward().?;
    const diagnostic: Diagnostic = .{ .phase = .connect, .cause = .connect_failed, .elapsed = .fromMilliseconds(5) };
    d.completeForward(pull, .{ .failure = .{ .transport = .{ .diagnostic = diagnostic, .retry_after_s = 90 } } });
    try testing.expectEqual(State.@"unreachable", d.state());
    try testing.expectEqual(http.Cause.connect_failed, d.runtime.view().diagnostic.?.cause);
    // Retry-After lifts the first delay from 30 s to 90 s.
    d.now += 60_000;
    try testing.expect(d.forward() == null);
    d.now += 30_000;
    try testing.expect(d.forward() != null);
}

test "connectivity clears transport delays but not content ones; a fresh trigger skips a transport delay" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    d.tick();
    d.me("u-1");
    const pull = d.forward().?;
    d.completeForward(pull, .{ .failure = .{ .transport = .{} } });
    // A send's trigger runs at once despite the delay.
    _ = d.call(.{ .sent = d.runtime.binding });
    const again = d.forward().?;
    d.completeForward(again, .{ .failure = .{ .content = null } });
    // A content failure stays: neither a fresh trigger nor a success elsewhere lifts it.
    _ = d.call(.{ .sent = d.runtime.binding });
    try testing.expect(d.forward() == null);
    var fact = unreadFact(0, "ann", 0);
    defer fact.deinit(testing.allocator);
    const unread = d.sync().?;
    d.completeSync(unread, .{ .unread = &fact });
    try testing.expect(d.forward() == null);
    // Only the user's retry does.
    var outcome: CommandOutcome = .rejected;
    _ = d.call(.{ .retry = .{ .now_ms = d.now, .binding = d.runtime.binding, .out = &outcome } });
    try testing.expectEqual(CommandOutcome.accepted, outcome);
    d.me("u-1");
    try testing.expect(d.forward() != null);
}

test "a mirror failure backs the work off without touching the connection; only its delay or the user's retry ends it" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    d.tick();
    d.me("u-1");
    var fact = unreadFact(0, "ann", 0);
    defer fact.deinit(testing.allocator);
    d.completeSync(d.sync().?, .{ .unread = &fact });
    d.completeForward(d.forward().?, .{ .complete = true });
    try testing.expectEqual(State.ready, d.state());
    // A busy or refusing mirror: not again at once, and the state stays.
    _ = d.call(.{ .sent = d.runtime.binding });
    d.completeForward(d.forward().?, .{ .failure = .storage });
    try testing.expectEqual(State.ready, d.state());
    try testing.expect(d.forward() == null);
    // Connectivity says nothing about the mirror: neither a success
    // elsewhere nor a fresh trigger lifts the delay.
    d.runtime.items.getPtr(.unread_refresh).pending = true;
    d.completeSync(d.sync().?, .{ .unread = &fact });
    _ = d.call(.{ .sent = d.runtime.binding });
    try testing.expect(d.forward() == null);
    d.now += Limits.retry_ms[0];
    d.completeForward(d.forward().?, .{ .failure = .storage });
    d.now += Limits.retry_ms[1] - 1;
    try testing.expect(d.forward() == null);
    var outcome: CommandOutcome = .rejected;
    _ = d.call(.{ .retry = .{ .now_ms = d.now, .binding = d.runtime.binding, .out = &outcome } });
    d.me("u-1");
    try testing.expect(d.forward() != null);
}

test "writes paused for space resume at the first write after the pause; one that failed again keeps the pause" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    _ = d.call(.{ .set_storage = .persistent });
    d.tick();
    d.me("u-1");
    _ = d.call(.{ .storage_full = d.now + 60_000 });
    try testing.expect(d.forward() == null);
    d.now += 60_000;
    // Failed for space again: the pause was renewed before the result came.
    _ = d.call(.{ .sent = d.runtime.binding });
    const failed = d.forward().?;
    _ = d.call(.{ .storage_full = d.now + 60_000 });
    d.completeForward(failed, .{ .failure = .storage });
    try testing.expectEqual(Storage.full, d.runtime.view().storage);
    d.now += 60_000;
    d.completeForward(d.forward().?, .{ .complete = true });
    try testing.expectEqual(Storage.persistent, d.runtime.view().storage);
}

test "a refusal stops everything until the user retries" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    d.tick();
    const me = d.sync().?;
    d.completeSync(me, .{ .failed = .refused });
    try testing.expectEqual(State.reauthorize, d.state());
    d.now += Limits.poll_interval_ms;
    d.tick();
    try testing.expect(d.sync() == null);
    var outcome: CommandOutcome = .rejected;
    _ = d.call(.{ .retry = .{ .now_ms = d.now, .binding = d.runtime.binding, .out = &outcome } });
    try testing.expect(d.sync().?.work == .me_check);
}

test "a 404 on the forward cursor checks the identity, then rebuilds; a different member is a new identity" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    d.tick();
    d.me("u-1");
    _ = d.call(.{ .forward_committed = .{ .id = d.forward().?.id, .revision = 3 } });
    const pull = d.runtime.forward_id.?;
    d.completeForward(.{ .id = pull, .identity = d.runtime.jobIdentity().? }, .{ .failure = .not_found });
    try testing.expect(d.forward() == null);
    d.me("u-1");
    // The rebuild goes first: the old head would only be refused again.
    try testing.expect(d.forward() == null);
    var list: ?ListStart = null;
    _ = d.call(.{ .begin_list = &list });
    const rebuild = d.sync().?;
    try testing.expect(rebuild.work == .rebuild);
    d.completeSync(rebuild, .{ .rebuilt = 4 });
    // A list read before the rebuild does not make the old head known again.
    _ = d.call(.{ .complete_list = .{ .id = list.?.id, .result = .{ .list = .{ .rows = &.{}, .total = 0, .head_known = true, .history_complete = false, .revision = 3, .reset_revision = 0, .viewing_revision = null } } } });
    try testing.expect(!d.runtime.head_known);
    try testing.expect(d.forward() != null);

    // Another member: everything of the first goes, the epoch moves on.
    const epoch = d.runtime.identity_epoch;
    const scope = d.runtime.account_scope.?;
    d.runtime.items.getPtr(.me_check).pending = true;
    d.runtime.items.getPtr(.head_pull).running = null;
    d.runtime.forward_id = null;
    d.me("u-2");
    try testing.expect(d.runtime.identity_epoch != epoch);
    try testing.expect(!std.mem.eql(u8, &scope, &d.runtime.account_scope.?));
    try testing.expect(d.runtime.items.get(.head_pull).pending and d.runtime.items.get(.unread_refresh).pending);
}

test "a forward sync that found the user's messages under another sender waits for the identity, then runs at once with them confirmed" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    d.tick();
    d.me("u-1");
    const pull = d.forward().?;
    const suspect = [_]Id{try .init("m-9")};
    d.completeForward(pull, .{ .commit = .{ .mismatch = &suspect } });
    try testing.expect(d.forward() == null);
    try testing.expectEqual(State.checking, d.state());
    d.me("u-1");
    try testing.expect(d.forward() != null);
    var confirmed: []const Id = &.{};
    _ = d.call(.{ .confirmed = &confirmed });
    try testing.expectEqual(@as(usize, 1), confirmed.len);
    try testing.expectEqualStrings("m-9", confirmed[0].slice());
}

test "a forward read broken after progress goes on at once; a page later than head asks for one" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    d.tick();
    d.me("u-1");
    const pull = d.forward().?;
    d.completeForward(pull, .{ .commit = .{ .stored = true, .revision = 2 }, .failure = .{ .transport = .{} } });
    try testing.expect(d.forward() != null);
    try testing.expectEqual(@as(u64, 2), d.runtime.revision_floor);
    d.runtime.items.getPtr(.head_pull).running = null;
    d.runtime.forward_id = null;
    _ = d.call(.{ .observed = .{ .epoch = d.runtime.identity_epoch, .commit = .{ .ahead = true, .revision = 5 } } });
    try testing.expect(d.runtime.items.get(.head_pull).pending);
    // A result of an earlier identity changes nothing.
    _ = d.call(.{ .observed = .{ .epoch = d.runtime.identity_epoch + 1, .commit = .{ .revision = 50 } } });
    try testing.expectEqual(@as(u64, 5), d.runtime.revision_floor);
}

test "a conversation read waits for the first batch; a failed first sync answers it" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    d.tick();
    d.me("u-1");
    try testing.expectEqual(Admission.hold, d.admit(self_peer_id));
    try testing.expectEqual(Admission.unknown_peer, d.admit("nobody"));
    const pull = d.forward().?;
    d.completeForward(pull, .{ .failure = .{ .transport = .{} } });
    try testing.expectEqual(Admission.failed, d.admit(self_peer_id));
    d.now += Limits.retry_ms[0];
    const again = d.forward().?;
    try testing.expect(d.call(.{ .forward_committed = .{ .id = again.id, .revision = 1 } }));
    try testing.expectEqual(Admission.run, d.admit(self_peer_id));
}

test "the member a connection had shows its mirror at once; nothing syncs until /me confirms it" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    var start: ?ListStart = null;
    _ = d.call(.{ .begin_list = &start });
    try testing.expect(start.?.scope == null);
    _ = d.call(.{ .complete_list = .{ .id = start.?.id, .result = .{ .owner = try .init("u-1") } } });
    try testing.expect(d.runtime.account_scope != null);
    try testing.expect(d.runtime.list_dirty);
    try testing.expect(d.forward() == null);
    d.me("u-1");
    try testing.expect(d.forward() != null);
}

test "returning to the foreground syncs only when the last sync is old enough" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    d.tick();
    d.me("u-1");
    d.completeForward(d.forward().?, .{ .complete = true });
    _ = d.call(.{ .set_active = .{ .now_ms = d.now, .active = false } });
    try testing.expect(!d.runtime.view().foreground);
    _ = d.call(.{ .set_active = .{ .now_ms = d.now + 1000, .active = true } });
    try testing.expect(!d.runtime.items.get(.head_pull).pending);
    _ = d.call(.{ .set_active = .{ .now_ms = d.now, .active = false } });
    _ = d.call(.{ .set_active = .{ .now_ms = d.now + Limits.resume_after_ms, .active = true } });
    try testing.expect(d.runtime.items.get(.head_pull).pending);
    // In the background nothing polls.
    _ = d.call(.{ .set_active = .{ .now_ms = d.now, .active = false } });
    d.runtime.items = .initFill(.{});
    d.now += 10 * Limits.poll_interval_ms;
    d.tick();
    try testing.expect(d.sync() == null);
}

test "the list shows local rows, unread senders without one and the open conversation; more comes locally, then from MetaTeam" {
    var d: Driver = .init();
    defer d.deinit();
    const binding = d.bind(fingerprint_a);
    d.tick();
    d.me("u-1");
    var fact = unreadFact(3, "bob", 3);
    defer fact.deinit(testing.allocator);
    d.completeSync(d.sync().?, .{ .unread = &fact });
    var start: ?ListStart = null;
    _ = d.call(.{ .begin_list = &start });
    const rows = [_]ListRow{.{ .peer = .{ .id = try .init("ann"), .name = .truncated("Ann") }, .latest_id = try .init("7"), .latest_at_ms = 70, .direction = .in, .unusable = null, .preview = .truncated("hello"), .revision = 9 }};
    _ = d.call(.{ .complete_list = .{ .id = start.?.id, .result = .{ .list = .{ .rows = &rows, .total = 250, .head_known = true, .history_complete = false, .revision = 9, .reset_revision = 2, .viewing_revision = null } } } });
    _ = d.call(.{ .view_conversation = .{ .binding = binding, .peer = "carol" } });
    const view = d.runtime.view();
    try testing.expectEqual(@as(usize, 3), view.conversations.len);
    try testing.expect(view.hasEarlier);
    var seen_carol = false;
    for (view.conversations) |row| {
        if (std.mem.eql(u8, row.peerId, "bob")) try testing.expectEqual(@as(u64, 3), row.unread.value);
        if (std.mem.eql(u8, row.peerId, "ann")) try testing.expectEqual(@as(u64, 9), row.revision.value);
        if (std.mem.eql(u8, row.peerId, "carol")) {
            seen_carol = true;
            try testing.expectEqual(@as(u64, 2), row.revision.value);
        }
    }
    try testing.expect(seen_carol);
    var outcome: CommandOutcome = .rejected;
    _ = d.call(.{ .load_earlier = .{ .binding = binding, .out = &outcome } });
    try testing.expectEqual(CommandOutcome.accepted, outcome);
    try testing.expectEqual(@as(u32, 2 * Limits.list_page), d.runtime.k);
    try testing.expect(!d.runtime.items.get(.list_backfill).pending);
    _ = d.call(.{ .load_earlier = .{ .binding = binding, .out = &outcome } });
    try testing.expect(d.runtime.items.get(.list_backfill).pending);
    const backfill = d.sync().?;
    try testing.expectEqual(@as(u32, Limits.backfill_page), backfill.work.list_backfill.limit);
    d.completeSync(backfill, .{ .backfill = .{ .raw = 125, .limit = 125, .commit = .{ .stored = true, .revision = 12 } } });
    try testing.expectEqual(@as(u32, 125), d.runtime.backfill_limit);
    try testing.expectEqual(@as(u32, 3 * Limits.list_page), d.runtime.k);
}

fn markReadOutcome(d: *Driver, peer: []const u8, up_to: []const u8) CommandOutcome {
    var outcome: CommandOutcome = .unavailable;
    _ = d.call(.{ .mark_read = .{ .binding = d.runtime.binding, .peer = peer, .up_to = up_to, .out = &outcome } });
    return outcome;
}

test "a mark is accepted only in front, for the current member and a conversation Product can name" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    // No member yet.
    try testing.expectEqual(CommandOutcome.rejected, markReadOutcome(&d, self_peer_id, "m1"));
    d.tick();
    d.me("u-1");
    try testing.expectEqual(CommandOutcome.rejected, markReadOutcome(&d, "nobody", "m1"));
    _ = d.call(.{ .set_active = .{ .now_ms = d.now, .active = false } });
    try testing.expectEqual(CommandOutcome.rejected, markReadOutcome(&d, self_peer_id, "m1"));
    _ = d.call(.{ .set_active = .{ .now_ms = d.now, .active = true } });
    try testing.expectEqual(CommandOutcome.accepted, markReadOutcome(&d, self_peer_id, "m1"));
    // What was seen accumulates; seen again it moves to the end.
    try testing.expectEqual(CommandOutcome.accepted, markReadOutcome(&d, self_peer_id, "m2"));
    try testing.expectEqual(CommandOutcome.accepted, markReadOutcome(&d, self_peer_id, "m1"));
    const entry = d.runtime.reads.items[0];
    try testing.expectEqual(@as(usize, 2), entry.count);
    try testing.expectEqualStrings("m2", entry.candidates[0].slice());
    try testing.expectEqualStrings("m1", entry.candidates[1].slice());
    var other: Driver = .init();
    defer other.deinit();
    _ = other.bind(fingerprint_a);
    try testing.expectEqual(CommandOutcome.rejected, markReadOutcome(&other, self_peer_id, "m1"));
}

test "a mark runs after /me and a rebuild, in front only; marked clears it and reads the count, a newer acceptance keeps it" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    d.tick();
    d.me("u-1");
    var fact = unreadFact(1, self_peer_id, 1);
    defer fact.deinit(testing.allocator);
    d.completeSync(d.sync().?, .{ .unread = &fact });
    try testing.expectEqual(CommandOutcome.accepted, markReadOutcome(&d, self_peer_id, "m1"));
    d.runtime.items.getPtr(.unread_refresh).pending = true;
    const read = d.sync().?;
    try testing.expect(read.work == .read);
    try testing.expectEqual(@as(u64, 1), read.work.read.server_unread);
    try testing.expectEqualStrings("m1", read.work.read.candidates[0].slice());
    // Seen further while the first ran: it stays for one more.
    try testing.expectEqual(CommandOutcome.accepted, markReadOutcome(&d, self_peer_id, "m2"));
    d.completeSync(read, .{ .read = .{ .marked = try .init("m1") } });
    try testing.expectEqual(@as(usize, 1), d.runtime.reads.items.len);
    try testing.expect(d.runtime.items.get(.unread_refresh).pending);
    const again = d.sync().?;
    try testing.expect(again.work == .read);
    try testing.expectEqualStrings("m1", again.work.read.last.?.up_to.slice());
    d.completeSync(again, .{ .read = .{ .marked = try .init("m2") } });
    try testing.expectEqual(@as(usize, 0), d.runtime.reads.items.len);
    // In the background nothing is marked.
    try testing.expectEqual(CommandOutcome.accepted, markReadOutcome(&d, self_peer_id, "m3"));
    _ = d.call(.{ .set_active = .{ .now_ms = d.now, .active = false } });
    d.runtime.items.getPtr(.unread_refresh).pending = false;
    d.runtime.items.getPtr(.head_pull).pending = false;
    try testing.expect(d.sync() == null);
}

test "a mark later than head waits for the forward sync; one MetaTeam cannot find or refuses is dropped" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    d.tick();
    d.me("u-1");
    d.runtime.items.getPtr(.unread_refresh).pending = false;
    try testing.expectEqual(CommandOutcome.accepted, markReadOutcome(&d, self_peer_id, "m9"));
    const read = d.sync().?;
    d.completeSync(read, .{ .read = .waiting });
    try testing.expect(d.runtime.read_waiting);
    try testing.expect(d.sync() == null);
    const pull = d.forward().?;
    _ = d.call(.{ .forward_committed = .{ .id = pull.id, .revision = 4 } });
    try testing.expect(!d.runtime.read_waiting);
    const again = d.sync().?;
    try testing.expect(again.work == .read);
    d.completeSync(again, .{ .failed = .not_found });
    try testing.expectEqual(@as(usize, 0), d.runtime.reads.items.len);
    // Refused as given: dropped too, and the next mark is not held back.
    try testing.expectEqual(CommandOutcome.accepted, markReadOutcome(&d, self_peer_id, "m8"));
    d.completeSync(d.sync().?, .{ .failed = .{ .content = null } });
    try testing.expectEqual(@as(usize, 0), d.runtime.reads.items.len);
    try testing.expectEqual(CommandOutcome.accepted, markReadOutcome(&d, self_peer_id, "m7"));
    const fresh = d.sync().?;
    try testing.expect(fresh.work == .read);
    // A transport failure keeps it, and backs off.
    d.completeSync(fresh, .{ .failed = .{ .transport = .{ .diagnostic = null, .retry_after_s = null } } });
    try testing.expectEqual(@as(usize, 1), d.runtime.reads.items.len);
    try testing.expect(d.sync() == null);
    // A failed mark leaves the connection state alone.
    try testing.expect(d.state() != .@"unreachable");
}

test "unread from the user's own id belongs to Me" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    d.tick();
    d.me("u-1");
    var fact = unreadFact(1, "u-1", 1);
    defer fact.deinit(testing.allocator);
    d.completeSync(d.sync().?, .{ .unread = &fact });
    try testing.expectEqualStrings(self_peer_id, d.runtime.view().conversations[0].peerId);
    var target: ?Id = null;
    _ = d.call(.{ .send_target = .{ .binding = d.runtime.binding, .peer = self_peer_id, .out = &target } });
    try testing.expectEqualStrings(self_peer_id, target.?.slice());
}

test "handoff source account proof survives device rotation and is cleared on a binding or owner change" {
    const service = serviceIdentity("https://EXAMPLE.org:443/team").?;
    try testing.expectEqual(service, serviceIdentity("HTTPS://example.org/team").?);
    try testing.expect(!std.mem.eql(u8, &service, &serviceIdentity("https://example.org/Team").?));
    try testing.expect(!std.mem.eql(u8, &service, &serviceIdentity("http://example.org/team").?));
    var d: Driver = .init();
    defer d.deinit();
    const from = try Id.init("old");
    const to = try Id.init("current");
    _ = d.call(.{ .bind = .{ .now_ms = 0, .key = .{ .server_id = "s", .fingerprint = fingerprint_a, .service = service } } });
    const first = d.runtime.binding;
    try testing.expect(!d.runtime.recordDetail(first, from, to));
    d.tick();
    d.me("one");
    const scope = d.runtime.account_scope.?;
    try testing.expect(d.runtime.recordDetail(first, from, to));
    _ = d.call(.{ .bind = .{ .now_ms = 1, .key = .{ .server_id = "s", .fingerprint = fingerprint_b, .service = service } } });
    try testing.expect(d.runtime.account_scope == null and d.runtime.verified_task == null);
    d.tick();
    d.me("one");
    try testing.expectEqual(scope, d.runtime.account_scope.?);
    try testing.expect(d.runtime.recordDetail(d.runtime.binding, from, to));
    d.runtime.items.getPtr(.me_check).pending = true;
    d.me("two");
    try testing.expect(!std.mem.eql(u8, &scope, &d.runtime.account_scope.?) and d.runtime.verified_task == null);
}

test "handoff source task identity requires a returned id and positive task evidence" {
    const cases = [_]struct { []const u8, bool }{
        .{ "{\"name\":\"T\",\"id\":5,\"type\":\"task\"}", true },
        .{ "{\"name\":\"T\",\"id\":5,\"progress\":\"doing\"}", true },
        .{ "{\"name\":\"T\",\"type\":\"task\"}", false },
        .{ "{\"name\":\"T\",\"id\":5}", false },
        .{ "{\"name\":\"T\",\"id\":5,\"progress\":null}", false },
        .{ "{\"name\":\"T\",\"id\":5,\"type\":\"future\",\"progress\":\"doing\"}", false },
        .{ "{\"name\":\"T\",\"id\":5,\"type\":\"file\",\"progress\":\"doing\"}", false },
        .{ "{\"name\":\"T\",\"id\":5,\"type\":\"project\"}", false },
        .{ "{\"name\":\"T\",\"id\":5,\"files\":[],\"progress\":\"doing\"}", false },
    };
    for (cases) |case| {
        const json = try std.fmt.allocPrint(testing.allocator, "{{\"data\":{s}}}", .{case[0]});
        defer testing.allocator.free(json);
        var detail = try parseDetail(testing.allocator, json);
        defer detail.deinit();
        try testing.expectEqual(case[1], detail.verifiedTaskId() != null);
    }
}

test "the long connection opens while the binding is usable, in front and behind, one at a time; it waits 1, 2, 5, 10, 30 s after each end" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    _ = d.call(.{ .set_active = .{ .now_ms = d.now, .active = false } });
    // In the background too.
    const first = d.beginStream().?;
    // The previous one ends first.
    try testing.expect(d.beginStream() == null);
    try testing.expect(d.wanted(first));
    var start = first;
    for ([_]u64{ 1_000, 2_000, 5_000, 10_000, 30_000, 30_000 }) |delay| {
        d.endStream(start, .{ .ended = null });
        var next: ?u64 = null;
        _ = d.call(.{ .deadline = .{ .now_ms = d.now, .out = &next } });
        try testing.expectEqual(@as(?u64, d.now + delay), next);
        d.now += delay - 1;
        try testing.expect(d.beginStream() == null);
        d.now += 1;
        start = d.beginStream().?;
    }
    // The server's wait is a lower bound, up to 300 s.
    d.endStream(start, .{ .ended = 90 });
    d.now += 89_999;
    try testing.expect(d.beginStream() == null);
    d.now += 1;
    start = d.beginStream().?;
    d.endStream(start, .{ .ended = 3600 });
    d.now += Limits.retry_after_max_ms;
    try testing.expect(d.beginStream() != null);
}

test "only a connection that stayed live a minute starts the delays over, so one pushed out at once keeps waiting longer" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    var start = d.beginStream().?;
    for ([_]u64{ 1_000, 2_000, 5_000 }) |delay| {
        // Live, and pushed out after a moment.
        d.hello(start, "u-1", 0);
        d.now += 50;
        d.endStream(start, .{ .ended = null });
        d.now += delay - 1;
        try testing.expect(d.beginStream() == null);
        d.now += 1;
        start = d.beginStream().?;
    }
    d.hello(start, "u-1", 0);
    d.now += Limits.stream_reset_after_ms;
    d.endStream(start, .{ .ended = null });
    d.now += Limits.stream_retry_ms[0];
    try testing.expect(d.beginStream() != null);
}

test "several org events in a row clear the identity each time and wait longer each time" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    var start = d.beginStream().?;
    for ([_][]const u8{ "u-1", "u-2", "u-3" }, [_]u64{ 1_000, 2_000, 5_000 }) |member, delay| {
        d.hello(start, member, 0);
        try testing.expectEqualStrings(member, d.runtime.owner_id.?.slice());
        const epoch = d.runtime.identity_epoch;
        try testing.expect(d.call(.{ .stream_org = start.id }));
        try testing.expect(d.runtime.identity_epoch != epoch);
        try testing.expect(d.runtime.account_scope == null);
        try testing.expectEqual(State.checking, d.state());
        // Not again at once: a disabled organization would loop.
        d.endStream(start, .{ .ended = null });
        try testing.expect(d.beginStream() == null);
        d.now += delay;
        start = d.beginStream().?;
    }
}

test "a refusal on the long connection stops it and the poll until the user retries; the retry opens it at once" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    const start = d.beginStream().?;
    d.endStream(start, .refused);
    try testing.expectEqual(State.reauthorize, d.state());
    d.now += 60_000;
    try testing.expect(d.beginStream() == null);
    d.tick();
    try testing.expect(d.sync() == null);
    var next: ?u64 = null;
    _ = d.call(.{ .deadline = .{ .now_ms = d.now, .out = &next } });
    try testing.expect(next == null);
    var outcome: CommandOutcome = .rejected;
    _ = d.call(.{ .retry = .{ .now_ms = d.now, .binding = d.runtime.binding, .out = &outcome } });
    try testing.expect(d.beginStream() != null);

    // A refusal of any other request ends a live connection too.
    var e: Driver = .init();
    defer e.deinit();
    _ = e.bind(fingerprint_a);
    const live = e.beginStream().?;
    e.hello(live, "u-1", 0);
    e.runtime.items.getPtr(.unread_refresh).pending = true;
    e.completeSync(e.sync().?, .{ .failed = .refused });
    try testing.expect(!e.wanted(live));
    e.endStream(live, .{ .ended = null });
    try testing.expect(e.beginStream() == null);
}

test "a hello answers /me and /unread: it clears what the poll left failed, every transport delay, and syncs from head at once" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    const start = d.beginStream().?;
    // Connecting is not live: the poll runs, and fails, until 300 s apart.
    d.tick();
    for (0..Limits.retry_ms.len) |_| {
        const me = d.sync().?;
        try testing.expect(me.work == .me_check);
        d.completeSync(me, .{ .failed = .{ .transport = .{} } });
        d.now = d.runtime.items.get(.me_check).retry_at.?;
    }
    try testing.expectEqual(State.@"unreachable", d.state());
    d.completeSync(d.sync().?, .{ .failed = .{ .transport = .{} } });
    try testing.expectEqual(@as(?u64, d.now + Limits.retry_ms[Limits.retry_ms.len - 1]), d.runtime.items.get(.me_check).retry_at);
    d.hello(start, "u-1", 3);
    try testing.expect(!d.pending(.me_check));
    try testing.expectEqual(@as(u64, 3), d.runtime.view().unreadTotal.?.value);
    // The forward sync from head starts now, not in 300 s.
    const pull = d.forward().?;
    try testing.expectEqual(State.checking, d.state());
    d.completeForward(pull, .{ .complete = true });
    try testing.expectEqual(State.ready, d.state());
    try testing.expect(d.pending(.unread_refresh));
    // Live: no poll.
    d.runtime.items = .initFill(.{});
    d.now += 10 * Limits.poll_interval_ms;
    d.tick();
    try testing.expect(d.sync() == null);
    // The connection ends: the poll is back at once.
    d.endStream(start, .{ .ended = null });
    d.tick();
    try testing.expect(d.sync().?.work == .me_check);
}

test "a hello too large to read is still live and asks /me, the count and a forward sync, /me first" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    const start = d.beginStream().?;
    d.hello(start, null, 0);
    try testing.expect(d.pending(.head_pull) and d.pending(.unread_refresh));
    try testing.expect(d.forward() == null);
    d.me("u-1");
    try testing.expect(d.forward() != null);
    // Live: the poll stays off.
    d.now += Limits.poll_interval_ms;
    d.tick();
    try testing.expect(d.sync().?.work == .unread_refresh);
}

test "a count asked before the hello arrived does not replace the hello's; one asked after it does" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    d.tick();
    d.me("u-1");
    const start = d.beginStream().?;
    const before = d.sync().?;
    try testing.expect(before.work == .unread_refresh);
    d.hello(start, "u-1", 5);
    var old = unreadFact(2, "ann", 2);
    defer old.deinit(testing.allocator);
    d.completeSync(before, .{ .unread = &old });
    try testing.expectEqual(@as(u64, 5), d.runtime.view().unreadTotal.?.value);
    const after = d.sync().?;
    try testing.expect(after.work == .unread_refresh);
    d.completeSync(after, .{ .unread = &old });
    try testing.expectEqual(@as(u64, 2), d.runtime.view().unreadTotal.?.value);
}

test "read events wait for the mirror in order; what the user read reads the count again; one unreadable or past the queue syncs instead" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    const start = d.beginStream().?;
    d.hello(start, "u-1", 0);
    d.runtime.items = .initFill(.{});
    d.readFact(start, .me, &.{ "m1", "m2" });
    d.readFact(start, .peer, &.{"s1"});
    const apply = d.sync().?;
    try testing.expectEqual(@as(usize, 2), apply.work.apply_reads.len);
    try testing.expectEqualStrings("m2", apply.work.apply_reads[0].ids[1]);
    try testing.expectEqual(Reader.peer, apply.work.apply_reads[1].who);
    // Another arrives while those are written: it waits for its own turn.
    d.readFact(start, .peer, &.{"s2"});
    d.completeSync(apply, .applied);
    try testing.expect(d.pending(.unread_refresh));
    d.runtime.items.getPtr(.unread_refresh).pending = false;
    const next = d.sync().?;
    try testing.expectEqual(@as(usize, 1), next.work.apply_reads.len);
    d.completeSync(next, .applied);
    // A member's read is a receipt: MetaTeam's count is not theirs.
    try testing.expect(!d.pending(.unread_refresh));
    // Unreadable: the forward sync and the count instead.
    _ = d.call(.{ .stream_read = .{ .id = start.id, .read = null } });
    try testing.expect(d.pending(.head_pull) and d.pending(.unread_refresh));
    d.runtime.items = .initFill(.{});
    for (0..Limits.read_queue) |_| d.readFact(start, .me, &.{"m3"});
    try testing.expect(!d.pending(.head_pull));
    d.readFact(start, .me, &.{"m4"});
    try testing.expect(d.pending(.head_pull) and d.pending(.unread_refresh));
    try testing.expectEqual(@as(usize, Limits.read_queue), d.sync().?.work.apply_reads.len);
}

test "a mirror that could not take the read events reads the count instead" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    const start = d.beginStream().?;
    d.hello(start, "u-1", 0);
    d.runtime.items = .initFill(.{});
    d.readFact(start, .peer, &.{"s1"});
    d.completeSync(d.sync().?, .{ .failed = .storage });
    try testing.expect(d.pending(.unread_refresh));
    try testing.expectEqual(@as(usize, 0), d.runtime.reads_applying.facts.items.len);
}

test "a message event syncs from head at once, past a transport delay" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    const start = d.beginStream().?;
    d.hello(start, "u-1", 0);
    d.completeForward(d.forward().?, .{ .failure = .{ .transport = .{} } });
    try testing.expect(d.forward() == null);
    _ = d.call(.{ .stream_message = start.id });
    try testing.expect(d.forward() != null);
}

test "a replaced connection starts its long connection over; what the old one says changes nothing" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    var old = d.beginStream().?;
    for (0..3) |_| {
        d.endStream(old, .{ .ended = null });
        d.now += 60_000;
        old = d.beginStream().?;
    }
    _ = d.bind(fingerprint_b);
    try testing.expect(!d.wanted(old));
    d.hello(old, "u-1", 4);
    try testing.expect(d.runtime.owner_id == null);
    try testing.expect(!d.call(.{ .stream_org = old.id }));
    d.endStream(old, .{ .ended = null });
    // Its delays start over.
    const fresh = d.beginStream().?;
    d.endStream(fresh, .{ .ended = null });
    d.now += Limits.stream_retry_ms[0];
    try testing.expect(d.beginStream() != null);
}

test "in the background the connection stays and still brings work; returning to the foreground while live syncs once the last sync is old enough" {
    var d: Driver = .init();
    defer d.deinit();
    _ = d.bind(fingerprint_a);
    const start = d.beginStream().?;
    d.hello(start, "u-1", 0);
    d.completeForward(d.forward().?, .{ .complete = true });
    _ = d.call(.{ .set_active = .{ .now_ms = d.now, .active = false } });
    d.runtime.items = .initFill(.{});
    try testing.expect(d.wanted(start));
    _ = d.call(.{ .stream_message = start.id });
    const pull = d.forward().?;
    d.completeForward(pull, .{ .complete = true });
    // Nothing is marked behind.
    var outcome: CommandOutcome = .accepted;
    _ = d.call(.{ .mark_read = .{ .binding = d.runtime.binding, .peer = self_peer_id, .up_to = "m1", .out = &outcome } });
    try testing.expectEqual(CommandOutcome.rejected, outcome);
    _ = d.call(.{ .set_active = .{ .now_ms = d.now + Limits.resume_after_ms, .active = true } });
    try testing.expect(d.pending(.head_pull) and d.pending(.unread_refresh));
}

test "inbox failed attempts keep their duration as a bucket" {
    try std.testing.expectEqual(Elapsed.under_1s, Elapsed.fromMilliseconds(999));
    try std.testing.expectEqual(Elapsed.under_5s, Elapsed.fromMilliseconds(1000));
    try std.testing.expectEqual(Elapsed.under_15s, Elapsed.fromMilliseconds(14_999));
    try std.testing.expectEqual(Elapsed.over_15s, Elapsed.fromMilliseconds(15_000));
}
