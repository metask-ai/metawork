const std = @import("std");
const builtin = @import("builtin");
const log = @import("metawork_log_contract");

const Atomic = std.atomic.Value;
const capacity = 128;
const rotate_bytes = 5 * 1024 * 1024;
const retain_bytes = 50 * 1024 * 1024;
const retain_ms = 14 * std.time.ms_per_day;

const Entry = struct {
    ts: i64,
    tid: u64,
    level: log.Level,
    event: log.Event,
    fields: log.Fields,
};

const Loss = struct {
    count: u64 = 0,
    first: i64 = std.math.maxInt(i64),
    last: i64 = std.math.minInt(i64),

    fn merge(self: *Loss, other: Loss) void {
        self.count += other.count;
        self.first = @min(self.first, other.first);
        self.last = @max(self.last, other.last);
    }

    fn add(self: *Loss, ts: i64) void {
        self.merge(.{ .count = 1, .first = ts, .last = ts });
    }
};

// A null item wakes a blocked reader for a flush. Records never wait for space.
const Queue = std.Io.Queue(?Entry);

pub const Engine = struct {
    io: std.Io,
    directory: [4096]u8 = undefined,
    dir_len: usize,
    process: log.Process,
    session: log.Session,
    header: log.Fields,
    storage: [capacity]?Entry = undefined,
    queue: Queue = undefined,
    admission: std.Io.Mutex = .init,
    admitted: u64 = 0,
    flush_target: u64 = 0,
    lost: Loss = .{},
    processed: Atomic(u64) = .init(0),
    progress: Atomic(u32) = .init(0),
    backoff_wake: std.Io.Event = .unset,
    closing: bool = false,
    filename: [32]u8 = undefined,
    name_len: usize = 0,
    finished: std.Io.Event = .unset,
    thread: std.Thread = undefined,

    pub fn init(self: *Engine, io: std.Io, directory: []const u8, process: log.Process, session: log.Session, header: log.Fields) !void {
        if (directory.len > self.directory.len or process == .renderer) return error.InvalidOptions;
        self.* = .{ .io = io, .dir_len = directory.len, .process = process, .session = session, .header = header };
        self.queue = .init(&self.storage);
        self.name_len = (try currentFilename(process, &self.filename)).len;
        @memcpy(self.directory[0..directory.len], directory);
    }

    pub fn start(self: *Engine) !void {
        self.thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, run, .{self});
    }

    pub fn sink(self: *Engine) log.Sink {
        return .{ .context = self, .emit_log_fn = submit };
    }

    fn submit(context: *anyopaque, level: log.Level, event: log.Event, fields: *const log.Fields) void {
        const self: *Engine = @ptrCast(@alignCast(context));
        if (level == .debug) return;
        const entry: Entry = .{ .ts = std.Io.Timestamp.now(self.io, .real).toMilliseconds(), .tid = std.Thread.getCurrentId(), .level = level, .event = event, .fields = fields.* };
        self.admission.lockUncancelable(self.io);
        defer self.admission.unlock(self.io);
        const n = self.queue.putUncancelable(self.io, &.{entry}, 0) catch return;
        if (n == 0) self.lost.add(entry.ts) else self.admitted += 1;
    }

    fn beginBatch(self: *Engine, pending: *Loss) u64 {
        self.admission.lockUncancelable(self.io);
        defer self.admission.unlock(self.io);
        pending.merge(self.lost);
        self.lost = .{};
        // Consume flush requests before attempting I/O. A request arriving
        // during the attempt must still wake the following backoff.
        if (!self.closing) self.backoff_wake.reset();
        return self.flush_target;
    }

    // FIFO admission order is independent of the on-disk sequence, which
    // also includes headers and loss reports. Each admission is written or
    // accounted for in the worker's pending loss report before publishing.
    fn acknowledge(self: *Engine, sequence: u64) void {
        if (sequence == self.processed.load(.monotonic)) return;
        self.processed.store(sequence, .release);
        _ = self.progress.fetchAdd(1, .release);
        self.io.futexWake(u32, &self.progress.raw, std.math.maxInt(u32));
    }

    /// True once every record admitted before the call is written or
    /// counted as dropped; false when the deadline came first, so the last
    /// of them may not be on disk yet.
    pub fn flush(self: *Engine, deadline: std.Io.Clock.Timestamp) bool {
        self.admission.lockUncancelable(self.io);
        const target = self.admitted;
        self.flush_target = target;
        self.backoff_wake.set(self.io);
        self.admission.unlock(self.io);
        if (self.processed.load(.acquire) >= target) return true;
        _ = self.queue.putUncancelable(self.io, &.{null}, 0) catch 0;
        while (true) {
            const epoch = self.progress.load(.acquire);
            if (self.processed.load(.acquire) >= target) return true;
            if (std.Io.Clock.Timestamp.now(self.io, deadline.clock).compare(.gte, deadline)) return false;
            self.io.futexWaitTimeout(u32, &self.progress.raw, epoch, .{ .deadline = deadline }) catch
                return self.processed.load(.acquire) >= target;
        }
    }

    /// On timeout the worker still owns its storage. Application keeps that
    /// storage alive until process exit; a test can wait again and join it.
    pub fn finish(self: *Engine, deadline: std.Io.Clock.Timestamp) bool {
        self.queue.close(self.io);
        self.admission.lockUncancelable(self.io);
        self.closing = true;
        self.backoff_wake.set(self.io);
        self.admission.unlock(self.io);
        while (!self.finished.isSet()) {
            if (std.Io.Clock.Timestamp.now(self.io, deadline.clock).compare(.gte, deadline)) return false;
            self.finished.waitTimeout(self.io, .{ .deadline = deadline }) catch {};
        }
        self.thread.join();
        return true;
    }

    fn run(self: *Engine) void {
        defer self.finished.set(self.io);
        var files: Files = .{ .engine = self };
        defer files.close();
        var loss: Loss = .{};
        var handled: u64 = 0;
        var backoff_ms: i64 = 100;
        var minimum: usize = 0; // write a header even on an idle start
        while (true) {
            var batch: [8]?Entry = undefined;
            var closed = false;
            var n = self.queue.getUncancelable(self.io, &batch, minimum) catch blk: {
                closed = true;
                break :blk 0;
            };
            const target = self.beginBatch(&loss);
            var writable = if (files.pump(&loss, null)) true else |_| false;
            while (true) {
                for (batch[0..n]) |item| {
                    const entry = item orelse continue;
                    handled += 1;
                    if (writable) files.write(&entry, 0) catch {
                        writable = false;
                    };
                    if (!writable) loss.add(entry.ts);
                }
                if (writable or handled >= target) break;
                // The retry failed. The remaining admissions through target
                // are already queued; count them without another I/O attempt.
                const remaining = @min(target - handled, batch.len);
                n = self.queue.getUncancelable(self.io, batch[0..remaining], 0) catch unreachable;
            }
            self.acknowledge(handled);
            if (closed) return;
            if (writable) {
                minimum = 1;
                backoff_ms = 100;
            } else {
                files.close();
                minimum = 0;
                self.backoff_wake.waitTimeout(self.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(backoff_ms) } }) catch {};
                backoff_ms = @min(10_000, backoff_ms * 2);
            }
        }
    }
};

