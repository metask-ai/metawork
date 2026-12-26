//! What tests of shared sessions over canonical Core have in common: the one
//! directory they use, and another product as a process of its own.
const f = @import("lifecycle_fixture");
const std = f.std;
const wire = f.wire;

const allocator = std.testing.allocator;
const io = std.testing.io;

/// AgentCore takes its directories from the first Runtime of a process and
/// refuses others, so every test here uses this one directory and finds it
/// empty. It is emptied only once every Runtime of the test before is gone:
/// what is left open would be deleted from under it.
pub const Folder = struct {
    var made: ?std.testing.TmpDir = null;
    var taken = false;
    var runtimes: usize = 0;

    pub fn take() !std.Io.Dir {
        if (taken or runtimes != 0) return error.EarlierTestStillOpen;
        if (made == null) made = std.testing.tmpDir(.{ .iterate = true });
        try empty();
        taken = true;
        return made.?.dir;
    }

    /// Keeps everything, and every later test out, while a Runtime is left.
    pub fn give() void {
        if (runtimes != 0) return std.debug.print("{d} Runtimes are still open\n", .{runtimes});
        empty() catch |err| return std.debug.print("the directory could not be emptied: {t}\n", .{err});
        taken = false;
    }

    pub fn runtimeCreated() void {
        runtimes += 1;
    }

    pub fn runtimeDestroyed() void {
        runtimes -= 1;
    }

    fn empty() !void {
        const dir = made.?.dir;
        // Each deletion may move what an iteration would see next.
        while (true) {
            var entries = dir.iterate();
            const entry = try entries.next(io) orelse return;
            var name: [std.fs.max_name_bytes]u8 = undefined;
            @memcpy(name[0..entry.name.len], entry.name);
            try dir.deleteTree(io, name[0..entry.name.len]);
        }
    }
};

