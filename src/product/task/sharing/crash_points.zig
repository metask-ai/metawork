//! Every point at which MetaWork, or the application it shares with, can stop
//! between two writes, and what opening the conversation makes of it. Tests
//! only.
//!
//! AgentCore, the disk and the history are small stand-ins; the rules are the
//! real ones. The stand-in for AgentCore follows its contract for restoring a
//! recorded checkpoint and for the sync gate. That the real one does too is
//! for the lifecycle tests to show.

const std = @import("std");
const shared_session = @import("product_task_shared_session");
const facts = @import("facts.zig");
const opening = @import("opening.zig");
const machine = @import("machine.zig");
const adoption = @import("adoption.zig");

const testing = std.testing;
const Way = opening.Way;
const Copy = shared_session.RunCopy;
const Segment = shared_session.Segment;

const Message = struct { text: u8, user: bool };

const Log = struct {
    items: [32]Message = @splat(.{ .text = 0, .user = false }),
    len: usize = 0,
    boundary: usize = 0,

    fn add(self: *Log, message: Message) void {
        self.items[self.len] = message;
        self.len += 1;
    }

    fn turn(self: *Log, text: u8) void {
        self.add(.{ .text = text, .user = true });
        self.add(.{ .text = text, .user = false });
    }

    fn cut(self: *Log, len: usize) void {
        for (self.items[len..self.len]) |*item| item.* = .{ .text = 0, .user = false };
        self.len = len;
    }

    fn slice(self: *const Log) []const Message {
        return self.items[0..self.len];
    }

    /// `other` is how this one begins.
    fn beginsWith(self: *const Log, other: *const Log) bool {
        if (self.len < other.len) return false;
        for (self.items[0..other.len], other.slice()) |mine, theirs| if (!std.meta.eql(mine, theirs)) return false;
        return true;
    }

    fn version(self: *const Log) facts.ContentId {
        var hash: std.hash.Wyhash = .init(0);
        for (self.slice()) |message| hash.update(&.{ message.text, @intFromBool(message.user) });
        var buffer: [64]u8 = undefined;
        return facts.ContentId.of(std.fmt.bufPrint(&buffer, "{d}:{x}:{d}", .{ self.len, hash.final(), self.boundary }) catch unreachable).?;
    }
};

const Disk = struct {
    /// The session's directory, with its lock file.
    made: bool = false,
    /// `transcript.jsonl` and `meta.json`.
    saved: bool = false,
    meta: bool = false,
    log: Log = .{},
    /// An incomplete last record.
    torn: bool = false,
    /// AgentCore's mark that somebody deleted it.
    deleted: bool = false,
    writes: u32 = 0,

    fn version(self: *const Disk) facts.ContentId {
        return if (self.saved) self.log.version() else facts.never_saved;
    }
};

const Checkpoint = struct {
    log: Log,
    /// What was saved when it was taken. Null: nothing.
    base: ?Log,

    /// Nobody else wrote since: the checkpoint decides.
    fn accepts(self: *const Checkpoint, disk: *const Disk) bool {
        const nothing: Log = .{};
        if (!disk.saved) return self.base == null;
        const base = self.base orelse base: {
            if (disk.meta) return false;
            break :base nothing;
        };
        if (disk.log.boundary != base.boundary or !disk.log.beginsWith(&base)) return false;
        if (disk.log.len == base.len) return true;
        if (disk.log.len > self.log.len) return false;
        for (disk.log.items[base.len..disk.log.len], self.log.items[base.len..disk.log.len]) |there, own|
            if (!std.meta.eql(there, own)) return false;
        return true;
    }
};

const Session = struct {
    log: Log,
    opened: facts.ContentId,
    confirmed: bool = false,
};

const Run = struct { id: u8, at: u64, finished: bool = false, covered: bool = false, copy: Copy = .unknown };

/// How far a Run of MetaWork's own got before it stopped.
const Until = enum {
    /// The history has it, and AgentCore is at work.
    submitted,
    /// Part of the first new record was written.
    torn,
    /// One new record was written, and part of the next.
    half,
    /// The transcript was written, and `meta.json` was not.
    transcript,
    /// The shared copy has it, the history not its result.
    saved,
    /// The history has its result. No checkpoint does, or none that the
    /// history names, and nothing says how much of the shared copy that is.
    recorded,
    /// The history names the version, with its checkpoint where one could be
    /// stored. The last message of it was not read, so how much of it is
    /// MetaWork's own is what was known before.
    named,
    done,
};

/// How writing it to the shared copy failed.
const Unsaved = enum { untouched, torn, half };

