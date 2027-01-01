//! The execution process, started for real.
//!
//! Everything here needs a second process, so none of it belongs in a unit
//! test: a spawn that fails, an identity exchange over inherited pipes, a
//! child that exits on end-of-stream, and a refusal that must leave no running
//! peer behind. A missing fixture fails the run rather than skipping it, for
//! the same reason the fault-capture fixture does: a silently skipped
//! cross-process test is indistinguishable from a passing one.

const std = @import("std");
const builtin = @import("builtin");
const log = @import("metawork_log_contract");

const execution_host = @import("app_execution_host");
const process_spawn = @import("app_process_spawn");
const execution_mode = @import("app_execution_mode");
const execution_client = @import("app_execution_client");
const commit_headroom = @import("metawork_commit_headroom");
const agent_link = @import("metawork_agent_link");
const lifecycle = @import("lifecycle_fixture");
const fault = @import("app_fault");
const product_office_component = @import("metawork_product_office_component");
const knowledge = @import("metawork_product_knowledge");
const knowledge_search = @import("app_knowledge_search");

const agent = lifecycle.lifecycle;
const product_control = lifecycle.product_control;

const io = std.testing.io;
const allocator = std.testing.allocator;

const matching_identity: agent_link.Identity = .{
    .version = "fixture-0",
    .core_manifest_sha256 = @splat('1'),
    .core_abi_revision = 28,
};

const fixture_variable = "METAWORK_EXECUTION_LINK_FIXTURE";

/// How long a direct start waits for the fixture to agree on identity.
const test_handshake_deadline_ms: u64 = 10_000;

/// A missing fixture is a misconfigured build entry, never a reason to pass.
fn fixturePath() ![]u8 {
    return std.process.Environ.getAlloc(std.testing.environ, allocator, fixture_variable);
}

test "a bound on an event holds through waits that end early" {
    // `Event.waitTimeout` answers `Timeout` whenever its one wait ends with
    // the event unset, and on Darwin a signal -- a child's exit -- ends it
    // early. A wake without a set is the same thing on every platform, so
    // this wakes the waiter repeatedly and requires the bound to hold anyway.
    const Waker = struct {
        stop: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This(), event: *std.Io.Event) void {
            while (!self.stop.load(.acquire)) {
                std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
                io.futexWake(std.Io.Event, event, 1);
            }
        }
    };
    var event: std.Io.Event = .unset;
    var waker: Waker = .{};
    const thread = try std.Thread.spawn(.{}, Waker.run, .{ &waker, &event });
    const started = std.Io.Timestamp.now(io, .awake);
    const set = execution_host.setWithin(io, &event, 400);
    const elapsed_ms = started.durationTo(.now(io, .awake)).toMilliseconds();
    waker.stop.store(true, .release);
    thread.join();
    try std.testing.expect(!set);
    try std.testing.expect(elapsed_ms >= 400);

    // And a set still ends the wait at once.
    var later: std.Io.Event = .unset;
    later.set(io);
    try std.testing.expect(execution_host.setWithin(io, &later, 10_000));
}

test "an unset host event gets a fresh bound after the observer resumes" {
    const Clock = struct {
        ms: i64 = 0,

        fn now(context: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            std.debug.assert(clock == .awake);
            return std.Io.Timestamp.zero.addDuration(.fromMilliseconds(self.ms));
        }

        fn wait(context: ?*anyopaque, _: *const u32, _: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.ms += if (self.ms == 0) 2 * std.time.ms_per_hour else timeout.duration.raw.toMilliseconds();
        }
    };
    var clock: Clock = .{};
    var vtable = io.vtable.*;
    vtable.now = Clock.now;
    vtable.futexWait = Clock.wait;
    var event: std.Io.Event = .unset;
    try std.testing.expect(!execution_host.setWithin(.{ .userdata = &clock, .vtable = &vtable }, &event, 5_000));
    try std.testing.expectEqual(2 * std.time.ms_per_hour + 5_000, clock.ms);
}

test "the execution half starts, agrees on identity and exits on end of stream" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);

    var host: execution_host.Host = undefined;
    const failure = try host.start(
        io,
        allocator,
        matching_identity,
        .{},
        .{ .explicit = &.{fixture} },
        test_handshake_deadline_ms,
    );
    if (failure) |value| {
        std.debug.print("start failed: {any}\n", .{value});
        return error.StartFailed;
    }
    defer host.deinit();

    // The peer states the same four facts, and the role it claims is the one
    // the UI half expects rather than whatever it says it is.
    try std.testing.expectEqual(agent_link.Role.exec, host.peer.role);
    try std.testing.expectEqual(agent_link.revision, host.peer.revision);
    try std.testing.expectEqual(@as(u16, 28), host.peer.core_abi_revision);
    try std.testing.expectEqualStrings("fixture-0", host.peer.version());

    // Closing our end is the child's exit signal, so a clean stop needs no
    // kill and the child's own status comes back.
    const stopped = host.stop();
    try std.testing.expectEqual(
        execution_host.Stopped{ .exited = @intFromEnum(execution_mode.Exit.link_closed) },
        stopped,
    );
}

test "two live execution processes write complete separate logs for the same session" {
    const logging = @import("app_logging");
    var logs = std.testing.tmpDir(.{});
    defer logs.cleanup();
    const directory = try logs.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const session = logging.newSession(io);
    const session_id = std.fmt.bytesToHex(session, .lower);
    const dir_arg = try std.mem.concat(allocator, u8, &.{ logging.directory_flag, directory });
    defer allocator.free(dir_arg);
    const session_arg = logging.session_flag.* ++ session_id;
    const fixture = try fixturePath();
    defer allocator.free(fixture);

    var hosts: [2]execution_host.Host = undefined;
    var started: usize = 0;
    defer for (hosts[0..started]) |*host| host.deinit();
    for (&hosts) |*host| {
        if (try host.start(io, allocator, matching_identity, .{}, .{ .explicit = &.{ fixture, dir_arg, &session_arg } }, test_handshake_deadline_ms) != null)
            return error.StartFailed;
        started += 1;
    }
    try std.testing.expect(hosts[0].pid != hosts[1].pid);
    const until = logging.deadline(io, 5000);
    var filenames: [2][32]u8 = undefined;
    var names: [2][]const u8 = undefined;
    for (&hosts, &filenames, &names) |*host, *buffer, *name| {
        name.* = try std.fmt.bufPrint(buffer, "execution.{d}.log", .{host.pid});
        while (true) {
            var prefix: [4096]u8 = undefined;
            if (logs.dir.readFile(io, name.*, &prefix)) |contents| {
                if (std.mem.indexOf(u8, contents, "\"app.started\"") != null) break;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
            if (std.Io.Clock.Timestamp.now(io, .awake).compare(.gte, until)) return error.MissingLiveLog;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
    }
    for (&hosts) |*host| try std.testing.expect(!host.reaped.isSet());
    for (&hosts, names) |*host, name| {
        try std.testing.expectEqual(execution_host.Stopped{ .exited = @intFromEnum(execution_mode.Exit.link_closed) }, host.stop());
        const contents = try logs.dir.readFileAlloc(io, name, allocator, .limited(64 * 1024));
        defer allocator.free(contents);
        try std.testing.expect(std.mem.endsWith(u8, contents, "\n"));
        var lines = std.mem.splitScalar(u8, contents[0 .. contents.len - 1], '\n');
        var seq: i64 = 0;
        var starts: usize = 0;
        var exits: usize = 0;
        while (lines.next()) |line| {
            const row = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
            defer row.deinit();
            const fields = row.value.object;
            seq += 1;
            try std.testing.expectEqual(seq, fields.get("seq").?.integer);
            try std.testing.expectEqual(@as(i64, host.pid), fields.get("pid").?.integer);
            try std.testing.expectEqualStrings("execution", fields.get("proc").?.string);
            try std.testing.expectEqualStrings(&session_id, fields.get("session").?.string);
            const event = fields.get("event").?.string;
            try std.testing.expectEqual(seq == 1, std.mem.eql(u8, event, "log.header"));
            if (std.mem.eql(u8, event, "app.started")) starts += 1;
            if (std.mem.eql(u8, event, "app.exited")) {
                exits += 1;
                try std.testing.expect(lines.peek() == null);
                try std.testing.expectEqualStrings("link_closed", fields.get("fields").?.object.get("reason").?.string);
            }
        }
        try std.testing.expectEqual(1, starts);
        try std.testing.expectEqual(1, exits);
    }
}

test "the execution process is started through the window's one spawn boundary" {
    // An MCP server started at the same moment as the execution process
    // must not inherit the link's pipe ends, and the only thing keeping it
    // from doing so is that both spawns take the same boundary.
    const Observer = struct {
        calls: u32 = 0,
        held: bool = false,

        fn call(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            self.held = process_spawn.testing.held();
        }
    };
    var observer: Observer = .{};
    process_spawn.testing.observer = .{ .context = &observer, .call_fn = Observer.call };
    defer process_spawn.testing.observer = null;

    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var host: execution_host.Host = undefined;
    const failure = try host.start(io, allocator, matching_identity, .{}, .{ .explicit = &.{fixture} }, test_handshake_deadline_ms);
    if (failure) |value| {
        std.debug.print("start failed: {any}\n", .{value});
        return error.StartFailed;
    }
    defer host.deinit();
    try std.testing.expectEqual(@as(u32, 1), observer.calls);
    try std.testing.expect(observer.held);
}

/// Reads one whole frame the execution half sent. Only for the calls these
/// tests send by hand, which fit in one fragment.
fn readFrame(host: *execution_host.Host, buffer: []u8) !struct {
    kind: agent_link.Kind,
    correlation: u64,
    payload: []u8,
} {
    var header_bytes: [agent_link.frame.header_bytes]u8 = undefined;
    try host.reader.interface.readSliceAll(&header_bytes);
    const header = try agent_link.frame.decode(&header_bytes);
    if (!header.final or header.payload_len > buffer.len) return error.UnexpectedFrame;
    try host.reader.interface.readSliceAll(buffer[0..header.payload_len]);
    return .{ .kind = header.kind, .correlation = header.correlation, .payload = buffer[0..header.payload_len] };
}

test "the execution half answers a call from its own Runtime" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);

    var host: execution_host.Host = undefined;
    const failure = try host.start(io, allocator, matching_identity, .{}, .{
        .explicit = &.{ fixture, "--with-runtime" },
    }, test_handshake_deadline_ms);
    if (failure) |value| {
        std.debug.print("start failed: {any}\n", .{value});
        return error.StartFailed;
    }
    defer host.deinit();

    const request = try agent_link.rpc.encodeRequest(.restore_admission, allocator, 0, .{ .releasing_route_id = null });
    defer allocator.free(request);
    try std.testing.expectEqual(agent_link.channel.Submission.queued, try host.outbound.submitWaiting(.request, 7, request));

    var buffer: [64]u8 = undefined;
    const received = try readFrame(&host, &buffer);
    try std.testing.expectEqual(agent_link.Kind.response, received.kind);
    try std.testing.expectEqual(@as(u64, 7), received.correlation);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const answer = try agent_link.rpc.decodeResponse(.restore_admission, arena.allocator(), received.payload);
    try std.testing.expectEqual(@TypeOf(answer.ok).available, answer.ok);

    // An orderly end: the Runtime shuts down and the process leaves on its
    // own, with the code that says so.
    try std.testing.expectEqual(
        execution_host.Stopped{ .exited = @intFromEnum(execution_mode.Exit.link_closed) },
        host.stop(),
    );
}

test "ending the link releases outstanding skill catalog leases before Core destroy" {
    try expectCatalogShutdown(false);
}

test "a catalog release failure is logged and the remaining leases are returned" {
    try expectCatalogShutdown(true);
}

fn expectCatalogShutdown(fail_release: bool) !void {
    const logging = @import("app_logging");
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    const dir_arg = try std.mem.concat(allocator, u8, &.{ logging.directory_flag, root });
    defer allocator.free(dir_arg);
    const session_arg = logging.session_flag.* ++ std.fmt.bytesToHex(logging.newSession(io), .lower);
    const args = [_][]const u8{ fixture, "--with-runtime", "--expect-core-destroy", dir_arg, &session_arg, "--fail-catalog-release" };
    const spawn_args = if (fail_release) &args else args[0 .. args.len - 1];
    var host: execution_host.Host = undefined;
    if (try host.start(io, allocator, matching_identity, .{}, .{ .explicit = spawn_args }, test_handshake_deadline_ms) != null)
        return error.StartFailed;
    defer host.deinit();

    const request = try agent_link.rpc.encodeRequest(.query_skill_catalog, allocator, 0, .{
        .canonical_user_home = root,
        .target = .management,
        .additional_sources = &.{},
        .default_source_priority = 0,
    });
    defer allocator.free(request);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var leases: [2]u64 = undefined;
    for (&leases, 1..) |*lease, correlation| {
        try std.testing.expectEqual(.queued, try host.outbound.submitWaiting(.request, correlation, request));
        var buffer: [4096]u8 = undefined;
        const frame = try readFrame(&host, &buffer);
        try std.testing.expectEqual(.response, frame.kind);
        try std.testing.expectEqual(correlation, frame.correlation);
        const answer = try agent_link.rpc.decodeResponse(.query_skill_catalog, arena.allocator(), frame.payload);
        lease.* = switch (answer) {
            .ok => |value| value.lease,
            .err => |err| return err,
        };
    }
    try std.testing.expect(leases[0] != leases[1]);
    try std.testing.expectEqual(
        execution_host.Stopped{ .exited = @intFromEnum(execution_mode.Exit.link_closed) },
        host.stop(),
    );
    var name_buf: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "execution.{d}.log", .{host.pid});
    const contents = try tmp.dir.readFileAlloc(io, name, allocator, .limited(64 * 1024));
    defer allocator.free(contents);
    var warnings: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        const row = try std.json.parseFromSlice(std.json.Value, arena.allocator(), line, .{});
        const fields = row.value.object;
        if (!std.mem.eql(u8, fields.get("event").?.string, "execution.catalog_release_failed")) continue;
        try std.testing.expectEqualStrings("warn", fields.get("level").?.string);
        try std.testing.expectEqualStrings("CatalogReleaseFailed", fields.get("fields").?.object.get("reason").?.string);
        warnings += 1;
    }
    try std.testing.expectEqual(@intFromBool(fail_release), warnings);
}

test "tidying up that does not finish costs the execution half its deadline, not its exit" {
    // Nothing the UI half holds can keep this process alive once the link
    // has ended: a Runtime whose shutdown never returns is the stand-in for
    // every way that could happen. The deadline is shorter than the UI's
    // grace period, so a process that left on its own reports the deadline's
    // code; one that had to be ended reports `.killed`.
    const fixture = try fixturePath();
    defer allocator.free(fixture);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "not-a-directory", .data = "" });
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const logging = @import("app_logging");
    const session_arg = logging.session_flag.* ++ std.fmt.bytesToHex(logging.newSession(io), .lower);
    for ([_]bool{ true, false }) |writable| {
        const dir_arg = try std.mem.concat(allocator, u8, &.{ logging.directory_flag, directory, if (writable) "" else "/not-a-directory" });
        defer allocator.free(dir_arg);
        var host: execution_host.Host = undefined;
        const failure = try host.start(io, allocator, matching_identity, .{}, .{
            .explicit = &.{ fixture, "--with-runtime", "--hang-shutdown", dir_arg, &session_arg },
        }, test_handshake_deadline_ms);
        if (failure) |value| {
            std.debug.print("start failed: {any}\n", .{value});
            return error.StartFailed;
        }
        defer host.deinit();

        try std.testing.expectEqual(
            execution_host.Stopped{ .exited = @intFromEnum(execution_mode.Exit.exit_deadline) },
            host.stop(),
        );
        if (writable) {
            var name_buf: [32]u8 = undefined;
            const filename = try std.fmt.bufPrint(&name_buf, "execution.{d}.log", .{host.pid});
            const contents = try tmp.dir.readFileAlloc(io, filename, allocator, .limited(64 * 1024));
            defer allocator.free(contents);
            var lines = std.mem.tokenizeScalar(u8, contents, '\n');
            var count: usize = 0;
            while (lines.next()) |line| {
                const row = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
                defer row.deinit();
                const obj = row.value.object;
                if (!std.mem.eql(u8, obj.get("event").?.string, "execution.exiting")) continue;
                count += 1;
                try std.testing.expectEqualStrings("error", obj.get("level").?.string);
                const fields = obj.get("fields").?.object;
                try std.testing.expectEqualStrings("internal", fields.get("origin").?.string);
                try std.testing.expectEqualStrings("exit_deadline", fields.get("reason").?.string);
            }
            try std.testing.expectEqual(1, count);
        }
    }
}

test "a child that ignores end of stream is ended, and the stop returns" {
    // The reaper waits on the child for its whole life, so ending the child
    // must not wait on it a second time. On POSIX `std.process.Child.kill`
    // did exactly that and the loser of the two `wait4` calls panicked with
    // ECHILD in Debug; `terminate` only sends the signal and the reaper
    // collects what it ends. Bounded by the grace period, so a regression
    // that leaves the child running fails on the assertion below.
    const fixture = try fixturePath();
    defer allocator.free(fixture);

    var host: execution_host.Host = undefined;
    const failure = try host.start(
        io,
        allocator,
        matching_identity,
        .{},
        .{ .explicit = &.{ fixture, "--ignore-eof" } },
        test_handshake_deadline_ms,
    );
    if (failure) |value| {
        std.debug.print("start failed: {any}\n", .{value});
        return error.StartFailed;
    }
    defer host.deinit();

    try std.testing.expectEqual(execution_host.Stopped.killed, host.stop());
    // The reaper has collected it: the stop joined the thread that waits.
    try std.testing.expect(host.term != null);
    try std.testing.expect(host.terminatedByUs());
    try std.testing.expectEqual(@as(?u32, if (builtin.os.tag == .windows) 1 else 9), host.exitStatus());
}

test "a child that stops reading with its pipe full is ended within the grace, and the stop returns" {
    // The writer finishes what is queued before it leaves, and this child
    // never reads: the writer sits in a write on a full pipe, so a stop whose
    // grace period started only after joining the writer would never end.
    // Bounded from outside, so a regression fails here instead of hanging
    // the test process: past the bound the test ends the child itself.
    //
    // No upper bound on the time the stop takes beyond that: what follows
    // the grace -- the system ending the child, the pipe closing under the
    // writer, the joins -- is the machine's, and a runner stalled for a few
    // seconds made a margin of 3 s over the grace fail with nothing wrong.
    // That the grace ran from the start of the stop shows instead as the
    // child ended by the stop's own deadline, no sooner than the grace.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var host: execution_host.Host = undefined;
    const failure = try host.start(io, allocator, matching_identity, .{}, .{
        .explicit = &.{ fixture, "--stop-reading" },
    }, test_handshake_deadline_ms);
    if (failure) |value| {
        std.debug.print("start failed: {any}\n", .{value});
        return error.StartFailed;
    }
    defer host.deinit();

    // Far more than any pipe holds (Windows 4 KiB, POSIX at most 64 KiB).
    const payload = try allocator.alloc(u8, 2 * 1024 * 1024);
    defer allocator.free(payload);
    @memset(payload, 0x42);
    try std.testing.expectEqual(agent_link.channel.Submission.queued, try host.outbound.submitWaiting(.request, 1, payload));

    const Stop = struct {
        done: std.Io.Event = .unset,
        result: execution_host.Stopped = .gone,

        fn run(self: *@This(), stopping: *execution_host.Host) void {
            self.result = stopping.stop();
            self.done.set(io);
        }
    };
    var stop: Stop = .{};
    const started = std.Io.Timestamp.now(io, .awake);
    const thread = try std.Thread.spawn(.{}, Stop.run, .{ &stop, &host });
    const returned = execution_host.setWithin(io, &stop.done, execution_host.stop_grace_ms + wait_limit_ms);
    if (!returned) _ = host.terminate();
    thread.join();
    const elapsed_ms = started.durationTo(.now(io, .awake)).toMilliseconds();
    if (!returned) std.debug.print("the stop had not returned {d} ms after it began\n", .{elapsed_ms});
    try std.testing.expect(returned);
    try std.testing.expectEqual(execution_host.Stopped.killed, stop.result);
    try std.testing.expect(host.terminatedByUs());
    try std.testing.expect(elapsed_ms >= @as(i64, @intCast(execution_host.stop_grace_ms)));
}

