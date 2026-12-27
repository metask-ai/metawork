//! What a Task keeps of the saved session it shares with other products: an
//! AgentCore session in the shared sessions directory, which MetaCodes reads
//! and continues too (docs/product-architecture.md, "共享会话").
//!
//! Durable facts only. Whether another product has the session open is asked
//! each time and never kept, and nothing here opens or deletes a session.

const std = @import("std");
const checkpoint_record = @import("product_task_checkpoint_record");

pub const SessionId = checkpoint_record.SessionId;
pub const parseSessionId = checkpoint_record.parseSessionId;

/// Who made the session. Only shown.
pub const Origin = enum { metawork, metacodes };

/// What both sides last agreed on, so that a later difference says which side
/// changed it.
pub const Synced = struct {
    title: []u8,
    archived: bool,
};

/// The shared copy as MetaWork last confirmed it.
pub const Own = struct {
    /// AgentCore's identity of that version of the Conversation. MetaWork
    /// only compares it.
    content_id: []u8,
    /// How many messages it held. What follows was written elsewhere.
    count: u64,
    /// SHA-256 of the last of them as AgentCore reads it back. Null until it
    /// has been read, and then nothing says whose the messages up to `count`
    /// are: an unknown digest equals none, so what cannot be shown to be
    /// MetaWork's own counts as written elsewhere.
    tail_digest: ?[32]u8 = null,
};

pub const max_content_id_bytes = 256;

pub fn validContentId(text: []const u8) bool {
    if (text.len == 0 or text.len > max_content_id_bytes) return false;
    for (text) |c| if (!std.ascii.isPrint(c) or c == ' ') return false;
    return true;
}

/// A Task's shared session. Owns its bytes.
pub const Binding = struct {
    /// Made by MetaWork and saved before AgentCore is asked for the session,
    /// so no session is ever without a Task that names it.
    session_id: SessionId,
    origin: Origin,
    /// The shared directory's real absolute path: the only copy of it in the
    /// history. With it, a session that is gone is told from a directory that
    /// is another one now.
    root: []u8,
    /// Whether the shared directory was ever seen to hold this session's
    /// Conversation. While false the session may never have been made: it is
    /// not missing, and the next Run makes it under the same id.
    published: bool = false,
    /// The user deleted the Task. The shared copy goes first and the Task
    /// last; a start finishes what was interrupted in between.
    deleting: bool = false,
    synced: ?Synced = null,
    own: ?Own = null,

    pub fn init(allocator: std.mem.Allocator, session_id: SessionId, origin: Origin, root: []const u8) std.mem.Allocator.Error!Binding {
        return .{ .session_id = session_id, .origin = origin, .root = try allocator.dupe(u8, root) };
    }

    pub fn clone(self: *const Binding, allocator: std.mem.Allocator) std.mem.Allocator.Error!Binding {
        var result = try init(allocator, self.session_id, self.origin, self.root);
        errdefer result.deinit(allocator);
        result.published = self.published;
        result.deleting = self.deleting;
        if (self.synced) |value| try result.setSynced(allocator, value.title, value.archived);
        if (self.own) |value| try result.setOwn(allocator, value.content_id, value.count, value.tail_digest);
        return result;
    }

    /// Changes nothing when it fails.
    pub fn setSynced(self: *Binding, allocator: std.mem.Allocator, title: []const u8, archived: bool) std.mem.Allocator.Error!void {
        const owned = try allocator.dupe(u8, title);
        if (self.synced) |old| allocator.free(old.title);
        self.synced = .{ .title = owned, .archived = archived };
    }

    /// Changes nothing when it fails.
    pub fn setOwn(self: *Binding, allocator: std.mem.Allocator, content_id: []const u8, count: u64, tail_digest: ?[32]u8) std.mem.Allocator.Error!void {
        std.debug.assert(validContentId(content_id));
        const owned = try allocator.dupe(u8, content_id);
        if (self.own) |old| allocator.free(old.content_id);
        self.own = .{ .content_id = owned, .count = count, .tail_digest = tail_digest };
    }

    pub fn deinit(self: *Binding, allocator: std.mem.Allocator) void {
        allocator.free(self.root);
        if (self.synced) |value| allocator.free(value.title);
        if (self.own) |value| allocator.free(value.content_id);
        self.* = undefined;
    }
};

