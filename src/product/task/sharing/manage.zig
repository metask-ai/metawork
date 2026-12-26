//! Renaming, archiving and deleting a shared conversation, which both sides
//! show: what is written where, and what AgentCore's answer means. Pure, like
//! the rest of `sharing`.

const std = @import("std");
const facts = @import("facts.zig");
const machine = @import("machine.zig");
const opening = @import("opening.zig");
const shared_session = @import("product_task_shared_session");

const ContentId = facts.ContentId;

/// What AgentCore keeps of a title. MetaWork's may be longer.
pub const max_title_bytes = 256;

pub const Change = enum { rename, archive, delete };

/// Whether the user may start `change` now. A Task that is not on screen has
/// not been looked at: AgentCore, which takes the lock, answers for it.
pub fn allowed(state: machine.State, change: Change, now_ms: i64) bool {
    if (state == .closed) return true;
    // Nobody has looked yet, or no look could tell. AgentCore judges with the
    // lock, and says why not.
    if (state == .viewer and state.viewer.remote == .unobserved and state.viewer.opening == null) return true;
    const controls = machine.controlsOf(state, now_ms);
    return switch (change) {
        .rename => controls.rename,
        .archive => controls.archive,
        .delete => controls.delete,
    };
}

// Titles and the archive mark.

/// The part of a title both sides can keep, cut between characters.
pub fn sharedTitle(title: []const u8) []const u8 {
    if (title.len <= max_title_bytes) return title;
    var end: usize = max_title_bytes;
    while (end > 0 and title[end] & 0xc0 == 0x80) end -= 1;
    return std.mem.trimEnd(u8, title[0..end], " ");
}

/// What to do with a value both sides have, by who changed it since they last
/// agreed.
pub const Merge = enum {
    /// Both agree, and that is on record.
    none,
    /// Both agree already: only record it.
    record,
    /// MetaWork's goes to the shared copy. Also when both were changed.
    push,
    /// The shared copy's comes here.
    take,
};

/// Who gave a Task its title.
pub const Giver = enum {
    /// The user, in MetaWork.
    user,
    /// The model that was asked for one, or another application.
    other,
    /// It was only made up from the first message, or there is none.
    nobody,

    /// Whether another title, given elsewhere, goes before one of this giver
    /// while both sides have not agreed on any. Of two names that people gave
    /// MetaWork's stays.
    pub fn yields(self: Giver, to_user: bool) bool {
        return switch (self) {
            .user => false,
            .other => to_user,
            .nobody => true,
        };
    }
};

/// A title the shared copy was given: by a person, or else by the model.
pub const SharedTitle = struct { text: []const u8, by_user: bool };

/// `synced` is null before the first agreement: then who gave each title
/// decides. AgentCore's own guess was given by nobody: `shared` is null while
/// the other side has no other.
pub fn mergeTitle(local: []const u8, giver: Giver, synced: ?[]const u8, shared: ?SharedTitle) Merge {
    const mine = sharedTitle(local);
    const theirs = shared orelse return if (synced) |last|
        (if (std.mem.eql(u8, mine, last)) .none else .push)
    else
        .push;
    if (std.mem.eql(u8, mine, theirs.text))
        return if (synced != null and std.mem.eql(u8, synced.?, mine)) .none else .record;
    const last = synced orelse return if (giver.yields(theirs.by_user)) .take else .push;
    return if (std.mem.eql(u8, mine, last)) .take else .push;
}

pub fn mergeArchived(local: bool, synced: ?bool, shared: bool) Merge {
    if (local == shared) return if (synced == local) .none else .record;
    const last = synced orelse return .push;
    return if (local == last) .take else .push;
}

// Answers.