const Files = struct {
    engine: *Engine,
    dir: ?std.Io.Dir = null,
    file: ?std.Io.File = null,
    size: u64 = 0,
    seq: u64 = 0,
    started: bool = false,
    opened_once: bool = false,
    next_archive: usize = 0,

    fn name(self: *const Files) []const u8 {
        return self.engine.filename[0..self.engine.name_len];
    }

    fn close(self: *Files) void {
        const io = self.engine.io;
        if (self.file) |file| file.close(io);
        if (self.dir) |dir| dir.close(io);
        self.file = null;
        self.dir = null;
    }

    fn open(self: *Files) !void {
        const e = self.engine;
        if (self.dir == null) {
            self.dir = try std.Io.Dir.cwd().createDirPathOpen(e.io, e.directory[0..e.dir_len], .{
                .open_options = .{ .iterate = true, .follow_symlinks = false },
                .permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700),
            });
            clean(e.io, self.dir.?, retain_bytes, self.name()) catch {};
        }
        if (self.file == null) {
            const dir = self.dir.?;
            // A PID identifies only a live process. Claim a fresh file on
            // first open; subsequent I/O retries reopen this writer's file.
            const fresh = (e.process == .execution or e.process == .launch) and !self.opened_once;
            const options: std.Io.Dir.CreateFileOptions = .{ .read = true, .truncate = false, .exclusive = fresh, .resolve_beneath = true };
            const file = dir.createFile(e.io, self.name(), options) catch |err| claim: {
                if (!fresh or err != error.PathAlreadyExists) return err;
                if ((try dir.statFile(e.io, self.name(), .{ .follow_symlinks = false })).kind != .file) return error.UnexpectedFileType;
                try self.archiveCurrent();
                break :claim try dir.createFile(e.io, self.name(), options);
            };
            self.file = file;
            self.opened_once = true;
            self.size = (try file.stat(e.io)).size;
            // A process may have died midway through its last write.
            var tail: [log.max_line]u8 = undefined;
            if (self.size != 0) {
                const n: usize = @intCast(@min(self.size, tail.len));
                const used = try file.readPositionalAll(e.io, tail[0..n], self.size - n);
                if (used != n) return error.ShortRead;
                const good = if (std.mem.lastIndexOfScalar(u8, tail[0..n], '\n')) |i| i + 1 else 0;
                if (good != n) {
                    self.size -= n - good;
                    try file.setLength(e.io, self.size);
                }
            }
        }
    }

    fn archiveCurrent(self: *Files) !void {
        const io = self.engine.io;
        const timestamp = std.Io.Timestamp.now(io, .real).toMilliseconds();
        var buffer: [96]u8 = undefined;
        while (true) {
            const archive = try std.fmt.bufPrint(&buffer, "{s}.{d}.{d}.{d}.log", .{ @tagName(self.engine.process), timestamp, pid(), self.next_archive });
            self.next_archive += 1;
            self.dir.?.renamePreserve(self.name(), self.dir.?, archive, io) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            return;
        }
    }

    fn rotate(self: *Files) !bool {
        const io = self.engine.io;
        // Keep the current handle until the rename succeeds, including when
        // an external reader temporarily denies rename sharing on Windows.
        self.archiveCurrent() catch return false;
        self.file.?.close(io);
        self.file = null;
        self.started = false;
        try self.open();
        clean(io, self.dir.?, retain_bytes, self.name()) catch {};
        return true;
    }

    fn pump(self: *Files, loss: *Loss, entry: ?*const Entry) !void {
        try self.open();
        if (!self.started or self.size == 0) try self.writeMeta(.@"log.header", self.engine.header, 0);
        if (loss.count != 0) {
            const count = loss.count;
            try self.writeMeta(.@"log.dropped", log.Fields.init(.{ .count = count, .first_unix_ms = loss.first, .last_unix_ms = loss.last }), count);
            loss.* = .{};
        }
        if (entry) |item| try self.write(item, 0);
    }

    fn writeMeta(self: *Files, comptime event: log.Event, fields: log.Fields, skipped: u64) anyerror!void {
        try self.write(&.{ .event = event, .ts = std.Io.Timestamp.now(self.engine.io, .real).toMilliseconds(), .level = if (event == .@"log.dropped") .warn else .info, .tid = std.Thread.getCurrentId(), .fields = fields }, skipped);
    }

    fn write(self: *Files, entry: *const Entry, skipped: u64) !void {
        var buffer: [log.max_line]u8 = undefined;
        const header = entry.event == .@"log.header";
        while (true) {
            const bytes = try line(&buffer, self.engine, self.seq + skipped + 1, entry);
            if (self.size != 0 and self.size + bytes.len > rotate_bytes and try self.rotate()) {
                if (!header) try self.writeMeta(.@"log.header", self.engine.header, 0);
                continue;
            }
            const n = try self.file.?.writePositional(self.engine.io, &.{bytes}, self.size);
            if (n != bytes.len) return error.ShortWrite;
            self.size += n;
            self.seq += skipped + 1;
            self.started = true;
            return;
        }
    }
};

