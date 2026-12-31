//! Reading what another application wrote into a shared conversation: from the
//! last message on screen, every page of one version, and again from the start
//! when it changes meanwhile. And reading again, by their places, the parts of
//! it the history has taken in. Runs on the watching thread; holds no Task.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const access = agent.shared_access;
const facts = @import("metawork_product_task").sharing.facts;
const LastTurn = facts.LastTurn;

const Allocator = std.mem.Allocator;

/// How much of the end is read when nothing says where to begin.
pub const tail_messages = access.max_page_messages;
/// What one Task's messages may hold in memory. The earliest go first.
pub const max_content_bytes = 4 * 1024 * 1024;
/// How often a reading that finds the conversation changed starts over.
pub const max_restarts = 3;

/// A null digest was never recorded: the message is taken for the same one.
pub const Known = struct {
    count: u64,
    tail: ?[32]u8,
    /// MetaWork's own last turn in it, when that can be compared.
    last_turn: ?LastTurn = null,
    /// The version it was known in last. That may hold more than `count`: a
    /// turn is saved before its messages are counted.
    version: ?facts.ContentId = null,
    /// How long it is at least while every turn MetaWork saved there is there,
    /// counted or not.
    least: u64 = 0,
    /// Up to where it was compacted in that version.
    compact_boundary: u64 = 0,

    pub fn eql(self: Known, other: Known) bool {
        const same_version = if (self.version) |version| (if (other.version) |theirs| version.eql(theirs) else false) else other.version == null;
        return same_version and self.count == other.count and self.least == other.least and self.compact_boundary == other.compact_boundary and
            std.meta.eql(self.tail, other.tail) and std.meta.eql(self.last_turn, other.last_turn);
    }
};

pub const Plan = struct {
    workspace: []const u8,
    session_id: []const u8,
    /// What is on screen of it now, from an earlier reading.
    shown: ?Known = null,
    /// What MetaWork confirmed last: its own Runs, up to here.
    own: ?Known = null,
    /// How many messages the last look saw. Only says where the end is.
    messages: u64 = 0,
};

pub const Content = struct {
    content_id: []const u8,
    total: u64,
    compact_boundary: u64,
    /// The last message; null when there is none.
    tail: ?[32]u8,
    /// Digest of `known.count - 1` actually read from disk in this pass.
    checked_digest: ?[32]u8 = null,
    /// Follows what `Plan.shown` named. Otherwise it stands for everything
    /// written elsewhere that was on screen before.
    continues: bool,
    /// What was there before is no longer: somebody went back in it.
    rewritten: bool,
    /// Where what was written elsewhere begins, and the first message held.
    begins: u64,
    first: u64,
    messages: []const access.Message,
};

pub const Error = agent.Error || Allocator.Error || error{ SessionMissing, SessionUnreadable, KeepsChanging };

