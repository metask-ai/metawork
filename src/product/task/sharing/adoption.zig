//! What of a shared conversation is MetaWork's own, what was written
//! elsewhere, and where the latter is shown.
//!
//! Turns written elsewhere are never copied into the Task's own Runs: only
//! their place is stored. Positions count messages from zero in the full
//! conversation; `RunRecord.conversation_position` is one more than `at`.

const std = @import("std");
const shared_session = @import("product_task_shared_session");
const Way = @import("opening.zig").Way;

const Segment = shared_session.Segment;
const Digest = [32]u8;
const Copy = shared_session.RunCopy;

pub const OwnRun = struct {
    id: u64,
    /// Where its input is. Null: it never reached the conversation.
    at: ?u64,
    /// Digest of its input as the conversation holds it. Null when what the
    /// history keeps of it does not give that.
    input: ?Digest,
    /// It went on in the turn of the Run before it, and began none.
    retries: bool = false,
    /// History has its result. False: interrupted.
    finished: bool,
    /// AgentCore never had it: it was stopped, or failed, before it began. It is
    /// nowhere, and the Run after it has its place. Not said where only nothing
    /// is known of a Run: that one may have been there.
    unbegun: bool = false,
    /// The stored checkpoint has it.
    covered: bool = false,
    copy: Copy = .unknown,
    /// Digests of the messages AgentCore took in while it ran, in that order.
    /// The conversation holds each as a message of its own, and none of them
    /// begins another turn. Null as for `input`.
    added: []const ?Digest = &.{},
};

/// A message in the shared copy that starts a turn. Null: what was said there
/// cannot be told, and it is nobody's own.
pub const Turn = struct { at: u64, input: ?Digest };

pub const Writer = enum { metawork, metacodes, other };

pub const Input = struct {
    way: Way,
    /// The Task's Runs, in order, without those an edited message replaced
    /// there: a later one has their place.
    runs: []const OwnRun,
    /// How many messages the shared copy held when MetaWork last confirmed it,
    /// and what became of the last of them.
    own_count: u64,
    own_tail: Tail,
    /// The conversation as it was read last, under the lock.
    count: u64,
    /// Its turns from `own_count` on; all of them unless the tail is the same,
    /// and then there may be all of them too.
    turns: []const Turn,
    /// As it was before AgentCore confirmed: what it repairs or adds then
    /// names MetaWork.
    last_writer: Writer,
    /// The Run the last segment stored follows; 0 before the first Run, and
    /// without a segment. Nothing new may come before it.
    placed_after: u64 = 0,
    /// Where the last segment stored ends: the message after it.
    placed_to: u64 = 0,
};

pub const Tail = enum {
    same,
    /// Another message is there now, or none.
    changed,
    /// Its digest was never recorded, or that message was replaced by an edit.
    /// It counts as the same only while every Run of MetaWork's own before it
    /// is recognized in its place, and what the last of them was answered only
    /// while MetaWork is the last to have written.
    unknown,
};

pub const Mark = struct { run: u64, copy: Copy };

pub const Adoption = struct {
    /// Forget every segment stored before: they no longer say where things are.
    drop_segments: bool = false,
    /// What to store besides those that are kept, in order.
    segments: []Segment,
    /// Only the Runs whose mark changes.
    marks: []Mark,
    own_count: u64,

    pub fn deinit(self: *Adoption, allocator: std.mem.Allocator) void {
        allocator.free(self.segments);
        allocator.free(self.marks);
        self.* = undefined;
    }
};