pub fn currentFilename(process: log.Process, buffer: []u8) ![]const u8 {
    return switch (process) {
        .ui => std.fmt.bufPrint(buffer, "ui.log", .{}),
        .execution => std.fmt.bufPrint(buffer, "execution.{d}.log", .{pid()}),
        .launch => std.fmt.bufPrint(buffer, "launch.{d}.log", .{pid()}),
        .renderer => error.InvalidOptions,
    };
}

fn pid() u32 {
    return if (builtin.os.tag == .windows) std.os.windows.GetCurrentProcessId() else @intCast(std.c.getpid());
}

fn line(buffer: []u8, e: *Engine, seq: u64, entry: *const Entry) ![]const u8 {
    const ms: u64 = @intCast(@max(0, entry.ts));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = ms / 1000 };
    const year = epoch.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = epoch.getDaySeconds();
    const process = entry.event.producer(e.process);
    return std.fmt.bufPrint(buffer, "{{\"ts\":\"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z\",\"level\":\"{s}\",\"proc\":\"{s}\",\"pid\":{d},\"tid\":{d},\"session\":\"{x}\",\"seq\":{d},\"event\":\"{s}\",\"fields\":{s}}}\n", .{ year.year, month.month.numeric(), @as(u8, month.day_index) + 1, day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute(), ms % 1000, @tagName(entry.level), @tagName(process), pid(), if (process == .renderer) 0 else entry.tid, &e.session, seq, @tagName(entry.event), entry.fields.json() });
}

fn isArchive(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '.');
    const owner = parts.next().?;
    if (!std.mem.eql(u8, owner, "ui") and !std.mem.eql(u8, owner, "execution") and !std.mem.eql(u8, owner, "launch")) return false;
    for (0..3) |_| _ = std.fmt.parseUnsigned(u64, parts.next() orelse return false, 10) catch return false;
    return std.mem.eql(u8, parts.next() orelse return false, "log") and parts.next() == null;
}

// A PID-specific current file becomes eligible for retention once the
// process is gone. If its identity cannot be checked, leave it in place.
fn isRetiredProcessFile(name: []const u8) bool {
    const prefix: []const u8 = if (std.mem.startsWith(u8, name, "launch.")) "launch." else "execution.";
    const suffix = ".log";
    if (!std.mem.startsWith(u8, name, prefix) or !std.mem.endsWith(u8, name, suffix) or name.len <= prefix.len + suffix.len) return false;
    const digits = name[prefix.len .. name.len - suffix.len];
    for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    const id = std.fmt.parseInt(u32, digits, 10) catch return false;
    if (id == 0) return false;
    if (builtin.os.tag == .windows) {
        const Win = struct {
            extern "kernel32" fn OpenProcess(access: u32, inherit: i32, process_id: u32) callconv(.winapi) ?std.os.windows.HANDLE;
        };
        const query_limited_information = 0x1000;
        const handle = Win.OpenProcess(query_limited_information, 0, id) orelse return std.os.windows.GetLastError() == .INVALID_PARAMETER;
        std.os.windows.CloseHandle(handle);
    } else {
        const native_id = std.math.cast(std.posix.pid_t, id) orelse return false;
        std.posix.kill(native_id, @enumFromInt(0)) catch |err| return err == error.ProcessNotFound;
    }
    return false;
}

fn clean(io: std.Io, dir: std.Io.Dir, limit: u64, own_name: []const u8) !void {
    const cutoff = std.Io.Timestamp.now(io, .real).toMilliseconds() - retain_ms;
    while (true) {
        var iter = dir.iterate();
        var total: u64 = 0;
        var oldest: [128]u8 = undefined;
        var len: usize = 0;
        var oldest_time: i96 = std.math.maxInt(i96);
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            if (!std.mem.eql(u8, entry.name, own_name) and (isArchive(entry.name) or isRetiredProcessFile(entry.name))) {
                if (stat.mtime.toMilliseconds() < cutoff) {
                    try dir.deleteFile(io, entry.name);
                    continue;
                }
                if (stat.mtime.nanoseconds < oldest_time and entry.name.len <= oldest.len) {
                    oldest_time = stat.mtime.nanoseconds;
                    len = entry.name.len;
                    @memcpy(oldest[0..len], entry.name);
                }
            }
            total += stat.size;
        }
        if (total <= limit or len == 0) return;
        try dir.deleteFile(io, oldest[0..len]);
    }
}

fn testDeadline(io: std.Io, ms: i64) std.Io.Clock.Timestamp {
    return .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(ms) });
}