/// `port` is the Agent Runtime's, or a test's. What is returned is `arena`'s.
pub fn load(arena: Allocator, port: anytype, plan: Plan) Error!Content {
    var known = plan.shown orelse plan.own;
    var continues = plan.shown != null;
    var rewritten = false;
    var restarts: u8 = 0;
    var total = plan.messages;
    restart: while (true) {
        const begins = if (rewritten) 0 else if (known) |value| (if (continues) value.count else plan.own.?.count) else 0;
        const checked = if (known) |value| value.count > 0 else false;
        const start = if (checked) known.?.count - 1 else if (known != null) 0 else total -| tail_messages;
        var messages: std.ArrayList(access.Message) = .empty;
        var dropped: usize = 0;
        var bytes: usize = 0;
        var offset = start;
        var version: ?[]const u8 = null;
        while (true) {
            const page = switch (try port.readShared(arena, .{
                .workspace = plan.workspace,
                .session_id = plan.session_id,
                .offset = offset,
                .limit = access.max_page_messages,
            })) {
                .page => |page| page,
                .missing => return error.SessionMissing,
                .unreadable => return error.SessionUnreadable,
            };
            if (version) |first| {
                if (!std.mem.eql(u8, first, page.content_id)) {
                    // Somebody wrote between two pages: neither is to be shown.
                    if (restarts == max_restarts) return error.KeepsChanging;
                    restarts += 1;
                    total = page.total;
                    continue :restart;
                }
            } else {
                version = page.content_id;
                const kept: Kept = if (known) |before| try judge(arena, port, plan, before, &page) else .yes;
                const last = if (kept == .same) try lastMessage(arena, port, plan, &page) else null;
                if (kept == .same and (last != null or page.total == 0)) return .{
                    .content_id = page.content_id,
                    .total = page.total,
                    .compact_boundary = page.compact_boundary,
                    .tail = last,
                    .continues = continues,
                    .rewritten = false,
                    .begins = page.total,
                    .first = page.total,
                    .messages = &.{},
                };
                // The same version without its last message was replaced since.
                if (kept == .moved or kept == .same) {
                    if (restarts == max_restarts) return error.KeepsChanging;
                    restarts += 1;
                    total = page.total;
                    continue :restart;
                }
                if (kept == .no) {
                    // Something of it is gone or another one. What was read
                    // elsewhere is read again behind MetaWork's own, or, when
                    // that is not as it was either, from the end.
                    total = page.total;
                    if (continues) {
                        continues = false;
                        known = plan.own;
                        if (plan.own != null) continue :restart;
                    }
                    known = null;
                    rewritten = true;
                    continue :restart;
                }
            }
            try messages.appendSlice(arena, page.messages);
            for (page.messages) |message| bytes += weight(message);
            while (bytes > max_content_bytes and messages.items.len - dropped > 1) : (dropped += 1)
                bytes -= weight(messages.items[dropped]);
            offset = page.next_offset orelse {
                const all = messages.items[dropped..];
                const tail = if (all.len > 0) all[all.len - 1].digest else null;
                const checked_digest: ?[32]u8 = if (checked and dropped == 0 and all.len > 0 and all[0].index == known.?.count - 1) all[0].digest else null;
                // The message that was checked is on screen already.
                const new = if (checked and dropped == 0) all[1..] else all;
                return .{
                    .content_id = version.?,
                    .total = page.total,
                    .compact_boundary = page.compact_boundary,
                    .tail = tail,
                    .checked_digest = checked_digest,
                    .continues = continues,
                    .rewritten = rewritten,
                    .begins = begins,
                    .first = if (new.len > 0) new[0].index else page.total,
                    .messages = new,
                };
            };
        }
    }
}

/// `saved_session.messageDigest` of the last of `count` messages, as `version`
/// of the conversation has it. Null when what is there is another version, or
/// not as long.
pub fn lastOf(arena: Allocator, port: anytype, workspace: []const u8, session_id: []const u8, version: []const u8, count: u64) Error!?[32]u8 {
    if (count == 0) return null;
    const answer = try port.readShared(arena, .{ .workspace = workspace, .session_id = session_id, .offset = count - 1, .limit = 1 });
    const page = if (answer == .page) answer.page else return null;
    if (page.total != count or page.messages.len != 1 or !std.mem.eql(u8, page.content_id, version)) return null;
    return page.messages[0].digest;
}

const Kept = enum {
    /// It is the version that was known: nobody wrote since.
    same,
    yes,
    no,
    /// Somebody wrote since: neither can be said.
    moved,
};

/// What of `before` is there still. The version says whether anything changed;
/// the rest is for telling what is new from what was there.
fn judge(arena: Allocator, port: anytype, plan: Plan, before: Known, page: *const access.Page) Error!Kept {
    // Before the version is asked: letting go notes the one that is there, also
    // where an edit nobody heard of has taken turns out.
    if (page.total < @max(before.count, before.least)) return .no;
    if (before.version) |*version| if (std.mem.eql(u8, version.slice(), page.content_id)) return .same;
    if (before.count == 0) return .yes;
    if (page.messages.len == 0 or !matches(page.messages[0].digest, before.tail)) return .no;
    const kept = try lastTurnKept(arena, port, plan, before, page.content_id);
    if (kept != .yes) return kept;
    // Another version, as long as it was and with the same end: it changed
    // before that. A compaction makes another version as well and changes no
    // message, and goes further than the one before. Without its last message
    // the count is what an edit of MetaWork's own left, and the version is from
    // before that.
    if (before.version != null and before.tail != null and page.total == before.count and page.compact_boundary <= before.compact_boundary) return .no;
    return .yes;
}

