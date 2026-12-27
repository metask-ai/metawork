//! Which way a shared conversation is opened, and what follows AgentCore's
//! answer. The conversation on disk decides; the checkpoint is used only while
//! AgentCore finds that nobody else wrote.

const std = @import("std");
const facts = @import("facts.zig");
const shared_session = @import("product_task_shared_session");
const Answer = facts.Answer;

/// A missing session means different things. Only AgentCore knows that one of
/// them was deleted: it keeps a mark of that.
pub const AbsenceFacts = struct {
    root: enum { usable, unavailable, moved },
    published: bool,
    /// AgentCore said so in as many words.
    deleted: bool = false,
};

pub fn judgeAbsence(absence: AbsenceFacts) facts.Observation {
    switch (absence.root) {
        .unavailable => return .{ .root = .unavailable },
        .moved => return .{ .root = .moved },
        .usable => {},
    }
    if (absence.deleted) return .deleted;
    return if (absence.published) .{ .root = .emptied } else .not_created;
}

/// One way to open the session. Each sets the sync gate.
pub const Way = enum {
    /// Create it under the stored id.
    fresh,
    /// `initialize` from the checkpoint, recording to the shared copy.
    checkpoint,
    /// Open what is on disk by its id.
    transcript,
};

/// Whether new Tasks are shared is not among these: a Task that has a binding
/// goes on being shared.
pub const PlanFacts = struct {
    /// Null: the Task is not shared.
    binding: ?*const shared_session.Binding,
    has_checkpoint: bool,
    /// `adoption.allSaved`, and no compaction is waiting to be saved. False
    /// also when that is not known.
    all_saved: bool = false,
    /// The user chose the shared copy over a checkpoint that cannot be used.
    from_copy: bool = false,
    /// The checkpoint was exported for a Session that saves nothing, since the
    /// copy had got too large by then. AgentCore binds none of those to a copy.
    unbound: bool = false,
    /// The Task has a Run, or something of it was saved there. False also says
    /// that nothing is lost when it goes on without sharing.
    begun: bool = true,
    observation: facts.Observation,
    /// The version on screen, when one is.
    shown: ?facts.ContentId = null,
};

pub const Plan = union(enum) {
    /// Not a shared Task: MetaWork's own recovery applies, unchanged.
    not_shared,
    open: Attempt,
    in_use,
    handing_over,
    newer_format,
    deleted,
    too_large,
    root: facts.RootProblem,
    deleting,
};

pub fn plan(input: PlanFacts) Plan {
    const binding = input.binding orelse return .not_shared;
    if (binding.deleting) return .deleting;
    var chosen = choose(input, binding);
    if (chosen == .open) chosen.open.begun = input.begun or binding.published;
    return chosen;
}

fn choose(input: PlanFacts, binding: *const shared_session.Binding) Plan {
    const present = switch (input.observation) {
        .root => |problem| return .{ .root = problem },
        .deleted => return .deleted,
        .not_created => return .{ .open = unmade(input) },
        .present => |present| present,
    };
    if (!present.format_supported) return .newer_format;
    if (present.holder != null) return .in_use;
    if (present.request) |request| if (!request.mine) return .handing_over;
    if (present.hint.bytes > facts.max_copy_bytes) return .too_large;
    // A directory with only a lock file is a session that was never made.
    if (!binding.published and present.hint.messages == 0 and present.hint.bytes == 0) return .{ .open = unmade(input) };
    if (!input.has_checkpoint or input.from_copy or (input.unbound and input.all_saved)) return .{ .open = .init(.transcript, binding.published) };
    // The checkpoint would be refused, so the call is saved. With something of
    // MetaWork's own unsaved, only AgentCore can tell whether it still fits.
    if (input.all_saved) if (binding.own) |own|
        if (input.shown) |shown| if (!std.mem.eql(u8, own.content_id, shown.slice())) return .{ .open = .init(.transcript, binding.published) };
    var attempt: Attempt = .init(.checkpoint, binding.published);
    attempt.copy_is_whole = input.all_saved;
    attempt.remembered = true;
    return .{ .open = attempt };
}

