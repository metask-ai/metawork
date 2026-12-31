//! Durable Product Task metadata for one immutable Agent checkpoint blob.
//! The record owns product facts only; it has no file, Agent handle, or UI
//! projection responsibilities.

const std = @import("std");
const checkpoint_store = @import("product_task_checkpoint_store");

/// AgentCore's id of a Session, which names the directory it keeps the
/// Session's long tool results in: always 24 lowercase hexadecimal digits.
pub const SessionId = [24]u8;

/// `text` as a Session id; null when it is not one, and so names no
/// directory that may be deleted.
pub fn parseSessionId(text: []const u8) ?SessionId {
    if (text.len != @typeInfo(SessionId).array.len) return null;
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return text[0..@typeInfo(SessionId).array.len].*;
}

pub const SessionBinding = struct {
    logical_session_id: []u8,
    last_run_id: u64,
    last_compact_id: u64,
    model: []u8,
    /// How many messages the Conversation had at the export, in the numbering
    /// Run positions are recorded in. The restored Session counts fewer when
    /// a compaction preceded the export, and the difference is what its own
    /// numbers are short of. Null for a checkpoint written before this was
    /// recorded.
    message_count: ?u64,
    /// The last Run and compaction as AgentCore itself named them at the
    /// export. It names none from before a Session was opened from the shared
    /// copy, and the checkpoint says so for as long as it is kept, whether or
    /// not the Task is still shared. Null when they are the two above.
    told: ?Told = null,
};

pub const Told = struct {
    last_run_id: u64,
    last_compact_id: u64,

    /// What is worth recording of what AgentCore named for `record`.
    pub fn of(last_run_id: u64, last_compact_id: u64, record_run_id: u64, record_compact_id: u64) ?Told {
        if (last_run_id == record_run_id and last_compact_id == record_compact_id) return null;
        return .{ .last_run_id = last_run_id, .last_compact_id = last_compact_id };
    }
};

/// How much of its model's window the Conversation took up, as Core last
/// measured it. The model is the record's `session.model`, of this source.
pub const Context = struct {
    source_id: []u8,
    used_tokens: u64,
    window_tokens: u64,
};

pub const Terminal = union(enum) {
    run: u64,
    compact: u64,
    approval: u64,

    pub fn id(self: Terminal) u64 {
        return switch (self) {
            inline else => |value| value,
        };
    }
};

pub const CommitAnchor = struct {
    terminal: Terminal,
    binding_epoch: u64,
};

pub const Record = struct {
    blob: checkpoint_store.Identity,
    session: SessionBinding,
    anchor: CommitAnchor,
    /// Null when nothing measured this Conversation under this model, and for
    /// a checkpoint written before this was recorded. An export never fills
    /// it in: Core measures a Conversation when its model answers, and only
    /// estimates one it has just restored. The Task does, as it takes the
    /// record (`keepContext`).
    context: ?Context = null,

    pub fn clone(self: Record, allocator: std.mem.Allocator) !Record {
        const logical_session_id = try allocator.dupe(u8, self.session.logical_session_id);
        errdefer allocator.free(logical_session_id);
        const model = try allocator.dupe(u8, self.session.model);
        errdefer allocator.free(model);
        const context: ?Context = if (self.context) |value| .{
            .source_id = try allocator.dupe(u8, value.source_id),
            .used_tokens = value.used_tokens,
            .window_tokens = value.window_tokens,
        } else null;
        return .{
            .blob = self.blob,
            .session = .{
                .logical_session_id = logical_session_id,
                .last_run_id = self.session.last_run_id,
                .last_compact_id = self.session.last_compact_id,
                .model = model,
                .message_count = self.session.message_count,
                .told = self.session.told,
            },
            .anchor = self.anchor,
            .context = context,
        };
    }

    pub fn deinit(self: *Record, allocator: std.mem.Allocator) void {
        if (self.context) |context| allocator.free(context.source_id);
        allocator.free(self.session.logical_session_id);
        allocator.free(self.session.model);
        self.* = undefined;
    }

    pub fn validateBinding(
        self: Record,
        task_id: u64,
        binding_epoch: u64,
    ) error{InvalidRecord}!void {
        if (self.blob.task_id != task_id or
            self.blob.byte_size == 0 or
            self.session.logical_session_id.len == 0 or
            self.session.model.len == 0 or
            self.anchor.binding_epoch == 0 or
            self.anchor.binding_epoch != binding_epoch or
            self.anchor.terminal.id() == 0)
            return error.InvalidRecord;
        switch (self.anchor.terminal) {
            .run => |id| if (self.session.last_run_id != id) return error.InvalidRecord,
            .compact => |id| if (self.session.last_compact_id != id) return error.InvalidRecord,
            .approval => {},
        }
    }

    pub fn adoptBindingEpoch(
        self: *Record,
        expected: u64,
        next: u64,
    ) error{InvalidRecord}!void {
        if (expected == 0 or next == 0 or
            self.anchor.binding_epoch != expected or
            expected == std.math.maxInt(u64) or
            next != expected + 1)
            return error.InvalidRecord;
        self.anchor.binding_epoch = next;
    }
};