/// What AgentCore's answer to one of the three calls means. Whoever makes the
/// call translates it; a status nobody knows is `in_use`.
pub const Answer = union(enum) {
    done,
    /// The session is not there. What it holds says how much that is worth.
    missing: opening.AbsenceFacts,
    in_use,
    handing_over,
    /// Somebody wrote since the version the deletion was asked for. Nothing
    /// was deleted. Null when AgentCore did not name the version there now.
    content_changed: ?ContentId,
    /// The session has a title that goes before the one asked for. Nothing was
    /// written.
    titled,
    newer_format,
    /// A Run, or the opening of the Session, is in the way.
    busy,
    root: facts.RootProblem,
    /// The Task's own directory is gone, and AgentCore finds a session by it.
    workspace_missing,
    /// Refused, with nothing changed.
    failed,
    /// Nobody can say whether it happened. All three can be asked again.
    unknown,
};

/// Why a change did not happen, to tell the user.
pub const Why = enum {
    in_use,
    handing_over,
    content_changed,
    /// Another copy of it, in MetaCodes' earlier directory, holds something
    /// else. Asking again changes nothing: it is settled in MetaCodes.
    copies_differ,
    newer_format,
    busy,
    root_unavailable,
    root_moved,
    root_emptied,
    /// It was deleted elsewhere.
    deleted,
    workspace_missing,
    /// AgentCore could not be asked, or did not answer.
    no_answer,
    failed,
};

pub fn whyRoot(problem: facts.RootProblem) Why {
    return switch (problem) {
        .unavailable => .root_unavailable,
        .moved => .root_moved,
        .emptied => .root_emptied,
    };
}

/// How long to wait before asking again after an answer nobody can read.
pub const unknown_retry_ms: i64 = 2_000;

/// What follows the deletion of the shared copy. The history already says
/// that the Task is being deleted.
pub const AfterDelete = union(enum) {
    /// The shared copy is gone: the Task follows.
    remove_task,
    /// Nothing was deleted and nothing will be: the mark is taken back.
    take_back: Why,
    /// Nothing can be said about the shared copy. The mark, the Task and its
    /// binding stay, and it is asked again when the user says so or at the
    /// next start.
    hold: Why,
    /// Asked again after `unknown_retry_ms`; held once that did not help.
    again,
};

/// `asked` is the version the deletion named.
pub fn afterDelete(answer: Answer, asked: ContentId) AfterDelete {
    return switch (answer) {
        .done => .remove_task,
        // The user asked for it to go. In a folder that can be read, and is
        // the Task's own, not being there is enough: deleted elsewhere or by
        // an earlier attempt, or never made.
        .missing => |absence| switch (absence.root) {
            .usable => .remove_task,
            .unavailable => .{ .hold = .root_unavailable },
            .moved => .{ .hold = .root_moved },
        },
        .root => |problem| .{ .hold = whyRoot(problem) },
        .in_use => .{ .take_back = .in_use },
        .handing_over => .{ .take_back = .handing_over },
        // The version asked for is the one there, so it is another copy that
        // differs (AgentCore's delete_session).
        .content_changed => |found| .{ .take_back = if (found != null and found.?.eql(asked)) .copies_differ else .content_changed },
        .newer_format => .{ .take_back = .newer_format },
        .busy => .{ .take_back = .busy },
        .workspace_missing => .{ .take_back = .workspace_missing },
        .failed, .titled => .{ .take_back = .failed },
        .unknown => .again,
    };
}

/// What follows archiving the shared copy. The Task's own mark is not changed
/// before this.
pub const AfterArchive = union(enum) {
    /// Change the Task's mark and what both agree on, in one commit.
    commit,
    /// There is no shared copy to agree with, or nobody can get at it now:
    /// change the Task's mark alone. A copy that is there gets it after the next
    /// look, as MetaWork's change since both sides agreed (`mergeArchived`).
    commit_local,
    refuse: Why,
};

/// `kept_apart`: the history can tell the Task's mark from the copy's, as both
/// sides agreed on one before, or no copy was made.
pub fn afterArchive(answer: Answer, kept_apart: bool) AfterArchive {
    return switch (answer) {
        .done => .commit,
        .missing => |absence| switch (opening.judgeAbsence(absence)) {
            .not_created => .commit_local,
            .deleted => .{ .refuse = .deleted },
            .root => |problem| .{ .refuse = whyRoot(problem) },
            .present => unreachable,
        },
        // Where the marks are not kept apart, the next look would take the
        // copy's old one for a change of the other side's.
        .workspace_missing => if (kept_apart) .commit_local else .{ .refuse = .workspace_missing },
        // Had it happened, the next look finds it and the Task follows.
        .unknown => .{ .refuse = .failed },
        else => .{ .refuse = whyNot(answer) },
    };
}

