//! The facts a shared conversation is decided from. All of them are observed
//! or stored by somebody else; what is stored is `shared_session`'s.

const std = @import("std");
const shared_session = @import("product_task_shared_session");

pub const RequestId = [16]u8;

/// A short text kept by value, so that a state can be copied and compared.
pub fn Text(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        bytes: [capacity]u8 = @splat(0),
        len: u16 = 0,

        pub fn of(value: []const u8) ?Self {
            if (value.len > capacity) return null;
            var self: Self = .{ .len = @intCast(value.len) };
            @memcpy(self.bytes[0..value.len], value);
            return self;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        pub fn eql(self: Self, other: Self) bool {
            return std.mem.eql(u8, self.slice(), other.slice());
        }
    };
}

/// Names one version of a conversation. AgentCore makes it; Product only
/// compares it.
pub const ContentId = Text(shared_session.max_content_id_bytes);
/// The last turn MetaWork itself has in a conversation: the place of its first
/// message, and `saved_session.inputDigest` of that. The last message alone does
/// not say that nothing before it changed: another turn may end with the same
/// answer.
pub const LastTurn = struct {
    at: u64,
    input: [32]u8,

    /// The one place where that is judged. `there` is what begins a turn at `at`
    /// now, null when nothing does. Where that is `unclear` it cannot be
    /// compared, and the last message alone decides.
    pub fn kept(self: LastTurn, there: ?[32]u8, unclear: bool) bool {
        return std.mem.eql(u8, &self.input, &(there orelse return unclear));
    }
};

/// The version of a conversation that was never saved.
pub const never_saved: ContentId = ContentId.of("none").?;

pub const ProductName = Text(128);

pub const BusyReason = enum { run, compact, awaiting_user, background_job, migrating };

pub const Phase = union(enum) {
    syncing,
    idle,
    busy: BusyReason,
    yielding,
    unknown,
};

/// Who has the session.
pub const Holder = struct {
    /// Null: an application too old to say, or one not looked at yet.
    product: ?ProductName = null,
    pid: ?u32 = null,
    phase: Phase = .unknown,
    phase_since_ms: ?i64 = null,
    /// Scheduled prompts that end when the holder lets go.
    wakeups: u32 = 0,
    can_hand_over: bool = false,
    /// A MetaWork execution process that should have exited still has it.
    previous_execution: bool = false,
};

pub const Request = struct {
    id: RequestId,
    product: ?ProductName = null,
    mine: bool = false,
};

/// Why a session is not let go. Every reason another application can give.
pub const Refusal = enum {
    run,
    compact,
    awaiting_user,
    background_job,
    migrating,
    host_queue,
    host_busy,
    share_copy_unsaved,
    no_response,
    unsupported,
    request_pending,
    /// The holder is opening the session.
    syncing,
    /// Asking failed.
    failed,
};

pub const Reply = struct { id: RequestId, reason: Refusal };

/// AgentCore reads no saved conversation larger than this, whoever asks and
/// whatever for. It writes one all the same.
pub const max_copy_bytes: u64 = 128 * 1024 * 1024;

/// Cheap signs that the conversation changed. They start a read; they prove
/// nothing.
pub const Hint = struct {
    messages: u64 = 0,
    modified_ns: i128 = 0,
    bytes: u64 = 0,
    compact_boundary: u64 = 0,
};

pub const Present = struct {
    /// Null: nobody holds it.
    holder: ?Holder = null,
    request: ?Request = null,
    reply: ?Reply = null,
    hint: Hint = .{},
    /// False: a newer application wrote it.
    format_supported: bool = true,
};

pub const RootProblem = enum {
    /// The shared folder is missing or cannot be read.
    unavailable,
    /// The Task was saved in another shared folder than the one in use.
    moved,
    /// The folder can be read, the session is not in it any more, and nobody
    /// says it was deleted.
    emptied,
};

/// What AgentCore's answer to opening or confirming means here. Whoever makes
/// the call translates it, starting from `agent.saved_session.refusalOf`,
/// which reads a status nobody knows as `in_use`: never a success, never a
/// reason to write again.
pub const Answer = enum {
    done,
    in_use,
    /// The session is being let go, or is promised to somebody else.
    handing_over,
    /// The conversation on disk is not the checkpoint's: open it from disk.
    superseded,
    /// It stays read-only here until MetaWork is updated.
    newer_format,
    /// A short operation is in the way.
    busy,
    /// Writing the shared copy failed.
    io_failed,
    /// The checkpoint is damaged, or this version cannot read it.
    checkpoint_unusable,
    /// The request does not fit what is on disk: no such session, or a new
    /// session under an id that already has a conversation.
    refused,
    /// Somebody deleted the session. It was not opened, and not made again.
    deleted,
    /// The shared directory is not there, and it was. Nothing was made.
    directory_missing,
    /// AgentCore was not asked: MetaWork's history cannot take the id of a new
    /// session, and none is made that no Task names.
    not_recorded,
    /// Nothing about sharing.
    failed,
};

/// The Agent's error for the same.
pub fn answerOf(err: anyerror) Answer {
    return switch (err) {
        error.LogicalSessionConflict, error.SavedSessionAnswerUnknown => .in_use,
        error.SessionHandoffInProgress => .handing_over,
        error.CheckpointSuperseded => .superseded,
        error.TranscriptFormatUnsupported => .newer_format,
        error.RestoreBusy, error.SessionNotIdle => .busy,
        error.SavedSessionUnavailable => .io_failed,
        error.SavedSessionRefused, error.RestoreInvalid => .refused,
        error.SavedSessionDeleted => .deleted,
        error.SharedDirectoryMissing => .directory_missing,
        error.CheckpointCorrupt, error.CheckpointUnsupported, error.CheckpointIncompatible => .checkpoint_unusable,
        else => .failed,
    };
}

test "each error of the Agent keeps its meaning" {
    const Case = struct { err: anyerror, answer: Answer };
    for ([_]Case{
        .{ .err = error.LogicalSessionConflict, .answer = .in_use },
        .{ .err = error.SavedSessionAnswerUnknown, .answer = .in_use },
        .{ .err = error.SessionHandoffInProgress, .answer = .handing_over },
        .{ .err = error.CheckpointSuperseded, .answer = .superseded },
        .{ .err = error.TranscriptFormatUnsupported, .answer = .newer_format },
        .{ .err = error.RestoreBusy, .answer = .busy },
        .{ .err = error.SavedSessionUnavailable, .answer = .io_failed },
        .{ .err = error.SavedSessionRefused, .answer = .refused },
        .{ .err = error.SavedSessionDeleted, .answer = .deleted },
        .{ .err = error.SharedDirectoryMissing, .answer = .directory_missing },
        .{ .err = error.CheckpointCorrupt, .answer = .checkpoint_unusable },
        .{ .err = error.CheckpointUnsupported, .answer = .checkpoint_unusable },
        .{ .err = error.CheckpointIncompatible, .answer = .checkpoint_unusable },
        .{ .err = error.CoreCallFailed, .answer = .failed },
        .{ .err = error.DependencyUnreachable, .answer = .failed },
    }) |case| try std.testing.expectEqual(case.answer, answerOf(case.err));
}

/// One look at the shared session of a Task.
pub const Observation = union(enum) {
    present: Present,
    /// The id was stored and the session never created. An ordinary Task.
    not_created,
    /// This one session was deleted elsewhere.
    deleted,
    /// Nothing can be said about the session.
    root: RootProblem,
};
