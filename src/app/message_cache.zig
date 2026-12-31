//! Application adapter for the inbox's device-local mirror of MetaTeam
//! messages, `message.sqlite`. Product decides what a read means; this
//! file only keeps the rules a commit must hold in one transaction: which
//! entries a source may write, how a second observation of a message merges
//! with the first, and the revision every change is stamped with.
//!
//! Every write runs on an inbox worker holding the inbox page mutex, so a
//! check made just before a transaction still holds when it commits.
const log = @import("metawork_log_contract");
const std = @import("std");
const inbox = @import("metawork_product_inbox");
const sql = @import("metawork_storage_sql");
const sqlite = @import("metawork_storage_sqlite");

pub const migrations = [_]sql.Migration{
    .{ .version = 1, .name = "message_cache", .sql = inbox.cache_schema },
    .{ .version = 2, .name = "rebuild_receipt_keys", .sql =
    \\DELETE FROM conversation_messages;
    \\DELETE FROM conversations;
    \\DELETE FROM messages;
    \\UPDATE sync_state SET head_id = NULL, head_at_ms = NULL, tail_id = NULL, tail_at_ms = NULL, history_complete = 0,
    \\  revision = revision + 1, reset_revision = revision + 1;
    },
};

/// The account scope as Product publishes it: hex of the service and member.
pub const Scope = [64]u8;

pub const Error = error{
    OutOfMemory,
    /// Another connection holds the file; try the same instance again.
    Busy,
    /// The disk or the system refused more space; the transaction rolled back.
    Full,
    Corrupt,
    /// The instance can no longer be trusted: reopen it.
    Unavailable,
    /// The statement or its result does not fit; a bug, not a state.
    Rejected,
};

fn queryFailure(outcome: sql.QueryOutcome) Error {
    return switch (outcome) {
        .ok => unreachable,
        .busy => error.Busy,
        .corrupt => error.Corrupt,
        .rejected, .resource_exhausted => error.Rejected,
        .cancelled, .definite_io_failure, .unavailable => error.Unavailable,
    };
}

fn mutationFailure(outcome: sql.MutationOutcome) Error {
    return switch (outcome) {
        .committed => unreachable,
        .busy => error.Busy,
        .resource_exhausted => error.Full,
        .corrupt => error.Corrupt,
        .conflict, .constraint, .rejected => error.Rejected,
        .cancelled, .definite_io_failure, .outcome_unknown, .unavailable => error.Unavailable,
    };
}

// ---------------------------------------------------------------------------
// Opening.

pub const Storage = enum { persistent, temporary };

pub const Opened = struct {
    database: *sqlite.Database,
    storage: Storage,
};

/// The file when it opens; a new one in its place when it is damaged and
/// could be set aside; otherwise a memory database for this run. A file a
/// newer client wrote, or one that could not be opened for a passing reason,
/// is never touched. Null only when not even memory works.
pub fn open(io: std.Io, allocator: std.mem.Allocator, path: []const u8, sink: ?log.Sink) ?Opened {
    const database = sqlite.Database.create(io, allocator, .{ .file = path }, &migrations) catch |err| db: {
        log.storageOpenFailed(sink, .inbox, err);
        switch (err) {
            error.Corrupt, error.MigrationMismatch => {
                quarantine(io, allocator, path) catch return openMemory(io, allocator, sink);
                break :db sqlite.Database.create(io, allocator, .{ .file = path }, &migrations) catch |retry_err| {
                    log.storageOpenFailed(sink, .inbox, retry_err);
                    return openMemory(io, allocator, sink);
                };
            },
            else => return openMemory(io, allocator, sink),
        }
    };
    log.storageOpened(sink, .inbox, database.schemaVersion(), database.migrations_applied);
    return .{ .database = database, .storage = .persistent };
}

pub fn openMemory(io: std.Io, allocator: std.mem.Allocator, sink: ?log.Sink) ?Opened {
    const database = sqlite.Database.create(io, allocator, .memory, &migrations) catch |err| {
        log.storageOpenFailed(sink, .inbox, err);
        return null;
    };
    log.storageOpened(sink, .inbox, database.schemaVersion(), database.migrations_applied);
    return .{ .database = database, .storage = .temporary };
}

