//! Tests of renaming, archiving and deleting a shared Task over a real history,
//! with MetaWork ending between any two steps
//! (docs/product-architecture.md, "共享会话"). The shared directory is a model
//! that answers as AgentCore does.

const std = @import("std");
const agent = @import("metawork_agent");
const product_control = @import("metawork_product_control");
const product_task = @import("metawork_product_task");
const history_store = @import("history_store.zig");
const Fixture = @import("stores.zig").testing.Fixture;
const Start = @import("stores.zig").testing.Start;

const saved_change = agent.saved_change;
const testing = std.testing;
const io = std.testing.io;

const root = "/shared/sessions";
const ids = [_][24]u8{ "0123456789abcdef01234501".*, "0123456789abcdef01234502".*, "0123456789abcdef01234503".* };

/// The saved sessions of Tasks 1 to 3. Jobs reach it from their own threads,
/// one at a time in these tests.
const Shared = struct {
    const Copy = struct { there: bool = true, deleted: bool = false, content: []const u8 = "120:ab:cd", title: [256]u8 = undefined, title_len: usize = 0, archived: bool = false };

    mutex: std.Io.Mutex = .init,
    sessions: [ids.len]Copy = @splat(.{}),
    readable: bool = true,
    held: bool = false,
    /// Do what is asked, and end before saying so.
    loses_answers: bool = false,
    asked: usize = 0,
    deletions: usize = 0,
    vtable: agent.RuntimePort.VTable = undefined,

    fn port(self: *Shared) agent.RuntimePort {
        self.vtable = agent.RuntimePort.quiet.vtable.*;
        self.vtable.change_saved = changeSaved;
        return .{ .context = self, .vtable = &self.vtable };
    }

    fn askedSoFar(self: *Shared) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.asked;
    }

    fn at(self: *Shared, id: [24]u8) *Copy {
        for (ids, &self.sessions) |known, *session| if (std.mem.eql(u8, &known, &id)) return session;
        unreachable;
    }

    fn changeSaved(context: ?*anyopaque, target: saved_change.Target, change: saved_change.Change) saved_change.Outcome {
        const self: *Shared = @ptrCast(@alignCast(context.?));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.asked += 1;
        if (!self.readable) return .root_unavailable;
        const session = self.at(target.place.id);
        if (!session.there) return .{ .missing = .{ .deleted = session.deleted } };
        if (self.held) return .in_use;
        switch (change) {
            .rename => |rename| {
                @memcpy(session.title[0..rename.title.len], rename.title);
                session.title_len = rename.title.len;
            },
            .set_archived => |archived| session.archived = archived,
            .delete => |expected| {
                if (!std.mem.eql(u8, expected.slice(), session.content)) return .{ .content_changed = saved_change.Version.of(session.content) };
                session.there = false;
                self.deletions += 1;
            },
        }
        return if (self.loses_answers) .unknown else .done;
    }
};

const Site = struct {
    temporary: std.testing.TmpDir,
    fixture: Fixture,
    shared: Shared = .{},

    const Saved = struct { deleting: bool = false, published: bool = true, own: ?[]const u8 = "120:ab:cd", synced_title: ?[]const u8 = "history", archived: bool = false, synced_archived: bool = false };

    fn init(self: *Site, saved: []const Saved) !void {
        self.temporary = std.testing.tmpDir(.{});
        errdefer self.temporary.cleanup();
        try self.fixture.init(&self.temporary);
        self.shared = .{};
        for (saved, 0..) |_, index| {
            const title = "history";
            @memcpy(self.shared.sessions[index].title[0..title.len], title);
            self.shared.sessions[index].title_len = title.len;
        }
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const state = try history_store.testHistory(a, saved.len, 1, "words");
        for (saved, @constCast(state.tasks), 0..) |entry, *task, index| {
            task.archived = entry.archived;
            task.share_state = "shared";
            task.shared = .{
                .session_id = &ids[index],
                .origin = "metawork",
                .root = root,
                .published = entry.published,
                .deleting = entry.deleting,
                .synced = if (entry.synced_title) |title| .{ .title = title, .archived = entry.synced_archived } else null,
                .own = if (entry.own) |own| .{ .content_id = own, .count = 2 } else null,
            };
        }
        const workbench = self.fixture.paths.workbenchDir();
        try std.Io.Dir.cwd().createDirPath(io, workbench);
        var store = try history_store.Store.init(io, testing.allocator, workbench);
        defer store.deinit();
        var published = (try store.load(testing.allocator, 1)).?;
        published.deinit();
        var candidate: product_task.history.Candidate = .{ .value = state };
        try testing.expectEqual(product_task.history.Commit.committed, store.commit(&candidate, true));
    }

    fn deinit(self: *Site) void {
        self.fixture.deinit();
        self.temporary.cleanup();
    }
};