/// The digest of the last message of the version `page` is of. Null when there
/// is none, or another version by now.
fn lastMessage(arena: Allocator, port: anytype, plan: Plan, page: *const access.Page) Error!?[32]u8 {
    if (page.next_offset == null and page.messages.len > 0) return page.messages[page.messages.len - 1].digest;
    return lastOf(arena, port, plan.workspace, plan.session_id, page.content_id, page.total);
}

fn lastTurnKept(arena: Allocator, port: anytype, plan: Plan, known: Known, version: []const u8) Error!Kept {
    const last = known.last_turn orelse return .yes;
    const page = switch (try port.readShared(arena, .{ .workspace = plan.workspace, .session_id = plan.session_id, .offset = last.at, .limit = 1 })) {
        .page => |page| page,
        .missing => return error.SessionMissing,
        .unreadable => return error.SessionUnreadable,
    };
    if (!std.mem.eql(u8, page.content_id, version)) return .moved;
    if (page.messages.len == 0) return .no;
    return if (last.kept(page.messages[0].input, page.messages[0].input_unclear)) .yes else .no;
}

fn matches(digest: [32]u8, recorded: ?[32]u8) bool {
    return std.mem.eql(u8, &digest, &(recorded orelse return true));
}

/// Messages by their place, both ends included.
pub const Range = struct { first: u64, last: u64 };

pub const RangePlan = struct {
    workspace: []const u8,
    session_id: []const u8,
    /// In order, none twice.
    ranges: []const Range,
    /// What MetaWork confirmed last. While its last message is where it was,
    /// so is everything before it.
    own: ?Known,
};

pub const RangeError = Error || error{
    /// Somebody went back in the conversation: the places name other messages.
    Rewound,
};

/// Reads the messages at places the history names, all of one version. Past
/// `max_content_bytes` the earliest are left out. What is returned is
/// `arena`'s; `gpa` holds what is only passed over.
pub fn loadRanges(gpa: Allocator, arena: Allocator, port: anytype, plan: RangePlan) RangeError![]const access.Message {
    var restarts: u8 = 0;
    restart: while (true) {
        var kept_memory: std.heap.ArenaAllocator = .init(gpa);
        defer kept_memory.deinit();
        const kept = kept_memory.allocator();
        var messages: std.ArrayList(access.Message) = .empty;
        var dropped: usize = 0;
        var bytes: usize = 0;
        var version: ?[]const u8 = null;
        const own: ?Known = if (plan.own) |own| (if (own.count > 0 and own.tail != null) own else null) else null;
        var own_seen = own == null;
        var range: usize = 0;
        var offset: u64 = 0;
        while (true) {
            while (range < plan.ranges.len and plan.ranges[range].last < offset) range += 1;
            const wanted = if (range < plan.ranges.len)
                @max(offset, plan.ranges[range].first)
            else if (own_seen) break else own.?.count - 1;
            var page_memory: std.heap.ArenaAllocator = .init(gpa);
            defer page_memory.deinit();
            const page = switch (try port.readShared(page_memory.allocator(), .{
                .workspace = plan.workspace,
                .session_id = plan.session_id,
                .offset = wanted,
                .limit = if (range < plan.ranges.len) access.max_page_messages else 1,
            })) {
                .page => |page| page,
                .missing => return error.SessionMissing,
                .unreadable => return error.SessionUnreadable,
            };
            if (version) |first| {
                if (!std.mem.eql(u8, first, page.content_id)) {
                    if (restarts == max_restarts) return error.KeepsChanging;
                    restarts += 1;
                    continue :restart;
                }
            } else version = try kept.dupe(u8, page.content_id);
            // It is shorter than what the history knows of.
            if (page.messages.len == 0) return error.Rewound;
            var at = range;
            for (page.messages) |message| {
                if (own) |known| if (message.index == known.count - 1) {
                    if (!matches(message.digest, known.tail)) return error.Rewound;
                    own_seen = true;
                };
                while (at < plan.ranges.len and plan.ranges[at].last < message.index) at += 1;
                if (at == plan.ranges.len or message.index < plan.ranges[at].first) continue;
                try messages.append(kept, try copyMessage(kept, message));
                bytes += weight(message);
                while (bytes > max_content_bytes and messages.items.len - dropped > 1) : (dropped += 1)
                    bytes -= weight(messages.items[dropped]);
            }
            const next = page.messages[page.messages.len - 1].index + 1;
            // Every page moves on, so reading always ends.
            if (page.messages[0].index != wanted or next <= wanted) return error.SessionUnreadable;
            offset = next;
        }
        const all = messages.items[dropped..];
        const owned = try arena.alloc(access.Message, all.len);
        for (owned, all) |*target, message| target.* = try copyMessage(arena, message);
        return owned;
    }
}