test "a child that leaves by itself is reported as exited even when the deadline passes after it is collected" {
    // The stop's deadline keeps running through the waits after the reap.
    // A settle that outlasts it -- here on purpose, under load by accident --
    // must not turn a child that had already left on its own into a killed
    // one: what it exited with is decided when it is collected.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var host: execution_host.Host = undefined;
    const failure = try host.start(io, allocator, matching_identity, .{}, .{ .explicit = &.{fixture} }, test_handshake_deadline_ms);
    if (failure) |value| {
        std.debug.print("start failed: {any}\n", .{value});
        return error.StartFailed;
    }
    defer host.deinit();
    const SlowSettle = struct {
        fn settle(_: ?*anyopaque) void {
            std.Io.sleep(io, .fromMilliseconds(@intCast(execution_host.stop_grace_ms + 500)), .awake) catch {};
        }
    };
    host.settle = .{ .context = null, .settle_fn = SlowSettle.settle };
    try std.testing.expectEqual(
        execution_host.Stopped{ .exited = @intFromEnum(execution_mode.Exit.link_closed) },
        host.stop(),
    );
}

test "a peer built from other sources is refused, and does not keep running" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);

    var host: execution_host.Host = undefined;
    var skewed = matching_identity;
    skewed.version = "0.0.0-other";
    const failure = try host.start(
        io,
        allocator,
        skewed,
        .{},
        .{ .explicit = &.{fixture} },
        test_handshake_deadline_ms,
    );
    const value = failure orelse {
        _ = host.stop();
        host.deinit();
        return error.ExpectedRefusal;
    };
    // The field that differs is named, and nothing is negotiated around it.
    try std.testing.expectEqual(
        execution_host.StartFailure{ .refused = .{ .refused = .product_version } },
        value,
    );
    // `start` kills the child on a refused identity, so there is nothing left
    // holding the pipes. A second refusal in a row must behave identically.
    const again = try host.start(
        io,
        allocator,
        skewed,
        .{},
        .{ .explicit = &.{fixture} },
        test_handshake_deadline_ms,
    );
    try std.testing.expect(again != null);
}

// Events can arrive from either the owner thread or a process observer.
const EventRecorder = struct {
    event: log.Event,
    mutex: std.Io.Mutex = .init,
    observed: Observation = .{},

    const Observation = struct {
        count: usize = 0,
        level: log.Level = undefined,
        fields: log.Fields = undefined,
    };

    fn collect(context: *anyopaque, level: log.Level, event: log.Event, fields: *const log.Fields) void {
        const self: *EventRecorder = @ptrCast(@alignCast(context));
        if (event != self.event) return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.observed = .{ .count = self.observed.count + 1, .level = level, .fields = fields.* };
    }

    fn snapshot(self: *EventRecorder) Observation {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.observed;
    }
};

test "the execution owner records the identity mismatch of a replaced binary" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var capture: EventRecorder = .{ .event = .@"execution.start_failed" };
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{fixture}, fixture_message_limits, null);
    defer owner.deinit();
    owner.options.identity.version = "replaced";
    owner.options.log_sink = log.testing.sink(&capture, EventRecorder.collect);
    try std.testing.expectError(error.DependencyUnreachable, owner.runtimePort().querySkillCatalog(.{
        .canonical_user_home = ".",
        .target = .management,
    }));
    const record = capture.snapshot();
    try std.testing.expectEqual(1, record.count);
    try std.testing.expectEqual(.@"error", record.level);
    const row = try std.json.parseFromSlice(std.json.Value, allocator, record.fields.json(), .{});
    defer row.deinit();
    const fields = row.value.object;
    try std.testing.expectEqual(1, fields.get("process_number").?.integer);
    try std.testing.expectEqualStrings("environment", fields.get("origin").?.string);
    try std.testing.expectEqualStrings("refused", fields.get("kind").?.string);
    try std.testing.expectEqualStrings("product_version", fields.get("refused_reason").?.string);
}

test "an executable that is not there is a start failure, not a hang" {
    var host: execution_host.Host = undefined;
    const failure = try host.start(
        io,
        allocator,
        matching_identity,
        .{},
        .{ .explicit = &.{"metawork-no-such-execution-half"} },
        test_handshake_deadline_ms,
    );
    try std.testing.expectEqual(
        execution_host.StartFailure.spawn_failed,
        failure orelse return error.ExpectedFailure,
    );
}

test "the child refuses us too, rather than serving a peer it cannot match" {
    // The same skew seen from the other side: the fixture states a version the
    // UI half does not have, so the fixture's own comparison fails and it
    // exits with its identity-refused code instead of serving frames.
    const fixture = try fixturePath();
    defer allocator.free(fixture);

    var child = try std.process.spawn(io, .{
        .argv = &.{fixture},
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    const to_child = child.stdin.?;
    const from_child = child.stdout.?;
    child.stdin = null;
    child.stdout = null;
    defer from_child.close(io);

    const read_buffer = try allocator.alloc(u8, 4096);
    defer allocator.free(read_buffer);
    var reader = from_child.readerStreaming(io, read_buffer);

    var skewed = matching_identity;
    skewed.version = "0.0.0-other";
    const outcome = try agent_link.exchangeIdentityDetailed(
        io,
        to_child,
        &reader.interface,
        .ui,
        skewed,
    );
    // Our side refuses the fixture's version.
    try std.testing.expectEqual(
        agent_link.Failure{ .refused = .product_version },
        outcome.failure,
    );
    to_child.close(io);
    const term = try child.wait(io);
    try std.testing.expectEqual(std.process.Child.Term{
        .exited = @intFromEnum(execution_mode.Exit.identity_refused),
    }, term);
}

// ---------------------------------------------------------------------------
// Product over the link
// ---------------------------------------------------------------------------
//
// These drive Product Control against the caller's half of the link, with
// the execution half running a real Agent Runtime over the lifecycle
// fixture's fake Core in the other process. What fails here fails across
// three owners -- Product, the link, the Agent Runtime -- which is why it is
// an integration test.

const Wake = struct {
    event: std.Io.Event = .unset,

    fn notifier(self: *Wake) agent.EventReadyNotifier {
        return .{ .context = self, .notify_fn = notify };
    }

    fn notify(context: ?*anyopaque) agent.EventReadyNotification {
        const self: *Wake = @ptrCast(@alignCast(context.?));
        self.event.set(io);
        return .scheduled;
    }
};

/// The fixture's own limits, restated: importing the fixture executable's
/// root here would compile a second `main`.
const fixture_message_limits: agent_link.MessageLimits = .{
    .event = 1 << 20,
    .request = 1 << 20,
    .response = 1 << 20,
    .ui_request = 1 << 16,
    .ui_response = 1 << 16,
};

const fixture_large_message_limits: agent_link.MessageLimits = .{
    .event = 1 << 20,
    .request = 4 << 20,
    .response = 4 << 20,
    .ui_request = 1 << 16,
    .ui_response = 1 << 16,
};

fn startOwner(
    owner: *execution_client.Owner,
    wake: *Wake,
    argv: []const []const u8,
    limits: agent_link.MessageLimits,
    credit_count_override: ?u64,
) !void {
    try owner.init(io, allocator, .{
        .identity = matching_identity,
        .message_limits = limits,
        .queue_limits = .{},
        .spawn = .{ .explicit = argv },
        .wake = wake.notifier(),
        .credit_count_override = credit_count_override,
    });
}

const product_limits: product_control.Limits = .{
    .worker_count = 1,
    .queue_capacity = 1,
    .max_tasks = 2,
    .max_runs_per_task = 3,
};

/// One turn of what the application's main loop does with the link.
fn turn(control: *product_control.Runtime, owner: *execution_client.Owner) !void {
    try control.drainAgentEvents();
    if (owner.takeLoss()) |range| {
        control.abandonSessionsInRouteRange(range.first, range.end, switch (range.cause) {
            .resource_exhaustion => .resource_exhaustion,
            .unexpected => .unexpected,
        });
        control.expireMcpCatalog();
        control.expireSkillCatalogs();
    }
    control.syncLifecycle();
    owner.sweep();
}

const wait_limit_ms: u64 = 20_000;
const wait_tick_ms: u64 = 10;

fn printSnapshot(control: *product_control.Runtime) void {
    const output = allocator.alloc(u8, 256 * 1024) catch return;
    defer allocator.free(output);
    const snapshot = control.writeAggregateFixture(output) catch return;
    const start = std.mem.indexOf(u8, snapshot, "\"tasks\"") orelse 0;
    std.debug.print("snapshot: {s}\n", .{snapshot[start..@min(snapshot.len, start + 6000)]});
}

/// Turns the loop until the aggregate snapshot contains `needle`, or fails on
/// a line after `wait_limit_ms`.
fn waitSnapshot(control: *product_control.Runtime, owner: *execution_client.Owner, needle: []const u8) !void {
    const output = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(output);
    var waited: u64 = 0;
    while (waited < wait_limit_ms) : (waited += wait_tick_ms) {
        try turn(control, owner);
        const snapshot = try control.writeAggregateFixture(output);
        if (std.mem.indexOf(u8, snapshot, needle) != null) return;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    std.debug.print("never saw {s}\n", .{needle});
    printSnapshot(control);
    return error.SnapshotNeverMatched;
}

/// The same of the page a Task's view shows.
fn waitPage(control: *product_control.Runtime, owner: *execution_client.Owner, task_id: u64, needle: []const u8) !void {
    const output = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(output);
    var waited: u64 = 0;
    while (waited < wait_limit_ms) : (waited += wait_tick_ms) {
        try turn(control, owner);
        if (std.mem.indexOf(u8, try control.writeViewFixture(output, .{ .task_id = task_id }), needle) != null) return;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    std.debug.print("never saw {s}\n", .{needle});
    return error.PageNeverMatched;
}

fn waitDetached(control: *product_control.Runtime, owner: *execution_client.Owner, task_id: u64) !void {
    var waited: u64 = 0;
    while (waited < wait_limit_ms) : (waited += wait_tick_ms) {
        try turn(control, owner);
        const task = control.testTask(task_id) orelse return error.TaskGone;
        if (task.runtime.attachment == .detached) return;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    printSnapshot(control);
    return error.TaskNeverDetached;
}

fn waitEvents(owner: *execution_client.Owner, count: u64) !void {
    var waited: u64 = 0;
    while (waited < wait_limit_ms) : (waited += wait_tick_ms) {
        if (owner.events_received.load(.acquire) >= count) return;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    return error.EventsNeverArrived;
}

fn createRunningTask(control: *product_control.Runtime, text: []const u8) !u64 {
    try lifecycle.installProductControlExecution(control);
    const task_id = try control.createTask(
        lifecycle.productControlTaskInput(),
        try product_control.TestSupport.fixtureModelSelection(control),
    );
    _ = try lifecycle.runPreparedTask(control, task_id, .{ .text = text });
    return task_id;
}

test "a Run crosses into the execution process and its events arrive ahead of its terminal" {
    // The execution half waits before sending each event, so a terminal that
    // did not wait for its Session's events would reach Product first, and
    // Product would seal the Run on a count of zero with its text missing.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--text-events", "--slow-events" }, fixture_message_limits, null);
    var losses: EventRecorder = .{ .event = .@"execution.lost" };
    owner.options.log_sink = log.testing.sink(&losses, EventRecorder.collect);
    defer owner.deinit();
    {
        var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, lifecycle.productControlConfiguration());
        defer control.deinit();
        const task_id = try createRunningTask(&control, "Say something short");
        try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"completed\"");
        try std.testing.expect(owner.currentProcess() != null);
        const task = control.testTask(task_id).?;
        const run = task.durable.runs[0].?;
        try std.testing.expect(run.event_projection_failure == null);
        const output = try allocator.alloc(u8, 256 * 1024);
        defer allocator.free(output);
        const snapshot = try control.writeAggregateFixture(output);
        try std.testing.expect(std.mem.indexOf(u8, snapshot, "typed event") != null);
        try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"recordingIncomplete\":true") == null);
    }
    owner.shutdown();
    try expectLoss(&losses, .info, "link_closed", null);
}

test "Product with an empty local queue waits for execution to forward preceding approval events" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--repeated-approval" }, fixture_message_limits, 1);
    defer owner.deinit();
    var limits = product_limits;
    limits.max_events_per_drain = 1;
    limits.max_event_drain_ns = std.math.maxInt(u64);
    var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), limits, lifecycle.productControlConfiguration());
    defer control.deinit();
    try lifecycle.installProductControlExecution(&control);
    var input = lifecycle.productControlTaskInput();
    input.approval_mode = .manual;
    const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    const run_id = try lifecycle.runPreparedTask(&control, task_id, .{ .text = "Request permission twice" });
    const task = control.testTask(task_id).?;
    const session = task.runtime.attached().?.binding.owner.?.session;

    // The first event uses the sole credit. A bounded drain applies it but
    // leaves the new credit batched until the next sweep.
    _ = try waitApproval(&wake, session, 1, true);
    try control.drainAgentEvents();
    try control.respondUi(task_id, run_id, 1, .{ .permission = .deny_once });
    const blocked = try waitApproval(&wake, session, 2, false);
    try std.testing.expect(blocked.preceding_event_sequence > 0);
    try std.testing.expectEqual(0, control.agent_runtime.pendingEventCount(task.runtime.routeId()));
    control.syncLifecycle();
    try std.testing.expectEqual(0, task.runtime.pending_ui_request_id);

    var buffer: [256 * 1024]u8 = undefined;
    const page = try control.writeViewFixture(&buffer, .{ .task_id = task_id });
    try std.testing.expect(std.mem.indexOf(u8, page, "\"pendingUi\":null") != null);

    owner.sweep();
    const forwarded = try waitApproval(&wake, session, 2, true);
    try std.testing.expectEqual(blocked.preceding_event_sequence, forwarded.preceding_event_sequence);
    try control.drainAgentEvents();
    try std.testing.expectEqual(forwarded.request_id, task.runtime.pending_ui_request_id);
}

test "an inserted message ends requests waiting in the execution process, the one it finds and the next" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--repeated-approval" }, fixture_message_limits, null);
    defer owner.deinit();
    var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, lifecycle.productControlConfiguration());
    defer control.deinit();
    try lifecycle.installProductControlExecution(&control);
    var input = lifecycle.productControlTaskInput();
    input.approval_mode = .manual;
    const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try lifecycle.runPreparedTask(&control, task_id, .{ .text = "Request permission twice" });
    const task = control.testTask(task_id).?;
    const session = task.runtime.attached().?.binding.owner.?.session;
    _ = try waitApproval(&wake, session, 1, true);
    try control.drainAgentEvents();
    _ = try control.sendInput("insert", task_id, .{ .text = "never mind, leave it" });
    try std.testing.expect(control.insertTaskInput(task_id, "insert") == .accepted);
    try std.testing.expectEqual(@as(usize, 1), task.durable.ui_history_count);
    _ = try waitApproval(&wake, session, 2, true);
    try control.drainAgentEvents();
    try std.testing.expectEqual(@as(usize, 2), task.durable.ui_history_count);
    for (task.durable.ui_history[0..2]) |record| try std.testing.expectEqual(.skipped_for_input, record.?.state);
    try std.testing.expect(session.pendingUiObservation() == null);
}

/// Application's side of the Office component, whose install does nothing by
/// itself: the test reports how it went.
const OfficeJobs = struct {
    var context: u8 = 0;
    fn run(_: *anyopaque, _: product_office_component.Command) void {}
    fn interpreter(_: *anyopaque, _: product_office_component.Generation, buffer: []u8) ?[]const u8 {
        return std.fmt.bufPrint(buffer, "/managed/python", .{}) catch unreachable;
    }
    fn port() product_office_component.Jobs {
        return .{ .context = &context, .run_fn = run, .interpreter_fn = interpreter };
    }
    fn unusedOpen(_: std.Io, _: []const u8, _: []const u8) anyerror!std.Io.File {
        return error.AccessDenied;
    }
    fn unusedRead(_: std.Io, _: std.mem.Allocator, _: std.Io.File, _: agent.read_office.Arguments, _: [32]u8, _: *const std.atomic.Value(bool)) agent.read_office.Outcome {
        return .{ .failed = .unavailable };
    }
    fn unusedPerform(_: ?*anyopaque, _: agent.CompletionHttpRequest, _: *const agent.CompletionCancellation, _: []u8) agent.CompletionTransportError!agent.CompletionTransportResponse {
        return error.Unexpected;
    }
};

test "LoadPythonRuntime waits in the execution process for the user, and for a Stop or the process's end" {
    const component: product_office_component.Description = .{ .version = "2026.12.12", .python = "3.14.11", .bytes = 100, .installed_bytes = 400 };
    for ([_]enum { install, decline, stop, killed }{ .install, .decline, .stop, .killed }) |ending| {
        errdefer std.debug.print("ending: {s}\n", .{@tagName(ending)});
        const fixture = try fixturePath();
        defer allocator.free(fixture);
        var wake: Wake = .{};
        var owner: execution_client.Owner = undefined;
        try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--load-python-runtime" }, fixture_message_limits, null);
        defer owner.deinit();
        var configuration = lifecycle.productControlConfiguration();
        configuration.file_readers = .{
            .transport = .{ .perform_fn = OfficeJobs.unusedPerform },
            .decoder = .{ .decode_fn = product_control.TestSupport.attachment_images.decode },
            .office_reader = OfficeJobs.unusedRead,
            .open_file = OfficeJobs.unusedOpen,
        };
        var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, configuration);
        defer control.deinit();
        control.attachOfficeComponentJobs(OfficeJobs.port());
        const management = control.officeComponentManagement();
        const recovery = management.recover_fn(management.context, component).?;
        management.report_fn(management.context, 1, recovery.recover, .{ .finished = .absent }, null);
        const task_id = try createRunningTask(&control, "Write a report");
        const run_id = control.testTask(task_id).?.runtime.active_run_id;
        var expected: [96]u8 = undefined;
        try waitPage(&control, &owner, task_id, try std.fmt.bufPrint(&expected, "\"officeRequest\":{{\"runId\":\"{d}\",\"requestId\":\"1\",\"canDecline\":true}}", .{run_id}));
        const revision = control.office_python.snapshot().revision;
        switch (ending) {
            .install => {
                try std.testing.expect(try control.answerOfficeRequest(task_id, run_id, 1, revision, .install));
                try std.testing.expectEqual(run_id, control.testTask(task_id).?.runtime.active_run_id);
                management.report_fn(management.context, 2, control.office_python.job.?, .{ .finished = .{ .ready = ("generation-" ++ "a" ** 32).* } }, null);
                try waitSnapshot(&control, &owner, "{\\\"status\\\":\\\"ready\\\",\\\"python\\\":\\\"/managed/python\\\",\\\"version\\\":\\\"2026.12.12\\\"}");
                try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"completed\"");
            },
            .decline => {
                try std.testing.expect(try control.answerOfficeRequest(task_id, run_id, 1, revision, .decline));
                try waitSnapshot(&control, &owner, "{\\\"status\\\":\\\"declined\\\"}");
                try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"completed\"");
            },
            .stop => {
                try control.cancel(task_id, run_id);
                try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"cancelled\"");
            },
            .killed => {
                execution_client.TestSupport.killCurrent(&owner);
                try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"interrupted\"");
            },
        }
        try waitPage(&control, &owner, task_id, "\"officeRequest\":null");
    }
}

/// Lists the scripted service's spaces for account "7", as the page does.
fn listKnowledge(control: *product_control.Runtime) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var script: knowledge.service.testing.Service = .{ .answers = &.{.{ .path = "/me/knowledge-bases", .body = knowledge.service.testing.spaces_body }} };
    var cancellation: std.Io.Event = .unset;
    var worker = knowledge.service.testing.worker(&script, arena.allocator(), &cancellation);
    var output: std.Io.Writer.Discarding = .init(&.{});
    try control.knowledgeManagement().answer(&output.writer, 1, "7", worker.perform(.{ .spaces = .{ .fresh = false } }), &.{});
}

