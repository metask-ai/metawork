//! Cross-process tests of the Foundation fs family: directory-lock
//! exclusion between processes, release after a holder is killed, locks not
//! surviving in a child, and the disk a process killed at each step boundary
//! leaves behind. The second process is tests/support/fs_fixture.zig.

const std = @import("std");
const builtin = @import("builtin");
const fs = @import("metawork_fs_contract");
const engine = @import("metawork_fs_engine");

const t = std.testing;
const prefix = fs.Prefix.init("fixture");

const Fixture = struct {
    child: std.process.Child,
    buffer: [256]u8 = undefined,
    reader: std.Io.File.Reader = undefined,

    /// `extra` holds name/value pairs added to the child's environment.
    fn start(role: []const u8, dir: []const u8, extra: []const [2][]const u8) !*Fixture {
        const path = try std.process.Environ.getAlloc(t.environ, t.allocator, "METAWORK_FS_FIXTURE");
        defer t.allocator.free(path);
        var environment = try std.process.Environ.createMap(t.environ, t.allocator);
        defer environment.deinit();
        try environment.put("METAWORK_FS_FIXTURE_ROLE", role);
        try environment.put("METAWORK_FS_FIXTURE_DIR", dir);
        for (extra) |pair| try environment.put(pair[0], pair[1]);
        const self = try t.allocator.create(Fixture);
        errdefer t.allocator.destroy(self);
        self.* = .{ .child = try std.process.spawn(t.io, .{
            .argv = &.{path},
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .environ_map = &environment,
            .create_no_window = true,
        }) };
        self.reader = self.child.stdout.?.readerStreaming(t.io, &self.buffer);
        return self;
    }

    fn line(self: *Fixture) ![]const u8 {
        const text = try self.reader.interface.takeDelimiterExclusive('\n');
        if (try self.reader.interface.takeByte() != '\n') return error.InvalidLine;
        return text;
    }

    fn expectLine(self: *Fixture, expected: []const u8) !void {
        try t.expectEqualStrings(expected, try self.line());
    }

    /// Closes stdin and reaps the child once it exits on its own.
    fn finish(self: *Fixture) !void {
        self.child.stdin.?.close(t.io);
        self.child.stdin = null;
        _ = try self.child.wait(t.io);
        t.allocator.destroy(self);
    }

    /// Kills the child abruptly, like a crash, and reaps it.
    fn crash(self: *Fixture) void {
        if (builtin.os.tag == .windows) {
            self.child.kill(t.io);
        } else {
            std.posix.kill(self.child.id.?, std.posix.SIG.KILL) catch {};
            _ = self.child.wait(t.io) catch {};
        }
        t.allocator.destroy(self);
    }
};

const Scratch = struct {
    tmp: t.TmpDir,
    path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    engine: engine.Engine = undefined,

    fn init(self: *Scratch) !void {
        self.* = .{ .tmp = t.tmpDir(.{ .iterate = true }) };
        self.path_len = try self.tmp.dir.realPath(t.io, &self.path_buffer);
        self.engine.init(t.io);
    }

    fn path(self: *const Scratch) []const u8 {
        return self.path_buffer[0..self.path_len];
    }

    fn files(self: *Scratch) fs.Files {
        return self.engine.files(0);
    }

    fn deinit(self: *Scratch) void {
        self.engine.deinit();
        self.tmp.cleanup();
    }
};

fn now() std.Io.Clock.Timestamp {
    return std.Io.Clock.Timestamp.now(t.io, .awake);
}

fn microsecondsSince(start: std.Io.Clock.Timestamp) i64 {
    return start.durationTo(now()).raw.toMicroseconds();
}