/// The write-ahead files first: a main file moved alone would meet the old
/// ones again. Every move must succeed before a new file may be created.
pub fn quarantine(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !void {
    const moves = [_][2][]const u8{ .{ "-wal", ".quarantine-wal" }, .{ "-shm", ".quarantine-shm" }, .{ "", ".quarantine" } };
    for (moves) |move| {
        const from = try std.mem.concat(allocator, u8, &.{ path, move[0] });
        defer allocator.free(from);
        const to = try std.mem.concat(allocator, u8, &.{ path, move[1] });
        defer allocator.free(to);
        std.Io.Dir.renameAbsolute(from, to, io) catch |err| switch (err) {
            error.FileNotFound => if (move[0].len == 0) return err,
            else => return err,
        };
    }
}

// ---------------------------------------------------------------------------
// Rows.

pub const Cursor = struct { id: inbox.Id, at_ms: u64 };

/// A message's place in a conversation: its time, then arrival order.
pub const Order = struct { at_ms: u64, seq: u64 };

pub const SyncState = struct {
    head: ?Cursor,
    tail: ?Cursor,
    history_complete: bool,
    revision: u64,
    reset_revision: u64,
};

/// A scope nothing was written for yet. Only a write creates its row, with
/// Product's floor.
const no_state: SyncState = .{ .head = null, .tail = null, .history_complete = false, .revision = 0, .reset_revision = 0 };

/// Where an observation came from decides what it may write.
pub const Source = union(enum) {
    /// The first or a forward sync: everything, newer than `head`. `head`
    /// moves to its last entry with an id; an empty range also takes its
    /// first as `tail`.
    forward,
    /// The global list going back: everything, older than `tail`, which
    /// moves to its first entry with an id.
    backward,
    /// One member's page: only what is no later than `head`, each entry
    /// registered under that member.
    peer: []const u8,
};

pub const Commit = struct {
    /// The scope revision when the request was sent.
    r0: u64,
    /// Product's floor for this scope's revision, for a new store.
    floor: u64 = 0,
    me: inbox.Id,
    /// Messages from the user under another sender id, confirmed by a fresh
    /// identity: kept as invalid rows.
    confirmed: []const inbox.Id = &.{},
    source: Source,
    entries: []const inbox.Entry,
    /// The read reached the start: global for forward and backward, the
    /// member's own for a member page.
    history_complete: bool = false,
};

pub const CommitResult = union(enum) {
    committed: struct {
        revision: u64,
        stored: usize,
        /// A member page held messages later than `head`: only a forward
        /// sync may bring them.
        ahead: bool = false,
        /// A forward sync brought something addressed to the user.
        received: bool = false,
    },
    /// Made before a rebuild or a new store: nothing was written.
    stale,
    /// What the user sent under a sender id that is not theirs: nothing was
    /// written; these ids wait for the identity to be confirmed.
    mismatch: []const inbox.Id,
};

pub const Summary = struct {
    peer: inbox.Peer,
    latest_id: inbox.Id,
    latest_at_ms: u64,
    direction: ?inbox.Direction,
    unusable: ?inbox.UnusableReason,
    preview: inbox.Preview,
    revision: u64,
    history_complete: bool,
};

pub const List = struct {
    summaries: []const Summary,
    /// Every conversation this scope has, beyond the rows read.
    total: usize,
    state: SyncState,
};

pub const Stored = struct {
    id: inbox.Id,
    order: Order,
    revision: u64,
    unread: bool,
    parser_version: u32,
    content: Content,

    const Content = union(enum) {
        message: inbox.Message,
        unusable: inbox.UnusableReason,
    };
};

pub const PageRequest = union(enum) {
    latest,
    before: Order,
    changes: u64,
};

pub const Page = struct {
    /// Oldest first.
    messages: []const Stored,
    /// For `changes`: everything up to this revision is in. For the other
    /// pages: the conversation's revision, to watch from.
    revision: u64,
    /// For `changes`: false when the reader must start again from `latest`.
    complete: bool = true,
    /// More is kept locally before the first message returned.
    earlier: bool = false,
    /// Neither this conversation nor the global range reaches the start.
    history_open: bool = true,
};

/// One page of a conversation: at most this many messages and about this
/// many bytes of text, so a page always fits one Bridge result.
pub const page_messages = inbox.Limits.conversation_page;
pub const page_text_bytes = 512 * 1024;

fn receiveRows(comptime Rows: type) *const fn (*anyopaque, sql.Row) void {
    return struct {
        fn receive(raw: *anyopaque, row: sql.Row) void {
            const rows: *Rows = @ptrCast(@alignCast(raw));
            if (rows.failed == null) rows.append(row) catch |err| {
                rows.failed = err;
            };
        }
    }.receive;
}

fn optionalText(value: sql.Value) ?[]const u8 {
    return switch (value) {
        .text => |text| text,
        .blob => |blob| blob,
        else => null,
    };
}

fn integer(value: sql.Value) u64 {
    return if (value == .integer and value.integer >= 0) @intCast(value.integer) else 0;
}

// Sparse merge patches accumulate positive read receipts by recipient id.
// An empty object means read at an unknown time. An absent key means unread.
fn encodeReceipts(a: std.mem.Allocator, recipients: []const inbox.Recipient) ![]const u8 {
    var receipts: std.json.Value = .{ .object = .empty };
    // The object borrows these ID slices until it is serialized below.
    for (recipients) |*recipient| {
        if (!recipient.read) continue;
        var receipt: std.json.Value = .{ .object = .empty };
        if (recipient.read_at_ms) |at| try receipt.object.put(a, "at", .{ .integer = @intCast(at) });
        try receipts.object.put(a, recipient.peer.id.slice(), receipt);
    }
    return std.json.Stringify.valueAlloc(a, receipts, .{});
}

fn decodeRecipients(a: std.mem.Allocator, peers_text: []const u8, receipts_text: []const u8) ![]inbox.Recipient {
    const peers = try std.json.parseFromSliceLeaky([]inbox.Peer, a, peers_text, .{});
    const receipts = try std.json.parseFromSliceLeaky(std.json.Value, a, receipts_text, .{});
    if (receipts != .object) return error.InvalidReceipt;
    const result = try a.alloc(inbox.Recipient, peers.len);
    for (peers, result) |peer, *recipient| {
        const receipt = receipts.object.get(peer.id.slice());
        recipient.* = .{ .peer = peer, .read = receipt != null, .read_at_ms = null };
        if (receipt) |r| {
            if (r != .object) return error.InvalidReceipt;
            if (r.object.get("at")) |at| {
                if (at != .integer or at.integer < 0) return error.InvalidReceipt;
                recipient.read_at_ms = @intCast(at.integer);
            }
        }
    }
    return result;
}

/// One row as the commit statements read it from `json_each`. Nested values
/// travel as JSON text.
const RowJson = struct {
    id: []const u8,
    at: u64,
    usable: u1,
    reason: ?[]const u8,
    direction: ?[]const u8,
    sender: ?[]const u8,
    body: []const u8,
    truncated: u1,
    agent: ?[]const u8,
    recipients: []const u8,
    receipts: []const u8,
    unread: u1,
    read: []const u8,
    related: []const u8,
};

const LinkJson = struct { peer: []const u8, id: []const u8 };
const PeerJson = struct { id: []const u8, name: ?[]const u8, username: ?[]const u8 };

const message_columns =
    \\m.message_id, m.sent_at_ms, cm.seq, m.revision, m.unread, m.usable, m.unusable_reason, m.parser_version,
    \\m.direction, m.sender, CAST(m.body AS BLOB), m.truncated, CAST(m.from_agent AS BLOB), m.recipients, m.read_receipts, m.related_ids
;

/// A kept local row stays when an observation could not read it again;
/// only a credential replaces it.
const keep_local = "(excluded.usable = 0 AND excluded.unusable_reason = 'invalid' AND messages.usable = 1)";

fn contentColumn(comptime name: []const u8) []const u8 {
    return name ++ " = CASE WHEN " ++ keep_local ++ " THEN messages." ++ name ++ " ELSE excluded." ++ name ++ " END,\n";
}

fn contentChanged(comptime name: []const u8) []const u8 {
    return " OR messages." ++ name ++ " IS NOT excluded." ++ name;
}

const content_columns = .{ "usable", "unusable_reason", "parser_version", "direction", "sender", "body", "truncated", "from_agent", "recipients", "related_ids" };

const upsert_messages = blk: {
    var set: []const u8 = "";
    var changed: []const u8 = "";
    for (content_columns) |name| {
        set = set ++ contentColumn(name);
        changed = changed ++ contentChanged(name);
    }
    break :blk
    \\INSERT INTO messages(scope, message_id, seq, sent_at_ms, usable, unusable_reason, parser_version, direction, sender, body,
    \\  truncated, from_agent, recipients, read_receipts, unread, related_ids, revision)
    \\SELECT ?1, j.value->>'id', s.next_seq + j.key, j.value->>'at', j.value->>'usable', j.value->>'reason', ?3,
    \\  j.value->>'direction', j.value->>'sender', j.value->>'body', j.value->>'truncated', j.value->>'agent',
    \\  j.value->>'recipients', j.value->>'receipts', j.value->>'unread', j.value->>'related', s.revision
    \\FROM json_each(?2) j JOIN sync_state s ON s.scope = ?1 WHERE true
    \\ON CONFLICT(scope, message_id) DO UPDATE SET
    \\
    ++ set ++
        \\read_receipts = json_patch(messages.read_receipts, excluded.read_receipts),
        \\revision = excluded.revision
        \\WHERE json_patch(messages.read_receipts, excluded.read_receipts) IS NOT messages.read_receipts OR (NOT
    ++ keep_local ++ " AND (false" ++ changed ++ "))";
};

/// `readAt` read is always taken; unread only for a row nothing changed
/// since the request went out.
const merge_unread =
    \\UPDATE messages SET unread = n.unread, revision = s.revision
    \\FROM (SELECT j.value->>'id' AS id, CASE j.value->>'read' WHEN 'read' THEN 0 WHEN 'unread' THEN 1 END AS unread FROM json_each(?2) j) n,
    \\  sync_state s
    \\WHERE s.scope = ?1 AND messages.scope = ?1 AND messages.message_id = n.id AND n.unread IS NOT NULL
    \\  AND messages.unread <> n.unread AND (n.unread = 0 OR messages.revision <= ?3)
;

const insert_links =
    \\INSERT INTO conversation_messages(scope, peer_id, message_id, sent_at_ms, seq)
    \\SELECT ?1, j.value->>'peer', m.message_id, m.sent_at_ms, m.seq
    \\FROM json_each(?2) j JOIN messages m ON m.scope = ?1 AND m.message_id = j.value->>'id' WHERE true
    \\ON CONFLICT(scope, peer_id, message_id) DO NOTHING
;

const latest_link =
    \\(SELECT c2.rowid FROM conversation_messages c2 WHERE c2.scope = ?1 AND c2.peer_id = p.id
    \\  ORDER BY c2.sent_at_ms DESC, c2.seq DESC LIMIT 1)
;

const peers_json =
    \\(SELECT j.value->>'id' AS id, j.value->>'name' AS name, j.value->>'username' AS username FROM json_each(?2) j)
;

const insert_conversations =
    \\INSERT INTO conversations(scope, peer_id, display_name, username, latest_id, latest_at_ms, latest_seq, history_complete, revision)
    \\SELECT ?1, p.id, coalesce(p.name, p.id), p.username, l.message_id, l.sent_at_ms, l.seq, 0, s.revision
    \\FROM
++ peers_json ++
    \\ p JOIN sync_state s ON s.scope = ?1
    \\JOIN conversation_messages l ON l.rowid =
++ latest_link ++
    \\ WHERE true
    \\ON CONFLICT(scope, peer_id) DO NOTHING
;

const update_conversations =
    \\UPDATE conversations SET display_name = coalesce(p.name, conversations.display_name),
    \\  username = coalesce(p.username, conversations.username),
    \\  latest_id = l.message_id, latest_at_ms = l.sent_at_ms, latest_seq = l.seq, revision = s.revision
    \\FROM
++ peers_json ++
    \\ p JOIN sync_state s ON s.scope = ?1
    \\JOIN conversation_messages l ON l.rowid =
++ latest_link ++
    \\
    \\WHERE conversations.scope = ?1 AND conversations.peer_id = p.id AND (conversations.latest_id IS NOT l.message_id
    \\  OR conversations.display_name IS NOT coalesce(p.name, conversations.display_name)
    \\  OR conversations.username IS NOT coalesce(p.username, conversations.username))
;

/// Every conversation showing a message this transaction changed, and the
/// ones named in ?2, is stamped: an open conversation watches its revision.
const stamp_conversations =
    \\UPDATE conversations SET revision = (SELECT revision FROM sync_state WHERE scope = ?1)
    \\WHERE scope = ?1 AND revision <> (SELECT revision FROM sync_state WHERE scope = ?1) AND (
    \\  peer_id IN (SELECT value FROM json_each(?2)) OR
    \\  peer_id IN (SELECT cm.peer_id FROM conversation_messages cm JOIN messages m ON m.scope = cm.scope AND m.message_id = cm.message_id
    \\    WHERE cm.scope = ?1 AND m.revision = (SELECT revision FROM sync_state WHERE scope = ?1)))
;

const bump_revision = "UPDATE sync_state SET revision = revision + 1 WHERE scope = ?1";

pub const Store = struct {
    db: sql.Database,

    pub fn knownOwner(self: *const Store, connection: []const u8) Error!?inbox.Id {
        const Rows = struct {
            owner: ?inbox.Id = null,
            failed: ?anyerror = null,
            fn append(rows: *@This(), row: sql.Row) !void {
                rows.owner = try .init(optionalText(row.value(0)) orelse return error.InvalidRow);
            }
        };
        var rows: Rows = .{};
        const outcome = self.db.query("SELECT member_id FROM connection_owner WHERE connection_id = ?", &.{.{ .blob = connection }}, .{ .context = &rows, .receive_fn = receiveRows(Rows) });
        if (outcome != .ok) return queryFailure(outcome);
        if (rows.failed != null) return error.Rejected;
        return rows.owner;
    }

    pub fn rememberOwner(self: *const Store, connection: []const u8, owner: inbox.Id) Error!void {
        const outcome = self.db.mutate(&.{.{ .statement = .{
            .sql = "INSERT INTO connection_owner(connection_id, member_id) VALUES(?, ?) ON CONFLICT(connection_id) DO UPDATE SET member_id = excluded.member_id WHERE member_id <> excluded.member_id",
            .params = &.{ .{ .blob = connection }, .{ .text = owner.slice() } },
        } }});
        if (outcome != .committed) return mutationFailure(outcome);
    }

    /// The scope's cursors and revisions, created when absent. A new store
    /// for a scope seen before starts above Product's floor, so a reader
    /// holding an older revision learns that what it holds is gone.
    pub fn state(self: *const Store, scope: *const Scope, floor: u64) Error!SyncState {
        const start: i64 = if (floor == 0) 0 else @intCast(floor + 1);
        const outcome = self.db.mutate(&.{.{ .statement = .{
            .sql = "INSERT INTO sync_state(scope, history_complete, next_seq, revision, reset_revision) VALUES(?1, 0, 0, ?2, ?2) ON CONFLICT(scope) DO NOTHING",
            .params = &.{ .{ .blob = scope }, .{ .integer = start } },
        } }});
        if (outcome != .committed) return mutationFailure(outcome);
        return (try self.readState(scope)).?;
    }

    fn readState(self: *const Store, scope: *const Scope) Error!?SyncState {
        const Rows = struct {
            value: ?SyncState = null,
            failed: ?anyerror = null,
            fn cursor(id: sql.Value, at: sql.Value) !?Cursor {
                const text = optionalText(id) orelse return null;
                return .{ .id = try .init(text), .at_ms = integer(at) };
            }
            fn append(rows: *@This(), row: sql.Row) !void {
                rows.value = .{
                    .head = try cursor(row.value(0), row.value(1)),
                    .tail = try cursor(row.value(2), row.value(3)),
                    .history_complete = integer(row.value(4)) != 0,
                    .revision = integer(row.value(5)),
                    .reset_revision = integer(row.value(6)),
                };
            }
        };
        var rows: Rows = .{};
        const outcome = self.db.query(
            "SELECT head_id, head_at_ms, tail_id, tail_at_ms, history_complete, revision, reset_revision FROM sync_state WHERE scope = ?",
            &.{.{ .blob = scope }},
            .{ .context = &rows, .receive_fn = receiveRows(Rows) },
        );
        if (outcome != .ok) return queryFailure(outcome);
        if (rows.failed != null) return error.Rejected;
        return rows.value;
    }

    /// One observation, all or nothing. See `Source` for what each may write.
    pub fn commit(self: *const Store, arena: std.mem.Allocator, scope: *const Scope, input: Commit) Error!CommitResult {
        const sync = try self.state(scope, input.floor);
        if (input.r0 < sync.reset_revision) return .stale;

        var mismatched: std.ArrayList(inbox.Id) = .empty;
        for (input.entries) |*entry| switch (entry.*) {
            .message => |*message| if (message.direction != .in and !message.from.id.eql(input.me.slice()) and !holds(input.confirmed, message.id.slice())) {
                try mismatched.append(arena, message.id);
            },
            else => {},
        };
        if (mismatched.items.len != 0) return .{ .mismatch = mismatched.items };

        // A member page writes nothing newer than `head`: those messages and
        // their order belong to the forward sync.
        var at_head: []const inbox.Id = &.{};
        if (input.source == .peer) if (sync.head) |head| {
            at_head = try self.idsAt(arena, scope, head.at_ms);
        };

        var rows: std.ArrayList(RowJson) = .empty;
        var links: std.ArrayList(LinkJson) = .empty;
        var peers: std.ArrayList(PeerJson) = .empty;
        var first: ?Cursor = null;
        var last: ?Cursor = null;
        var ahead = false;
        var received = false;
        for (input.entries) |*entry| {
            const id = entry.id() orelse continue;
            const at = entry.sentAt().?;
            if (input.source == .peer) {
                const head = sync.head orelse break;
                if (at > head.at_ms or (at == head.at_ms and !holds(at_head, id))) {
                    ahead = true;
                    continue;
                }
            }
            const cursor: Cursor = .{ .id = inbox.Id.init(id) catch unreachable, .at_ms = at };
            if (first == null) first = cursor;
            last = cursor;
            try rows.append(arena, try rowOf(arena, entry, input.confirmed));
            if (input.source == .forward and !(entry.* == .message and entry.message.direction == .out)) received = true;
            switch (input.source) {
                .peer => |member| {
                    try links.append(arena, .{ .peer = member, .id = id });
                    try addPeer(arena, &peers, peerIn(entry.conversations(), member));
                },
                else => for (entry.conversations()) |*peer| {
                    try links.append(arena, .{ .peer = peer.id.slice(), .id = id });
                    try addPeer(arena, &peers, .{ .id = peer.id.slice(), .name = peer.name.slice(), .username = if (peer.username) |*name| name.slice() else null });
                },
            }
        }
        const member_complete = input.source == .peer and input.history_complete;
        const global_complete = input.source != .peer and input.history_complete;
        if (rows.items.len == 0 and !member_complete and !global_complete)
            return .{ .committed = .{ .revision = sync.revision, .stored = 0, .ahead = ahead } };

        const scope_value: sql.Value = .{ .blob = scope };
        const rows_json = try std.json.Stringify.valueAlloc(arena, rows.items, .{});
        const links_json = try std.json.Stringify.valueAlloc(arena, links.items, .{});
        const peers_value = try std.json.Stringify.valueAlloc(arena, peers.items, .{});
        const stamped: []const u8 = switch (input.source) {
            .peer => |member| try std.json.Stringify.valueAlloc(arena, [_][]const u8{member}, .{}),
            else => "[]",
        };
        var batch: std.ArrayList(sql.Mutation) = .empty;
        try batch.append(arena, .{ .statement = .{ .sql = bump_revision, .params = try arena.dupe(sql.Value, &.{scope_value}) }, .expected_changes = .{ .exactly = 1 } });
        if (rows.items.len != 0) {
            try batch.appendSlice(arena, &.{
                .{ .statement = .{ .sql = upsert_messages, .params = try arena.dupe(sql.Value, &.{ scope_value, .{ .text = rows_json }, .{ .integer = inbox.parser_version } }) } },
                .{ .statement = .{ .sql = merge_unread, .params = try arena.dupe(sql.Value, &.{ scope_value, .{ .text = rows_json }, .{ .integer = @intCast(input.r0) } }) } },
                .{ .statement = .{ .sql = insert_links, .params = try arena.dupe(sql.Value, &.{ scope_value, .{ .text = links_json } }) } },
                .{ .statement = .{ .sql = insert_conversations, .params = try arena.dupe(sql.Value, &.{ scope_value, .{ .text = peers_value } }) } },
                .{ .statement = .{ .sql = update_conversations, .params = try arena.dupe(sql.Value, &.{ scope_value, .{ .text = peers_value } }) } },
            });
        }
        if (member_complete) try batch.append(arena, .{ .statement = .{
            .sql = "UPDATE conversations SET history_complete = 1, revision = (SELECT revision FROM sync_state WHERE scope = ?1) WHERE scope = ?1 AND peer_id = ?2 AND history_complete = 0",
            .params = try arena.dupe(sql.Value, &.{ scope_value, .{ .text = input.source.peer } }),
        } });
        try batch.append(arena, .{ .statement = .{ .sql = stamp_conversations, .params = try arena.dupe(sql.Value, &.{ scope_value, .{ .text = stamped } }) } });
        const no_text: sql.Value = .null_value;
        const no_time: sql.Value = .null_value;
        switch (input.source) {
            .forward => try batch.append(arena, .{ .statement = .{
                .sql =
                \\UPDATE sync_state SET next_seq = next_seq + ?2,
                \\  head_id = coalesce(?3, head_id), head_at_ms = coalesce(?4, head_at_ms),
                \\  tail_id = coalesce(tail_id, ?5), tail_at_ms = coalesce(tail_at_ms, ?6),
                \\  history_complete = max(history_complete, ?7)
                \\WHERE scope = ?1
                ,
                .params = try arena.dupe(sql.Value, &.{
                    scope_value,
                    .{ .integer = @intCast(rows.items.len) },
                    if (last) |*c| .{ .text = c.id.slice() } else no_text,
                    if (last) |c| .{ .integer = @intCast(c.at_ms) } else no_time,
                    if (first) |*c| .{ .text = c.id.slice() } else no_text,
                    if (first) |c| .{ .integer = @intCast(c.at_ms) } else no_time,
                    .{ .integer = @intFromBool(global_complete) },
                }),
            } }),
            .backward => try batch.append(arena, .{ .statement = .{
                .sql =
                \\UPDATE sync_state SET next_seq = next_seq + ?2, tail_id = coalesce(?3, tail_id), tail_at_ms = coalesce(?4, tail_at_ms),
                \\  history_complete = max(history_complete, ?5)
                \\WHERE scope = ?1
                ,
                .params = try arena.dupe(sql.Value, &.{
                    scope_value,
                    .{ .integer = @intCast(rows.items.len) },
                    if (first) |*c| .{ .text = c.id.slice() } else no_text,
                    if (first) |c| .{ .integer = @intCast(c.at_ms) } else no_time,
                    .{ .integer = @intFromBool(global_complete) },
                }),
            } }),
            .peer => try batch.append(arena, .{ .statement = .{
                .sql = "UPDATE sync_state SET next_seq = next_seq + ?2 WHERE scope = ?1",
                .params = try arena.dupe(sql.Value, &.{ scope_value, .{ .integer = @intCast(rows.items.len) } }),
            } }),
        }
        const outcome = self.db.mutate(batch.items);
        if (outcome != .committed) return mutationFailure(outcome);
        return .{ .committed = .{ .revision = sync.revision + 1, .stored = rows.items.len, .ahead = ahead, .received = received } };
    }

    fn idsAt(self: *const Store, arena: std.mem.Allocator, scope: *const Scope, at_ms: u64) Error![]const inbox.Id {
        const Rows = struct {
            a: std.mem.Allocator,
            ids: std.ArrayList(inbox.Id) = .empty,
            failed: ?anyerror = null,
            fn append(rows: *@This(), row: sql.Row) !void {
                try rows.ids.append(rows.a, try .init(optionalText(row.value(0)) orelse return error.InvalidRow));
            }
        };
        var rows: Rows = .{ .a = arena };
        const outcome = self.db.query("SELECT message_id FROM messages WHERE scope = ? AND sent_at_ms = ? LIMIT 1024", &.{ .{ .blob = scope }, .{ .integer = @intCast(at_ms) } }, .{ .context = &rows, .receive_fn = receiveRows(Rows) });
        if (outcome != .ok) return queryFailure(outcome);
        if (rows.failed) |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Rejected;
        return rows.ids.items;
    }

    /// Forgets the scope's messages and cursors; the next forward sync starts
    /// over. Every observation made before is dropped at commit.
    pub fn rebuild(self: *const Store, scope: *const Scope) Error!void {
        const value: sql.Value = .{ .blob = scope };
        const outcome = self.db.mutate(&.{
            .{ .statement = .{ .sql = "DELETE FROM conversation_messages WHERE scope = ?1", .params = &.{value} } },
            .{ .statement = .{ .sql = "DELETE FROM conversations WHERE scope = ?1", .params = &.{value} } },
            .{ .statement = .{ .sql = "DELETE FROM messages WHERE scope = ?1", .params = &.{value} } },
            .{ .statement = .{ .sql =
            \\UPDATE sync_state SET head_id = NULL, head_at_ms = NULL, tail_id = NULL, tail_at_ms = NULL, history_complete = 0,
            \\  revision = revision + 1, reset_revision = revision + 1
            \\WHERE scope = ?1
            , .params = &.{value} }, .expected_changes = .{ .exactly = 1 } },
        });
        if (outcome != .committed) return mutationFailure(outcome);
    }

    /// The user's own `/read` took: what they received in this conversation
    /// up to `through` is read.
    pub fn markRead(self: *const Store, scope: *const Scope, peer: []const u8, through: Order) Error!void {
        const value: sql.Value = .{ .blob = scope };
        const outcome = self.db.mutate(&.{
            .{ .statement = .{ .sql = bump_revision, .params = &.{value} }, .expected_changes = .{ .exactly = 1 } },
            .{ .statement = .{ .sql =
            \\UPDATE messages SET unread = 0, revision = (SELECT revision FROM sync_state WHERE scope = ?1)
            \\WHERE scope = ?1 AND unread = 1 AND message_id IN (SELECT cm.message_id FROM conversation_messages cm
            \\  WHERE cm.scope = ?1 AND cm.peer_id = ?2 AND (cm.sent_at_ms, cm.seq) <= (?3, ?4))
            , .params = &.{ value, .{ .text = peer }, .{ .integer = @intCast(through.at_ms) }, .{ .integer = @intCast(through.seq) } } } },
            .{ .statement = .{ .sql = stamp_conversations, .params = &.{ value, .{ .text = "[]" } } } },
        });
        if (outcome != .committed) return mutationFailure(outcome);
    }

    /// The user read these messages, here or anywhere else: what of them
    /// they received is read. Nothing to change moves no revision.
    pub fn readByUser(self: *const Store, arena: std.mem.Allocator, scope: *const Scope, ids: []const []const u8) Error!void {
        const value: sql.Value = .{ .blob = scope };
        const named: sql.Value = .{ .text = try std.json.Stringify.valueAlloc(arena, ids, .{}) };
        const matching = "scope = ?1 AND unread = 1 AND message_id IN (SELECT value FROM json_each(?2))";
        if (try self.count(scope, "SELECT count(*) FROM messages WHERE " ++ matching, &.{named}) == 0) return;
        const outcome = self.db.mutate(&.{
            .{ .statement = .{ .sql = bump_revision, .params = &.{value} }, .expected_changes = .{ .exactly = 1 } },
            .{ .statement = .{ .sql = "UPDATE messages SET unread = 0, revision = (SELECT revision FROM sync_state WHERE scope = ?1) WHERE " ++ matching, .params = &.{ value, named } } },
            .{ .statement = .{ .sql = stamp_conversations, .params = &.{ value, .{ .text = "[]" } } } },
        });
        if (outcome != .committed) return mutationFailure(outcome);
    }

    /// A member read these messages the user sent: their receipt, which
    /// only grows. Nothing to change moves no revision.
    pub fn readByMember(self: *const Store, arena: std.mem.Allocator, scope: *const Scope, member: []const u8, at_ms: ?u64, ids: []const []const u8) Error!void {
        const value: sql.Value = .{ .blob = scope };
        const named: sql.Value = .{ .text = try std.json.Stringify.valueAlloc(arena, ids, .{}) };
        var receipt: std.json.Value = .{ .object = .empty };
        if (at_ms) |at| try receipt.object.put(arena, "at", .{ .integer = @intCast(at) });
        var patch: std.json.Value = .{ .object = .empty };
        try patch.object.put(arena, member, receipt);
        const receipts: sql.Value = .{ .text = try std.json.Stringify.valueAlloc(arena, patch, .{}) };
        const matching = "scope = ?1 AND message_id IN (SELECT value FROM json_each(?2)) AND json_patch(read_receipts, ?3) IS NOT read_receipts";
        if (try self.count(scope, "SELECT count(*) FROM messages WHERE " ++ matching, &.{ named, receipts }) == 0) return;
        const outcome = self.db.mutate(&.{
            .{ .statement = .{ .sql = bump_revision, .params = &.{value} }, .expected_changes = .{ .exactly = 1 } },
            .{ .statement = .{ .sql = "UPDATE messages SET read_receipts = json_patch(read_receipts, ?3), revision = (SELECT revision FROM sync_state WHERE scope = ?1) WHERE " ++ matching, .params = &.{ value, named, receipts } } },
            .{ .statement = .{ .sql = stamp_conversations, .params = &.{ value, .{ .text = "[]" } } } },
        });
        if (outcome != .committed) return mutationFailure(outcome);
    }

    /// MetaTeam counts nothing unread from anyone outside `unread_peers`:
    /// what was unread here before the count was asked for, and only in
    /// conversations with none of them, is read.
    pub fn clearUnread(self: *const Store, arena: std.mem.Allocator, scope: *const Scope, unread_peers: []const []const u8, r0: u64) Error!void {
        const value: sql.Value = .{ .blob = scope };
        const peers = try std.json.Stringify.valueAlloc(arena, unread_peers, .{});
        const outcome = self.db.mutate(&.{
            .{ .statement = .{ .sql = bump_revision, .params = &.{value} }, .expected_changes = .{ .exactly = 1 } },
            .{ .statement = .{ .sql =
            \\UPDATE messages SET unread = 0, revision = (SELECT revision FROM sync_state WHERE scope = ?1)
            \\WHERE scope = ?1 AND unread = 1 AND revision <= ?3 AND NOT EXISTS (SELECT 1 FROM conversation_messages cm
            \\  WHERE cm.scope = ?1 AND cm.message_id = messages.message_id AND cm.peer_id IN (SELECT value FROM json_each(?2)))
            , .params = &.{ value, .{ .text = peers }, .{ .integer = @intCast(r0) } } } },
            .{ .statement = .{ .sql = stamp_conversations, .params = &.{ value, .{ .text = "[]" } } } },
        });
        if (outcome != .committed) return mutationFailure(outcome);
    }

    /// A member's history reaches its start, or ends there: they left.
    pub fn completeHistory(self: *const Store, scope: *const Scope, peer: []const u8) Error!void {
        const value: sql.Value = .{ .blob = scope };
        const outcome = self.db.mutate(&.{
            .{ .statement = .{ .sql = bump_revision, .params = &.{value} }, .expected_changes = .{ .exactly = 1 } },
            .{ .statement = .{ .sql = "UPDATE conversations SET history_complete = 1, revision = (SELECT revision FROM sync_state WHERE scope = ?1) WHERE scope = ?1 AND peer_id = ?2", .params = &.{ value, .{ .text = peer } } } },
        });
        if (outcome != .committed) return mutationFailure(outcome);
    }

    /// The first `k` conversations by latest activity.
    pub fn list(self: *const Store, arena: std.mem.Allocator, scope: *const Scope, k: u32) Error!List {
        const Rows = struct {
            a: std.mem.Allocator,
            items: std.ArrayList(Summary) = .empty,
            failed: ?anyerror = null,
            fn append(rows: *@This(), row: sql.Row) !void {
                const usable = integer(row.value(7)) != 0;
                const body = optionalText(row.value(9)) orelse "";
                try rows.items.append(rows.a, .{
                    .peer = .{
                        .id = try .init(optionalText(row.value(0)) orelse return error.InvalidRow),
                        .name = .truncated(inbox.utf8Whole(optionalText(row.value(1)) orelse "")),
                        .username = if (optionalText(row.value(2))) |name| inbox.Name.init(name) catch null else null,
                    },
                    .latest_id = try .init(optionalText(row.value(3)) orelse return error.InvalidRow),
                    .latest_at_ms = integer(row.value(4)),
                    .revision = integer(row.value(5)),
                    .history_complete = integer(row.value(6)) != 0,
                    .direction = if (optionalText(row.value(10))) |kind| std.meta.stringToEnum(inbox.Direction, kind) else null,
                    .unusable = if (usable) null else if (optionalText(row.value(8))) |reason| std.meta.stringToEnum(inbox.UnusableReason, reason) orelse .invalid else .invalid,
                    .preview = if (usable) inbox.preview(inbox.utf8Whole(body)) else .{},
                });
            }
        };
        var rows: Rows = .{ .a = arena };
        const outcome = self.db.query(
            \\SELECT c.peer_id, CAST(c.display_name AS BLOB), CAST(c.username AS BLOB), c.latest_id, c.latest_at_ms, c.revision, c.history_complete,
            \\  m.usable, m.unusable_reason, substr(CAST(ltrim(m.body, char(32, 9, 13, 10)) AS BLOB), 1, ?3), m.direction
            \\FROM conversations c LEFT JOIN messages m ON m.scope = c.scope AND m.message_id = c.latest_id
            \\WHERE c.scope = ?1 ORDER BY c.latest_at_ms DESC, c.latest_seq DESC, c.peer_id LIMIT ?2
        , &.{ .{ .blob = scope }, .{ .integer = k }, .{ .integer = inbox.Preview.max } }, .{ .context = &rows, .receive_fn = receiveRows(Rows) });
        if (outcome != .ok) return queryFailure(outcome);
        if (rows.failed) |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Rejected;
        return .{ .summaries = rows.items.items, .total = try self.count(scope, "SELECT count(*) FROM conversations WHERE scope = ?1", &.{}), .state = (try self.readState(scope)) orelse no_state };
    }

    fn count(self: *const Store, scope: *const Scope, statement: []const u8, extra: []const sql.Value) Error!usize {
        const Rows = struct {
            value: usize = 0,
            failed: ?anyerror = null,
            fn append(rows: *@This(), row: sql.Row) !void {
                rows.value = @intCast(integer(row.value(0)));
            }
        };
        var params: [8]sql.Value = undefined;
        params[0] = .{ .blob = scope };
        @memcpy(params[1..][0..extra.len], extra);
        var rows: Rows = .{};
        const outcome = self.db.query(statement, params[0 .. extra.len + 1], .{ .context = &rows, .receive_fn = receiveRows(Rows) });
        if (outcome != .ok) return queryFailure(outcome);
        return rows.value;
    }

    /// Where a message stands in this conversation, if it is kept there.
    pub fn locate(self: *const Store, scope: *const Scope, peer: []const u8, id: []const u8) Error!?Order {
        const Rows = struct {
            value: ?Order = null,
            failed: ?anyerror = null,
            fn append(rows: *@This(), row: sql.Row) !void {
                rows.value = .{ .at_ms = integer(row.value(0)), .seq = integer(row.value(1)) };
            }
        };
        var rows: Rows = .{};
        const outcome = self.db.query("SELECT sent_at_ms, seq FROM conversation_messages WHERE scope = ? AND peer_id = ? AND message_id = ?", &.{ .{ .blob = scope }, .{ .text = peer }, .{ .text = id } }, .{ .context = &rows, .receive_fn = receiveRows(Rows) });
        if (outcome != .ok) return queryFailure(outcome);
        return rows.value;
    }

    /// Something the user received here up to `through` is still unread.
    pub fn unreadThrough(self: *const Store, scope: *const Scope, peer: []const u8, through: Order) Error!bool {
        return try self.count(scope,
            \\SELECT EXISTS(SELECT 1 FROM conversation_messages cm JOIN messages m ON m.scope = cm.scope AND m.message_id = cm.message_id
            \\  WHERE cm.scope = ?1 AND cm.peer_id = ?2 AND m.unread = 1 AND (cm.sent_at_ms, cm.seq) <= (?3, ?4))
        , &.{ .{ .text = peer }, .{ .integer = @intCast(through.at_ms) }, .{ .integer = @intCast(through.seq) } }) != 0;
    }

    /// The oldest message kept in this conversation.
    pub fn oldest(self: *const Store, scope: *const Scope, peer: []const u8) Error!?Cursor {
        const Rows = struct {
            value: ?Cursor = null,
            failed: ?anyerror = null,
            fn append(rows: *@This(), row: sql.Row) !void {
                rows.value = .{ .id = try .init(optionalText(row.value(0)) orelse return error.InvalidRow), .at_ms = integer(row.value(1)) };
            }
        };
        var rows: Rows = .{};
        const outcome = self.db.query("SELECT message_id, sent_at_ms FROM conversation_messages WHERE scope = ? AND peer_id = ? ORDER BY sent_at_ms, seq LIMIT 1", &.{ .{ .blob = scope }, .{ .text = peer } }, .{ .context = &rows, .receive_fn = receiveRows(Rows) });
        if (outcome != .ok) return queryFailure(outcome);
        if (rows.failed != null) return error.Rejected;
        return rows.value;
    }

    /// The conversation's revision, or none when it is not kept.
    pub fn conversationRevision(self: *const Store, scope: *const Scope, peer: []const u8) Error!?u64 {
        const Rows = struct {
            value: ?u64 = null,
            failed: ?anyerror = null,
            fn append(rows: *@This(), row: sql.Row) !void {
                rows.value = integer(row.value(0));
            }
        };
        var rows: Rows = .{};
        const outcome = self.db.query("SELECT revision FROM conversations WHERE scope = ? AND peer_id = ?", &.{ .{ .blob = scope }, .{ .text = peer } }, .{ .context = &rows, .receive_fn = receiveRows(Rows) });
        if (outcome != .ok) return queryFailure(outcome);
        return rows.value;
    }

    /// One page of a conversation, newest last. A page holds at least one
    /// message and stays within `page_text_bytes` of text after that.
    pub fn page(self: *const Store, arena: std.mem.Allocator, scope: *const Scope, peer: []const u8, request: PageRequest) Error!Page {
        const sync = (try self.readState(scope)) orelse return .{ .messages = &.{}, .revision = 0, .complete = false };
        const row_revision = try self.conversationRevision(scope, peer);
        const watched = @max(row_revision orelse 0, sync.reset_revision);
        if (request == .changes and request.changes < sync.reset_revision) return .{ .messages = &.{}, .revision = watched, .complete = false };
        const scope_value: sql.Value = .{ .blob = scope };
        const peer_value: sql.Value = .{ .text = peer };
        const window = "sum(length(CAST(m.body AS BLOB))) OVER (ORDER BY ";
        const from =
            \\ AS running, length(CAST(m.body AS BLOB)) AS size
            \\FROM conversation_messages cm JOIN messages m ON m.scope = cm.scope AND m.message_id = cm.message_id
            \\WHERE cm.scope = ?1 AND cm.peer_id = ?2
        ;
        const backwards = "cm.sent_at_ms DESC, cm.seq DESC";
        const forwards = "m.revision, cm.sent_at_ms, cm.seq";
        var rows: PageRows = .{ .a = arena };
        const outcome = switch (request) {
            .latest => self.db.query("SELECT * FROM (SELECT " ++ message_columns ++ ", " ++ window ++ backwards ++ " ROWS UNBOUNDED PRECEDING)" ++ from ++
                " ORDER BY " ++ backwards ++ " LIMIT ?3) WHERE running - size < ?4", &.{ scope_value, peer_value, .{ .integer = page_messages }, .{ .integer = page_text_bytes } }, rows.receiver()),
            .before => |anchor| self.db.query("SELECT * FROM (SELECT " ++ message_columns ++ ", " ++ window ++ backwards ++ " ROWS UNBOUNDED PRECEDING)" ++ from ++
                " AND (cm.sent_at_ms, cm.seq) < (?5, ?6) ORDER BY " ++ backwards ++ " LIMIT ?3) WHERE running - size < ?4", &.{ scope_value, peer_value, .{ .integer = page_messages }, .{ .integer = page_text_bytes }, .{ .integer = @intCast(anchor.at_ms) }, .{ .integer = @intCast(anchor.seq) } }, rows.receiver()),
            .changes => |since| self.db.query("SELECT * FROM (SELECT " ++ message_columns ++ ", " ++ window ++ forwards ++ " ROWS UNBOUNDED PRECEDING)" ++ from ++
                " AND m.revision > ?5 ORDER BY " ++ forwards ++ " LIMIT ?3) WHERE running - size < ?4", &.{ scope_value, peer_value, .{ .integer = page_messages }, .{ .integer = page_text_bytes }, .{ .integer = @intCast(since) } }, rows.receiver()),
        };
        if (outcome != .ok) return queryFailure(outcome);
        if (rows.failed) |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Rejected;
        var messages = rows.items.items;
        const history_open = !sync.history_complete and !(try self.historyComplete(scope, peer));
        switch (request) {
            .latest, .before => {
                std.mem.reverse(Stored, messages);
                const earlier = if (messages.len == 0) false else try self.count(scope,
                    \\SELECT EXISTS(SELECT 1 FROM conversation_messages WHERE scope = ?1 AND peer_id = ?2 AND (sent_at_ms, seq) < (?3, ?4))
                , &.{ peer_value, .{ .integer = @intCast(messages[0].order.at_ms) }, .{ .integer = @intCast(messages[0].order.seq) } }) != 0;
                return .{ .messages = messages, .revision = watched, .earlier = earlier, .history_open = history_open };
            },
            .changes => |since| {
                if (messages.len == 0) return .{ .messages = messages, .revision = @max(watched, since), .history_open = history_open };
                const last = messages[messages.len - 1];
                const more = try self.count(scope,
                    \\SELECT EXISTS(SELECT 1 FROM conversation_messages cm JOIN messages m ON m.scope = cm.scope AND m.message_id = cm.message_id
                    \\  WHERE cm.scope = ?1 AND cm.peer_id = ?2 AND (m.revision, cm.sent_at_ms, cm.seq) > (?3, ?4, ?5))
                , &.{ peer_value, .{ .integer = @intCast(last.revision) }, .{ .integer = @intCast(last.order.at_ms) }, .{ .integer = @intCast(last.order.seq) } }) != 0;
                if (!more) return .{ .messages = messages, .revision = @max(watched, last.revision), .history_open = history_open };
                // More follows: only whole revisions are in, so the reader
                // can go on from the last one.
                var end = messages.len;
                while (end > 0 and messages[end - 1].revision == last.revision) end -= 1;
                if (end == 0) return .{ .messages = &.{}, .revision = watched, .complete = false };
                messages = messages[0..end];
                return .{ .messages = messages, .revision = messages[end - 1].revision, .history_open = history_open };
            },
        }
    }

    fn historyComplete(self: *const Store, scope: *const Scope, peer: []const u8) Error!bool {
        return try self.count(scope, "SELECT coalesce((SELECT history_complete FROM conversations WHERE scope = ?1 AND peer_id = ?2), 0)", &.{.{ .text = peer }}) != 0;
    }

    const PageRows = struct {
        a: std.mem.Allocator,
        items: std.ArrayList(Stored) = .empty,
        failed: ?anyerror = null,

        fn receiver(rows: *PageRows) sql.RowReceiver {
            return .{ .context = rows, .receive_fn = receiveRows(PageRows) };
        }

        fn append(rows: *PageRows, row: sql.Row) !void {
            const id: inbox.Id = try .init(optionalText(row.value(0)) orelse return error.InvalidRow);
            const order: Order = .{ .at_ms = integer(row.value(1)), .seq = integer(row.value(2)) };
            try rows.items.append(rows.a, .{
                .id = id,
                .order = order,
                .revision = integer(row.value(3)),
                .unread = integer(row.value(4)) != 0,
                .parser_version = @intCast(@min(integer(row.value(7)), std.math.maxInt(u32))),
                .content = decodeContent(rows.a, row, id, order.at_ms) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => .{ .unusable = .invalid },
                },
            });
        }

        fn decodeContent(a: std.mem.Allocator, row: sql.Row, id: inbox.Id, sent_at_ms: u64) !Stored.Content {
            if (integer(row.value(5)) == 0) {
                const reason = optionalText(row.value(6)) orelse return error.InvalidRow;
                return .{ .unusable = std.meta.stringToEnum(inbox.UnusableReason, reason) orelse .invalid };
            }
            const direction = std.meta.stringToEnum(inbox.Direction, optionalText(row.value(8)) orelse return error.InvalidRow) orelse return error.InvalidRow;
            const from = try std.json.parseFromSliceLeaky(inbox.Peer, a, optionalText(row.value(9)) orelse return error.InvalidRow, .{});
            const recipients = try decodeRecipients(a, optionalText(row.value(13)) orelse return error.InvalidRow, optionalText(row.value(14)) orelse return error.InvalidRow);
            const task_ids = try std.json.parseFromSliceLeaky([]inbox.Id, a, optionalText(row.value(15)) orelse return error.InvalidRow, .{});
            return .{ .message = .{
                .id = id,
                .sent_at_ms = sent_at_ms,
                .direction = direction,
                .from = from,
                .recipients = recipients,
                .text = try a.dupe(u8, optionalText(row.value(10)) orelse ""),
                .truncated = integer(row.value(11)) != 0,
                .task_ids = task_ids,
                .read_state = if (integer(row.value(4)) != 0) .unread else .read,
                .from_agent = if (optionalText(row.value(12))) |agent| inbox.Name.truncated(inbox.utf8Whole(agent)) else null,
                .conversations = &.{},
            } };
        }
    };
};

fn holds(ids: []const inbox.Id, id: []const u8) bool {
    for (ids) |*candidate| if (candidate.eql(id)) return true;
    return false;
}

fn peerIn(peers: []const inbox.Peer, member: []const u8) PeerJson {
    for (peers) |*peer| if (peer.id.eql(member))
        return .{ .id = member, .name = peer.name.slice(), .username = if (peer.username) |*name| name.slice() else null };
    return .{ .id = member, .name = null, .username = null };
}

fn addPeer(arena: std.mem.Allocator, peers: *std.ArrayList(PeerJson), peer: PeerJson) !void {
    for (peers.items) |*seen| if (std.mem.eql(u8, seen.id, peer.id)) {
        if (peer.name != null) seen.* = peer;
        return;
    };
    try peers.append(arena, peer);
}

fn rowOf(arena: std.mem.Allocator, entry: *const inbox.Entry, confirmed: []const inbox.Id) !RowJson {
    switch (entry.*) {
        .message => |*message| {
            // A confirmed stranger's message under the user's direction is
            // kept as an invalid row.
            if (message.direction != .in and holds(confirmed, message.id.slice())) return unusableRow(entry.id().?, message.sent_at_ms, .invalid, message.read_state);
            const peers = try arena.alloc(inbox.Peer, message.recipients.len);
            for (message.recipients, peers) |recipient, *peer| peer.* = recipient.peer;
            const texts = try arena.alloc([]const u8, message.task_ids.len);
            for (message.task_ids, texts) |*id, *text| text.* = id.slice();
            return .{
                .id = message.id.slice(),
                .at = message.sent_at_ms,
                .usable = 1,
                .reason = null,
                .direction = @tagName(message.direction),
                .sender = try std.json.Stringify.valueAlloc(arena, message.from, .{}),
                .body = message.text,
                .truncated = @intFromBool(message.truncated),
                .agent = if (message.from_agent) |*agent| agent.slice() else null,
                .recipients = try std.json.Stringify.valueAlloc(arena, peers, .{}),
                .receipts = try encodeReceipts(arena, message.recipients),
                .unread = @intFromBool(message.read_state == .unread),
                .read = @tagName(message.read_state),
                .related = try std.json.Stringify.valueAlloc(arena, texts, .{}),
            };
        },
        .unusable => |*unusable| return unusableRow(unusable.id.slice(), unusable.sent_at_ms, unusable.reason, unusable.read_state),
        .unidentified => unreachable,
    }
}

fn unusableRow(id: []const u8, at: u64, reason: inbox.UnusableReason, read_state: inbox.ReadState) RowJson {
    return .{
        .id = id,
        .at = at,
        .usable = 0,
        .reason = @tagName(reason),
        .direction = null,
        .sender = null,
        .body = "",
        .truncated = 0,
        .agent = null,
        .recipients = "[]",
        .receipts = "{}",
        .unread = @intFromBool(read_state == .unread),
        .read = @tagName(read_state),
        .related = "[]",
    };
}

// ---------------------------------------------------------------------------
// Tests: a real SQLite database, in memory or in a temporary directory.

const testing = std.testing;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    database: *sqlite.Database,
    store: Store,
    scope: Scope = @splat('a'),
    me: inbox.Id,

    fn init() !Fixture {
        const database = try sqlite.Database.create(testing.io, testing.allocator, .memory, &migrations);
        return .{ .arena = .init(testing.allocator), .database = database, .store = .{ .db = database.capability() }, .me = try .init("me-id") };
    }
    fn deinit(self: *Fixture) void {
        self.database.destroy() catch unreachable;
        self.arena.deinit();
    }
    fn a(self: *Fixture) std.mem.Allocator {
        return self.arena.allocator();
    }
    fn peer(id: []const u8) inbox.Peer {
        return .{ .id = inbox.Id.init(id) catch unreachable, .name = .truncated(id) };
    }
    fn message(self: *Fixture, id: []const u8, at: u64, direction: inbox.Direction, other: []const u8, text: []const u8, read: inbox.ReadState) inbox.Entry {
        const from = if (direction == .in) peer(other) else peer("me-id");
        const recipients = self.a().dupe(inbox.Recipient, if (direction == .in) &.{} else &.{.{ .peer = peer(other), .read = false, .read_at_ms = null }}) catch unreachable;
        return .{ .message = .{
            .id = inbox.Id.init(id) catch unreachable,
            .sent_at_ms = at,
            .direction = direction,
            .from = from,
            .recipients = recipients,
            .text = text,
            .task_ids = &.{},
            .read_state = read,
            .conversations = inbox.conversationPeers(self.a(), direction, from, recipients) catch unreachable,
        } };
    }
    fn commit(self: *Fixture, source: Source, r0: u64, entries: []const inbox.Entry) !CommitResult {
        return self.store.commit(self.a(), &self.scope, .{ .r0 = r0, .me = self.me, .source = source, .entries = entries });
    }
    fn revision(self: *Fixture) !u64 {
        return (try self.store.state(&self.scope, 0)).revision;
    }
    fn latest(self: *Fixture, member: []const u8) !Page {
        return self.store.page(self.a(), &self.scope, member, .latest);
    }
};