/// The other product. A step is done once it is answered; a process that ended
/// answers nothing, which fails the test. `finish` is for the end of a test:
/// the process must have ended well.
pub const Peer = struct {
    child: std.process.Child,
    ended: bool = false,
    /// The last session it did not get open, for a test that fails.
    refused: Refused = .{},

    pub const Refused = struct {
        status: u32 = 0,
        after_ms: i64 = 0,
        text: [1024]u8 = undefined,
        len: usize = 0,

        pub fn print(self: *const Refused) void {
            std.debug.print("AgentCore did not open it: status {d} after {d} ms: {s}\n", .{ self.status, self.after_ms, self.text[0..self.len] });
        }
    };

    pub const Reply = struct {
        status: u32,
        synced: bool,
        wrote: ?[]const u8,
        content_id: []const u8,
        answer: []const u8,
    };

    pub fn start(program: []const u8, root: []const u8, workspace: []const u8, endpoint: []const u8) !Peer {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var self: Peer = .{ .child = try std.process.spawn(io, .{
            .argv = &.{
                program,
                try std.fs.path.join(arena, &.{ root, "metacodes" }),
                try std.fs.path.join(arena, &.{ root, "shared" }),
                workspace,
                try std.fs.path.join(arena, &.{ root, "home" }),
                endpoint,
                "metacodes",
            },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .create_no_window = true,
        }) };
        errdefer self.deinit();
        var storage: [16]u8 = undefined;
        var reader = self.child.stdout.?.readerStreaming(io, &storage);
        try std.testing.expectEqualStrings("ready", try reader.interface.takeDelimiterExclusive('\n'));
        return self;
    }

    /// Ends it, if the test did not get to `finish`.
    pub fn deinit(self: *Peer) void {
        if (!self.ended) self.child.kill(io);
        self.* = undefined;
    }

    pub fn finish(self: *Peer) !void {
        self.child.stdin.?.close(io);
        self.child.stdin = null;
        const term = try self.child.wait(io);
        self.ended = true;
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    }

    /// It dies where it is, and says nothing to anybody. Without the dialog a
    /// crash would bring up.
    pub fn die(self: *Peer) !void {
        if (@import("builtin").os.tag == .windows) {
            self.child.kill(io);
            self.ended = true;
            return;
        }
        try std.posix.kill(self.child.id.?, .KILL);
        const term = try self.child.wait(io);
        self.ended = true;
        try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, term);
    }

    /// The answer is `arena`'s.
    fn ask(self: *Peer, arena: std.mem.Allocator, request: anytype) !Reply {
        try self.send(arena, request);
        return self.receive(arena);
    }

    fn send(self: *Peer, arena: std.mem.Allocator, request: anytype) !void {
        const line = try std.json.Stringify.valueAlloc(arena, request, .{});
        try self.child.stdin.?.writeStreamingAll(io, try std.mem.concat(arena, u8, &.{ line, "\n" }));
    }

    fn receive(self: *Peer, arena: std.mem.Allocator) !Reply {
        var storage: [64 * 1024]u8 = undefined;
        var reader = self.child.stdout.?.readerStreaming(io, &storage);
        return std.json.parseFromSliceLeaky(Reply, arena, try arena.dupe(u8, try reader.interface.takeDelimiterExclusive('\n')), .{});
    }

    fn status(self: *Peer, request: anytype) !u32 {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        return (try self.ask(arena.allocator(), request)).status;
    }

    pub fn open(self: *Peer, id: []const u8, how: enum { fresh, transcript }, gate: bool) !u32 {
        return self.openWith(id, @tagName(how), gate, false);
    }

    /// Opens a saved one, and has the model give it a title after a turn where
    /// it has none.
    pub fn openAndTitle(self: *Peer, id: []const u8) !u32 {
        return self.openWith(id, "transcript", false, true);
    }

    fn openWith(self: *Peer, id: []const u8, how: []const u8, gate: bool, titles: bool) !u32 {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const began = std.Io.Timestamp.now(io, .awake);
        const reply = try self.ask(arena.allocator(), .{ .do = "open", .id = id, .how = how, .gate = gate, .titles = titles });
        if (reply.status != wire.STATUS_OK) {
            const len = @min(reply.answer.len, self.refused.text.len);
            self.refused.status = reply.status;
            self.refused.after_ms = @intCast(began.durationTo(.now(io, .awake)).toMilliseconds());
            self.refused.len = len;
            @memcpy(self.refused.text[0..len], reply.answer[0..len]);
        }
        return reply.status;
    }

    /// Starts to open one and does not wait for it: `endOpen` does.
    pub fn beginOpen(self: *Peer, id: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        try self.send(arena.allocator(), .{ .do = "open", .id = id });
    }

    pub fn endOpen(self: *Peer) !u32 {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        return (try self.receive(arena.allocator())).status;
    }

    pub fn confirm(self: *Peer, arena: std.mem.Allocator, content_id: []const u8) !Reply {
        return self.ask(arena, .{ .do = "confirm", .content_id = content_id });
    }

    pub fn run(self: *Peer, run_id: u64, text: []const u8) !void {
        try std.testing.expectEqual(wire.STATUS_OK, try self.status(.{ .do = "run", .run_id = run_id, .text = text }));
    }

    /// Starts a turn and does not wait for it: `endRun` does.
    pub fn beginRun(self: *Peer, run_id: u64, text: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        try self.send(arena.allocator(), .{ .do = "run", .run_id = run_id, .text = text });
    }

    pub fn endRun(self: *Peer) !void {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        try std.testing.expectEqual(wire.STATUS_OK, (try self.receive(arena.allocator())).status);
    }

    /// Who has the session and whether somebody waits for it.
    pub const Seen = struct {
        exists: bool,
        occupancy: ?struct { state: []const u8, product: ?[]const u8 = null, phase: ?[]const u8 = null, handoff: ?[]const u8 = null } = null,
        handoff_request: ?struct { request_id: []const u8, requester_product: ?[]const u8 = null } = null,
        handoff_reply: ?struct { request_id: []const u8, reason: []const u8 } = null,
        message_count: u64 = 0,
        title: ?[]const u8 = null,
        title_source: ?[]const u8 = null,
    };

    /// Waits until the session has a title that is more than a guess, and says
    /// who gave it by AgentCore's name.
    pub fn untilNamed(self: *Peer, arena: std.mem.Allocator, id: []const u8) !struct { title: []const u8, source: []const u8 } {
        const began = std.Io.Timestamp.now(io, .awake);
        while (began.durationTo(.now(io, .awake)).toMilliseconds() < 20_000) {
            const seen = try self.look(arena, id);
            if (seen.title_source) |source| if (!std.mem.eql(u8, source, "guess")) return .{ .title = seen.title.?, .source = source };
            try io.sleep(.fromMilliseconds(20), .awake);
        }
        return error.NoTitleGiven;
    }

    pub fn look(self: *Peer, arena: std.mem.Allocator, id: []const u8) !Seen {
        const reply = try self.ask(arena, .{ .do = "look", .id = id });
        try std.testing.expectEqual(wire.STATUS_OK, reply.status);
        const told = try std.json.parseFromSliceLeaky(struct { sessions: []const Seen }, arena, reply.answer, .{ .ignore_unknown_fields = true });
        try std.testing.expectEqual(1, told.sessions.len);
        return told.sessions[0];
    }

    /// Asks whoever has the session to hand it over. A refusal is an answer.
    pub fn askFor(self: *Peer, arena: std.mem.Allocator, id: []const u8) !Reply {
        return self.ask(arena, .{ .do = "ask", .id = id });
    }

    /// The request somebody waits with for the session this one has.
    pub fn poll(self: *Peer, arena: std.mem.Allocator, wakeups: u32) !?[]const u8 {
        const reply = try self.ask(arena, .{ .do = "poll", .wakeups = wakeups });
        try std.testing.expectEqual(wire.STATUS_OK, reply.status);
        const told = try std.json.parseFromSliceLeaky(struct { request: ?struct { request_id: []const u8 } }, arena, reply.answer, .{ .ignore_unknown_fields = true });
        return if (told.request) |request| request.request_id else null;
    }

    /// Lets go of the session for that request, and closes it.
    pub fn yield(self: *Peer, arena: std.mem.Allocator, request_id: ?[]const u8) !void {
        const reply = try self.ask(arena, .{ .do = "yield", .request_id = request_id });
        try std.testing.expectEqual(wire.STATUS_OK, reply.status);
        try std.testing.expect((try std.json.parseFromSliceLeaky(struct { ready: bool }, arena, reply.answer, .{ .ignore_unknown_fields = true })).ready);
        try self.close();
    }

    /// Has something of its own to do first.
    pub fn decline(self: *Peer, request_id: []const u8) !void {
        try std.testing.expectEqual(wire.STATUS_OK, try self.status(.{ .do = "decline", .request_id = request_id }));
    }

    pub fn rewind(self: *Peer, position: u64) !void {
        try std.testing.expectEqual(wire.STATUS_OK, try self.status(.{ .do = "rewind", .position = position }));
    }

    /// Gives a session nobody has open a title.
    pub fn rename(self: *Peer, id: []const u8, title: []const u8) !void {
        try std.testing.expectEqual(wire.STATUS_OK, try self.status(.{ .do = "rename", .id = id, .text = title }));
    }

    pub fn compact(self: *Peer) !void {
        try std.testing.expectEqual(wire.STATUS_OK, try self.status(.{ .do = "compact" }));
    }

    /// Archives a session nobody has open.
    pub fn archive(self: *Peer, id: []const u8) !void {
        try std.testing.expectEqual(wire.STATUS_OK, try self.status(.{ .do = "archive", .id = id }));
    }

    pub fn delete(self: *Peer, id: []const u8, content_id: []const u8) !void {
        try std.testing.expectEqual(wire.STATUS_OK, try self.status(.{ .do = "delete", .id = id, .content_id = content_id }));
    }

    pub fn close(self: *Peer) !void {
        try std.testing.expectEqual(wire.STATUS_OK, try self.status(.{ .do = "close" }));
    }
};
