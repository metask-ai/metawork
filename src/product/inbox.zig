//! Product-owned MetaTeam inbox facts and policy. The inbox reads MetaTeam
//! messages with the device authorization of the installed MetaTeam MCP
//! connection. Application resolves that authorization and runs the timer,
//! workers and HTTP; this aggregate owns which connection is MetaTeam, the
//! connection state, the unread facts, the conversation summaries and when to
//! ask again. It never holds the device key. Opened conversations are cached per binding.
const std = @import("std");
const http = @import("metawork_http_contract");
const update = @import("metawork_product_update");

pub const database_name = "message.sqlite";
pub const database_schema = @embedFile("message/schema.sql");
pub const binding_owner_schema = @embedFile("message/binding_owner.sql");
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
    /// A send answers with the names it reached.
    pub const send_bytes = 64 * 1024;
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
    pub const poll_interval_ms: u64 = 10_000;
    /// Returning to the foreground asks again only when the last answer is at
    /// least this old, so focus flapping cannot become a request loop.
    pub const resume_after_ms: u64 = 15_000;
    /// Background retry delays after consecutive failures; the last repeats.
    pub const retry_ms = [_]u64{ 30_000, 60_000, 120_000, 300_000 };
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
// Requests.

pub const MessagesQuery = struct {
    peer: []const u8,
    after: ?[]const u8 = null,
    before: ?[]const u8 = null,
    limit: ?u32 = null,
};

/// A message to send: the JSON body and the request identity MetaTeam
/// deduplicates by. Borrowed for the call.
pub const Send = struct {
    body: []const u8,
    request_key: []const u8,
};

pub const Request = union(enum) {
    unread,
    messages: MessagesQuery,
    task: []const u8,
    /// `POST /agent/v1/notify`. Never resent by this client on its own:
    /// only the user's retry sends it again, under the same request key.
    send: Send,
    /// `GET /agent/v1/people`: the organization's current members.
    people,
    /// Authenticated, read-only REST brief. Only data.me is consumed.
    identity,

    pub fn maxBytes(self: Request) usize {
        return switch (self) {
            .unread => Limits.unread_bytes,
            .messages => Limits.messages_bytes,
            .task => Limits.detail_bytes,
            .send => Limits.send_bytes,
            .people, .identity => Limits.people_bytes,
        };
    }
};

/// Who a message goes to. MetaTeam addresses members by username only; a
/// member id is not accepted.
pub const Address = union(enum) {
    self,
    member: Name,
};