fn copyMessage(arena: Allocator, message: access.Message) Allocator.Error!access.Message {
    var copy = message;
    const parts = try arena.alloc(access.Part, message.parts.len);
    for (parts, message.parts) |*target, part| target.* = switch (part) {
        .text => |text| .{ .text = try arena.dupe(u8, text) },
        .tool_use => |use| .{ .tool_use = .{ .id = try arena.dupe(u8, use.id), .name = try arena.dupe(u8, use.name), .input = try arena.dupe(u8, use.input) } },
        .tool_result => |result| .{ .tool_result = .{ .id = try arena.dupe(u8, result.id), .content = try arena.dupe(u8, result.content), .failed = result.failed } },
        .image => .image,
        .unknown => .unknown,
    };
    copy.parts = parts;
    return copy;
}

pub fn weight(message: access.Message) usize {
    var bytes: usize = @sizeOf(access.Message);
    for (message.parts) |part| bytes += @sizeOf(access.Part) + switch (part) {
        .text => |text| text.len,
        .tool_use => |use| use.id.len + use.name.len + use.input.len,
        .tool_result => |result| result.id.len + result.content.len,
        .image, .unknown => 0,
    };
    return bytes;
}

const testing = std.testing;

/// A conversation of numbered messages somebody else may change between calls.
const Fake = struct {
    messages: []const u8,
    page: usize = access.max_page_messages,
    calls: usize = 0,
    /// Before this call, the conversation becomes this one.
    change: ?struct { at: usize, to: []const u8 } = null,
    text: []const u8 = "",
    /// Of this one nobody can say what was typed.
    unclear: ?u8 = null,
    compact_boundary: u64 = 0,

    fn digest(byte: u8) [32]u8 {
        return @splat(byte);
    }

    pub fn readShared(self: *Fake, arena: Allocator, request: access.ReadRequest) Error!access.ReadAnswer {
        self.calls += 1;
        if (self.change) |change| if (change.at == self.calls) {
            self.messages = change.to;
        };
        const start = @min(request.offset, self.messages.len);
        const end = @min(start + @min(request.limit, self.page), self.messages.len);
        const messages = try arena.alloc(access.Message, end - start);
        for (messages, self.messages[start..end], start..) |*message, byte, index| message.* = .{
            .index = index,
            .role = .user,
            .digest = digest(byte),
            .starts_turn = true,
            .input = if (byte == self.unclear) null else digest(byte),
            .input_unclear = byte == self.unclear,
            .parts = if (self.text.len > 0) try arena.dupe(access.Part, &.{.{ .text = self.text }}) else &.{},
            .truncated = false,
        };
        return .{ .page = .{
            .content_id = self.messages,
            .total = self.messages.len,
            .next_offset = if (end < self.messages.len) end else null,
            .compact_boundary = self.compact_boundary,
            .messages = messages,
        } };
    }

    fn known(self: *const Fake, count: u64) Known {
        return .{ .count = count, .tail = digest(self.messages[count - 1]) };
    }
};