/// What follows renaming the shared copy. The Task has its title already.
pub const AfterRename = enum {
    /// Record the title that was written as what both agree on.
    record,
    /// The title that is there becomes the Task's.
    take,
    /// There is no shared copy yet. Its first Run brings the title.
    not_yet,
    /// Wait until the conversation can be written again.
    wait,
    /// Asking again would be answered the same: leave it until the title or
    /// the state changes.
    give_up,
};

pub fn afterRename(answer: Answer) AfterRename {
    return switch (answer) {
        .done => .record,
        .titled => .take,
        .missing => |absence| switch (opening.judgeAbsence(absence)) {
            .not_created => .not_yet,
            else => .give_up,
        },
        .in_use, .handing_over, .busy, .unknown => .wait,
        .content_changed, .newer_format, .root, .workspace_missing, .failed => .give_up,
    };
}

fn whyNot(answer: Answer) Why {
    return switch (answer) {
        .in_use => .in_use,
        .handing_over => .handing_over,
        .content_changed => .content_changed,
        .newer_format => .newer_format,
        .busy => .busy,
        .root => |problem| whyRoot(problem),
        .workspace_missing => .workspace_missing,
        .done, .missing, .titled, .failed, .unknown => .failed,
    };
}

/// What the Task was when AgentCore was asked. A Task that is idle again after
/// a turn is not as it was before.
pub const When = struct {
    code: machine.Code,
    idle_since_ms: ?i64,

    pub fn of(state: machine.State) When {
        return .{
            .code = machine.codeOf(state),
            .idle_since_ms = if (state == .writer and state.writer == .idle) state.writer.idle.since_ms else null,
        };
    }
};

/// What is under way for one Task. Runtime-only: the history has the mark of
/// a deletion, and a title or an archive mark that differs from what both
/// sides agreed on says the rest.
pub const Progress = struct {
    deletion: Deletion = .unmarked,
    /// The deletion was going on when MetaWork last ended. It is for what the
    /// history names, not for what is on screen since.
    resumed: bool = false,
    /// The version the last deletion found instead of the one it was for. The
    /// user was told, so the next one is for this.
    found: ?ContentId = null,
    /// The archive mark the user asked for, until both sides have it.
    archive: ?bool = null,
    /// The change AgentCore is being asked for. `serial` is new for each.
    /// `by_itself`: nobody asked for it, and nobody is told how it went.
    asking: ?struct { serial: u64, change: Change, when: ?When = null, by_itself: bool = false } = null,
    /// The `serial` of the last change that was asked for, also once it is over.
    asked: u64 = 0,
    /// The title that could not be written, and what the Task was then. The
    /// same is not tried twice, but for a Session that was busy: it is not for
    /// long, and is asked again from `again_ms` on.
    rename_tried: ?struct { title: u64, when: When, again_ms: ?i64 = null } = null,
    /// The Task is from before MetaWork started, and no look has told since
    /// what title the shared copy has: another application may have given one.
    title_unseen: bool = false,
    /// The Task is from before MetaWork started, and nobody has asked since for
    /// an archive mark only the Task had then.
    archive_unasked: bool = false,
    /// The last change that did not happen, for the user.
    refused: ?struct { change: Change, why: Why } = null,

    pub const Deletion = enum {
        /// The history does not say yet that the Task is being deleted.
        unmarked,
        /// It does. The shared copy is next.
        marked,
        /// Nothing can be said about the shared copy (`refused` says why).
        /// Everything stays until it is asked again.
        held,
        /// The shared copy is gone. The Task is next.
        gone,
    };
};

/// The version a deletion is asked for, so that nothing the user could not
/// have seen goes with it. A deletion that a start goes on with has only what
/// is stored. Never null: with nothing known, only a session that never held
/// a conversation is deleted.
pub fn expectedContent(binding: *const shared_session.Binding, seen: ?ContentId) ContentId {
    if (seen) |id| return id;
    const own = binding.own orelse return facts.never_saved;
    return ContentId.of(own.content_id) orelse facts.never_saved;
}