test "bounded queue loss, JSON lines and longest-field truncation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const engine = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(engine);
    try engine.init(io, path, .ui, @splat(1), log.Fields.init(.{ .version = log.Version.init("1.0") }));
    engine.sink().record(.info, .@"app.started", .{ .small = log.literal("keep"), .long = log.literal("字\n" ** 2000) });
    for (0..4 * capacity) |n| engine.sink().record(.info, .@"app.started", .{ .index = n });
    try engine.start();
    try std.testing.expect(engine.finish(testDeadline(io, 5000)));
    const bytes = try tmp.dir.readFileAlloc(io, "ui.log", std.testing.allocator, .limited(256 * 1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(bytes[bytes.len - 1] == '\n');
    var iter = std.mem.tokenizeScalar(u8, bytes, '\n');
    var count: usize = 0;
    var seq: i64 = 0;
    while (iter.next()) |record| {
        try std.testing.expect(record.len + 1 <= log.max_line);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, record, .{});
        defer parsed.deinit();
        const row = parsed.value.object;
        for ([_][]const u8{ "ts", "level", "proc", "pid", "tid", "session", "seq", "event", "fields" }) |key| try std.testing.expect(row.contains(key));
        const event = row.get("event").?.string;
        const values = row.get("fields").?.object;
        if (count == 0) try std.testing.expectEqualStrings("log.header", event);
        if (count == 1) {
            try std.testing.expectEqualStrings("log.dropped", event);
            try std.testing.expectEqual(3 * capacity + 1, values.get("count").?.integer);
            seq += values.get("count").?.integer;
            try std.testing.expect(values.get("first_unix_ms").?.integer <= values.get("last_unix_ms").?.integer);
        }
        if (count == 2) {
            try std.testing.expectEqualStrings("keep", values.get("small").?.string);
            try std.testing.expect(values.get("truncated").?.bool);
            try std.testing.expect(std.unicode.utf8ValidateSlice(values.get("long").?.string));
        }
        seq += 1;
        try std.testing.expectEqual(seq, row.get("seq").?.integer);
        count += 1;
    }
    try std.testing.expectEqual(capacity + 2, count);
}

test "live writer accounts for complete unique records from simultaneous producers" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const engine = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(engine);
    try engine.init(io, path, .ui, @splat(1), log.Fields.init(.{}));
    try engine.start();
    const per_thread = 1024;
    const Producer = struct {
        fn run(e: *Engine, id: usize, ready: *std.Io.Event, gate: *std.Io.Event) void {
            ready.set(e.io);
            gate.waitUncancelable(e.io);
            for (0..per_thread) |i| e.sink().record(.info, .@"app.started", .{ .id = id * per_thread + i });
        }
    };
    var gate: std.Io.Event = .unset;
    var threads: [4]std.Thread = undefined;
    var ready: [threads.len]std.Io.Event = @splat(.unset);
    for (&threads, 0..) |*t, id| t.* = try std.Thread.spawn(.{}, Producer.run, .{ engine, id, &ready[id], &gate });
    for (&ready) |*event| event.waitUncancelable(io);
    gate.set(io);
    for (threads) |t| t.join();
    try std.testing.expect(engine.finish(testDeadline(io, 5000)));
    const bytes = try tmp.dir.readFileAlloc(io, "ui.log", std.testing.allocator, .limited(rotate_bytes));
    defer std.testing.allocator.free(bytes);
    var seen = std.StaticBitSet(threads.len * per_thread).initEmpty();
    var drops: usize = 0;
    var seq: i64 = 0;
    var rows = std.mem.splitScalar(u8, bytes, '\n');
    while (rows.next()) |row| {
        if (rows.peek() == null) {
            try std.testing.expectEqual(0, row.len);
            break;
        }
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, row, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const event = obj.get("event").?.string;
        const fields = obj.get("fields").?.object;
        if (seq == 0) {
            try std.testing.expectEqualStrings("log.header", event);
        } else if (std.mem.eql(u8, event, "log.dropped")) {
            const n = fields.get("count").?.integer;
            try std.testing.expect(n > 0);
            drops += @intCast(n);
            seq += n;
        } else {
            try std.testing.expectEqualStrings("app.started", event);
            const id: usize = @intCast(fields.get("id").?.integer);
            try std.testing.expect(id < seen.capacity() and !seen.isSet(id));
            seen.set(id);
        }
        seq += 1;
        try std.testing.expectEqual(seq, obj.get("seq").?.integer);
    }
    try std.testing.expect(seen.count() > 0);
    try std.testing.expectEqual(threads.len * per_thread, seen.count() + drops);
}

test "flush promptly confirms each single admission on an idle writer" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const engine = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(engine);
    try engine.init(io, path, .ui, @splat(1), log.Fields.init(.{}));
    try engine.start();
    defer std.debug.assert(engine.finish(testDeadline(io, 5000)));
    for (1..65) |i| {
        engine.sink().record(.info, .@"app.started", .{ .index = i });
        try std.testing.expect(engine.flush(testDeadline(io, 5000)));
        try std.testing.expectEqual(i, engine.processed.load(.acquire));
        const bytes = try tmp.dir.readFileAlloc(io, "ui.log", std.testing.allocator, .limited(32 * 1024));
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqual(i, std.mem.count(u8, bytes, "\"event\":\"app.started\""));
    }
}

fn expectFlushed(engine: *Engine) !void {
    // These tests are the sole producer. A completed flush covers every
    // admission, including records accounted for as lost.
    const target = engine.admitted;
    try std.testing.expect(engine.flush(testDeadline(engine.io, 5000)));
    try std.testing.expectEqual(target, engine.processed.load(.acquire));
}