/// Nothing is saved there. A checkpoint may be all there is of the turns that
/// could not be, and then it makes the session.
fn unmade(input: PlanFacts) Attempt {
    var attempt: Attempt = .init(if (input.has_checkpoint and !input.from_copy) .checkpoint else .fresh, false);
    attempt.unmade = true;
    attempt.remembered = attempt.way == .checkpoint;
    return attempt;
}

pub const busy_retry_ms: u32 = 1_000;
pub const busy_retries: u8 = 3;
pub const io_retries: u8 = 1;

/// One attempt to open: the way being tried and what was tried before it.
pub const Attempt = struct {
    way: Way,
    published: bool,
    /// Nothing was there to be opened.
    unmade: bool = false,
    /// There is a checkpoint. Whatever AgentCore answers, the conversation is
    /// not begun anew.
    remembered: bool = false,
    /// The Task has something a new conversation would lack.
    begun: bool = true,
    /// The shared copy has every turn the checkpoint has.
    copy_is_whole: bool = false,
    /// It stands in for a checkpoint that cannot be used. What the user had
    /// remembered is not lost with that: the Task keeps it.
    replaces_checkpoint: bool = false,
    tried: std.EnumSet(Way) = .initEmpty(),
    busy: u8 = 0,
    io: u8 = 0,

    pub fn init(way: Way, published: bool) Attempt {
        return .{ .way = way, .published = published, .tried = .initOne(way) };
    }
};

pub const Failure = enum {
    /// The shared copy cannot be written. Trying again may work.
    copy_unwritable,
    busy,
    /// The checkpoint cannot be used, and the shared copy may lack a turn.
    checkpoint_unusable,
    failed,
};

pub const Next = union(enum) {
    opened,
    /// Call AgentCore again, `attempt.way`, after this long.
    again: u32,
    in_use,
    handing_over,
    newer_format,
    /// The session is not there: look again and judge the absence.
    look_again,
    deleted,
    /// A new session cannot be made in the shared folder, or its id cannot be
    /// kept: the Task goes on without sharing.
    do_not_share,
    failed: Failure,
};

pub fn next(attempt: *Attempt, answer: Answer) Next {
    switch (answer) {
        .done => return .opened,
        .in_use => return .in_use,
        .handing_over => return .handing_over,
        .newer_format => return .newer_format,
        .deleted => return .deleted,
        // Nobody needs the folder for a Task that never ran. Of any other the
        // next look says what is the matter.
        .directory_missing => return if (attempt.begun) .look_again else .do_not_share,
        // Only a session that is still to be made waits for its id.
        .not_recorded => return if (!attempt.published and (attempt.way == .fresh or attempt.unmade)) .do_not_share else .{ .failed = .failed },
        .superseded => return if (attempt.way == .checkpoint) turnTo(attempt, .transcript) else .{ .failed = .failed },
        .busy => {
            if (attempt.busy == busy_retries) return .{ .failed = .busy };
            attempt.busy += 1;
            return .{ .again = busy_retry_ms };
        },
        .io_failed => {
            if (attempt.io < io_retries) {
                attempt.io += 1;
                return .{ .again = 0 };
            }
            if (!attempt.published and (attempt.way == .fresh or attempt.unmade)) return .do_not_share;
            return .{ .failed = .copy_unwritable };
        },
        .refused => {
            if (attempt.published or attempt.remembered) return .look_again;
            // The id already has a conversation, or has none after all.
            return turnTo(attempt, if (attempt.way == .fresh) .transcript else .fresh);
        },
        .checkpoint_unusable => {
            if (attempt.way != .checkpoint) return .{ .failed = .failed };
            if (!attempt.copy_is_whole) return .{ .failed = .checkpoint_unusable };
            attempt.replaces_checkpoint = true;
            return turnTo(attempt, .transcript);
        },
        .failed => return .{ .failed = .failed },
    }
}