/// What the user can do about a shared conversation that is not there. No
/// problem with the whole folder offers to delete anything.
pub const Remedies = struct {
    retry: bool = false,
    /// From what MetaWork kept itself. The Task and its binding stay.
    copy_as_new: bool = false,
    /// Go on in MetaWork alone.
    keep_unshared: bool = false,
    delete: bool = false,
};

pub fn remediesOf(observation: facts.Observation) Remedies {
    return switch (observation) {
        .present, .not_created => .{},
        .deleted => .{ .keep_unshared = true, .delete = true },
        .root => |problem| switch (problem) {
            .unavailable, .emptied => .{ .retry = true, .copy_as_new = true },
            .moved => .{},
        },
    };
}

const testing = std.testing;

test "a title is cut to what both sides keep, between characters" {
    try testing.expectEqualStrings("short", sharedTitle("short"));
    const exact = "a" ** 256;
    try testing.expectEqualStrings(exact, sharedTitle(exact));
    try testing.expectEqualStrings(exact, sharedTitle(exact ++ "b"));
    // 85 three-byte characters are 255 bytes; the 86th does not fit whole.
    try testing.expectEqualStrings("字" ** 85, sharedTitle("字" ** 90));
    try testing.expectEqualStrings("a" ** 255, sharedTitle("a" ** 255 ++ " tail"));
}