pub fn adopt(allocator: std.mem.Allocator, input: Input) std.mem.Allocator.Error!Adoption {
    var marks: std.ArrayList(Mark) = .empty;
    errdefer marks.deinit(allocator);
    try marks.ensureTotalCapacity(allocator, input.runs.len);
    var segments: std.ArrayList(Segment) = .empty;
    errdefer segments.deinit(allocator);
    // At most one for each interrupted Run, and what follows.
    try segments.ensureTotalCapacity(allocator, input.runs.len + 1);
    var drop_segments = false;

    // AgentCore accepted the checkpoint, so nobody else wrote: a digest that
    // changed is its own rewrite, not somebody's rewind.
    const nobody_else = input.way != .transcript;
    if (nobody_else) {
        // The conversation is the checkpoint's, or a new one. A turn the
        // checkpoint lacks is in neither, whatever its place says: that goes to
        // what is said next.
        for (input.runs) |run| {
            const there = input.way == .checkpoint and run.covered;
            switch (run.copy) {
                .unknown => if (there and run.finished) mark(&marks, run, .saved),
                .unsaved => mark(&marks, run, if (there) .saved else .left_out),
                .saved, .left_out, .rewound => {},
            }
        }
    } else if (input.own_count > 0 and !keepsOwn(input) and shortenedTo(input) == null) {
        var kept = false;
        for (input.runs) |run| {
            const there = if (run.retries) kept else turnOf(input.turns, run) != null;
            kept = there;
            // One that was interrupted, or whose place is not known, was
            // never said to be there.
            if (!run.finished or (run.at == null and run.copy != .unsaved)) continue;
            mark(&marks, run, if (there) .saved else goneAs(run));
        }
        drop_segments = true;
        if (input.count > 0) segments.appendAssumeCapacity(.{
            .after_run_id = if (input.runs.len == 0) null else input.runs[input.runs.len - 1].id,
            .first_message = 0,
            .last_message = input.count - 1,
            .kind = kindOf(input.last_writer),
        });
    } else {
        const own_count = if (input.own_count == 0 or keepsOwn(input)) input.own_count else shortenedTo(input).?;
        var cursor = own_count;
        // Never before what is stored already: after a rewind that is the whole
        // conversation, below a Run that is no longer in it.
        var under = lastRunBefore(input.runs, own_count);
        if (input.placed_after > (under orelse 0)) under = input.placed_after;
        // Whether the turn of the Run before is there.
        var kept = false;
        // Where the last message is that is known for MetaWork's own by what it
        // says, and that only: the one that began a turn, or one added to it.
        var asked: ?u64 = null;
        for (input.runs) |run| {
            const at = run.at orelse {
                if (run.copy == .unsaved) mark(&marks, run, .left_out);
                continue;
            };
            // What became of the Runs before the last segment was told with it.
            if (at < own_count or run.id < input.placed_after) {
                kept = !isOutside(run);
                // An edit that could not be saved: what it was to replace is
                // still there, and somebody else went on from that.
                if (at < own_count and run.copy == .unsaved) {
                    kept = false;
                    mark(&marks, run, .left_out);
                }
                continue;
            }
            if (run.retries and run.finished) {
                if (kept and run.copy == .saved) {
                    under = run.id;
                    // What was added to it is all it has of its own to go by.
                    const first = for (input.turns, 0..) |turn, index| {
                        if (turn.at == cursor) break index;
                    } else input.turns.len;
                    const next = behindAdded(input.turns, first, run);
                    if (next != first) {
                        cursor = placeOf(input, next);
                        asked = input.turns[next - 1].at;
                    }
                } else mark(&marks, run, goneAs(run));
                continue;
            }
            kept = false;
            const index = if (at == cursor) turnOf(input.turns, run) else null;
            if (run.finished) {
                // A turn that is not known to have been saved may be somebody
                // else's with the same input. It is shown as such.
                if (index != null and run.copy == .saved) {
                    const next = behindAdded(input.turns, index.? + 1, run);
                    cursor = placeOf(input, next);
                    under = run.id;
                    kept = true;
                    asked = input.turns[next - 1].at;
                } else mark(&marks, run, goneAs(run));
            } else if (index != null) {
                // The Run stays interrupted, and what it had saved is shown
                // under it, apart from what somebody else added.
                const end = placeOf(input, behindAdded(input.turns, index.? + 1, run));
                segments.appendAssumeCapacity(.{ .after_run_id = run.id, .first_message = cursor, .last_message = end - 1, .kind = .interrupted_run });
                cursor = end;
                under = run.id;
                kept = true;
                asked = null;
            }
        }
        // No turn begins behind MetaWork's last one, and yet somebody else wrote
        // last: they went on without asking anything, or had it answered again.
        // Where its own part ends cannot be told, so none of it is said to be.
        // The same where that turn was confirmed, and what it ended with was not:
        // one answer in the place of another leaves the count as it is.
        const known = if (asked) |at| at + 1 else if (input.own_tail == .unknown and cursor == own_count) questionBefore(input, own_count) else null;
        const begins = if (cursor == input.count and input.last_writer != .metawork) (if (known) |at| @min(at, input.count - 1) else cursor) else cursor;
        if (begins < input.count) segments.appendAssumeCapacity(.{
            .after_run_id = under,
            .first_message = begins,
            .last_message = input.count - 1,
            .kind = kindOf(input.last_writer),
        });
    }
    const owned = try segments.toOwnedSlice(allocator);
    errdefer allocator.free(owned);
    return .{ .drop_segments = drop_segments, .segments = owned, .marks = try marks.toOwnedSlice(allocator), .own_count = input.count };
}

/// Every Run that ended is known to be in the shared copy. Only then can the
/// shared copy stand in for a checkpoint without losing a turn unseen.
/// `finished` does not matter: an interrupted Run ended too.
pub fn allSaved(runs: []const OwnRun) bool {
    for (runs) |run| if (run.copy != .saved) return false;
    return true;
}

/// Whether every turn saved before `own_count` is still in its place, as far as
/// what was asked can be compared. An answer that is another one is not seen.
pub fn turnsKept(runs: []const OwnRun, turns: []const Turn, own_count: u64) bool {
    for (runs) |run| {
        const at = run.at orelse continue;
        if (at >= own_count or !run.finished or run.retries or run.copy != .saved) continue;
        const there = for (turns) |turn| {
            if (turn.at == at) break turn;
        } else return false;
        const asked = there.input orelse continue;
        if (!std.mem.eql(u8, &asked, &(run.input orelse continue))) return false;
    }
    return true;
}

/// What MetaWork confirmed last is still there, in front of anything new.
fn keepsOwn(input: Input) bool {
    if (input.count < input.own_count) return false;
    switch (input.own_tail) {
        .same => return true,
        .changed => return false,
        .unknown => {},
    }
    // Something new starts a turn. Otherwise the tail is in the middle of one.
    // Nothing new does not: an edit cut short leaves what came before it.
    if (input.count > input.own_count) for (input.turns) |turn| {
        if (turn.at == input.own_count) break;
    } else return false;
    // With no Run of MetaWork's own there, only others' parts are before it, and
    // what is stored of those is their place.
    for (input.runs) |run| {
        const at = run.at orelse continue;
        if (at >= input.own_count or !run.finished or run.retries or isOutside(run) or passedOver(input, run)) continue;
        if (turnOf(input.turns, run) == null) return false;
    }
    return true;
}

/// How much of what MetaWork confirmed last is there, when it was MetaWork that
/// went back in it: an edit whose rewind was written, and which the history
/// never heard of. The Runs before that place are all recognized in theirs, and
/// what comes after it, if anything, begins a turn there. Null when somebody
/// else wrote last, or when it cannot be told: then all of it is shown as it is
/// now.
fn shortenedTo(input: Input) ?u64 {
    if (input.last_writer != .metawork) return null;
    var last: ?OwnRun = null;
    const end = for (input.runs) |run| {
        const at = run.at orelse continue;
        if (!run.finished or run.retries or isOutside(run) or passedOver(input, run)) continue;
        // The first that is not there.
        if (run.copy != .saved or turnOf(input.turns, run) == null) break at;
        last = run;
    } else return null;
    // No edit takes out what others wrote.
    if (end >= input.own_count or end > input.count or end < input.placed_to) return null;
    if (end < input.count) for (input.turns) |turn| {
        if (turn.at == end) break;
    } else return null;
    // The last turn there may be the edited one, in the place of a turn there is
    // nothing to compare with.
    if (last) |run| if (run.input == null) return null;
    return end;
}