/// The epoch a binding installed from this attempt will be under.
///
/// One function for both the open and the adoption, because they are the same
/// number and were being computed in two places that disagreed. The adoption
/// moved the Task to `current + 1` when the attempt advances the binding,
/// while the Session was opened carrying `current` -- so every Session
/// installed through an advancing recovery was one epoch behind its Task for
/// its whole life, and a record it staged was indistinguishable from one
/// staged by the Session it replaced. Telling those two apart is the only
/// thing the field is for.
///
/// Opening under the epoch it will be installed at inverts which case is
/// wrong, and inverts it onto the restricting side: in the window before
/// adoption -- including an adoption that never happens -- the Session is one
/// *ahead* of its Task, so a record staged there names an epoch the Task
/// never reached and acceptance refuses it. That is the right answer for a
/// candidate nobody accepted, and it is an answer rather than a collision.
///
/// It fails rather than wrapping, next to the validator that enforces the
/// same arithmetic from the other direction: `adoptBindingEpoch` refuses
/// `maxInt` as `expected` and refuses any `next` that is not `expected + 1`,
/// so the two cannot drift apart without one of them refusing.
pub fn installedBindingEpoch(
    current: u64,
    advances_binding: bool,
) error{BindingEpochExhausted}!u64 {
    if (!advances_binding) return current;
    if (current == std.math.maxInt(u64)) return error.BindingEpochExhausted;
    return current + 1;
}

test "only 24 lowercase hexadecimal digits are a Session id" {
    try std.testing.expectEqualStrings("0123456789abcdef01234567", &parseSessionId("0123456789abcdef01234567").?);
    for ([_][]const u8{
        "",                          "0123456789abcdef0123456",
        "0123456789abcdef012345678", "0123456789ABCDEF01234567",
        "0123456789abcdef0123456g",  "../0123456789abcdef01234",
        "0123456789abcdef/1234567",
    }) |text| try std.testing.expectEqual(null, parseSessionId(text));
}

test "record owns exactly blob, session binding, commit anchor, and context facts" {
    const allocator = std.testing.allocator;
    var record = Record{
        .blob = .{
            .task_id = 9,
            .generation = 4,
            .digest = [_]u8{0x5a} ** checkpoint_store.digest_bytes,
            .byte_size = 123,
        },
        .session = .{
            .logical_session_id = try allocator.dupe(u8, "logical-session"),
            .last_run_id = 7,
            .last_compact_id = 2,
            .model = try allocator.dupe(u8, "model-id"),
            .message_count = 14,
        },
        .anchor = .{ .terminal = .{ .run = 7 }, .binding_epoch = 3 },
    };
    defer record.deinit(allocator);
    try record.validateBinding(9, 3);
    try record.adoptBindingEpoch(3, 4);
    try record.validateBinding(9, 4);
    try std.testing.expectError(error.InvalidRecord, record.adoptBindingEpoch(3, 4));

    record.context = .{ .source_id = try allocator.dupe(u8, "metask"), .used_tokens = 90, .window_tokens = 200 };
    const Checks = struct {
        fn clone(checked: std.mem.Allocator, source: Record) !void {
            var copy = try source.clone(checked);
            defer copy.deinit(checked);
            try std.testing.expectEqualDeep(source, copy);
            try std.testing.expect(copy.context.?.source_id.ptr != source.context.?.source_id.ptr);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Checks.clone, .{record});
}

test "the epoch a Session is opened under is the one the adoption installs" {
    // No advance: the binding is the same one, so the epoch does not move.
    try std.testing.expectEqual(@as(u64, 3), try installedBindingEpoch(3, false));

    // An advance: the Session is opened under 4 and the adoption installs 4.
    // It used to be opened under 3, which is the epoch of the Session being
    // replaced -- so a record staged afterwards named the wrong binding and
    // named it the same way the replaced Session would have.
    try std.testing.expectEqual(@as(u64, 4), try installedBindingEpoch(3, true));

    // And the validator on the other side accepts exactly that step, so the
    // two cannot be changed apart: a record made under `previous` migrates to
    // what this function returns.
    const allocator = std.testing.allocator;
    var record = Record{
        .blob = .{
            .task_id = 9,
            .generation = 4,
            .digest = [_]u8{0x5a} ** checkpoint_store.digest_bytes,
            .byte_size = 123,
        },
        .session = .{
            .logical_session_id = try allocator.dupe(u8, "logical-session"),
            .last_run_id = 7,
            .last_compact_id = 2,
            .model = try allocator.dupe(u8, "model-id"),
            .message_count = 14,
        },
        .anchor = .{ .terminal = .{ .run = 7 }, .binding_epoch = 3 },
    };
    defer record.deinit(allocator);
    try record.adoptBindingEpoch(3, try installedBindingEpoch(3, true));
    try record.validateBinding(9, 4);
}

test "an exhausted epoch refuses the advance instead of wrapping" {
    const last = std.math.maxInt(u64);
    // Not advancing is still fine at the end of the range: nothing moves.
    try std.testing.expectEqual(last, try installedBindingEpoch(last, false));
    try std.testing.expectError(
        error.BindingEpochExhausted,
        installedBindingEpoch(last, true),
    );
}