test "SearchKnowledge waits in the window process, and ends with its Run, Session, process or application while nobody serves it" {
    for ([_]enum { answered, stop, close, killed, quit }{ .answered, .stop, .close, .killed, .quit }) |ending| {
        errdefer std.debug.print("ending: {s}\n", .{@tagName(ending)});
        const fixture = try fixturePath();
        defer allocator.free(fixture);
        var wake: Wake = .{};
        var owner: execution_client.Owner = undefined;
        try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--search-knowledge" }, fixture_message_limits, null);
        defer owner.deinit();
        // Far longer than this test waits for anything: only what ends the
        // call may end it.
        var calls: knowledge_search.Calls = .{ .io = io, .wake_context = null, .wake_fn = struct {
            fn wakeNobody(_: ?*anyopaque) anyerror!void {}
        }.wakeNobody, .limit = .fromSeconds(600) };
        var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, lifecycle.productControlConfiguration());
        defer control.deinit();
        control.setKnowledgeSearch(calls.port());
        try listKnowledge(&control);
        const began = std.Io.Clock.awake.now(io).toMilliseconds();
        const task_id = try createRunningTask(&control, "Look it up");
        const task = control.testTask(task_id).?;
        const run_id = task.runtime.active_run_id;
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const asked = while (true) {
            if (try calls.take(arena.allocator())) |call| break call;
            if (std.Io.Clock.awake.now(io).toMilliseconds() - began > wait_limit_ms) return error.NobodyAsked;
            try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
        };
        try std.testing.expectEqualStrings("7", asked.account);
        try std.testing.expectEqualStrings("Research", asked.query.name);
        try std.testing.expectEqualStrings("when", asked.query.text);
        // From here on nothing serves the call.
        switch (ending) {
            .answered => {
                calls.answer(asked.id, "{\"passages\":[]}");
                try waitSnapshot(&control, &owner, "{\\\"passages\\\":[]}");
                try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"completed\"");
            },
            .stop => {
                try control.cancel(task_id, run_id);
                try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"cancelled\"");
            },
            // This thread, the main one, is held until the Session is closed.
            .close => _ = task.runtime.attached().?.binding.owner.?.session.closeOutcome(.session_close),
            .killed => {
                execution_client.TestSupport.killCurrent(&owner);
                try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"interrupted\"");
            },
            // So it is while the process is ended.
            .quit => {
                control.shutdownExecutor();
                owner.shutdown();
            },
        }
        try std.testing.expect(!calls.stands(asked.id));
        try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - began < 60_000);
    }
}

test "a stop ends a batch in the execution process, whether the next request comes after it or already waits" {
    for ([_]bool{ false, true }) |waits| {
        const fixture = try fixturePath();
        defer allocator.free(fixture);
        var wake: Wake = .{};
        var owner: execution_client.Owner = undefined;
        try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--repeated-approval" }, fixture_message_limits, null);
        defer owner.deinit();
        var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, lifecycle.productControlConfiguration());
        defer control.deinit();
        try lifecycle.installProductControlExecution(&control);
        var input = lifecycle.productControlTaskInput();
        input.approval_mode = .manual;
        const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
        const run_id = try lifecycle.runPreparedTask(&control, task_id, .{ .text = "Request permission twice" });
        const session = control.testTask(task_id).?.runtime.attached().?.binding.owner.?.session;
        _ = try waitApproval(&wake, session, 1, true);
        try control.drainAgentEvents();
        if (waits) {
            // Only the execution process knows of the second request yet.
            try control.respondUi(task_id, run_id, 1, .{ .permission = .deny_once });
            _ = try waitApproval(&wake, session, 2, true);
        }
        try control.cancel(task_id, run_id);
        try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"cancelled\"");
    }
}

test "a live approval update crosses the execution link with Run identity and returns terminal verification" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--complete-after-approval" }, fixture_message_limits, null);
    defer owner.deinit();
    var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, lifecycle.productControlConfiguration());
    defer control.deinit();
    try lifecycle.installProductControlExecution(&control);
    var input = lifecycle.productControlTaskInput();
    input.approval_mode = .manual;
    const task_id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    const run_id = try lifecycle.runPreparedTask(&control, task_id, .{ .text = "hold the first request" });
    const task = control.testTask(task_id).?;
    const run = &task.durable.runs[0].?;
    const session = task.runtime.attached().?.binding.owner.?.session;
    _ = try waitApproval(&wake, session, 1, true);
    {
        const handle = run.execution.?.run_control;
        var stale = handle;
        stale.generation += 1;
        var stale_lease = stale.tryAcquireLease() orelse return error.MissingLease;
        defer stale_lease.deinit();
        try std.testing.expect(stale_lease.updatePermissionMode(.full_access) == .busy);
        var lease = handle.tryAcquireLease() orelse return error.MissingLease;
        defer lease.deinit();
        const updated = lease.updatePermissionMode(.full_access);
        try std.testing.expectEqual(@as(?u64, 1), updated.accepted);
    }
    try control.drainAgentEvents();
    try std.testing.expectEqual(run_id, task.runtime.active_operation.run);
    try control.respondUi(task_id, run_id, 1, .{ .permission = .deny_once });
    try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"completed\"");
    try std.testing.expect(run.permission_verification.? == .matched);
}

test "losing the live approval RPC reply recovers the committed selection without replay" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--hold-runs", "--lose-mode-reply" }, fixture_message_limits, null);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);
    var checkpoints = try lifecycle.product_task.checkpoint_store.FileStore.init(io, home);
    defer checkpoints.deinit();
    var history_store = try lifecycle.product_task.history.FileStore.init(io, home);
    defer history_store.deinit();
    var history: lifecycle.TypedHistory = .{ .file_store = &history_store };
    defer history.deinit();
    var configuration = lifecycle.productControlConfiguration();
    configuration.checkpoint_store = .{ .file_store = &checkpoints };
    configuration.task_persistence = history.capability();
    configuration.directories.canonical_user_home = home;
    var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, configuration);
    defer control.deinit();
    try lifecycle.installProductControlExecution(&control);
    var input = lifecycle.productControlTaskInput();
    input.approval_mode = .manual;
    input.trust = .explicitly_trusted;
    const id = try control.createTask(input, try product_control.TestSupport.fixtureModelSelection(&control));
    _ = try lifecycle.runPreparedTask(&control, id, .{ .text = "hold this turn" });
    try waitEvents(&owner, 1);
    try turn(&control, &owner);
    const task = control.testTask(id).?;
    const revision = task.durable.approval_revision;
    _ = try control.setApprovalMode(id, .full_access, task.durable.binding_epoch, revision);
    try std.testing.expectEqual(.outcome_unknown, task.approval_change.?.phase);
    try std.testing.expect(task.approval_change.?.unknown_history == null);
    try std.testing.expectEqual(revision, task.durable.approval_revision);
    var waited: u64 = 0;
    while (task.approval_change != null) : (waited += wait_tick_ms) {
        if (waited >= wait_limit_ms) return error.ApprovalRecoveryTimedOut;
        try turn(&control, &owner);
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    try std.testing.expectEqual(.failed, task.approval_result.?.outcome);
    try std.testing.expectEqual(.outcome_unknown, task.approval_result.?.reason.?);
    try std.testing.expectEqual(revision, task.durable.approval_revision);
    try std.testing.expectEqual(.manual, try control.taskApprovalMode(id));
    try std.testing.expectEqual(.excluded, task.durable.runs[0].?.coverage);
    try std.testing.expect(task.durable.runs[1] == null);
    var access = try task.runtime.acquireAccess();
    defer access.deinit();
    try std.testing.expect(!(try access.updatePermissionMode(.accept_edits, .accept_edits)).changed);
}

fn waitApproval(wake: *Wake, session: agent.SessionPort, request_id: u64, forwarded: bool) !agent.SessionPort.PendingUiObservation {
    while (true) {
        wake.event.reset();
        if (session.pendingUiObservation()) |value| {
            if (value.request_id == request_id and value.events_forwarded == forwarded) return value;
        }
        if (!execution_host.setWithin(io, &wake.event, wait_limit_ms)) return error.ApprovalNeverObserved;
    }
}

test "a shutdown whose Run's terminal waits behind events the window has not made room for still finishes" {
    // The execution half sends a Run's terminal only after every event its
    // Session queued, and sends an event only into room the window granted,
    // which only the consuming thread grants. With room for one event, the
    // Run's second event stays over there, and the terminal with it: a
    // shutdown that joins its workers without consuming waits on itself.
    // Bounded from outside; past the bound the test ends the process, which
    // ends every wait on it, and fails.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--text-events" }, fixture_message_limits, 1);
    defer owner.deinit();
    var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, lifecycle.productControlConfiguration());
    defer control.deinit();
    const task_id = try createRunningTask(&control, "Say something short");
    try waitEvents(&owner, 1);

    // The Run has finished over there -- both its events produced, the
    // second held for room -- once its Session is idle again. Asked
    // directly: a snapshot is answered at once, not held behind events.
    const session = control.testTask(task_id).?.runtime.attached().?.binding.owner.?.session;
    var waited: u64 = 0;
    while (session.snapshot().state != .idle) : (waited += wait_tick_ms) {
        if (waited >= wait_limit_ms) return error.RunNeverFinished;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    try std.testing.expectEqual(@as(u64, 1), owner.events_received.load(.acquire));

    const Shutdown = struct {
        done: std.Io.Event = .unset,

        fn run(self: *@This(), shutting: *product_control.Runtime) void {
            shutting.shutdownExecutor();
            self.done.set(io);
        }
    };
    var shutdown: Shutdown = .{};
    const thread = try std.Thread.spawn(.{}, Shutdown.run, .{ &shutdown, &control });
    const returned = execution_host.setWithin(io, &shutdown.done, 10_000);
    if (!returned) execution_client.TestSupport.killCurrent(&owner);
    thread.join();
    try std.testing.expect(returned);

    // Nothing was lost: the events held back reached Product after all, and
    // the Run is sealed complete with no gap in its recording.
    try std.testing.expect(owner.events_received.load(.acquire) > 1);
    const run = control.testTask(task_id).?.durable.runs[0].?;
    try std.testing.expect(run.event_projection_failure == null);
    const output = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(output);
    const snapshot = try control.writeAggregateFixture(output);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"terminal\":{\"outcome\":\"completed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "typed event") != null);
    owner.shutdown();
    control.syncLifecycle();
    control.relinquishAgentSessionsAfterRuntimeShutdown();
}

test "a Skill selected with attachments crosses into the execution process as the Run's Host block" {
    // The fake Core in the execution process streams the block it received
    // back as the Run's text, so what Core got is read from Product's view.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--text-events" }, fixture_message_limits, null);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var skill_enablement_store: lifecycle.product_skill.enablement.FileStore = .{ .file = lifecycle.config_file.testing.file(.skill_enablement, root) };
    var attachment_store = try product_control.AttachmentFileStore.init(io, allocator, root);
    defer attachment_store.deinit();
    {
        var configuration = lifecycle.productControlConfiguration();
        configuration.directories.canonical_user_home = root;
        configuration.skill_enablement = .{ .file_store = &skill_enablement_store };
        configuration.attachment_store = &attachment_store;
        configuration.attachment_images = .{ .decode_fn = lifecycle.decodeTestAttachmentImage };
        var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, configuration);
        defer control.deinit();
        try lifecycle.installProductControlExecution(&control);
        const workspace_id = try control.openWorkspace(lifecycle.productControlTaskInput());
        const catalog = catalog: {
            _ = (try control.selectSkillScope(.composer, .{ .project = .{ .workspace_id = workspace_id, .workspace_epoch = try control.workspaceEpoch(workspace_id) } })).?.available;
            var waited: u64 = 0;
            while (waited < wait_limit_ms) : (waited += wait_tick_ms) {
                try turn(&control, &owner);
                const projection = try control.workspaceCatalog(workspace_id);
                switch (projection.availability) {
                    .ready, .degraded => break :catalog projection,
                    .unavailable => return error.CatalogUnavailable,
                    .uninitialized, .loading => try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake),
                }
            }
            return error.CatalogNeverReady;
        };
        const task_id = try control.createTaskInWorkspace(workspace_id, try control.workspaceEpoch(workspace_id), try product_control.TestSupport.fixtureModelSelection(&control), catalog.revision, catalog.selection_revision, .{ .interactive = null });
        const files = [_]product_control.AttachmentCandidate{.{ .display_name = "sales.xlsx", .bytes = "PK\x03\x04sheet" }};
        var descriptor_storage: [1]product_control.AttachmentDescriptor = undefined;
        const descriptors = try control.stageAttachments(&files, &descriptor_storage);
        const ids = [_]u64{descriptors[0].id};
        _ = try lifecycle.runPreparedTask(&control, task_id, .{ .multimodal = .{
            .text = "Summarize by month",
            .attachment_ids = &ids,
            .skill = .{ .skill_id = lifecycle.fixture_skill_id, .catalog_revision = catalog.revision, .selection_revision = catalog.selection_revision.? },
        } });
        try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"completed\"");
        try waitSnapshot(&control, &owner, "For this message the user explicitly selected the Skill \\\"review\\\" (skill_id " ++
            lifecycle.fixture_skill_id ++ ") in the composer. Invoke the Skill \\\"review\\\" first");
        try std.testing.expect(owner.currentProcess() != null);
    }
}

fn expectLoss(capture: *EventRecorder, level: log.Level, reason: []const u8, deadline_ms: ?i64) !void {
    const observation = capture.snapshot();
    try std.testing.expectEqual(1, observation.count);
    try std.testing.expectEqual(level, observation.level);
    const Fields = struct {
        process_number: u32,
        pid: u32,
        lived_ms: i64,
        reason: []const u8,
        silent_ms: ?i64,
        self_reported: bool,
        commit_available_mib: ?u64,
        commit_limit_mib: ?u64,
        cause: ?[]const u8,
        origin: ?log.Origin,
    };
    const parsed = try std.json.parseFromSlice(Fields, allocator, observation.fields.json(), .{});
    defer parsed.deinit();
    const fields = parsed.value;
    try std.testing.expectEqual(1, fields.process_number);
    try std.testing.expect(fields.pid > 0 and fields.lived_ms >= 0);
    try std.testing.expectEqualStrings(reason, fields.reason);
    try std.testing.expectEqual(if (level == .info) null else @as(?log.Origin, .unknown), fields.origin);
    // None of these processes ran out of memory. An orderly stop is not
    // judged, and reads nothing.
    try std.testing.expect(!fields.self_reported);
    if (level == .info) {
        try std.testing.expect(fields.cause == null and fields.commit_limit_mib == null);
    } else try std.testing.expectEqualStrings("unexpected", fields.cause.?);
    if (deadline_ms) |ms| {
        const silent_ms = fields.silent_ms orelse return error.MissingSilentDuration;
        try std.testing.expect(silent_ms > ms and silent_ms < 2 * ms);
    } else try std.testing.expectEqual(null, fields.silent_ms);
}

test "a refused outbound call and an oversized inbound response record distinct loss reasons" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    for ([_]enum { call_failed, protocol_violation }{ .call_failed, .protocol_violation }) |reason| {
        var wake: Wake = .{};
        var losses: EventRecorder = .{ .event = .@"execution.lost" };
        var owner: execution_client.Owner = undefined;
        try startOwner(&owner, &wake, &.{ fixture, "--with-runtime" }, fixture_message_limits, null);
        defer owner.deinit();
        owner.options.log_sink = log.testing.sink(&losses, EventRecorder.collect);
        switch (reason) {
            .call_failed => owner.options.queue_limits.data_bytes = 1,
            .protocol_violation => owner.options.message_limits.response = 1,
        }
        try std.testing.expectError(error.DependencyUnreachable, owner.runtimePort().querySkillCatalog(.{
            .canonical_user_home = root,
            .target = .management,
        }));
        owner.shutdown();
        try expectLoss(&losses, .@"error", @tagName(reason), null);
    }
}

test "a process killed under a running Task leaves Product up and the cut Run interrupted" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--hold-runs" }, fixture_message_limits, null);
    var losses: EventRecorder = .{ .event = .@"execution.lost" };
    owner.options.log_sink = log.testing.sink(&losses, EventRecorder.collect);
    defer owner.deinit();
    {
        var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, lifecycle.productControlConfiguration());
        defer control.deinit();
        const task_id = try createRunningTask(&control, "Say something short");
        // The held Run reports that it is executing tools: a worker is now
        // inside `execute` over there.
        try waitEvents(&owner, 1);
        execution_client.TestSupport.killCurrent(&owner);

        // Interrupted, not failed, and not sealed as complete.
        try waitSnapshot(&control, &owner, "\"outcome\":\"interrupted\"");
        try waitDetached(&control, &owner, task_id);
        const task = control.testTask(task_id).?;
        const cut = task.durable.runs[0].?;
        try std.testing.expect(cut.event_projection_failure != null);
        try std.testing.expect(cut.coverage == .excluded);
        try std.testing.expect(owner.currentProcess() == null);
        // The Agent had begun the Run when its process went: Core had the
        // input, so the turn is offered to continue with MetaWork's account
        // of it (#701), whatever the lost process's terminal could report.
        try std.testing.expectEqual(task_state.CoreHandoff.handed, cut.core_handoff.load(.acquire));
        try waitSnapshot(&control, &owner, "\"recovery\":{\"action\":\"continue\",\"blocker\":null}");

        try expectLoss(&losses, .@"error", "link_closed", null);

        // The next Task's Session lives in a new process, numbered above
        // every id the dead one handed out.
        const second = try control.createTask(
            lifecycle.productControlTaskInput(),
            try product_control.TestSupport.fixtureModelSelection(&control),
        );
        _ = try lifecycle.runPreparedTask(&control, second, .{ .text = "Say something short" });
        try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"completed\"");
        try std.testing.expect(owner.currentProcess() != null);
        try std.testing.expect(control.testTask(second).?.runtime.routeId() > execution_client.generation_span);
    }
}

/// Counts the bytes the Owner holds, so a test can say what a dead process
/// left behind.
const CountingAllocator = struct {
    child: std.mem.Allocator,
    live: std.atomic.Value(isize) = .init(0),

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn of(context: *anyopaque) *CountingAllocator {
        return @ptrCast(@alignCast(context));
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self = of(context);
        const memory = self.child.rawAlloc(len, alignment, ret) orelse return null;
        _ = self.live.fetchAdd(@intCast(len), .monotonic);
        return memory;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const self = of(context);
        if (!self.child.rawResize(memory, alignment, new_len, ret)) return false;
        _ = self.live.fetchAdd(@as(isize, @intCast(new_len)) - @as(isize, @intCast(memory.len)), .monotonic);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const self = of(context);
        const moved = self.child.rawRemap(memory, alignment, new_len, ret) orelse return null;
        _ = self.live.fetchAdd(@as(isize, @intCast(new_len)) - @as(isize, @intCast(memory.len)), .monotonic);
        return moved;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self = of(context);
        self.child.rawFree(memory, alignment, ret);
        _ = self.live.fetchSub(@intCast(memory.len), .monotonic);
    }
};

test "nothing of a dead execution process is left once its Session is released" {
    // Each crash would otherwise cost the window whatever the dead process's
    // bookkeeping held: its pipes' buffers, its correlation table, the
    // Session objects Product named it by. Once Product has released the
    // Session, the main loop's sweep has to give all of it back.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var counting: CountingAllocator = .{ .child = allocator };
    var owner: execution_client.Owner = undefined;
    try owner.init(io, counting.allocator(), .{
        .identity = matching_identity,
        .message_limits = fixture_message_limits,
        .queue_limits = .{},
        .spawn = .{ .explicit = &.{ fixture, "--with-runtime", "--hold-runs" } },
        .wake = wake.notifier(),
    });
    defer owner.deinit();
    // The event pump, which lives as long as the Owner.
    const baseline = counting.live.load(.acquire);
    {
        var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, lifecycle.productControlConfiguration());
        defer control.deinit();
        const task_id = try createRunningTask(&control, "Say something short");
        try waitEvents(&owner, 1);
        execution_client.TestSupport.killCurrent(&owner);
        try waitDetached(&control, &owner, task_id);

        // What may stay is the Owner's own list of processes: its buffer is
        // allocated by the first start and reused, so it does not grow with
        // each crash. Everything the dead process itself held is gone.
        var waited: u64 = 0;
        while (true) : (waited += wait_tick_ms) {
            try turn(&control, &owner);
            const list_bytes: isize = @intCast(owner.generations.capacity * @sizeOf(*anyopaque));
            const retained = counting.live.load(.acquire) - baseline - list_bytes;
            if (retained == 0 and owner.generations.items.len == 0) break;
            if (waited >= wait_limit_ms) {
                std.debug.print("a dead process still holds {d} bytes\n", .{retained});
                return error.DeadProcessStillHeld;
            }
            try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
        }
    }
}