test "flush times out on a held write and returns on acknowledgement without another wait" {
    const Disk = struct {
        var hold = Atomic(bool).init(false);
        var held: std.Io.Event = .unset;
        var release: std.Io.Event = .unset;
        var acknowledged: std.Io.Event = .unset;
        var progress: *const u32 = undefined;
        var waits: usize = 0;
        threadlocal var time: ?std.Io.Timestamp = null;

        fn now(ctx: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock == .awake) if (time) |t| return t;
            return std.testing.io.vtable.now(ctx, clock);
        }

        fn wait(ctx: ?*anyopaque, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            if (ptr != progress) return std.testing.io.vtable.futexWait(ctx, ptr, expected, timeout);
            waits += 1;
            if (waits == 2) {
                // This time the write completes while flush waits. Leave
                // the clock still so only the writer's wake can finish it.
                release.set(std.testing.io);
                acknowledged.waitUncancelable(std.testing.io);
            } else {
                time = timeout.deadline.raw;
            }
        }

        fn wake(ctx: ?*anyopaque, ptr: *const u32, count: u32) void {
            if (ptr == progress) acknowledged.set(std.testing.io);
            std.testing.io.vtable.futexWake(ctx, ptr, count);
        }

        fn write(ctx: ?*anyopaque, file: std.Io.File, prefix: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
            if (hold.load(.acquire)) {
                held.set(std.testing.io);
                release.waitUncancelable(std.testing.io);
            }
            return std.testing.io.vtable.fileWritePositional(ctx, file, prefix, data, splat, offset);
        }
    };
    var table = std.testing.io.vtable.*;
    table.fileWritePositional = Disk.write;
    table.now = Disk.now;
    table.futexWait = Disk.wait;
    table.futexWake = Disk.wake;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &table };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const engine = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(engine);
    try engine.init(io, path, .ui, @splat(1), log.Fields.init(.{}));
    Disk.progress = &engine.progress.raw;
    try engine.start();
    defer std.debug.assert(engine.finish(testDeadline(io, 5000)));
    defer Disk.release.set(io);
    try expectFlushed(engine);
    Disk.hold.store(true, .release);
    engine.sink().record(.info, .@"app.exited", .{});
    try Disk.held.waitTimeout(io, .{ .deadline = testDeadline(io, 5000) });

    Disk.time = .zero;
    defer Disk.time = null;
    const deadline = testDeadline(io, 100);
    try std.testing.expect(!engine.flush(deadline));
    try std.testing.expectEqual(deadline.raw, Disk.time.?);
    try std.testing.expectEqual(@as(u64, 0), engine.processed.load(.acquire));
    try expectFlushed(engine);
    try std.testing.expectEqual(@as(usize, 2), Disk.waits);
    try std.testing.expectEqual(deadline.raw, Disk.time.?);
}

test "flush with an unavailable directory accounts for every queued record" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    (try tmp.dir.createFile(io, "logs", .{})).close(io);
    const path = try tmp.dir.realPathFileAlloc(io, "logs", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const engine = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(engine);
    try engine.init(io, path, .ui, @splat(1), log.Fields.init(.{}));
    for (0..capacity) |i| engine.sink().record(.info, .@"app.started", .{ .index = i });
    try engine.start();
    defer std.debug.assert(engine.finish(testDeadline(io, 5000)));
    try expectFlushed(engine);

    try tmp.dir.deleteFile(io, "logs");
    engine.sink().record(.info, .@"app.exited", .{});
    try expectFlushed(engine);
    var buf: [3 * log.max_line]u8 = undefined;
    const bytes = try tmp.dir.readFile(io, "logs/ui.log", &buf);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    for ([_][]const u8{ "log.header", "log.dropped", "app.exited" }) |event| {
        const row = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, lines.next() orelse return error.RecordMissing, .{});
        defer row.deinit();
        try std.testing.expectEqualStrings(event, row.value.object.get("event").?.string);
        if (std.mem.eql(u8, event, "log.dropped"))
            try std.testing.expectEqual(capacity, row.value.object.get("fields").?.object.get("count").?.integer);
    }
    try std.testing.expect(lines.next() == null);
}

test "flush with a writer in disk-full backoff retries immediately" {
    const Disk = struct {
        var full = Atomic(bool).init(true);
        var backing_off: std.Io.Event = .unset;

        fn write(ctx: ?*anyopaque, file: std.Io.File, prefix: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
            if (full.load(.acquire)) return error.NoSpaceLeft;
            return std.testing.io.vtable.fileWritePositional(ctx, file, prefix, data, splat, offset);
        }

        fn wait(ctx: ?*anyopaque, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            // Start at the long end of the retry schedule. Only a wake can
            // complete the flush in time, even if it races entry to this wait.
            if (timeout == .duration and full.load(.acquire)) {
                backing_off.set(std.testing.io);
                return std.testing.io.vtable.futexWait(ctx, ptr, expected, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(10_000) } });
            }
            return std.testing.io.vtable.futexWait(ctx, ptr, expected, timeout);
        }
    };
    var table = std.testing.io.vtable.*;
    table.fileWritePositional = Disk.write;
    table.futexWait = Disk.wait;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &table };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const engine = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(engine);
    try engine.init(io, path, .ui, @splat(1), log.Fields.init(.{}));
    try engine.start();
    defer std.debug.assert(engine.finish(testDeadline(io, 5000)));
    try Disk.backing_off.waitTimeout(io, .{ .deadline = testDeadline(io, 5000) });
    engine.sink().record(.info, .@"app.exited", .{});
    Disk.full.store(false, .release);
    try expectFlushed(engine);
    var buf: [2 * log.max_line]u8 = undefined;
    const bytes = try tmp.dir.readFile(io, "ui.log", &buf);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"event\":\"app.exited\"") != null);
}

test "rotation only across the boundary starts an archive successor with a header" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const engine = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(engine);
    try engine.init(io, path, .execution, @splat(1), log.Fields.init(.{}));
    var files: Files = .{ .engine = engine };
    defer files.close();
    var loss: Loss = .{};
    try files.pump(&loss, null);
    const entry: Entry = .{ .ts = 10, .tid = 1, .event = .@"app.started", .level = .info, .fields = log.Fields.init(.{}) };
    var buffer: [log.max_line]u8 = undefined;
    const n = (try line(&buffer, engine, 2, &entry)).len;
    files.size = rotate_bytes - n;
    try files.file.?.setLength(io, files.size);
    try files.write(&entry, 0);
    try std.testing.expectEqual(rotate_bytes, files.size);
    try std.testing.expectEqual(0, files.next_archive);
    try files.write(&entry, 0);
    try std.testing.expectEqual(1, files.next_archive);
    const bytes = try tmp.dir.readFileAlloc(io, files.name(), std.testing.allocator, .limited(log.max_line * 2));
    defer std.testing.allocator.free(bytes);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    try std.testing.expect(std.mem.indexOf(u8, lines.next().?, "\"event\":\"log.header\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.next().?, "\"seq\":4") != null);
}