/// How far what comes before `own_count` is known for MetaWork's own where the
/// last message of it is not: to the end of what was asked last, and to where
/// that begins if it cannot be compared either. Null when others wrote the last
/// of it, or a Run that never ended did: that is stored as such already.
fn questionBefore(input: Input, own_count: u64) ?u64 {
    var last: ?OwnRun = null;
    for (input.runs) |run| if (run.at) |at| if (at < own_count and !isOutside(run)) {
        last = run;
    };
    const run = last orelse return null;
    if (!run.finished or run.at.? < input.placed_to) return null;
    return if (run.input == null and !run.retries) run.at.? else run.at.? + 1;
}

/// Whether nothing is to be looked for of `run`: AgentCore never had it, and the
/// Run that took its place is known there by what was asked. Where that cannot
/// be compared, whether others replaced it cannot be told either.
fn passedOver(input: Input, run: OwnRun) bool {
    if (run.unbegun) for (input.runs) |other| {
        if (other.id == run.id or other.at != run.at or other.input == null or other.copy != .saved) continue;
        if (turnOf(input.turns, other) != null) return true;
    };
    return false;
}

fn isOutside(run: OwnRun) bool {
    return run.copy == .left_out or run.copy == .rewound;
}

fn mark(marks: *std.ArrayList(Mark), run: OwnRun, copy: Copy) void {
    if (run.copy != copy) marks.appendAssumeCapacity(.{ .run = run.id, .copy = copy });
}

fn goneAs(run: OwnRun) Copy {
    return switch (run.copy) {
        .unknown, .unsaved, .left_out => .left_out,
        .saved, .rewound => .rewound,
    };
}

fn kindOf(writer: Writer) shared_session.SegmentKind {
    return switch (writer) {
        .metawork => .interrupted_run,
        .metacodes => .metacodes,
        .other => .other,
    };
}

fn turnOf(turns: []const Turn, run: OwnRun) ?usize {
    const at = run.at orelse return null;
    for (turns, 0..) |turn, index| if (turn.at == at) {
        // Without anything to compare, a turn that was saved in this very place
        // is taken for the one that is there.
        const there = turn.input orelse return null;
        const text = run.input orelse return if (run.copy == .saved) index else null;
        return if (std.mem.eql(u8, &there, &text)) index else null;
    };
    return null;
}

/// The first turn from `index` on that is not a message added to `run`. The
/// first that is another, or cannot be compared, may be somebody else's.
fn behindAdded(turns: []const Turn, index: usize, run: OwnRun) usize {
    var next = index;
    for (run.added) |added| {
        if (next == turns.len) break;
        const there = turns[next].input orelse break;
        if (!std.mem.eql(u8, &there, &(added orelse break))) break;
        next += 1;
    }
    return next;
}

/// Where that turn begins, or the conversation ends.
fn placeOf(input: Input, index: usize) u64 {
    return if (index < input.turns.len) input.turns[index].at else input.count;
}

fn lastRunBefore(runs: []const OwnRun, position: u64) ?u64 {
    var last: ?u64 = null;
    for (runs) |run| if (run.at) |at| if (at < position and !isOutside(run)) {
        last = run.id;
    };
    return last;
}

pub const EditBlock = enum {
    /// Something written elsewhere follows; a rewind would remove it too.
    continued_elsewhere,
    /// The message is not in the conversation.
    not_in_conversation,
};

/// Whether sharing keeps a message from being edited and sent again. The rules
/// of an unshared Task apply on top.
pub fn editBlock(run_id: u64, copy: Copy, segments: []const Segment) ?EditBlock {
    if (copy == .left_out or copy == .rewound) return .not_in_conversation;
    for (segments) |segment| if (segment.after_run_id) |after|
        if (after >= run_id) return .continued_elsewhere;
    return null;
}

const testing = std.testing;

/// The digest of the input numbered `text`.
fn said(text: u8) Digest {
    return @splat(text);
}

fn ran(id: u64, at: ?u64, copy: Copy) OwnRun {
    return .{ .id = id, .at = at, .input = said(@intCast(id)), .finished = true, .covered = true, .copy = copy };
}

/// One whose input the history cannot compare: a file's text, or a Skill's.
fn attached(id: u64, at: ?u64, copy: Copy) OwnRun {
    var run = ran(id, at, copy);
    run.input = null;
    return run;
}

fn again(id: u64, at: ?u64, copy: Copy) OwnRun {
    var run = attached(id, at, copy);
    run.retries = true;
    return run;
}

/// One stopped while it waited for AgentCore.
fn unbegun(id: u64, at: ?u64) OwnRun {
    var run = ran(id, at, .unknown);
    run.covered = false;
    run.unbegun = true;
    return run;
}

fn stopped(id: u64, at: ?u64) OwnRun {
    return .{ .id = id, .at = at, .input = said(@intCast(id)), .finished = false };
}

/// The Run, and what was added to it while it went.
fn with(run: OwnRun, added: []const ?Digest) OwnRun {
    var result = run;
    result.added = added;
    return result;
}