test "inbox cache: a forward sync commits in order, moves its cursors and lists each conversation once" {
    var f = try Fixture.init();
    defer f.deinit();
    const entries = [_]inbox.Entry{
        f.message("1", 10, .in, "ann", "hi", .unread),
        f.message("2", 20, .out, "ann", "yes", .unknown),
        f.message("3", 30, .out, "bob", "and you", .unknown),
        .unidentified,
    };
    const result = (try f.commit(.forward, 0, &entries)).committed;
    try testing.expectEqual(@as(usize, 3), result.stored);
    try testing.expect(result.received);
    const sync = try f.store.state(&f.scope, 0);
    try testing.expectEqualStrings("3", sync.head.?.id.slice());
    try testing.expectEqualStrings("1", sync.tail.?.id.slice());
    const list = try f.store.list(f.a(), &f.scope, 200);
    try testing.expectEqual(@as(usize, 2), list.total);
    try testing.expectEqualStrings("bob", list.summaries[0].peer.id.slice());
    try testing.expectEqualStrings("and you", list.summaries[0].preview.slice());
    try testing.expectEqualStrings("ann", list.summaries[1].peer.id.slice());
    const page = try f.latest("ann");
    try testing.expectEqual(@as(usize, 2), page.messages.len);
    try testing.expectEqualStrings("1", page.messages[0].id.slice());
    try testing.expect(page.messages[0].unread);
    try testing.expectEqualStrings("yes", page.messages[1].content.message.text);
    try testing.expect(!page.earlier);
    // The same observation again changes no message.
    const before = try f.revision();
    _ = try f.commit(.forward, before, entries[0..2]);
    for ((try f.latest("ann")).messages) |stored| try testing.expect(stored.revision <= before);
}