fn turnTo(attempt: *Attempt, way: Way) Next {
    if (attempt.tried.contains(way)) return .{ .failed = .failed };
    attempt.tried.insert(way);
    attempt.way = way;
    return .{ .again = 0 };
}

const testing = std.testing;

test "a missing session was deleted only when AgentCore says so, in the folder in use" {
    const Case = struct { absence: AbsenceFacts, expected: facts.Observation };
    for ([_]Case{
        .{ .absence = .{ .root = .unavailable, .published = true }, .expected = .{ .root = .unavailable } },
        .{ .absence = .{ .root = .unavailable, .published = false }, .expected = .{ .root = .unavailable } },
        .{ .absence = .{ .root = .unavailable, .published = true, .deleted = true }, .expected = .{ .root = .unavailable } },
        .{ .absence = .{ .root = .moved, .published = true }, .expected = .{ .root = .moved } },
        .{ .absence = .{ .root = .moved, .published = false }, .expected = .{ .root = .moved } },
        // A mark in another folder is not about this session's.
        .{ .absence = .{ .root = .moved, .published = true, .deleted = true }, .expected = .{ .root = .moved } },
        .{ .absence = .{ .root = .usable, .published = false }, .expected = .not_created },
        // Nobody says it was deleted, so it may come back.
        .{ .absence = .{ .root = .usable, .published = true }, .expected = .{ .root = .emptied } },
        .{ .absence = .{ .root = .usable, .published = true, .deleted = true }, .expected = .deleted },
        // Made and deleted there, before MetaWork recorded that it was made.
        .{ .absence = .{ .root = .usable, .published = false, .deleted = true }, .expected = .deleted },
    }) |case| try testing.expectEqualDeep(case.expected, judgeAbsence(case.absence));
}

fn testBinding(published: bool, own: ?[]const u8) shared_session.Binding {
    return .{
        .session_id = "0123456789abcdef01234567".*,
        .origin = .metawork,
        .root = &.{},
        .published = published,
        .own = if (own) |text| .{ .content_id = @constCast(text), .count = 4 } else null,
    };
}