test "each part of the conversation is shown once, and as whose it is" {
    const Case = struct {
        name: []const u8,
        input: Input,
        marks: []const Mark = &.{},
        segments: []const Segment = &.{},
        drop: bool = false,
    };
    const two = [_]OwnRun{ ran(1, 0, .saved), ran(2, 2, .saved) };
    const three = [_]OwnRun{ ran(1, 0, .saved), ran(2, 2, .saved), ran(3, 4, .saved) };
    // What was added to a Run: one message, two, one the history cannot
    // compare, and one behind which there is such a one.
    const one_added = [_]?Digest{said(60)};
    const two_added = [_]?Digest{ said(60), said(61) };
    const unclear_added = [_]?Digest{null};
    const half_added = [_]?Digest{ said(60), null };
    for ([_]Case{
        .{
            .name = "nothing new",
            .input = .{ .way = .checkpoint, .runs = &two, .own_count = 4, .own_tail = .same, .count = 4, .turns = &.{}, .last_writer = .metawork },
        },
        .{
            .name = "MetaCodes went on",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 4, .own_tail = .same, .count = 8, .turns = &.{ .{ .at = 4, .input = said(50) }, .{ .at = 6, .input = said(51) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 4, .last_message = 7, .kind = .metacodes }},
        },
        .{
            .name = "another application went on",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 4, .own_tail = .same, .count = 5, .turns = &.{.{ .at = 4, .input = said(50) }}, .last_writer = .other },
            .segments = &.{.{ .after_run_id = 2, .first_message = 4, .last_message = 4, .kind = .other }},
        },
        .{
            .name = "a conversation of MetaCodes' own, opened here first",
            .input = .{ .way = .transcript, .runs = &.{}, .own_count = 0, .own_tail = .unknown, .count = 6, .turns = &.{.{ .at = 0, .input = said(50) }}, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = null, .first_message = 0, .last_message = 5, .kind = .metacodes }},
        },
        .{
            .name = "a Run with a result that no checkpoint has",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 2, .own_tail = .same, .count = 4, .turns = &.{.{ .at = 2, .input = said(2) }}, .last_writer = .metawork },
        },
        .{
            .name = "the same, and MetaCodes went on",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 2, .own_tail = .same, .count = 6, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 4, .input = said(50) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 4, .last_message = 5, .kind = .metacodes }},
        },
        .{
            .name = "the same, but MetaCodes rewound it and wrote its own",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 2, .own_tail = .same, .count = 4, .turns = &.{.{ .at = 2, .input = said(50) }}, .last_writer = .metacodes },
            .marks = &.{.{ .run = 2, .copy = .rewound }},
            .segments = &.{.{ .after_run_id = 1, .first_message = 2, .last_message = 3, .kind = .metacodes }},
        },
        .{
            .name = "an interrupted Run left what it had",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), stopped(2, 2) }, .own_count = 2, .own_tail = .same, .count = 5, .turns = &.{.{ .at = 2, .input = said(2) }}, .last_writer = .metawork },
            .segments = &.{.{ .after_run_id = 2, .first_message = 2, .last_message = 4, .kind = .interrupted_run }},
        },
        .{
            .name = "an interrupted Run, and MetaCodes went on",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), stopped(2, 2) }, .own_count = 2, .own_tail = .same, .count = 7, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 5, .input = said(50) } }, .last_writer = .metacodes },
            .segments = &.{
                .{ .after_run_id = 2, .first_message = 2, .last_message = 4, .kind = .interrupted_run },
                .{ .after_run_id = 2, .first_message = 5, .last_message = 6, .kind = .metacodes },
            },
        },
        .{
            .name = "an interrupted Run that left nothing",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), stopped(2, 2) }, .own_count = 2, .own_tail = .same, .count = 4, .turns = &.{.{ .at = 2, .input = said(50) }}, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 1, .first_message = 2, .last_message = 3, .kind = .metacodes }},
        },
        .{
            .name = "AgentCore added what was not saved",
            .input = .{ .way = .checkpoint, .runs = &.{ ran(1, 0, .saved), ran(2, 2, .unsaved) }, .own_count = 2, .own_tail = .same, .count = 4, .turns = &.{.{ .at = 2, .input = said(2) }}, .last_writer = .metawork },
            .marks = &.{.{ .run = 2, .copy = .saved }},
        },
        .{
            .name = "AgentCore rewrote the whole copy from the checkpoint",
            .input = .{ .way = .checkpoint, .runs = &.{ ran(1, 0, .saved), ran(2, 2, .unsaved) }, .own_count = 2, .own_tail = .changed, .count = 4, .turns = &.{}, .last_writer = .metawork },
            .marks = &.{.{ .run = 2, .copy = .saved }},
        },
        .{
            .name = "MetaCodes went on without the Run that was not saved",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), ran(2, 2, .unsaved) }, .own_count = 2, .own_tail = .same, .count = 4, .turns = &.{.{ .at = 2, .input = said(50) }}, .last_writer = .metacodes },
            .marks = &.{.{ .run = 2, .copy = .left_out }},
            .segments = &.{.{ .after_run_id = 1, .first_message = 2, .last_message = 3, .kind = .metacodes }},
        },
        .{
            .name = "the same, with the very same input",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), ran(2, 2, .unsaved) }, .own_count = 2, .own_tail = .same, .count = 4, .turns = &.{.{ .at = 2, .input = said(2) }}, .last_writer = .metacodes },
            .marks = &.{.{ .run = 2, .copy = .left_out }},
            .segments = &.{.{ .after_run_id = 1, .first_message = 2, .last_message = 3, .kind = .metacodes }},
        },
        .{
            .name = "MetaCodes rewound the last Run",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 4, .own_tail = .changed, .count = 2, .turns = &.{.{ .at = 0, .input = said(1) }}, .last_writer = .metacodes },
            .marks = &.{.{ .run = 2, .copy = .rewound }},
            .segments = &.{.{ .after_run_id = 2, .first_message = 0, .last_message = 1, .kind = .metacodes }},
            .drop = true,
        },
        .{
            .name = "MetaCodes rewound the last Run and wrote as much again",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 4, .own_tail = .changed, .count = 4, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(50) } }, .last_writer = .metacodes },
            .marks = &.{.{ .run = 2, .copy = .rewound }},
            .segments = &.{.{ .after_run_id = 2, .first_message = 0, .last_message = 3, .kind = .metacodes }},
            .drop = true,
        },
        .{
            .name = "MetaCodes rewound everything",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 4, .own_tail = .changed, .count = 0, .turns = &.{}, .last_writer = .metacodes },
            .marks = &.{ .{ .run = 1, .copy = .rewound }, .{ .run = 2, .copy = .rewound } },
            .drop = true,
        },
        .{
            .name = "fewer messages are a rewind, whatever the tail was said to be",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 4, .own_tail = .unknown, .count = 2, .turns = &.{.{ .at = 0, .input = said(1) }}, .last_writer = .metacodes },
            .marks = &.{.{ .run = 2, .copy = .rewound }},
            .segments = &.{.{ .after_run_id = 2, .first_message = 0, .last_message = 1, .kind = .metacodes }},
            .drop = true,
        },
        .{
            .name = "MetaWork went back itself, and the history does not know",
            .input = .{ .way = .transcript, .runs = &three, .own_count = 6, .own_tail = .changed, .count = 2, .turns = &.{.{ .at = 0, .input = said(1) }}, .last_writer = .metawork },
            .marks = &.{ .{ .run = 2, .copy = .rewound }, .{ .run = 3, .copy = .rewound } },
        },
        .{
            .name = "the same, to before its first turn",
            .input = .{ .way = .transcript, .runs = &three, .own_count = 6, .own_tail = .changed, .count = 0, .turns = &.{}, .last_writer = .metawork },
            .marks = &.{ .{ .run = 1, .copy = .rewound }, .{ .run = 2, .copy = .rewound }, .{ .run = 3, .copy = .rewound } },
        },
        .{
            .name = "the same, and the edited turn is there: only that is shown",
            .input = .{ .way = .transcript, .runs = &three, .own_count = 6, .own_tail = .changed, .count = 4, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(50) } }, .last_writer = .metawork },
            .marks = &.{ .{ .run = 2, .copy = .rewound }, .{ .run = 3, .copy = .rewound } },
            .segments = &.{.{ .after_run_id = 1, .first_message = 2, .last_message = 3, .kind = .interrupted_run }},
        },
        .{
            .name = "the same, behind what others wrote",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), ran(2, 4, .saved), ran(3, 6, .saved) }, .own_count = 8, .own_tail = .changed, .count = 6, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(50) }, .{ .at = 4, .input = said(2) } }, .last_writer = .metawork, .placed_after = 1, .placed_to = 4 },
            .marks = &.{.{ .run = 3, .copy = .rewound }},
        },
        .{
            .name = "part of what others wrote is gone, which no edit does",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), ran(2, 4, .saved) }, .own_count = 6, .own_tail = .changed, .count = 2, .turns = &.{.{ .at = 0, .input = said(1) }}, .last_writer = .metawork, .placed_after = 1, .placed_to = 4 },
            .marks = &.{.{ .run = 2, .copy = .rewound }},
            .segments = &.{.{ .after_run_id = 2, .first_message = 0, .last_message = 1, .kind = .interrupted_run }},
            .drop = true,
        },
        .{
            .name = "it cannot be told whether the last turn there is the edited one",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), attached(2, 2, .saved), ran(3, 4, .saved) }, .own_count = 6, .own_tail = .changed, .count = 4, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(50) } }, .last_writer = .metawork },
            .marks = &.{.{ .run = 3, .copy = .rewound }},
            .segments = &.{.{ .after_run_id = 3, .first_message = 0, .last_message = 3, .kind = .interrupted_run }},
            .drop = true,
        },
        .{
            .name = "an unknown tail behind Runs that are all recognized",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 4, .own_tail = .unknown, .count = 6, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(2) }, .{ .at = 4, .input = said(50) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 4, .last_message = 5, .kind = .metacodes }},
        },
        .{
            .name = "an unknown tail behind a Run that is not",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 4, .own_tail = .unknown, .count = 6, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(50) }, .{ .at = 4, .input = said(51) } }, .last_writer = .metacodes },
            .marks = &.{.{ .run = 2, .copy = .rewound }},
            .segments = &.{.{ .after_run_id = 2, .first_message = 0, .last_message = 5, .kind = .metacodes }},
            .drop = true,
        },
        .{
            .name = "an unknown tail behind a Run that never began, in whose place the next one is",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), unbegun(2, 2), ran(3, 2, .saved) }, .own_count = 4, .own_tail = .unknown, .count = 6, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(3) }, .{ .at = 4, .input = said(50) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 3, .first_message = 4, .last_message = 5, .kind = .metacodes }},
        },
        .{
            .name = "the same, and others replaced the one that is in its place",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), unbegun(2, 2), ran(3, 2, .saved) }, .own_count = 4, .own_tail = .unknown, .count = 6, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(50) }, .{ .at = 4, .input = said(51) } }, .last_writer = .metacodes },
            .marks = &.{ .{ .run = 2, .copy = .left_out }, .{ .run = 3, .copy = .rewound } },
            .segments = &.{.{ .after_run_id = 3, .first_message = 0, .last_message = 5, .kind = .metacodes }},
            .drop = true,
        },
        .{
            .name = "the same, and the one that is in its place cannot be compared",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), unbegun(2, 2), attached(3, 2, .saved) }, .own_count = 4, .own_tail = .unknown, .count = 6, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(77) }, .{ .at = 4, .input = said(50) } }, .last_writer = .metacodes },
            .marks = &.{.{ .run = 2, .copy = .left_out }},
            .segments = &.{.{ .after_run_id = 3, .first_message = 0, .last_message = 5, .kind = .metacodes }},
            .drop = true,
        },
        .{
            // Nothing was said of saving it, and it may have been there: that
            // something else is in its place is how a change is seen.
            .name = "an unknown tail behind a Run that began, which others may have replaced",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), ran(2, 2, .unknown), ran(3, 4, .saved) }, .own_count = 6, .own_tail = .unknown, .count = 8, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(50) }, .{ .at = 4, .input = said(3) }, .{ .at = 6, .input = said(51) } }, .last_writer = .metacodes },
            .marks = &.{.{ .run = 2, .copy = .left_out }},
            .segments = &.{.{ .after_run_id = 3, .first_message = 0, .last_message = 7, .kind = .metacodes }},
            .drop = true,
        },
        .{
            .name = "an edit the history never heard of, behind what others wrote and a Run that never began",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), unbegun(2, 2), ran(3, 2, .saved), ran(4, 6, .saved) }, .own_count = 8, .own_tail = .changed, .count = 6, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(3) }, .{ .at = 4, .input = said(50) } }, .last_writer = .metawork, .placed_after = 3, .placed_to = 6 },
            .marks = &.{.{ .run = 4, .copy = .rewound }},
        },
        .{
            .name = "an unknown tail behind what others wrote",
            .input = .{ .way = .transcript, .runs = &.{ran(3, 4, .saved)}, .own_count = 4, .own_tail = .unknown, .count = 8, .turns = &.{ .{ .at = 0, .input = said(50) }, .{ .at = 4, .input = said(3) }, .{ .at = 6, .input = said(51) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 3, .first_message = 6, .last_message = 7, .kind = .metacodes }},
        },
        .{
            .name = "an edit cut short, after what it replaced had left",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), stopped(3, 2) }, .own_count = 2, .own_tail = .unknown, .count = 2, .turns = &.{.{ .at = 0, .input = said(1) }}, .last_writer = .metawork },
        },
        .{
            .name = "the same, once it had been saved",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), stopped(3, 2) }, .own_count = 2, .own_tail = .unknown, .count = 4, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(3) } }, .last_writer = .metawork },
            .segments = &.{.{ .after_run_id = 3, .first_message = 2, .last_message = 3, .kind = .interrupted_run }},
        },
        .{
            .name = "an edit that was not saved before somebody went on",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), ran(2, 2, .saved), ran(3, 2, .unsaved) }, .own_count = 4, .own_tail = .same, .count = 6, .turns = &.{.{ .at = 4, .input = said(50) }}, .last_writer = .metacodes },
            .marks = &.{.{ .run = 3, .copy = .left_out }},
            .segments = &.{.{ .after_run_id = 3, .first_message = 4, .last_message = 5, .kind = .metacodes }},
        },
        .{
            .name = "an unknown tail in the middle of a turn",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 4, .own_tail = .unknown, .count = 6, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(2) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 0, .last_message = 5, .kind = .metacodes }},
            .drop = true,
        },
        .{
            .name = "a Run nothing was recorded of is not taken for its own",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), ran(2, 2, .unknown) }, .own_count = 2, .own_tail = .same, .count = 4, .turns = &.{.{ .at = 2, .input = said(2) }}, .last_writer = .metacodes },
            .marks = &.{.{ .run = 2, .copy = .left_out }},
            .segments = &.{.{ .after_run_id = 1, .first_message = 2, .last_message = 3, .kind = .metacodes }},
        },
        .{
            .name = "a Run saved with something the history cannot compare",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), attached(2, 2, .saved), ran(3, 4, .saved) }, .own_count = 2, .own_tail = .same, .count = 8, .turns = &.{ .{ .at = 2, .input = said(77) }, .{ .at = 4, .input = said(3) }, .{ .at = 6, .input = said(50) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 3, .first_message = 6, .last_message = 7, .kind = .metacodes }},
        },
        .{
            .name = "the same, never said to be saved",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), attached(2, 2, .unsaved) }, .own_count = 2, .own_tail = .same, .count = 4, .turns = &.{.{ .at = 2, .input = said(77) }}, .last_writer = .metacodes },
            .marks = &.{.{ .run = 2, .copy = .left_out }},
            .segments = &.{.{ .after_run_id = 1, .first_message = 2, .last_message = 3, .kind = .metacodes }},
        },
        .{
            .name = "MetaCodes rewound a later turn, and that one stayed",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), attached(2, 2, .saved), ran(3, 4, .saved) }, .own_count = 6, .own_tail = .changed, .count = 4, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(77) } }, .last_writer = .metacodes },
            .marks = &.{.{ .run = 3, .copy = .rewound }},
            .segments = &.{.{ .after_run_id = 3, .first_message = 0, .last_message = 3, .kind = .metacodes }},
            .drop = true,
        },
        .{
            // It has the message of the Run it tried again, and no turn begins
            // where its own would.
            .name = "a Run that tried the last one again",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), ran(2, 2, .saved), again(3, 3, .saved) }, .own_count = 2, .own_tail = .same, .count = 6, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 4, .input = said(50) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 3, .first_message = 4, .last_message = 5, .kind = .metacodes }},
        },
        .{
            .name = "the same, and MetaCodes rewound both",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), ran(2, 2, .saved), again(3, 3, .saved) }, .own_count = 4, .own_tail = .changed, .count = 2, .turns = &.{.{ .at = 0, .input = said(1) }}, .last_writer = .metacodes },
            .marks = &.{ .{ .run = 2, .copy = .rewound }, .{ .run = 3, .copy = .rewound } },
            .segments = &.{.{ .after_run_id = 3, .first_message = 0, .last_message = 1, .kind = .metacodes }},
            .drop = true,
        },
        .{
            // What a command in the background said, and what came of that.
            .name = "MetaCodes went on without asking, behind a Run no checkpoint has",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 2, .own_tail = .same, .count = 6, .turns = &.{.{ .at = 2, .input = said(2) }}, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 3, .last_message = 5, .kind = .metacodes }},
        },
        .{
            .name = "the same, with messages of a kind nobody here knows",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 2, .own_tail = .same, .count = 5, .turns = &.{.{ .at = 2, .input = said(2) }}, .last_writer = .other },
            .segments = &.{.{ .after_run_id = 2, .first_message = 3, .last_message = 4, .kind = .other }},
        },
        .{
            .name = "MetaCodes had the last Run answered again, and no checkpoint has it",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 2, .own_tail = .same, .count = 4, .turns = &.{.{ .at = 2, .input = said(2) }}, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 3, .last_message = 3, .kind = .metacodes }},
        },
        .{
            .name = "MetaCodes went on with what cannot be told, behind a Run no checkpoint has",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 2, .own_tail = .same, .count = 6, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 4, .input = null } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 4, .last_message = 5, .kind = .metacodes }},
        },
        .{
            .name = "the same, where the copy still names MetaWork as its writer",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 2, .own_tail = .same, .count = 6, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 4, .input = null } }, .last_writer = .metawork },
            .segments = &.{.{ .after_run_id = 2, .first_message = 4, .last_message = 5, .kind = .interrupted_run }},
        },
        .{
            .name = "what cannot be told is not taken for the Run whose place it has",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), attached(2, 2, .saved) }, .own_count = 2, .own_tail = .same, .count = 4, .turns = &.{.{ .at = 2, .input = null }}, .last_writer = .metacodes },
            .marks = &.{.{ .run = 2, .copy = .rewound }},
            .segments = &.{.{ .after_run_id = 1, .first_message = 2, .last_message = 3, .kind = .metacodes }},
        },
        .{
            // AgentCore asked the model to go on in the middle of it.
            .name = "a Run no checkpoint has, longer than an answer",
            .input = .{ .way = .transcript, .runs = &three, .own_count = 2, .own_tail = .same, .count = 6, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 4, .input = said(3) } }, .last_writer = .metawork },
        },
        .{
            .name = "the same, and it is the last",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 2, .own_tail = .same, .count = 8, .turns = &.{.{ .at = 2, .input = said(2) }}, .last_writer = .metawork },
        },
        .{
            // It has five messages: its question, a call and its result, what was
            // added, and the answer.
            .name = "a message was added to a Run no checkpoint has, and MetaCodes went on",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), with(ran(2, 2, .saved), &one_added) }, .own_count = 2, .own_tail = .same, .count = 9, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 5, .input = said(60) }, .{ .at = 7, .input = said(50) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 7, .last_message = 8, .kind = .metacodes }},
        },
        .{
            .name = "the same, behind the next Run of MetaWork's own",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), with(ran(2, 2, .saved), &one_added), ran(3, 7, .saved) }, .own_count = 2, .own_tail = .same, .count = 11, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 5, .input = said(60) }, .{ .at = 7, .input = said(3) }, .{ .at = 9, .input = said(50) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 3, .first_message = 9, .last_message = 10, .kind = .metacodes }},
        },
        .{
            .name = "a message was added to a Run no checkpoint has, and nobody else wrote",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), with(ran(2, 2, .saved), &one_added), ran(3, 7, .saved) }, .own_count = 2, .own_tail = .same, .count = 9, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 5, .input = said(60) }, .{ .at = 7, .input = said(3) } }, .last_writer = .metawork },
        },
        .{
            .name = "the same, and it is the last",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), with(ran(2, 2, .saved), &one_added) }, .own_count = 2, .own_tail = .same, .count = 7, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 5, .input = said(60) } }, .last_writer = .metawork },
        },
        .{
            .name = "two messages were added to it",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), with(ran(2, 2, .saved), &two_added), ran(3, 8, .saved) }, .own_count = 2, .own_tail = .same, .count = 10, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 5, .input = said(60) }, .{ .at = 6, .input = said(61) }, .{ .at = 8, .input = said(3) } }, .last_writer = .metawork },
        },
        .{
            .name = "a message was added to an interrupted Run, and MetaCodes went on",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), with(stopped(2, 2), &one_added) }, .own_count = 2, .own_tail = .same, .count = 9, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 5, .input = said(60) }, .{ .at = 7, .input = said(50) } }, .last_writer = .metacodes },
            .segments = &.{
                .{ .after_run_id = 2, .first_message = 2, .last_message = 6, .kind = .interrupted_run },
                .{ .after_run_id = 2, .first_message = 7, .last_message = 8, .kind = .metacodes },
            },
        },
        .{
            .name = "a message was added to a Run that tried the last one again",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), ran(2, 2, .saved), with(again(3, 3, .saved), &one_added) }, .own_count = 2, .own_tail = .same, .count = 9, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 5, .input = said(60) }, .{ .at = 7, .input = said(50) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 3, .first_message = 7, .last_message = 8, .kind = .metacodes }},
        },
        .{
            // Everything up to the added message is as it was.
            .name = "MetaCodes went on without asking, behind a Run a message was added to",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), with(ran(2, 2, .saved), &one_added) }, .own_count = 2, .own_tail = .same, .count = 9, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 5, .input = said(60) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 6, .last_message = 8, .kind = .metacodes }},
        },
        .{
            .name = "MetaCodes went back past the added message, and said something else",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), with(ran(2, 2, .saved), &one_added) }, .own_count = 2, .own_tail = .same, .count = 7, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 5, .input = said(50) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 5, .last_message = 6, .kind = .metacodes }},
        },
        .{
            // It is shown as what it may be, and so is all that follows.
            .name = "the added message cannot be compared",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), with(ran(2, 2, .saved), &unclear_added), ran(3, 7, .saved) }, .own_count = 2, .own_tail = .same, .count = 9, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 5, .input = said(60) }, .{ .at = 7, .input = said(3) } }, .last_writer = .metacodes },
            .marks = &.{.{ .run = 3, .copy = .rewound }},
            .segments = &.{.{ .after_run_id = 2, .first_message = 5, .last_message = 8, .kind = .metacodes }},
        },
        .{
            .name = "the same for the second one only",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), with(ran(2, 2, .saved), &half_added) }, .own_count = 2, .own_tail = .same, .count = 8, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 5, .input = said(60) }, .{ .at = 6, .input = said(61) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 6, .last_message = 7, .kind = .metacodes }},
        },
        .{
            .name = "what is where the added message was cannot be told",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), with(ran(2, 2, .saved), &one_added) }, .own_count = 2, .own_tail = .same, .count = 7, .turns = &.{ .{ .at = 2, .input = said(2) }, .{ .at = 5, .input = null } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 5, .last_message = 6, .kind = .metacodes }},
        },
        .{
            .name = "MetaCodes had the last Run answered again, and what it had ended with was never read",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 4, .own_tail = .unknown, .count = 4, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(2) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 3, .last_message = 3, .kind = .metacodes }},
        },
        .{
            .name = "the same, and MetaWork wrote last",
            .input = .{ .way = .transcript, .runs = &two, .own_count = 4, .own_tail = .unknown, .count = 4, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(2) } }, .last_writer = .metawork },
        },
        .{
            .name = "the same behind a Run that tried the last one again",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), ran(2, 2, .saved), again(3, 3, .saved) }, .own_count = 4, .own_tail = .unknown, .count = 4, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(2) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 3, .first_message = 3, .last_message = 3, .kind = .metacodes }},
        },
        .{
            .name = "the same behind a Run the history cannot compare",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), attached(2, 2, .saved) }, .own_count = 4, .own_tail = .unknown, .count = 4, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(77) } }, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 2, .first_message = 2, .last_message = 3, .kind = .metacodes }},
        },
        .{
            // They are in a segment already.
            .name = "the same where others wrote the last of what was confirmed",
            .input = .{ .way = .transcript, .runs = &.{ran(1, 0, .saved)}, .own_count = 4, .own_tail = .unknown, .count = 4, .turns = &.{ .{ .at = 0, .input = said(1) }, .{ .at = 2, .input = said(50) } }, .last_writer = .metacodes, .placed_after = 1, .placed_to = 4 },
        },
        .{
            .name = "a mark once made stays true",
            .input = .{ .way = .transcript, .runs = &.{ ran(1, 0, .saved), ran(2, 2, .left_out), ran(3, 4, .saved) }, .own_count = 6, .own_tail = .same, .count = 8, .turns = &.{.{ .at = 6, .input = said(50) }}, .last_writer = .metacodes },
            .segments = &.{.{ .after_run_id = 3, .first_message = 6, .last_message = 7, .kind = .metacodes }},
        },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var adoption = try adopt(testing.allocator, case.input);
        defer adoption.deinit(testing.allocator);
        try testing.expectEqualDeep(case.marks, @as([]const Mark, adoption.marks));
        try testing.expectEqualDeep(case.segments, @as([]const Segment, adoption.segments));
        try testing.expectEqual(case.drop, adoption.drop_segments);
        try testing.expectEqual(case.input.count, adoption.own_count);
        var previous: ?Segment = null;
        for (adoption.segments) |segment| {
            try testing.expect(segment.valid(previous));
            previous = segment;
        }
    }
}