test "inbox cache: a later observation wins; read always, unread only for a row unchanged since the request" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.commit(.forward, 0, &.{f.message("1", 10, .in, "ann", "first", .unread)});
    const r0 = try f.revision();
    // Read since: taken at once.
    _ = try f.commit(.{ .peer = "ann" }, r0, &.{f.message("1", 10, .in, "ann", "edited", .read)});
    var page = try f.latest("ann");
    try testing.expect(!page.messages[0].unread);
    try testing.expectEqualStrings("edited", page.messages[0].content.message.text);
    // An older observation saying unread cannot undo a newer read.
    _ = try f.commit(.{ .peer = "ann" }, r0, &.{f.message("1", 10, .in, "ann", "edited", .unread)});
    try testing.expect(!(try f.latest("ann")).messages[0].unread);
    // One made after it can.
    _ = try f.commit(.{ .peer = "ann" }, try f.revision(), &.{f.message("1", 10, .in, "ann", "edited", .unread)});
    try testing.expect((try f.latest("ann")).messages[0].unread);
    // An observation that cannot read it keeps the readable row; one with
    // the key replaces it.
    const invalid: inbox.Entry = .{ .unusable = .{ .id = try .init("1"), .sent_at_ms = 10, .reason = .invalid, .read_state = .read, .conversations = &.{Fixture.peer("ann")} } };
    _ = try f.commit(.{ .peer = "ann" }, try f.revision(), &.{invalid});
    page = try f.latest("ann");
    try testing.expectEqualStrings("edited", page.messages[0].content.message.text);
    try testing.expect(!page.messages[0].unread);
    var credential = invalid;
    credential.unusable.reason = .credential;
    _ = try f.commit(.{ .peer = "ann" }, try f.revision(), &.{credential});
    page = try f.latest("ann");
    try testing.expectEqual(inbox.UnusableReason.credential, page.messages[0].content.unusable);
}