test "reused execution PID preserves the former instance in the same session" {
    try expectReusedExecutionPid(@splat(1));
}

test "reused execution PID preserves the former instance across sessions" {
    try expectReusedExecutionPid(@splat(2));
}

fn expectReusedExecutionPid(second_session: log.Session) !void {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(path);
    const engine = try allocator.create(Engine);
    defer allocator.destroy(engine);
    var name_buffer: [32]u8 = undefined;
    const name = try currentFilename(.execution, &name_buffer);

    // Two independently initialized writers in one OS process get exactly
    // the same PID. Distinct header fields identify them even within a session.
    var snapshots: [2][2 * log.max_line + 1]u8 = undefined;
    var old_bytes: []const u8 = undefined;
    for ([_]log.Session{ @splat(1), second_session }, 1..) |session, instance| {
        try engine.init(io, path, .execution, session, log.Fields.init(.{ .instance = instance }));
        try engine.start();
        engine.sink().record(.info, .@"app.started", .{});
        try std.testing.expect(engine.finish(testDeadline(io, 5000)));
        const bytes = try tmp.dir.readFile(io, name, &snapshots[instance - 1]);
        if (instance == 1) old_bytes = bytes;

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        for ([_][]const u8{ "log.header", "app.started" }, 1..) |event, seq| {
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, lines.next() orelse return error.MissingRecord, .{});
            defer parsed.deinit();
            const row = parsed.value.object;
            try std.testing.expectEqualStrings(event, row.get("event").?.string);
            try std.testing.expectEqual(@as(i64, @intCast(seq)), row.get("seq").?.integer);
            try std.testing.expectEqual(pid(), row.get("pid").?.integer);
            if (seq == 1) try std.testing.expectEqual(@as(i64, @intCast(instance)), row.get("fields").?.object.get("instance").?.integer);
            try std.testing.expectEqualStrings(&std.fmt.bytesToHex(session, .lower), row.get("session").?.string);
        }
        try std.testing.expectEqualStrings("", lines.next() orelse return error.MissingNewline);
        try std.testing.expect(lines.next() == null);
    }

    var archives: usize = 0;
    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, name)) continue;
        try std.testing.expect(isArchive(entry.name));
        const bytes = try tmp.dir.readFileAlloc(io, entry.name, allocator, .limited(4 * log.max_line));
        defer allocator.free(bytes);
        try std.testing.expectEqualSlices(u8, old_bytes, bytes);
        archives += 1;
    }
    try std.testing.expectEqual(1, archives);
}

test "execution file claim preserves an interrupted tail through rename failure and retry" {
    const DenyOnce = struct {
        var denied: bool = false;
        fn rename(ctx: ?*anyopaque, src: std.Io.Dir, old: []const u8, dst: std.Io.Dir, new: []const u8) std.Io.Dir.RenamePreserveError!void {
            if (!denied) {
                denied = true;
                return error.AccessDenied;
            }
            return std.testing.io.vtable.dirRenamePreserve(ctx, src, old, dst, new);
        }
    };
    var table = std.testing.io.vtable.*;
    table.dirRenamePreserve = DenyOnce.rename;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &table };
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const engine = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(engine);
    try engine.init(io, path, .execution, @splat(1), log.Fields.init(.{}));
    var files: Files = .{ .engine = engine };
    defer files.close();
    const old_bytes = "{\"seq\":1}\n{\"seq\":";
    try tmp.dir.writeFile(io, .{ .sub_path = files.name(), .data = old_bytes });
    var loss: Loss = .{};
    try std.testing.expectError(error.AccessDenied, files.pump(&loss, null));
    var buf: [log.max_line]u8 = undefined;
    try std.testing.expectEqualStrings(old_bytes, try tmp.dir.readFile(io, files.name(), &buf));

    files.close();
    try files.pump(&loss, null);
    const header = try std.testing.allocator.dupe(u8, try tmp.dir.readFile(io, files.name(), &buf));
    defer std.testing.allocator.free(header);
    // Reopening after a subsequent I/O failure is still the same instance.
    files.close();
    try files.pump(&loss, null);
    try std.testing.expectEqualStrings(header, try tmp.dir.readFile(io, files.name(), &buf));
    var archives: usize = 0;
    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| {
        if (!isArchive(entry.name)) continue;
        try std.testing.expectEqualStrings(old_bytes, try tmp.dir.readFile(io, entry.name, &buf));
        archives += 1;
    }
    try std.testing.expectEqual(1, archives);
}

test "denied archive rename keeps appending and retries on the next record" {
    const Deny = struct {
        var denied: bool = true;
        fn rename(ctx: ?*anyopaque, src: std.Io.Dir, old: []const u8, dst: std.Io.Dir, new: []const u8) std.Io.Dir.RenamePreserveError!void {
            if (denied) return error.AccessDenied;
            return std.testing.io.vtable.dirRenamePreserve(ctx, src, old, dst, new);
        }
    };
    var table = std.testing.io.vtable.*;
    table.dirRenamePreserve = Deny.rename;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &table };
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const engine = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(engine);
    try engine.init(io, path, .ui, @splat(1), log.Fields.init(.{}));
    var files: Files = .{ .engine = engine };
    defer files.close();
    var loss: Loss = .{};
    try files.pump(&loss, null);
    files.size = rotate_bytes;
    try files.file.?.setLength(io, files.size);
    var entry: Entry = .{ .ts = 123, .tid = 1, .level = .info, .event = .@"app.started", .fields = log.Fields.init(.{}) };
    for (1..3) |i| {
        entry.fields = log.Fields.init(.{ .index = i });
        try files.pump(&loss, &entry);
    }
    var buf: [2048]u8 = undefined;
    const reader = try tmp.dir.openFile(io, "ui.log", .{});
    defer reader.close(io);
    const n = try reader.readPositionalAll(io, &buf, rotate_bytes);
    const tail = try std.testing.allocator.dupe(u8, buf[0..n]);
    defer std.testing.allocator.free(tail);
    try std.testing.expect(std.mem.indexOf(u8, tail, "\"index\":1") != null and std.mem.indexOf(u8, tail, "\"index\":2") != null);
    Deny.denied = false;
    entry.fields = log.Fields.init(.{ .index = 3 });
    try files.pump(&loss, &entry);
    const current = try tmp.dir.readFile(io, "ui.log", &buf);
    var lines = std.mem.tokenizeScalar(u8, current, '\n');
    try std.testing.expect(std.mem.indexOf(u8, lines.next().?, "\"event\":\"log.header\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.next().?, "\"index\":3") != null);
    var it = tmp.dir.iterate();
    while (try it.next(io)) |file| {
        if (!isArchive(file.name)) continue;
        const archive = try tmp.dir.openFile(io, file.name, .{});
        defer archive.close(io);
        const used = try archive.readPositionalAll(io, &buf, rotate_bytes);
        try std.testing.expectEqualStrings(tail, buf[0..used]);
        return;
    }
    return error.RotationDidNotRecover;
}