test "only Runs that are all known to be saved let the shared copy stand in" {
    try testing.expect(allSaved(&.{}));
    try testing.expect(allSaved(&.{ ran(1, 0, .saved), ran(2, 2, .saved) }));
    for ([_]Copy{ .unknown, .unsaved, .left_out, .rewound }) |copy|
        try testing.expect(!allSaved(&.{ ran(1, 0, .saved), ran(2, 2, copy) }));
    // A Task from before Runs were marked, and one that was interrupted.
    try testing.expect(!allSaved(&.{ ran(1, 0, .unknown), ran(2, 2, .unknown) }));
    try testing.expect(!allSaved(&.{ ran(1, 0, .saved), stopped(2, 2) }));
}

test "adoption gives back its memory when it runs out" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const runs = [_]OwnRun{ ran(1, 0, .saved), ran(2, 2, .saved) };
            var adoption = try adopt(allocator, .{ .way = .transcript, .runs = &runs, .own_count = 4, .own_tail = .changed, .count = 2, .turns = &.{}, .last_writer = .metacodes });
            adoption.deinit(allocator);
        }
    }.run, .{});
}

test "a message can be edited until something written elsewhere follows it" {
    const foreign: Segment = .{ .after_run_id = 2, .first_message = 4, .last_message = 5, .kind = .metacodes };
    const first: Segment = .{ .after_run_id = null, .first_message = 0, .last_message = 1, .kind = .metacodes };
    const Case = struct { run: OwnRun, segments: []const Segment, block: ?EditBlock };
    for ([_]Case{
        .{ .run = ran(1, 0, .saved), .segments = &.{}, .block = null },
        .{ .run = ran(1, 0, .saved), .segments = &.{foreign}, .block = .continued_elsewhere },
        .{ .run = ran(2, 2, .saved), .segments = &.{foreign}, .block = .continued_elsewhere },
        .{ .run = ran(3, 6, .saved), .segments = &.{foreign}, .block = null },
        // Everything of the Task's own came after it.
        .{ .run = ran(1, 2, .saved), .segments = &.{first}, .block = null },
        .{ .run = ran(3, 6, .rewound), .segments = &.{}, .block = .not_in_conversation },
        .{ .run = ran(3, 6, .left_out), .segments = &.{}, .block = .not_in_conversation },
        .{ .run = ran(3, 6, .unsaved), .segments = &.{}, .block = null },
    }) |case| try testing.expectEqual(case.block, editBlock(case.run.id, case.run.copy, case.segments));
}