test "inbox cache: read receipts only grow" {
    var f = try Fixture.init();
    defer f.deinit();
    var sent = f.message("1", 10, .out, "ann", "hi", .unknown);
    _ = try f.commit(.forward, 0, &.{sent});
    sent.message.recipients = &.{.{ .peer = Fixture.peer("ann"), .read = true, .read_at_ms = 15 }};
    _ = try f.commit(.{ .peer = "ann" }, try f.revision(), &.{sent});
    sent.message.recipients = &.{.{ .peer = Fixture.peer("ann"), .read = false, .read_at_ms = null }};
    _ = try f.commit(.{ .peer = "ann" }, try f.revision(), &.{sent});
    const recipient = (try f.latest("ann")).messages[0].content.message.recipients[0];
    try testing.expect(recipient.read);
    try testing.expectEqual(@as(?u64, 15), recipient.read_at_ms);
}

const first_uuid = "b59384c0-77e2-4d8d-8cd3-524fcf082209";
const second_uuid = "316fdbb9-39c6-45cc-bb32-997ecae0e3a1";

fn recipientWithReceipt(id: []const u8, at: ?u64) inbox.Recipient {
    return .{ .peer = Fixture.peer(id), .read = at != null, .read_at_ms = at };
}

fn groupMessage(arena: std.mem.Allocator, recipients: []const inbox.Recipient) !inbox.Entry {
    const from = Fixture.peer("me-id");
    return .{ .message = .{
        .id = try .init("group"),
        .sent_at_ms = 10,
        .direction = .out,
        .from = from,
        .recipients = recipients,
        .text = "hi both",
        .task_ids = &.{},
        .conversations = try inbox.conversationPeers(arena, .out, from, recipients),
    } };
}

