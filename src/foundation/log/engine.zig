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
    event: []const u8, // static registry or comptime legacy scope
    fields: log.Fields,
};

const Slot = struct {
    ready: Atomic(bool) = .init(false),
    entry: Entry = undefined,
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

const Bucket = struct {
    users: Atomic(usize) = .init(0),
    count: Atomic(u64) = .init(0),
    first: Atomic(i64) = .init(std.math.maxInt(i64)),
    last: Atomic(i64) = .init(std.math.minInt(i64)),
};

pub const Engine = struct {
    io: std.Io,
    directory: [4096]u8 = undefined,
    dir_len: usize,
    process: log.Process,
    session: log.Session,
    header: log.Fields,
    slots: [capacity]Slot = @splat(.{}),
    head: Atomic(usize) = .init(0),
    tail: Atomic(usize) = .init(0),
    losses: [2]Bucket = @splat(.{}),
    bucket: Atomic(u8) = .init(0),
    wake: std.Io.Event = .unset,
    stop: Atomic(bool) = .init(false),
    finished: std.Io.Event = .unset,
    thread: std.Thread = undefined,

    language: Atomic(log.StartupLanguage) = .init(.unset),
    language_field: ?usize = null,

    pub fn trackStartupLanguage(self: *Engine) void {
        const key = "\"ui_language\":";
        const pos = (std.mem.indexOf(u8, self.header.json(), key) orelse unreachable) + key.len;
        std.debug.assert(std.mem.startsWith(u8, self.header.json()[pos..], "\"unset\""));
        // Keep the header valid and immediately readable even if startup dies
        // before the Renderer selects a language (BCP 47 undetermined).
        @memcpy(self.header.bytes[pos..][0..7], "\"und\"  ");
        self.language_field = pos;
    }

    pub fn init(self: *Engine, io: std.Io, directory: []const u8, process: log.Process, session: log.Session, header: log.Fields) !void {
        if (directory.len > self.directory.len or process == .renderer) return error.InvalidOptions;
        self.* = .{ .io = io, .dir_len = directory.len, .process = process, .session = session, .header = header };
        @memcpy(self.directory[0..directory.len], directory);
    }

    pub fn start(self: *Engine) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    pub fn sink(self: *Engine) log.Sink {
        return .{ .context = self, .submit = submit };
    }

    fn submit(context: *anyopaque, level: log.Level, event: []const u8, fields: *const log.Fields) void {
        const self: *Engine = @ptrCast(@alignCast(context));
        if (self.stop.load(.acquire) or level == .debug) return;
        const ts = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        var next = self.tail.load(.monotonic);
        while (true) {
            const head = self.head.load(.acquire);
            if (next -% head >= capacity) {
                self.noteLoss(ts);
                self.wake.set(self.io);
                return;
            }
            next = self.tail.cmpxchgWeak(next, next +% 1, .monotonic, .monotonic) orelse break;
        }
        const slot = &self.slots[next % capacity];
        slot.entry = .{ .ts = ts, .tid = std.Thread.getCurrentId(), .level = level, .event = event, .fields = fields.* };
        slot.ready.store(true, .release);
        self.wake.set(self.io);
    }

    // Double buffering lets the writer drain an exact count and time range
    // without making any producer wait for it, including during filesystem I/O.
    fn noteLoss(self: *Engine, ts: i64) void {
        while (true) {
            const index = self.bucket.load(.seq_cst);
            const batch = &self.losses[index];
            _ = batch.users.fetchAdd(1, .seq_cst);
            defer _ = batch.users.fetchSub(1, .seq_cst);
            if (index != self.bucket.load(.seq_cst)) continue;
            _ = batch.first.fetchMin(ts, .monotonic);
            _ = batch.last.fetchMax(ts, .monotonic);
            _ = batch.count.fetchAdd(1, .monotonic);
            break;
        }
    }

    fn drainLoss(self: *Engine, pending: *Loss) void {
        if (self.losses[self.bucket.load(.seq_cst)].count.load(.monotonic) == 0) return;
        const batch = &self.losses[self.bucket.fetchXor(1, .seq_cst)];
        while (batch.users.load(.seq_cst) != 0) std.atomic.spinLoopHint();
        pending.merge(.{ .count = batch.count.swap(0, .monotonic), .first = batch.first.swap(std.math.maxInt(i64), .monotonic), .last = batch.last.swap(std.math.minInt(i64), .monotonic) });
    }

    /// Wait only for admissions preceding this call. The worker stays live
    /// for later owner teardown if the SDK returns to the composition root.
    pub fn flush(self: *Engine, deadline: std.Io.Clock.Timestamp) void {
        const target = self.tail.load(.acquire);
        while (self.head.load(.acquire) < target) {
            const now = std.Io.Clock.Timestamp.now(self.io, deadline.clock);
            if (now.compare(.gte, deadline)) return;
            const remaining = now.durationTo(deadline).raw.nanoseconds;
            self.io.sleep(.{ .nanoseconds = @min(remaining, std.time.ns_per_ms) }, deadline.clock) catch return;
        }
    }

    /// On timeout the worker still owns its storage. Application keeps that
    /// storage alive until process exit; a test can wait again and join it.
    pub fn finish(self: *Engine, deadline: std.Io.Clock.Timestamp) bool {
        self.stop.store(true, .release);
        self.wake.set(self.io);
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
        var retry_at: i64 = 0;
        var backoff: i64 = 100;
        while (true) {
            self.wake.reset();
            self.drainLoss(&loss);
            const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
            const head = self.head.load(.monotonic);
            const slot = &self.slots[head % capacity];
            const ready = slot.ready.load(.acquire);
            if (now >= retry_at) {
                if (files.pump(&loss, if (ready) &slot.entry else null)) |_| {
                    backoff = 100;
                    retry_at = 0;
                } else |_| {
                    files.close();
                    retry_at = now + backoff;
                    backoff = @min(backoff * 2, 10_000);
                }
            }
            if (ready) {
                if (retry_at != 0) loss.add(slot.entry.ts);
                slot.ready.store(false, .monotonic);
                self.head.store(head +% 1, .release);
                continue;
            }
            if (self.stop.load(.acquire) and head == self.tail.load(.acquire)) return;
            // A child can start before first paint. Wake its writer to pick
            // up its session's language even when no further events arrive.
            const check_language = self.language_field != null and
                (self.process == .execution or self.language.load(.acquire) != .unset);
            if (retry_at == 0 and !check_language) {
                self.wake.waitUncancelable(self.io);
            } else {
                const delay = if (retry_at != 0) @max(0, retry_at - now) else 250;
                self.wake.waitTimeout(self.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(delay) } }) catch {};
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
    next_archive: usize = 0,
    language_offset: ?u64 = null,
    // Even a short startup can straddle the end of yesterday's current file.
    // Retention bounds the number of full archives still on disk.
    pending_archives: [retain_bytes / rotate_bytes + 2]PendingArchive = undefined,
    archive_count: usize = 0,
    next_language_check: i64 = 0,

    const PendingArchive = struct { name: [96]u8, len: usize, offset: u64 };

    fn name(self: Files) []const u8 {
        return if (self.engine.process == .ui) "ui.log" else "execution.log";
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
            clean(e.io, self.dir.?, retain_bytes) catch {};
        }
        if (self.file == null) {
            const file = try self.dir.?.createFile(e.io, self.name(), .{ .read = true, .truncate = false, .resolve_beneath = true });
            self.file = file;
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

    fn rotate(self: *Files) !void {
        const io = self.engine.io;
        var buffer: [96]u8 = undefined;
        const archive = try std.fmt.bufPrint(&buffer, "{s}.{d}.{d}.{d}.log", .{ @tagName(self.engine.process), std.Io.Timestamp.now(io, .real).toMilliseconds(), pid(), self.next_archive });
        self.next_archive += 1;
        self.file.?.close(io);
        self.file = null;
        try self.dir.?.renamePreserve(self.name(), self.dir.?, archive, io);
        if (self.language_offset) |offset| {
            if (self.archive_count == self.pending_archives.len) {
                const saved = &self.pending_archives;
                std.mem.copyForwards(PendingArchive, saved[0 .. saved.len - 1], saved[1..]);
                self.archive_count -= 1;
            }
            self.pending_archives[self.archive_count] = .{ .name = buffer, .len = archive.len, .offset = offset };
            self.archive_count += 1;
        }
        self.language_offset = null;
        try self.open();
        clean(io, self.dir.?, retain_bytes) catch {};
        self.started = false;
    }

    // A fixed-size record carries the first rendered locale to child
    // generations. The session id rejects stale data from a prior launch.
    // Each process's writer owns all updates to its own header.
    fn resolveLanguage(self: *Files) !void {
        const e = self.engine;
        const field = e.language_field orelse return;
        var language = e.language.load(.acquire);
        var packet: [@sizeOf(log.Session) + 1]u8 = undefined;
        if (e.process == .ui) {
            if (language == .unset) return;
            packet[0..e.session.len].* = e.session;
            packet[e.session.len] = @intFromEnum(language);
            var file = try self.dir.?.createFileAtomic(e.io, "startup.locale", .{ .replace = true });
            defer file.deinit(e.io);
            try file.file.writeStreamingAll(e.io, &packet);
            try file.replace(e.io);
        } else {
            const now = std.Io.Timestamp.now(e.io, .awake).toMilliseconds();
            if (now < self.next_language_check and !e.stop.load(.acquire)) return;
            self.next_language_check = now + 250;
            const data = self.dir.?.readFile(e.io, "startup.locale", &packet) catch return;
            if (data.len != packet.len or !std.mem.eql(u8, packet[0..e.session.len], &e.session)) return;
            language = std.enums.fromInt(log.StartupLanguage, packet[e.session.len]) orelse return;
            if (language == .unset) return;
        }
        const tag = @tagName(language);
        comptime {
            for (std.enums.values(log.StartupLanguage)) |value|
                if (@tagName(value).len != 5) @compileError("startup language tags must fit their header slot");
        }
        var quoted: [7]u8 = undefined;
        const bytes = std.fmt.bufPrint(&quoted, "\"{s}\"", .{tag}) catch unreachable;
        if (self.language_offset) |pos| try self.file.?.writePositionalAll(e.io, bytes, pos);
        while (self.archive_count > 0) {
            const saved = &self.pending_archives[self.archive_count - 1];
            if (self.dir.?.openFile(e.io, saved.name[0..saved.len], .{ .mode = .write_only, .allow_directory = false, .follow_symlinks = false })) |archive| {
                defer archive.close(e.io);
                try archive.writePositionalAll(e.io, bytes, saved.offset);
            } else |err| switch (err) {
                error.FileNotFound => {}, // retention already removed it
                else => return err,
            }
            self.archive_count -= 1;
        }
        @memcpy(e.header.bytes[field..][0..quoted.len], bytes);
        e.language_field = null;
        self.language_offset = null;
    }

    fn pump(self: *Files, loss: *Loss, entry: ?*const Entry) !void {
        try self.open();
        self.resolveLanguage() catch {};
        if (!self.started or self.size == 0) try self.writeMeta(.@"log.header", self.engine.header, 0);
        if (loss.count != 0) {
            const count = loss.count;
            try self.writeMeta(.@"log.dropped", log.Fields.init(.{ .count = count, .first_unix_ms = loss.first, .last_unix_ms = loss.last }), count);
            loss.* = .{};
        }
        if (entry) |item| try self.write(item, 0);
    }

    fn writeMeta(self: *Files, comptime event: log.Event, fields: log.Fields, skipped: u64) anyerror!void {
        try self.write(&.{ .event = @tagName(event), .ts = std.Io.Timestamp.now(self.engine.io, .real).toMilliseconds(), .level = if (event == .@"log.dropped") .warn else .info, .tid = std.Thread.getCurrentId(), .fields = fields }, skipped);
    }

    fn write(self: *Files, entry: *const Entry, skipped: u64) !void {
        var buffer: [log.max_line]u8 = undefined;
        const header = std.mem.eql(u8, entry.event, "log.header");
        while (true) {
            const bytes = try line(&buffer, self.engine, self.seq + skipped + 1, entry);
            if (self.size != 0 and self.size + bytes.len > rotate_bytes) {
                try self.rotate();
                if (!header) try self.writeMeta(.@"log.header", self.engine.header, 0);
                continue;
            }
            const n = try self.file.?.writePositional(self.engine.io, &.{bytes}, self.size);
            if (n != bytes.len) return error.ShortWrite;
            if (header) {
                // The encoded fields are followed only by the envelope's } and LF.
                if (self.engine.language_field) |field|
                    self.language_offset = self.size + bytes.len - 2 - entry.fields.len + field;
            }
            self.size += n;
            self.seq += skipped + 1;
            self.started = true;
            return;
        }
    }
};

fn pid() u32 {
    return if (builtin.os.tag == .windows) std.os.windows.GetCurrentProcessId() else @intCast(std.c.getpid());
}

fn line(buffer: []u8, e: *Engine, seq: u64, entry: *const Entry) ![]const u8 {
    const ms: u64 = @intCast(@max(0, entry.ts));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = ms / 1000 };
    const year = epoch.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = epoch.getDaySeconds();
    return std.fmt.bufPrint(buffer, "{{\"ts\":\"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z\",\"level\":\"{s}\",\"proc\":\"{s}\",\"pid\":{d},\"tid\":{d},\"session\":\"{x}\",\"seq\":{d},\"event\":\"{s}\",\"fields\":{s}}}\n", .{ year.year, month.month.numeric(), @as(u8, month.day_index) + 1, day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute(), ms % 1000, @tagName(entry.level), @tagName(e.process), pid(), entry.tid, &e.session, seq, entry.event, entry.fields.json() });
}

fn isArchive(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '.');
    const owner = parts.next().?;
    if (!std.mem.eql(u8, owner, "ui") and !std.mem.eql(u8, owner, "execution")) return false;
    for (0..3) |_| _ = std.fmt.parseUnsigned(u64, parts.next() orelse return false, 10) catch return false;
    return std.mem.eql(u8, parts.next() orelse return false, "log") and parts.next() == null;
}

fn clean(io: std.Io, dir: std.Io.Dir, limit: u64) !void {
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
            if (isArchive(entry.name)) {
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

test "concurrent producers, bounded queue loss, JSON lines and longest-field truncation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const engine = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(engine);
    try engine.init(io, path, .ui, @splat(1), log.Fields.init(.{ .version = log.Version.init("1.0") }));
    const Producer = struct {
        fn run(e: *Engine, id: usize) void {
            for (0..capacity) |n| e.sink().record(.info, .@"app.started", .{ .producer = id, .index = n });
        }
    };
    const fields = log.Fields.init(.{ .small = log.literal("keep"), .long = log.literal("字\n" ** 2000) });
    engine.sink().submit(engine, .info, "legacy.test", &fields);
    var producers: [4]std.Thread = undefined;
    for (&producers, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, Producer.run, .{ engine, i });
    for (producers) |thread| thread.join();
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
    const entry: Entry = .{ .ts = 10, .tid = 1, .event = "app.started", .level = .info, .fields = log.Fields.init(.{}) };
    var buffer: [log.max_line]u8 = undefined;
    const n = (try line(&buffer, engine, 2, &entry)).len;
    files.size = rotate_bytes - n;
    try files.file.?.setLength(io, files.size);
    try files.write(&entry, 0);
    try std.testing.expectEqual(rotate_bytes, files.size);
    try std.testing.expectEqual(0, files.next_archive);
    try files.write(&entry, 0);
    try std.testing.expectEqual(1, files.next_archive);
    const bytes = try tmp.dir.readFileAlloc(io, "execution.log", std.testing.allocator, .limited(log.max_line * 2));
    defer std.testing.allocator.free(bytes);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    try std.testing.expect(std.mem.indexOf(u8, lines.next().?, "\"event\":\"log.header\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.next().?, "\"seq\":4") != null);
}

test "first rendered language completes headers across rotation and rejects a stale session" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const engine = try std.testing.allocator.create(Engine);
    defer std.testing.allocator.destroy(engine);
    const fields = log.Fields.init(.{ .ui_language = log.StartupLanguage.unset });
    const session: log.Session = @splat(1);
    {
        try engine.init(io, path, .ui, session, fields);
        engine.trackStartupLanguage();
        var files: Files = .{ .engine = engine };
        defer files.close();
        var loss: Loss = .{};
        try files.pump(&loss, null);
        try files.rotate();
        try files.pump(&loss, null);
        engine.language.store(.@"en-US", .release);
        try files.pump(&loss, null);
        var it = tmp.dir.iterate();
        var headers: usize = 0;
        while (try it.next(io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".log")) continue;
            var buf: [log.max_line]u8 = undefined;
            const bytes = try tmp.dir.readFile(io, entry.name, &buf);
            try std.testing.expect(std.mem.indexOf(u8, bytes, "\"ui_language\":\"en-US\"") != null);
            headers += 1;
        }
        try std.testing.expectEqual(2, headers);
    }
    for ([_]log.Session{ @splat(2), session }, [_][]const u8{ "\"und\"", "\"en-US\"" }) |id, expected| {
        try engine.init(io, path, .execution, id, fields);
        engine.trackStartupLanguage();
        var files: Files = .{ .engine = engine };
        defer files.close();
        var loss: Loss = .{};
        try files.pump(&loss, null);
        try std.testing.expect(std.mem.indexOf(u8, engine.header.json(), expected) != null);
    }
}

test "cleanup uses modification age and total bytes across processes and keeps current files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const names = [_][]const u8{ "execution.1.1.0.log", "ui.2.1.1.log", "ui.3.1.2.log", "execution.log", "ui.log" };
    for (names, [_]i64{ retain_ms + 1000, 2000, 1000, retain_ms + 5000, 0 }) |name, age| {
        const f = try tmp.dir.createFile(io, name, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "12345");
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, now - age) * std.time.ns_per_ms } } });
    }
    try clean(io, tmp.dir, 15);
    for (names[0..2]) |name| try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, name, .{}));
    for (names[2..]) |name| _ = try tmp.dir.statFile(io, name, .{});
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

test "dedicated fields encode public facts without the original path or endpoint" {
    const public = log.Fields.init(.{
        .version = log.Version.init("0.17.0-fork.3"),
        .model = log.Model.init("gpt-4.1", .responses),
        .request = log.RequestId.init("req_1529"),
        .path = log.PathFeatures.init("/tmp/私 密", .external, false),
        .http = log.HttpSummary.init(.update, .head, 503, .read_failed, true, false),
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