test "both writers publish the system language in the first bytes and preserve them across rotation" {
    const io = std.testing.io;
    const id: log.Session = @splat(1);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const Check = struct {
        var original: std.Io = undefined;
        var first_bytes: [log.max_line]u8 = undefined;
        var length: usize = 0;
        var writes_at_zero: usize = 0;

        fn write(context: ?*anyopaque, file: std.Io.File, prefix: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
            const n = try original.vtable.fileWritePositional(context, file, prefix, data, splat, offset);
            if (offset == 0) {
                // Capture the actual first write before the engine can issue another.
                std.debug.assert(prefix.len == 0 and data.len == 1 and splat == 1);
                @memcpy(first_bytes[0..n], data[0][0..n]);
                length = n;
                writes_at_zero += 1;
            }
            return n;
        }
        fn firstLine(dir: std.Io.Dir, name: []const u8, buffer: []u8) ![]const u8 {
            const data = try dir.readFile(std.testing.io, name, buffer);
            const end = std.mem.indexOfScalar(u8, data, '\n') orelse return error.IncompleteHeader;
            return data[0 .. end + 1];
        }
    };
    Check.original = io;
    var table = io.vtable.*;
    table.fileWritePositional = Check.write;
    const observed_io: std.Io = .{ .userdata = io.userdata, .vtable = &table };
    const ui = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(ui);
    const child = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(child);
    var writers: [2]Files = .{ .{ .engine = ui }, .{ .engine = child } };
    defer for (&writers) |*files| files.close();
    var loss: Loss = .{};
    for (&writers, [_]log.Process{ .ui, .execution }) |*files, process| {
        try files.engine.init(observed_io, path, process, id, log.Fields.init(.{ .ui_language = log.LanguageTag.init("fr-CA") }));
    }
    const entry: Entry = .{ .event = .@"app.started", .level = .info, .tid = 1, .ts = 10, .fields = log.Fields.init(.{}) };
    for (&writers) |*files| {
        try files.pump(&loss, null);
        var initial_buf: [log.max_line]u8 = undefined;
        const initial = try Check.firstLine(tmp.dir, files.name(), &initial_buf);
        try std.testing.expectEqualSlices(u8, Check.first_bytes[0..Check.length], initial);
        try std.testing.expect(std.mem.indexOf(u8, initial, "\"ui_language\":\"fr-CA\"") != null);
        var buf: [log.max_line]u8 = undefined;
        try files.pump(&loss, &entry);
        try std.testing.expectEqualSlices(u8, initial, try Check.firstLine(tmp.dir, files.name(), &buf));

        files.size = rotate_bytes;
        try files.file.?.setLength(io, files.size);
        try files.pump(&loss, &entry);
        var rotated_buf: [log.max_line]u8 = undefined;
        const rotated = try Check.firstLine(tmp.dir, files.name(), &rotated_buf);
        try std.testing.expectEqualSlices(u8, Check.first_bytes[0..Check.length], rotated);
        try std.testing.expect(std.mem.indexOf(u8, rotated, "\"ui_language\":\"fr-CA\"") != null);
        try files.pump(&loss, &entry);
        try std.testing.expectEqualSlices(u8, rotated, try Check.firstLine(tmp.dir, files.name(), &buf));
        var it = tmp.dir.iterate();
        var count: usize = 0;
        while (try it.next(io)) |file| {
            if (!isArchive(file.name) or !std.mem.startsWith(u8, file.name, @tagName(files.engine.process))) continue;
            try std.testing.expectEqualSlices(u8, initial, try Check.firstLine(tmp.dir, file.name, &buf));
            count += 1;
        }
        try std.testing.expectEqual(1, count);
    }
    try std.testing.expectEqual(4, Check.writes_at_zero);
}

test "cleanup uses modification age and total bytes across processes and keeps current files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now = std.Io.Timestamp.now(io, .real).toMilliseconds();
    var buf: [32]u8 = undefined;
    const live = try currentFilename(.execution, &buf);
    const own = "execution.2147483646.log";
    const names = [_][]const u8{ "execution.1.1.0.log", "execution.2147483647.log", "ui.2.1.1.log", "ui.3.1.2.log", live, own, "ui.log" };
    for (names, [_]i64{ retain_ms + 1000, retain_ms + 2000, 2000, 1000, retain_ms + 5000, retain_ms + 5000, 0 }) |name, age| {
        const f = try tmp.dir.createFile(io, name, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "12345");
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, now - age) * std.time.ns_per_ms } } });
    }
    try clean(io, tmp.dir, 20, own);
    for (names[0..3]) |name| try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, name, .{}));
    for (names[3..]) |name| _ = try tmp.dir.statFile(io, name, .{});
}