const World = struct {
    disk: Disk = .{},
    checkpoint: ?Checkpoint = null,

    // The history.
    published: bool = false,
    own: ?struct { id: facts.ContentId, count: u64, last: ?Message } = null,
    runs: [8]Run = undefined,
    run_count: usize = 0,
    segments: [8]Segment = undefined,
    segment_count: usize = 0,
    dropped: bool = false,

    last_writer: adoption.Writer = .metawork,
    root: @FieldType(opening.AbsenceFacts, "root") = .usable,

    state: machine.State = .closed,
    now_ms: i64 = 0,
    session: ?Session = null,
    opened_by: ?Way = null,
    sent: ?machine.MessageId = null,
    returned: ?machine.ReturnedMessage = null,
    wrote: ?machine.Wrote = null,
    from_copy: bool = false,

    /// What this process stops in front of.
    stop: enum { nowhere, confirm, adopt } = .nowhere,
    stopped: bool = false,
    commit_fails: bool = false,
    checkpoint_damaged: bool = false,
    /// No checkpoint can be stored of what is there by now. What the shared
    /// copy holds is taken down all the same.
    unstored: bool = false,

    // MetaWork's own turns, outside the rules under test.

    fn run(self: *World, text: u8, until: Until) void {
        self.start(text);
        if (until == .submitted) return;
        self.disk.writes += 1;
        self.disk.made = true;
        self.disk.saved = true;
        self.last_writer = .metawork;
        switch (until) {
            .submitted => unreachable,
            .torn => {
                self.disk.torn = true;
                return;
            },
            .half => {
                self.disk.log.add(.{ .text = text, .user = true });
                self.disk.torn = true;
                return;
            },
            else => self.disk.log.turn(text),
        }
        if (until == .transcript) return;
        self.disk.meta = true;
        if (until == .saved) return;
        const last = &self.runs[self.run_count - 1];
        last.finished = true;
        last.copy = .saved;
        self.published = true;
        if (until == .recorded) return;
        if (!self.unstored) self.store(self.disk.log);
        if (until == .named) {
            if (self.own) |*own| own.id = self.disk.version();
        } else self.confirm();
    }

    /// The turn ended, AgentCore could not save it, and a checkpoint has it.
    fn runUnsaved(self: *World, text: u8, how: Unsaved) void {
        const base = self.disk.log;
        self.start(text);
        switch (how) {
            .untouched => {},
            .torn => self.disk.torn = true,
            .half => {
                self.disk.log.add(.{ .text = text, .user = true });
                self.disk.torn = true;
            },
        }
        const last = &self.runs[self.run_count - 1];
        last.finished = true;
        last.copy = .unsaved;
        self.disk.made = true;
        if (how != .untouched) self.disk.saved = true;
        var log = base;
        log.turn(text);
        self.keep(log);
        // Which version it goes with is taken down only once one was saved.
        self.checkpoint.?.base = if (self.published) base else null;
        self.own = if (self.published) .{ .id = base.version(), .count = base.len, .last = base.items[base.len - 1] } else null;
    }

    /// The turn ended, and neither the shared copy nor a checkpoint has it:
    /// both are on the disk that was full.
    fn runLost(self: *World, text: u8) void {
        self.start(text);
        const last = &self.runs[self.run_count - 1];
        last.finished = true;
        last.copy = .unsaved;
    }

    /// The turn failed before the model was handed it.
    fn runRefused(self: *World, text: u8) void {
        self.start(text);
        self.runs[self.run_count - 1].finished = true;
    }

    fn start(self: *World, text: u8) void {
        self.runs[self.run_count] = .{ .id = text, .at = self.disk.log.len };
        self.run_count += 1;
    }

    fn keep(self: *World, log: Log) void {
        self.store(log);
        self.confirm();
    }

    fn store(self: *World, log: Log) void {
        self.checkpoint = .{ .log = log, .base = self.disk.log };
        for (self.runs[0..self.run_count]) |*own|
            own.covered = own.finished and own.at < log.len and std.meta.eql(log.items[own.at], Message{ .text = own.id, .user = true });
    }

    fn confirm(self: *World) void {
        self.own = .{ .id = self.disk.version(), .count = self.disk.log.len, .last = if (self.disk.log.len == 0) null else self.disk.log.items[self.disk.log.len - 1] };
    }

    // The other application.

    fn theirs(self: *World) *Log {
        self.disk.writes += 1;
        self.disk.torn = false;
        self.last_writer = .metacodes;
        return &self.disk.log;
    }

    // Opening it here.

    fn restart(self: *World) void {
        self.state = .closed;
        self.session = null;
        self.stopped = false;
        self.stop = .nowhere;
        self.wrote = null;
        self.opened_by = null;
    }

    /// The Task comes on screen, and the user sends message 7.
    fn open(self: *World) !void {
        try self.send(.viewed);
        if (self.state == .viewer and machine.controlsOf(self.state, self.now_ms).send) try self.send(.{ .open = 7 });
    }

    fn send(self: *World, first: machine.Event) !void {
        var events: std.ArrayList(machine.Event) = .empty;
        defer events.deinit(testing.allocator);
        try events.append(testing.allocator, first);
        var next: usize = 0;
        while (next < events.items.len) : (next += 1) {
            if (next > 100) return error.NeverSettles;
            const actions = machine.step(&self.state, events.items[next], self.now_ms);
            for (actions.slice()) |action| {
                if (try self.perform(action)) |event| try events.append(testing.allocator, event);
                if (self.stopped) return;
            }
        }
    }

    fn perform(self: *World, action: machine.Action) !?machine.Event {
        switch (action) {
            .look => return .{ .observed = self.look() },
            .read => return .{ .read = .{
                .shown = self.disk.version(),
                .hint = self.hint(),
                .unseen = self.last_writer == .metacodes and (self.own == null or !self.own.?.id.eql(self.disk.version())),
            } },
            .prepare_open => |how| {
                var storage: [facts.never_saved.bytes.len]u8 = undefined;
                const binding: shared_session.Binding = .{
                    .session_id = @splat('0'),
                    .origin = .metawork,
                    .root = &.{},
                    .published = self.published,
                    .own = if (self.own) |own| own: {
                        const text = storage[0..own.id.len];
                        @memcpy(text, own.id.slice());
                        break :own .{ .content_id = text, .count = own.count };
                    } else null,
                };
                var runs: [8]adoption.OwnRun = undefined;
                return .{ .open_planned = opening.plan(.{
                    .binding = &binding,
                    .has_checkpoint = self.checkpoint != null,
                    .all_saved = adoption.allSaved(self.ownRuns(&runs)),
                    .from_copy = how.from_copy,
                    .observation = self.look(),
                    .shown = self.state.viewer.shown,
                }) };
            },
            .open_session => |how| return .{ .open_answered = self.engineOpen(how.way) },
            .confirm_synced => |shown| {
                if (self.stop == .confirm) {
                    self.stopped = true;
                    return null;
                }
                return .{ .confirm_answered = self.engineConfirm(shown) };
            },
            .adopt => |how| {
                if (self.stop == .adopt) {
                    self.stopped = true;
                    return null;
                }
                if (self.commit_fails) return .{ .adopted = false };
                // What was never saved cannot be read, and need not be.
                if (!self.disk.saved and !how.shown.eql(facts.never_saved)) return .{ .adopted = false };
                try self.adopt(how.way);
                return .{ .adopted = true };
            },
            .export_checkpoint => self.keep(self.session.?.log),
            .send_message => |id| self.sent = id,
            .return_message => |message| self.returned = message,
            .destroy_session => {
                self.session = null;
                return .released;
            },
            .note_from_copy => self.from_copy = true,
            .announce => {},
            else => return error.UnexpectedAction,
        }
        return null;
    }

    fn hint(self: *const World) facts.Hint {
        return .{ .messages = self.disk.log.len, .modified_ns = self.disk.writes, .bytes = self.disk.log.len * 100 + @intFromBool(self.disk.torn), .compact_boundary = self.disk.log.boundary };
    }

    fn look(self: *const World) facts.Observation {
        const there = self.root == .usable and self.disk.made and (self.disk.saved or !self.published);
        if (!there) return opening.judgeAbsence(.{ .root = self.root, .published = self.published, .deleted = self.disk.deleted });
        return .{ .present = .{ .hint = self.hint() } };
    }

    fn engineOpen(self: *World, way: Way) facts.Answer {
        // MetaWork asks before the calls that would bring it back.
        if (way != .transcript and self.disk.deleted and !self.disk.made) return .deleted;
        const log: Log = switch (way) {
            .fresh => log: {
                if (self.disk.saved) return .refused;
                self.disk.made = true;
                break :log .{};
            },
            .transcript => log: {
                if (!self.disk.saved) return .refused;
                break :log self.disk.log;
            },
            .checkpoint => log: {
                if (self.checkpoint_damaged) return .checkpoint_unusable;
                if (!self.checkpoint.?.accepts(&self.disk)) return .superseded;
                break :log self.checkpoint.?.log;
            },
        };
        self.session = .{ .log = log, .opened = self.disk.version() };
        self.opened_by = way;
        return .done;
    }

    fn engineConfirm(self: *World, shown: facts.ContentId) machine.Confirmation {
        const session = &self.session.?;
        if (!shown.eql(session.opened)) return .changed_elsewhere;
        const wrote: machine.Wrote = if (!self.disk.saved)
            // A new session is saved when its first Run ends, and not before.
            (if (self.opened_by == .fresh) .none else .initial)
        else if (!std.meta.eql(session.log, self.disk.log))
            .appended_own
        else if (self.disk.torn)
            .repaired
        else
            .none;
        if (wrote != .none) {
            const writes = self.disk.writes + 1;
            self.disk = .{ .made = true, .saved = true, .meta = true, .log = session.log, .writes = writes };
        }
        session.confirmed = true;
        self.wrote = wrote;
        return .{ .synced = .{ .content_id = self.disk.version(), .wrote = wrote } };
    }

    fn ownRuns(self: *const World, into: *[8]adoption.OwnRun) []const adoption.OwnRun {
        for (self.runs[0..self.run_count], into[0..self.run_count]) |own, *item|
            item.* = .{ .id = own.id, .at = own.at, .input = @splat(own.id), .finished = own.finished, .covered = own.covered, .copy = own.copy };
        return into[0..self.run_count];
    }

    fn adopt(self: *World, way: Way) !void {
        const own_count = if (self.own) |own| own.count else 0;
        const tail: adoption.Tail = if (own_count == 0) .same else if (self.disk.log.len >= own_count and
            std.meta.eql(self.disk.log.items[own_count - 1], self.own.?.last.?)) .same else .changed;
        var turns: [32]adoption.Turn = undefined;
        var turn_count: usize = 0;
        for (self.disk.log.slice(), 0..) |message, at| if (message.user and (tail != .same or at >= own_count)) {
            turns[turn_count] = .{ .at = at, .input = @splat(message.text) };
            turn_count += 1;
        };
        var runs: [8]adoption.OwnRun = undefined;
        var result = try adoption.adopt(testing.allocator, .{
            .way = way,
            .runs = self.ownRuns(&runs),
            .own_count = own_count,
            .own_tail = tail,
            .count = self.disk.log.len,
            .turns = turns[0..turn_count],
            .last_writer = self.last_writer,
            .placed_after = if (self.segment_count == 0) 0 else self.segments[self.segment_count - 1].after_run_id orelse 0,
            .placed_to = if (self.segment_count == 0) 0 else self.segments[self.segment_count - 1].last_message + 1,
        });
        defer result.deinit(testing.allocator);
        if (result.drop_segments) {
            self.segment_count = 0;
            self.dropped = true;
        }
        for (result.segments) |segment| {
            // Anything else, and no Task's history can be written any more.
            try testing.expect(segment.valid(if (self.segment_count == 0) null else self.segments[self.segment_count - 1]));
            self.segments[self.segment_count] = segment;
            self.segment_count += 1;
        }
        for (result.marks) |mark| for (self.runs[0..self.run_count]) |*own| if (own.id == mark.run) {
            own.copy = mark.copy;
        };
        self.published = self.published or way != .fresh;
        self.own = .{ .id = self.disk.version(), .count = result.own_count, .last = if (self.disk.log.len == 0) null else self.disk.log.items[self.disk.log.len - 1] };
    }

    /// The inputs of the conversation the model goes on with.
    fn conversation(self: *const World, buffer: *[32]u8) []const u8 {
        var len: usize = 0;
        for (self.session.?.log.slice()) |message| if (message.user) {
            buffer[len] = message.text;
            len += 1;
        };
        return buffer[0..len];
    }

    /// Every message is on screen exactly once: in a Run of its own or in a
    /// segment. After a rewind the segment is the whole conversation.
    fn expectShownOnce(self: *const World) !void {
        var shown: [32]u8 = @splat(0);
        for (self.segments[0..self.segment_count]) |segment|
            for (segment.first_message..segment.last_message + 1) |at| {
                shown[at] += 1;
            };
        if (!self.dropped) for (self.runs[0..self.run_count]) |own| if (own.finished and own.copy == .saved) {
            shown[own.at] += 1;
            var at = own.at + 1;
            while (at < self.disk.log.len and !self.disk.log.items[at].user) : (at += 1) shown[at] += 1;
        };
        for (shown[0..self.disk.log.len]) |times| try testing.expectEqual(1, times);
    }
};