fn expectRead(fake: *Fake, plan: Plan, calls: usize, expected: struct { continues: bool = false, rewritten: bool = false, begins: u64, first: u64, count: usize }) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const content = try load(arena.allocator(), fake, plan);
    try testing.expectEqual(calls, fake.calls);
    try testing.expectEqual(expected.continues, content.continues);
    try testing.expectEqual(expected.rewritten, content.rewritten);
    try testing.expectEqual(expected.begins, content.begins);
    try testing.expectEqual(expected.first, content.first);
    try testing.expectEqual(expected.count, content.messages.len);
    try testing.expectEqualStrings(fake.messages, content.content_id);
    if (fake.messages.len > 0) try testing.expectEqual(Fake.digest(fake.messages[fake.messages.len - 1]), content.tail.?);
    for (content.messages, content.first..) |message, index| try testing.expectEqual(index, message.index);
}

const plan_of: Plan = .{ .workspace = "/work", .session_id = "s" };

fn planWith(shown: ?Known, own: ?Known, messages: u64) Plan {
    var plan = plan_of;
    plan.shown = shown;
    plan.own = own;
    plan.messages = messages;
    return plan;
}

test "what is new is read behind what is there, in one call" {
    var first: Fake = .{ .messages = "abcdef" };
    try expectRead(&first, planWith(null, first.known(2), 6), 1, .{ .begins = 2, .first = 2, .count = 4 });
    var more: Fake = .{ .messages = "abcdefgh" };
    try expectRead(&more, planWith(more.known(6), more.known(2), 8), 1, .{ .continues = true, .begins = 6, .first = 6, .count = 2 });
    // Nothing new: only the version is learned, as after a compaction.
    var same: Fake = .{ .messages = "abcdef" };
    try expectRead(&same, planWith(same.known(6), same.known(2), 6), 1, .{ .continues = true, .begins = 6, .first = 6, .count = 0 });
    var unrecorded: Fake = .{ .messages = "abcdef" };
    try expectRead(&unrecorded, planWith(null, .{ .count = 2, .tail = null }, 6), 1, .{ .begins = 2, .first = 2, .count = 4 });
    // MetaWork confirmed it before anything was said.
    var empty: Fake = .{ .messages = "ab" };
    try expectRead(&empty, planWith(null, .{ .count = 0, .tail = @splat(0) }, 2), 1, .{ .begins = 0, .first = 0, .count = 2 });
}

test "another turn that ends with the same answer is told from MetaWork's last one" {
    // The last two of "abcdef" are such a turn.
    for ([_]struct { asked: u8, unclear: ?u8 = null, calls: usize, expected: @typeInfo(@TypeOf(expectRead)).@"fn".params[3].type.? }{
        .{ .asked = 'e', .calls = 2, .expected = .{ .begins = 6, .first = 6, .count = 2 } },
        .{ .asked = 'x', .unclear = 'e', .calls = 2, .expected = .{ .begins = 6, .first = 6, .count = 2 } },
        .{ .asked = 'x', .calls = 3, .expected = .{ .rewritten = true, .begins = 0, .first = 0, .count = 8 } },
    }) |case| {
        errdefer std.debug.print("asked {c}\n", .{case.asked});
        var fake: Fake = .{ .messages = "abcdefgh", .unclear = case.unclear };
        var own = fake.known(6);
        own.last_turn = .{ .at = 4, .input = Fake.digest(case.asked) };
        try expectRead(&fake, planWith(null, own, 8), case.calls, case.expected);
    }
}