test "blocked filesystem, disk full, recovery and bounded finish" {
    const Fault = struct {
        var original: std.Io = undefined;
        var entered: std.Io.Event = .unset;
        var release: std.Io.Event = .unset;
        var fail = Atomic(bool).init(true);
        fn write(context: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
            if (fail.swap(false, .acq_rel)) {
                entered.set(original);
                release.waitUncancelable(original);
                return error.NoSpaceLeft;
            }
            return original.vtable.fileWritePositional(context, file, header, data, splat, offset);
        }
    };
    Fault.original = std.testing.io;
    var table = std.testing.io.vtable.*;
    table.fileWritePositional = Fault.write;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &table };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const engine = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(engine);
    try engine.init(io, path, .ui, @splat(1), log.Fields.init(.{}));
    engine.sink().record(.info, .@"app.started", .{});
    try engine.start();
    Fault.entered.waitTimeout(io, .{ .deadline = testDeadline(io, 5000) }) catch |err| {
        Fault.release.set(io);
        try std.testing.expect(engine.finish(testDeadline(io, 5000)));
        return err;
    };
    engine.sink().record(.info, .@"app.started", .{});
    const started = std.Io.Timestamp.now(io, .awake);
    const finished = engine.finish(testDeadline(io, 10));
    const elapsed = started.durationTo(.now(io, .awake)).toMilliseconds();
    Fault.release.set(io);
    try std.testing.expect(engine.finish(testDeadline(io, 5000)));
    try std.testing.expect(!finished and elapsed < 300);

    // A regular file in place of the configured directory forces open failure
    // even for a privileged test user.
    const invalid = try std.fs.path.join(std.testing.allocator, &.{ path, "ui.log" });
    defer std.testing.allocator.free(invalid);
    try engine.init(io, invalid, .ui, @splat(1), log.Fields.init(.{}));
    try engine.start();
    engine.sink().record(.info, .@"app.started", .{});
    try std.testing.expect(engine.finish(testDeadline(io, 1000)));
}

test "language fields preserve well-formed bounded tags and redact invalid input" {
    const longest = "x-12345678-abcdefgh-12345678-abcdef";
    try std.testing.expectEqual(log.LanguageTag.max_bytes, longest.len);
    for ([_][]const u8{ "en-US", "zh-Hant-TW", "es-419", "de-CH-1901", "i-klingon", "en-u-ca-gregory", longest }) |value|
        try std.testing.expectEqualStrings(value, log.LanguageTag.init(value).bytes());
    for ([_][]const u8{ "", longest ++ "g", "en_US", "-en", "en--US", "123", "en-", "en-a", "en-x", "en-中文", "en-u-ca-u-xx", "sl-rozaj-ROZAJ", "en-abcdefghi" }) |value|
        try std.testing.expectEqualStrings("{\"language\":\"invalid\"}", log.Fields.init(.{ .language = log.LanguageTag.init(value) }).json());
}

test "dedicated fields encode public facts without the original path or endpoint" {
    const public = log.Fields.init(.{
        .version = log.Version.init("0.17.0-fork.3"),
        .model = log.Model.init("gpt-4.1", .responses),
        .request = log.RequestId.init("req_1529"),
        .path = log.PathFeatures.init("/tmp/私 密", .external, false),
        .http = log.HttpSummary.init(.office_component, .head, 503, .read_failed, true, false),
    });
    const result = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, public.json(), .{});
    defer result.deinit();
    const fields = result.value.object;
    try std.testing.expectEqualStrings("gpt-4.1", fields.get("model").?.object.get("id").?.string);
    try std.testing.expectEqualStrings("req_1529", fields.get("request").?.string);
    try std.testing.expect(fields.get("path").?.object.get("non_ascii").?.bool);
    try std.testing.expectEqual(503, fields.get("http").?.object.get("status").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, public.json(), "/tmp/") == null);
    for ([_][]const u8{ "https://example.test", "me@example.test", "/users/private", "fixture.test", "127.0.0.1", "sk-private" }) |bad| {
        try std.testing.expect(log.RequestId.init(bad) == null);
        try std.testing.expect(log.Model.init(bad, .responses) == null);
    }
}

test "disk-full backoff retries without another producer and explains loss before recovery" {
    const Disk = struct {
        var original: std.Io = undefined;
        var recovered: std.Io.Event = .unset;
        var full = Atomic(bool).init(true);
        fn write(context: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
            if (full.swap(false, .acq_rel)) return error.NoSpaceLeft;
            const n = try original.vtable.fileWritePositional(context, file, header, data, splat, offset);
            if (offset != 0) recovered.set(original);
            return n;
        }
    };
    Disk.original = std.testing.io;
    var table = std.testing.io.vtable.*;
    table.fileWritePositional = Disk.write;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &table };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const engine = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(engine);
    try engine.init(io, path, .ui, @splat(1), log.Fields.init(.{}));
    engine.sink().record(.info, .@"app.started", .{});
    try engine.start();
    const until = testDeadline(io, 5000);
    while (!Disk.recovered.isSet() and !std.Io.Clock.Timestamp.now(io, .awake).compare(.gte, until))
        Disk.recovered.waitTimeout(io, .{ .deadline = until }) catch {};
    engine.sink().record(.info, .@"app.exited", .{ .reason = .user_quit });
    try std.testing.expect(engine.finish(testDeadline(io, 5000)));
    try std.testing.expect(Disk.recovered.isSet());
    const bytes = try tmp.dir.readFileAlloc(io, "ui.log", std.testing.allocator, .limited(4 * log.max_line));
    defer std.testing.allocator.free(bytes);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    for ([_][]const u8{ "log.header", "log.dropped", "app.exited" }, [_]i64{ 1, 3, 4 }) |event, seq| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, lines.next() orelse return error.RecordMissing, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(event, parsed.value.object.get("event").?.string);
        try std.testing.expectEqual(seq, parsed.value.object.get("seq").?.integer);
    }
}