/// One start of MetaWork. `history_dies_after` counts the commits that still
/// reach the disk: what comes later is what a crash there loses.
const Session = struct {
    start: Start,
    shared: *Shared,
    commit_fn: *const fn (?*anyopaque, *product_task.history.Candidate, u64, bool) product_task.history.Commit,
    context: ?*anyopaque,
    commits_left: usize = std.math.maxInt(usize),

    fn begin(self: *Session, site: *Site) !void {
        try self.start.start(&site.fixture);
        self.shared = &site.shared;
        const control = self.start.control;
        control.agent_runtime.* = site.shared.port();
        self.commits_left = std.math.maxInt(usize);
        self.commit_fn = control.task_persistence.generation_commit_fn.?;
        self.context = control.task_persistence.context;
    }

    /// Everything the history is told after `left` more commits is lost.
    fn dieAfter(self: *Session, left: usize) void {
        self.commits_left = left;
        dying = self;
        self.start.control.task_persistence.generation_commit_fn = commit;
    }

    /// The port's context is the store's own, so the one that dies is here.
    var dying: *Session = undefined;

    fn commit(context: ?*anyopaque, candidate: *product_task.history.Candidate, epoch: u64, confirmed: bool) product_task.history.Commit {
        if (dying.commits_left == 0) return .failed;
        dying.commits_left -= 1;
        return dying.commit_fn(context, candidate, epoch, confirmed);
    }

    fn end(self: *Session) void {
        self.start.stop();
    }

    /// Lets every change that is under way end. An answer may be taken late in
    /// a pass, after the one place that lets a Task go; the application is then
    /// woken once more. So the last pass is one in which nothing was asked.
    fn settle(self: *Session) !void {
        for (0..10_000) |_| {
            const asked = self.shared.askedSoFar();
            const idle_before = self.idle();
            self.start.control.syncLifecycle();
            if (!self.idle()) {
                try io.sleep(.fromMilliseconds(1), .awake);
            } else if (idle_before and asked == self.shared.askedSoFar()) return;
        }
        return error.TestTimedOut;
    }

    fn idle(self: *Session) bool {
        for (self.start.control.shared_change_jobs.jobs) |job| if (job != null) return false;
        return true;
    }

    fn task(self: *Session, id: u64) std.meta.Elem(@FieldType(@TypeOf(self.start.control.task_runtime), "tasks")) {
        for (self.start.control.task_runtime.tasks) |entry| if (entry) |value| if (value.durable.id == id) return value;
        return null;
    }
};

/// The next start, and what it makes of what was left.
fn afterRestart(site: *Site, expected: struct { task: bool, copy: bool, deleting: bool = false }) !void {
    var next: Session = undefined;
    try next.begin(site);
    defer next.end();
    try next.settle();
    try testing.expectEqual(expected.copy, site.shared.sessions[0].there);
    const found = next.task(1);
    try testing.expectEqual(expected.task, found != null);
    if (found) |task| {
        try testing.expectEqual(expected.deleting, task.durable.shared.bindingConst().?.deleting);
        try testing.expect(task.durable.runs[0] != null);
    }
    // No other Task's copy or record is ever touched.
    for (site.shared.sessions[1..]) |session| try testing.expect(session.there);
    try testing.expect(next.task(2) != null and next.task(3) != null);
}