test "whether anything changed is told by the version, not by how many messages there are" {
    const Case = struct {
        name: []const u8,
        now: []const u8,
        page: usize = access.max_page_messages,
        compact_boundary: u64 = 0,
        shown: ?Known = null,
        own: Known,
        calls: usize,
        expected: @typeInfo(@TypeOf(expectRead)).@"fn".params[3].type.?,
    };
    const digest = Fake.digest;
    const whole = versionOf("abcdef");
    for ([_]Case{
        .{
            .name = "another message in the middle, and as many as before",
            .now = "abXdef",
            .own = .{ .count = 6, .tail = digest('f'), .last_turn = .{ .at = 4, .input = digest('e') }, .version = whole },
            .calls = 3,
            .expected = .{ .rewritten = true, .begins = 0, .first = 0, .count = 6 },
        },
        .{
            .name = "the same in what was read from elsewhere",
            .now = "abXdef",
            .shown = .{ .count = 6, .tail = digest('f'), .version = whole },
            .own = .{ .count = 2, .tail = digest('b'), .version = versionOf("ab") },
            .calls = 2,
            .expected = .{ .begins = 2, .first = 2, .count = 4 },
        },
        .{
            .name = "back to just what was counted",
            .now = "ab",
            .own = .{ .count = 2, .tail = digest('b'), .version = whole, .least = 5 },
            .calls = 2,
            .expected = .{ .rewritten = true, .begins = 0, .first = 0, .count = 2 },
        },
        .{
            .name = "the same, and letting go noted that version",
            .now = "ab",
            .own = .{ .count = 2, .tail = digest('b'), .version = versionOf("ab"), .least = 5 },
            .calls = 2,
            .expected = .{ .rewritten = true, .begins = 0, .first = 0, .count = 2 },
        },
        .{
            .name = "nobody wrote, and two turns of MetaWork's are not counted",
            .now = "abcdef",
            .own = .{ .count = 2, .tail = digest('b'), .version = whole, .least = 5 },
            .calls = 1,
            .expected = .{ .begins = 6, .first = 6, .count = 0 },
        },
        .{
            .name = "the same, and its end is not on the first page",
            .now = "abcdef",
            .page = 3,
            .own = .{ .count = 2, .tail = digest('b'), .version = whole, .least = 5 },
            .calls = 2,
            .expected = .{ .begins = 6, .first = 6, .count = 0 },
        },
        .{
            .name = "nobody wrote since it was read",
            .now = "abcdef",
            .shown = .{ .count = 6, .tail = digest('f'), .version = whole },
            .own = .{ .count = 2, .tail = digest('b'), .version = versionOf("ab") },
            .calls = 1,
            .expected = .{ .continues = true, .begins = 6, .first = 6, .count = 0 },
        },
        .{
            .name = "only compacted",
            .now = "abcdef",
            .compact_boundary = 4,
            .own = .{ .count = 6, .tail = digest('f'), .version = versionOf("before"), .least = 5 },
            .calls = 1,
            .expected = .{ .begins = 6, .first = 6, .count = 0 },
        },
        .{
            .name = "compacted before, and another message in the middle",
            .now = "abcdXf",
            .compact_boundary = 2,
            .own = .{ .count = 6, .tail = digest('f'), .version = whole, .least = 5, .compact_boundary = 2 },
            .calls = 2,
            .expected = .{ .rewritten = true, .begins = 0, .first = 0, .count = 6 },
        },
        .{
            .name = "compacted before, and once more",
            .now = "abcdef",
            .compact_boundary = 4,
            .own = .{ .count = 6, .tail = digest('f'), .version = versionOf("before"), .least = 5, .compact_boundary = 2 },
            .calls = 1,
            .expected = .{ .begins = 6, .first = 6, .count = 0 },
        },
        .{
            .name = "cut short by an edit of MetaWork's own that the history knows",
            .now = "ab",
            .own = .{ .count = 2, .tail = null, .version = whole, .least = 1 },
            .calls = 1,
            .expected = .{ .begins = 2, .first = 2, .count = 0 },
        },
        .{
            .name = "somebody went on",
            .now = "abcdefgh",
            .own = .{ .count = 6, .tail = digest('f'), .version = whole, .least = 5 },
            .calls = 1,
            .expected = .{ .begins = 6, .first = 6, .count = 2 },
        },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        var fake: Fake = .{ .messages = case.now, .page = case.page, .compact_boundary = case.compact_boundary };
        try expectRead(&fake, planWith(case.shown, case.own, case.now.len), case.calls, case.expected);
    }
}

fn versionOf(messages: []const u8) facts.ContentId {
    return facts.ContentId.of(messages).?;
}

test "a conversation nobody here knows is read from its end" {
    var long: Fake = .{ .messages = "x" ** 5000 };
    try expectRead(&long, planWith(null, null, 5000), 1, .{ .begins = 0, .first = 4800, .count = 200 });
}

test "pages of two versions are never put together" {
    const longer = "abcdefghij";
    var fake: Fake = .{ .messages = "abcdefgh", .page = 3, .change = .{ .at = 3, .to = longer } };
    try expectRead(&fake, planWith(null, fake.known(1), 8), 7, .{ .begins = 1, .first = 1, .count = 9 });
}

test "a conversation that never stands still is given up" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Restless = struct {
        inner: Fake,
        calls: usize = 0,
        pub fn readShared(self: *@This(), allocator: Allocator, request: access.ReadRequest) Error!access.ReadAnswer {
            self.calls += 1;
            self.inner.messages = if (self.calls % 2 == 0) "abcdefgh" else "abcdefgi";
            return self.inner.readShared(allocator, request);
        }
    };
    var restless: Restless = .{ .inner = .{ .messages = "abcdefgh", .page = 3 } };
    try testing.expectError(error.KeepsChanging, load(arena.allocator(), &restless, planWith(null, restless.inner.known(1), 8)));
    try testing.expectEqual(2 * (max_restarts + 1), restless.calls);
}