/// What a look at the shared directory says of one session's Conversation.
pub const Presence = enum {
    present,
    /// The directory was read, and has no such Conversation.
    absent,
    /// The directory is missing, is another one now or cannot be read. It says
    /// nothing about any session.
    unknown,
};

pub const State = union(enum) {
    /// Never shared, or given up before the session was made.
    none,
    shared: Binding,
    /// Was shared and no longer is: the Task goes on from its checkpoint.
    detached_copy,

    pub fn binding(self: *State) ?*Binding {
        return switch (self.*) {
            .shared => |*value| value,
            .none, .detached_copy => null,
        };
    }

    pub fn bindingConst(self: *const State) ?*const Binding {
        return switch (self.*) {
            .shared => |*value| value,
            .none, .detached_copy => null,
        };
    }

    /// Gives up a session that was never made: a crash came between saving its
    /// id and making it. The Task and its draft stay, sharing nothing. False,
    /// and nothing changed, unless the directory was read and has none.
    pub fn forgetUnmade(self: *State, allocator: std.mem.Allocator, presence: Presence) bool {
        const value = self.binding() orelse return false;
        if (value.published or value.deleting or presence != .absent) return false;
        self.deinit(allocator);
        return true;
    }

    /// Goes on in MetaWork alone. Only once the shared copy is known to be
    /// gone, or the user chose to keep the Task here. Never while the
    /// directory says nothing, whatever the user chose: the copy may be back
    /// with it. False, and nothing changed, otherwise.
    pub fn detach(self: *State, allocator: std.mem.Allocator, presence: Presence, user_chose: bool) bool {
        if (self.binding() == null) return false;
        switch (presence) {
            .unknown => return false,
            .absent => {},
            .present => if (!user_chose) return false,
        }
        self.deinit(allocator);
        self.* = .detached_copy;
        return true;
    }

    /// The same for the user's or MetaWork's own choice, but the caller has the
    /// binding, to be put back where the history does not take that.
    pub fn leave(self: *State) ?Binding {
        const left = (self.binding() orelse return null).*;
        self.* = .detached_copy;
        return left;
    }

    pub fn clone(self: *const State, allocator: std.mem.Allocator) std.mem.Allocator.Error!State {
        return switch (self.*) {
            .none => .none,
            .shared => |*value| .{ .shared = try value.clone(allocator) },
            .detached_copy => .detached_copy,
        };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        if (self.binding()) |value| value.deinit(allocator);
        self.* = .none;
    }
};

/// How a Run stands to the shared copy.
pub const RunCopy = enum {
    /// Nothing says. Every Run starts here, and those of a Task that shares
    /// nothing, or from before Tasks could, stay. It is no sign that the Run
    /// is in the shared copy, and nothing to tell the user either.
    unknown,
    /// AgentCore confirmed a save of the Conversation with this Run in it.
    saved,
    /// It ended and AgentCore could not save it there yet.
    unsaved,
    /// It never got there: another product went on without it.
    left_out,
    /// It was there until another product rewound the Conversation past it.
    rewound,

    /// Whether the user is told that the Run is not in the shared directory
    /// yet.
    pub fn awaitsSave(self: RunCopy) bool {
        return self == .unsaved;
    }
};

pub const SegmentKind = enum {
    /// A Run of MetaWork's own that a crash kept from its history.
    interrupted_run,
    metacodes,
    other,
};

/// Messages of the shared copy MetaWork did not write, taken into the
/// Conversation. Their text stays in the shared copy; this says where they
/// belong.
pub const Segment = struct {
    /// The Run they follow; null before the first one.
    after_run_id: ?u64,
    /// Positions in the shared copy, counted from 0, both included.
    first_message: u64,
    last_message: u64,
    kind: SegmentKind,

    pub fn valid(self: Segment, previous: ?Segment) bool {
        if (self.first_message > self.last_message or self.after_run_id == 0) return false;
        const before = previous orelse return true;
        return self.first_message > before.last_message and (self.after_run_id orelse 0) >= (before.after_run_id orelse 0);
    }
};

pub const max_segments = 4096;

/// A new session's id: 24 lowercase hexadecimal digits, as AgentCore's own.
pub fn newSessionId(io: std.Io) SessionId {
    var random: [@typeInfo(SessionId).array.len / 2]u8 = undefined;
    io.random(&random);
    return std.fmt.bytesToHex(random, .lower);
}