test "a shared deletion takes the copy and then the Task" {
    var site: Site = undefined;
    try site.init(&.{ .{}, .{}, .{} });
    defer site.deinit();
    {
        var session: Session = undefined;
        try session.begin(&site);
        defer session.end();
        try session.start.control.deleteTask(1);
        try session.settle();
        try testing.expect(session.task(1) == null and !site.shared.sessions[0].there);
    }
    try afterRestart(&site, .{ .task = false, .copy = false });
}

test "whatever a shared deletion was interrupted by, the next start leaves both or neither" {
    // How many commits of the deletion reach the disk.
    for ([_]struct { commits: usize, task: bool }{
        // Not even the mark: nothing was deleted anywhere.
        .{ .commits = 0, .task = true },
        // The mark, and the copy is gone: the next start finishes.
        .{ .commits = 1, .task = false },
        .{ .commits = 2, .task = false },
    }) |case| {
        errdefer std.debug.print("commits: {d}\n", .{case.commits});
        var site: Site = undefined;
        try site.init(&.{ .{}, .{}, .{} });
        defer site.deinit();
        {
            var session: Session = undefined;
            try session.begin(&site);
            defer session.end();
            // What a start writes by itself is not counted.
            try session.settle();
            session.dieAfter(case.commits);
            session.start.control.deleteTask(1) catch {};
            session.settle() catch {};
            if (case.commits == 0) try testing.expectEqual(0, site.shared.asked);
        }
        try afterRestart(&site, .{ .task = case.task, .copy = case.task });
    }
}

test "a deletion that ended before the copy went, or before it was known, goes on" {
    for ([_]enum { before, answer_lost }{ .before, .answer_lost }) |point| {
        var site: Site = undefined;
        try site.init(&.{ .{ .deleting = true }, .{}, .{} });
        defer site.deinit();
        if (point == .answer_lost) site.shared.sessions[0].there = false;
        try afterRestart(&site, .{ .task = false, .copy = false });
        try testing.expectEqual(@intFromBool(point == .before), site.shared.deletions);
    }
}

test "a deletion resumed while the shared directory cannot be read keeps everything until it can" {
    var site: Site = undefined;
    try site.init(&.{ .{ .deleting = true }, .{}, .{} });
    defer site.deinit();
    site.shared.readable = false;
    try afterRestart(&site, .{ .task = true, .copy = true, .deleting = true });
    {
        var session: Session = undefined;
        try session.begin(&site);
        defer session.end();
        try session.settle();
        try testing.expectEqual(product_task.sharing.manage.Why.root_unavailable, session.task(1).?.shared_progress.refused.?.why);
        site.shared.readable = true;
        try session.start.control.retrySharedDeletion(1);
        try session.settle();
        try testing.expect(session.task(1) == null and !site.shared.sessions[0].there);
    }
    try afterRestart(&site, .{ .task = false, .copy = false });
}

test "a resumed deletion is over when the copy is gone, whoever took it and whatever else is gone" {
    for ([_]bool{ true, false }) |marked| {
        var site: Site = undefined;
        try site.init(&.{ .{ .deleting = true }, .{}, .{} });
        defer site.deinit();
        for (&site.shared.sessions) |*session| session.there = false;
        site.shared.sessions[0].deleted = marked;
        var session: Session = undefined;
        try session.begin(&site);
        defer session.end();
        try session.settle();
        try testing.expect(session.task(1) == null);
        // The others are missing, and nobody asked for them to go.
        try testing.expect(session.task(2) != null and session.task(3) != null);
        try testing.expectEqual(0, site.shared.deletions);
    }
}

test "a resumed deletion never takes what was written since" {
    for ([_]?[]const u8{ "120:ab:cd", null }) |own| {
        var site: Site = undefined;
        try site.init(&.{ .{ .deleting = true, .own = own }, .{}, .{} });
        defer site.deinit();
        site.shared.sessions[0].content = "240:ef:cd";
        try afterRestart(&site, .{ .task = true, .copy = true });
        try afterRestart(&site, .{ .task = true, .copy = true });
        try testing.expectEqual(0, site.shared.deletions);
    }
}