fn expectGroupReceipts(page: Page, expected: []const inbox.Recipient) !void {
    try testing.expectEqual(1, page.messages.len);
    try testing.expect(page.messages[0].content == .message);
    const actual = page.messages[0].content.message.recipients;
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |*want, *got| {
        try testing.expectEqualStrings(want.peer.id.slice(), got.peer.id.slice());
        try testing.expectEqual(want.read, got.read);
        try testing.expectEqual(want.read_at_ms, got.read_at_ms);
    }
}

fn checkGroupReceipts(recipients: []const inbox.Recipient) !void {
    var f = try Fixture.init();
    defer f.deinit();
    const sent = try groupMessage(f.a(), recipients);
    _ = try f.commit(.forward, 0, &.{sent});
    try expectGroupReceipts(try f.latest(recipients[0].peer.id.slice()), recipients);
}

test "inbox cache: two UUID recipients keep their own read times" {
    try checkGroupReceipts(&.{ recipientWithReceipt(first_uuid, 15), recipientWithReceipt(second_uuid, 23) });
}

test "inbox cache: a single read receipt belongs to the UUID recipient who read" {
    try checkGroupReceipts(&.{ recipientWithReceipt(first_uuid, 15), recipientWithReceipt(second_uuid, null) });
}

test "inbox cache: a read receipt survives different recipient ID lengths" {
    try checkGroupReceipts(&.{ recipientWithReceipt("ann", 15), recipientWithReceipt(second_uuid, null) });
}