test "going back in the conversation replaces what was read of it" {
    // Behind MetaWork's own part: as long as before, and another conversation.
    var changed: Fake = .{ .messages = "abXYZW" };
    try expectRead(&changed, planWith(.{ .count = 6, .tail = Fake.digest('f') }, changed.known(2), 6), 2, .{ .begins = 2, .first = 2, .count = 4 });
    // Shorter than what was on screen.
    var shorter: Fake = .{ .messages = "abX" };
    try expectRead(&shorter, planWith(.{ .count = 6, .tail = Fake.digest('f') }, shorter.known(2), 3), 2, .{ .begins = 2, .first = 2, .count = 1 });
    // Into MetaWork's own part: all of it is another conversation now.
    var gone: Fake = .{ .messages = "aX" };
    try expectRead(&gone, planWith(.{ .count = 6, .tail = Fake.digest('f') }, .{ .count = 2, .tail = Fake.digest('b') }, 2), 3, .{ .rewritten = true, .begins = 0, .first = 0, .count = 2 });
}

test "only the end of a very long answer is held" {
    var fake: Fake = .{ .messages = "x" ** 400, .text = "t" ** (64 * 1024) };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const content = try load(arena.allocator(), &fake, planWith(null, fake.known(1), 400));
    try testing.expect(content.messages.len < 70 and content.messages.len > 50);
    try testing.expectEqual(400, content.first + content.messages.len);
    try testing.expectEqual(1, content.begins);
}

fn expectRanges(fake: anytype, ranges: []const Range, own: ?Known, calls: usize, expected: RangeError![]const u64) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const found = loadRanges(testing.allocator, arena.allocator(), fake, .{ .workspace = "/work", .session_id = "s", .ranges = ranges, .own = own });
    if (expected) |indexes| {
        const messages = try found;
        try testing.expectEqual(indexes.len, messages.len);
        for (indexes, messages) |index, message| try testing.expectEqual(index, message.index);
    } else |err| try testing.expectError(err, found);
    try testing.expectEqual(calls, fake.calls);
}