test "the stored binding, the checkpoint and one look decide the way" {
    const Expected = union(enum) { way: Way, plan: std.meta.Tag(Plan) };
    const Case = struct {
        name: []const u8,
        published: bool = true,
        deleting: bool = false,
        own: ?[]const u8 = "4:a:b",
        checkpoint: bool = true,
        saved: bool = true,
        from_copy: bool = false,
        unbound: bool = false,
        observation: facts.Observation = .{ .present = .{ .hint = .{ .messages = 4, .bytes = 400 } } },
        shown: ?[]const u8 = "4:a:b",
        expected: Expected,
    };
    for ([_]Case{
        .{ .name = "nobody else wrote", .expected = .{ .way = .checkpoint } },
        .{ .name = "nothing on screen", .shown = null, .expected = .{ .way = .checkpoint } },
        .{ .name = "nothing confirmed before", .own = null, .expected = .{ .way = .checkpoint } },
        .{ .name = "another version on screen", .shown = "6:c:d", .expected = .{ .way = .transcript } },
        .{ .name = "another version, but something unsaved", .shown = "6:c:d", .saved = false, .expected = .{ .way = .checkpoint } },
        .{ .name = "the user chose the shared copy", .saved = false, .from_copy = true, .expected = .{ .way = .transcript } },
        .{ .name = "no checkpoint", .checkpoint = false, .expected = .{ .way = .transcript } },
        .{ .name = "a checkpoint for no copy", .unbound = true, .expected = .{ .way = .transcript } },
        // A turn that could not be saved is in the checkpoint alone.
        .{ .name = "a large copy, but something unsaved", .unbound = true, .saved = false, .expected = .{ .way = .checkpoint } },
        .{ .name = "as large as can be read", .observation = .{ .present = .{ .hint = .{ .messages = 4, .bytes = facts.max_copy_bytes } } }, .expected = .{ .way = .checkpoint } },
        .{ .name = "larger than can be read", .observation = .{ .present = .{ .hint = .{ .messages = 4, .bytes = facts.max_copy_bytes + 1 } } }, .expected = .{ .plan = .too_large } },
        .{ .name = "larger than can be read, held", .observation = .{ .present = .{ .holder = .{}, .hint = .{ .messages = 4, .bytes = facts.max_copy_bytes + 1 } } }, .expected = .{ .plan = .in_use } },
        .{ .name = "never made", .published = false, .observation = .not_created, .own = null, .checkpoint = false, .expected = .{ .way = .fresh } },
        .{ .name = "made, nothing saved", .published = false, .observation = .{ .present = .{} }, .own = null, .checkpoint = false, .expected = .{ .way = .fresh } },
        // The first turn could not be saved, and only the checkpoint has it.
        .{ .name = "never saved, with a checkpoint", .published = false, .observation = .not_created, .own = null, .saved = false, .shown = "none", .expected = .{ .way = .checkpoint } },
        .{ .name = "made, nothing saved, with a checkpoint", .published = false, .observation = .{ .present = .{} }, .own = null, .saved = false, .shown = "none", .expected = .{ .way = .checkpoint } },
        .{ .name = "a part saved, with a checkpoint", .published = false, .own = null, .saved = false, .expected = .{ .way = .checkpoint } },
        .{ .name = "never saved, and the user gives the checkpoint up", .published = false, .observation = .not_created, .own = null, .saved = false, .from_copy = true, .expected = .{ .way = .fresh } },
        .{ .name = "saved, and history does not know", .published = false, .own = null, .checkpoint = false, .expected = .{ .way = .transcript } },
        .{ .name = "deleted", .observation = .deleted, .expected = .{ .plan = .deleted } },
        .{ .name = "no folder", .observation = .{ .root = .unavailable }, .expected = .{ .plan = .root } },
        .{ .name = "no folder, never made", .published = false, .observation = .{ .root = .moved }, .expected = .{ .plan = .root } },
        .{ .name = "being deleted here", .deleting = true, .expected = .{ .plan = .deleting } },
        .{ .name = "somebody has it", .observation = .{ .present = .{ .holder = .{} } }, .expected = .{ .plan = .in_use } },
        .{ .name = "promised to somebody", .observation = .{ .present = .{ .request = .{ .id = @splat('0') } } }, .expected = .{ .plan = .handing_over } },
        .{ .name = "promised to MetaWork", .observation = .{ .present = .{ .request = .{ .id = @splat('0'), .mine = true } } }, .expected = .{ .way = .checkpoint } },
        .{ .name = "a newer format", .observation = .{ .present = .{ .format_supported = false } }, .expected = .{ .plan = .newer_format } },
        .{ .name = "a newer format, held", .observation = .{ .present = .{ .format_supported = false, .holder = .{} } }, .expected = .{ .plan = .newer_format } },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var binding = testBinding(case.published, case.own);
        binding.deleting = case.deleting;
        const result = plan(.{
            .binding = &binding,
            .has_checkpoint = case.checkpoint,
            .all_saved = case.saved,
            .from_copy = case.from_copy,
            .unbound = case.unbound,
            .observation = case.observation,
            .shown = if (case.shown) |text| facts.ContentId.of(text) else null,
        });
        switch (case.expected) {
            .way => |way| {
                try testing.expectEqual(way, result.open.way);
                try testing.expectEqual(case.published, result.open.published);
            },
            .plan => |tag| try testing.expectEqual(tag, std.meta.activeTag(result)),
        }
    }
}

test "a Task without a binding is not this module's, whatever is seen" {
    for ([_]facts.Observation{ .not_created, .deleted, .{ .root = .unavailable }, .{ .present = .{ .holder = .{} } } }) |observation|
        try testing.expectEqual(Plan.not_shared, plan(.{ .binding = null, .has_checkpoint = true, .observation = observation }));
}

// The choice to share new Tasks is made where a Task is created. A Task that
// is shared already must open, continue and be taken over all the same, so the
// decision here cannot even be asked with it.
test "whether new Tasks are shared does not reach a Task that is" {
    const names = std.meta.fieldNames(PlanFacts);
    try testing.expectEqual(8, names.len);
    for (names, [_][]const u8{ "binding", "has_checkpoint", "all_saved", "from_copy", "unbound", "begun", "observation", "shown" }) |name, expected|
        try testing.expectEqualStrings(expected, name);
}

test "each answer of AgentCore leads one way" {
    const Case = struct { way: Way, published: bool = true, answers: []const Answer, expected: []const Next };
    const again: Next = .{ .again = 0 };
    const later: Next = .{ .again = busy_retry_ms };
    for ([_]Case{
        .{ .way = .checkpoint, .answers = &.{.done}, .expected = &.{.opened} },
        .{ .way = .checkpoint, .answers = &.{ .superseded, .done }, .expected = &.{ again, .opened } },
        // 35 again, from disk, is no answer AgentCore gives.
        .{ .way = .checkpoint, .answers = &.{ .superseded, .superseded }, .expected = &.{ again, .{ .failed = .failed } } },
        .{ .way = .transcript, .answers = &.{.superseded}, .expected = &.{.{ .failed = .failed }} },
        // Somebody slipped in between the two calls.
        .{ .way = .checkpoint, .answers = &.{ .superseded, .in_use }, .expected = &.{ again, .in_use } },
        .{ .way = .checkpoint, .answers = &.{.in_use}, .expected = &.{.in_use} },
        .{ .way = .fresh, .published = false, .answers = &.{.handing_over}, .expected = &.{.handing_over} },
        .{ .way = .checkpoint, .answers = &.{.newer_format}, .expected = &.{.newer_format} },
        .{ .way = .checkpoint, .answers = &.{ .io_failed, .done }, .expected = &.{ again, .opened } },
        .{ .way = .checkpoint, .answers = &.{ .io_failed, .io_failed }, .expected = &.{ again, .{ .failed = .copy_unwritable } } },
        .{ .way = .fresh, .published = false, .answers = &.{ .io_failed, .io_failed }, .expected = &.{ again, .do_not_share } },
        .{ .way = .fresh, .published = false, .answers = &.{.not_recorded}, .expected = &.{.do_not_share} },
        .{ .way = .transcript, .answers = &.{.not_recorded}, .expected = &.{.{ .failed = .failed }} },
        .{ .way = .checkpoint, .answers = &.{ .busy, .busy, .busy, .busy }, .expected = &.{ later, later, later, .{ .failed = .busy } } },
        .{ .way = .checkpoint, .answers = &.{ .busy, .done }, .expected = &.{ later, .opened } },
        .{ .way = .checkpoint, .answers = &.{.refused}, .expected = &.{.look_again} },
        .{ .way = .transcript, .answers = &.{.refused}, .expected = &.{.look_again} },
        .{ .way = .fresh, .published = false, .answers = &.{ .refused, .done }, .expected = &.{ again, .opened } },
        .{ .way = .transcript, .published = false, .answers = &.{ .refused, .done }, .expected = &.{ again, .opened } },
        // It does not go round in circles.
        .{ .way = .fresh, .published = false, .answers = &.{ .refused, .refused }, .expected = &.{ again, .{ .failed = .failed } } },
        .{ .way = .checkpoint, .answers = &.{.deleted}, .expected = &.{.deleted} },
        .{ .way = .fresh, .published = false, .answers = &.{.deleted}, .expected = &.{.deleted} },
        .{ .way = .checkpoint, .answers = &.{.failed}, .expected = &.{.{ .failed = .failed }} },
    }) |case| {
        var attempt: Attempt = .init(case.way, case.published);
        for (case.answers, case.expected) |answer, expected|
            try testing.expectEqualDeep(expected, next(&attempt, answer));
    }
    var attempt: Attempt = .init(.checkpoint, true);
    _ = next(&attempt, .superseded);
    try testing.expectEqual(Way.transcript, attempt.way);
}

test "a conversation there is a checkpoint of is never begun anew" {
    const binding = testBinding(false, null);
    for ([_]facts.Observation{ .not_created, .{ .present = .{} }, .{ .present = .{ .hint = .{ .messages = 1, .bytes = 90 } } } }) |observation| {
        for ([_][]const Answer{ &.{.refused}, &.{ .superseded, .refused }, &.{ .superseded, .superseded } }) |answers| {
            var attempt = plan(.{ .binding = &binding, .has_checkpoint = true, .observation = observation }).open;
            for (answers) |answer| {
                _ = next(&attempt, answer);
                try testing.expect(attempt.way != .fresh);
            }
        }
    }
    // It cannot be made in the shared folder: the Task goes on with its
    // checkpoint, sharing nothing. One that has something there does not.
    var attempt = plan(.{ .binding = &binding, .has_checkpoint = true, .observation = .not_created }).open;
    _ = next(&attempt, .io_failed);
    try testing.expectEqualDeep(Next.do_not_share, next(&attempt, .io_failed));
    attempt = plan(.{ .binding = &binding, .has_checkpoint = true, .observation = .{ .present = .{ .hint = .{ .messages = 1, .bytes = 90 } } } }).open;
    _ = next(&attempt, .io_failed);
    try testing.expectEqualDeep(Next{ .failed = .copy_unwritable }, next(&attempt, .io_failed));
}

test "without the shared folder only a Task that never ran goes on, sharing nothing" {
    const begun: Next = .look_again;
    for ([_]struct { published: bool = false, begun: bool, checkpoint: bool = false, expected: Next }{
        .{ .begun = false, .expected = .do_not_share },
        .{ .begun = true, .expected = begun },
        // Its checkpoint is all there is of a turn that was not saved.
        .{ .begun = true, .checkpoint = true, .expected = begun },
        .{ .published = true, .begun = false, .expected = begun },
    }) |case| {
        const binding = testBinding(case.published, null);
        const observation: facts.Observation = if (case.published) .{ .present = .{ .hint = .{ .messages = 4, .bytes = 400 } } } else .not_created;
        var attempt = plan(.{ .binding = &binding, .has_checkpoint = case.checkpoint, .begun = case.begun, .observation = observation }).open;
        try testing.expectEqualDeep(case.expected, next(&attempt, .directory_missing));
    }
}

test "a checkpoint that cannot be used gives way only to a copy that is whole" {
    var binding = testBinding(true, "4:a:b");
    for ([_]bool{ true, false }) |saved| {
        const planned = plan(.{
            .binding = &binding,
            .has_checkpoint = true,
            .all_saved = saved,
            .observation = .{ .present = .{ .hint = .{ .messages = 4, .bytes = 400 } } },
        });
        var attempt = planned.open;
        const answer = next(&attempt, .checkpoint_unusable);
        if (saved) {
            try testing.expectEqualDeep(Next{ .again = 0 }, answer);
            try testing.expectEqual(Way.transcript, attempt.way);
            try testing.expect(attempt.replaces_checkpoint);
            try testing.expectEqualDeep(Next.opened, next(&attempt, .done));
        } else {
            try testing.expectEqualDeep(Next{ .failed = .checkpoint_unusable }, answer);
            try testing.expectEqual(Way.checkpoint, attempt.way);
        }
    }
}