const Expected = struct {
    way: Way,
    /// Inputs the conversation goes on with, in the shared copy too.
    conversation: []const u8,
    segments: []const Segment = &.{},
    marks: []const Copy,
    wrote: machine.Wrote = .none,
    /// Null: message 7 was sent.
    returned: ?@FieldType(machine.ReturnedMessage, "to") = null,
};

fn expectOpened(world: *const World, expected: Expected) !void {
    try testing.expectEqual(expected.way, world.opened_by.?);
    var buffer: [32]u8 = undefined;
    try testing.expectEqualSlices(u8, expected.conversation, world.conversation(&buffer));
    try testing.expectEqualDeep(world.session.?.log, world.disk.log);
    try testing.expect(!world.disk.torn);
    try testing.expect(world.published);
    try testing.expectEqual(expected.wrote, world.wrote.?);
    try testing.expectEqualDeep(expected.segments, world.segments[0..world.segment_count]);
    try testing.expectEqual(expected.marks.len, world.run_count);
    for (expected.marks, world.runs[0..world.run_count]) |mark, own| try testing.expectEqual(mark, own.copy);
    if (expected.returned) |to| {
        try testing.expectEqual(machine.ReturnedMessage{ .id = 7, .to = to }, world.returned.?);
        try testing.expect(world.sent == null);
    } else {
        try testing.expectEqual(7, world.sent.?);
        try testing.expect(world.returned == null);
    }
    try world.expectShownOnce();
    // The next opening starts from here, and finds nothing left to do.
    var again = world.*;
    again.restart();
    again.sent = null;
    again.returned = null;
    try again.open();
    try testing.expectEqual(.checkpoint, again.opened_by.?);
    try testing.expectEqual(.none, again.wrote.?);
    try testing.expectEqual(world.segment_count, again.segment_count);
    try testing.expectEqual(7, again.sent.?);
}