test "a Task idle when its process dies is given up, and its next message starts a new process" {
    const logging = @import("app_logging");
    var logs = std.testing.tmpDir(.{});
    defer logs.cleanup();
    const directory = try logs.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const launch: logging.Launch = .{ .directory = directory, .session = logging.newSession(io) };
    logging.install(.ui, launch);
    {
        defer logging.finish(.normal, logging.deadline(io, 1000));
        try restartWithLogging(launch);
    }
    const script = try std.process.Environ.getAlloc(std.testing.environ, allocator, "METAWORK_LOG_SCAN");
    defer allocator.free(script);
    const scan = try std.process.run(allocator, io, .{
        .argv = &.{ "node", script, directory },
        .timeout = .{ .deadline = logging.deadline(io, 30_000) },
    });
    defer allocator.free(scan.stdout);
    defer allocator.free(scan.stderr);
    if (scan.term != .exited or scan.term.exited != 0) {
        std.debug.print("{s}", .{scan.stderr});
        return error.LogScanFailed;
    }
}

fn restartWithLogging(launch: @import("app_logging").Launch) !void {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--log-http-failure" }, fixture_message_limits, null);
    owner.options.logging = launch;
    owner.options.log_sink = @import("app_logging").sink();
    defer owner.deinit();
    // A checkpoint store and history, so the Run's checkpoint is exported
    // across the link and committed, and the next message has something to
    // restore from.
    var home_dir = std.testing.tmpDir(.{});
    defer home_dir.cleanup();
    const home = try home_dir.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);
    var checkpoints = try lifecycle.product_task.checkpoint_store.FileStore.init(io, home);
    defer checkpoints.deinit();
    var history_store = try lifecycle.product_task.history.FileStore.init(io, home);
    defer history_store.deinit();
    var history: lifecycle.TypedHistory = .{ .file_store = &history_store };
    defer history.deinit();
    {
        var configuration = lifecycle.productControlConfiguration();
        configuration.log_sink = @import("app_logging").sink();
        configuration.process_number_for_session = execution_client.processNumberForSession;
        configuration.checkpoint_store = .{ .file_store = &checkpoints };
        configuration.task_persistence = history.capability();
        configuration.directories.canonical_user_home = home;
        var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, configuration);
        defer control.deinit();
        const task_id = try createRunningTask(&control, "private-log-sentinel test@example.invalid https://fixture.invalid/ +14155550117 Bearer sk-fixture-secret C:\\Users\\fixture");
        try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"completed\"");
        var waited_for_checkpoint: u64 = 0;
        while (control.testTask(task_id).?.durable.checkpoint == null) : (waited_for_checkpoint += wait_tick_ms) {
            if (waited_for_checkpoint >= wait_limit_ms) return error.CheckpointNeverCommitted;
            try turn(&control, &owner);
            try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
        }
        const first = owner.currentProcess().?;
        execution_client.TestSupport.killCurrent(&owner);
        // Nothing of this Task's was running, so only the loss the main loop
        // reports can hand it to the close that detaches it.
        try waitDetached(&control, &owner, task_id);

        // What the Renderer sends, which brings a detached Task's Session back
        // before running anything.
        _ = control.sendInput("after-the-crash", task_id, .{ .text = "Say something else" }) catch |err|
            std.debug.print("next message: {s}\n", .{@errorName(err)});
        var waited: u64 = 0;
        while (waited < wait_limit_ms) : (waited += wait_tick_ms) {
            try turn(&control, &owner);
            // By start number: the new process's OS handle can be the very
            // value the dead one's had, which made this wait run out.
            if (owner.currentProcess()) |number| if (number != first) break;
            try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
        } else {
            const task = control.testTask(task_id).?;
            std.debug.print("attachment={s} restore_job={} last_restore_failure={any}\n", .{
                @tagName(task.runtime.attachment),
                task.runtime.restore_job != null,
                task.runtime.last_restore_failure,
            });
            printSnapshot(&control);
            return error.NoNewProcess;
        }
    }
}

const CallerSink = struct {
    thread: std.Thread.Id,
    bytes: std.ArrayList(u8) = .empty,
    largest_chunk: usize = 0,
    off_thread: bool = false,

    fn sink(self: *CallerSink) agent.CheckpointSink {
        return .{ .context = self, .write_fn = write };
    }

    fn write(context: ?*anyopaque, chunk: []const u8) agent.CheckpointSinkWriteResult {
        const self: *CallerSink = @ptrCast(@alignCast(context.?));
        if (std.Thread.getCurrentId() != self.thread) self.off_thread = true;
        self.largest_chunk = @max(self.largest_chunk, chunk.len);
        self.bytes.appendSlice(allocator, chunk) catch return .io_failed;
        return .ok;
    }
};

test "an export's bytes reach the caller's sink on the caller's own thread" {
    // The reader thread never touches a caller's sink: the bytes come back in
    // the export's answer, and the thread that asked writes them.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    const payload_bytes: usize = 2 * 1024 * 1024;
    var argument_storage: [64]u8 = undefined;
    const checkpoint_argument = try std.fmt.bufPrint(&argument_storage, "--checkpoint-bytes={d}", .{payload_bytes});
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--large-messages", checkpoint_argument }, fixture_large_message_limits, null);
    defer owner.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const port = owner.runtimePort();
    const route = try port.createSessionRoute(.{
        .task_id = 1,
        .binding_epoch = 1,
        .model_binding = .{
            .target = .{
                .provider_id = "fixture-provider",
                .protocol = .anthropic_messages,
                .base_url = "",
                .model = "fixture-model",
            },
            .credential = "fixture-secret",
        },
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{ .canonical_root = root, .trust = .explicitly_trusted },
        .canonical_user_home = root,
        .workspace_epoch = "",
    });
    try std.testing.expect(route.id != 0);

    var sink: CallerSink = .{ .thread = std.Thread.getCurrentId() };
    defer sink.bytes.deinit(allocator);
    const limits: agent.CheckpointLimits = .{
        .hard_bytes = 64 * 1024 * 1024,
        .max_section_bytes = 16 * 1024 * 1024,
        .max_string_bytes = 5 * 1024 * 1024,
        .max_messages = 4096,
        .max_blocks_per_message = 256,
        .chunk_bytes = 1024 * 1024,
    };
    var outcome = try route.session.exportCheckpoint(limits, sink.sink(), 0, 0, "fixture-model");
    defer outcome.deinit();
    try std.testing.expect(outcome == .success);
    try std.testing.expectEqual(@as(u64, payload_bytes), outcome.success.checkpoint.total_bytes);
    try std.testing.expectEqual(payload_bytes, sink.bytes.items.len);
    for (sink.bytes.items, 0..) |byte, index| {
        if (byte != @as(u8, @truncate(index % 251))) return error.CheckpointBytesDiffer;
    }
    try std.testing.expect(!sink.off_thread);
    try std.testing.expect(sink.largest_chunk <= limits.chunk_bytes);

    try std.testing.expect(route.session.closeOutcome(.session_close) == .closed);
    try port.releaseClosedSession(route.session);
}

// ---------------------------------------------------------------------------
// Liveness
// ---------------------------------------------------------------------------

extern "ntdll" fn NtSuspendProcess(process: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.NTSTATUS;

/// Stops the process without ending it, the way a hang looks from outside:
/// it neither answers nor exits.
fn suspendProcess(id: std.process.Child.Id) !void {
    switch (builtin.os.tag) {
        .windows => if (NtSuspendProcess(id) != .SUCCESS) return error.SuspendFailed,
        else => try std.posix.kill(id, std.posix.SIG.STOP),
    }
}

test "a responsive execution process survives a two-hour jump before its next heartbeat" {
    const Clock = struct {
        var resumed: std.atomic.Value(bool) = .init(false);

        fn now(context: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            const value = io.vtable.now(context, clock);
            if (clock == .boot and resumed.load(.acquire)) return value.addDuration(.fromSeconds(7200));
            return value;
        }

        fn jump(_: ?*anyopaque, _: *const std.atomic.Value(bool)) void {
            resumed.store(true, .release);
        }
    };
    var gaps: EventRecorder = .{ .event = .@"app.timer_gap" };
    var vtable = io.vtable.*;
    vtable.now = Clock.now;
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try owner.init(.{ .userdata = io.userdata, .vtable = &vtable }, allocator, .{
        .identity = matching_identity,
        .message_limits = fixture_message_limits,
        .queue_limits = .{},
        .spawn = .{ .explicit = &.{ fixture, "--with-runtime" } },
        .wake = wake.notifier(),
        .log_sink = log.testing.sink(&gaps, EventRecorder.collect),
        .after_start = .{ .context = null, .call_fn = Clock.jump },
    });
    defer owner.deinit();
    var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, lifecycle.productControlConfiguration());
    defer control.deinit();
    const before_start_ms = std.Io.Timestamp.now(io, .boot).toMilliseconds();
    _ = try createRunningTask(&control, "Say something short");
    // Wait for the reader to receive a pong stamped on the resumed clock.
    // The watchdog may get scheduled arbitrarily late on a busy runner.
    const generation = first: {
        owner.mutex.lockUncancelable(owner.io);
        defer owner.mutex.unlock(owner.io);
        break :first owner.current orelse return error.NoProcess;
    };
    const resumed_ms = before_start_ms + 2 * std.time.ms_per_hour;
    var waited: u64 = 0;
    while (generation.answered_ms.load(.acquire) < resumed_ms) : (waited += wait_tick_ms) {
        try std.testing.expectEqual(@as(?u32, 1), owner.currentProcess());
        if (waited >= wait_limit_ms) return error.NoPongAfterResume;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"completed\"");
    try std.testing.expectEqual(@as(?u32, 1), owner.currentProcess());
    const record = gaps.snapshot();
    try std.testing.expectEqual(1, record.count);
    try std.testing.expectEqual(.info, record.level);
    const row = try std.json.parseFromSlice(std.json.Value, allocator, record.fields.json(), .{});
    defer row.deinit();
    try std.testing.expect(row.value.object.get("gap_ms").?.integer >= 2 * std.time.ms_per_hour);
    try std.testing.expectEqualStrings("execution_heartbeat", row.value.object.get("observer").?.string);
}

test "a process that stops answering is given up within the deadline, and a call waiting on it returns" {
    // The heartbeat's clock moves only as this test says, so a slow machine
    // costs the process nothing while it starts and while it answers. The
    // same deadline bounds the exchange of identity, on the awake clock, so
    // it is not a short one.
    const deadline_ms = test_handshake_deadline_ms;
    const Clock = struct {
        var now_ms: std.atomic.Value(i64) = .init(0);
        /// The calls in flight to the suspended process. While there is one,
        /// a second goes by with every reading.
        var waiting: std.atomic.Value(?*const std.atomic.Value(u32)) = .init(null);

        fn now(context: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock != .boot) return io.vtable.now(context, clock);
            const calls = if (waiting.load(.acquire)) |count| count.load(.acquire) else 0;
            const value = if (calls == 0) now_ms.load(.acquire) else now_ms.fetchAdd(1_000, .acq_rel) + 1_000;
            return .{ .nanoseconds = @as(i96, value) * std.time.ns_per_ms };
        }
    };
    var vtable = io.vtable.*;
    vtable.now = Clock.now;
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    var losses: EventRecorder = .{ .event = .@"execution.lost" };
    try owner.init(.{ .userdata = io.userdata, .vtable = &vtable }, allocator, .{
        .identity = matching_identity,
        .message_limits = fixture_message_limits,
        .queue_limits = .{},
        .spawn = .{ .explicit = &.{ fixture, "--with-runtime" } },
        .wake = wake.notifier(),
        .heartbeat_interval_ms = 50,
        .log_sink = log.testing.sink(&losses, EventRecorder.collect),
        .heartbeat_deadline_ms = deadline_ms,
    });
    defer owner.deinit();
    {
        var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, lifecycle.productControlConfiguration());
        defer control.deinit();
        const task_id = try createRunningTask(&control, "Say something short");
        try waitSnapshot(&control, &owner, "\"terminal\":{\"outcome\":\"completed\"");
        const first = owner.currentProcess() orelse return error.NoProcess;
        const generation = running: {
            owner.mutex.lockUncancelable(owner.io);
            defer owner.mutex.unlock(owner.io);
            break :running owner.current orelse return error.NoProcess;
        };

        // Answers for as long as it answers pings: well past the deadline,
        // the process is still the same one.
        for (0..6) |_| {
            const asked_ms = Clock.now_ms.fetchAdd(deadline_ms / 2, .acq_rel) + deadline_ms / 2;
            var waited: u64 = 0;
            // Idle too, so that the call below is the only one in flight.
            while (generation.answered_ms.load(.acquire) < asked_ms or generation.in_flight.load(.acquire) != 0) : (waited += wait_tick_ms) {
                try std.testing.expectEqual(@as(?u32, first), owner.currentProcess());
                if (waited >= wait_limit_ms) return error.PingNeverAnswered;
                try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
            }
        }
        try std.testing.expectEqual(first, owner.currentProcess().?);
        try std.testing.expect(owner.takeLoss() == null);

        try suspendProcess(execution_client.TestSupport.currentChild(&owner) orelse return error.NoProcess);
        Clock.waiting.store(&generation.in_flight, .release);
        // A call on the UI's own thread, as Product's projection makes on every
        // Task read. With the process stopped, nothing but the liveness check
        // can end this wait.
        const admission = owner.runtimePort().restoreAdmission(null);
        // The lost answer: the process holds nothing any more. The loss below
        // says the call did wait: the deadline passes only while it does.
        try std.testing.expectEqual(agent.RuntimePort.RestoreAdmission.available, admission);

        // Given up exactly as a crash is: the process is ended, and its Task
        // detached for the next message to restore.
        try waitDetached(&control, &owner, task_id);
        try std.testing.expect(owner.currentProcess() == null);
        try expectLoss(&losses, .@"error", "heartbeat_timeout", deadline_ms);
    }
}

// ---------------------------------------------------------------------------
// MCP over the link
// ---------------------------------------------------------------------------

/// The transport the UI half keeps: it records what reaches it.
const RecordingTransport = struct {
    mutex: std.Io.Mutex = .init,
    opens: u32 = 0,
    closes: u32 = 0,
    notified: u32 = 0,
    lost: u32 = 0,
    saw_cancellation: bool = false,
    destroyed: bool = false,
    messages: std.ArrayList([]u8) = .empty,

    fn owner(self: *RecordingTransport) agent.McpTransportOwner {
        return .init(.{
            .context = self,
            .open_fn = open,
            .request_fn = request,
            .tool_request_fn = request,
            .notify_fn = notify,
            .close_fn = close,
            .connection_lost = .{ .context = self, .notify_fn = connectionLost },
        }, destroy);
    }

    fn deinit(self: *RecordingTransport) void {
        for (self.messages.items) |message| allocator.free(message);
        self.messages.deinit(allocator);
    }

    fn open(context: *anyopaque, _: agent.McpPurpose, _: agent.McpEra, _: u32) agent.McpOpenOutcome {
        const self: *RecordingTransport = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.opens += 1;
        return .{ .connection = context };
    }

    fn request(context: *anyopaque, body_allocator: std.mem.Allocator, bytes: []const u8, _: u32, cancellation: agent.McpCancellation) agent.McpExchangeOutcome {
        const self: *RecordingTransport = @ptrCast(@alignCast(context));
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.messages.append(allocator, allocator.dupe(u8, bytes) catch return .{ .failure = .fatal }) catch
                return .{ .failure = .fatal };
        }
        if (std.mem.eql(u8, bytes, "withdrawn")) {
            // Answers only once its caller has withdrawn it.
            var waited: u64 = 0;
            while (!cancellation.isCancelled()) : (waited += wait_tick_ms) {
                if (waited >= wait_limit_ms) return .{ .failure = .timeout };
                std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake) catch {};
            }
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.saw_cancellation = true;
            return .{ .failure = .cancelled };
        }
        const body = if (std.mem.eql(u8, bytes, "first")) "reply" else "ok";
        return .{ .response = .{
            .http_status = 0,
            .body = body_allocator.dupe(u8, body) catch return .{ .failure = .fatal },
        } };
    }

    fn notify(context: *anyopaque, bytes: []const u8, _: u32, _: agent.McpCancellation) ?agent.McpTransportFailure {
        const self: *RecordingTransport = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (std.mem.eql(u8, bytes, "notified")) self.notified += 1;
        return null;
    }

    fn connectionLost(context: *anyopaque) void {
        const self: *RecordingTransport = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.lost += 1;
    }

    fn close(context: *anyopaque) void {
        const self: *RecordingTransport = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closes += 1;
    }

    fn destroy(context: *anyopaque) void {
        const self: *RecordingTransport = @ptrCast(@alignCast(context));
        self.destroyed = true;
    }

    fn expectMessages(self: *RecordingTransport, expected: []const []const u8) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try std.testing.expectEqual(expected.len, self.messages.items.len);
        for (expected, self.messages.items) |want, got| try std.testing.expectEqualStrings(want, got);
    }
};

/// One exercise as the fixture's execution half performs it, as this half
/// records it. The secret-bearing exchange is not here: it never left this
/// half's scan.
const exercised = [_][]const u8{ "first", "echo:0:reply", "secret:fatal", "withdrawn", "withdrawn:cancelled" };

test "an MCP server's transport stays in the UI half, and the execution process reaches it by calling back" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var recorder: RecordingTransport = .{};
    defer recorder.deinit();
    {
        var wake: Wake = .{};
        var owner: execution_client.Owner = undefined;
        try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--exercise-mcp" }, fixture_message_limits, null);
        defer owner.deinit();
        const port = owner.runtimePort();

        var transport_owner = recorder.owner();
        var additions = try agent.McpRuntimeInput.init(allocator, 1, &.{.{
            .id = "fixture-server",
            .transport_owner = &transport_owner,
            .secrets = &.{"hunter2"},
            .transport = .stdio,
            .namespace = "fixture",
            .client_name = "MetaWork",
            .client_version = "1",
            .timeout_ms = 1_000,
            .configuration_fingerprint = @splat(1),
            .allowed_tools = &.{"echo"},
        }});
        defer additions.deinit();
        var membership = try port.prepareMcpMembership(1, &additions, &.{"fixture-server"});
        defer membership.deinit();
        try std.testing.expectEqual(agent.McpConfigurationApplyOutcome.applied, try port.applyMcpConfiguration(&membership));

        try recorder.expectMessages(&exercised);
        try std.testing.expectEqual(@as(u32, 1), recorder.opens);
        try std.testing.expectEqual(@as(u32, 1), recorder.closes);
        try std.testing.expectEqual(@as(u32, 1), recorder.notified);
        // The execution half's lost connection reaches this half's transport
        // through `mcp_connection_lost`.
        try std.testing.expectEqual(@as(u32, 1), recorder.lost);
        try std.testing.expect(recorder.saw_cancellation);

        // A new process is given the same servers, through the same
        // transport, before anything else uses it.
        execution_client.TestSupport.killCurrent(&owner);
        var waited: u64 = 0;
        while (owner.takeLoss() == null) : (waited += wait_tick_ms) {
            if (waited >= wait_limit_ms) return error.LossNeverReported;
            try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
        }
        owner.sweep();
        switch (try port.activateMcp()) {
            .activated => |activation| activation.deinit(),
            .empty, .unavailable => {},
        }
        try recorder.expectMessages(&(exercised ++ exercised));
        try std.testing.expectEqual(@as(u32, 2), recorder.opens);
        try std.testing.expectEqual(@as(u32, 2), recorder.closes);
        try std.testing.expectEqual(@as(u32, 2), recorder.lost);
        // Still applied, so still held.
        try std.testing.expect(!recorder.destroyed);
    }
    try std.testing.expect(recorder.destroyed);
}

/// A restart clock that moves only when the test moves it.
const ManualClock = struct {
    ms: std.atomic.Value(i64) = .init(0),

    fn read(context: ?*anyopaque) i64 {
        const self: *ManualClock = @ptrCast(@alignCast(context.?));
        return self.ms.load(.acquire);
    }

    fn advance(self: *ManualClock, by_ms: i64) void {
        _ = self.ms.fetchAdd(by_ms, .acq_rel);
    }

    fn restartClock(self: *ManualClock) execution_client.RestartClock {
        return .{ .context = self, .now_ms_fn = read };
    }
};