test "inbox cache: a member page writes nothing newer than head and registers every entry under the member" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.commit(.forward, 0, &.{ f.message("h", 100, .in, "ann", "head", .read), f.message("x", 100, .in, "ann", "same ms, kept", .read) });
    const result = (try f.commit(.{ .peer = "carol" }, try f.revision(), &.{
        f.message("old", 50, .in, "carol", "before the range", .read),
        f.message("x", 100, .in, "carol", "same ms, kept", .read),
        f.message("y", 100, .in, "carol", "same ms, new", .read),
        f.message("z", 150, .in, "carol", "after head", .read),
    })).committed;
    try testing.expect(result.ahead);
    try testing.expectEqual(@as(usize, 2), result.stored);
    const page = try f.latest("carol");
    try testing.expectEqual(@as(usize, 2), page.messages.len);
    try testing.expectEqualStrings("old", page.messages[0].id.slice());
    try testing.expectEqualStrings("x", page.messages[1].id.slice());
    // Before any forward sync, a member page writes nothing at all.
    var empty = try Fixture.init();
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), (try empty.commit(.{ .peer = "carol" }, 0, &.{empty.message("old", 50, .in, "carol", "x", .read)})).committed.stored);
}

test "inbox cache: a rebuild empties the scope and drops what was asked before it; a new store starts above the floor" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.commit(.forward, 0, &.{f.message("1", 10, .in, "ann", "hi", .unread)});
    const before = try f.revision();
    try f.store.rebuild(&f.scope);
    const sync = try f.store.state(&f.scope, 0);
    try testing.expect(sync.head == null and sync.tail == null and !sync.history_complete);
    try testing.expect(sync.reset_revision > before);
    try testing.expect(try f.commit(.forward, before, &.{f.message("2", 20, .in, "ann", "late", .unread)}) == .stale);
    try testing.expectEqual(@as(usize, 0), (try f.store.list(f.a(), &f.scope, 200)).total);
    const changes = try f.store.page(f.a(), &f.scope, "ann", .{ .changes = before });
    try testing.expect(!changes.complete);

    var fresh = try Fixture.init();
    defer fresh.deinit();
    // Listing a new store creates nothing: the first write still starts
    // above the floor.
    const listed = try fresh.store.list(fresh.a(), &fresh.scope, 200);
    try testing.expect(listed.state.head == null and listed.total == 0);
    const started = try fresh.store.state(&fresh.scope, 41);
    try testing.expectEqual(@as(u64, 42), started.revision);
    try testing.expectEqual(@as(u64, 42), started.reset_revision);
    try testing.expect(!(try fresh.store.page(fresh.a(), &fresh.scope, "ann", .{ .changes = 41 })).complete);
}

test "inbox cache: the user's messages under another sender wait for the identity; confirmed ones are kept as invalid" {
    var f = try Fixture.init();
    defer f.deinit();
    var stranger = f.message("s", 10, .out, "ann", "who sent this", .unknown);
    stranger.message.from = Fixture.peer("someone-else");
    const mismatch = (try f.commit(.forward, 0, &.{ f.message("1", 5, .in, "ann", "hi", .read), stranger })).mismatch;
    try testing.expectEqual(@as(usize, 1), mismatch.len);
    try testing.expectEqualStrings("s", mismatch[0].slice());
    try testing.expect((try f.store.state(&f.scope, 0)).head == null);
    const confirmed = [_]inbox.Id{try .init("s")};
    _ = try f.store.commit(f.a(), &f.scope, .{ .r0 = try f.revision(), .me = f.me, .confirmed = &confirmed, .source = .forward, .entries = &.{ f.message("1", 5, .in, "ann", "hi", .read), stranger } });
    const page = try f.latest("ann");
    try testing.expectEqual(@as(usize, 2), page.messages.len);
    try testing.expectEqual(inbox.UnusableReason.invalid, page.messages[1].content.unusable);
}

test "inbox cache: the user's read and the count's clearing touch only what they may" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.commit(.forward, 0, &.{
        f.message("1", 10, .in, "ann", "one", .unread),
        f.message("2", 20, .in, "ann", "two", .unread),
        f.message("3", 30, .in, "bob", "three", .unread),
    });
    const through = (try f.store.locate(&f.scope, "ann", "1")).?;
    try testing.expect(try f.store.unreadThrough(&f.scope, "ann", through));
    try f.store.markRead(&f.scope, "ann", through);
    var page = try f.latest("ann");
    try testing.expect(!page.messages[0].unread and page.messages[1].unread);
    try testing.expect(!(try f.store.unreadThrough(&f.scope, "ann", through)));
    // The count was asked for before message 4 arrived: 4 stays unread, and
    // Bob, still counted, keeps his.
    const r0 = try f.revision();
    _ = try f.commit(.forward, r0, &.{f.message("4", 40, .in, "ann", "four", .unread)});
    try f.store.clearUnread(f.a(), &f.scope, &.{"bob"}, r0);
    page = try f.latest("ann");
    try testing.expect(!page.messages[1].unread);
    try testing.expect(page.messages[2].unread);
    try testing.expect((try f.latest("bob")).messages[0].unread);
}

test "inbox cache: a read event marks what the user received read and gives a member their receipt; nothing to change moves nothing" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.commit(.forward, 0, &.{
        f.message("1", 10, .in, "ann", "one", .unread),
        f.message("2", 20, .in, "ann", "two", .unread),
        f.message("3", 30, .out, "ann", "three", .unknown),
    });
    const conversation = (try f.store.conversationRevision(&f.scope, "ann")).?;
    // Read elsewhere: only the ids named, and only what the user received.
    try f.store.readByUser(f.a(), &f.scope, &.{ "2", "3", "unknown" });
    var page = try f.latest("ann");
    try testing.expect(page.messages[0].unread and !page.messages[1].unread);
    const after_user = try f.revision();
    try testing.expect((try f.store.conversationRevision(&f.scope, "ann")).? > conversation);
    try f.store.readByUser(f.a(), &f.scope, &.{"2"});
    try testing.expectEqual(after_user, try f.revision());
    // Ann read what the user sent: a receipt, kept when told again without a time.
    try f.store.readByMember(f.a(), &f.scope, "ann", 35, &.{"3"});
    page = try f.latest("ann");
    try testing.expect(page.messages[2].content.message.recipients[0].read);
    try testing.expectEqual(@as(?u64, 35), page.messages[2].content.message.recipients[0].read_at_ms);
    const after_member = try f.revision();
    try f.store.readByMember(f.a(), &f.scope, "ann", null, &.{"3"});
    try f.store.readByMember(f.a(), &f.scope, "ann", 35, &.{"3"});
    try testing.expectEqual(after_member, try f.revision());
    try testing.expectEqual(@as(?u64, 35), (try f.latest("ann")).messages[2].content.message.recipients[0].read_at_ms);
}

test "inbox cache: undecodable message content only invalidates its own row" {
    var f = try Fixture.init();
    defer f.deinit();
    const result = try f.commit(.forward, 0, &.{
        f.message("first", 10, .in, "ann", "before", .read),
        f.message("sender", 20, .in, "ann", "bad sender", .unread),
        f.message("recipients", 30, .in, "ann", "bad recipients", .unread),
        f.message("read_receipts", 40, .in, "ann", "bad receipts", .unread),
        f.message("related_ids", 50, .in, "ann", "bad task IDs", .unread),
        f.message("last", 60, .in, "ann", "after", .read),
    });
    const columns = .{ "sender", "recipients", "read_receipts", "related_ids" };
    const bad_json = "{\"ann\":{},\"ann\":{}}";
    inline for (columns) |column| {
        try testing.expect(f.store.db.mutate(&.{.{ .statement = .{
            .sql = "UPDATE messages SET " ++ column ++ " = ? WHERE message_id = ?",
            .params = &.{ .{ .text = bad_json }, .{ .text = column } },
        }, .expected_changes = .{ .exactly = 1 } }}) == .committed);
    }
    const messages = (try f.latest("ann")).messages;
    try testing.expectEqual(6, messages.len);
    try testing.expectEqualStrings("before", messages[0].content.message.text);
    inline for (columns, 1..) |column, index| {
        const stored = messages[index];
        try testing.expectEqualStrings(column, stored.id.slice());
        try testing.expectEqual(inbox.UnusableReason.invalid, stored.content.unusable);
        try testing.expectEqual((index + 1) * 10, stored.order.at_ms);
        try testing.expectEqual(result.committed.revision, stored.revision);
        try testing.expect(stored.unread);
    }
    try testing.expectEqualStrings("after", messages[5].content.message.text);
}