fn interrupted(after: u64, first: u64, last: u64) Segment {
    return .{ .after_run_id = after, .first_message = first, .last_message = last, .kind = .interrupted_run };
}

fn foreign(after: ?u64, first: u64, last: u64) Segment {
    return .{ .after_run_id = after, .first_message = first, .last_message = last, .kind = .metacodes };
}

test "P2: an id that was stored is not a session that was deleted" {
    const Case = struct { name: []const u8, disk: Disk, way: Way, wrote: machine.Wrote };
    for ([_]Case{
        .{ .name = "P2a, the session was never made", .disk = .{}, .way = .fresh, .wrote = .none },
        .{ .name = "P2b, only its lock file is there", .disk = .{ .made = true }, .way = .fresh, .wrote = .none },
        .{ .name = "P2b, it was saved with nothing in it", .disk = .{ .made = true, .saved = true, .meta = true }, .way = .transcript, .wrote = .none },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var world: World = .{ .disk = case.disk };
        world.run(1, .submitted);
        world.restart();
        try world.send(.viewed);
        try testing.expectEqual(machine.Code.free, machine.codeOf(world.state));
        try world.open();
        try testing.expectEqual(case.way, world.opened_by.?);
        try testing.expectEqual(case.wrote, world.wrote.?);
        try testing.expectEqual(7, world.sent.?);
        try testing.expectEqual(0, world.segment_count);
        try testing.expectEqual(Copy.unknown, world.runs[0].copy);
    }

    // P2c: the first turn was saved, and the history does not know.
    var world: World = .{};
    world.run(1, .saved);
    world.restart();
    try world.open();
    try expectOpened(&world, .{ .way = .transcript, .conversation = &.{1}, .marks = &.{.unknown}, .segments = &.{interrupted(1, 0, 1)} });

    // And one that was there, and is not: not made again, and called deleted
    // only when AgentCore says so.
    for ([_]bool{ true, false }) |deleted| {
        world = .{};
        world.run(1, .done);
        world.disk = .{ .deleted = deleted };
        world.restart();
        try world.open();
        try testing.expectEqual(if (deleted) machine.Code.deleted else machine.Code.unavailable, machine.codeOf(world.state));
        try testing.expect(world.session == null and !world.disk.made);
    }
}

test "P6 to P13: a turn that was stopped at each of its writes" {
    const Case = struct { name: []const u8, until: Until, expected: Expected };
    for ([_]Case{
        .{ .name = "P6, at work", .until = .submitted, .expected = .{ .way = .checkpoint, .conversation = &.{1}, .marks = &.{ .saved, .unknown } } },
        .{ .name = "P8, part of one record", .until = .torn, .expected = .{ .way = .checkpoint, .conversation = &.{1}, .marks = &.{ .saved, .unknown }, .wrote = .repaired } },
        .{ .name = "P8, one record and part of the next", .until = .half, .expected = .{ .way = .transcript, .conversation = &.{ 1, 2 }, .marks = &.{ .saved, .unknown }, .segments = &.{interrupted(2, 2, 2)}, .wrote = .repaired } },
        .{ .name = "P9, before meta.json", .until = .transcript, .expected = .{ .way = .transcript, .conversation = &.{ 1, 2 }, .marks = &.{ .saved, .unknown }, .segments = &.{interrupted(2, 2, 3)} } },
        .{ .name = "P7 and P10, before the history has the result", .until = .saved, .expected = .{ .way = .transcript, .conversation = &.{ 1, 2 }, .marks = &.{ .saved, .unknown }, .segments = &.{interrupted(2, 2, 3)} } },
        .{ .name = "P11 and P12, before the history has the checkpoint", .until = .recorded, .expected = .{ .way = .transcript, .conversation = &.{ 1, 2 }, .marks = &.{ .saved, .saved } } },
        .{ .name = "P13, P16 and P21, after everything", .until = .done, .expected = .{ .way = .checkpoint, .conversation = &.{ 1, 2 }, .marks = &.{ .saved, .saved } } },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var world: World = .{};
        world.run(1, .done);
        world.run(2, case.until);
        world.restart();
        try world.open();
        try expectOpened(&world, case.expected);
    }
}

test "P11: a turn is MetaWork's own, whether or not a checkpoint has it or its end was confirmed" {
    for ([_]Until{ .recorded, .named, .done }) |until| for ([_]bool{ true, false }) |unstored| {
        errdefer std.debug.print("{t}, unstored: {}\n", .{ until, unstored });
        var world: World = .{};
        world.run(1, .done);
        world.unstored = unstored;
        world.run(2, until);
        // Never more than there is, and all of it once that was read.
        try testing.expectEqual(@as(u64, if (until == .done) 4 else 2), world.own.?.count);
        try testing.expectEqual(4, world.disk.log.len);
        world.restart();
        try world.open();
        const way: Way = if (unstored or until == .recorded) .transcript else .checkpoint;
        try expectOpened(&world, .{ .way = way, .conversation = &.{ 1, 2 }, .marks = &.{ .saved, .saved } });
    };
}

test "P11: where a turn ends is known once it was confirmed, also where nobody asked anything since" {
    const Then = enum { asked, answered_unasked };
    for ([_]Until{ .recorded, .named, .done }) |until| for (std.enums.values(Then)) |then| for ([_]bool{ true, false }) |unstored| {
        errdefer std.debug.print("{t}, {t}, unstored: {}\n", .{ until, then, unstored });
        var world: World = .{};
        world.run(1, .done);
        world.unstored = unstored;
        world.run(2, until);
        const log = world.theirs();
        switch (then) {
            .asked => log.turn(50),
            .answered_unasked => {
                log.add(.{ .text = 50, .user = false });
                log.add(.{ .text = 51, .user = false });
            },
        }
        world.restart();
        try world.open();
        try testing.expectEqual(7, world.sent.?);
        for (world.runs[0..2]) |own| try testing.expectEqual(Copy.saved, own.copy);
        // Not known, more is said to be theirs than is: the answer here too.
        const first: u64 = if (until != .done and then == .answered_unasked) 3 else 4;
        try testing.expectEqualDeep(@as([]const Segment, &.{foreign(2, first, 5)}), world.segments[0..world.segment_count]);
    };
}

test "P3, P14 and P17: a turn AgentCore could not save is added on opening" {
    for (std.enums.values(Unsaved)) |how| {
        errdefer std.debug.print("case: {t}\n", .{how});
        var world: World = .{};
        world.run(1, .done);
        world.runUnsaved(2, how);
        world.restart();
        try world.open();
        try expectOpened(&world, .{ .way = .checkpoint, .conversation = &.{ 1, 2 }, .marks = &.{ .saved, .saved }, .wrote = .appended_own });
    }
}

test "P3: a first turn AgentCore could not save is not forgotten" {
    for (std.enums.values(Unsaved)) |how| {
        errdefer std.debug.print("case: {t}\n", .{how});
        var world: World = .{};
        world.runUnsaved(1, how);
        try testing.expect(!world.published);
        world.restart();
        try world.open();
        try expectOpened(&world, .{ .way = .checkpoint, .conversation = &.{1}, .marks = &.{.saved}, .wrote = if (how == .untouched) .initial else .appended_own });
    }
}

test "a turn that is in no conversation is not said to be saved" {
    // Neither the shared copy nor the checkpoint has it.
    var world: World = .{};
    world.run(1, .done);
    world.runLost(2);
    world.restart();
    try world.open();
    try expectOpened(&world, .{ .way = .checkpoint, .conversation = &.{1}, .marks = &.{ .saved, .left_out } });

    // The model was never handed it: nothing says anything of it.
    world = .{};
    world.run(1, .done);
    world.runRefused(2);
    world.restart();
    try world.open();
    try expectOpened(&world, .{ .way = .checkpoint, .conversation = &.{1}, .marks = &.{ .saved, .unknown } });

    // The same of a first one, whose session is made only now.
    world = .{};
    world.runRefused(1);
    world.runLost(2);
    world.disk.made = false;
    world.restart();
    try world.open();
    try testing.expectEqual(Way.fresh, world.opened_by.?);
    try testing.expectEqual(Copy.unknown, world.runs[0].copy);
    try testing.expectEqual(Copy.left_out, world.runs[1].copy);
}

test "P14: a turn that compacted, or trimmed an earlier message, is not a rewind" {
    for ([_]bool{ false, true }) |trimmed| {
        var world: World = .{};
        world.run(1, .done);
        world.runUnsaved(2, .untouched);
        const log = &world.checkpoint.?.log;
        if (trimmed) log.items[1].text = 99 else log.boundary = 2;
        world.restart();
        try world.open();
        try expectOpened(&world, .{ .way = .checkpoint, .conversation = &.{ 1, 2 }, .marks = &.{ .saved, .saved }, .wrote = .appended_own });
        try testing.expect(!world.dropped);
    }
}

test "P14: what follows is somebody else's when a single message differs" {
    var world: World = .{};
    world.run(1, .done);
    world.runUnsaved(2, .half);
    world.disk.log.items[2].text = 50;
    world.last_writer = .metacodes;
    world.restart();
    try world.open();
    try expectOpened(&world, .{ .way = .transcript, .conversation = &.{ 1, 50 }, .marks = &.{ .saved, .left_out }, .segments = &.{foreign(1, 2, 2)}, .wrote = .repaired });
}

test "an unsaved turn keeps the checkpoint from being passed over" {
    var world: World = .{};
    world.run(1, .done);
    world.runUnsaved(2, .half);
    world.restart();
    try world.send(.viewed);
    // What is on screen is not the version the checkpoint names.
    try testing.expect(!world.state.viewer.shown.?.eql(world.own.?.id));
    try world.send(.{ .open = 7 });
    try testing.expectEqual(Way.checkpoint, world.opened_by.?);
}

test "P15: an unsaved turn stays out once somebody else went on" {
    // Another input; the very same input with another answer.
    for ([_]u8{ 50, 2 }) |input| {
        errdefer std.debug.print("input: {d}\n", .{input});
        var world: World = .{};
        world.run(1, .done);
        world.runUnsaved(2, .untouched);
        const log = world.theirs();
        log.add(.{ .text = input, .user = true });
        log.add(.{ .text = 51, .user = false });
        world.restart();
        try world.open();
        try expectOpened(&world, .{ .way = .transcript, .conversation = &.{ 1, input }, .marks = &.{ .saved, .left_out }, .segments = &.{foreign(1, 2, 3)} });
        // The Task still has the turn, and says that it is not in there.
        try testing.expectEqual(2, world.runs[1].id);
    }
}

test "P15: a turn somebody else wrote word for word is no other turn" {
    // Input and answer are what the checkpoint waits to add, so AgentCore
    // takes them for its own unfinished save. Nothing is missing either way.
    var world: World = .{};
    world.run(1, .done);
    world.runUnsaved(2, .untouched);
    world.theirs().turn(2);
    world.restart();
    try world.open();
    try expectOpened(&world, .{ .way = .checkpoint, .conversation = &.{ 1, 2 }, .marks = &.{ .saved, .saved } });
}

test "P4: opening that stops halfway is opened the same way again" {
    for ([_]Unsaved{ .untouched, .half }) |how| {
        var whole: World = .{};
        whole.run(1, .done);
        whole.runUnsaved(2, how);
        const before = whole.disk;
        whole.restart();
        var halted = whole;
        try whole.open();

        halted.stop = .confirm;
        try halted.open();
        try testing.expect(halted.stopped);
        // Nothing is written before the version on screen is confirmed.
        try testing.expectEqualDeep(before, halted.disk);
        halted.restart();
        halted.stop = .adopt;
        try halted.open();
        try testing.expect(halted.stopped);
        halted.restart();
        try halted.open();
        try testing.expectEqualDeep(whole.disk.log, halted.disk.log);
        try testing.expectEqualDeep(whole.runs[0..2].*, halted.runs[0..2].*);
        try testing.expectEqual(whole.segment_count, halted.segment_count);
        try testing.expectEqual(7, halted.sent.?);
    }
}

test "P5: an adoption that was not committed lets go and loses nothing" {
    var world: World = .{};
    world.run(1, .done);
    world.theirs().turn(50);
    world.restart();
    world.commit_fails = true;
    const before = world.disk;
    try world.open();
    try testing.expect(world.session == null);
    try testing.expectEqual(machine.ReturnedMessage{ .id = 7, .to = .resend }, world.returned.?);
    try testing.expectEqualDeep(before, world.disk);
    try testing.expectEqual(0, world.segment_count);

    world.commit_fails = false;
    world.returned = null;
    world.restart();
    try world.open();
    try expectOpened(&world, .{ .way = .transcript, .conversation = &.{ 1, 50 }, .marks = &.{.saved}, .segments = &.{foreign(1, 2, 3)} });
}

test "P24 to P28: what the other application left" {
    const Change = enum { went_on, half_a_turn, torn, rewound, rewound_and_went_on, compacted, renamed };
    const Case = struct { name: []const u8, change: Change, expected: Expected };
    for ([_]Case{
        .{ .name = "P27, it went on, whatever its version", .change = .went_on, .expected = .{ .way = .transcript, .conversation = &.{ 1, 2, 50 }, .marks = &.{ .saved, .saved }, .segments = &.{foreign(2, 4, 5)} } },
        .{ .name = "P24, it stopped within a turn", .change = .half_a_turn, .expected = .{ .way = .transcript, .conversation = &.{ 1, 2, 50 }, .marks = &.{ .saved, .saved }, .segments = &.{foreign(2, 4, 4)}, .wrote = .repaired } },
        .{ .name = "P24, it stopped within a record", .change = .torn, .expected = .{ .way = .checkpoint, .conversation = &.{ 1, 2 }, .marks = &.{ .saved, .saved }, .wrote = .repaired } },
        // The checkpoint still has the turn. It must not come back.
        .{ .name = "P25, it rewound", .change = .rewound, .expected = .{ .way = .transcript, .conversation = &.{1}, .marks = &.{ .saved, .rewound }, .segments = &.{foreign(2, 0, 1)} } },
        .{ .name = "it rewound and wrote as much again", .change = .rewound_and_went_on, .expected = .{ .way = .transcript, .conversation = &.{ 1, 50 }, .marks = &.{ .saved, .rewound }, .segments = &.{foreign(2, 0, 3)} } },
        .{ .name = "P26, it compacted", .change = .compacted, .expected = .{ .way = .transcript, .conversation = &.{ 1, 2 }, .marks = &.{ .saved, .saved } } },
        .{ .name = "P28, it renamed", .change = .renamed, .expected = .{ .way = .checkpoint, .conversation = &.{ 1, 2 }, .marks = &.{ .saved, .saved } } },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var world: World = .{};
        world.run(1, .done);
        world.run(2, .done);
        const log = world.theirs();
        switch (case.change) {
            .went_on => log.turn(50),
            .half_a_turn => {
                log.add(.{ .text = 50, .user = true });
                world.disk.torn = true;
            },
            .torn => world.disk.torn = true,
            .rewound => log.cut(2),
            .rewound_and_went_on => {
                log.cut(2);
                log.turn(50);
            },
            .compacted => log.boundary = 2,
            .renamed => {},
        }
        world.restart();
        try world.open();
        try expectOpened(&world, case.expected);
    }
}

test "MetaWork stopped between going back for an edit and writing its history" {
    // With nothing written since, or with the edited turn.
    for ([_]bool{ false, true }) |answered| {
        errdefer std.debug.print("answered: {}\n", .{answered});
        var world: World = .{};
        for ([_]u8{ 1, 2, 3 }) |text| world.run(text, .done);
        world.disk.log.cut(2);
        world.disk.writes += 1;
        if (answered) world.disk.log.turn(50);
        world.restart();
        try world.open();
        try testing.expect(!world.dropped);
        try expectOpened(&world, .{
            .way = .transcript,
            .conversation = if (answered) &.{ 1, 50 } else &.{1},
            .marks = &.{ .saved, .rewound, .rewound },
            .segments = if (answered) &.{interrupted(1, 2, 3)} else &.{},
        });
    }
}

test "what is written after a rewind that was taken over comes after it" {
    for ([_]bool{ false, true }) |went_on_here| {
        errdefer std.debug.print("a turn here in between: {}\n", .{went_on_here});
        var world: World = .{};
        world.run(1, .done);
        world.run(2, .done);
        world.theirs().cut(2);
        world.restart();
        try world.open();
        try expectOpened(&world, .{ .way = .transcript, .conversation = &.{1}, .marks = &.{ .saved, .rewound }, .segments = &.{foreign(2, 0, 1)} });
        // Let go with no turn of its own, or with one.
        if (went_on_here) world.run(3, .done);
        const last: u64 = if (went_on_here) 3 else 2;
        world.theirs().turn(50);
        world.restart();
        world.sent = null;
        try world.open();
        const end = world.disk.log.len;
        try testing.expectEqualDeep(@as([]const Segment, &.{ foreign(2, 0, 1), foreign(last, end - 2, end - 1) }), world.segments[0..world.segment_count]);
        try testing.expectEqual(Copy.rewound, world.runs[1].copy);
        try testing.expectEqual(7, world.sent.?);
    }
}

test "an interrupted turn stays apart from what the other application added" {
    var world: World = .{};
    world.run(1, .done);
    world.run(2, .saved);
    world.theirs().turn(50);
    world.restart();
    try world.open();
    try expectOpened(&world, .{ .way = .transcript, .conversation = &.{ 1, 2, 50 }, .marks = &.{ .saved, .unknown }, .segments = &.{ interrupted(2, 2, 3), foreign(2, 4, 5) } });
}

test "what was written between the last look and the lock sends the message back" {
    var world: World = .{};
    world.run(1, .done);
    world.restart();
    try world.send(.viewed);
    world.theirs().turn(50);
    try world.send(.{ .open = 7 });
    try expectOpened(&world, .{ .way = .transcript, .conversation = &.{ 1, 50 }, .marks = &.{.saved}, .segments = &.{foreign(1, 2, 3)}, .returned = .draft });
}

test "a folder that cannot be read opens nothing and gives nothing up" {
    for ([_]@FieldType(opening.AbsenceFacts, "root"){ .unavailable, .moved }) |root| for ([_]Until{ .submitted, .done }) |until| {
        var world: World = .{ .root = root };
        world.run(1, until);
        const published = world.published;
        world.restart();
        try world.send(.viewed);
        try world.send(.{ .open = 7 });
        try testing.expectEqual(machine.Code.unavailable, machine.codeOf(world.state));
        try testing.expectEqual(machine.Controls{ .copy = true }, machine.controlsOf(world.state, world.now_ms));
        try testing.expectEqual(machine.ReturnedMessage{ .id = 7, .to = .resend }, world.returned.?);
        try testing.expect(world.session == null and world.opened_by == null);
        try testing.expectEqual(published, world.published);

        // It is back, and so is everything in it.
        world.root = .usable;
        world.returned = null;
        world.restart();
        try world.open();
        try testing.expectEqual(7, world.sent.?);
    };
}

test "a damaged checkpoint: the shared copy when it is whole, else the user's choice" {
    var world: World = .{ .checkpoint_damaged = true };
    world.run(1, .done);
    world.run(2, .done);
    world.restart();
    try world.open();
    try testing.expectEqual(Way.transcript, world.opened_by.?);
    try testing.expect(world.from_copy);
    try testing.expectEqual(7, world.sent.?);

    for ([_]Copy{ .unknown, .unsaved }) |copy| {
        world = .{ .checkpoint_damaged = true };
        world.run(1, .done);
        if (copy == .unsaved) world.runUnsaved(2, .untouched) else {
            world.run(2, .done);
            // From before Runs were marked.
            for (world.runs[0..2]) |*own| own.copy = .unknown;
        }
        world.restart();
        try world.open();
        try testing.expect(world.session == null);
        try testing.expectEqual(machine.Notice.checkpoint_unusable, world.state.viewer.notice);
        try testing.expectEqual(machine.ReturnedMessage{ .id = 7, .to = .resend }, world.returned.?);
        try testing.expect(world.checkpoint != null);

        try world.send(.open_from_copy);
        try testing.expectEqual(Way.transcript, world.opened_by.?);
        try testing.expect(world.from_copy and world.sent == null);
        // The turn that was not saved stays in the Task, and says so.
        try testing.expectEqual(2, world.run_count);
        if (copy == .unsaved) {
            try testing.expectEqual(2, world.runs[1].id);
            try testing.expectEqual(Copy.left_out, world.runs[1].copy);
        }
    }
}