test "the last message is told only of the version asked for" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{ .messages = "abcd" };
    try testing.expectEqual(Fake.digest('d'), (try lastOf(arena, &fake, "/work", "s", "abcd", 4)).?);
    try testing.expectEqual(1, fake.calls);
    // Another version, as long; one that is longer, and one that is shorter.
    for ([_][]const u8{ "abcX", "abcde", "abc", "" }) |other| {
        errdefer std.debug.print("{s}\n", .{other});
        fake.messages = other;
        try testing.expectEqual(null, try lastOf(arena, &fake, "/work", "s", "abcd", 4));
        if (other.len != 4) try testing.expectEqual(null, try lastOf(arena, &fake, "/work", "s", other, 4));
    }
    // Of an empty conversation nothing is asked.
    const calls = fake.calls;
    try testing.expectEqual(null, try lastOf(arena, &fake, "/work", "s", "", 0));
    try testing.expectEqual(calls, fake.calls);
}

test "what the history names is read back by its place" {
    const ranges = [_]Range{ .{ .first = 1, .last = 2 }, .{ .first = 5, .last = 6 } };
    // One page has all of it, and the last message MetaWork confirmed.
    var short: Fake = .{ .messages = "abcdefgh" };
    try expectRanges(&short, &ranges, short.known(8), 1, &.{ 1, 2, 5, 6 });
    // Pages end anywhere; what lies between is passed over.
    var paged: Fake = .{ .messages = "abcdefgh", .page = 2 };
    try expectRanges(&paged, &ranges, paged.known(8), 3, &.{ 1, 2, 5, 6 });
    var odd: Fake = .{ .messages = "abcdefgh", .page = 3 };
    try expectRanges(&odd, &ranges, odd.known(7), 2, &.{ 1, 2, 5, 6 });
    // A digest that was never recorded says nothing against it.
    var unrecorded: Fake = .{ .messages = "abcdefgh", .page = 2 };
    try expectRanges(&unrecorded, &ranges, .{ .count = 8, .tail = null }, 2, &.{ 1, 2, 5, 6 });
    // Others may have gone on since.
    var longer: Fake = .{ .messages = "abcdefghij" };
    try expectRanges(&longer, &ranges, longer.known(8), 1, &.{ 1, 2, 5, 6 });
}

test "places in a conversation somebody went back in name nothing any more" {
    const ranges = [_]Range{.{ .first = 1, .last = 2 }};
    const own: Known = .{ .count = 6, .tail = Fake.digest('f') };
    var replaced: Fake = .{ .messages = "abcdeX" };
    try expectRanges(&replaced, &ranges, own, 1, error.Rewound);
    var later: Fake = .{ .messages = "abcdeX", .page = 2 };
    try expectRanges(&later, &ranges, own, 2, error.Rewound);
    var shorter: Fake = .{ .messages = "abc" };
    try expectRanges(&shorter, &ranges, own, 2, error.Rewound);
    var gone: Fake = .{ .messages = "a" };
    try expectRanges(&gone, &ranges, own, 1, error.Rewound);
}

test "places are read again when the conversation changes between two pages" {
    const ranges = [_]Range{.{ .first = 0, .last = 5 }};
    var grew: Fake = .{ .messages = "abcdef", .page = 3, .change = .{ .at = 2, .to = "abcdefgh" } };
    try expectRanges(&grew, &ranges, grew.known(6), 4, &.{ 0, 1, 2, 3, 4, 5 });
}

test "only the latest of what the history names is held when it is very long" {
    var fake: Fake = .{ .messages = "x" ** 400, .text = "t" ** (64 * 1024) };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const messages = try loadRanges(testing.allocator, arena.allocator(), &fake, .{ .workspace = "/work", .session_id = "s", .ranges = &.{ .{ .first = 0, .last = 9 }, .{ .first = 20, .last = 399 } }, .own = fake.known(400) });
    try testing.expect(messages.len < 70 and messages.len > 50);
    try testing.expectEqual(399, messages[messages.len - 1].index);
}