/// Asks an owner whose fixture ends right after agreeing on identity, as any
/// caller asks for a process.
const DyingStarts = struct {
    owner: *execution_client.Owner,
    root: []const u8,

    /// One ask that starts a process, then the death it ends in, counted.
    fn askAndLose(self: DyingStarts) !void {
        const counted = self.quickLosses() + 1;
        if (self.owner.runtimePort().createSessionRoute(plainSessionOptions(self.root))) |_| return error.ProcessServed else |_| {}
        var waited: u64 = 0;
        while (self.quickLosses() != counted) : (waited += wait_tick_ms) {
            if (waited >= wait_limit_ms) return error.LossNeverCounted;
            try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
        }
        _ = self.owner.takeLoss();
        self.owner.sweep();
    }

    /// Asks a hold answers: none starts a process, so none is lost.
    fn askHeld(self: DyingStarts, asks: usize) !void {
        const started = self.owner.started;
        for (0..asks) |_| {
            if (self.owner.runtimePort().createSessionRoute(plainSessionOptions(self.root))) |_| return error.ProcessServed else |_| {}
        }
        try std.testing.expectEqual(started, self.owner.started);
        try std.testing.expect(self.owner.takeLoss() == null);
    }

    fn quickLosses(self: DyingStarts) u32 {
        self.owner.mutex.lockUncancelable(io);
        defer self.owner.mutex.unlock(io);
        return self.owner.policy.quick_losses;
    }
};

fn expectStartHeld(holds: *EventRecorder, count: usize, quick_losses: i64, hold_ms: i64) !void {
    const record = holds.snapshot();
    try std.testing.expectEqual(count, record.count);
    try std.testing.expectEqual(.warn, record.level);
    const row = try std.json.parseFromSlice(std.json.Value, allocator, record.fields.json(), .{});
    defer row.deinit();
    try std.testing.expectEqualStrings("unknown", row.value.object.get("origin").?.string);
    try std.testing.expectEqual(quick_losses, row.value.object.get("quick_losses").?.integer);
    try std.testing.expectEqual(hold_ms, row.value.object.get("hold_ms").?.integer);
}

/// Forwards each record to every recorder, each of which keeps its own event.
const Recorders = struct {
    each: []const *EventRecorder,

    fn collect(context: *anyopaque, level: log.Level, event: log.Event, fields: *const log.Fields) void {
        const self: *Recorders = @ptrCast(@alignCast(context));
        for (self.each) |recorder| EventRecorder.collect(recorder, level, event, fields);
    }
};

fn recordedFields(record: EventRecorder.Observation) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, record.fields.json(), .{});
}

test "a process that dies on every start is not started again on every ask" {
    // Whatever asks for a process -- a catalog refresh after a loss, a
    // schedule, a message -- asks the owner, so the bound has to be there.
    // The caller here asks again as soon as it hears of a loss, which is the
    // worst any of them does. The restart policy reads the test's clock, so a
    // hold ends when the test moves it, however long a start takes here.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var clock: ManualClock = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--no-runtime" }, fixture_message_limits, null);
    var holds: EventRecorder = .{ .event = .@"execution.start_held" };
    var pauses: EventRecorder = .{ .event = .@"execution.starts_paused" };
    var recorders: Recorders = .{ .each = &.{ &holds, &pauses } };
    owner.options.log_sink = log.testing.sink(&recorders, Recorders.collect);
    owner.options.restart_clock = clock.restartClock();
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const starts: DyingStarts = .{ .owner = &owner, .root = root };

    // Unheld, a start follows every ask, and the third quick death in a row
    // holds the next start for two seconds.
    for (1..4) |start| {
        try starts.askAndLose();
        try std.testing.expectEqual(@as(u32, @intCast(start)), owner.started);
    }
    try expectStartHeld(&holds, 1, 3, 2_000);
    try std.testing.expectEqual(execution_client.Owner.Status{ .availability = .held, .restart_available = true, .last_loss = .unexpected }, owner.status());
    // Held, no ask starts one until the hold is over, however many come.
    try starts.askHeld(100);
    clock.advance(1_999);
    try starts.askHeld(1);
    // Over: one start, one more quick death, and a hold twice as long. That
    // is the fourth loss within a minute, which also pauses starts.
    clock.advance(1);
    try starts.askAndLose();
    try std.testing.expectEqual(@as(u32, 4), owner.started);
    try expectStartHeld(&holds, 2, 4, 4_000);
    const paused = pauses.snapshot();
    try std.testing.expectEqual(@as(usize, 1), paused.count);
    try std.testing.expectEqual(.@"error", paused.level);
    {
        const row = try recordedFields(paused);
        defer row.deinit();
        try std.testing.expectEqual(@as(i64, 4), row.value.object.get("losses").?.integer);
        try std.testing.expectEqual(@as(i64, 60_000), row.value.object.get("window_ms").?.integer);
    }
    // Paused, no ask starts one, however long after the hold.
    clock.advance(3_600_000);
    try starts.askHeld(100);
    try std.testing.expectEqual(execution_client.Owner.Status{ .availability = .paused, .restart_available = true, .last_loss = .unexpected }, owner.status());

    // Asked for in so many words, every count starts over. That starts
    // nothing by itself; the next ask does, and its death is the first quick
    // loss, not the fifth.
    try std.testing.expectEqual(execution_client.Owner.RestartOutcome.resumed, owner.restart());
    try std.testing.expectEqual(@as(u32, 4), owner.started);
    try std.testing.expectEqual(execution_client.Owner.Status{ .availability = .available, .restart_available = false, .last_loss = .unexpected }, owner.status());
    try std.testing.expectEqual(execution_client.Owner.RestartOutcome.not_held, owner.restart());
    try starts.askAndLose();
    try std.testing.expectEqual(@as(u32, 5), owner.started);
    try std.testing.expectEqual(@as(u32, 1), starts.quickLosses());
    try starts.askAndLose();
    try std.testing.expectEqual(@as(u32, 6), owner.started);
    try std.testing.expectEqual(@as(usize, 2), holds.snapshot().count);
    try std.testing.expectEqual(@as(usize, 1), pauses.snapshot().count);
}

/// The machine's headroom as a test sets it, out of a fixed limit.
const FakeMachine = struct {
    available_bytes: std.atomic.Value(u64) = .init(0),
    const limit_bytes: u64 = 64 << 30;
    /// 0.15% of the limit: the machine of #51537 when it failed.
    const exhausted: u64 = limit_bytes / 1000 * 15 / 10;
    /// 20%: ordinary use.
    const ordinary: u64 = limit_bytes / 5;

    fn read(context: ?*anyopaque) ?commit_headroom.Counters {
        const self: *FakeMachine = @ptrCast(@alignCast(context.?));
        return .{ .limit_pages = limit_bytes, .total_pages = limit_bytes - self.available_bytes.load(.acquire), .page_bytes = 1 };
    }

    fn source(self: *FakeMachine) commit_headroom.Source {
        return .{ .context = self, .read_fn = read };
    }
};

fn waitForLoss(owner: *execution_client.Owner) !execution_client.RouteRange {
    var waited: u64 = 0;
    while (true) : (waited += wait_tick_ms) {
        if (owner.takeLoss()) |range| {
            owner.sweep();
            return range;
        }
        if (waited >= wait_limit_ms) return error.LossNeverReported;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
}

test "a process out of memory says so, and the next start waits until the machine has room" {
    // The fixture's server refuses every allocation once a Session has
    // opened, so registering the Session is what fails, as an allocation on
    // the link did in #51537. Its report has to leave without memory.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var clock: ManualClock = .{};
    var machine: FakeMachine = .{};
    machine.available_bytes.store(FakeMachine.exhausted, .release);
    var reports: EventRecorder = .{ .event = .@"execution.resource_failure_reported" };
    var losses: EventRecorder = .{ .event = .@"execution.lost" };
    var reaps: EventRecorder = .{ .event = .@"execution.reaped" };
    var deferrals: EventRecorder = .{ .event = .@"execution.start_deferred" };
    var resumptions: EventRecorder = .{ .event = .@"execution.start_resumed" };
    var recorders: Recorders = .{ .each = &.{ &reports, &losses, &reaps, &deferrals, &resumptions } };
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--refuse-memory-after-open" }, fixture_message_limits, null);
    owner.options.log_sink = log.testing.sink(&recorders, Recorders.collect);
    owner.options.restart_clock = clock.restartClock();
    owner.options.headroom = machine.source();
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const port = owner.runtimePort();

    if (port.createSessionRoute(plainSessionOptions(root))) |_| return error.ProcessServed else |_| {}
    const range = try waitForLoss(&owner);
    try std.testing.expectEqual(.resource_exhaustion, range.cause);
    // The cause is for the Sessions of the process it names, and no other.
    try std.testing.expectEqual(@as(u32, 1), range.processes().first);
    try std.testing.expectEqual(@as(u32, 1), range.processes().last);
    try std.testing.expectEqual(execution_client.Owner.Status{ .availability = .deferred, .restart_available = true, .last_loss = .resource_exhaustion }, owner.status());

    // Each fact on its own. The process's report, with the machine as it
    // read it: a real reading on Windows, none elsewhere.
    const report = reports.snapshot();
    try std.testing.expectEqual(@as(usize, 1), report.count);
    {
        const row = try recordedFields(report);
        defer row.deinit();
        const fields = row.value.object;
        try std.testing.expectEqual(@as(i64, 1), fields.get("process_number").?.integer);
        switch (builtin.os.tag) {
            .windows => try std.testing.expect(fields.get("commit_limit_mib").?.integer > 0),
            else => try std.testing.expect(fields.get("commit_limit_mib").? == .null),
        }
    }
    // Why this half gave it up, its own reading, and the verdict.
    const loss = losses.snapshot();
    try std.testing.expectEqual(@as(usize, 1), loss.count);
    try std.testing.expectEqual(.@"error", loss.level);
    {
        const row = try recordedFields(loss);
        defer row.deinit();
        const fields = row.value.object;
        try std.testing.expectEqualStrings("link_closed", fields.get("reason").?.string);
        try std.testing.expect(fields.get("self_reported").?.bool);
        try std.testing.expectEqual(@as(i64, @intCast(FakeMachine.exhausted >> 20)), fields.get("commit_available_mib").?.integer);
        try std.testing.expectEqualStrings("resource_exhaustion", fields.get("cause").?.string);
        try std.testing.expectEqualStrings("environment", fields.get("origin").?.string);
    }
    // How it ended: by itself, for want of memory. Reaped once the sweep
    // finds nothing left using it.
    var waited: u64 = 0;
    while (reaps.snapshot().count == 0) : (waited += wait_tick_ms) {
        if (waited >= wait_limit_ms) return error.NeverReaped;
        owner.sweep();
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    const reap = reaps.snapshot();
    try std.testing.expectEqual(@as(usize, 1), reap.count);
    {
        const row = try recordedFields(reap);
        defer row.deinit();
        const fields = row.value.object;
        if (!fields.get("terminated_by_us").?.bool)
            try std.testing.expectEqual(@as(i64, @intFromEnum(execution_mode.Exit.resource_unavailable)), fields.get("exit_status").?.integer);
    }
    try std.testing.expectEqual(@as(usize, 1), deferrals.snapshot().count);

    // Deferred: every ask is answered at once, and none starts a process.
    const started = owner.started;
    for (0..50) |_| if (port.createSessionRoute(plainSessionOptions(root))) |_| return error.ProcessServed else |_| {};
    try std.testing.expectEqual(started, owner.started);
    try std.testing.expect(owner.takeLoss() == null);
    try std.testing.expectEqual(@as(usize, 0), resumptions.snapshot().count);

    // The machine has room again, and the next ask starts one. It runs out
    // of memory too and says so, but this time the machine had room by
    // every reading: that is not the machine's doing, and nothing waits.
    machine.available_bytes.store(FakeMachine.ordinary, .release);
    if (port.createSessionRoute(plainSessionOptions(root))) |_| return error.ProcessServed else |_| {}
    try std.testing.expectEqual(started + 1, owner.started);
    try std.testing.expectEqual(@as(usize, 1), resumptions.snapshot().count);
    {
        const row = try recordedFields(resumptions.snapshot());
        defer row.deinit();
        try std.testing.expectEqualStrings("recovered", row.value.object.get("reason").?.string);
    }
    const again = try waitForLoss(&owner);
    try std.testing.expectEqual(.unexpected, again.cause);
    try std.testing.expectEqual(@as(usize, 2), reports.snapshot().count);
    try std.testing.expectEqual(@as(usize, 1), deferrals.snapshot().count);
    try std.testing.expectEqual(execution_client.Owner.Status{ .availability = .available, .restart_available = false, .last_loss = .unexpected }, owner.status());
}

test "status and a restart answer while a start is under way" {
    // A start holds the spawn lock until its process has agreed on identity,
    // and the main thread asks for both, so neither may wait for that lock.
    // The gate holds a start there; were either to wait, the gate would give
    // way at its own limit and the start would be seen to finish first.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    const Gate = struct {
        entered: std.Io.Event = .unset,
        open: std.Io.Event = .unset,

        fn call(context: ?*anyopaque, _: *const std.atomic.Value(bool)) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.entered.set(io);
            self.open.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(wait_limit_ms), .clock = .awake } }) catch {};
        }
    };
    const Asking = struct {
        fn run(owner: *execution_client.Owner, root: []const u8, done: *std.atomic.Value(bool)) void {
            if (owner.runtimePort().createSessionRoute(plainSessionOptions(root))) |_| {} else |_| {}
            done.store(true, .release);
        }
    };
    var gate: Gate = .{};
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try owner.init(io, allocator, .{
        .identity = matching_identity,
        .message_limits = fixture_message_limits,
        .queue_limits = .{},
        .spawn = .{ .explicit = &.{ fixture, "--with-runtime", "--no-runtime" } },
        .wake = wake.notifier(),
        .after_start = .{ .context = &gate, .call_fn = Gate.call },
    });
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    var done: std.atomic.Value(bool) = .init(false);
    const asking = try std.Thread.spawn(.{}, Asking.run, .{ &owner, root, &done });
    gate.entered.waitUncancelable(io);
    const status = owner.status();
    const restarted = owner.restart();
    const answered_first = !done.load(.acquire);
    gate.open.set(io);
    asking.join();
    try std.testing.expect(answered_first);
    // The held process may already have been lost by then; one loss holds
    // nothing back either way.
    try std.testing.expectEqual(.available, status.availability);
    try std.testing.expect(!status.restart_available);
    try std.testing.expectEqual(execution_client.Owner.RestartOutcome.not_held, restarted);
    _ = try waitForLoss(&owner);
}

/// What `shared_sessions.zig` hands the owner, without its disk.
const SharedAnswer = struct {
    asked: usize = 0,

    fn settle(context: *anyopaque) ?execution_host.SharedSessions {
        const self: *SharedAnswer = @ptrCast(@alignCast(context));
        self.asked += 1;
        return .{ .given = "/home/u (work)/.metask/sessions", .closed = &.{ "/home/u (work)/.metask/sessions/**", "/moved/sessions/**" } };
    }
};

/// What a process said of why it went can be read after its loss is counted: a
/// request that finds it gone counts the loss too.
fn waitForRefusal(refusals: *EventRecorder, count: usize) !void {
    var waited: u64 = 0;
    while (refusals.snapshot().count < count) : (waited += wait_tick_ms) {
        if (waited >= wait_limit_ms) return error.RefusalNeverRead;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
}

test "a process that will not run with the shared sessions it was given says why and is not started again on its own" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    for ([_][]const []const u8{
        // As the window passes them: it runs.
        &.{ fixture, "--with-runtime" },
        // One pattern more than belongs to them: it does not.
        &.{ fixture, "--with-runtime", "--sessions-closed=/another/**" },
    }, [_]bool{ true, false }) |argv, runs| {
        var wake: Wake = .{};
        var clock: ManualClock = .{};
        var answer: SharedAnswer = .{};
        var refusals: EventRecorder = .{ .event = .@"execution.start_refused" };
        var owner: execution_client.Owner = undefined;
        try startOwner(&owner, &wake, argv, fixture_message_limits, null);
        owner.options.shared_sessions = .{ .context = &answer, .settle_fn = SharedAnswer.settle };
        owner.options.log_sink = log.testing.sink(&refusals, EventRecorder.collect);
        owner.options.restart_clock = clock.restartClock();
        defer owner.deinit();
        const port = owner.runtimePort();
        if (runs) {
            const route = try port.createSessionRoute(plainSessionOptions(root));
            try std.testing.expect(route.session.closeOutcome(.session_close) == .closed);
            try port.releaseClosedSession(route.session);
            try std.testing.expectEqual(@as(usize, 0), refusals.snapshot().count);
            continue;
        }
        const starts: DyingStarts = .{ .owner = &owner, .root = root };
        const refused: execution_client.Owner.Status = .{ .availability = .paused, .restart_available = true, .last_loss = .unexpected, .refusal = .shared_sessions_arguments };
        try starts.askAndLose();
        try waitForRefusal(&refusals, 1);
        try std.testing.expectEqual(@as(u32, 1), owner.started);
        try std.testing.expectEqual(refused, owner.status());
        const observed = refusals.snapshot();
        try std.testing.expectEqual(@as(usize, 1), observed.count);
        try std.testing.expectEqual(log.Level.@"error", observed.level);
        try std.testing.expect(std.mem.indexOf(u8, observed.fields.json(), "\"reason\":\"shared_sessions_arguments\"") != null);
        // However often and however much later something asks.
        clock.advance(24 * 60 * 60 * 1_000);
        try starts.askHeld(20);
        try std.testing.expectEqual(@as(u32, 1), owner.started);
        // Someone asking for it gets one more, given the same, and no other.
        try std.testing.expectEqual(execution_client.Owner.RestartOutcome.resumed, owner.restart());
        try std.testing.expect(owner.status().refusal == null);
        try starts.askAndLose();
        try waitForRefusal(&refusals, 2);
        try std.testing.expectEqual(@as(u32, 2), owner.started);
        try std.testing.expectEqual(refused, owner.status());
        try std.testing.expectEqual(@as(usize, 2), answer.asked);
    }
}

/// A process that refuses to start has gone, and nothing can be written to it,
/// before the window reads a word of it.
const GoneUnread = struct {
    /// How long the reader has not begun by then. Null: until `read`.
    late_ms: ?i64,
    read: std.Io.Event = .unset,
    /// It never came to that.
    still_writable: std.atomic.Value(bool) = .init(false),
    /// When it had, which is when the request goes on.
    since: ?std.Io.Timestamp = null,

    fn started(context: ?*anyopaque, lost: *const std.atomic.Value(bool)) void {
        const self: *GoneUnread = @ptrCast(@alignCast(context.?));
        self.untilUnwritable(lost);
        self.since = .now(io, .awake);
    }

    fn untilUnwritable(self: *GoneUnread, lost: *const std.atomic.Value(bool)) void {
        execution_client.TestSupport.untilUnwritable(lost, wait_limit_ms) catch self.still_writable.store(true, .release);
    }

    fn reading(context: ?*anyopaque, lost: *const std.atomic.Value(bool)) void {
        const self: *GoneUnread = @ptrCast(@alignCast(context.?));
        // Only once the request is there to find it gone.
        self.untilUnwritable(lost);
        if (self.late_ms) |ms|
            std.Io.sleep(io, .fromMilliseconds(ms), .awake) catch {}
        else
            self.read.waitUncancelable(io);
    }
};