test "a lock held by one process excludes others until it is released" {
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    const holder = try Fixture.start("hold", scratch.path(), &.{});
    try holder.expectLine("locked");
    try t.expectError(error.Busy, scratch.files().lock(t.io, scratch.tmp.dir, prefix, null));
    const other = try Fixture.start("try", scratch.path(), &.{});
    try other.expectLine("Busy");
    try other.finish();
    try holder.finish();
    // holder printed `unlocked` before exiting.
    const held = try scratch.files().lock(t.io, scratch.tmp.dir, prefix, null);
    scratch.files().unlock(t.io, held);
}

test "a killed holder's lock is released, and how soon" {
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    const rounds = 20;
    var after_kill: [rounds]i64 = undefined;
    var after_exit: [rounds]i64 = undefined;
    for (0..rounds) |round| {
        const holder = try Fixture.start("hold", scratch.path(), &.{});
        try holder.expectLine("locked");
        const killed = now();
        holder.crash();
        const exited = now();
        const held = while (true) {
            if (scratch.files().lock(t.io, scratch.tmp.dir, prefix, null)) |taken| {
                break taken;
            } else |err| {
                if (err != error.Busy) return err;
                if (microsecondsSince(killed) > 10 * std.time.us_per_s) return error.LockNeverReleased;
                try t.io.sleep(.fromMilliseconds(1), .awake);
            }
        };
        after_kill[round] = microsecondsSince(killed);
        after_exit[round] = microsecondsSince(exited);
        scratch.files().unlock(t.io, held);
    }
    std.mem.sort(i64, &after_kill, {}, std.sort.asc(i64));
    std.mem.sort(i64, &after_exit, {}, std.sort.asc(i64));
    std.debug.print(
        "fs lock release on {s}, {d} rounds, microseconds from kill: min {d} median {d} max {d}; from reaped exit: min {d} median {d} max {d}\n",
        .{ @tagName(builtin.os.tag), rounds, after_kill[0], after_kill[rounds / 2], after_kill[rounds - 1], after_exit[0], after_exit[rounds / 2], after_exit[rounds - 1] },
    );
}

test "a process started while the lock is held does not keep it" {
    var scratch: Scratch = undefined;
    try scratch.init();
    defer scratch.deinit();
    const held = try scratch.files().lock(t.io, scratch.tmp.dir, prefix, null);
    const bystander = try Fixture.start("wait", scratch.path(), &.{});
    try bystander.expectLine("ready");
    scratch.files().unlock(t.io, held);
    const other = try Fixture.start("try", scratch.path(), &.{});
    try other.expectLine("locked");
    try other.expectLine("unlocked");
    try other.finish();
    try bystander.finish();
}

const Case = struct {
    op: []const u8,
    steps: []const fs.Step,
    /// Steps up to and including this one stop before the change.
    last_unchanged: fs.Step,
    setup: *const fn (std.Io.Dir) anyerror!void,
    expect: *const fn (std.Io.Dir, bool) anyerror!void,
};

fn writeTarget(dir: std.Io.Dir) !void {
    try dir.writeFile(t.io, .{ .sub_path = "target", .data = "OLD" });
}

fn writeSource(dir: std.Io.Dir) !void {
    try dir.writeFile(t.io, .{ .sub_path = "source", .data = "SRC" });
}

fn writeVictim(dir: std.Io.Dir) !void {
    try dir.writeFile(t.io, .{ .sub_path = "victim", .data = "V" });
}

fn nothing(_: std.Io.Dir) !void {}

fn expectContent(dir: std.Io.Dir, name: []const u8, expected: []const u8) !void {
    var buffer: [64]u8 = undefined;
    try t.expectEqualStrings(expected, try dir.readFile(t.io, name, &buffer));
}

fn expectAbsent(dir: std.Io.Dir, name: []const u8) !void {
    try t.expectError(error.FileNotFound, dir.statFile(t.io, name, .{ .follow_symlinks = false }));
}

fn replaced(dir: std.Io.Dir, changed: bool) !void {
    try expectContent(dir, "target", if (changed) "NEW" else "OLD");
}

fn committed(dir: std.Io.Dir, changed: bool) !void {
    try expectContent(dir, "target", if (changed) "STAGED" else "OLD");
}