/// `{"to":["<username>"]|"me","text":"..."}`.
pub fn writeSendBody(writer: *std.Io.Writer, address: Address, text: []const u8) std.Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = writer };
    try json.beginObject();
    try json.objectField("to");
    switch (address) {
        .self => try json.write(self_peer_id),
        .member => |username| {
            try json.beginArray();
            try json.write(username.slice());
            try json.endArray();
        },
    }
    try json.objectField("text");
    try json.write(text);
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
        .send => try writer.writeAll("/agent/v1/notify"),
        .people => try writer.writeAll("/agent/v1/people"),
        .identity => try writer.writeAll("/agent/v1/brief"),
        .task => |id| {
            try writer.writeAll("/open/v1/tasks/");
            try writeComponent(writer, id);
        },
        .messages => |query| {
            try writer.writeAll("/open/v1/messages?peer=");
            try writeComponent(writer, query.peer);
            inline for (.{ .{ "afterId", "after" }, .{ "beforeId", "before" } }) |param| {
                if (@field(query, param[1])) |value| {
                    try writer.print("&{s}=", .{param[0]});
                    try writeComponent(writer, value);
                }
            }
            if (query.limit) |limit| try writer.print("&limit={d}", .{limit});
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

/// What one task or conversation read answered. It is that request's outcome
/// only: a task the key may not see says nothing about the connection.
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

/// The names a send reached, when MetaTeam reports them; an answer without
/// them is still a sent message.
pub fn parseSent(allocator: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]Name {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const data = parseData(arena.allocator(), bytes, Limits.send_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidResponse => return allocator.alloc(Name, 0),
    };
    const list = if (data == .object) field(data.object, "sent") else null;
    const items: []const std.json.Value = if (list) |value| if (value == .array) value.array.items else &.{} else &.{};
    var names: std.ArrayList(Name) = .empty;
    errdefer names.deinit(allocator);
    for (items) |item| if (item == .string and item.string.len != 0) try names.append(allocator, .truncated(item.string));
    return names.toOwnedSlice(allocator);
}

pub const Member = struct {
    username: Name,
    name: Name,
    online: ?bool,
};

pub const People = struct {
    owner_id: Id,
    items: []Member,

    pub fn deinit(self: *People, allocator: std.mem.Allocator) void {
        allocator.free(self.items);
        self.* = undefined;
    }
};

pub const MemberIdentity = struct { id: Id, username: Name };

pub fn parseIdentity(allocator: std.mem.Allocator, bytes: []const u8) ParseError!MemberIdentity {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const data = try parseData(arena.allocator(), bytes, Limits.people_bytes);
    if (data != .object) return error.InvalidResponse;
    const me = data.object.get("me") orelse return error.InvalidResponse;
    if (me != .object) return error.InvalidResponse;
    return .{
        .id = try idValue(me.object.get("id") orelse return error.InvalidResponse),
        .username = try Name.init(nonEmptyString(field(me.object, "username")) orelse return error.InvalidResponse),
    };
}

/// The members a message can be addressed to. A member without a usable
/// username cannot be: they are left out. A username listed twice is one
/// member.
pub fn parsePeople(allocator: std.mem.Allocator, bytes: []const u8, owner: MemberIdentity) ParseError!People {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const data = try parseData(arena.allocator(), bytes, Limits.people_bytes);
    if (data != .object) return error.InvalidResponse;
    const list = data.object.get("people") orelse return error.InvalidResponse;
    if (list != .array) return error.InvalidResponse;
    var members: std.ArrayList(Member) = .empty;
    errdefer members.deinit(allocator);
    for (list.array.items) |entry| {
        if (entry != .object) continue;
        const username = Name.init(nonEmptyString(field(entry.object, "username")) orelse continue) catch continue;
        if (username.eql(owner.username.slice())) continue;
        const name = nonEmptyString(field(entry.object, "name")) orelse username.slice();
        const online: ?bool = if (field(entry.object, "online")) |value| if (value == .bool) value.bool else null else null;
        for (members.items) |*seen| {
            if (seen.username.eql(username.slice())) break;
        } else try members.append(allocator, .{ .username = username, .name = .truncated(name), .online = online });
    }
    return .{ .owner_id = owner.id, .items = try members.toOwnedSlice(allocator) };
}

/// Resolve a page fetched for this username to its canonical conversation.
/// Without a username on the message, infer only an unambiguous participant.
pub fn conversationOf(messages: []const Message, username: []const u8) ?Peer {
    var index = messages.len;
    while (index > 0) {
        index -= 1;
        const message = &messages[index];
        for (message.conversations) |peer| if (peer.username) |name| {
            if (std.ascii.eqlIgnoreCase(name.slice(), username)) return peer;
        };
        switch (message.direction) {
            .self => if (message.conversations.len == 1 and message.from.username == null) return message.conversations[0],
            // Only a recipient MetaTeam named no username for can be the
            // one picked; a different username is someone else.
            .out => if (message.conversations.len == 1 and message.conversations[0].username == null) return message.conversations[0],
            .in => if (message.from.username == null) return message.from,
        }
    }
    return null;
}

/// A task id becomes one path segment. Every byte is percent-encoded except
/// the unreserved ones, so only the dot segments could still move the path.
pub fn validTaskId(id: []const u8) bool {
    return id.len != 0 and !std.mem.eql(u8, id, ".") and !std.mem.eql(u8, id, "..");
}

/// What an answered unread or list request means for the connection. Device
/// authorization is refused with 401; an unconfirmed device cannot yet be
/// told apart, so 403 shares the state.
pub fn statusFailure(status: u16) ?Failure {
    return switch (status) {
        200...299 => null,
        401, 403 => .reauthorize,
        else => .{ .@"unreachable" = null },
    };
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
    /// A received message the user had not read before this answer.
    is_new: bool = false,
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

pub const Messages = struct {
    arena: std.heap.ArenaAllocator,
    items: []const Message,

    pub fn deinit(self: *Messages) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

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
    const data = try parseData(arena.allocator(), bytes, Limits.unread_bytes);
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

pub fn parseMessages(allocator: std.mem.Allocator, bytes: []const u8) ParseError!Messages {
    var result: Messages = .{ .arena = .init(allocator), .items = &.{} };
    errdefer result.arena.deinit();
    const arena = result.arena.allocator();
    const data = try parseData(arena, bytes, Limits.messages_bytes);
    if (data != .object) return error.InvalidResponse;
    const list = data.object.get("messages") orelse return error.InvalidResponse;
    if (list != .array) return error.InvalidResponse;
    const items = try arena.alloc(Message, list.array.items.len);
    var count: usize = 0;
    for (list.array.items) |item| {
        const message = &items[count];
        if (item != .object) return error.InvalidResponse;
        const object = item.object;
        const direction = nonEmptyString(field(object, "direction")) orelse return error.InvalidResponse;
        const text = object.get("text") orelse return error.InvalidResponse;
        if (text != .string) return error.InvalidResponse;
        const recipients: []const std.json.Value = if (field(object, "recipients")) |value| switch (value) {
            .array => |array| array.items,
            else => return error.InvalidResponse,
        } else &.{};
        const tasks: []const std.json.Value = if (field(object, "taskIds")) |value| switch (value) {
            .array => |array| array.items,
            else => return error.InvalidResponse,
        } else &.{};
        // Repeated recipients, task ids or messages are kept once: each is a
        // key on the Renderer side.
        const recipient_list = try arena.alloc(Recipient, recipients.len);
        var peers: usize = 0;
        for (recipients) |entry| {
            const peer = try peerValue(entry);
            // `readAt` null is unread; any other value says it was read.
            const read_at = entry.object.get("readAt");
            const read = read_at != null and read_at.? != .null;
            const at = if (read) timeValue(read_at.?) catch null else null;
            for (recipient_list[0..peers]) |*seen| {
                if (seen.peer.id.eql(peer.id.slice())) {
                    // The same member twice: read if either says so.
                    if (read and !seen.read) seen.* = .{ .peer = seen.peer, .read = true, .read_at_ms = at };
                    break;
                }
            } else {
                recipient_list[peers] = .{ .peer = peer, .read = read, .read_at_ms = at };
                peers += 1;
            }
        }
        const task_list = try arena.alloc(Id, tasks.len);
        var task_count: usize = 0;
        for (tasks) |entry| {
            const id = try idValue(entry);
            for (task_list[0..task_count]) |*seen| {
                if (seen.eql(id.slice())) break;
            } else {
                task_list[task_count] = id;
                task_count += 1;
            }
        }
        const from = try peerValue(object.get("from") orelse return error.InvalidResponse);
        const kind = std.meta.stringToEnum(Direction, direction) orelse return error.InvalidResponse;
        message.* = .{
            .id = try idValue(object.get("id") orelse return error.InvalidResponse),
            .sent_at_ms = try timeValue(object.get("time") orelse return error.InvalidResponse),
            .direction = kind,
            .from = from,
            .recipients = recipient_list[0..peers],
            .text = text.string,
            .task_ids = task_list[0..task_count],
            // Only a literal `true` is new; anything else was seen before.
            .is_new = if (field(object, "new")) |value| value == .bool and value.bool else false,
            // Present means an agent sent it; its value only names which.
            .from_agent = if (field(object, "fromAgent")) |value| switch (value) {
                .string => |agent| Name.truncated(if (agent.len == 0) "agent" else agent),
                else => Name.truncated("agent"),
            } else null,
            .conversations = try conversationPeers(arena, kind, from, recipient_list[0..peers]),
        };
        // An outgoing message without recipients belongs to no conversation.
        if (message.direction == .out and peers == 0) return error.InvalidResponse;
        for (items[0..count]) |*seen| {
            if (seen.id.eql(message.id.slice())) break;
        } else count += 1;
    }
    result.items = items[0..count];
    return result;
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

pub const State = enum { unavailable, checking, ready, reauthorize, @"unreachable" };

/// How long the failed attempt took: the update check's buckets.
pub const Elapsed = update.Elapsed;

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

pub const Failure = union(enum) {
    /// The device key was refused: reconnect MetaTeam or confirm the device.
    reauthorize,
    /// Network, server error, an unusable response or an unreadable credential.
    @"unreachable": ?Diagnostic,
};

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

pub const ListPreparation = struct {
    id: u64,
    binding: u64,
    /// Continue the local list after this (time, peer) pair.
    anchor: ?ListCursor,
};

pub const ListCursor = struct { time: u64, peer: Id };
pub const ListPage = struct { summaries: []const Summary, has_earlier: bool };
pub const ListCompletion = union(enum) { page: ListPage, failed: Failure };
pub const PollCompletion = union(enum) { unread: *const Unread, failed: Failure };
pub const CommandOutcome = enum { accepted, rejected, unavailable };
pub const ConversationPageKind = enum { latest, refresh, before, after };

/// A Renderer read of one conversation page. Borrowed for the call.
pub const ConversationRequest = struct {
    binding: u64,
    request_id: u64,
    peer: []const u8,
    by_username: bool = false,
    kind: ConversationPageKind,
    anchor: ?[]const u8,
};

/// A Renderer read of one linked task. Borrowed for the call.
pub const TaskRequest = struct {
    binding: u64,
    request_id: u64,
    task: []const u8,
};

pub const Latest = struct {
    id: Id,
    direction: Direction,
    preview: Preview,
    sent_at_ms: u64,
};

pub const Summary = struct {
    peer: Peer,
    latest: Latest,
};

pub fn openedSummary(peer_id: []const u8, message: *const Message, known_username: ?Name) ?Summary {
    for (message.peers()) |peer| {
        if (!peer.id.eql(peer_id)) continue;
        var member = peer;
        if (member.username == null) member.username = known_username;
        return .{ .peer = member, .latest = .{ .id = message.id, .direction = message.direction, .preview = preview(message.text), .sent_at_ms = message.sent_at_ms } };
    }
    return null;
}

pub const LatestView = struct {
    id: []const u8,
    direction: Direction,
    preview: []const u8,
    sentAtMs: U64,
};

pub const ConversationView = struct {
    peerId: []const u8,
    username: ?[]const u8,
    name: []const u8,
    unread: U64,
    latest: ?LatestView,
    /// When their latest unread message arrived, from the unread facts.
    lastAtMs: ?U64,
};

/// Borrowed, key-free and URL-free projection; serialize from the main thread.
pub const View = struct {
    accountScope: ?[]const u8 = null,
    binding: U64,
    state: State,
    unreadTotal: ?U64,
    syncedAtMs: ?U64,
    conversations: []const ConversationView,
    conversationsLoaded: bool,
    loadingConversations: bool,
    hasEarlier: bool,
    diagnostic: ?Diagnostic,
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    available: bool = false,
    /// The current binding, or none. Bumped on every change so a result or a
    /// Renderer request made against an earlier connection is recognised.
    binding: u64 = 0,
    server_id: Id = .{},
    fingerprint: [64]u8 = @splat(0),
    bound: bool = false,
    state: State = .unavailable,
    active: bool = false,
    unread_total: ?u64 = null,
    owner_id: ?Id = null,
    service: ?[32]u8 = null,
    account_scope: ?[64]u8 = null,
    verified_task: ?VerifiedTask = null,
    by_peer: std.ArrayList(PeerUnread) = .empty,
    summaries: std.ArrayList(Summary) = .empty,
    rows: std.ArrayList(ConversationView) = .empty,
    list_loaded: bool = false,
    has_earlier: bool = false,
    list_cursor: ?ListCursor = null,
    synced_at_ms: ?u64 = null,
    diagnostic: ?Diagnostic = null,
    next_poll_ms: ?u64 = null,
    last_result_ms: ?u64 = null,
    failures: u8 = 0,
    sequence: u64 = 0,
    poll_id: ?u64 = null,
    poll_after_read: bool = false,
    list_id: ?u64 = null,
    list_requested: bool = false,
    /// Keep an opened peer addressable even when their unread count clears.
    viewing: ?Id = null,

    pub fn init(allocator: std.mem.Allocator) Runtime {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Runtime) void {
        self.by_peer.deinit(self.allocator);
        self.summaries.deinit(self.allocator);
        self.rows.deinit(self.allocator);
        self.* = undefined;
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

    fn clearData(self: *Runtime) void {
        self.unread_total = null;
        self.owner_id = null;
        self.service = null;
        self.account_scope = null;
        self.verified_task = null;
        self.by_peer.clearRetainingCapacity();
        self.summaries.clearRetainingCapacity();
        self.list_loaded = false;
        self.has_earlier = false;
        self.list_cursor = null;
        self.synced_at_ms = null;
        self.diagnostic = null;
        self.next_poll_ms = null;
        self.last_result_ms = null;
        self.failures = 0;
        self.poll_id = null;
        self.poll_after_read = false;
        self.list_id = null;
        self.list_requested = false;
        self.viewing = null;
    }

    /// Installs the connection Application identified, or clears it. The same
    /// key keeps everything; a different one starts over. Returns whether the
    /// projection changed.
    pub fn bind(self: *Runtime, now_ms: u64, key: ?BindingKey) std.mem.Allocator.Error!bool {
        if (!self.available) return false;
        if (key) |value| {
            if (self.bound and self.server_id.eql(value.server_id) and
                std.mem.eql(u8, &self.fingerprint, &value.fingerprint)) return false;
            const server_id = Id.init(value.server_id) catch return self.unbindChanged();
            self.clearData();
            self.bound = true;
            self.server_id = server_id;
            self.fingerprint = value.fingerprint;
            self.service = value.service;
            self.binding +%= 1;
            self.state = .checking;
            self.next_poll_ms = now_ms;
            try self.rebuild();
            return true;
        }
        return self.unbindChanged();
    }

    fn unbindChanged(self: *Runtime) bool {
        if (!self.bound and self.state == .unavailable) return false;
        self.unbind();
        return true;
    }

    fn unbind(self: *Runtime) void {
        const was = self.bound or self.state != .unavailable;
        self.clearData();
        self.bound = false;
        self.state = .unavailable;
        self.rows.clearRetainingCapacity();
        if (was) self.binding +%= 1;
    }

    /// A binding attempt that could not read the connection's credential.
    pub fn bindingFailed(self: *Runtime, now_ms: u64) bool {
        if (!self.available) return false;
        self.clearData();
        self.rows.clearRetainingCapacity();
        if (self.bound) self.binding +%= 1;
        self.bound = false;
        self.state = .@"unreachable";
        _ = now_ms;
        return true;
    }

    pub fn currentBinding(self: *const Runtime) ?u64 {
        return if (self.available and self.bound) self.binding else null;
    }

    pub fn setActive(self: *Runtime, now_ms: u64, active: bool) void {
        if (active and !self.active and self.bound) {
            const stale = if (self.last_result_ms) |at| now_ms -| at >= Limits.resume_after_ms else true;
            if (stale) self.next_poll_ms = if (self.next_poll_ms) |at| @min(at, now_ms) else now_ms;
        }
        self.active = active;
    }

    /// When the background poll is due, if it may run at all: bound, in the
    /// foreground, not refused and not already running.
    pub fn nextPoll(self: *const Runtime) ?u64 {
        if (!self.available or !self.bound or !self.active or self.state == .reauthorize or self.poll_id != null) return null;
        if (self.poll_after_read and self.state == .ready) return 0;
        return self.next_poll_ms;
    }

    /// A remote messages response consumed unread items. Coalesce reads until
    /// a poll starts after them; an older in-flight poll cannot cover them.
    pub fn messagesMarkedRead(self: *Runtime, binding: u64) void {
        if (self.accepts(binding)) self.poll_after_read = true;
    }

    pub fn beginPoll(self: *Runtime) ?u64 {
        if (!self.available or !self.bound or self.poll_id != null) return null;
        const id = self.nextId() orelse return null;
        self.poll_id = id;
        self.poll_after_read = false;
        return id;
    }

    /// The next background poll is scheduled from the result: success takes
    /// the ordinary interval, a failure the next retry delay. A refusal stops
    /// background polling until the binding changes or the user asks.
    pub fn completePoll(self: *Runtime, now_ms: u64, wall_ms: u64, id: u64, completion: PollCompletion) std.mem.Allocator.Error!bool {
        if (!self.available or self.poll_id != id) return false;
        self.poll_id = null;
        self.last_result_ms = now_ms;
        switch (completion) {
            .unread => |unread| {
                try self.by_peer.resize(self.allocator, unread.by_peer.len);
                @memcpy(self.by_peer.items, unread.by_peer);
                _ = self.normalizeSelfUnread();
                self.unread_total = unread.total;
                self.state = .ready;
                self.diagnostic = null;
                self.failures = 0;
                self.synced_at_ms = wall_ms;
                self.next_poll_ms = now_ms +| Limits.poll_interval_ms;
            },
            .failed => |failure| self.fail(now_ms, failure),
        }
        try self.rebuild();
        return true;
    }

    fn fail(self: *Runtime, now_ms: u64, failure: Failure) void {
        switch (failure) {
            .reauthorize => {
                self.state = .reauthorize;
                self.verified_task = null;
                self.account_scope = null;
                self.owner_id = null;
                self.diagnostic = null;
                self.next_poll_ms = null;
                self.list_requested = false;
            },
            .@"unreachable" => |diagnostic| {
                self.state = .@"unreachable";
                self.diagnostic = diagnostic;
                self.failures +|= 1;
                const index = @min(self.failures, Limits.retry_ms.len) - 1;
                self.next_poll_ms = now_ms +| Limits.retry_ms[index];
            },
        }
    }

    /// The Renderer refreshes while the inbox page is open. An automatic
    /// refresh keeps every background rule: nothing in the background, nothing
    /// while refused, nothing before a failure's retry delay; it loads the
    /// first local page once. Only the user's own retry passes those rules,
    /// and the caller then also reads the unread facts at once.
    pub fn requestRefresh(self: *Runtime, now_ms: u64, binding: u64, explicit: bool) CommandOutcome {
        if (!self.available) return .unavailable;
        if (!self.bound or binding != self.binding) return .rejected;
        if (!explicit) {
            if (!self.active or self.state == .reauthorize) return .rejected;
            if (self.state == .@"unreachable") if (self.next_poll_ms) |at| if (now_ms < at) return .rejected;
        }
        if (!self.list_loaded and self.list_id == null) self.list_requested = true;
        return .accepted;
    }

    pub fn requestEarlier(self: *Runtime, binding: u64) CommandOutcome {
        if (!self.available) return .unavailable;
        if (!self.bound or binding != self.binding) return .rejected;
        if (self.list_loaded and !self.has_earlier) return .rejected;
        self.list_requested = true;
        return .accepted;
    }

    pub fn listPending(self: *const Runtime) bool {
        return self.bound and self.list_id == null and self.state != .reauthorize and self.list_requested and (!self.list_loaded or self.has_earlier);
    }

    /// Page only through summaries of locally opened conversations.
    pub fn beginList(self: *Runtime) ?ListPreparation {
        if (!self.available or !self.listPending()) return null;
        const id = self.nextId() orelse return null;
        self.list_requested = false;
        self.list_id = id;
        return .{ .id = id, .binding = self.binding, .anchor = self.list_cursor };
    }

    pub fn completeList(self: *Runtime, now_ms: u64, id: u64, completion: ListCompletion) std.mem.Allocator.Error!bool {
        if (!self.available or self.list_id != id) return false;
        self.list_id = null;
        switch (completion) {
            .failed => |failure| self.fail(now_ms, failure),
            .page => |page| {
                for (page.summaries) |summary| try self.keepSummary(summary, false);
                self.list_loaded = true;
                self.has_earlier = page.has_earlier;
                if (page.summaries.len != 0) {
                    const last = page.summaries[page.summaries.len - 1];
                    self.list_cursor = .{ .time = last.latest.sent_at_ms, .peer = last.peer.id };
                }
            },
        }
        try self.rebuild();
        return true;
    }

    fn keepSummary(self: *Runtime, received: Summary, from_read: bool) !void {
        var summary = received;
        if (summary.peer.username == null) {
            if (self.unreadOf(summary.peer.id.slice())) |entry| summary.peer.username = entry.peer.username;
        }
        if (self.summaryIndex(summary.peer.id.slice())) |idx| {
            const old = &self.summaries.items[idx];
            if (summary.latest.sent_at_ms < old.latest.sent_at_ms or (!from_read and summary.latest.sent_at_ms == old.latest.sent_at_ms)) return;
            const username = summary.peer.username orelse old.peer.username;
            old.* = summary;
            old.peer.username = username;
        } else try self.summaries.append(self.allocator, summary);
    }

    fn summaryIndex(self: *const Runtime, peer: []const u8) ?usize {
        for (self.summaries.items, 0..) |*summary, index|
            if (summary.peer.id.eql(peer)) return index;
        return null;
    }

    fn unreadOf(self: *const Runtime, peer: []const u8) ?*const PeerUnread {
        for (self.by_peer.items) |*entry|
            if (entry.peer.id.eql(peer)) return entry;
        return null;
    }

    /// Whether a Renderer request about this conversation may run now.
    pub fn knowsPeer(self: *const Runtime, binding: u64, peer: []const u8) bool {
        if (!self.available or !self.bound or binding != self.binding) return false;
        if (self.summaryIndex(peer) != null) return true;
        if (self.viewing) |*viewing| if (viewing.eql(peer)) return true;
        for (self.by_peer.items) |*entry| if (entry.peer.id.eql(peer)) return true;
        return false;
    }

    pub fn accepts(self: *const Runtime, binding: u64) bool {
        return self.available and self.bound and binding == self.binding;
    }

    /// Unread facts can arrive before the directory identifies this device.
    pub fn setOwner(self: *Runtime, binding: u64, id: Id) !bool {
        if (!self.accepts(binding) or self.state == .reauthorize) return false;
        const changed = self.owner_id == null or !self.owner_id.?.eql(id.slice());
        if (changed) {
            self.verified_task = null;
            self.owner_id = id;
            if (self.service) |service| {
                var digest = std.crypto.hash.sha2.Sha256.init(.{});
                digest.update(&service);
                digest.update(id.slice());
                self.account_scope = std.fmt.bytesToHex(digest.finalResult(), .lower);
            }
        }
        if (!self.normalizeSelfUnread()) return changed;
        try self.rebuild();
        return true;
    }

    pub fn recordDetail(self: *Runtime, binding: u64, requested: Id, canonical: ?Id) bool {
        if (!self.accepts(binding)) return false;
        self.verified_task = if (self.account_scope != null and self.state != .reauthorize and canonical != null)
            .{ .requested = requested, .canonical = canonical.? }
        else
            null;
        return self.verified_task != null;
    }

    fn normalizeSelfUnread(self: *Runtime) bool {
        const owner = self.owner_id orelse return false;
        if (owner.eql(self_peer_id)) return false;
        for (self.by_peer.items, 0..) |*entry, i| {
            if (!entry.peer.id.eql(owner.slice())) continue;
            for (self.by_peer.items) |*other| {
                if (!other.peer.id.eql(self_peer_id)) continue;
                other.unread +|= entry.unread;
                if (entry.last_at_ms) |at| other.last_at_ms = @max(other.last_at_ms orelse 0, at);
                _ = self.by_peer.swapRemove(i);
                return true;
            }
            entry.peer = selfPeer(entry.peer);
            return true;
        }
        return false;
    }

    /// Where a reply in this conversation goes: `me`, or the member's exact
    /// username as MetaTeam reported it. Null when the list does not know
    /// the conversation or MetaTeam gave no username.
    pub fn peerAddress(self: *const Runtime, binding: u64, peer: []const u8) ?Address {
        if (!self.accepts(binding)) return null;
        if (std.mem.eql(u8, peer, self_peer_id)) return .self;
        if (self.summaryIndex(peer)) |index| if (self.summaries.items[index].peer.username) |username| return .{ .member = username };
        if (self.unreadOf(peer)) |entry| if (entry.peer.username) |username| return .{ .member = username };
        return null;
    }

    /// A conversation page the user read keeps the list's summary current
    /// and marks whose page is open. A failed read changes nothing here: its
    /// outcome belongs to that request alone.
    pub fn completeConversation(self: *Runtime, binding: u64, peer: []const u8, kind: ConversationPageKind, messages: []const Message, known_username: ?Name) std.mem.Allocator.Error!bool {
        if (!self.accepts(binding)) return false;
        self.viewing = Id.init(peer) catch null;
        if (kind != .before and messages.len != 0) {
            if (openedSummary(peer, &messages[messages.len - 1], known_username)) |summary| try self.keepSummary(summary, true);
        }
        try self.rebuild();
        return true;
    }

    /// The most recent activity may come from an unread notification or
    /// from a locally saved message.
    fn rebuild(self: *Runtime) std.mem.Allocator.Error!void {
        self.rows.clearRetainingCapacity();
        if (!self.bound) return;
        for (self.by_peer.items) |*entry| {
            if (entry.unread == 0 or self.summaryIndex(entry.peer.id.slice()) != null) continue;
            try self.rows.append(self.allocator, .{
                .peerId = entry.peer.id.slice(),
                .name = entry.peer.name.slice(),
                .username = if (entry.peer.username) |*name| name.slice() else null,
                .unread = .{ .value = entry.unread },
                .latest = null,
                .lastAtMs = if (entry.last_at_ms) |at| .{ .value = at } else null,
            });
        }
        for (self.summaries.items) |*summary| {
            const unread = self.unreadOf(summary.peer.id.slice());
            try self.rows.append(self.allocator, .{
                .peerId = summary.peer.id.slice(),
                .name = summary.peer.name.slice(),
                .username = if (summary.peer.username) |*name| name.slice() else if (unread) |entry| if (entry.peer.username) |*name| name.slice() else null else null,
                .unread = .{ .value = if (unread) |entry| entry.unread else 0 },
                .latest = .{ .id = summary.latest.id.slice(), .direction = summary.latest.direction, .preview = summary.latest.preview.slice(), .sentAtMs = .{ .value = summary.latest.sent_at_ms } },
                .lastAtMs = if (unread) |entry| if (entry.last_at_ms) |at| U64{ .value = at } else null else null,
            });
        }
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

    pub fn view(self: *const Runtime) View {
        const counted = self.bound and (self.state == .ready or self.state == .@"unreachable");
        return .{
            .binding = .{ .value = self.binding },
            .state = self.state,
            .accountScope = if (self.account_scope) |*scope| scope else null,
            .unreadTotal = if (counted) if (self.unread_total) |total| U64{ .value = total } else null else null,
            .syncedAtMs = if (self.synced_at_ms) |at| U64{ .value = at } else null,
            .conversations = self.rows.items,
            .conversationsLoaded = self.list_loaded,
            .loadingConversations = self.list_id != null,
            .hasEarlier = self.has_earlier,
            .diagnostic = if (self.state == .@"unreachable") self.diagnostic else null,
        };
    }
};

// ---------------------------------------------------------------------------
// Renderer command results.

pub const RecipientView = struct {
    peerId: []const u8,
    name: []const u8,
    read: bool,
    readAtMs: ?U64,
};

pub const MessageView = struct {
    id: []const u8,
    direction: Direction,
    fromPeerId: []const u8,
    fromName: []const u8,
    /// The agent that sent it ("client@host"), when an agent did.
    fromAgent: ?[]const u8,
    /// Received and not read before this answer.
    isNew: bool,
    recipients: []const RecipientView,
    text: []const u8,
    /// The text was cut to fit one Bridge result; only for a single message
    /// larger than the whole result budget.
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
    messages: []const MessageView,
    /// More messages exist before the first one returned.
    hasEarlier: bool,
    /// For `after`: every newer message was returned. When false the
    /// Renderer reloads the latest page instead of guessing the gap.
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

/// Where a message goes: a conversation the list knows, or a member picked
/// by username for a new one.
pub const SendTarget = union(enum) {
    /// A member's id or `me`.
    peer: []const u8,
    username: []const u8,
};

/// A Renderer request to send one message. Borrowed for the call.
pub const SendRequest = struct {
    binding: u64,
    request_id: u64,
    to: SendTarget,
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

pub const ConversationRef = struct {
    peerId: []const u8,
    name: []const u8,
};

pub const SendResult = struct {
    binding: U64,
    requestId: U64,
    state: SendState,
    /// The names MetaTeam reports it reached.
    sent: []const []const u8,
    /// For a message to a member picked by username: the conversation it
    /// landed in, now in the list, when it could be told.
    conversation: ?ConversationRef,
};

pub const MemberView = struct {
    username: []const u8,
    name: []const u8,
    online: ?bool,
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

/// Application receives only these lifecycle capabilities, never the Control
/// owner or a mutable aggregate pointer. All callbacks run on its thread.
pub const Management = struct {
    context: *anyopaque,
    start_fn: *const fn (*anyopaque, bool) void,
    bind_fn: *const fn (*anyopaque, u64, ?BindingKey) void,
    binding_failed_fn: *const fn (*anyopaque, u64) void,
    current_binding_fn: *const fn (*anyopaque) ?u64,
    set_active_fn: *const fn (*anyopaque, u64, bool) void,
    next_poll_fn: *const fn (*anyopaque) ?u64,
    begin_poll_fn: *const fn (*anyopaque) ?u64,
    messages_marked_read_fn: *const fn (*anyopaque, u64) void,
    complete_poll_fn: *const fn (*anyopaque, u64, u64, u64, PollCompletion) void,
    request_refresh_fn: *const fn (*anyopaque, u64, u64, bool) CommandOutcome,
    request_earlier_fn: *const fn (*anyopaque, u64) CommandOutcome,
    begin_list_fn: *const fn (*anyopaque) ?ListPreparation,
    complete_list_fn: *const fn (*anyopaque, u64, u64, ListCompletion) void,
    knows_peer_fn: *const fn (*anyopaque, u64, []const u8) bool,
    record_detail_fn: *const fn (*anyopaque, u64, Id, ?Id) bool,
    set_owner_fn: *const fn (*anyopaque, u64, Id) void,
    accepts_fn: *const fn (*anyopaque, u64) bool,
    peer_address_fn: *const fn (*anyopaque, u64, []const u8) ?Address,
    complete_conversation_fn: *const fn (*anyopaque, u64, []const u8, ConversationPageKind, []const Message, ?Name) void,
    stop_fn: *const fn (*anyopaque) void,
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
    writer = .fixed(&buffer);
    try writeUrl(&writer, "http://h.test", .{ .messages = .{ .peer = "a b&c", .before = "9", .limit = 50 } });
    try testing.expectEqualStrings("http://h.test/open/v1/messages?peer=a%20b%26c&beforeId=9&limit=50", writer.buffered());
    writer = .fixed(&buffer);
    try writeUrl(&writer, "http://h.test", .{ .messages = .{ .peer = "me", .after = "10", .limit = 50 } });
    try testing.expectEqualStrings("http://h.test/open/v1/messages?peer=me&afterId=10&limit=50", writer.buffered());
    writer = .fixed(&buffer);
    try writeUrl(&writer, "http://h.test", .{ .task = "13066" });
    try testing.expectEqualStrings("http://h.test/open/v1/tasks/13066", writer.buffered());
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

    var messages = try parseMessages(testing.allocator,
        \\{"data":{"messages":[
        \\ {"id":12,"time":1795428968292,"direction":"in","from":{"id":"u-1","name":"Ann"},"recipients":[{"id":"me","read":true}],"text":"hi","taskIds":[13066,"t-2"]},
        \\ {"id":"m-13","time":"2026-11-23T10:00:00.5+08:00","direction":"out","from":{"id":"me"},"recipients":[{"id":"u-1"},{"id":"u-2","name":"Cy"}],"text":"group","unknown":{}}
        \\]}}
    );
    defer messages.deinit();
    try testing.expectEqual(@as(usize, 2), messages.items.len);
    try testing.expectEqualStrings("12", messages.items[0].id.slice());
    try testing.expectEqual(@as(u64, 1795428968292), messages.items[0].sent_at_ms);
    try testing.expectEqualStrings("13066", messages.items[0].task_ids[0].slice());
    try testing.expectEqualStrings("t-2", messages.items[0].task_ids[1].slice());
    try testing.expectEqual(@as(usize, 1), messages.items[0].peers().len);
    try testing.expectEqual(@as(usize, 2), messages.items[1].peers().len);
    try testing.expectEqual(@as(u64, 1795399200500), messages.items[1].sent_at_ms);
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
    const bad_messages = [_][]const u8{
        "{\"data\":{}}",
        "{\"data\":{\"messages\":[{\"id\":1,\"time\":1,\"direction\":\"sideways\",\"from\":{\"id\":1},\"text\":\"\"}]}}",
        "{\"data\":{\"messages\":[{\"id\":1,\"time\":\"yesterday\",\"direction\":\"in\",\"from\":{\"id\":1},\"text\":\"\"}]}}",
        "{\"data\":{\"messages\":[{\"id\":1,\"time\":1,\"direction\":\"in\",\"from\":{\"id\":1}}]}}",
        "{\"data\":{\"messages\":[{\"id\":1,\"time\":1,\"direction\":\"out\",\"from\":{\"id\":1},\"text\":\"x\"}]}}",
        "{\"data\":{\"messages\":[{\"id\":\"a b\",\"time\":1,\"direction\":\"in\",\"from\":{\"id\":1},\"text\":\"\"}]}}",
    };
    for (bad_messages) |body| try testing.expectError(error.InvalidResponse, parseMessages(testing.allocator, body));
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

test "a message goes to a username or to me, and its answer is typed" {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeSendBody(&writer, .{ .member = try .init("ann") }, "hi \"there\"\n");
    try testing.expectEqualStrings("{\"to\":[\"ann\"],\"text\":\"hi \\\"there\\\"\\n\"}", writer.buffered());
    writer = .fixed(&buffer);
    try writeSendBody(&writer, .self, "note");
    try testing.expectEqualStrings("{\"to\":\"me\",\"text\":\"note\"}", writer.buffered());

    try testing.expect(validRequestKey("0b6f7c2e-7d1a-4c55-9f0e-2a4b6c8d0e1f"));
    for ([_][]const u8{ "", "short", "has space-1234", "a\r\nX-Evil:-1", "x" ** 65 }) |key| try testing.expect(!validRequestKey(key));
    try testing.expect(sendableText(" ok "));
    try testing.expect(!sendableText(" \r\n\t"));

    try testing.expectEqual(SendState.sent, sendState(200));
    try testing.expectEqual(SendState.forbidden, sendState(401));
    try testing.expectEqual(SendState.forbidden, sendState(403));
    try testing.expectEqual(SendState.not_found, sendState(404));
    try testing.expectEqual(SendState.rejected, sendState(400));
    try testing.expectEqual(SendState.rejected, sendState(422));
    try testing.expectEqual(SendState.failed, sendState(500));
    try testing.expectEqual(SendState.failed, sendState(null));

    const names = try parseSent(testing.allocator, "{\"data\":{\"sent\":[\"Ann\",\"\",3,\"Bob\"]}}");
    defer testing.allocator.free(names);
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("Bob", names[1].slice());
    const none = try parseSent(testing.allocator, "not json");
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);

    // A reply's address comes from what the list knows about the member.
    var runtime: Runtime = .init(testing.allocator);
    defer runtime.deinit();
    runtime.start(true);
    _ = try runtime.bind(0, .{ .server_id = "s1", .fingerprint = fingerprint_a });
    var unread = try parseUnread(testing.allocator,
        \\{"data":{"unread":2,"byPeer":[{"peer":{"id":"u-1","username":"ann","name":"Ann"},"unread":1},{"peer":{"id":"u-2","name":"Bob"},"unread":1}]}}
    );
    defer unread.deinit(testing.allocator);
    _ = try runtime.completePoll(0, 1, runtime.beginPoll().?, .{ .unread = &unread });
    const binding = runtime.binding;
    try testing.expectEqualStrings("ann", runtime.peerAddress(binding, "u-1").?.member.slice());
    try testing.expect(runtime.peerAddress(binding, "u-2") == null);
    try testing.expect(runtime.peerAddress(binding, self_peer_id).? == .self);
    try testing.expect(runtime.peerAddress(binding, "nobody") == null);
    try testing.expect(runtime.peerAddress(binding + 1, "u-1") == null);
}

test "members are addressable by username, once each; a sent message's conversation is told from MetaTeam's newest message" {
    const owner = try parseIdentity(testing.allocator, "{\"data\":{\"me\":{\"id\":42,\"name\":\"Ann\",\"username\":\"my_account\"}}}");
    try testing.expectEqualStrings("42", owner.id.slice());
    try testing.expectError(error.InvalidResponse, parseIdentity(testing.allocator, "{\"data\":{\"me\":{\"name\":\"Ann\"}}}"));
    var people = try parsePeople(testing.allocator,
        \\{"data":{"people":[{"name":"Ann","username":"my_account"},{"name":"Ann","username":"ann","role":"dev","online":true,"projects":["a"]},
        \\ {"username":"bob"},{"name":"Ann twice","username":"ann"},{"name":"No username"},"bad",{"name":"Cy","username":"cy","online":"yes"}]}}
    , owner);
    defer people.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), people.items.len);
    try testing.expectEqualStrings("Ann", people.items[0].name.slice());
    try testing.expectEqual(@as(?bool, true), people.items[0].online);
    try testing.expectEqualStrings("bob", people.items[1].name.slice());
    try testing.expect(people.items[2].online == null);
    try testing.expectEqualStrings("ann", people.items[0].username.slice());
    try testing.expectError(error.InvalidResponse, parsePeople(testing.allocator, "{\"data\":{\"count\":0}}", owner));

    var messages = try parseMessages(testing.allocator,
        \\{"data":{"messages":[
        \\ {"id":1,"time":1,"direction":"out","from":{"id":"me"},"recipients":[{"id":"u-b","username":"Bob","name":"Bob"}],"text":"hi"},
        \\ {"id":2,"time":2,"direction":"self","from":{"id":"u-me","username":"zj"},"text":"note"}
        \\]}}
    );
    defer messages.deinit();
    try testing.expectEqualStrings("u-b", conversationOf(messages.items[0..1], "bob").?.id.slice());
    try testing.expectEqualStrings(self_peer_id, conversationOf(messages.items, "zj").?.id.slice());
    try testing.expect(conversationOf(messages.items[1..], "somebody_else") == null);
    try testing.expect(conversationOf(&.{}, "bob") == null);

    // A sole recipient is the picked member only when MetaTeam named no
    // username for them; a different username is someone else.
    var others = try parseMessages(testing.allocator,
        \\{"data":{"messages":[
        \\ {"id":3,"time":3,"direction":"out","from":{"id":"me"},"recipients":[{"id":"u-c","username":"cy"}],"text":"hi"},
        \\ {"id":4,"time":4,"direction":"out","from":{"id":"me"},"recipients":[{"id":"u-d","name":"Dee"}],"text":"hi"}
        \\]}}
    );
    defer others.deinit();
    try testing.expect(conversationOf(others.items[0..1], "bob") == null);
    try testing.expectEqualStrings("u-d", conversationOf(others.items[1..2], "bob").?.id.slice());
}

test "a newer message without a username keeps the one known for replies" {
    var runtime: Runtime = .init(testing.allocator);
    defer runtime.deinit();
    runtime.start(true);
    _ = try runtime.bind(0, .{ .server_id = "s1", .fingerprint = fingerprint_a });
    const binding = runtime.binding;
    var first = try parseMessages(testing.allocator,
        \\{"data":{"messages":[{"id":1,"time":1,"direction":"in","from":{"id":"u-a","username":"ann","name":"Ann"},"text":"hi"}]}}
    );
    defer first.deinit();
    _ = try runtime.completeConversation(binding, "u-a", .latest, first.items, null);
    var second = try parseMessages(testing.allocator,
        \\{"data":{"messages":[{"id":2,"time":2,"direction":"in","from":{"id":"u-a","name":"Ann"},"text":"again"}]}}
    );
    defer second.deinit();
    _ = try runtime.completeConversation(binding, "u-a", .after, second.items, null);
    try testing.expectEqualStrings("again", runtime.view().conversations[0].latest.?.preview);
    try testing.expectEqualStrings("ann", runtime.peerAddress(binding, "u-a").?.member.slice());
    _ = try runtime.completeConversation(binding, "u-a", .after, second.items, null);
    try testing.expectEqualStrings("ann", runtime.peerAddress(binding, "u-a").?.member.slice());
}

test "an instant JavaScript cannot represent drops an optional time and refuses a message time" {
    var unread = try parseUnread(testing.allocator,
        \\{"data":{"unread":1,"byPeer":[{"peer":{"id":"a"},"unread":1,"lastAt":8640000000000001}]}}
    );
    defer unread.deinit(testing.allocator);
    try testing.expect(unread.by_peer[0].last_at_ms == null);
    var messages = try parseMessages(testing.allocator,
        \\{"data":{"messages":[{"id":1,"time":8640000000000000,"direction":"out","from":{"id":"me"},"recipients":[{"id":"a","readAt":99999999999999999}],"text":"x"}]}}
    );
    defer messages.deinit();
    try testing.expect(messages.items[0].recipients[0].read);
    try testing.expect(messages.items[0].recipients[0].read_at_ms == null);
    try testing.expectError(error.InvalidResponse, parseMessages(testing.allocator,
        \\{"data":{"messages":[{"id":1,"time":8640000000000001,"direction":"in","from":{"id":"a"},"text":"x"}]}}
    ));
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

fn testPeers(comptime id: []const u8) []const Peer {
    return &struct {
        const value = [1]Peer{.{ .id = Id.init(id) catch unreachable, .name = .truncated(id) }};
    }.value;
}

fn testRecipients(comptime id: []const u8) []const Recipient {
    return &struct {
        const value = [1]Recipient{.{ .peer = testPeers(id)[0], .read = false, .read_at_ms = null }};
    }.value;
}

fn testMessage(id: []const u8, at: u64, direction: Direction, comptime peer: []const u8, text: []const u8) Message {
    const person = testPeers(peer);
    const user: Peer = .{ .id = Id.init("u-self") catch unreachable, .name = .truncated("Me") };
    return .{
        .id = Id.init(id) catch unreachable,
        .sent_at_ms = at,
        .direction = direction,
        .from = if (direction == .in) person[0] else user,
        .recipients = if (direction == .in) &.{} else testRecipients(peer),
        .text = text,
        .task_ids = &.{},
        .conversations = person,
    };
}

const fingerprint_a: [64]u8 = @splat('a');
const fingerprint_b: [64]u8 = @splat('b');

test "binding, polling and backoff follow the results" {
    var runtime: Runtime = .init(testing.allocator);
    defer runtime.deinit();
    runtime.start(true);
    try testing.expect(runtime.nextPoll() == null);
    try testing.expect(try runtime.bind(1000, .{ .server_id = "s1", .fingerprint = fingerprint_a }));
    const first = runtime.binding;
    try testing.expectEqual(State.checking, runtime.state);
    try testing.expectEqual(@as(?u64, 1000), runtime.nextPoll());
    try testing.expect(!try runtime.bind(2000, .{ .server_id = "s1", .fingerprint = fingerprint_a }));

    var id = runtime.beginPoll().?;
    try testing.expect(runtime.nextPoll() == null);
    var by_peer = [_]PeerUnread{.{ .peer = .{ .id = try .init("u1"), .name = .truncated("Ann") }, .unread = 2 }};
    const unread: Unread = .{ .total = 2, .by_peer = &by_peer };
    try testing.expect(try runtime.completePoll(1000, 5, id, .{ .unread = &unread }));
    try testing.expectEqual(State.ready, runtime.state);
    try testing.expectEqual(@as(?u64, 11_000), runtime.nextPoll());
    try testing.expectEqual(@as(u64, 2), runtime.view().unreadTotal.?.value);
    try testing.expectEqual(@as(usize, 1), runtime.view().conversations.len);

    for (Limits.retry_ms ++ [_]u64{300_000}) |delay| {
        id = runtime.beginPoll().?;
        try testing.expect(try runtime.completePoll(100_000, 6, id, .{ .failed = .{ .@"unreachable" = .{ .phase = .connect, .cause = .connect_failed, .elapsed = .under_1s } } }));
        try testing.expectEqual(@as(?u64, 100_000 + delay), runtime.nextPoll());
    }
    // The last good count stays visible while the service is away.
    try testing.expectEqual(State.@"unreachable", runtime.view().state);
    try testing.expectEqual(@as(u64, 2), runtime.view().unreadTotal.?.value);
    try testing.expect(runtime.view().diagnostic != null);

    id = runtime.beginPoll().?;
    try testing.expect(try runtime.completePoll(200_000, 7, id, .{ .failed = .reauthorize }));
    try testing.expect(runtime.nextPoll() == null);
    try testing.expect(runtime.view().unreadTotal == null);
    try testing.expectEqual(CommandOutcome.accepted, runtime.requestRefresh(200_000, first, true));
    try testing.expectEqual(CommandOutcome.rejected, runtime.requestRefresh(200_000, first + 1, true));

    runtime.setActive(300_000, false);
    try testing.expect(runtime.nextPoll() == null);

    // A replaced connection starts over under a new binding.
    try testing.expect(try runtime.bind(400_000, .{ .server_id = "s1", .fingerprint = fingerprint_b }));
    try testing.expect(runtime.binding != first);
    try testing.expectEqual(State.checking, runtime.state);
    try testing.expect(runtime.view().unreadTotal == null);
    try testing.expectEqual(@as(usize, 0), runtime.view().conversations.len);
    try testing.expect(runtime.nextPoll() == null); // still in the background
    runtime.setActive(400_100, true);
    try testing.expectEqual(@as(?u64, 400_000), runtime.nextPoll());

    try testing.expect(try runtime.bind(500_000, null));
    try testing.expectEqual(State.unavailable, runtime.state);
    try testing.expect(!try runtime.bind(500_000, null));
}

test "returning to the foreground keeps the next unread poll deadline" {
    var runtime: Runtime = .init(testing.allocator);
    defer runtime.deinit();
    runtime.start(true);
    _ = try runtime.bind(0, .{ .server_id = "s1", .fingerprint = fingerprint_a });
    const id = runtime.beginPoll().?;
    const unread: Unread = .{ .total = 0, .by_peer = &.{} };
    _ = try runtime.completePoll(1000, 1, id, .{ .unread = &unread });
    runtime.setActive(2000, false);
    runtime.setActive(10_998, true);
    try testing.expectEqual(@as(?u64, 11_000), runtime.nextPoll());
    runtime.setActive(10_999, false);
    runtime.setActive(16_000, true);
    try testing.expectEqual(@as(?u64, 11_000), runtime.nextPoll());
}

test "unread senders and cached conversations share one list without reading messages" {
    var runtime: Runtime = .init(testing.allocator);
    defer runtime.deinit();
    runtime.start(true);
    _ = try runtime.bind(0, .{ .server_id = "s1", .fingerprint = fingerprint_a });
    var peers = [_]PeerUnread{.{ .peer = .{ .id = try .init("bob"), .name = .truncated("Bob") }, .unread = 1 }};
    const unread: Unread = .{ .total = 1, .by_peer = &peers };
    _ = try runtime.completePoll(0, 0, runtime.beginPoll().?, .{ .unread = &unread });
    _ = runtime.requestRefresh(0, runtime.binding, false);
    const first = runtime.beginList().?;
    const ann = Summary{ .peer = .{ .id = try .init("ann"), .name = .truncated("Ann") }, .latest = .{ .id = try .init("4"), .direction = .in, .preview = .truncated("hello"), .sent_at_ms = 2 } };
    _ = try runtime.completeList(0, first.id, .{ .page = .{ .summaries = &.{ann}, .has_earlier = true } });
    try testing.expectEqual(@as(usize, 2), runtime.view().conversations.len);
    _ = runtime.requestRefresh(0, runtime.binding, false);
    try testing.expect(runtime.beginList() == null);
    _ = runtime.requestEarlier(runtime.binding);
    const earlier = runtime.beginList().?;
    try testing.expect(earlier.anchor.?.peer.eql("ann"));
    _ = try runtime.completeList(0, earlier.id, .{ .page = .{ .summaries = &.{}, .has_earlier = false } });
    try testing.expectEqual(CommandOutcome.rejected, runtime.requestEarlier(runtime.binding));
}

test "an automatic refresh keeps the background rules; only an explicit retry passes them" {
    var runtime: Runtime = .init(testing.allocator);
    defer runtime.deinit();
    runtime.start(false);
    _ = try runtime.bind(0, .{ .server_id = "s1", .fingerprint = fingerprint_a });
    const binding = runtime.binding;
    // In the background nothing is asked automatically.
    try testing.expectEqual(CommandOutcome.rejected, runtime.requestRefresh(0, binding, false));
    try testing.expect(!runtime.listPending());
    runtime.setActive(0, true);
    try testing.expectEqual(CommandOutcome.accepted, runtime.requestRefresh(0, binding, false));
    runtime.list_requested = false;
    // Inside a failure's retry delay, and while refused, it waits.
    var id = runtime.beginPoll().?;
    _ = try runtime.completePoll(1000, 1, id, .{ .failed = .{ .@"unreachable" = null } });
    try testing.expectEqual(CommandOutcome.rejected, runtime.requestRefresh(1000 + Limits.retry_ms[0] - 1, binding, false));
    try testing.expectEqual(CommandOutcome.accepted, runtime.requestRefresh(1000 + Limits.retry_ms[0], binding, false));
    runtime.list_requested = false;
    id = runtime.beginPoll().?;
    _ = try runtime.completePoll(2000, 2, id, .{ .failed = .reauthorize });
    try testing.expectEqual(CommandOutcome.rejected, runtime.requestRefresh(10_000_000, binding, false));
    try testing.expectEqual(CommandOutcome.accepted, runtime.requestRefresh(2000, binding, true));
    try testing.expectEqual(CommandOutcome.rejected, runtime.requestRefresh(2000, binding + 1, true));
}

test "reads during an unread poll schedule one follow-up within the foreground and retry rules" {
    var runtime: Runtime = .init(testing.allocator);
    defer runtime.deinit();
    runtime.start(true);
    _ = try runtime.bind(0, .{ .server_id = "s1", .fingerprint = fingerprint_a });
    const binding = runtime.binding;
    const unread: Unread = .{ .total = 0, .by_peer = &.{} };

    const old_poll = runtime.beginPoll().?;
    runtime.messagesMarkedRead(binding);
    runtime.messagesMarkedRead(binding);
    try testing.expect(runtime.nextPoll() == null);
    _ = try runtime.completePoll(100, 1, old_poll, .{ .unread = &unread });
    runtime.setActive(100, false);
    try testing.expect(runtime.nextPoll() == null);
    runtime.setActive(101, true);
    try testing.expect(runtime.nextPoll().? <= 101);
    _ = try runtime.completePoll(102, 2, runtime.beginPoll().?, .{ .unread = &unread });
    runtime.messagesMarkedRead(binding + 1);
    try testing.expectEqual(@as(?u64, 102 + Limits.poll_interval_ms), runtime.nextPoll());

    const failed_poll = runtime.beginPoll().?;
    runtime.messagesMarkedRead(binding);
    _ = try runtime.completePoll(103, 3, failed_poll, .{ .failed = .{ .@"unreachable" = null } });
    try testing.expectEqual(@as(?u64, 103 + Limits.retry_ms[0]), runtime.nextPoll());
    _ = try runtime.completePoll(104, 4, runtime.beginPoll().?, .{ .failed = .reauthorize });
    runtime.messagesMarkedRead(binding);
    try testing.expect(runtime.nextPoll() == null);
}

test "one task or conversation read never changes the connection state" {
    var runtime: Runtime = .init(testing.allocator);
    defer runtime.deinit();
    runtime.start(true);
    _ = try runtime.bind(0, .{ .server_id = "s1", .fingerprint = fingerprint_a });
    const binding = runtime.binding;
    const unread: Unread = .{ .total = 0, .by_peer = &.{} };
    _ = try runtime.completePoll(0, 1, runtime.beginPoll().?, .{ .unread = &unread });
    try testing.expect(!runtime.knowsPeer(binding, "ann"));
    const page = [_]Message{testMessage("5", 50, .in, "ann", "newest")};
    try testing.expect(try runtime.completeConversation(binding, "ann", .latest, &page, null));
    try testing.expect(runtime.knowsPeer(binding, "ann"));
    try testing.expect(!runtime.knowsPeer(binding + 1, "ann"));
    try testing.expect(!try runtime.completeConversation(binding + 1, "ann", .latest, &page, null));
    // A refused or missing task is that request's outcome alone.
    try testing.expectEqual(RequestFailure.forbidden, requestFailure(403));
    try testing.expectEqual(RequestFailure.forbidden, requestFailure(401));
    try testing.expectEqual(RequestFailure.not_found, requestFailure(404));
    try testing.expectEqual(RequestFailure.failed, requestFailure(500));
    try testing.expectEqual(RequestFailure.failed, requestFailure(null));
    try testing.expectEqual(State.ready, runtime.state);
    try testing.expect(runtime.nextPoll() != null);
    try testing.expect(!validTaskId(".."));
    try testing.expect(!validTaskId("."));
    try testing.expect(validTaskId("13066"));
}

test "unread messages from the bound account belong to Me, including when identity arrives after a poll" {
    var runtime = Runtime.init(testing.allocator);
    defer runtime.deinit();
    runtime.start(true);
    _ = try runtime.bind(0, .{ .server_id = "s1", .fingerprint = fingerprint_a });
    const first_binding = runtime.binding;
    const owner = try Id.init("owner-id");
    var unread = try parseUnread(testing.allocator,
        \\{"data":{"unread":4,"byPeer":[{"peer":{"id":"owner-id","name":"Ann"},"unread":1,"lastAt":20},{"peer":{"id":"me","name":"Ann"},"unread":2,"lastAt":10},{"peer":{"id":"other","name":"Ann"},"unread":1}]}}
    );
    defer unread.deinit(testing.allocator);
    _ = try runtime.completePoll(0, 1, runtime.beginPoll().?, .{ .unread = &unread });
    try testing.expect(try runtime.setOwner(first_binding, owner));
    try testing.expectEqual(@as(usize, 2), runtime.view().conversations.len);
    try testing.expectEqual(@as(u64, 3), runtime.unreadOf("me").?.unread);
    try testing.expectEqual(@as(?u64, 20), runtime.unreadOf("me").?.last_at_ms);
    try testing.expectEqual(@as(u64, 1), runtime.unreadOf("other").?.unread);
    try testing.expect(runtime.unreadOf("owner-id") == null);

    _ = try runtime.completePoll(Limits.poll_interval_ms, 2, runtime.beginPoll().?, .{ .unread = &unread });
    try testing.expectEqual(@as(u64, 3), runtime.unreadOf("me").?.unread);
    _ = try runtime.bind(50_000, .{ .server_id = "s2", .fingerprint = fingerprint_b });
    try testing.expect(!try runtime.setOwner(first_binding, owner));
    _ = try runtime.completePoll(50_000, 3, runtime.beginPoll().?, .{ .unread = &unread });
    try testing.expect(runtime.unreadOf("owner-id") != null);
}

test "a member listed twice is one row" {
    var unread = try parseUnread(testing.allocator,
        \\{"data":{"unread":3,"byPeer":[{"peer":{"id":7,"name":"Ann"},"unread":1},{"peer":{"id":"7","name":"Ann"},"unread":2}]}}
    );
    defer unread.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), unread.by_peer.len);
    try testing.expectEqual(@as(u64, 3), unread.by_peer[0].unread);
    var messages = try parseMessages(testing.allocator,
        \\{"data":{"messages":[
        \\ {"id":1,"time":1,"direction":"out","from":{"id":"me"},"recipients":[{"id":"a"},{"id":"a"}],"text":"x","taskIds":[5,"5"]},
        \\ {"id":"1","time":1,"direction":"in","from":{"id":"a"},"text":"again"}
        \\]}}
    );
    defer messages.deinit();
    try testing.expectEqual(@as(usize, 1), messages.items.len);
    try testing.expectEqual(@as(usize, 1), messages.items[0].recipients.len);
    try testing.expectEqual(@as(usize, 1), messages.items[0].task_ids.len);
}

test "new marks, sending agents, read receipts and unread times are read when present" {
    var messages = try parseMessages(testing.allocator,
        \\{"data":{"messages":[
        \\ {"id":1,"time":"2026-11-21T03:06:40.000Z","at":1795240000000,"direction":"out","from":{"id":"me-1","username":"wenlin","name":"Lin"},"text":"group","taskIds":[],
        \\  "recipients":[{"id":"a","username":"ann","name":"Ann","readAt":1795240100000},{"id":"b","name":"Bob","readAt":null},{"id":"c","name":"Cy","readAt":"yesterday"},{"id":"a","readAt":null}]},
        \\ {"id":2,"time":2,"direction":"in","from":{"id":"a","username":"ann","name":"Ann"},"text":"by agent","new":true,"readAt":5,"fromAgent":"claude-code@box"},
        \\ {"id":3,"time":3,"direction":"in","from":{"id":"a","name":"Ann"},"text":"seen","new":"yes","fromAgent":null}
        \\]}}
    );
    defer messages.deinit();
    const group = messages.items[0];
    try testing.expectEqual(@as(usize, 3), group.recipients.len);
    try testing.expect(group.recipients[0].read);
    try testing.expectEqual(@as(?u64, 1795240100000), group.recipients[0].read_at_ms);
    try testing.expect(!group.recipients[1].read);
    // Read at a time this client cannot parse is still read.
    try testing.expect(group.recipients[2].read and group.recipients[2].read_at_ms == null);
    try testing.expectEqualStrings("wenlin", group.from.username.?.slice());
    try testing.expect(group.recipients[1].peer.username == null);
    try testing.expect(!group.is_new);
    try testing.expect(messages.items[1].is_new);
    try testing.expectEqualStrings("claude-code@box", messages.items[1].from_agent.?.slice());
    try testing.expect(!messages.items[2].is_new);
    try testing.expect(messages.items[2].from_agent == null);

    var unread = try parseUnread(testing.allocator,
        \\{"data":{"unread":3,"byPeer":[{"peer":{"id":"a","username":"ann","name":"Ann"},"unread":2,"lastAt":1795241730816,"lastTime":"2026-11-21T03:35:30.816Z"},
        \\ {"peer":{"id":"b"},"unread":1,"lastTime":"2026-11-21T01:10:48.681Z"},{"peer":{"id":"c"},"unread":1,"lastAt":"soon"},{"peer":{"id":"a"},"unread":1,"lastAt":1}]}}
    );
    defer unread.deinit(testing.allocator);
    try testing.expectEqual(@as(?u64, 1795241730816), unread.by_peer[0].last_at_ms);
    try testing.expectEqual(@as(u64, 3), unread.by_peer[0].unread);
    try testing.expectEqual(parseIsoMilliseconds("2026-11-21T01:10:48.681Z"), unread.by_peer[1].last_at_ms);
    try testing.expect(unread.by_peer[2].last_at_ms == null);

    var runtime: Runtime = .init(testing.allocator);
    defer runtime.deinit();
    runtime.start(true);
    _ = try runtime.bind(0, .{ .server_id = "s1", .fingerprint = fingerprint_a });
    _ = try runtime.completePoll(0, 1, runtime.beginPoll().?, .{ .unread = &unread });
    const rows = runtime.view().conversations;
    try testing.expectEqual(@as(usize, 3), rows.len);
    for (rows) |row| if (std.mem.eql(u8, row.peerId, "a")) {
        try testing.expect(row.latest == null);
        try testing.expectEqual(@as(u64, 1795241730816), row.lastAtMs.?.value);
    };
}

test "messages to oneself belong to the me conversation and never break the page" {
    var messages = try parseMessages(testing.allocator,
        \\{"data":{"messages":[
        \\ {"id":1,"time":1,"direction":"self","from":{"id":"u-me","username":"zj","name":"Zhu"},"text":"note to self","taskIds":[]},
        \\ {"id":2,"time":2,"direction":"self","from":{"id":"u-me","name":"Zhu"},"recipients":[{"id":"u-me","name":"Zhu","readAt":null},{"id":"ann","name":"Ann","readAt":null}],"text":"group with me"},
        \\ {"id":3,"time":3,"direction":"in","from":{"id":"ann","name":"Ann"},"text":"hi"}
        \\]}}
    );
    defer messages.deinit();
    try testing.expectEqual(@as(usize, 3), messages.items.len);
    try testing.expectEqual(Direction.self, messages.items[0].direction);
    try testing.expectEqual(@as(usize, 1), messages.items[0].peers().len);
    try testing.expectEqualStrings(self_peer_id, messages.items[0].peers()[0].id.slice());
    // A group message that also went to the user: `me` and every other
    // recipient, never the user's own member id.
    try testing.expectEqual(@as(usize, 2), messages.items[1].peers().len);
    try testing.expectEqualStrings(self_peer_id, messages.items[1].peers()[0].id.slice());
    try testing.expectEqualStrings("ann", messages.items[1].peers()[1].id.slice());

    var runtime: Runtime = .init(testing.allocator);
    defer runtime.deinit();
    runtime.start(true);
    _ = try runtime.bind(0, .{ .server_id = "s1", .fingerprint = fingerprint_a });
    _ = try runtime.completeConversation(runtime.binding, self_peer_id, .latest, messages.items[0..2], null);
    _ = try runtime.completeConversation(runtime.binding, "ann", .latest, messages.items, null);
    const view = runtime.view();
    try testing.expectEqual(@as(usize, 2), view.conversations.len);
    try testing.expectEqualStrings("ann", view.conversations[0].peerId);
    try testing.expectEqualStrings(self_peer_id, view.conversations[1].peerId);
    try testing.expectEqual(Direction.self, view.conversations[1].latest.?.direction);
    try testing.expect(runtime.knowsPeer(runtime.binding, self_peer_id));
}

test "workbench account proof survives device rotation and is cleared on a binding or owner change" {
    const service = serviceIdentity("https://EXAMPLE.org:443/team").?;
    try testing.expectEqual(service, serviceIdentity("HTTPS://example.org/team").?);
    try testing.expect(!std.mem.eql(u8, &service, &serviceIdentity("https://example.org/Team").?));
    try testing.expect(!std.mem.eql(u8, &service, &serviceIdentity("http://example.org/team").?));
    var runtime = Runtime.init(testing.allocator);
    defer runtime.deinit();
    runtime.start(true);
    const from = try Id.init("old");
    const to = try Id.init("current");
    const owner = try Id.init("one");
    _ = try runtime.bind(0, .{ .server_id = "s", .fingerprint = @splat('a'), .service = service });
    const first = runtime.binding;
    try testing.expect(!runtime.recordDetail(first, from, to));
    _ = try runtime.setOwner(first, owner);
    const scope = runtime.account_scope.?;
    try testing.expect(runtime.recordDetail(first, from, to));
    _ = try runtime.bind(1, .{ .server_id = "s", .fingerprint = @splat('b'), .service = service });
    try testing.expect(runtime.account_scope == null and runtime.verified_task == null);
    try testing.expect(!try runtime.setOwner(first, owner));
    _ = try runtime.setOwner(runtime.binding, owner);
    try testing.expectEqual(scope, runtime.account_scope.?);
    try testing.expect(runtime.recordDetail(runtime.binding, from, to));
    _ = try runtime.setOwner(runtime.binding, try Id.init("two"));
    try testing.expect(!std.mem.eql(u8, &scope, &runtime.account_scope.?) and runtime.verified_task == null);
}

test "workbench task identity requires a returned id and positive task evidence" {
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