test "a request that finds a process gone lets it be read why it went, and does not wait for one that cannot be read" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    // Long enough for the one to be read on any machine, and to be seen of the other.
    for ([_]?i64{ 100, null }, [_]u64{ wait_limit_ms, 300 }) |late_ms, last_words_ms| {
        errdefer std.debug.print("read after {?d} ms\n", .{late_ms});
        var wake: Wake = .{};
        var answer: SharedAnswer = .{};
        var gone: GoneUnread = .{ .late_ms = late_ms };
        var refusals: EventRecorder = .{ .event = .@"execution.start_refused" };
        var owner: execution_client.Owner = undefined;
        try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--sessions-closed=/another/**" }, fixture_message_limits, null);
        owner.options.shared_sessions = .{ .context = &answer, .settle_fn = SharedAnswer.settle };
        owner.options.log_sink = log.testing.sink(&refusals, EventRecorder.collect);
        owner.options.last_words_ms = last_words_ms;
        owner.options.after_start = .{ .context = &gone, .call_fn = GoneUnread.started };
        owner.options.before_reading = .{ .context = &gone, .call_fn = GoneUnread.reading };
        defer owner.deinit();
        defer gone.read.set(io);
        if (owner.runtimePort().createSessionRoute(plainSessionOptions(root))) |_| return error.ProcessServed else |_| {}
        const waited_ms = gone.since.?.durationTo(.now(io, .awake)).toMilliseconds();
        const status = owner.status();
        try std.testing.expect(!gone.still_writable.load(.acquire));
        try std.testing.expectEqual(.unexpected, status.last_loss.?);
        if (late_ms != null) {
            // Known by the time anyone is told that the process has gone.
            try std.testing.expectEqual(@as(@TypeOf(status.refusal), .shared_sessions_arguments), status.refusal);
            try std.testing.expectEqual(.paused, status.availability);
            continue;
        }
        try std.testing.expect(status.refusal == null);
        try std.testing.expect(waited_ms >= last_words_ms);
        try std.testing.expect(waited_ms < last_words_ms + wait_limit_ms);
        // Read after all, it still holds the next start back.
        gone.read.set(io);
        var waited: u64 = 0;
        while (refusals.snapshot().count == 0) : (waited += wait_tick_ms) {
            if (waited >= wait_limit_ms) return error.RefusalNeverRead;
            try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
        }
        try std.testing.expectEqual(.paused, owner.status().availability);
        try std.testing.expectEqual(@as(u32, 1), owner.started);
    }
}

test "a process slow to write its last frame does not go before the window has why it will not run" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    // Its writer is held inside another message until the window reads, and the
    // window reads once the process has gone, or has had time to go.
    const Late = struct {
        fn read(_: ?*anyopaque, lost: *const std.atomic.Value(bool)) void {
            execution_client.TestSupport.untilUnwritable(lost, 300) catch {};
        }
    };
    var wake: Wake = .{};
    var answer: SharedAnswer = .{};
    var refusals: EventRecorder = .{ .event = .@"execution.start_refused" };
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--sessions-closed=/another/**", "--slow-last-frame" }, fixture_message_limits, null);
    owner.options.shared_sessions = .{ .context = &answer, .settle_fn = SharedAnswer.settle };
    owner.options.log_sink = log.testing.sink(&refusals, EventRecorder.collect);
    owner.options.before_reading = .{ .context = null, .call_fn = Late.read };
    defer owner.deinit();
    if (owner.runtimePort().createSessionRoute(plainSessionOptions(root))) |_| return error.ProcessServed else |_| {}
    try waitForRefusal(&refusals, 1);
    const status = owner.status();
    try std.testing.expectEqual(@as(@TypeOf(status.refusal), .shared_sessions_arguments), status.refusal);
    try std.testing.expectEqual(.paused, status.availability);
    try std.testing.expectEqual(@as(u32, 1), owner.started);
}

const late_sessions: execution_host.SharedSessions = .{
    .given = "/home/u/.metask/sessions",
    .closed = &.{"/home/u/.metask/sessions/**"},
};

/// What the window changes together with the process, and who asks meanwhile.
const Taking = struct {
    owner: *execution_client.Owner,
    root: []const u8,
    adopted: u32 = 0,
    /// A Session asked for while the process is being replaced.
    during: ?std.Thread = null,
    during_done: std.atomic.Value(bool) = .init(false),
    during_process: std.atomic.Value(u32) = .init(0),
    asks_during: bool = false,

    fn adopt(context: *anyopaque) void {
        const self: *Taking = @ptrCast(@alignCast(context));
        self.adopted += 1;
        if (!self.asks_during) return;
        self.during = std.Thread.spawn(.{}, ask, .{self}) catch return;
        // Long enough for it to be opened, were it not kept waiting.
        std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
        if (self.during_done.load(.acquire)) self.during_process.store(0, .release);
    }

    fn ask(self: *Taking) void {
        const number = openAndClose(self.owner, self.root) catch 0;
        self.during_process.store(number, .release);
        self.during_done.store(true, .release);
    }

    fn take(self: *Taking) execution_client.Owner.Taken {
        return self.owner.takePrepared(self, adopt);
    }
};

/// Opens a Session and closes it; the number of the process it was in.
fn openAndClose(owner: *execution_client.Owner, root: []const u8) !u32 {
    const port = owner.runtimePort();
    const route = try port.createSessionRoute(plainSessionOptions(root));
    const number = execution_client.processNumberForSession(route.id).?;
    if (route.session.closeOutcome(.session_close) != .closed) return error.SessionNotClosed;
    try port.releaseClosedSession(route.session);
    return number;
}

test "another process takes the place of an idle one, and nothing is lost with it" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var wake: Wake = .{};
    var losses: EventRecorder = .{ .event = .@"execution.lost" };
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime" }, fixture_message_limits, null);
    owner.options.log_sink = log.testing.sink(&losses, EventRecorder.collect);
    defer owner.deinit();
    const port = owner.runtimePort();
    var taking: Taking = .{ .owner = &owner, .root = root, .asks_during = true };
    // There is none to take yet.
    try std.testing.expectEqual(.gone, taking.take());

    const open = try port.createSessionRoute(plainSessionOptions(root));
    try std.testing.expectEqual(@as(?u32, 1), owner.currentProcess());
    try std.testing.expect(owner.prepare(late_sessions));
    // Beside the first, which stays the one in use for as long as a Session
    // lives there.
    try std.testing.expectEqual(@as(?u32, 1), owner.currentProcess());
    try std.testing.expect(owner.occupied());
    try std.testing.expectEqual(.occupied, taking.take());
    try std.testing.expectEqual(@as(u32, 0), taking.adopted);
    try std.testing.expect(open.session.closeOutcome(.session_close) == .closed);
    try port.releaseClosedSession(open.session);
    owner.sweep();
    try std.testing.expect(!owner.occupied());

    try std.testing.expectEqual(.taken, taking.take());
    // Whoever asked while it was replaced waited, and was given the new one.
    taking.during.?.join();
    try std.testing.expectEqual(@as(u32, 2), taking.during_process.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), taking.adopted);
    try std.testing.expectEqual(@as(?u32, 2), owner.currentProcess());
    try std.testing.expectEqual(@as(u32, 2), try openAndClose(&owner, root));
    // The first is not a loss: nothing was in it and nothing is held back.
    try std.testing.expect(owner.takeLoss() == null);
    try std.testing.expectEqual(execution_client.Owner.Status{ .availability = .available, .restart_available = false, .last_loss = null }, owner.status());
    try std.testing.expectEqual(@as(usize, 1), losses.snapshot().count);
    try std.testing.expectEqual(log.Level.info, losses.snapshot().level);
    try std.testing.expectEqual(.gone, taking.take());
}

test "a process that will not run with a directory that came late changes nothing" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var wake: Wake = .{};
    var refusals: EventRecorder = .{ .event = .@"execution.start_refused" };
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime" }, fixture_message_limits, null);
    owner.options.log_sink = log.testing.sink(&refusals, EventRecorder.collect);
    defer owner.deinit();
    const port = owner.runtimePort();
    const open = try port.createSessionRoute(plainSessionOptions(root));
    var taking: Taking = .{ .owner = &owner, .root = root };
    for (1..4) |count| {
        try std.testing.expect(!owner.prepare(.{ .given = late_sessions.given, .closed = &.{""} }));
        try std.testing.expectEqual(count, refusals.snapshot().count);
        try std.testing.expectEqual(.gone, taking.take());
    }
    // Starts are not paused, and what is open goes on.
    try std.testing.expect(owner.takeLoss() == null);
    try std.testing.expectEqual(execution_client.Owner.Status{ .availability = .available, .restart_available = false, .last_loss = null }, owner.status());
    try std.testing.expectEqual(@as(?u32, 1), owner.currentProcess());
    try std.testing.expect(open.session.closeOutcome(.session_close) == .closed);
    try port.releaseClosedSession(open.session);
    try std.testing.expectEqual(@as(u32, 1), try openAndClose(&owner, root));
    try std.testing.expectEqual(@as(u32, 0), taking.adopted);
}

test "Sessions asked for while another process takes over are opened, each in the process of its time" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const Asking = struct {
        owner: *execution_client.Owner,
        root: []const u8,
        stop: *std.atomic.Value(bool),
        opened: std.atomic.Value(u32) = .init(0),
        failure: ?anyerror = null,
        backwards: bool = false,

        /// The fixture's Core keeps a place for every Session it ever made, and
        /// has 128 in a process: two of these and the test itself fit.
        const most_in_one = 50;

        fn run(self: *@This()) void {
            var last: u32 = 0;
            var here: u32 = 0;
            while (!self.stop.load(.acquire)) {
                // Now and then nobody has one open, as in the application.
                std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
                if (here == most_in_one and self.owner.currentProcess() == last) continue;
                const number = openAndClose(self.owner, self.root) catch |err| {
                    self.failure = err;
                    return;
                };
                if (number < last) self.backwards = true;
                here = if (number == last) here + 1 else 1;
                last = number;
                _ = self.opened.fetchAdd(1, .acq_rel);
            }
        }
    };
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime" }, fixture_message_limits, null);
    defer owner.deinit();
    var taking: Taking = .{ .owner = &owner, .root = root };
    // The process to be replaced is the first.
    try std.testing.expectEqual(@as(u32, 1), try openAndClose(&owner, root));
    var stop: std.atomic.Value(bool) = .init(false);
    var asking: [2]Asking = @splat(.{ .owner = &owner, .root = root, .stop = &stop });
    var threads: [asking.len]std.Thread = undefined;
    const prepared = owner.prepare(late_sessions);
    for (&threads, &asking) |*thread, *each| thread.* = try std.Thread.spawn(.{}, Asking.run, .{each});
    var waited: u64 = 0;
    while (asking[0].opened.load(.acquire) == 0 and waited < wait_limit_ms) : (waited += 1)
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    waited = 0;
    var taken = false;
    while (prepared and !taken and waited < wait_limit_ms) switch (taking.take()) {
        .taken => taken = true,
        .occupied, .underway => {
            owner.sweep();
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            waited += 1;
        },
        .stale, .gone => break,
    };
    // Some more in the new one.
    const before = asking[0].opened.load(.acquire);
    waited = 0;
    while (taken and asking[0].failure == null and asking[0].opened.load(.acquire) < before + 3 and waited < wait_limit_ms) : (waited += 1)
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    stop.store(true, .release);
    for (threads) |thread| thread.join();
    try std.testing.expect(prepared);
    for (&asking) |*each| {
        if (each.failure) |failure| {
            std.debug.print("after {d} Sessions: {t}, taken {}\n", .{ each.opened.load(.acquire), failure, taken });
            return failure;
        }
        try std.testing.expect(!each.backwards);
    }
    try std.testing.expect(taken);
    try std.testing.expectEqual(@as(u32, 2), try openAndClose(&owner, root));
}

test "a process prepared before the MCP servers changed is not used" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var recorder: RecordingTransport = .{};
    defer recorder.deinit();
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime" }, fixture_message_limits, null);
    defer owner.deinit();
    const port = owner.runtimePort();
    var taking: Taking = .{ .owner = &owner, .root = "" };
    try std.testing.expect(owner.prepare(late_sessions));

    var transport_owner = recorder.owner();
    var additions = try agent.McpRuntimeInput.init(allocator, 1, &.{.{
        .id = "fixture-server",
        .transport_owner = &transport_owner,
        .secrets = &.{},
        .transport = .stdio,
        .namespace = "fixture",
        .client_name = "MetaWork",
        .client_version = "1",
        .timeout_ms = 1_000,
        .configuration_fingerprint = @splat(1),
        .allowed_tools = &.{"echo"},
    }});
    defer additions.deinit();
    var membership = try port.prepareMcpMembership(1, &additions, &.{"fixture-server"});
    defer membership.deinit();
    try std.testing.expectEqual(agent.McpConfigurationApplyOutcome.applied, try port.applyMcpConfiguration(&membership));
    try std.testing.expectEqual(.stale, taking.take());
    owner.discardPrepared();
    owner.sweep();
    // One prepared since has them.
    try std.testing.expect(owner.prepare(late_sessions));
    try std.testing.expectEqual(.taken, taking.take());
    try std.testing.expectEqual(@as(?u32, 3), owner.currentProcess());
}

test "a deferral ends at its cap while the machine stays low" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var clock: ManualClock = .{};
    var machine: FakeMachine = .{};
    machine.available_bytes.store(FakeMachine.exhausted, .release);
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--refuse-memory-after-open" }, fixture_message_limits, null);
    owner.options.restart_clock = clock.restartClock();
    owner.options.headroom = machine.source();
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const port = owner.runtimePort();

    if (port.createSessionRoute(plainSessionOptions(root))) |_| return error.ProcessServed else |_| {}
    try std.testing.expectEqual(.resource_exhaustion, (try waitForLoss(&owner)).cause);
    const started = owner.started;
    clock.advance(29_999);
    if (port.createSessionRoute(plainSessionOptions(root))) |_| return error.ProcessServed else |_| {}
    try std.testing.expectEqual(started, owner.started);
    clock.advance(1);
    if (port.createSessionRoute(plainSessionOptions(root))) |_| return error.ProcessServed else |_| {}
    try std.testing.expectEqual(started + 1, owner.started);
    _ = try waitForLoss(&owner);
}

// ---------------------------------------------------------------------------
// Skills over the link
// ---------------------------------------------------------------------------

fn skillSessionOptions(root: []const u8, lease: *agent.CatalogLease, grants: []const []const u8) agent.SessionOpenOptions {
    return .{
        .task_id = 1,
        .binding_epoch = 1,
        .model_binding = .{
            .target = .{
                .provider_id = "fixture-provider",
                .protocol = .anthropic_messages,
                .base_url = "",
                .model = "fixture-model",
            },
            .credential = "fixture-secret",
        },
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{ .canonical_root = root, .trust = .explicitly_trusted },
        .canonical_user_home = root,
        .workspace_epoch = "skills-over-the-link",
        .skill_catalog = lease,
        .skill_policy = .{ .granted_skill_ids = grants },
    };
}

/// Counts what the UI half's source lifetime is asked, as Product's pins an
/// Office version.
const SourcePin = struct {
    held: std.atomic.Value(i32) = .init(0),

    fn lifetime(self: *SourcePin) agent.CatalogSourceLifetime {
        return .{ .context = self, .retain_fn = retain, .release_fn = release };
    }

    fn retain(context: *anyopaque) bool {
        const self: *SourcePin = @ptrCast(@alignCast(context));
        _ = self.held.fetchAdd(1, .acq_rel);
        return true;
    }

    fn release(context: *anyopaque) void {
        const self: *SourcePin = @ptrCast(@alignCast(context));
        _ = self.held.fetchSub(1, .acq_rel);
    }
};

test "a skill catalog stays in the execution process, and a Session bound with it is bound again after the process is gone" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var pin: SourcePin = .{};
    {
        var wake: Wake = .{};
        var owner: execution_client.Owner = undefined;
        try startOwner(&owner, &wake, &.{ fixture, "--with-runtime" }, fixture_message_limits, null);
        defer owner.deinit();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
        defer allocator.free(root);
        const port = owner.runtimePort();

        var acquisition = try port.querySkillCatalog(.{
            .canonical_user_home = root,
            .target = .{ .workspace = .{ .canonical_root = root, .epoch = "skills-over-the-link" } },
            .source_lifetime = pin.lifetime(),
        });
        defer acquisition.deinitProjection();
        try std.testing.expectEqual(@as(usize, 1), acquisition.projection.skills.len);
        const grants = [_][]const u8{lifecycle.fixture_skill_id};
        // The pin is this half's, held for as long as the lease is referred to.
        try std.testing.expectEqual(@as(i32, 1), pin.held.load(.acquire));

        const route = try port.createSessionRoute(skillSessionOptions(root, acquisition.lease, &grants));
        try std.testing.expect(route.session.skillPolicyMatches(acquisition.lease, .{ .granted_skill_ids = &grants }));

        // A capture is the lease the Session was bound with and its grants,
        // and narrowing, cloning and borrowing it happen here.
        var captured = try route.session.captureRestoreInputs();
        const borrow = port.borrowSkillRestoreInputs(captured.skill.?).?;
        try std.testing.expectEqual(acquisition.lease, borrow.catalog);
        try std.testing.expectEqualStrings(lifecycle.fixture_skill_id, borrow.policy.granted_skill_ids[0]);
        const narrowed = try port.narrowSkillRestoreInputs(captured.skill.?, .{});
        try std.testing.expectEqual(@as(usize, 0), port.borrowSkillRestoreInputs(narrowed).?.policy.granted_skill_ids.len);
        try port.releaseSkillRestoreInputs(narrowed);
        const kept = try port.cloneSkillRestoreInputs(captured.skill.?);
        try captured.release();

        try std.testing.expect(route.session.closeOutcome(.session_close) == .closed);
        try port.releaseClosedSession(route.session);

        // The process goes, and its catalog with it.
        execution_client.TestSupport.killCurrent(&owner);
        var waited: u64 = 0;
        while (owner.takeLoss() == null) : (waited += wait_tick_ms) {
            if (waited >= wait_limit_ms) return error.LossNeverReported;
            try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
        }
        owner.sweep();

        // What a restore does with its capture: open with the borrowed lease
        // and grants. The lease is acquired again in the new process, as the
        // same catalog.
        const kept_borrow = port.borrowSkillRestoreInputs(kept).?;
        const reopened = try port.createSessionRoute(skillSessionOptions(root, kept_borrow.catalog, kept_borrow.policy.granted_skill_ids));
        try std.testing.expect(owner.currentProcess() != null);
        try std.testing.expect(reopened.session.skillPolicyMatches(acquisition.lease, .{ .granted_skill_ids = &grants }));
        try std.testing.expect(reopened.session.closeOutcome(.session_close) == .closed);
        try port.releaseClosedSession(reopened.session);
        try port.releaseSkillRestoreInputs(kept);

        try std.testing.expectEqual(@as(i32, 1), pin.held.load(.acquire));
        try port.releaseSkillCatalog(acquisition.lease);
    }
    // Nothing refers to the lease any more, here or there.
    try std.testing.expectEqual(@as(i32, 0), pin.held.load(.acquire));
}

// ---------------------------------------------------------------------------
// File delivery and media over the link
// ---------------------------------------------------------------------------

/// The Host's effects for one Run, recording what reaches them.
const RecordingEffects = struct {
    mutex: std.Io.Mutex = .init,
    inspected: [64]u8 = undefined,
    inspected_len: usize = 0,
    sensitive_headers: u32 = 0,
    /// The bound the execution half gave its image request.
    request_bound: ?u32 = null,
    image_bytes: [32]u8 = undefined,
    image_len: usize = 0,
    video_bytes: [32]u8 = undefined,
    video_len: usize = 0,
    video_left: bool = false,
    report: [1024]u8 = undefined,
    report_len: usize = 0,

    fn of(context: ?*anyopaque) *RecordingEffects {
        return @ptrCast(@alignCast(context.?));
    }

    fn readOffice(_: *anyopaque, _: std.mem.Allocator, _: agent.read_office.Arguments, _: *const std.atomic.Value(bool)) agent.read_office.Outcome {
        return .{ .failed = .unavailable };
    }

    fn inspect(context: *anyopaque, path: []const u8, _: *const std.atomic.Value(bool)) agent.FileDeliveryInspection {
        const self = of(context);
        @memcpy(self.inspected[0..path.len], path);
        self.inspected_len = path.len;
        return .{ .verified = .{ .size_bytes = 42, .sha256 = @splat(1), .kind = .file, .modified_ns = 0 } };
    }

    fn readVision(_: *anyopaque, a: std.mem.Allocator, path: []const u8, _: *const agent.CompletionCancellation) agent.view_image.Read {
        if (!std.mem.eql(u8, path, "shot.png")) return .{ .failed = .path_denied };
        return .{ .image = .{ .format = .jpeg, .bytes = a.dupe(u8, "\xff\xd8\xff") catch return .{ .failed = .{ .size_limit = .resource } } } };
    }

    fn readCredential(_: *anyopaque, buffer: []u8) ?usize {
        const key = "renewed-key";
        @memcpy(buffer[0..key.len], key);
        return key.len;
    }

    fn perform(
        context: ?*anyopaque,
        request: agent.CompletionHttpRequest,
        _: *const agent.ImageGenerationCancellation,
        buffer: []u8,
    ) agent.CompletionTransportError!agent.CompletionTransportResponse {
        const self = of(context);
        for (request.headers) |header| if (header.sensitive) {
            self.sensitive_headers += 1;
        };
        if (std.mem.endsWith(u8, request.url, "/report")) {
            @memcpy(self.report[0..request.body.len], request.body);
            self.report_len = request.body.len;
            return .{ .status = 204, .body = buffer[0..0] };
        }
        if (request.stream) |receiver| {
            var reader = std.Io.Reader.fixed("MP4BYTES");
            receiver.receive_fn(receiver.context, "video/mp4", 8, &reader);
            return .{ .status = 200, .body = buffer[0..0] };
        }
        self.request_bound = request.total_timeout_ms;
        const body = "{\"ok\":1}";
        @memcpy(buffer[0..body.len], body);
        return .{ .status = 200, .body = buffer[0..body.len] };
    }

    fn commitImage(context: *anyopaque, bytes: []const u8, format: agent.ImageGenerationFormat, _: *const agent.ImageGenerationCancellation) agent.ImageGenerationOutputResult {
        const self = of(context);
        @memcpy(self.image_bytes[0..bytes.len], bytes);
        self.image_len = bytes.len;
        return .{ .saved = agent.ImageGenerationReceipt.init("images/a.png", bytes.len, format) catch unreachable };
    }

    fn commitVideo(context: *anyopaque, id: *const agent.MediaJobId, file: ?*std.Io.Reader, _: ?u64, _: *const agent.ImageGenerationCancellation) agent.MediaJobOutcome {
        const self = of(context);
        std.debug.assert(std.mem.eql(u8, id.view(), "vid_1"));
        const reader = file orelse return .{ .failed = .unavailable };
        self.video_len = reader.readSliceShort(&self.video_bytes) catch 0;
        return .{ .saved = agent.MediaJobReceipt.init("videos/a.mp4", 1024) catch unreachable };
    }

    fn leaveVideo(context: *anyopaque, id: *const agent.MediaJobId, left: agent.MediaJobLeft) void {
        std.debug.assert(std.mem.eql(u8, id.view(), "vid_1"));
        of(context).video_left = left == .unanswered;
    }
};

test "a Run's file delivery, image and video effects stay with the Host and are reached by calling back" {
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--exercise-effects" }, fixture_message_limits, null);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const port = owner.runtimePort();
    const route = try port.createSessionRoute(.{
        .task_id = 1,
        .binding_epoch = 1,
        .model_binding = .{
            .target = .{
                .provider_id = "fixture-provider",
                .protocol = .anthropic_messages,
                .base_url = "",
                .model = "fixture-model",
            },
            .credential = "fixture-secret",
        },
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{ .canonical_root = root, .trust = .explicitly_trusted },
        .canonical_user_home = root,
        .workspace_epoch = "",
    });

    var effects: RecordingEffects = .{};
    const reader: agent.ImageGenerationCredentialReader = .{ .context = &effects, .read_fn = RecordingEffects.readCredential };
    const transport: agent.CompletionTransport = .{ .context = &effects, .perform_fn = RecordingEffects.perform };
    const prepared = route.session.prepareRunWithReaders(.{ .text = "hello" }, .{
        .binding = .{
            .endpoint = "https://media.example.test/v1/images/generations",
            .source = "fixture-source",
            .model = "fixture-image",
            .credential = "first-key",
            .credential_reader = reader,
            .output = .{ .context = &effects, .commit_fn = RecordingEffects.commitImage },
        },
        .transport = transport,
    }, .{ .context = &effects, .inspect_fn = RecordingEffects.inspect }, null, .{
        .endpoint = "https://media.example.test/v1/videos",
        .source = "fixture-source",
        .model = "fixture-video",
        .credential = reader,
        .transport = transport,
        .output = .{ .context = &effects, .commit_fn = RecordingEffects.commitVideo, .leave_fn = RecordingEffects.leaveVideo },
    }, .{
        .context = &effects,
        .read_fn = RecordingEffects.readVision,
        .credential = reader,
        .transport = transport,
        .can_disable_reasoning = true,
        .target = .{ .provider_id = "fixture-source", .protocol = .anthropic_messages, .model = "vision", .base_url = "https://media.example.test/v1/messages" },
    }, .{ .context = &effects, .read_fn = RecordingEffects.readOffice });

    const run_id = prepared catch |err| {
        std.debug.print("prepare: {s}\n", .{@errorName(err)});
        return err;
    };
    // Cancelled, the fixture's execution half uses each effect first.
    try route.session.cancelPreparedRun(run_id);

    // What the execution half got back from each effect, as it reported it.
    try std.testing.expectEqualStrings(
        "vision=vision:true:jpeg:ffd8ff;inspect=verified:42;image_credential=renewed-key;image_http=200:{\"ok\":1};image_saved=images/a.png;" ++
            "video_credential=renewed-key;video_stream=MP4BYTES;video_saved=videos/a.mp4:1024;video_failed=unavailable;",
        effects.report[0..effects.report_len],
    );
    // And what reached the Host's.
    try std.testing.expectEqualStrings("out/report.txt", effects.inspected[0..effects.inspected_len]);
    try std.testing.expectEqualStrings("PNGBYTES", effects.image_bytes[0..effects.image_len]);
    try std.testing.expectEqualStrings("MP4BYTES", effects.video_bytes[0..effects.video_len]);
    try std.testing.expect(effects.video_left);
    try std.testing.expectEqual(@as(u32, 1), effects.sensitive_headers);
    try std.testing.expectEqual(@as(?u32, 30_000), effects.request_bound);

    try std.testing.expect(route.session.closeOutcome(.session_close) == .closed);
    try port.releaseClosedSession(route.session);
}

test "an execution process that faults in a Run leaves a record of its own, which the window reports when it loses it" {
    // The window passes its data root; the execution process installs fault
    // capture there under its own role and file, and names the Runs it is
    // executing. A Run that traps on the worker executing it must therefore
    // leave a record naming that process and that Task, and the window, on
    // losing the process, must find it and report it.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var root_dir = std.testing.tmpDir(.{});
    defer root_dir.cleanup();
    const root = try root_dir.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const faults = try std.fs.path.join(allocator, &.{ root, "faults" });
    defer allocator.free(faults);

    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try owner.init(io, allocator, .{
        .identity = matching_identity,
        .message_limits = fixture_message_limits,
        .queue_limits = .{},
        .spawn = .{ .explicit = &.{ fixture, "--with-runtime", "--crash-in-run" } },
        .wake = wake.notifier(),
        .data_root = root,
    });
    defer owner.deinit();
    {
        var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), product_limits, lifecycle.productControlConfiguration());
        defer control.deinit();
        const task_id = try createRunningTask(&control, "Say something short");

        var lost: ?execution_client.RouteRange = null;
        var waited: u64 = 0;
        while (lost == null) : (waited += wait_tick_ms) {
            if (waited >= wait_limit_ms) {
                printSnapshot(&control);
                return error.ProcessNeverLost;
            }
            try control.drainAgentEvents();
            if (owner.takeLoss()) |range| {
                lost = range;
                control.abandonSessionsInRouteRange(range.first, range.end, switch (range.cause) {
                    .resource_exhaustion => .resource_exhaustion,
                    .unexpected => .unexpected,
                });
                control.expireMcpCatalog();
                control.expireSkillCatalogs();
            }
            control.syncLifecycle();
            owner.sweep();
            try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
        }
        try waitSnapshot(&control, &owner, "\"outcome\":\"interrupted\"");
        const range = lost.?;
        try std.testing.expect(range.process_id != 0);

        // The process's own record, under its own role.
        var record_storage: [fault.record_bytes]u8 = undefined;
        const record = fault.readRoleRecord(io, faults, .execution, &record_storage) orelse
            return error.NoExecutionRecord;
        try std.testing.expectEqual(fault.Role.execution, record.role);
        try std.testing.expectEqual(range.process_id, record.pid);
        try std.testing.expect(record.process_started_at_unix_ms >= range.spawned_unix_ms);
        try std.testing.expect(record.fault != null);
        try std.testing.expectEqualStrings(matching_identity.version, record.version());
        var interrupted_storage: [fault.breadcrumb_capacity]fault.Breadcrumb = undefined;
        const interrupted = record.interruptedRuns(&interrupted_storage);
        try std.testing.expectEqual(@as(usize, 1), interrupted.len);
        try std.testing.expectEqual(task_id, interrupted[0].task_id);
        try std.testing.expectEqual(record.fault.?.thread_id, interrupted[0].thread_id);

        // The window's record is the window's: the execution process never
        // wrote to it.
        try std.testing.expectError(
            error.FileNotFound,
            root_dir.dir.access(io, "faults/" ++ fault.record_file_name, .{}),
        );

        // Reported for the process lost, and only for it: another id, or a
        // process spawned after this record was written, finds nothing.
        var summary_storage: [8 * 1024]u8 = undefined;
        try std.testing.expect(fault.reportExecutionLoss(io, faults, range.process_id +% 1, range.spawned_unix_ms, &summary_storage) == null);
        try std.testing.expect(fault.reportExecutionLoss(io, faults, range.process_id, record.process_started_at_unix_ms + 1, &summary_storage) == null);
        const loss = fault.reportExecutionLoss(io, faults, range.process_id, range.spawned_unix_ms, &summary_storage) orelse return error.LossNotReported;
        try std.testing.expectEqual(record.fault.?.kind, loss.fault.kind);
        const summary = loss.summary;
        try std.testing.expect(std.mem.startsWith(u8, summary, "The execution process ended with a fault."));
        var task_text: [32]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, summary, try std.fmt.bufPrint(&task_text, "Task {d} Run", .{task_id})) != null);
        const written = try root_dir.dir.readFileAlloc(
            io,
            "faults/" ++ fault.execution_report_file_name,
            allocator,
            .limited(16 * 1024),
        );
        defer allocator.free(written);
        try std.testing.expectEqualStrings(summary, written);
    }
}

fn plainSessionOptions(root: []const u8) agent.SessionOpenOptions {
    return .{
        .task_id = 1,
        .binding_epoch = 1,
        .model_binding = .{
            .target = .{
                .provider_id = "fixture-provider",
                .protocol = .anthropic_messages,
                .base_url = "",
                .model = "fixture-model",
            },
            .credential = "fixture-secret",
        },
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{ .canonical_root = root, .trust = .explicitly_trusted },
        .canonical_user_home = root,
        .workspace_epoch = "",
    };
}

test "a process lost before it is published is never handed out, and the next ask starts another" {
    // The fixture agrees on identity and ends at once. The hook holds each
    // start until the reader has seen that, which is the order in which a
    // lost process used to be published and then handed out until restart.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    const Hold = struct {
        fn call(_: ?*anyopaque, lost: *const std.atomic.Value(bool)) void {
            var waited: u64 = 0;
            while (!lost.load(.acquire) and waited < wait_limit_ms) : (waited += 1)
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
    };
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try owner.init(io, allocator, .{
        .identity = matching_identity,
        .message_limits = fixture_message_limits,
        .queue_limits = .{},
        .spawn = .{ .explicit = &.{ fixture, "--with-runtime", "--no-runtime" } },
        .wake = wake.notifier(),
        .after_start = .{ .context = null, .call_fn = Hold.call },
    });
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const port = owner.runtimePort();

    if (port.createSessionRoute(plainSessionOptions(root))) |_| return error.ProcessServed else |_| {}
    try std.testing.expectEqual(@as(u32, 1), owner.started);
    // Not published at all: `currentProcess` would hide a lost one.
    try std.testing.expect(owner.current == null);
    // Asked again, a new process is started rather than the lost one used.
    if (port.createSessionRoute(plainSessionOptions(root))) |_| return error.ProcessServed else |_| {}
    try std.testing.expectEqual(@as(u32, 2), owner.started);
    try std.testing.expect(owner.currentProcess() == null);
}

/// Image effects whose commit outlasts the loss of the process that asked
/// for it: it waits for its cancellation, then takes a while to end, as a
/// write already under way does.
const LingeringCommit = struct {
    entered: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    returned: std.atomic.Value(bool) = .init(false),

    fn of(context: ?*anyopaque) *LingeringCommit {
        return @ptrCast(@alignCast(context.?));
    }

    fn readCredential(_: *anyopaque, buffer: []u8) ?usize {
        const key = "renewed-key";
        @memcpy(buffer[0..key.len], key);
        return key.len;
    }

    fn perform(
        _: ?*anyopaque,
        _: agent.CompletionHttpRequest,
        _: *const agent.ImageGenerationCancellation,
        buffer: []u8,
    ) agent.CompletionTransportError!agent.CompletionTransportResponse {
        const body = "{\"ok\":1}";
        @memcpy(buffer[0..body.len], body);
        return .{ .status = 200, .body = buffer[0..body.len] };
    }

    fn commitImage(context: *anyopaque, bytes: []const u8, format: agent.ImageGenerationFormat, cancellation: *const agent.ImageGenerationCancellation) agent.ImageGenerationOutputResult {
        const self = of(context);
        self.entered.store(true, .release);
        var waited: u64 = 0;
        while (!cancellation.isRequested() and waited < wait_limit_ms) : (waited += 1)
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        self.cancelled.store(cancellation.isRequested(), .release);
        std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};
        self.returned.store(true, .release);
        return .{ .saved = agent.ImageGenerationReceipt.init("images/a.png", bytes.len, format) catch unreachable };
    }
};

test "a Run's effects are released only after the callbacks using them return, when its process is lost" {
    // Product releases a Run's effects as soon as the Run is over. Over the
    // link a lost process ends the Run at once, while the window may still
    // be inside one of those effects on a callback thread.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try startOwner(&owner, &wake, &.{ fixture, "--with-runtime", "--exercise-effects" }, fixture_message_limits, null);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const port = owner.runtimePort();
    const route = try port.createSessionRoute(plainSessionOptions(root));

    var effects: LingeringCommit = .{};
    const run_id = try route.session.prepareRunWithTools(.{ .text = "hello" }, .{
        .binding = .{
            .endpoint = "https://media.example.test/v1/images/generations",
            .source = "fixture-source",
            .model = "fixture-image",
            .credential = "first-key",
            .credential_reader = .{ .context = &effects, .read_fn = LingeringCommit.readCredential },
            .output = .{ .context = &effects, .commit_fn = LingeringCommit.commitImage },
        },
        .transport = .{ .context = &effects, .perform_fn = LingeringCommit.perform },
    }, null, null, null);

    // Cancelled, the fixture's execution half uses the image effect first,
    // and the commit is still going when the process is lost.
    const Cancel = struct {
        effects_returned_first: bool = false,
        fn run(self: *@This(), session: agent.SessionPort, id: u64, lingering: *LingeringCommit) void {
            session.cancelPreparedRun(id) catch {};
            self.effects_returned_first = lingering.returned.load(.acquire);
        }
    };
    var cancel: Cancel = .{};
    const thread = try std.Thread.spawn(.{}, Cancel.run, .{ &cancel, route.session, run_id, &effects });
    var waited: u64 = 0;
    while (!effects.entered.load(.acquire)) : (waited += wait_tick_ms) {
        if (waited >= wait_limit_ms) return error.CommitNeverEntered;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    execution_client.TestSupport.killCurrent(&owner);
    thread.join();
    // The loss asked the effect to stop, and the Run's end waited for it.
    try std.testing.expect(effects.cancelled.load(.acquire));
    try std.testing.expect(cancel.effects_returned_first);

    _ = route.session.closeOutcome(.session_close);
    port.releaseClosedSession(route.session) catch {};
}

/// A process outside the Owner's reach, by id: the grandchild below.
const ForeignProcess = struct {
    const windows = std.os.windows;
    extern "kernel32" fn OpenProcess(access: windows.DWORD, inherit: windows.BOOL, pid: windows.DWORD) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn TerminateProcess(process: windows.HANDLE, code: windows.UINT) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetExitCodeProcess(process: windows.HANDLE, code: *windows.DWORD) callconv(.winapi) windows.BOOL;
    const process_terminate: windows.DWORD = 0x0001;
    const process_query_limited_information: windows.DWORD = 0x1000;
    const still_active: windows.DWORD = 259;

    fn alive(pid: u32) bool {
        if (builtin.os.tag != .windows) {
            std.posix.kill(@intCast(pid), @enumFromInt(0)) catch return false;
            return true;
        }
        const handle = OpenProcess(process_query_limited_information, .FALSE, pid) orelse return false;
        defer windows.CloseHandle(handle);
        var code: windows.DWORD = 0;
        if (GetExitCodeProcess(handle, &code) == .FALSE) return false;
        return code == still_active;
    }

    fn end(pid: u32) void {
        if (builtin.os.tag != .windows) {
            std.posix.kill(@intCast(pid), .KILL) catch {};
            return;
        }
        const handle = OpenProcess(process_terminate, .FALSE, pid) orelse return;
        defer windows.CloseHandle(handle);
        _ = TerminateProcess(handle, 1);
    }
};

test "a process the execution process starts does not hold the link once that process is gone" {
    // The fixture starts a long-lived grandchild with its standard handles
    // inherited, as AgentCore starts a tool. Ending the execution process must
    // still end the link: the liveness deadline here is a minute, so only the
    // end of the stream can report the loss in time, and the generation can
    // only be collected once its reader has seen that end.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const pid_path = try std.fs.path.join(allocator, &.{ root, "grandchild.pid" });
    defer allocator.free(pid_path);
    const flag = try std.mem.concat(allocator, u8, &.{ "--spawn-grandchild=", pid_path });
    defer allocator.free(flag);

    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try owner.init(io, allocator, .{
        .identity = matching_identity,
        .message_limits = fixture_message_limits,
        .queue_limits = .{},
        .spawn = .{ .explicit = &.{ fixture, "--with-runtime", flag } },
        .wake = wake.notifier(),
        .heartbeat_deadline_ms = 60_000,
    });
    defer owner.deinit();
    const port = owner.runtimePort();
    _ = port.restoreAdmission(null);
    const route = try port.createSessionRoute(plainSessionOptions(root));

    var pid_text: [32]u8 = undefined;
    var waited: u64 = 0;
    const grandchild: u32 = while (true) : (waited += wait_tick_ms) {
        if (tmp.dir.readFile(io, "grandchild.pid", &pid_text)) |text| {
            if (text.len != 0) break try std.fmt.parseInt(u32, text, 10);
        } else |_| {}
        if (waited >= wait_limit_ms) return error.GrandchildNeverStarted;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    };
    // Registered after the Owner's deinit, so it runs first: should the link
    // still be held, the Owner's stop would otherwise wait on it.
    defer ForeignProcess.end(grandchild);
    try std.testing.expect(ForeignProcess.alive(grandchild));

    execution_client.TestSupport.killCurrent(&owner);
    waited = 0;
    while (owner.takeLoss() == null) : (waited += wait_tick_ms) {
        if (waited >= 5_000) return error.EndOfStreamNeverSeen;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    _ = route.session.closeOutcome(.session_close);
    port.releaseClosedSession(route.session) catch {};
    waited = 0;
    while (owner.generations.items.len != 0) : (waited += wait_tick_ms) {
        owner.sweep();
        if (waited >= wait_limit_ms) return error.GenerationNeverCollected;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    // And all of it with the grandchild still running.
    try std.testing.expect(ForeignProcess.alive(grandchild));
}

test "a process stuck before it agrees on identity is ended within the deadline, and the ask answered" {
    // The start holds the spawn lock: without a bound on the exchange, every
    // later ask, and the Owner's shutdown at exit, would wait with it. The
    // fixture's own hang ends after eight seconds, so without a bound it
    // agrees after all and serves the ask.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try owner.init(io, allocator, .{
        .identity = matching_identity,
        .message_limits = fixture_message_limits,
        .queue_limits = .{},
        .spawn = .{ .explicit = &.{ fixture, "--hang-before-hello=8000", "--with-runtime" } },
        .wake = wake.notifier(),
        .heartbeat_deadline_ms = 500,
    });
    defer owner.deinit();
    const port = owner.runtimePort();

    if (port.createSessionRoute(plainSessionOptions(root))) |_| return error.ProcessServed else |_| {}
    try std.testing.expectEqual(@as(u32, 1), owner.started);
    try std.testing.expect(owner.current == null);
    // The process was ended and reaped by the failed start, not left behind.
    try std.testing.expectEqual(@as(usize, 0), owner.generations.items.len);
}

test "a child the reaper has collected is not signalled: its pid may already name another process" {
    // A crash is usually reaped before the reader sees the end of the
    // stream, and the loss that follows asks the host to end the child.
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var host: execution_host.Host = undefined;
    const failure = try host.start(
        io,
        allocator,
        matching_identity,
        .{},
        .{ .explicit = &.{ fixture, "--with-runtime", "--no-runtime" } },
        test_handshake_deadline_ms,
    );
    if (failure) |value| {
        std.debug.print("start failed: {any}\n", .{value});
        return error.StartFailed;
    }
    defer host.deinit();
    var waited: u64 = 0;
    while (!host.reaped.isSet()) : (waited += wait_tick_ms) {
        if (waited >= wait_limit_ms) return error.NeverReaped;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    try std.testing.expect(!host.terminate());
}

// ---------------------------------------------------------------------------
// A brief shortage, ridden out
// ---------------------------------------------------------------------------
//
// A window refuses every allocation and every thread start the link makes,
// as a machine out of commit does for a second: in the execution process (the
// fixture's `--starve-on`), in this one (the Owner's allocator and thread
// gate), or in both at once. Nothing runs short for real. Two Runs are held in
// flight over there throughout, and the heartbeat is the real one.

const starvation = @import("starvation");
const task_state = lifecycle.product_task.testing.state_module;

const shortage_limits: product_control.Limits = .{
    .worker_count = 4,
    .queue_capacity = 4,
    .max_tasks = 4,
    .max_runs_per_task = 3,
};

/// What this side records of a shortage and of a loss.
const ShortageLog = struct {
    mutex: std.Io.Mutex = .init,
    shortages: usize = 0,
    shortage: log.Fields = undefined,
    shortage_level: log.Level = undefined,
    losses: usize = 0,
    loss: log.Fields = undefined,
    pid: u32 = 0,

    fn sink(self: *ShortageLog) log.Sink {
        return log.testing.sink(self, collect);
    }

    fn collect(context: *anyopaque, level: log.Level, event: log.Event, fields: *const log.Fields) void {
        const self: *ShortageLog = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        switch (event) {
            .@"execution.shortage_ended" => {
                self.shortages += 1;
                self.shortage = fields.*;
                self.shortage_level = level;
            },
            .@"execution.lost" => {
                self.losses += 1;
                self.loss = fields.*;
            },
            .@"execution.started" => {
                const Started = struct { pid: u32 };
                const parsed = std.json.parseFromSlice(Started, allocator, fields.json(), .{ .ignore_unknown_fields = true }) catch return;
                defer parsed.deinit();
                self.pid = parsed.value.pid;
            },
            else => {},
        }
    }

    fn snapshot(self: *ShortageLog) ShortageLog {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var copy = self.*;
        copy.mutex = .init;
        return copy;
    }
};

/// A shortage summary's fields, as both halves log them.
const ShortageSummary = struct {
    outcome: []const u8,
    span_ms: u64,
    waited_ms: u64,
    read_buffer: ?u32 = null,
    send_copy: ?u32 = null,
    receive_copy: ?u32 = null,
    encode: ?u32 = null,
    decode: ?u32 = null,
    bookkeeping: ?u32 = null,
    event: ?u32 = null,
    call_thread: ?u32 = null,
    watch_thread: ?u32 = null,
    close_thread: ?u32 = null,
};

fn parseSummary(fields_json: []const u8) !std.json.Parsed(ShortageSummary) {
    return std.json.parseFromSlice(ShortageSummary, allocator, fields_json, .{ .ignore_unknown_fields = true });
}

/// The `fields` of the first `event` record in execution process `pid`'s log,
/// waiting for it to be written. Owned by the caller.
fn waitExecutionRecord(dir: std.Io.Dir, pid: u32, event: []const u8) ![]u8 {
    var name_storage: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_storage, "execution.{d}.log", .{pid});
    var needle_storage: [96]u8 = undefined;
    const needle = try std.fmt.bufPrint(&needle_storage, "\"event\":\"{s}\"", .{event});
    var waited: u64 = 0;
    while (waited < wait_limit_ms) : (waited += 50) {
        if (dir.readFileAlloc(io, name, allocator, .limited(1 << 20))) |contents| {
            defer allocator.free(contents);
            var lines = std.mem.splitScalar(u8, contents, '\n');
            while (lines.next()) |line| {
                if (std.mem.indexOf(u8, line, needle) == null) continue;
                const row = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
                defer row.deinit();
                return std.json.Stringify.valueAlloc(allocator, row.value.object.get("fields").?, .{});
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    std.debug.print("never saw {s} in {s}\n", .{ event, name });
    return error.ExecutionRecordNeverWritten;
}

fn runPhase(control: *product_control.Runtime, task_id: u64) task_state.RunPhase {
    return task_state.runPhase(&control.testTask(task_id).?.durable.runs[0].?);
}

/// Turns the loop until the Task's first Run has a terminal phase.
fn waitRunEnded(control: *product_control.Runtime, owner: *execution_client.Owner, task_id: u64) !task_state.RunPhase {
    var waited: u64 = 0;
    while (waited < wait_limit_ms) : (waited += wait_tick_ms) {
        try turn(control, owner);
        const phase = runPhase(control, task_id);
        if (task_state.isTerminalPhase(phase)) return phase;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    printSnapshot(control);
    return error.RunNeverEnded;
}

/// Opens the execution process's window: the file it waits for, then the
/// one it makes once the window is open. The first goes again before any
/// later process could find it.
fn starveExecution(dir: std.Io.Dir) !void {
    const file = try dir.createFile(io, "starve-now", .{});
    file.close(io);
    var waited: u64 = 0;
    while (true) : (waited += wait_tick_ms) {
        if (dir.access(io, "starve-now.open", .{})) break else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        if (waited >= wait_limit_ms) return error.StarvationNeverOpened;
        try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
    }
    try dir.deleteFile(io, "starve-now");
}

const ShortageCase = struct {
    /// The execution process's window, opened by the file it waits for.
    execution_ms: ?u64 = null,
    /// Instead of a duration, the execution process's window closes once it
    /// has refused this many requests.
    execution_refusals: ?u64 = null,
    /// This process's window.
    window_ms: ?u64 = null,
    /// Ask for a third Task's Run while the execution process's window is
    /// open: a Session made and a request thread started in the shortage.
    third_task: bool = false,
    /// Whether one side's allowance is spent before its window closes.
    exhausted: enum { neither, execution, window } = .neither,
};

fn rideOutShortage(case: ShortageCase) !void {
    const logging = @import("app_logging");
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var logs = std.testing.tmpDir(.{});
    defer logs.cleanup();
    const directory = try logs.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const trigger = try std.fs.path.join(allocator, &.{ directory, "starve-now" });
    defer allocator.free(trigger);
    const starve_argument = try std.fmt.allocPrint(allocator, "--starve-on={s}:{d}", .{ trigger, case.execution_ms orelse 0 });
    defer allocator.free(starve_argument);
    const refusals_argument = try std.fmt.allocPrint(allocator, "--starve-refusals={d}", .{case.execution_refusals orelse 0});
    defer allocator.free(refusals_argument);
    const execution_starved = case.execution_ms != null or case.execution_refusals != null;
    const argv: []const []const u8 = if (execution_starved)
        &.{ fixture, "--with-runtime", "--hold-every-run", starve_argument, refusals_argument }
    else
        &.{ fixture, "--with-runtime", "--hold-every-run" };

    var window: starvation.Starvation = .{ .child = allocator };
    starvation.process = &window;
    defer starvation.process = null;
    var wake: Wake = .{};
    var owner: execution_client.Owner = undefined;
    try owner.init(io, window.allocator(), .{
        .identity = matching_identity,
        .message_limits = fixture_message_limits,
        .queue_limits = .{},
        .spawn = .{ .explicit = argv },
        .wake = wake.notifier(),
        .refuse_thread = starvation.refuseThread,
        .logging = .{ .directory = directory, .session = logging.newSession(io) },
    });
    var recorded: ShortageLog = .{};
    owner.options.log_sink = recorded.sink();
    defer owner.deinit();
    defer window.finish();

    var control = try product_control.Runtime.init(allocator, io, owner.runtimePort(), shortage_limits, lifecycle.productControlConfiguration());
    defer control.deinit();
    // Two Runs in flight, each held inside `execute` over there.
    const first = try createRunningTask(&control, "first");
    try waitEvents(&owner, 1);
    const second = try createRunningTask(&control, "second");
    try waitEvents(&owner, 2);
    const process = owner.currentProcess().?;
    const pid = recorded.snapshot().pid;
    try std.testing.expect(pid != 0);

    // The shortage: the execution process's first, so that a request this
    // side sends late in its own reaches that one still short.
    if (execution_starved) try starveExecution(logs.dir);
    if (case.window_ms) |ms| try window.openFor(io, ms);
    // What crosses the link while it lasts: a Stop, both ways, and the
    // events and terminal it brings back.
    try control.stopTask(first);
    const third: ?u64 = if (case.third_task) try createRunningTask(&control, "third") else null;

    switch (case.exhausted) {
        .neither => {
            // The Stop's Run ends as stopped, not cut off.
            const stopped = try waitRunEnded(&control, &owner, first);
            try std.testing.expect(stopped != .interrupted);
            if (third != null) try waitEvents(&owner, 3);
            window.finish();
            // The same process, never given up, and the other Runs in flight.
            try std.testing.expectEqual(@as(?u32, process), owner.currentProcess());
            try std.testing.expectEqual(@as(usize, 0), recorded.snapshot().losses);
            try std.testing.expectEqual(task_state.RunPhase.running, runPhase(&control, second));
            if (third) |id| try std.testing.expectEqual(task_state.RunPhase.running, runPhase(&control, id));

            // Each side that was short logs one summary once it is quiet.
            if (execution_starved) {
                const fields = try waitExecutionRecord(logs.dir, pid, "execution.shortage_ended");
                defer allocator.free(fields);
                const summary = try parseSummary(fields);
                defer summary.deinit();
                try std.testing.expectEqualStrings("recovered", summary.value.outcome);
                // The request copy the reader could not make, waited out.
                try std.testing.expect((summary.value.receive_copy orelse 0) >= 1);
                if (case.execution_refusals) |refusals| {
                    // Each refusal was one interval's wait: the window closed
                    // on its last, not on a clock.
                    const interval: u64 = (agent_link.shortage.Policy{}).interval_ms;
                    try std.testing.expectEqual(refusals * interval, summary.value.waited_ms);
                } else try std.testing.expect(summary.value.waited_ms >= 100);
            }
            if (case.window_ms != null) {
                var waited: u64 = 0;
                while (recorded.snapshot().shortages == 0) : (waited += wait_tick_ms) {
                    if (waited >= wait_limit_ms) return error.ShortageNeverSummarized;
                    try turn(&control, &owner);
                    try std.Io.sleep(io, .fromMilliseconds(wait_tick_ms), .awake);
                }
                const observed = recorded.snapshot();
                try std.testing.expectEqual(@as(usize, 1), observed.shortages);
                try std.testing.expectEqual(log.Level.warn, observed.shortage_level);
                const summary = try parseSummary(observed.shortage.json());
                defer summary.deinit();
                try std.testing.expectEqualStrings("recovered", summary.value.outcome);
                // The Stop's request, encoded once the window closed.
                try std.testing.expect((summary.value.encode orelse 0) >= 1);
                try std.testing.expect(summary.value.waited_ms >= 100);
            }

            // After it, the link answers as it always did.
            try control.stopTask(second);
            try std.testing.expect(try waitRunEnded(&control, &owner, second) != .interrupted);
            if (third) |id| {
                try control.stopTask(id);
                try std.testing.expect(try waitRunEnded(&control, &owner, id) != .interrupted);
            }
            try std.testing.expectEqual(@as(?u32, process), owner.currentProcess());
            try std.testing.expectEqual(@as(usize, 0), recorded.snapshot().losses);
        },
        .execution => {
            // Past its allowance the execution process ends as it always
            // did, and its Runs are cut off with it.
            try std.testing.expectEqual(task_state.RunPhase.interrupted, try waitRunEnded(&control, &owner, second));
            window.finish();
            const observed = recorded.snapshot();
            try std.testing.expectEqual(@as(usize, 1), observed.losses);
            const Loss = struct { reason: []const u8, self_reported: bool };
            const loss = try std.json.parseFromSlice(Loss, allocator, observed.loss.json(), .{ .ignore_unknown_fields = true });
            defer loss.deinit();
            try std.testing.expectEqualStrings("link_closed", loss.value.reason);
            // It said why on its way out.
            try std.testing.expect(loss.value.self_reported);
            const fields = try waitExecutionRecord(logs.dir, pid, "execution.shortage_ended");
            defer allocator.free(fields);
            const summary = try parseSummary(fields);
            defer summary.deinit();
            try std.testing.expectEqualStrings("exhausted", summary.value.outcome);
            try std.testing.expect(summary.value.span_ms >= 1_500);
            const exiting = try waitExecutionRecord(logs.dir, pid, "execution.exiting");
            defer allocator.free(exiting);
            try std.testing.expect(std.mem.indexOf(u8, exiting, "\"reason\":\"resource_unavailable\"") != null);
        },
        .window => {
            // Past this side's allowance the process is given up, as a call
            // that could not be sent always gave it up.
            try std.testing.expectEqual(task_state.RunPhase.interrupted, try waitRunEnded(&control, &owner, second));
            window.finish();
            const observed = recorded.snapshot();
            try std.testing.expectEqual(@as(usize, 1), observed.losses);
            const Loss = struct { reason: []const u8 };
            const loss = try std.json.parseFromSlice(Loss, allocator, observed.loss.json(), .{ .ignore_unknown_fields = true });
            defer loss.deinit();
            try std.testing.expectEqualStrings("call_failed", loss.value.reason);
            try std.testing.expectEqual(@as(usize, 1), observed.shortages);
            try std.testing.expectEqual(log.Level.@"error", observed.shortage_level);
            const summary = try parseSummary(observed.shortage.json());
            defer summary.deinit();
            try std.testing.expectEqualStrings("exhausted", summary.value.outcome);
            try std.testing.expect(summary.value.span_ms >= 1_500);
        },
    }
}

test "a second-long shortage in the execution process is waited out: no Run is cut off and the link answers after it" {
    try rideOutShortage(.{ .execution_ms = 1_000, .third_task = true });
}

test "a second-long shortage in the window's own process is waited out without giving the execution process up" {
    try rideOutShortage(.{ .window_ms = 1_000 });
}

test "a shortage in both processes at once is waited out on each side, inside the heartbeat's deadline" {
    // The execution process's window opens first and stays open until it has
    // refused eight requests; the window's own opens after it and holds the
    // Stop back for a second. The Stop then reaches that process still short,
    // whenever it arrives, and is refused there eight times: each side waits
    // in turn, inside one shortage of both. A window timed in the execution
    // process instead raced the Stop across the processes: a runner slow by a
    // few hundred milliseconds let it close before the Stop arrived.
    try rideOutShortage(.{ .execution_refusals = 8, .window_ms = 1_000 });
}

test "an execution process still short when its allowance is spent ends as before, after logging the shortage" {
    try rideOutShortage(.{ .execution_ms = 2_500, .exhausted = .execution });
}

/// A restore's checkpoint, read whole on the caller's thread and sent as
/// one request.
const LargeSource = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn read(context: ?*anyopaque, output: []u8) agent.CheckpointSourceReadResult {
        const self: *LargeSource = @ptrCast(@alignCast(context.?));
        const count = @min(output.len, self.bytes.len - self.offset);
        if (count == 0) return .eof;
        @memcpy(output[0..count], self.bytes[self.offset..][0..count]);
        self.offset += count;
        return .{ .bytes = count };
    }
};

test "an execution process that cannot make room to read past its allowance says so as it ends" {
    // The reader's reassembly buffer starts at 64 KiB. A request larger than
    // that arriving in a shortage longer than the allowance leaves the reader
    // refused room to the end, which ends the process; on its way out it
    // reports the resource failure, as every other spent allowance does.
    const logging = @import("app_logging");
    const fixture = try fixturePath();
    defer allocator.free(fixture);
    var logs = std.testing.tmpDir(.{});
    defer logs.cleanup();
    const directory = try logs.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const trigger = try std.fs.path.join(allocator, &.{ directory, "starve-now" });
    defer allocator.free(trigger);
    const starve_argument = try std.fmt.allocPrint(allocator, "--starve-on={s}:{d}", .{ trigger, 4_000 });
    defer allocator.free(starve_argument);

    var wake: Wake = .{};
    var machine: FakeMachine = .{};
    machine.available_bytes.store(FakeMachine.exhausted, .release);
    var recorded: ShortageLog = .{};
    var reports: EventRecorder = .{ .event = .@"execution.resource_failure_reported" };
    var owner: execution_client.Owner = undefined;
    try owner.init(io, allocator, .{
        .identity = matching_identity,
        .message_limits = fixture_message_limits,
        .queue_limits = .{},
        .spawn = .{ .explicit = &.{ fixture, "--with-runtime", starve_argument } },
        .wake = wake.notifier(),
        .logging = .{ .directory = directory, .session = logging.newSession(io) },
        .headroom = machine.source(),
    });
    const Both = struct {
        shortage: *ShortageLog,
        reports: *EventRecorder,
        fn collect(context: *anyopaque, level: log.Level, event: log.Event, fields: *const log.Fields) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            ShortageLog.collect(self.shortage, level, event, fields);
            EventRecorder.collect(self.reports, level, event, fields);
        }
    };
    var both: Both = .{ .shortage = &recorded, .reports = &reports };
    owner.options.log_sink = log.testing.sink(&both, Both.collect);
    defer owner.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const port = owner.runtimePort();

    // A process up and answering, before the shortage.
    const route = try port.createSessionRoute(plainSessionOptions(root));
    const pid = recorded.snapshot().pid;
    try std.testing.expect(pid != 0);

    try starveExecution(logs.dir);

    const bytes = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(bytes);
    @memset(bytes, 'c');
    var source: LargeSource = .{ .bytes = bytes };
    if (port.restoreSessionRoute(.{
        .session = plainSessionOptions(root),
        .checkpoint_limits = .{
            .hard_bytes = 1024 * 1024,
            .max_section_bytes = 1024 * 1024,
            .max_string_bytes = 1024 * 1024,
            .max_messages = 16,
            .max_blocks_per_message = 16,
            .chunk_bytes = 64 * 1024,
        },
        .source = .{ .context = &source, .read_fn = LargeSource.read },
        .expectation = .{ .logical_session_id = "starved", .checkpoint_generation = 1, .last_run_id = 0, .last_compact_id = 0, .model = "fixture-model" },
    })) |_| return error.ProcessServed else |_| {}
    const range = try waitForLoss(&owner);

    // It was the reader that ran out of allowance...
    const fields = try waitExecutionRecord(logs.dir, pid, "execution.shortage_ended");
    defer allocator.free(fields);
    const summary = try parseSummary(fields);
    defer summary.deinit();
    try std.testing.expectEqualStrings("exhausted", summary.value.outcome);
    try std.testing.expect((summary.value.read_buffer orelse 0) >= 1);
    const exiting = try waitExecutionRecord(logs.dir, pid, "execution.exiting");
    defer allocator.free(exiting);
    try std.testing.expect(std.mem.indexOf(u8, exiting, "\"reason\":\"resource_unavailable\"") != null);
    // ...and the report reached this half before the link closed.
    try std.testing.expectEqual(@as(usize, 1), reports.snapshot().count);
    const Loss = struct { reason: []const u8, self_reported: bool };
    const loss = try std.json.parseFromSlice(Loss, allocator, recorded.snapshot().loss.json(), .{ .ignore_unknown_fields = true });
    defer loss.deinit();
    try std.testing.expectEqualStrings("link_closed", loss.value.reason);
    try std.testing.expect(loss.value.self_reported);
    try std.testing.expectEqual(.resource_exhaustion, range.cause);

    try std.testing.expect(route.session.closeOutcome(.session_close) == .closed);
    try port.releaseClosedSession(route.session);
}

test "a window still short when its allowance is spent gives the process up as before, after logging the shortage" {
    try rideOutShortage(.{ .window_ms = 2_500, .exhausted = .window });
}