fn created(dir: std.Io.Dir, changed: bool) !void {
    if (changed) try expectContent(dir, "fresh", "NEW") else try expectAbsent(dir, "fresh");
}

fn moved(dir: std.Io.Dir, changed: bool) !void {
    // Exactly one of the two names, with the same bytes.
    try expectContent(dir, if (changed) "moved" else "source", "SRC");
    try expectAbsent(dir, if (changed) "source" else "moved");
}

fn removed(dir: std.Io.Dir, changed: bool) !void {
    if (changed) try expectAbsent(dir, "victim") else try expectContent(dir, "victim", "V");
}

fn madeDirectory(dir: std.Io.Dir, changed: bool) !void {
    if (!changed) return expectAbsent(dir, "made");
    const made = try dir.openDir(t.io, "made", .{});
    made.close(t.io);
}

const cases = [_]Case{
    .{ .op = "replace", .steps = &.{ .validate, .create_temp, .write, .flush, .rename, .sync_parent }, .last_unchanged = .rename, .setup = writeTarget, .expect = replaced },
    .{ .op = "create", .steps = &.{ .validate, .create_temp, .write, .flush, .rename, .sync_parent }, .last_unchanged = .rename, .setup = nothing, .expect = created },
    .{ .op = "commit", .steps = &.{ .create_temp, .validate, .flush, .rename, .sync_parent }, .last_unchanged = .rename, .setup = writeTarget, .expect = committed },
    .{ .op = "move", .steps = &.{ .validate, .preflight, .rename, .sync_parent }, .last_unchanged = .rename, .setup = writeSource, .expect = moved },
    .{ .op = "remove", .steps = &.{ .validate, .delete, .sync_parent }, .last_unchanged = .delete, .setup = writeVictim, .expect = removed },
    .{ .op = "ensure_dir", .steps = &.{ .validate, .preflight, .create_dir, .sync_parent, .open }, .last_unchanged = .create_dir, .setup = nothing, .expect = madeDirectory },
};

fn countTemps(dir: std.Io.Dir) !usize {
    const listing = try dir.openDir(t.io, ".", .{ .iterate = true });
    defer listing.close(t.io);
    var entries = listing.iterate();
    var count: usize = 0;
    while (try entries.next(t.io)) |entry| count += @intFromBool(fs.isTempName(prefix, entry.name));
    return count;
}

test "a process killed at every step boundary leaves the documented state" {
    for (cases) |case| {
        for (case.steps) |step| {
            var scratch: Scratch = undefined;
            try scratch.init();
            defer scratch.deinit();
            const dir = scratch.tmp.dir;
            try case.setup(dir);
            try dir.writeFile(t.io, .{ .sub_path = "bystander", .data = "keep" });
            const victim = try Fixture.start("crash", scratch.path(), &.{
                .{ "METAWORK_FS_FIXTURE_OP", case.op },
                .{ "METAWORK_FS_FIXTURE_STEP", @tagName(step) },
            });
            victim.expectLine("stopped") catch |err| {
                std.debug.print("{s} never stopped at {s}\n", .{ case.op, @tagName(step) });
                victim.crash();
                return err;
            };
            victim.crash();
            // What the next start finds: the documented state, plus at most
            // one temporary file that its owner's sweep removes.
            const changed = @intFromEnum(step) > @intFromEnum(case.last_unchanged);
            case.expect(dir, changed) catch |err| {
                std.debug.print("{s} killed at {s}: unexpected state\n", .{ case.op, @tagName(step) });
                return err;
            };
            try t.expect(try countTemps(dir) <= 1);
            const swept = scratch.files().sweep(t.io, dir, prefix);
            try t.expectEqual(@as(u32, 0), swept.failed);
            try t.expectEqual(@as(usize, 0), try countTemps(dir));
            try expectContent(dir, "bystander", "keep");
        }
    }
}