test "who changed the title decides whose counts" {
    const Case = struct { local: []const u8, giver: Giver = .user, synced: ?[]const u8, shared: ?[]const u8, merge: Merge };
    for ([_]Case{
        .{ .local = "A", .synced = "A", .shared = "A", .merge = .none },
        .{ .local = "B", .synced = "A", .shared = "A", .merge = .push },
        .{ .local = "A", .synced = "A", .shared = "B", .merge = .take },
        .{ .local = "B", .synced = "A", .shared = "C", .merge = .push },
        // Written there, and MetaWork ended before it recorded that.
        .{ .local = "B", .synced = "A", .shared = "B", .merge = .record },
        .{ .local = "A", .synced = null, .shared = "A", .merge = .record },
        .{ .local = "A", .synced = null, .shared = "B", .merge = .push },
        .{ .local = "A", .synced = null, .shared = null, .merge = .push },
        // Once both agreed on one it no longer matters who gave which.
        .{ .local = "A", .giver = .nobody, .synced = "A", .shared = "B", .merge = .take },
        .{ .local = "B", .giver = .other, .synced = "A", .shared = "C", .merge = .push },
        .{ .local = "A", .synced = "A", .shared = null, .merge = .none },
        .{ .local = "B", .synced = "A", .shared = null, .merge = .push },
        // Longer than the other side keeps, and nothing changed.
        .{ .local = "a" ** 300, .synced = "a" ** 256, .shared = "a" ** 256, .merge = .none },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        for ([_]bool{ true, false }) |by_user| {
            const shared: ?SharedTitle = if (case.shared) |text| .{ .text = text, .by_user = by_user } else null;
            try testing.expectEqual(case.merge, mergeTitle(case.local, case.giver, case.synced, shared));
        }
    }
}

test "before both sides agree on a title, who gave each decides" {
    const Case = struct { giver: Giver, theirs: enum { by_user, by_model, guessed }, merge: Merge };
    for ([_]Case{
        .{ .giver = .user, .theirs = .by_user, .merge = .push },
        .{ .giver = .user, .theirs = .by_model, .merge = .push },
        .{ .giver = .user, .theirs = .guessed, .merge = .push },
        .{ .giver = .other, .theirs = .by_user, .merge = .take },
        .{ .giver = .other, .theirs = .by_model, .merge = .push },
        .{ .giver = .other, .theirs = .guessed, .merge = .push },
        .{ .giver = .nobody, .theirs = .by_user, .merge = .take },
        .{ .giver = .nobody, .theirs = .by_model, .merge = .take },
        .{ .giver = .nobody, .theirs = .guessed, .merge = .push },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        const theirs: ?SharedTitle = if (case.theirs == .guessed) null else .{ .text = "theirs", .by_user = case.theirs == .by_user };
        try testing.expectEqual(case.merge, mergeTitle("mine", case.giver, null, theirs));
        // The same title is no other one, whoever gave it.
        if (theirs) |given| try testing.expectEqual(.record, mergeTitle("mine", case.giver, null, .{ .text = "mine", .by_user = given.by_user }));
    }
}

test "who changed the archive mark decides whose counts" {
    const Case = struct { bool, ?bool, bool, Merge };
    for ([_]Case{
        .{ false, false, false, .none },
        .{ true, false, false, .push },
        // Also a crash between the shared copy's mark and the Task's own.
        .{ false, false, true, .take },
        .{ true, false, true, .record },
        .{ false, null, false, .record },
        .{ true, null, false, .push },
        .{ false, null, true, .push },
        .{ false, true, false, .record },
        .{ true, true, false, .take },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        try testing.expectEqual(case[3], mergeArchived(case[0], case[1], case[2]));
    }
}

const deleted: opening.AbsenceFacts = .{ .root = .usable, .published = true, .deleted = true };

test "only a deleted or a never made copy lets the Task go" {
    const Case = struct { answer: Answer, next: AfterDelete };
    for ([_]Case{
        .{ .answer = .done, .next = .remove_task },
        .{ .answer = .{ .missing = deleted }, .next = .remove_task },
        .{ .answer = .{ .missing = .{ .root = .usable, .published = false } }, .next = .remove_task },
        // The user asked for it to go, whoever made it go.
        .{ .answer = .{ .missing = .{ .root = .usable, .published = true } }, .next = .remove_task },
        .{ .answer = .{ .missing = .{ .root = .unavailable, .published = true } }, .next = .{ .hold = .root_unavailable } },
        // Not even when the session may never have been made.
        .{ .answer = .{ .missing = .{ .root = .unavailable, .published = false } }, .next = .{ .hold = .root_unavailable } },
        .{ .answer = .{ .missing = .{ .root = .moved, .published = true } }, .next = .{ .hold = .root_moved } },
        .{ .answer = .{ .root = .unavailable }, .next = .{ .hold = .root_unavailable } },
        .{ .answer = .{ .root = .moved }, .next = .{ .hold = .root_moved } },
        .{ .answer = .in_use, .next = .{ .take_back = .in_use } },
        .{ .answer = .handing_over, .next = .{ .take_back = .handing_over } },
        .{ .answer = .{ .content_changed = null }, .next = .{ .take_back = .content_changed } },
        .{ .answer = .{ .content_changed = ContentId.of("9:c:d").? }, .next = .{ .take_back = .content_changed } },
        .{ .answer = .{ .content_changed = ContentId.of("9:a:b").? }, .next = .{ .take_back = .copies_differ } },
        .{ .answer = .newer_format, .next = .{ .take_back = .newer_format } },
        .{ .answer = .busy, .next = .{ .take_back = .busy } },
        .{ .answer = .workspace_missing, .next = .{ .take_back = .workspace_missing } },
        .{ .answer = .failed, .next = .{ .take_back = .failed } },
        .{ .answer = .unknown, .next = .again },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        try testing.expectEqualDeep(case.next, afterDelete(case.answer, ContentId.of("9:a:b").?));
    }
}

test "the Task is archived only after its shared copy" {
    const Case = struct { answer: Answer, next: AfterArchive };
    for ([_]Case{
        .{ .answer = .done, .next = .commit },
        .{ .answer = .{ .missing = .{ .root = .usable, .published = false } }, .next = .commit_local },
        .{ .answer = .{ .missing = deleted }, .next = .{ .refuse = .deleted } },
        .{ .answer = .{ .missing = .{ .root = .usable, .published = true } }, .next = .{ .refuse = .root_emptied } },
        .{ .answer = .{ .missing = .{ .root = .unavailable, .published = false } }, .next = .{ .refuse = .root_unavailable } },
        .{ .answer = .{ .root = .moved }, .next = .{ .refuse = .root_moved } },
        .{ .answer = .in_use, .next = .{ .refuse = .in_use } },
        .{ .answer = .handing_over, .next = .{ .refuse = .handing_over } },
        .{ .answer = .busy, .next = .{ .refuse = .busy } },
        .{ .answer = .newer_format, .next = .{ .refuse = .newer_format } },
        .{ .answer = .failed, .next = .{ .refuse = .failed } },
        .{ .answer = .unknown, .next = .{ .refuse = .failed } },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        for ([_]bool{ true, false }) |kept_apart| try testing.expectEqualDeep(case.next, afterArchive(case.answer, kept_apart));
    }
    // Its Workspace is gone, and AgentCore finds a session by that.
    try testing.expectEqualDeep(AfterArchive.commit_local, afterArchive(.workspace_missing, true));
    try testing.expectEqualDeep(AfterArchive{ .refuse = .workspace_missing }, afterArchive(.workspace_missing, false));
}

test "a title that could not be written waits, or is left" {
    const Case = struct { answer: Answer, next: AfterRename };
    for ([_]Case{
        .{ .answer = .done, .next = .record },
        .{ .answer = .titled, .next = .take },
        .{ .answer = .{ .missing = .{ .root = .usable, .published = false } }, .next = .not_yet },
        .{ .answer = .{ .missing = deleted }, .next = .give_up },
        .{ .answer = .in_use, .next = .wait },
        .{ .answer = .handing_over, .next = .wait },
        .{ .answer = .busy, .next = .wait },
        .{ .answer = .unknown, .next = .wait },
        .{ .answer = .failed, .next = .give_up },
        .{ .answer = .{ .root = .unavailable }, .next = .give_up },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        try testing.expectEqual(case.next, afterRename(case.answer));
    }
}

test "a deletion names the version seen, else the one confirmed, else none" {
    const allocator = testing.allocator;
    var binding: shared_session.Binding = try .init(allocator, "0123456789abcdef01234567".*, .metawork, "/shared");
    defer binding.deinit(allocator);
    try testing.expectEqualStrings("none", expectedContent(&binding, null).slice());
    try binding.setOwn(allocator, "120:ab:cd", 4, null);
    try testing.expectEqualStrings("120:ab:cd", expectedContent(&binding, null).slice());
    try testing.expectEqualStrings("240:ab:cd", expectedContent(&binding, ContentId.of("240:ab:cd").?).slice());
}

test "nothing offers to delete while the whole folder is in question" {
    for (std.enums.values(facts.RootProblem)) |problem| {
        const remedies = remediesOf(.{ .root = problem });
        try testing.expect(!remedies.delete and !remedies.keep_unshared);
    }
    try testing.expectEqualDeep(Remedies{ .keep_unshared = true, .delete = true }, remediesOf(.deleted));
    try testing.expectEqualDeep(Remedies{ .retry = true, .copy_as_new = true }, remediesOf(.{ .root = .emptied }));
}

test "a Task off screen may be changed, and one in use elsewhere may not" {
    for (std.enums.values(Change)) |change| {
        try testing.expect(allowed(.closed, change, 0));
        // On screen, and no look has told anything: AgentCore is asked.
        try testing.expect(allowed(.{ .viewer = .{} }, change, 0));
        try testing.expect(!allowed(.{ .viewer = .{ .opening = .{ .message = null } } }, change, 0));
        try testing.expect(!allowed(.{ .viewer = .{ .remote = .{ .held = .{} }, .observed_at_ms = 0 } }, change, 0));
        try testing.expect(allowed(.{ .viewer = .{ .remote = .free, .observed_at_ms = 0 } }, change, 0));
        try testing.expect(allowed(.{ .writer = .{ .idle = .{ .since_ms = 0 } } }, change, 0));
        try testing.expectEqual(change == .delete, allowed(.{ .viewer = .{ .remote = .deleted, .observed_at_ms = 0 } }, change, 0));
        try testing.expect(!allowed(.{ .viewer = .{ .remote = .{ .root = .unavailable }, .observed_at_ms = 0 } }, change, 0));
    }
}