test "a session in use is not deleted, and one with news only when the user asks again" {
    var site: Site = undefined;
    try site.init(&.{ .{}, .{}, .{} });
    defer site.deinit();
    const Why = product_task.sharing.manage.Why;
    {
        var session: Session = undefined;
        try session.begin(&site);
        defer session.end();
        site.shared.held = true;
        try session.start.control.deleteTask(1);
        try session.settle();
        const task = session.task(1).?;
        try testing.expect(task.deletion == .idle and !task.durable.shared.bindingConst().?.deleting);
        try testing.expectEqual(Why.in_use, task.shared_progress.refused.?.why);
        site.shared.held = false;
        site.shared.sessions[0].content = "240:ef:cd";
        try session.start.control.deleteTask(1);
        try session.settle();
        try testing.expectEqual(Why.content_changed, task.shared_progress.refused.?.why);
        try testing.expect(site.shared.sessions[0].there);
    }
    try afterRestart(&site, .{ .task = true, .copy = true });
    {
        var session: Session = undefined;
        try session.begin(&site);
        defer session.end();
        try session.start.control.deleteTask(1);
        try session.settle();
        try session.start.control.deleteTask(1);
        try session.settle();
        try testing.expect(session.task(1) == null and !site.shared.sessions[0].there);
    }
}

test "a copy that may never have been made is asked for once and then lets the Task go" {
    var site: Site = undefined;
    try site.init(&.{ .{ .published = false, .own = null, .synced_title = null }, .{}, .{} });
    defer site.deinit();
    site.shared.sessions[0].there = false;
    var session: Session = undefined;
    try session.begin(&site);
    defer session.end();
    try session.start.control.deleteTask(1);
    try session.settle();
    try testing.expect(session.task(1) == null);
    try testing.expectEqual(1, site.shared.asked);
}

test "a shared Task is archived after its copy, and a crash in between is made good" {
    var site: Site = undefined;
    try site.init(&.{ .{}, .{}, .{} });
    defer site.deinit();
    {
        var session: Session = undefined;
        try session.begin(&site);
        defer session.end();
        site.shared.held = true;
        try session.start.control.setTaskArchived(1, true);
        try session.settle();
        try testing.expect(!session.task(1).?.durable.archived);
        site.shared.held = false;
        session.dieAfter(0);
        try session.start.control.setTaskArchived(1, true);
        try session.settle();
        try testing.expect(site.shared.sessions[0].archived);
    }
    var next: Session = undefined;
    try next.begin(&site);
    defer next.end();
    try testing.expect(!next.task(1).?.durable.archived);
    // The next look at the copy.
    next.start.control.followShared(1, .{ .title = "history", .title_by_user = true, .archived = true });
    try testing.expect(next.task(1).?.durable.archived);
    try testing.expect(next.task(1).?.durable.shared.bindingConst().?.synced.?.archived);
}

test "a title goes to the copy, waits while it is in use, and follows the other side" {
    var site: Site = undefined;
    try site.init(&.{ .{}, .{}, .{} });
    defer site.deinit();
    const saved = &site.shared.sessions[0];
    {
        var session: Session = undefined;
        try session.begin(&site);
        defer session.end();
        site.shared.held = true;
        try session.start.control.renameTask(1, "mine");
        try session.settle();
        try testing.expectEqualStrings("mine", session.task(1).?.durable.title);
        try testing.expectEqualStrings("history", saved.title[0..saved.title_len]);
    }
    site.shared.held = false;
    var next: Session = undefined;
    try next.begin(&site);
    defer next.end();
    try next.settle();
    try testing.expectEqualStrings("mine", saved.title[0..saved.title_len]);
    try testing.expectEqualStrings("mine", next.task(1).?.durable.shared.bindingConst().?.synced.?.title);
    next.start.control.followShared(1, .{ .title = "theirs", .title_by_user = true, .archived = false });
    try testing.expectEqualStrings("theirs", next.task(1).?.durable.title);
    // One AgentCore made up from the first message is nobody's change.
    next.start.control.followShared(1, .{ .title = null, .title_by_user = false, .archived = false });
    try testing.expectEqualStrings("theirs", next.task(1).?.durable.title);
}