test "a binding owns what it is given and a failed change leaves it as it was" {
    const allocator = std.testing.allocator;
    var state: State = .{ .shared = try .init(allocator, "0123456789abcdef01234567".*, .metawork, "/home/.metask/sessions") };
    defer state.deinit(allocator);
    const binding = state.binding().?;
    try binding.setSynced(allocator, "first", false);
    try binding.setSynced(allocator, "second", true);
    try binding.setOwn(allocator, "120:ab:cd", 4, null);
    try binding.setOwn(allocator, "240:ef:cd", 6, @splat(7));
    var failing: std.testing.FailingAllocator = .init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, binding.setSynced(failing.allocator(), "third", false));
    try std.testing.expectError(error.OutOfMemory, binding.setOwn(failing.allocator(), "360:ef:cd", 8, null));
    var copy = try state.clone(allocator);
    defer copy.deinit(allocator);
    try std.testing.expectEqualDeep(state, copy);
    try std.testing.expectEqualStrings("second", copy.binding().?.synced.?.title);
    try std.testing.expectEqual(6, copy.binding().?.own.?.count);
    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn run(failing_allocator: std.mem.Allocator, source: *const State) !void {
            var value = try source.clone(failing_allocator);
            value.deinit(failing_allocator);
        }
    }.run, .{&state});
}

test "a binding is given up only on what the directory was read to say" {
    const allocator = std.testing.allocator;
    for (std.enums.values(Presence)) |presence| for ([_]bool{ false, true }) |published| for ([_]bool{ false, true }) |user_chose| {
        var binding: Binding = try .init(allocator, "0123456789abcdef01234567".*, .metawork, "/r");
        binding.published = published;
        var unmade: State = .{ .shared = binding };
        var detached = try unmade.clone(allocator);
        defer detached.deinit(allocator);
        defer unmade.deinit(allocator);

        const forgets = presence == .absent and !published;
        try std.testing.expectEqual(forgets, unmade.forgetUnmade(allocator, presence));
        try std.testing.expectEqual(@as(std.meta.Tag(State), if (forgets) .none else .shared), std.meta.activeTag(unmade));

        const detaches = presence == .absent or (presence == .present and user_chose);
        try std.testing.expectEqual(detaches, detached.detach(allocator, presence, user_chose));
        try std.testing.expectEqual(@as(std.meta.Tag(State), if (detaches) .detached_copy else .shared), std.meta.activeTag(detached));
        if (!detaches) try std.testing.expectEqual(published, detached.binding().?.published);
        try std.testing.expect(!forgets or !unmade.detach(allocator, .absent, true));
    };
    // A deletion under way finishes; it is not mistaken for a session never made.
    var deleting: State = .{ .shared = try .init(allocator, "0123456789abcdef01234567".*, .metawork, "/r") };
    defer deleting.deinit(allocator);
    deleting.binding().?.deleting = true;
    try std.testing.expect(!deleting.forgetUnmade(allocator, .absent));
}

test "a new session id is one AgentCore accepts, and not the last one" {
    const first = newSessionId(std.testing.io);
    try std.testing.expect(parseSessionId(&first) != null);
    try std.testing.expect(!std.mem.eql(u8, &first, &newSessionId(std.testing.io)));
}

test "segments are ranges in order, each after a Run no earlier than the last" {
    const first: Segment = .{ .after_run_id = null, .first_message = 0, .last_message = 3, .kind = .metacodes };
    try std.testing.expect(first.valid(null));
    try std.testing.expect((Segment{ .after_run_id = 2, .first_message = 6, .last_message = 6, .kind = .interrupted_run }).valid(first));
    try std.testing.expect(!(Segment{ .after_run_id = 2, .first_message = 3, .last_message = 6, .kind = .other }).valid(first));
    try std.testing.expect(!(Segment{ .after_run_id = 2, .first_message = 7, .last_message = 6, .kind = .other }).valid(null));
    try std.testing.expect(!(Segment{ .after_run_id = 0, .first_message = 7, .last_message = 8, .kind = .other }).valid(null));
    try std.testing.expect(!(Segment{ .after_run_id = null, .first_message = 7, .last_message = 8, .kind = .other }).valid(.{ .after_run_id = 2, .first_message = 1, .last_message = 2, .kind = .other }));
}