test "inbox cache: a page keeps to its size and text budget; changes go on from whole revisions" {
    var f = try Fixture.init();
    defer f.deinit();
    var entries: [60]inbox.Entry = undefined;
    for (&entries, 0..) |*entry, index| entry.* = f.message(try std.fmt.allocPrint(f.a(), "m{d}", .{index}), 100 + index, .in, "ann", "short", .read);
    _ = try f.commit(.forward, 0, &entries);
    const latest = try f.latest("ann");
    try testing.expectEqual(@as(usize, page_messages), latest.messages.len);
    try testing.expectEqualStrings("m59", latest.messages[latest.messages.len - 1].id.slice());
    try testing.expect(latest.earlier);
    const earlier = try f.store.page(f.a(), &f.scope, "ann", .{ .before = latest.messages[0].order });
    try testing.expectEqual(@as(usize, 10), earlier.messages.len);
    try testing.expect(!earlier.earlier);

    // Large texts: at least one, then within the budget.
    const big = try f.a().alloc(u8, 300 * 1024);
    @memset(big, 'x');
    _ = try f.commit(.forward, try f.revision(), &.{ f.message("b1", 200, .in, "cy", big, .read), f.message("b2", 201, .in, "cy", big, .read), f.message("b3", 202, .in, "cy", big, .read) });
    const heavy = try f.latest("cy");
    try testing.expectEqual(@as(usize, 2), heavy.messages.len);
    try testing.expect(heavy.earlier);

    // Changes since a revision come back in whole revisions, then the
    // conversation's own revision once nothing is left.
    const since = try f.revision();
    for (0..3) |round| {
        var changed: [20]inbox.Entry = undefined;
        for (&changed, 0..) |*entry, index| {
            const n = round * 20 + index;
            entry.* = f.message(try std.fmt.allocPrint(f.a(), "m{d}", .{n}), 100 + n, .in, "ann", try std.fmt.allocPrint(f.a(), "edit {d}", .{round}), .read);
        }
        _ = try f.commit(.{ .peer = "ann" }, try f.revision(), &changed);
    }
    var cursor = since;
    var seen: usize = 0;
    var reads: usize = 0;
    const watched = (try f.store.conversationRevision(&f.scope, "ann")).?;
    while (cursor < watched) : (reads += 1) {
        const changes = try f.store.page(f.a(), &f.scope, "ann", .{ .changes = cursor });
        try testing.expect(changes.complete);
        try testing.expect(changes.revision > cursor);
        seen += changes.messages.len;
        cursor = changes.revision;
    }
    try testing.expectEqual(@as(usize, 60), seen);
    try testing.expect(reads >= 2);
}

test "inbox cache: a merged migration never changes" {
    // Name and SHA-256 of the SQL, one line each; a new migration appends its
    // own. A cache that ran another text is thrown away and fetched again.
    const merged = [_]struct { []const u8, []const u8 }{
        .{ "message_cache", "a5a67059185a0d1b36f6e6592f40985aef4c74ee9e5620f2b3b719afacfbc2a9" },
        .{ "rebuild_receipt_keys", "2bcf2c342bd445e715fe802bce228b0143649122d85bb231ce53ede30b1fbae1" },
    };
    try testing.expectEqual(merged.len, migrations.len);
    for (migrations, merged) |migration, expected| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(migration.sql, &digest, .{});
        try testing.expectEqualStrings(expected[0], migration.name);
        try testing.expectEqualStrings(expected[1], &std.fmt.bytesToHex(digest, .lower));
    }
}

test "inbox cache: upgrading v1 rebuilds each scope and preserves the connection owner" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try temp.dir.realPathFileAlloc(testing.io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, inbox.cache_database_name });
    const scopes = [_]Scope{ @splat('a'), @splat('b') };
    const recipients = [_]inbox.Recipient{ recipientWithReceipt(first_uuid, 15), recipientWithReceipt(second_uuid, 23) };
    const sent = try groupMessage(a, &recipients);
    const me = sent.message.from.id;
    var revisions: [scopes.len]u64 = undefined;
    {
        const v1 = try sqlite.Database.create(testing.io, testing.allocator, .{ .file = path }, migrations[0..1]);
        defer v1.destroy() catch unreachable;
        const store: Store = .{ .db = v1.capability() };
        try store.rememberOwner("connection", me);
        for (&scopes, &revisions) |*scope, *revision| {
            const result = try store.commit(a, scope, .{ .r0 = 0, .me = me, .source = .forward, .entries = &.{sent}, .history_complete = true });
            revision.* = result.committed.revision;
        }
        const duplicate_receipts = "{\"" ++ second_uuid ++ "\":{\"at\":15},\"" ++ second_uuid ++ "\":{\"at\":23}}";
        try testing.expect(store.db.mutate(&.{.{ .statement = .{
            .sql = "UPDATE messages SET read_receipts = ?",
            .params = &.{.{ .text = duplicate_receipts }},
        }, .expected_changes = .{ .exactly = scopes.len } }}) == .committed);
    }

    const opened = open(testing.io, testing.allocator, path, null).?;
    defer opened.database.destroy() catch unreachable;
    try testing.expectEqual(Storage.persistent, opened.storage);
    try testing.expectEqual(migrations.len, opened.database.schemaVersion());
    const store: Store = .{ .db = opened.database.capability() };
    try testing.expectEqualStrings(me.slice(), (try store.knownOwner("connection")).?.slice());
    for (&scopes, revisions) |*scope, previous| {
        const sync = (try store.readState(scope)).?;
        try testing.expect(sync.head == null and sync.tail == null and !sync.history_complete);
        try testing.expectEqual(previous + 1, sync.revision);
        try testing.expectEqual(sync.revision, sync.reset_revision);
        inline for (.{ "conversation_messages", "conversations", "messages" }) |table| {
            try testing.expectEqual(0, try store.count(scope, "SELECT count(*) FROM " ++ table ++ " WHERE scope = ?1", &.{}));
        }
        _ = try store.commit(a, scope, .{ .r0 = sync.revision, .me = me, .source = .forward, .entries = &.{sent} });
        try expectGroupReceipts(try store.page(a, scope, first_uuid, .latest), &recipients);
    }
}

test "inbox cache: a damaged file is set aside with its write-ahead files; a newer client's file is left alone" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const dir = try temp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, inbox.cache_database_name });
    defer testing.allocator.free(path);
    {
        const file = try temp.dir.createFile(testing.io, inbox.cache_database_name, .{});
        try file.writeStreamingAll(testing.io, "not a database at all, only garbage bytes " ** 64);
        file.close(testing.io);
        const wal = try temp.dir.createFile(testing.io, inbox.cache_database_name ++ "-wal", .{});
        try wal.writeStreamingAll(testing.io, "stale wal");
        wal.close(testing.io);
    }
    {
        var records: log.testing.Records = .{ .only = .@"storage.open_failed" };
        const opened = open(testing.io, testing.allocator, path, records.sink()).?;
        defer opened.database.destroy() catch unreachable;
        try records.expect(0, .@"storage.open_failed", .@"error", .{ .store = "inbox", .@"error" = "Corrupt", .origin = "unknown" });
        try testing.expectEqual(1, records.count);
        try testing.expectEqual(Storage.persistent, opened.storage);
    }
    _ = try temp.dir.statFile(testing.io, inbox.cache_database_name ++ ".quarantine", .{});
    // The stale write-ahead file never meets the new database.
    if (temp.dir.readFileAlloc(testing.io, inbox.cache_database_name ++ "-wal", testing.allocator, .limited(64))) |left| {
        defer testing.allocator.free(left);
        try testing.expect(!std.mem.eql(u8, left, "stale wal"));
    } else |_| {}
    // Setting aside moves the write-ahead files before the main file.
    for ([_][]const u8{ "-wal", "-shm", "" }) |suffix| {
        const name = try std.mem.concat(testing.allocator, u8, &.{ "set-aside.sqlite", suffix });
        defer testing.allocator.free(name);
        const file = try temp.dir.createFile(testing.io, name, .{});
        try file.writeStreamingAll(testing.io, suffix);
        file.close(testing.io);
    }
    const aside = try std.fs.path.join(testing.allocator, &.{ dir, "set-aside.sqlite" });
    defer testing.allocator.free(aside);
    try quarantine(testing.io, testing.allocator, aside);
    for ([_][]const u8{ ".quarantine-wal", ".quarantine-shm", ".quarantine" }) |suffix| {
        const name = try std.mem.concat(testing.allocator, u8, &.{ "set-aside.sqlite", suffix });
        defer testing.allocator.free(name);
        _ = try temp.dir.statFile(testing.io, name, .{});
    }
    try testing.expectError(error.FileNotFound, temp.dir.statFile(testing.io, "set-aside.sqlite-wal", .{}));

    // A file written by a newer client: kept as it is; this run is in memory.
    try temp.dir.deleteFile(testing.io, inbox.cache_database_name);
    const newer = migrations ++ [_]sql.Migration{.{ .version = migrations.len + 1, .name = "future", .sql = "CREATE TABLE future (x INTEGER) STRICT;" }};
    (try sqlite.Database.create(testing.io, testing.allocator, .{ .file = path }, &newer)).destroy() catch unreachable;
    const before = try temp.dir.statFile(testing.io, inbox.cache_database_name, .{});
    {
        var records: log.testing.Records = .{ .only = .@"storage.open_failed" };
        const opened = open(testing.io, testing.allocator, path, records.sink()).?;
        defer opened.database.destroy() catch unreachable;
        try records.expect(0, .@"storage.open_failed", .@"error", .{ .store = "inbox", .@"error" = "VersionUnknown", .origin = "user" });
        try testing.expectEqual(1, records.count);
        try testing.expectEqual(Storage.temporary, opened.storage);
    }
    const after = try temp.dir.statFile(testing.io, inbox.cache_database_name, .{});
    try testing.expectEqual(before.size, after.size);
}
