const std = @import("std");
const http = @import("transport.zig");
const contract = @import("metawork_http_contract");
const log = @import("metawork_log_contract");
const Io = std.Io;

const Reply = struct { status: u16, length: usize };

/// A successful call carries no diagnostic, and every failure carries one
/// naming the same cause, including a failure the called function returned.
fn expectDiagnosedOutcome(result: anytype) !void {
    const failure: ?http.Error = switch (result.outcome) {
        .completed => |value| if (value) |_| null else |err| err,
        .failed => |err| err,
    };
    if (failure) |err| try std.testing.expectEqual(http.causeOf(err), result.diagnostic.?.cause) else try std.testing.expect(result.diagnostic == null);
}

fn fetch(operation: *http.Operation, url: []const u8, body: ?[]const u8, output: []u8) http.Error!Reply {
    const uri = std.Uri.parse(url) catch return error.InvalidRequest;
    var request = try operation.open(if (body != null) .POST else .GET, uri, .{});
    defer request.deinit();
    try request.send(body);
    var response = try request.receiveHead();
    const bytes = try request.readAll(&response, output);
    return .{ .status = @intFromEnum(response.head.status), .length = bytes.len };
}

/// The reply of a call the case needs completed. A call that failed instead
/// fails the case naming its error and phase, rather than reading the union
/// field that is not active.
fn completedReply(result: anytype) !Reply {
    switch (result.outcome) {
        .completed => |value| return value,
        .failed => |err| {
            std.debug.print("the call failed with {s} in phase {s}\n", .{ @errorName(err), if (result.diagnostic) |diagnostic| @tagName(diagnostic.phase) else "none" });
            return error.CallFailed;
        },
    }
}

/// Moves a frozen clock the way a case says. Each step waits until
/// `attempts` connection attempts have started and, with `sleeper_ms`, until
/// one of the engine's sleeps that ends there has begun; then it moves the
/// clock to `to_ms`. It waits on those events, never on time.
const Driver = struct {
    const Step = struct { attempts: usize = 0, sleeper_ms: ?i64 = null, to_ms: i64 };
    steps: []const Step,
    /// Steps whose events came. A case that ends with fewer did not go the
    /// way its steps describe.
    done: std.atomic.Value(usize) = .init(0),

    fn run(self: *Driver) Io.Cancelable!void {
        for (self.steps) |step| {
            while (true) {
                const seen = Faults.changes.load(.acquire);
                if (Faults.attempts.load(.acquire) >= step.attempts and
                    (step.sleeper_ms == null or Faults.hasSleeperUntil(step.sleeper_ms.?))) break;
                try std.testing.io.futexWait(u32, &Faults.changes.raw, seen);
            }
            _ = self.done.fetchAdd(1, .release);
            Faults.advanceTo(step.to_ms);
        }
    }
};

test "HTTP fixed execution closes controls and consumes a real response" {
    const GetServer = struct {
        listener: *Io.net.Server,
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }
        fn serve(self: *@This()) !void {
            var connection = try self.listener.accept(std.testing.io);
            defer connection.close(std.testing.io);
            var reads: [4096]u8 = undefined;
            var writes: [4096]u8 = undefined;
            var reader = connection.reader(std.testing.io, &reads);
            var writer = connection.writer(std.testing.io, &writes);
            var server: std.http.Server = .init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            try std.testing.expectEqualStrings("/fixture", request.head.target);
            try request.respond("{}", .{ .keep_alive = false });
        }
    };
    var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, threaded.io());
    defer engine.deinit();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    var server: GetServer = .{ .listener = &listener };
    var serving = try std.testing.io.concurrent(GetServer.run, .{&server});
    defer serving.cancel(std.testing.io);
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/fixture", .{listener.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var output: [8]u8 = undefined;
    const result = engine.run(.{ .consumer = .office_component, .isolation = .public, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(3), .clock = .awake }) } }, fetch, .{ url, null, &output });
    try std.testing.expect(result.outcome == .completed);
    const reply = try result.outcome.completed;
    try std.testing.expectEqual(@as(u16, 200), reply.status);
    serving.await(std.testing.io);
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    try std.testing.expectEqualStrings("{}", output[0..reply.length]);
    try std.testing.expectEqual(contract.Send.may_have_been_sent, result.send);
    try expectDiagnosedOutcome(result);
}

const Faults = struct {
    const Mode = enum { direct, first_v4, first_v6, two_stalled, late_connect, slow_dns, refused, slow_single, tls_then_refused, tls_then_stall, stalled_single };
    var original: Io = undefined;
    var mode: Mode = .first_v4;
    var active: std.atomic.Value(usize) = .init(0);
    var attempts: std.atomic.Value(usize) = .init(0);
    var late: std.atomic.Value(usize) = .init(0);
    var finish_dns: Io.Event = .unset;
    var dns_exited: Io.Event = .unset;
    var dns_active: std.atomic.Value(usize) = .init(0);
    /// The next this many socket writes fail before any byte is accepted.
    var failing_writes: std.atomic.Value(usize) = .init(0);
    /// Start time of each connection attempt, in attempt order.
    var starts: [8]Io.Clock.Timestamp = undefined;
    /// When the call's own deadline or connect budget arrives. `.clock` leaves
    /// it to real time. The others hold the engine's control waiter until a
    /// lookup or a connection attempt is in flight, or, for `.stall`, until a
    /// later address stalls after the engine has closed the TLS peer's
    /// connection, so a case that needs its control to land in that phase
    /// does not race thread start-up against a short wall clock; such a case
    /// passes a backstop the clock never reaches.
    var jumped: std.atomic.Value(bool) = .init(false);
    var arrival: enum { clock, dns, connect, stall } = .clock;
    var arrived: Io.Event = .unset;
    /// Set when the engine closes a connection it made. In the TLS modes the
    /// TLS peer's is the only real one, so this marks the engine having seen
    /// that peer refuse its handshake.
    var closed: Io.Event = .unset;
    /// `.frozen`: the awake and boot clocks the engine reads move only when
    /// the case moves them (`advanceTo`), and every sleep the engine takes --
    /// its deadline and budget waiters, an attempt's cap, the pacing between
    /// attempts -- waits for that clock. Whatever the machine does, a
    /// deadline, a cap or a start falls where the case puts it: a runner
    /// stalled for seconds slows the case down and decides nothing.
    var clock: enum { real, frozen } = .real;
    var frozen_awake: Io.Timestamp = undefined;
    var frozen_boot: Io.Timestamp = undefined;
    /// How far the frozen clock has been moved.
    var frozen_ns: std.atomic.Value(i64) = .init(0);
    /// Bumped, and woken, whenever the frozen clock moves, a frozen sleep
    /// begins or an attempt starts: what a sleeper or a driving case looks
    /// at again.
    var changes: std.atomic.Value(u32) = .init(0);
    var sleeper_lock: Io.Mutex = .init;
    /// When each frozen sleep in progress ends, in nanoseconds on the frozen
    /// clock.
    var sleepers: [32]?i64 = @splat(null);

    fn reset(io: Io, selected: Mode) void {
        original = io;
        mode = selected;
        active.store(0, .monotonic);
        attempts.store(0, .monotonic);
        late.store(0, .monotonic);
        finish_dns = .unset;
        dns_exited = .unset;
        dns_active.store(0, .monotonic);
        failing_writes.store(0, .monotonic);
        jumped.store(false, .release);
        arrival = .clock;
        arrived = .unset;
        closed = .unset;
        clock = .real;
        frozen_ns.store(0, .release);
        changes.store(0, .release);
        sleepers = @splat(null);
    }

    /// From now on the engine's clocks move only through `advanceTo`.
    fn freeze() void {
        frozen_awake = original.vtable.now(original.userdata, .awake);
        frozen_boot = original.vtable.now(original.userdata, .boot);
        clock = .frozen;
    }

    /// Moves the frozen clock to `ms` after it was frozen.
    fn advanceTo(ms: i64) void {
        frozen_ns.store(ms * std.time.ns_per_ms, .release);
        changed();
    }

    /// Moves the frozen clock on by `duration`: what a fixture that takes
    /// that long does instead of sleeping.
    fn advanceBy(duration: Io.Duration) void {
        _ = frozen_ns.fetchAdd(@intCast(duration.nanoseconds), .acq_rel);
        changed();
    }

    /// `duration` passing inside a transfer: moves the frozen clock on, then
    /// waits until the progress watch has looked at it. It sleeps again, or it
    /// has ended the call, which cancels this wait.
    fn pass(duration: Io.Duration) Io.Cancelable!void {
        advanceBy(duration);
        while (true) {
            const seen = changes.load(.acquire);
            if (hasLaterSleeper()) return;
            try original.futexWait(u32, &changes.raw, seen);
        }
    }

    fn hasLaterSleeper() bool {
        sleeper_lock.lockUncancelable(original);
        defer sleeper_lock.unlock(original);
        for (sleepers) |target| if (target) |end| if (end > frozen_ns.load(.acquire)) return true;
        return false;
    }

    fn changed() void {
        _ = changes.fetchAdd(1, .release);
        original.futexWake(u32, &changes.raw, std.math.maxInt(u32));
    }

    fn frozenBase(which: Io.Clock) ?Io.Timestamp {
        return switch (which) {
            .awake => frozen_awake,
            .boot => frozen_boot,
            else => null,
        };
    }

    fn hasSleeperUntil(ms: i64) bool {
        sleeper_lock.lockUncancelable(original);
        defer sleeper_lock.unlock(original);
        for (sleepers) |target| if (target == ms * std.time.ns_per_ms) return true;
        return false;
    }

    /// A sleep on the frozen clock, until `target` on it.
    fn frozenSleep(target: i64) Io.Cancelable!void {
        const slot = slot: {
            sleeper_lock.lockUncancelable(original);
            defer sleeper_lock.unlock(original);
            for (&sleepers, 0..) |*entry, index| if (entry.* == null) {
                entry.* = target;
                break :slot index;
            };
            @panic("more frozen sleepers than the fixture tracks");
        };
        defer {
            sleeper_lock.lockUncancelable(original);
            sleepers[slot] = null;
            sleeper_lock.unlock(original);
        }
        changed();
        while (true) {
            const seen = changes.load(.acquire);
            if (frozen_ns.load(.acquire) >= target) return;
            try original.futexWait(u32, &changes.raw, seen);
        }
    }

    /// The engine's `.deadline` waits are the call's deadline and connect
    /// budget waiters and an attempt's cap, which therefore ends no earlier
    /// than the control; pacing sleeps for a duration and passes through.
    fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
        if (arrival != .clock and timeout == .deadline) {
            try arrived.wait(original);
            jumped.store(true, .release);
            return;
        }
        if (clock == .frozen) switch (timeout) {
            .none => {},
            .duration => |duration| if (frozenBase(duration.clock) != null)
                return frozenSleep(frozen_ns.load(.acquire) +| @as(i64, @intCast(duration.raw.nanoseconds))),
            .deadline => |deadline| if (frozenBase(deadline.clock)) |base|
                return frozenSleep(@intCast(deadline.raw.nanoseconds - base.nanoseconds)),
        };
        return original.vtable.sleep(userdata, timeout);
    }

    fn now(userdata: ?*anyopaque, which: Io.Clock) Io.Timestamp {
        if (clock == .frozen) if (frozenBase(which)) |base|
            return base.addDuration(.fromNanoseconds(frozen_ns.load(.acquire)));
        const base = original.vtable.now(userdata, which);
        return if (which == .boot and jumped.load(.acquire)) base.addDuration(.fromSeconds(60)) else base;
    }

    fn write(userdata: ?*anyopaque, handle: Io.net.Socket.Handle, header: []const u8, data: []const []const u8, splat: usize) Io.net.Stream.Writer.Error!usize {
        while (true) {
            const pending = failing_writes.load(.acquire);
            if (pending == 0) break;
            if (failing_writes.cmpxchgWeak(pending, pending - 1, .acq_rel, .acquire) == null) return error.ConnectionResetByPeer;
        }
        return original.vtable.netWrite(userdata, handle, header, data, splat);
    }

    fn close(userdata: ?*anyopaque, handles: []const Io.net.Socket.Handle) void {
        original.vtable.netClose(userdata, handles);
        closed.set(original);
    }

    /// `duration` passing: on a frozen clock, the case moves it on;
    /// otherwise a real sleep.
    fn elapse(duration: Io.Duration) Io.Cancelable!void {
        if (duration.nanoseconds == 0) return;
        if (clock == .frozen) return advanceBy(duration);
        try Io.sleep(original, duration, .awake);
    }

    fn startedSince(origin: Io.Clock.Timestamp, index: usize) i64 {
        return origin.durationTo(starts[index]).raw.toMilliseconds();
    }

    fn lookup(_: ?*anyopaque, _: Io.net.HostName, queue: *Io.Queue(Io.net.HostName.LookupResult), options: Io.net.HostName.LookupOptions) Io.net.HostName.LookupError!void {
        defer if (mode == .slow_dns) dns_exited.set(std.testing.io);
        defer queue.close(original);
        _ = dns_active.fetchAdd(1, .monotonic);
        defer _ = dns_active.fetchSub(1, .monotonic);
        if (arrival == .dns) arrived.set(original);
        if (mode == .slow_dns) {
            finish_dns.waitUncancelable(std.testing.io);
            return error.UnknownHostName;
        }
        if (mode == .slow_single or mode == .stalled_single) {
            var only: Io.net.IpAddress = .{ .ip4 = .loopback(options.port) };
            if (mode == .stalled_single) only.ip4.bytes[3] = 2;
            queue.putOne(original, .{ .address = only }) catch return error.Canceled;
            return;
        }
        if (mode == .tls_then_refused or mode == .tls_then_stall) {
            // One TLS peer, then a TCP refusal or stall.
            queue.putOne(original, .{ .address = .{ .ip4 = .loopback(options.port) } }) catch return error.Canceled;
            var refusing: Io.net.IpAddress = .{ .ip4 = .loopback(options.port) };
            refusing.ip4.bytes[3] = if (mode == .tls_then_refused) 4 else 2;
            queue.putOne(original, .{ .address = refusing }) catch return error.Canceled;
            return;
        }
        var slow: Io.net.IpAddress = .{ .ip4 = .loopback(options.port) };
        if (mode == .first_v6) slow = .{ .ip6 = .loopback(options.port) } else slow.ip4.bytes[3] = 2;
        if (mode != .slow_dns) queue.putOne(original, .{ .address = slow }) catch return error.Canceled;
        if (mode == .two_stalled) {
            slow.ip4.bytes[3] = 3;
            queue.putOne(original, .{ .address = slow }) catch return error.Canceled;
        }
        queue.putOne(original, .{ .address = .{ .ip4 = .loopback(options.port) } }) catch return error.Canceled;
    }

    fn connect(userdata: ?*anyopaque, address: *const Io.net.IpAddress, options: Io.net.IpAddress.ConnectOptions) Io.net.IpAddress.ConnectError!Io.net.Socket {
        _ = active.fetchAdd(1, .monotonic);
        defer _ = active.fetchSub(1, .monotonic);
        const index = attempts.fetchAdd(1, .monotonic);
        if (index < starts.len) starts[index] = .{ .raw = now(original.userdata, .awake), .clock = .awake };
        changed();
        if (mode == .late_connect) {
            // Connect first, then hold the connection back: a cancel arrives
            // only once no connect() is in flight. On POSIX, std retries a
            // connect() interrupted by a cancel signal sent to an earlier wait
            // and treats the resulting EISCONN as a programmer bug.
            const socket = try original.vtable.netConnectIp(userdata, address, options);
            if (arrival == .connect) arrived.set(original);
            Io.sleep(original, .fromSeconds(30), .awake) catch {
                // Models a nested async task acknowledging cancellation and then
                // returning a connection anyway: it must not authorize an HTTP write.
                _ = late.fetchAdd(1, .monotonic);
            };
            return socket;
        }
        if (arrival == .connect) arrived.set(original);
        if (mode == .refused) return error.ConnectionRefused;
        if (address.* == .ip4 and address.ip4.bytes[3] == 4) return error.ConnectionRefused;
        // A slow but healthy only address: TCP alone exceeds three seconds.
        if (mode == .slow_single) try elapse(.fromMilliseconds(3500));
        if (address.* == .ip6 or address.ip4.bytes[3] != 1) {
            if (arrival == .stall) {
                // The stall's own 30 s stays the bound: a TLS peer the engine
                // never closes lets the control arrive and the case fail.
                closed.waitTimeout(original, .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } }) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.Timeout => {},
                };
                arrived.set(original);
            }
            try Io.sleep(original, .fromSeconds(30), .awake);
            return error.NetworkUnreachable;
        }
        return original.vtable.netConnectIp(userdata, address, options);
    }
};

const Server = struct {
    listener: *Io.net.Server,
    mode: enum { complete, lost, no_http },
    requests: usize = 0,
    failure: ?anyerror = null,

    fn run(self: *@This()) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }
    fn serve(self: *@This()) !void {
        var connection = try self.listener.accept(std.testing.io);
        defer connection.close(std.testing.io);
        var reads: [4096]u8 = undefined;
        var writes: [4096]u8 = undefined;
        var reader = connection.reader(std.testing.io, &reads);
        var writer = connection.writer(std.testing.io, &writes);
        if (self.mode == .no_http) {
            try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
            return;
        }
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        self.requests += 1;
        var body: [4]u8 = undefined;
        try request.readerExpectNone(&.{}).readSliceAll(&body);
        try std.testing.expectEqualStrings("body", &body);
        if (self.mode == .complete) try request.respond("{}", .{ .keep_alive = false });
    }
};

test "HTTP races both same-family and dual-stack addresses with async quota zero" {
    for ([_]Faults.Mode{ .first_v4, .first_v6, .two_stalled }) |mode| {
        var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing });
        defer threaded.deinit();
        var vtable: Io.VTable = undefined;
        const io = faultIo(&threaded, &vtable, mode);
        // The race, not the machine's speed, is the case: the deadline, the
        // caps and the pacing wait for a clock only the driver below moves.
        Faults.freeze();
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, io);
        engine.lookup = Faults.lookup;
        defer engine.deinit();
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try address.listen(std.testing.io, .{});
        defer listener.deinit(std.testing.io);
        var server: Server = .{ .listener = &listener, .mode = .complete };
        var serving = try std.testing.io.concurrent(Server.run, .{&server});
        defer serving.cancel(std.testing.io);
        const url = try std.fmt.allocPrint(std.testing.allocator, "http://fixture.test:{d}/post", .{listener.socket.address.getPort()});
        defer std.testing.allocator.free(url);
        var output: [8]u8 = undefined;
        // The first address stalls; the next starts once the first start is
        // 250 ms old. With two stalled, the last waits for a lane: the first
        // attempt's cap, max(2 s, 5 s / 3), frees one at 2 s.
        const second: Driver.Step = .{ .sleeper_ms = 250, .to_ms = 250 };
        const steps: []const Driver.Step = if (mode == .two_stalled) &.{ second, .{ .attempts = 2, .to_ms = 2000 } } else &.{second};
        var driver: Driver = .{ .steps = steps };
        var driving = try std.testing.io.concurrent(Driver.run, .{&driver});
        defer driving.cancel(std.testing.io) catch {};
        const result = engine.run(.{ .consumer = .metask, .isolation = .public, .budget = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .boot }) } }, fetch, .{ url, "body", &output });
        try std.testing.expectEqual(@as(u16, 200), (try completedReply(result)).status);
        try std.testing.expectEqual(steps.len, driver.done.load(.acquire));
        serving.await(std.testing.io);
        try std.testing.expectEqual(@as(?anyerror, null), server.failure);
        try std.testing.expectEqual(@as(usize, 1), server.requests);
        try std.testing.expectEqual(@as(usize, if (mode == .two_stalled) 3 else 2), Faults.attempts.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), Faults.active.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), Faults.dns_active.load(.acquire));
    }
}

test "HTTP cancellation closes send admission before a late connection returns" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    var vtable: Io.VTable = undefined;
    const io = faultIo(&threaded, &vtable, .late_connect);
    // The deadline falls while the connection is being established; a
    // deadline before any attempt would leave the server waiting forever.
    Faults.arrival = .connect;
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, io);
    defer engine.deinit();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    var server: Server = .{ .listener = &listener, .mode = .no_http };
    var serving = try std.testing.io.concurrent(Server.run, .{&server});
    defer serving.cancel(std.testing.io);
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/post", .{listener.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var output: [8]u8 = undefined;
    const result = engine.run(.{ .consumer = .metask, .isolation = .public, .budget = .{ .deadline = backstop(io) } }, fetch, .{ url, "body", &output });
    // The deadline arrives only after the connection was made, so the peer
    // has it and sees it end.
    try std.testing.expectEqual(@as(@TypeOf(result.outcome), .{ .failed = error.DeadlineExceeded }), result.outcome);
    serving.await(std.testing.io);
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    try std.testing.expectEqual(contract.Send.not_sent, result.send);
    try expectDiagnosedOutcome(result);
    // The deadline fell while a connection was being established.
    try std.testing.expectEqual(contract.Phase.connect, result.diagnostic.?.phase);
    try std.testing.expectEqual(@as(usize, 1), Faults.late.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), Faults.active.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), server.requests);
}

/// Rejects the TLS handshake with a fatal alert after reading ClientHello.
const TlsReject = struct {
    listener: *Io.net.Server,
    delay: Io.Duration,
    hold_handshake: bool = false,
    failure: ?anyerror = null,

    fn run(self: *@This()) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }
    fn serve(self: *@This()) !void {
        var connection = try self.listener.accept(std.testing.io);
        defer connection.close(std.testing.io);
        var reads: [4096]u8 = undefined;
        var writes: [64]u8 = undefined;
        var reader = connection.reader(std.testing.io, &reads);
        var writer = connection.writer(std.testing.io, &writes);
        var record_header: [5]u8 = undefined;
        try reader.interface.readSliceAll(&record_header);
        try reader.interface.discardAll(std.mem.readInt(u16, record_header[3..5], .big));
        if (self.hold_handshake) {
            _ = reader.interface.discardRemaining() catch {};
            return;
        }
        // On a frozen clock the delay moves it on instead of passing.
        try Faults.elapse(self.delay);
        try writer.interface.writeAll(&.{ 21, 3, 3, 0, 2, 2, 40 });
        try writer.interface.flush();
    }
};

fn faultIo(threaded: *Io.Threaded, vtable: *Io.VTable, mode: Faults.Mode) Io {
    Faults.reset(threaded.io(), mode);
    vtable.* = threaded.io().vtable.*;

    vtable.netConnectIp = Faults.connect;
    vtable.netWrite = Faults.write;
    vtable.netClose = Faults.close;
    vtable.sleep = Faults.sleep;
    vtable.now = Faults.now;
    return .{ .userdata = threaded.io().userdata, .vtable = vtable };
}

/// A deadline for a case whose control arrives through `Faults.arrival`: the
/// clock never decides it.
fn backstop(io: Io) Io.Clock.Timestamp {
    return .fromNow(io, .{ .raw = .fromSeconds(30), .clock = .awake });
}

test "HTTP only address keeps the whole remaining budget beyond three seconds" {
    for ([_]bool{ false, true }) |connect_budget| {
        var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing });
        defer threaded.deinit();
        var vtable: Io.VTable = undefined;
        const io = faultIo(&threaded, &vtable, .slow_single);
        // The slow connect moves a frozen clock on 3.5 s instead of sleeping:
        // the 6 s budget is never reached by a machine that stalls.
        Faults.freeze();
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, io);
        engine.lookup = Faults.lookup;
        defer engine.deinit();
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try address.listen(std.testing.io, .{});
        defer listener.deinit(std.testing.io);
        var server: Server = .{ .listener = &listener, .mode = .complete };
        var serving = try std.testing.io.concurrent(Server.run, .{&server});
        defer serving.cancel(std.testing.io);
        const url = try std.fmt.allocPrint(std.testing.allocator, "http://fixture.test:{d}/post", .{listener.socket.address.getPort()});
        defer std.testing.allocator.free(url);
        var output: [8]u8 = undefined;
        const budget: http.Budget = if (connect_budget) .{ .connect = .fromSeconds(6) } else .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(6), .clock = .awake }) };
        const started: Io.Clock.Timestamp = .now(io, .awake);
        var source: Io.Event = .unset;
        const result = engine.run(.{ .consumer = .metask, .isolation = .public, .cancellation = .event(&source), .budget = budget }, fetch, .{ url, "body", &output });
        const elapsed = started.untilNow(io).raw.toMilliseconds();
        // A reply proves the fixture accepted the connection. If the client
        // gave up earlier, cancel the pending accept before leaving.
        const reply = try completedReply(result);
        serving.await(std.testing.io);
        try std.testing.expectEqual(@as(?anyerror, null), server.failure);
        try std.testing.expectEqual(@as(u16, 200), reply.status);
        try std.testing.expectEqual(@as(usize, 1), Faults.attempts.load(.acquire));
        // What this case holds is that an only address is never cut down to
        // a share of the budget: `ConnectRace.cap` splits what remains among
        // the addresses not yet started, so one more address behind this one
        // would have left it this fixture's share of 6 s / 2 = 3 s, above the
        // two-second floor. Outliving that share, with the completed 200 and
        // the single attempt, is the proof. On the frozen clock the connect
        // took exactly the 3.5 s it moved it on.
        try std.testing.expectEqual(@as(i64, 3500), elapsed);
    }
}

test "HTTP slow TLS rejection on the only address stays a TLS failure" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var vtable: Io.VTable = undefined;
    const io = faultIo(&threaded, &vtable, .direct);
    // The peer's 3.5 s before it refuses moves a frozen clock on: the 6 s
    // deadline cannot pass first because the machine stalled, which ended
    // the call as DeadlineExceeded instead of the TLS failure.
    Faults.freeze();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, io);
    defer engine.deinit();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    var server: TlsReject = .{ .listener = &listener, .delay = .fromMilliseconds(3500) };
    var serving = try std.testing.io.concurrent(TlsReject.run, .{&server});
    defer serving.cancel(std.testing.io);
    const url = try std.fmt.allocPrint(std.testing.allocator, "https://127.0.0.1:{d}/post", .{listener.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var output: [8]u8 = undefined;
    const started: Io.Clock.Timestamp = .now(engine.io, .awake);
    const result = engine.run(.{ .consumer = .metask, .isolation = .public, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(6), .clock = .awake }) } }, fetch, .{ url, "body", &output });
    const elapsed = started.untilNow(engine.io).raw.toMilliseconds();
    try std.testing.expectError(error.TlsFailed, completedReply(result));
    serving.await(std.testing.io);
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    try std.testing.expectEqual(contract.Send.not_sent, result.send);
    try std.testing.expectEqual(@as(i64, 3500), elapsed);
}

test "HTTP established TCP with a stalled TLS handshake reports tls and not_sent" {
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    var server: TlsReject = .{ .listener = &listener, .delay = .fromNanoseconds(0), .hold_handshake = true };
    var serving = try std.testing.io.concurrent(TlsReject.run, .{&server});
    defer serving.cancel(std.testing.io);
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "https://127.0.0.1:{d}/", .{listener.socket.address.getPort()});
    var output: [8]u8 = undefined;
    var source: Io.Event = .unset;
    const result = engine.run(.{ .consumer = .completion, .isolation = .public, .cancellation = .event(&source), .budget = .{ .connect = .fromSeconds(2) } }, fetch, .{ url, "body", &output });
    try std.testing.expectEqual(error.TlsFailed, result.outcome.failed);
    serving.await(std.testing.io);
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    try std.testing.expectEqual(contract.Phase.tls, result.diagnostic.?.phase);
    try std.testing.expectEqual(contract.Send.not_sent, result.send);
}

test "HTTP TLS failure is not replaced by later connection failures or idle lanes" {
    for ([_]Faults.Mode{ .tls_then_refused, .tls_then_stall }) |mode| {
        var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing });
        defer threaded.deinit();
        var vtable: Io.VTable = undefined;
        const io = faultIo(&threaded, &vtable, mode);
        // A refused later address ends the call by itself. A stalled one is
        // still in flight when the deadline falls, which is once the engine
        // has closed the TLS peer's failed connection: no clock decides either.
        if (mode == .tls_then_stall) Faults.arrival = .stall;
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, io);
        engine.lookup = Faults.lookup;
        defer engine.deinit();
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try address.listen(std.testing.io, .{});
        defer listener.deinit(std.testing.io);
        var server: TlsReject = .{ .listener = &listener, .delay = .fromNanoseconds(0) };
        // A call that never reaches the peer leaves it waiting for a
        // connection; leaving the case cancels that wait.
        var serving = try std.testing.io.concurrent(TlsReject.run, .{&server});
        defer serving.cancel(std.testing.io);
        const url = try std.fmt.allocPrint(std.testing.allocator, "https://fixture.test:{d}/post", .{listener.socket.address.getPort()});
        defer std.testing.allocator.free(url);
        var output: [8]u8 = undefined;
        const result = engine.run(.{ .consumer = .metask, .isolation = .public, .budget = .{ .deadline = backstop(io) } }, fetch, .{ url, "body", &output });
        if (mode == .tls_then_stall) {
            try std.testing.expectEqual(error.TlsFailed, result.outcome.failed);
        } else try std.testing.expectError(error.TlsFailed, result.outcome.completed);
        // The peer answered the handshake that failed, so it has finished.
        serving.await(std.testing.io);
        try std.testing.expectEqual(@as(?anyerror, null), server.failure);
        try std.testing.expectEqual(contract.Phase.tls, result.diagnostic.?.phase);
        try std.testing.expectEqual(contract.Send.not_sent, result.send);
        try std.testing.expectEqual(@as(usize, 2), Faults.attempts.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), Faults.active.load(.acquire));
    }
}

test "HTTP starts later addresses 250 ms apart and caps only attempts with addresses behind them" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    var vtable: Io.VTable = undefined;
    // Two stalled addresses, then a reachable one.
    const io = faultIo(&threaded, &vtable, .two_stalled);
    // Starts, caps and pacing are read on a frozen clock the driver below
    // moves: a runner stalled for seconds no longer reaches the 6 s deadline.
    Faults.freeze();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, io);
    engine.lookup = Faults.lookup;
    defer engine.deinit();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    var server: Server = .{ .listener = &listener, .mode = .complete };
    var serving = try std.testing.io.concurrent(Server.run, .{&server});
    defer serving.cancel(std.testing.io);
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://fixture.test:{d}/post", .{listener.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var output: [8]u8 = undefined;
    // Starts are measured from before the call, not from the first attempt:
    // the engine paces reservations, and the fixture sees an attempt only once
    // its connect thread runs, which can be late for the first attempt as much
    // as for any other.
    const called: Io.Clock.Timestamp = .now(io, .awake);
    // 6 s over three addresses: the first attempt is capped at max(2 s, 6 s / 3).
    // The driver lets the second lane's pacing end at 250 ms, then, with both
    // attempts stalled, the first one's cap at 2 s.
    var driver: Driver = .{ .steps = &.{ .{ .sleeper_ms = 250, .to_ms = 250 }, .{ .attempts = 2, .to_ms = 2000 } } };
    var driving = try std.testing.io.concurrent(Driver.run, .{&driver});
    defer driving.cancel(std.testing.io) catch {};
    const result = engine.run(.{ .consumer = .metask, .isolation = .public, .budget = .{ .deadline = called.addDuration(.{ .raw = .fromSeconds(6), .clock = .awake }) } }, fetch, .{ url, "body", &output });
    try std.testing.expectEqual(@as(u16, 200), (try completedReply(result)).status);
    try std.testing.expectEqual(driver.steps.len, driver.done.load(.acquire));
    serving.await(std.testing.io);
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    try std.testing.expectEqual(@as(usize, 3), Faults.attempts.load(.acquire));
    // `ConnectRace.reserve` starts the next address no earlier than 250 ms
    // after the previous reservation, the first no earlier than the call, and a
    // lane sleeps until its reservation. The second address is released by
    // that pacing, not by the first attempt's 2 s cap ending.
    try expectStartedWithin(called, 1, 250 - timer_tick_ms, 2000);
    // The last address waits for a free lane. The first attempt's 2 s cap
    // frees one no earlier than 2 s after the call; the second attempt, started
    // at t >= 250 ms with two addresses left, is capped at (6 s - t) / 2 and so
    // frees the other no earlier than (6 s + t) / 2 >= 3125 ms.
    try expectStartedWithin(called, 2, 2000 - timer_tick_ms, 3125);
    try std.testing.expectEqual(@as(usize, 0), Faults.active.load(.acquire));
}

/// A timed wait is due on the kernel's timer ticks, not on the awake clock the
/// starts are read from, so a lower bound allows one tick at the default
/// resolution (15.625 ms). Under load a start paced 250 ms after the call was
/// read at 249 ms.
const timer_tick_ms = 16;

/// Reports the measured start when it falls outside [at_least, below) ms.
fn expectStartedWithin(called: Io.Clock.Timestamp, index: usize, at_least: i64, below: i64) !void {
    const started = Faults.startedSince(called, index);
    if (started >= at_least and started < below) return;
    std.debug.print("attempt {d} started {d} ms after the call, expected at least {d} and below {d}\n", .{ index, started, at_least, below });
    return error.TestUnexpectedResult;
}

test "HTTP connect budget ends DNS and TCP with their typed failures before any send" {
    for ([_]Faults.Mode{ .slow_dns, .stalled_single }) |mode| {
        var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing });
        defer threaded.deinit();
        var vtable: Io.VTable = undefined;
        const io = faultIo(&threaded, &vtable, mode);
        // The budget ends inside the phase each mode stalls in.
        Faults.arrival = if (mode == .slow_dns) .dns else .connect;
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, io);
        engine.lookup = Faults.lookup;
        defer engine.deinit();
        var output: [8]u8 = undefined;
        var source: Io.Event = .unset;
        const url: []const u8 = if (mode == .slow_dns) "http://connect-budget.test/post" else "http://fixture.test/post";
        const result = engine.run(.{ .consumer = .completion, .isolation = .public, .cancellation = .event(&source), .budget = .{ .connect = .fromSeconds(30) } }, fetch, .{ url, "body", &output });
        try std.testing.expectEqual(@as(@TypeOf(result.outcome), .{ .failed = if (mode == .slow_dns) error.DnsFailed else error.ConnectFailed }), result.outcome);
        try std.testing.expectEqual(contract.Send.not_sent, result.send);
        try expectDiagnosedOutcome(result);
        try std.testing.expectEqual(@as(contract.Phase, if (mode == .slow_dns) .resolve else .connect), result.diagnostic.?.phase);
        if (mode == .slow_dns) {
            try std.testing.expectEqual(@as(usize, 1), Faults.dns_active.load(.acquire));
            Faults.finish_dns.set(std.testing.io);
            Faults.dns_exited.waitUncancelable(std.testing.io);
        }
        try std.testing.expectEqual(@as(usize, 0), Faults.dns_active.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), Faults.active.load(.acquire));
        try std.testing.expectEqual(@as(usize, if (mode == .slow_dns) 0 else 1), Faults.attempts.load(.acquire));
    }
}

test "HTTP deadline releases engine and caller before a blocked DNS lookup returns" {
    var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    var vtable: Io.VTable = undefined;
    const io = faultIo(&threaded, &vtable, .slow_dns);
    // The deadline falls while the lookup is in flight.
    Faults.arrival = .dns;
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, io);
    engine.lookup = Faults.lookup;

    var output: [8]u8 = undefined;
    const result = engine.run(.{ .consumer = .metask, .isolation = .public, .budget = .{ .deadline = backstop(io) } }, fetch, .{ "http://deadline.test/post", "body", &output });
    try std.testing.expectEqual(@as(@TypeOf(result.outcome), .{ .failed = error.DeadlineExceeded }), result.outcome);
    try std.testing.expectEqual(contract.Send.not_sent, result.send);
    try expectDiagnosedOutcome(result);
    try std.testing.expectEqual(contract.Phase.resolve, result.diagnostic.?.phase);
    engine.deinit();
    try std.testing.expectEqual(@as(usize, 1), Faults.dns_active.load(.acquire));
    Faults.finish_dns.set(std.testing.io);
    Faults.dns_exited.waitUncancelable(std.testing.io);
    try std.testing.expectEqual(@as(usize, 0), Faults.dns_active.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), Faults.attempts.load(.acquire));
}

test "HTTP lost POST response is never replayed and retains may-sent evidence" {
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    var server: Server = .{ .listener = &listener, .mode = .lost };
    var serving = try std.testing.io.concurrent(Server.run, .{&server});
    defer serving.cancel(std.testing.io);
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/post", .{listener.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var output: [8]u8 = undefined;
    const result = engine.run(.{ .consumer = .metask, .isolation = .public, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(3), .clock = .boot }) } }, fetch, .{ url, "body", &output });
    try std.testing.expectError(error.ReadFailed, result.outcome.completed);
    serving.await(std.testing.io);
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    try std.testing.expectEqual(@as(usize, 1), server.requests);
    try std.testing.expectEqual(contract.Send.may_have_been_sent, result.send);
    // A failure the called function returned is diagnosed like a selected one.
    try expectDiagnosedOutcome(result);
    try std.testing.expectEqual(contract.Phase.head, result.diagnostic.?.phase);
}

test "HTTP no capacity and preexisting controls refuse work without sending" {
    for (0..4) |capacity| {
        var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing, .concurrent_limit = .limited(capacity) });
        defer threaded.deinit();
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, threaded.io());
        defer engine.deinit();
        var state: Io.Event = .unset;
        var output: [8]u8 = undefined;
        const control: http.Control = .{ .consumer = .completion, .isolation = .public, .cancellation = .event(&state), .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(3), .clock = .boot }) } };
        const result = engine.run(control, fetch, .{ "http://127.0.0.1:1/post", "body", &output });
        if (result.outcome == .completed) try std.testing.expectError(error.ResourceLimit, result.outcome.completed) else try std.testing.expectEqual(error.ResourceLimit, result.outcome.failed);
        try std.testing.expectEqual(contract.Send.not_sent, result.send);
        var records: log.testing.Records = .{ .only = .@"http.request_failed" };
        engine.log_sink = records.sink();
        state.set(std.testing.io);
        const cancelled = engine.run(control, fetch, .{ "http://127.0.0.1:1/post", "body", &output });
        try std.testing.expectEqual(error.Cancelled, cancelled.outcome.failed);
        try std.testing.expectEqual(0, records.count);
        try std.testing.expectEqual(contract.Send.not_sent, cancelled.send);
    }
}

test "HTTP selected complete result survives cancellation in loser cleanup" {
    const Fixture = struct {
        state: std.atomic.Value(u32) = .init(0),
        waiting: Io.Event = .unset,
        fn requested(context: *const anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(context));
            return self.state.load(.acquire) != 0;
        }
        fn wait(io: Io, context: *const anyopaque) Io.Cancelable!void {
            const self: *@This() = @ptrCast(@alignCast(@constCast(context)));
            self.waiting.set(io);
            Io.sleep(io, .fromSeconds(30), .awake) catch {
                self.state.store(1, .release);
                return error.Canceled;
            };
        }
        fn complete(op: *http.Operation, self: *@This()) u8 {
            self.waiting.waitUncancelable(op.io());
            return 42;
        }
    };
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var fixture: Fixture = .{};
    const result = engine.run(.{ .consumer = .metask, .isolation = .public, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(30), .clock = .awake }) }, .cancellation = .{ .context = &fixture, .requested_fn = Fixture.requested, .wait_fn = Fixture.wait } }, Fixture.complete, .{&fixture});
    try std.testing.expectEqual(@as(u8, 42), result.outcome.completed);
    try std.testing.expectEqual(@as(u32, 1), fixture.state.load(.acquire));
}

fn authorizedFetch(operation: *http.Operation, url: []const u8, token: []const u8, output: []u8) http.Error!Reply {
    var headers = [_]std.http.Header{.{ .name = "Authorization", .value = token }};
    var request = try operation.open(.GET, std.Uri.parse(url) catch return error.InvalidRequest, .{ .headers = &headers });
    defer request.deinit();
    try request.send(null);
    var response = try request.receiveHead();
    const bytes = try request.readAll(&response, output);
    return .{ .status = @intFromEnum(response.head.status), .length = bytes.len };
}

test "HTTP reuses an owner's connection across token rotation and retires stale idle sockets" {
    for ([_]bool{ false, true }) |close_first| {
        const pool = try Pool.create(.{ .connections = if (close_first) 2 else 1, .close_first = close_first });
        defer pool.destroy();
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, std.testing.io);
        defer engine.deinit();
        var url_buffer: [64]u8 = undefined;
        const url = pool.url(&url_buffer);
        var reused: [3]bool = undefined;
        for (&reused, 0..) |*value, index| {
            // The stale idle socket must be visible before the probe runs.
            if (close_first and index == 1) try pool.waitClosed(0);
            var output: [8]u8 = undefined;
            const result = engine.run(.{ .consumer = .completion, .isolation = .public, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(3), .clock = .boot }) } }, authorizedFetch, .{ url, if (index == 2) "Bearer second" else "Bearer first", &output });
            try std.testing.expectEqual(@as(u16, 200), (try result.outcome.completed).status);
            value.* = result.reused;
        }
        // A rotated token keeps the owner's isolation and its connection.
        try std.testing.expectEqualSlices(bool, if (close_first) &.{ false, false, true } else &.{ false, true, true }, &reused);
        try std.testing.expectEqual(@as(usize, if (close_first) 2 else 1), pool.accepted.load(.acquire));
        try std.testing.expectEqual(@as(?anyerror, null), pool.failure);
    }
}

// Keep-alive peer serving each accepted connection on its own thread until the
/// client closes it. Counts connections and requests, and records which
/// connection served each request.
const Pool = struct {
    listener: Io.net.Server,
    options: Options,
    accepted: std.atomic.Value(usize) = .init(0),
    requests: std.atomic.Value(usize) = .init(0),
    served_by: [64]usize = @splat(0),
    closed: [16]std.atomic.Value(bool) = @splat(.init(false)),
    failure: ?anyerror = null,
    acceptor: ?Io.Future(void) = null,

    const Action = enum {
        respond,
        /// Read the request head, then close without any response byte.
        drop,
        /// Send part of a response head, then close.
        truncate,
        /// Send the head and part of the body, cancel the client through
        /// `cancel_on_drop`, then wait for the client to close.
        stall,
        /// Read the request head and answer nothing until the client closes.
        silent,
    };

    const Options = struct {
        /// Exactly how many connections the peer accepts before it stops.
        connections: usize,
        /// The first connection closes right after its first response.
        close_first: bool = false,
        /// What the peer does with the nth request on the nth connection.
        action: *const fn (connection: usize, request: usize) Action = respondAlways,
        /// Sent as the Keep-Alive header of every response.
        keep_alive: ?[]const u8 = null,
        /// Every response body.
        body: []const u8 = "{}",
        first_response_head: ?[]const u8 = null,
    };

    fn respondAlways(_: usize, _: usize) Action {
        return .respond;
    }

    /// All a `.stall` peer ever sends.
    const stalled_answer = "HTTP/1.1 200 OK\r\nContent-Length: 64\r\n\r\npartial";

    /// Set by a test so the peer cancels the client as it drops a request.
    var cancel_on_drop: ?*Io.Event = null;

    fn create(options: Options) !*Pool {
        const self = try std.testing.allocator.create(Pool);
        errdefer std.testing.allocator.destroy(self);
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        self.* = .{ .listener = try address.listen(std.testing.io, .{}), .options = options };
        self.acceptor = try std.testing.io.concurrent(acceptAll, .{self});
        return self;
    }

    /// The engine must have closed every pooled connection (deinit) first, so
    /// every accepted connection has ended. An acceptor still waiting for a
    /// connection the engine never made is cancelled, not waited for.
    fn destroy(self: *Pool) void {
        if (self.acceptor) |*acceptor| acceptor.cancel(std.testing.io);
        self.listener.deinit(std.testing.io);
        std.testing.allocator.destroy(self);
    }

    fn url(self: *Pool, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "http://127.0.0.1:{d}/fixture", .{self.listener.socket.address.getPort()}) catch unreachable;
    }

    fn acceptAll(self: *Pool) void {
        var threads: [16]?std.Thread = @splat(null);
        defer for (threads) |thread| if (thread) |value| value.join();
        for (0..self.options.connections) |index| {
            const stream = self.listener.accept(std.testing.io) catch |err| {
                self.failure = err;
                return;
            };
            _ = self.accepted.fetchAdd(1, .acq_rel);
            threads[index] = std.Thread.spawn(.{}, serve, .{ self, stream, index }) catch |err| {
                stream.close(std.testing.io);
                self.failure = err;
                return;
            };
        }
    }

    fn serve(self: *Pool, stream: Io.net.Stream, index: usize) void {
        defer {
            stream.close(std.testing.io);
            self.closed[index].store(true, .release);
        }
        var reads: [4096]u8 = undefined;
        var writes: [4096]u8 = undefined;
        var reader = stream.reader(std.testing.io, &reads);
        var writer = stream.writer(std.testing.io, &writes);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var served: usize = 0;
        while (true) : (served += 1) {
            var request = server.receiveHead() catch return;
            const number = self.requests.fetchAdd(1, .acq_rel);
            if (number < self.served_by.len) self.served_by[number] = index;
            switch (self.options.action(index, served)) {
                .respond => {},
                .drop => {
                    if (cancel_on_drop) |state| state.set(std.testing.io);
                    return;
                },
                .truncate => {
                    writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Le") catch {};
                    writer.interface.flush() catch {};
                    return;
                },
                .silent => {
                    _ = reader.interface.discardRemaining() catch {};
                    return;
                },
                .stall => {
                    writer.interface.writeAll(stalled_answer) catch return;
                    writer.interface.flush() catch return;
                    if (cancel_on_drop) |state| {
                        state.set(std.testing.io);
                    }
                    _ = reader.interface.discardRemaining() catch {};
                    return;
                },
            }
            if (served == 0) if (self.options.first_response_head) |head| {
                writer.interface.writeAll(head) catch return;
                writer.interface.flush() catch return;
                continue;
            };
            // A client that leaves in the middle of its body gets no answer: std
            // asserts that an answered body was all there.
            if (request.head.content_length) |length| request.readerExpectNone(&.{}).discardAll64(length) catch return;
            const keep_alive: []const std.http.Header = if (self.options.keep_alive) |value| &.{.{ .name = "Keep-Alive", .value = value }} else &.{};
            request.respond(self.options.body, .{ .keep_alive = true, .extra_headers = keep_alive }) catch return;
            if (index == 0 and self.options.close_first) return;
        }
    }

    fn waitClosed(self: *Pool, index: usize) !void {
        for (0..400) |_| {
            if (self.closed[index].load(.acquire)) return;
            Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
        }
        return error.TestUnexpectedResult;
    }
};

fn plainGet(operation: *http.Operation, url: []const u8, output: []u8) http.Error!Reply {
    var request = try operation.open(.GET, std.Uri.parse(url) catch return error.InvalidRequest, .{});
    defer request.deinit();
    try request.send(null);
    var response = try request.receiveHead();
    const bytes = try request.readAll(&response, output);
    return .{ .status = @intFromEnum(response.head.status), .length = bytes.len };
}

fn runScoped(engine: *http.Engine, url: []const u8, scope: []const u8) !bool {
    var output: [8]u8 = undefined;
    const result = engine.run(.{ .consumer = .mcp, .isolation = .of(.mcp_server, scope), .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(5), .clock = .awake }) } }, plainGet, .{ url, &output });
    try std.testing.expectEqual(@as(u16, 200), (try result.outcome.completed).status);
    return result.reused;
}

test "HEAD, 204 and 304 finish at the head and reuse the same socket" {
    const Empty = struct {
        fn read(operation: *http.Operation, url: []const u8, method: std.http.Method) http.Error!usize {
            var request = try operation.open(method, std.Uri.parse(url) catch return error.InvalidRequest, .{});
            defer request.deinit();
            try request.send(null);
            var response = try request.receiveHead();
            var output: [1]u8 = undefined;
            return (try request.readAll(&response, &output)).len;
        }
    };
    for ([_][]const u8{ "200 OK", "204 No Content", "304 Not Modified" }, 0..) |status, index| {
        var head_buffer: [128]u8 = undefined;
        const head = try std.fmt.bufPrint(&head_buffer, "HTTP/1.1 {s}\r\nContent-Length: 98\r\nContent-Encoding: gzip\r\n\r\n", .{status});
        const pool = try Pool.create(.{ .connections = 1, .first_response_head = head });
        defer pool.destroy();
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, std.testing.io);
        defer engine.deinit();
        var url_buffer: [64]u8 = undefined;
        const url = pool.url(&url_buffer);
        const result = engine.run(laneControl(&engine, false), Empty.read, .{ url, @as(std.http.Method, if (index == 0) .HEAD else .GET) });
        try std.testing.expectEqual(@as(usize, 0), try result.outcome.completed);
        var output: [8]u8 = undefined;
        const next = engine.run(laneControl(&engine, false), plainGet, .{ url, &output });
        try std.testing.expect(next.reused);
        try std.testing.expectEqual(@as(usize, 2), (try next.outcome.completed).length);
        try std.testing.expectEqual(@as(usize, 1), pool.accepted.load(.acquire));
    }
}

test "HTTP alternating scopes keep their own pooled connections" {
    const pool = try Pool.create(.{ .connections = 2 });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    // Runs before the pool joins its connection threads.
    defer engine.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = pool.url(&url_buffer);
    var reused: [6]bool = undefined;
    for (&reused, 0..) |*value, index| value.* = try runScoped(&engine, url, if (index % 2 == 0) "a" else "b");
    try std.testing.expectEqualSlices(bool, &.{ false, false, true, true, true, true }, &reused);
    try std.testing.expectEqual(@as(usize, 2), pool.accepted.load(.acquire));
    try std.testing.expectEqual(@as(?anyerror, null), pool.failure);
    // Scope "a" always lands on the first connection, "b" on the second.
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 0, 1, 0, 1 }, pool.served_by[0..6]);
}

test "HTTP isolation keys separate owners and namespaces without retaining identities" {
    const a = http.Isolation.of(.mcp_server, "server-1");
    try std.testing.expect(a.eql(.of(.mcp_server, "server-1")));
    try std.testing.expect(!a.eql(.of(.mcp_server, "server-2")));
    try std.testing.expect(!a.eql(.of(.completion_source, "server-1")));
    try std.testing.expect(!a.eql(.public));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.asBytes(&a), "server-1") == null);
}

fn retireDuringBody(operation: *http.Operation, url: []const u8, output: []u8) http.Error!Reply {
    var request = try operation.open(.GET, std.Uri.parse(url) catch return error.InvalidRequest, .{});
    defer request.deinit();
    try request.send(null);
    var response = try request.receiveHead();
    // The owner's identity ends while its request is still in flight.
    operation.engine.retire(operation.control.isolation);
    const bytes = try request.readAll(&response, output);
    return .{ .status = @intFromEnum(response.head.status), .length = bytes.len };
}

test "HTTP retire closes idle connections now and in-flight ones on release" {
    const pool = try Pool.create(.{ .connections = 4 });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = pool.url(&url_buffer);
    try std.testing.expect(!try runScoped(&engine, url, "a"));
    try std.testing.expect(!try runScoped(&engine, url, "b"));
    try std.testing.expect(try runScoped(&engine, url, "a"));
    engine.retire(.of(.mcp_server, "a"));
    try pool.waitClosed(0);
    try std.testing.expect(try runScoped(&engine, url, "b"));
    try std.testing.expect(!try runScoped(&engine, url, "a"));
    var output: [8]u8 = undefined;
    const result = engine.run(.{ .consumer = .mcp, .isolation = .of(.mcp_server, "a"), .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(5), .clock = .awake }) } }, retireDuringBody, .{ url, &output });
    try std.testing.expectEqual(@as(u16, 200), (try result.outcome.completed).status);
    try std.testing.expect(result.reused);
    try pool.waitClosed(2);
    try std.testing.expect(!try runScoped(&engine, url, "a"));
    try std.testing.expectEqual(@as(usize, 4), pool.accepted.load(.acquire));
    try std.testing.expect(!pool.closed[1].load(.acquire));
}

test "HTTP keeps at most two idle connections per origin and evicts the oldest" {
    const pool = try Pool.create(.{ .connections = 4 });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    // Runs before the pool joins its connection threads.
    defer engine.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = pool.url(&url_buffer);
    var reused: [6]bool = undefined;
    for (&reused, [_][]const u8{ "a", "b", "c", "c", "b", "a" }) |*value, scope| value.* = try runScoped(&engine, url, scope);
    // The third idle connection evicted the oldest (scope "a").
    try pool.waitClosed(0);
    try std.testing.expectEqualSlices(bool, &.{ false, false, false, true, true, false }, &reused);
    try std.testing.expectEqual(@as(usize, 4), pool.accepted.load(.acquire));
}

test "HTTP evicts the least recently used slot only when every slot holds a connection" {
    const origins = http.Engine.slot_count + 1;
    var pools: [origins]*Pool = undefined;
    var created: usize = 0;
    defer for (pools[0..created]) |pool| pool.destroy();
    for (&pools, 0..) |*pool, index| {
        pool.* = try Pool.create(.{ .connections = if (index == 0) 2 else 1 });
        created += 1;
    }
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var urls: [origins][64]u8 = undefined;
    for (&pools, 0..) |pool, index| try std.testing.expect(!try runScoped(&engine, pool.url(&urls[index]), "a"));
    // One origin more than there are slots: the last evicted the first.
    try pools[0].waitClosed(0);
    try std.testing.expect(try runScoped(&engine, pools[1].url(&urls[1]), "a"));
    try std.testing.expect(!try runScoped(&engine, pools[0].url(&urls[0]), "a"));
    try std.testing.expectEqual(@as(usize, 2), pools[0].accepted.load(.acquire));
}

test "HTTP refreshes the TLS clock on every new connection and rescans roots when due" {
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    const url = try std.fmt.allocPrint(std.testing.allocator, "https://127.0.0.1:{d}/post", .{listener.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var scanned: [3]?Io.Clock.Timestamp = undefined;
    var clocks: [3]Io.Timestamp = undefined;
    for (0..3) |round| {
        if (round == 2) for (&engine.slots) |*slot| if (slot.ca_scanned) |value| {
            slot.ca_scanned = value.subDuration(.{ .raw = .fromSeconds(301), .clock = value.clock });
        };
        var server: TlsReject = .{ .listener = &listener, .delay = .fromNanoseconds(0) };
        var serving = try std.testing.io.concurrent(TlsReject.run, .{&server});
        defer serving.cancel(std.testing.io);
        var output: [8]u8 = undefined;
        const result = engine.run(.{ .consumer = .metask, .isolation = .public, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(5), .clock = .awake }) } }, fetch, .{ url, "body", &output });
        try std.testing.expectError(error.TlsFailed, result.outcome.completed);
        serving.await(std.testing.io);
        // A refused handshake leaves no idle connection: slot 0 is chosen again.
        scanned[round] = engine.slots[0].ca_scanned;
        clocks[round] = engine.slots[0].client.now.?;
    }
    try std.testing.expect(scanned[0] != null);
    try std.testing.expectEqual(scanned[0].?.raw.nanoseconds, scanned[1].?.raw.nanoseconds);
    try std.testing.expect(scanned[2].?.raw.nanoseconds > scanned[1].?.raw.nanoseconds);
    try std.testing.expect(clocks[1].nanoseconds > clocks[0].nanoseconds);
    try std.testing.expect(clocks[2].nanoseconds > clocks[1].nanoseconds);
}

fn methodFetch(operation: *http.Operation, url: []const u8, method: std.http.Method, output: []u8) http.Error!Reply {
    var request = try operation.open(method, std.Uri.parse(url) catch return error.InvalidRequest, .{});
    defer request.deinit();
    try request.send(if (method == .POST) "body" else null);
    var response = try request.receiveHead();
    const bytes = try request.readAll(&response, output);
    return .{ .status = @intFromEnum(response.head.status), .length = bytes.len };
}

fn runMethod(engine: *http.Engine, url: []const u8, method: std.http.Method) http.Result(http.Error!Reply) {
    var output: [8]u8 = undefined;
    return engine.run(.{ .consumer = .mcp, .isolation = .public, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(5), .clock = .awake }) } }, methodFetch, .{ url, method, &output });
}

fn expectFailureRecord(records: *const log.testing.Records, result: http.Result(http.Error!Reply), consumer: http.Consumer, phase: contract.Phase, cause: contract.Cause, origin: log.Origin) !void {
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"http.request_failed", .info, .{
        .http_request = result.http_request,
        .summary = .{ .consumer = @tagName(consumer), .phase = @tagName(phase), .status = null, .cause = @tagName(cause), .retried = false, .reused = false },
        .send = @tagName(result.send),
        .elapsed_ms = result.diagnostic.?.elapsed_ms,
        .addresses = 1,
        .attempted = 1,
        .tls = 0,
        .connect = @intFromBool(cause == .connect_failed),
        .capped = 0,
        .origin = @tagName(origin),
    });
}

test "HTTP refused connection and malformed response each emit one failure" {
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var records: log.testing.Records = .{ .only = .@"http.request_failed" };
    engine.log_sink = records.sink();
    const refused = runMethod(&engine, "http://127.0.0.1:0/private-log-sentinel", .GET);
    try std.testing.expectError(error.ConnectFailed, refused.outcome.completed);
    try expectFailureRecord(&records, refused, .mcp, .connect, .connect_failed, .environment);

    records.count = 0;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var answer: OneAnswer = .{ .listener = try address.listen(std.testing.io, .{}), .head = "NOT-HTTP private-log-sentinel\r\n\r\n", .pieces = &.{} };
    defer answer.listener.deinit(std.testing.io);
    var buffer: [96]u8 = undefined;
    const url = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}/private-log-sentinel", .{answer.listener.socket.address.getPort()});
    var serving = try std.testing.io.concurrent(OneAnswer.run, .{&answer});
    defer serving.cancel(std.testing.io);
    const malformed = runMethod(&engine, url, .GET);
    try std.testing.expectError(error.InvalidResponse, malformed.outcome.completed);
    serving.await(std.testing.io);
    try std.testing.expectEqual(@as(?anyerror, null), answer.failure);
    try expectFailureRecord(&records, malformed, .mcp, .head, .invalid_response, .external_service);
}

/// The pooled connection fails on its second request; later ones respond.
fn dropSecond(connection: usize, request: usize) Pool.Action {
    return if (connection == 0 and request == 1) .drop else .respond;
}

fn truncateSecond(connection: usize, request: usize) Pool.Action {
    return if (connection == 0 and request == 1) .truncate else .respond;
}

fn dropAfterFirst(connection: usize, request: usize) Pool.Action {
    return if (connection == 0 and request == 0) .respond else .drop;
}

fn dropAlways(_: usize, _: usize) Pool.Action {
    return .drop;
}

test "HTTP retries a replayable request once when a pooled connection closes before any response byte" {
    const pool = try Pool.create(.{ .connections = 2, .action = dropSecond });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = pool.url(&url_buffer);
    _ = try runMethod(&engine, url, .GET).outcome.completed;
    const result = runMethod(&engine, url, .GET);
    try std.testing.expectEqual(@as(u16, 200), (try result.outcome.completed).status);
    try std.testing.expect(result.reused and result.retried);
    try std.testing.expectEqual(@as(usize, 3), pool.requests.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), pool.accepted.load(.acquire));
}

test "HTTP never retries once response bytes arrived, for POST, or on a new connection" {
    for ([_]enum { truncated, post, fresh }{ .truncated, .post, .fresh }) |case| {
        const pool = try Pool.create(.{ .connections = 1, .action = switch (case) {
            .truncated => truncateSecond,
            .post => dropSecond,
            .fresh => dropAlways,
        } });
        defer pool.destroy();
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, std.testing.io);
        defer engine.deinit();
        var url_buffer: [64]u8 = undefined;
        const url = pool.url(&url_buffer);
        if (case != .fresh) _ = try runMethod(&engine, url, .GET).outcome.completed;
        const result = runMethod(&engine, url, if (case == .post) .POST else .GET);
        try std.testing.expectError(error.ReadFailed, result.outcome.completed);
        try std.testing.expect(!result.retried);
        try std.testing.expectEqual(case != .fresh, result.reused);
        try std.testing.expectEqual(contract.Send.may_have_been_sent, result.send);
        try std.testing.expectEqual(@as(usize, if (case == .fresh) 1 else 2), pool.requests.load(.acquire));
    }
}

test "HTTP retries at most once and never after the call was cancelled" {
    for ([_]bool{ false, true }) |cancel| {
        var state: Io.Event = .unset;
        Pool.cancel_on_drop = if (cancel) &state else null;
        defer Pool.cancel_on_drop = null;
        const pool = try Pool.create(.{ .connections = if (cancel) 1 else 2, .action = dropAfterFirst });
        defer pool.destroy();
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, std.testing.io);
        defer engine.deinit();
        var url_buffer: [64]u8 = undefined;
        const url = pool.url(&url_buffer);
        _ = try runMethod(&engine, url, .GET).outcome.completed;
        var output: [8]u8 = undefined;
        const result = engine.run(.{ .consumer = .mcp, .isolation = .public, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(5), .clock = .awake }) }, .cancellation = .event(&state) }, methodFetch, .{ url, std.http.Method.GET, &output });
        try std.testing.expect(result.reused);
        if (cancel) {
            // The peer cancels as it drops the request: no new connection.
            const failure: ?http.Error = switch (result.outcome) {
                .completed => |value| if (value) |_| null else |err| err,
                .failed => |err| err,
            };
            try std.testing.expectEqual(@as(?http.Error, error.Cancelled), failure);
            try std.testing.expect(!result.retried);
            try std.testing.expectEqual(@as(usize, 2), pool.requests.load(.acquire));
        } else {
            // The retry's connection drops it too: no third attempt.
            try std.testing.expectError(error.ReadFailed, result.outcome.completed);
            try std.testing.expect(result.retried);
            try std.testing.expectEqual(@as(usize, 3), pool.requests.load(.acquire));
        }
    }
}

test "HTTP retries a non-POST request whose first socket write accepted nothing" {
    for ([_]std.http.Method{ .DELETE, .POST }) |method| {
        var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing });
        defer threaded.deinit();
        var vtable: Io.VTable = undefined;
        const io = faultIo(&threaded, &vtable, .first_v4);
        const pool = try Pool.create(.{ .connections = if (method == .POST) 1 else 2 });
        defer pool.destroy();
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, io);
        defer engine.deinit();
        var url_buffer: [64]u8 = undefined;
        const url = pool.url(&url_buffer);
        _ = try runMethod(&engine, url, .GET).outcome.completed;
        Faults.failing_writes.store(1, .release);
        const result = runMethod(&engine, url, method);
        try std.testing.expect(result.reused);
        if (method == .POST) {
            try std.testing.expectError(error.WriteFailed, result.outcome.completed);
            try std.testing.expect(!result.retried);
            try std.testing.expectEqual(@as(usize, 1), pool.requests.load(.acquire));
        } else {
            try std.testing.expectEqual(@as(u16, 200), (try result.outcome.completed).status);
            try std.testing.expect(result.retried);
            try std.testing.expectEqual(@as(usize, 2), pool.requests.load(.acquire));
        }
    }
}

fn observeWrites(operation: *http.Operation, url: []const u8, fail_first: bool, wrote: *bool) http.Error!void {
    var request = try operation.open(.GET, std.Uri.parse(url) catch return error.InvalidRequest, .{});
    defer request.deinit();
    if (fail_first) Faults.failing_writes.store(1, .release);
    request.send(null) catch {};
    wrote.* = operation.slot.?.wrote;
}

test "HTTP write watch sees accepted bytes and only accepted bytes" {
    // Guards the drain interposition against std changes in both directions.
    for ([_]bool{ false, true }) |fail_first| {
        var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing });
        defer threaded.deinit();
        var vtable: Io.VTable = undefined;
        const io = faultIo(&threaded, &vtable, .first_v4);
        const pool = try Pool.create(.{ .connections = 1 });
        defer pool.destroy();
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, io);
        defer engine.deinit();
        var url_buffer: [64]u8 = undefined;
        const url = pool.url(&url_buffer);
        // Starts at the wrong answer: the watch must actively report.
        var wrote = fail_first;
        const result = engine.run(.{ .consumer = .mcp, .isolation = .public, .budget = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }) } }, observeWrites, .{ url, fail_first, &wrote });
        _ = try result.outcome.completed;
        try std.testing.expectEqual(!fail_first, wrote);
    }
}

/// The slot holding the only pooled connection.
fn pooledSlot(engine: *http.Engine) !*@TypeOf(engine.slots[0]) {
    var found: ?*@TypeOf(engine.slots[0]) = null;
    for (&engine.slots) |*slot| if (slot.client.connection_pool.free_len != 0) {
        if (found != null) return error.TestUnexpectedResult;
        found = slot;
    };
    return found orelse error.TestUnexpectedResult;
}

fn backdate(timestamp: *Io.Clock.Timestamp, milliseconds: i64) void {
    timestamp.* = timestamp.subDuration(.{ .raw = .fromMilliseconds(milliseconds), .clock = timestamp.clock });
}

test "HTTP reuse honors a server Keep-Alive timeout of 5 s minus a 1 s margin" {
    // The server announces Keep-Alive: timeout=5 and closes an idle connection
    // after 5 s. Idle time is advanced by backdating instead of waiting.
    const pool = try Pool.create(.{ .connections = 2, .keep_alive = "timeout=5, max=100" });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = pool.url(&url_buffer);
    try std.testing.expect(!try runScoped(&engine, url, "a"));
    const slot = try pooledSlot(&engine);
    try std.testing.expectEqual(@as(i96, 4 * std.time.ns_per_s), slot.idle_limit.nanoseconds);
    backdate(&slot.idle, 3500);
    try std.testing.expect(try runScoped(&engine, url, "a"));
    // Past 4 s: never probed, closed, replaced.
    backdate(&slot.idle, 4500);
    try std.testing.expect(!try runScoped(&engine, url, "a"));
    try pool.waitClosed(0);
    try std.testing.expectEqual(@as(usize, 2), pool.accepted.load(.acquire));
}

test "HTTP probe catches a server that closed within its Keep-Alive timeout" {
    const pool = try Pool.create(.{ .connections = 2, .keep_alive = "timeout=5", .close_first = true });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = pool.url(&url_buffer);
    try std.testing.expect(!try runScoped(&engine, url, "a"));
    try pool.waitClosed(0);
    backdate(&(try pooledSlot(&engine)).idle, 3500);
    // Still within 4 s, so it is probed: FIN, then a new connection.
    try std.testing.expect(!try runScoped(&engine, url, "a"));
    try std.testing.expectEqual(@as(usize, 2), pool.accepted.load(.acquire));
}

test "HTTP keeps no connection for a one second Keep-Alive and none past its lifetime" {
    for ([_]bool{ false, true }) |lifetime| {
        const pool = try Pool.create(.{ .connections = 2, .keep_alive = if (lifetime) null else "timeout=1" });
        defer pool.destroy();
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, std.testing.io);
        defer engine.deinit();
        var url_buffer: [64]u8 = undefined;
        const url = pool.url(&url_buffer);
        try std.testing.expect(!try runScoped(&engine, url, "a"));
        if (lifetime) backdate(&(try pooledSlot(&engine)).created, 301 * std.time.ms_per_s);
        try std.testing.expect(!try runScoped(&engine, url, "a"));
        try pool.waitClosed(0);
        try std.testing.expectEqual(@as(usize, 2), pool.accepted.load(.acquire));
    }
}

test "HTTP statistics count reuse per consumer and summaries carry no request data" {
    const pool = try Pool.create(.{ .connections = 3, .action = dropSecond });
    defer pool.destroy();
    var url_buffer: [64]u8 = undefined;
    const url = pool.url(&url_buffer);
    var records: log.testing.Records = .{};
    const stats = stats: {
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, std.testing.io);
        defer engine.deinit();
        engine.log_sink = records.sink();
        // New, then pooled but dropped and retried, then pooled again.
        _ = try runMethod(&engine, url, .GET).outcome.completed;
        _ = try runMethod(&engine, url, .GET).outcome.completed;
        _ = try runMethod(&engine, url, .GET).outcome.completed;
        // Another owner on the same origin, then retire it.
        try std.testing.expect(!try runScoped(&engine, url, "secret-principal"));
        engine.retire(.of(.mcp_server, "secret-principal"));
        break :stats engine.stats();
    };
    const mcp = stats.consumers.get(.mcp);
    try std.testing.expectEqual(@as(u64, 4), mcp.requests);
    try std.testing.expectEqual(@as(u64, 2), mcp.reused);
    try std.testing.expectEqual(@as(u64, 1), mcp.reuse_failed);
    try std.testing.expectEqual(@as(u64, 1), mcp.retried);
    try std.testing.expectEqual(@as(u64, 3), mcp.new_connections);
    try std.testing.expectEqual(@as(u64, 2), mcp.probe.get(.idle));
    try std.testing.expectEqual(@as(u64, 3), mcp.connect_ms.count());
    try std.testing.expectEqual(@as(u64, 1), mcp.head_ms_reused.count());
    try std.testing.expectEqual(@as(u64, 3), mcp.head_ms_new.count());
    try std.testing.expectEqual(@as(u64, 1), stats.retired);
    try std.testing.expectEqual(@as(u64, 0), stats.consumers.get(.metask).requests);

    try std.testing.expectEqual(2, records.count);
    try records.expect(0, .@"http.stats", .info, .{
        .consumer = "mcp",
        .requests = 4,
        .reused = 2,
        .reuse_failed = 1,
        .retried = 1,
        .new_connections = 3,
        .expired = 0,
        .evicted = 0,
        .probe = .{ .idle = 2, .fin = 0, .rst = 0, .extra_data = 0, .unknown = 0 },
        .connect_ms = expectedBuckets(mcp.connect_ms),
        .head_ms_new = expectedBuckets(mcp.head_ms_new),
        .head_ms_reused = expectedBuckets(mcp.head_ms_reused),
    });
    try records.expect(1, .@"http.connections_retired", .info, .{ .retired = 1 });
    var port: [8]u8 = undefined;
    for (records.entries[0..records.count]) |*entry| {
        for ([_][]const u8{ url, "127.0.0.1", "/fixture", "secret-principal", try std.fmt.bufPrint(&port, ":{d}", .{pool.listener.socket.address.getPort()}) }) |forbidden|
            try std.testing.expect(std.mem.indexOf(u8, entry.fields.json(), forbidden) == null);
    }
}

fn expectedBuckets(histogram: http.Histogram) log.HttpLatency {
    const b = histogram.buckets;
    return .{ .le_50ms = b[0], .le_100ms = b[1], .le_250ms = b[2], .le_500ms = b[3], .le_1000ms = b[4], .le_2000ms = b[5], .le_5000ms = b[6], .over_5000ms = b[7] };
}

test "HTTP hourly reports include only new activity, with no repeated final report" {
    const pool = try Pool.create(.{ .connections = 2 });
    defer pool.destroy();
    var records: log.testing.Records = .{};
    {
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, std.testing.io);
        defer engine.deinit();
        engine.log_sink = records.sink();
        var url_buffer: [64]u8 = undefined;
        const url = pool.url(&url_buffer);
        _ = try runMethod(&engine, url, .GET).outcome.completed;
        try std.testing.expectEqual(0, records.count);
        engine.retire(.public);
        for (0..2) |index| {
            engine.reported = engine.reported.addDuration(.{ .raw = .fromSeconds(-3600), .clock = engine.reported.clock });
            _ = try runMethod(&engine, url, .GET).outcome.completed;
            const cumulative = engine.stats().consumers.get(.mcp);
            try std.testing.expectEqual(2 + index, cumulative.requests);
            const first_period = index == 0;
            const record_index: usize = if (first_period) 0 else 2;
            try std.testing.expectEqual(index + 2, records.count);
            const reused = @intFromBool(!first_period);
            try records.expect(record_index, .@"http.stats", .info, .{
                .consumer = "mcp",
                .requests = @as(u64, if (first_period) 2 else 1),
                .reused = reused,
                .new_connections = @as(u64, if (first_period) 2 else 0),
                .reuse_failed = 0,
                .retried = 0,
                .expired = 0,
                .evicted = 0,
                .probe = .{ .idle = reused, .fin = 0, .rst = 0, .extra_data = 0, .unknown = 0 },
                .connect_ms = expectedBuckets(if (first_period) cumulative.connect_ms else .{}),
                .head_ms_new = expectedBuckets(if (first_period) cumulative.head_ms_new else .{}),
                .head_ms_reused = expectedBuckets(cumulative.head_ms_reused),
            });
            if (first_period) try records.expect(1, .@"http.connections_retired", .info, .{ .retired = 1 });
            const fields = try std.json.parseFromSlice(struct { period_s: i64 }, std.testing.allocator, records.entries[record_index].fields.json(), .{ .ignore_unknown_fields = true });
            defer fields.deinit();
            try std.testing.expect(fields.value.period_s >= 3600);
        }
        engine.reported = engine.reported.addDuration(.{ .raw = .fromSeconds(-3600), .clock = engine.reported.clock });
    }
    try std.testing.expectEqual(3, records.count);
}

/// Backing allocator that records every release and whether any released
/// byte was still non-zero. Used from engine worker threads.
const Observed = struct {
    releases: std.atomic.Value(usize) = .init(0),
    dirty: std.atomic.Value(bool) = .init(false),

    fn allocator(self: *Observed) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Observed = @ptrCast(@alignCast(context));
        for (memory) |byte| if (byte != 0) self.dirty.store(true, .release);
        _ = self.releases.fetchAdd(1, .acq_rel);
        std.testing.allocator.rawFree(memory, alignment, ret_addr);
    }
};

fn secretFetch(operation: *http.Operation, url: []const u8, output: []u8) http.Error!Reply {
    var headers = [_]std.http.Header{.{ .name = "Authorization", .value = "Bearer request-secret" }};
    var request = try operation.open(.GET, std.Uri.parse(url) catch return error.InvalidRequest, .{ .headers = &headers });
    defer request.deinit();
    try request.send(null);
    var response = try request.receiveHead();
    const bytes = try request.readAll(&response, output);
    return .{ .status = @intFromEnum(response.head.status), .length = bytes.len };
}

fn runSecret(engine: *http.Engine, url: []const u8, isolation: http.Isolation, cancellation: ?http.Cancellation) http.Result(http.Error!Reply) {
    var output: [64]u8 = undefined;
    return engine.run(.{ .consumer = .metask, .isolation = isolation, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(5), .clock = .awake }) }, .cancellation = cancellation }, secretFetch, .{ url, &output });
}

test "HTTP pooled connections keep neither the request head nor the response body" {
    const pool = try Pool.create(.{ .connections = 1, .body = "{\"token\":\"response-secret\"}" });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = pool.url(&url_buffer);
    _ = try runSecret(&engine, url, .public, null).outcome.completed;
    const slot = try pooledSlot(&engine);
    const connection: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", slot.client.connection_pool.free.first.?));
    const buffers = [_][]const u8{ connection.writer().buffer, connection.stream_writer.interface.buffer, connection.reader().buffer, connection.stream_reader.interface.buffer };
    for (buffers) |buffer| for ([_][]const u8{ "request-secret", "response-secret", "Authorization" }) |secret|
        try std.testing.expect(std.mem.indexOf(u8, buffer, secret) == null);
    // Still a clean, reusable connection.
    try std.testing.expect(runSecret(&engine, url, .public, null).reused);
}

test "HTTP engine frees connections through the wiping allocator on failure, cancellation and eviction" {
    var observed: Observed = .{};
    var state: Io.Event = .unset;
    Pool.cancel_on_drop = &state;
    defer Pool.cancel_on_drop = null;
    const Script = struct {
        // Connection 0 fails at once, 1 stalls mid-body, the rest respond.
        fn action(connection: usize, _: usize) Pool.Action {
            return switch (connection) {
                0 => .drop,
                1 => .stall,
                else => .respond,
            };
        }
    };
    const pool = try Pool.create(.{ .connections = 5, .action = Script.action });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(observed.allocator(), std.testing.io);
    var engine_live = true;
    defer if (engine_live) engine.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = pool.url(&url_buffer);

    var released = observed.releases.load(.acquire);
    try std.testing.expectError(error.ReadFailed, runSecret(&engine, url, .public, null).outcome.completed);
    try std.testing.expect(observed.releases.load(.acquire) > released);

    // The drop above also tripped the shared cancellation hook.
    state.reset();
    released = observed.releases.load(.acquire);
    const cancelled = runSecret(&engine, url, .public, .event(&state));
    try std.testing.expectEqual(error.Cancelled, cancelled.outcome.failed);
    try pool.waitClosed(1);
    try std.testing.expect(observed.releases.load(.acquire) > released);

    // Retire, then expiry, each close a pooled connection.
    _ = try runSecret(&engine, url, .of(.metask_account, "a"), null).outcome.completed;
    released = observed.releases.load(.acquire);
    engine.retire(.of(.metask_account, "a"));
    try pool.waitClosed(2);
    try std.testing.expect(observed.releases.load(.acquire) > released);
    _ = try runSecret(&engine, url, .of(.metask_account, "b"), null).outcome.completed;
    backdate(&(try pooledSlot(&engine)).idle, 31 * std.time.ms_per_s);
    released = observed.releases.load(.acquire);
    // The owner's next lease closes its expired connection and opens another.
    try std.testing.expect(!runSecret(&engine, url, .of(.metask_account, "b"), null).reused);
    try pool.waitClosed(3);
    try std.testing.expect(observed.releases.load(.acquire) > released);

    engine_live = false;
    engine.deinit();
    try std.testing.expect(!observed.dirty.load(.acquire));
}

test "HTTP saturated ordinary work leaves capacity for a held MCP continuation" {
    const Held = struct {
        engine: *http.Engine,
        entered: Io.Semaphore = .{ .permits = 0 },
        release: Io.Event = .unset,
        fn wait(op: *http.Operation, self: *@This()) u8 {
            self.entered.post(op.io());
            self.release.waitUncancelable(op.io());
            return 1;
        }
        fn run(self: *@This()) http.Result(u8) {
            return self.engine.run(.{ .consumer = .mcp, .isolation = .public, .budget = .{ .deadline = .fromNow(self.engine.io, .{ .raw = .fromSeconds(30), .clock = .awake }) } }, wait, .{self});
        }
        fn complete(_: *http.Operation) u8 {
            return 42;
        }
    };
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var held: Held = .{ .engine = &engine };
    var workers: [http.Engine.request_limit]Io.Future(http.Result(u8)) = undefined;
    var started: usize = 0;
    defer {
        held.release.set(engine.io);
        for (workers[0..started]) |*worker| _ = worker.await(engine.io);
    }
    for (&workers) |*worker| {
        worker.* = try engine.io.concurrent(Held.run, .{&held});
        started += 1;
    }
    for (0..workers.len) |_| try held.entered.wait(engine.io);
    const refused = engine.run(.{ .consumer = .mcp, .isolation = .public, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(30), .clock = .awake }) } }, Held.complete, .{});
    try std.testing.expectEqual(error.ResourceLimit, refused.outcome.failed);
    try std.testing.expectEqual(contract.Send.not_sent, refused.send);
    try std.testing.expectEqual(contract.Phase.admission, refused.diagnostic.?.phase);
    try std.testing.expectEqual(contract.Cause.resource_limit, refused.diagnostic.?.cause);
    const continuation = engine.run(.{ .consumer = .mcp, .isolation = .public, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(30), .clock = .awake }) }, .continuation = true }, Held.complete, .{});
    try std.testing.expectEqual(@as(u8, 42), continuation.outcome.completed);
    try std.testing.expect(continuation.diagnostic == null);
}

fn freshPost(operation: *http.Operation, url: []const u8, pause: Io.Duration, output: []u8) http.Error!Reply {
    var request = try operation.open(.POST, std.Uri.parse(url) catch return error.InvalidRequest, .{ .fresh = true });
    defer request.deinit();
    // A pause before the send is no part of the answer's budget.
    Io.sleep(std.testing.io, pause, .awake) catch return error.Cancelled;
    try request.send("grant");
    var response = try request.receiveHead();
    const bytes = try request.readAll(&response, output);
    return .{ .status = @intFromEnum(response.head.status), .length = bytes.len };
}

fn phasedPost(engine: *http.Engine, url: []const u8, response: Io.Duration, pause: Io.Duration, output: []u8) http.Result(http.Error!Reply) {
    return engine.run(.{
        .consumer = .metask,
        .isolation = .public,
        .budget = .{ .phased = .{ .connect = .fromSeconds(3), .response = response } },
    }, freshPost, .{ url, pause, output });
}

test "HTTP fresh request connects anew beside an idle pooled connection" {
    const pool = try Pool.create(.{ .connections = 2 });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = pool.url(&url_buffer);
    var output: [8]u8 = undefined;
    const pooled = engine.run(.{ .consumer = .metask, .isolation = .public, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(3), .clock = .boot }) } }, plainGet, .{ url, &output });
    try std.testing.expectEqual(@as(u16, 200), (try pooled.outcome.completed).status);
    const result = phasedPost(&engine, url, .fromSeconds(3), .fromMilliseconds(0), &output);
    try std.testing.expectEqual(@as(u16, 200), (try result.outcome.completed).status);
    try std.testing.expect(!result.reused);
    try std.testing.expectEqual(@as(usize, 2), pool.accepted.load(.acquire));
}

fn silentAlways(_: usize, _: usize) Pool.Action {
    return .silent;
}

test "HTTP phased budget bounds the answer from its send, not from admission" {
    const pool = try Pool.create(.{ .connections = 1, .action = silentAlways });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var records: log.testing.Records = .{ .only = .@"http.request_failed" };
    engine.log_sink = records.sink();
    var url_buffer: [64]u8 = undefined;
    var output: [8]u8 = undefined;
    // The pause before the send is longer than the answer's whole budget.
    const result = phasedPost(&engine, pool.url(&url_buffer), .fromMilliseconds(200), .fromMilliseconds(300), &output);
    try std.testing.expectEqual(error.DeadlineExceeded, result.outcome.failed);
    try std.testing.expectEqual(contract.Send.may_have_been_sent, result.send);
    try expectFailureRecord(&records, result, .metask, .head, .deadline_exceeded, .unknown);
}

const HeldCall = struct {
    engine: *http.Engine,
    standing: bool,
    entered: Io.Semaphore = .{ .permits = 0 },
    release: Io.Event = .unset,

    fn wait(op: *http.Operation, self: *@This()) u8 {
        self.entered.post(op.io());
        self.release.waitUncancelable(op.io());
        return 1;
    }
    fn run(self: *@This()) http.Result(u8) {
        return self.engine.run(laneControl(self.engine, self.standing), wait, .{self});
    }
    fn complete(_: *http.Operation) u8 {
        return 42;
    }
};

fn laneControl(engine: *http.Engine, standing: bool) http.Control {
    return .{ .consumer = .inbox, .isolation = .public, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(30), .clock = .awake }) }, .standing = standing };
}

test "HTTP standing reads have a lane of their own beside ordinary capacity" {
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var ordinary: HeldCall = .{ .engine = &engine, .standing = false };
    var standing: HeldCall = .{ .engine = &engine, .standing = true };
    var ordinary_workers: [http.Engine.request_limit]Io.Future(http.Result(u8)) = undefined;
    var standing_workers: [http.Engine.standing_limit]Io.Future(http.Result(u8)) = undefined;
    var ordinary_started: usize = 0;
    var standing_started: usize = 0;
    defer {
        ordinary.release.set(engine.io);
        standing.release.set(engine.io);
        for (ordinary_workers[0..ordinary_started]) |*worker| _ = worker.await(engine.io);
        for (standing_workers[0..standing_started]) |*worker| _ = worker.await(engine.io);
    }
    // Ordinary capacity is full: a standing read is still admitted.
    for (&ordinary_workers) |*worker| {
        worker.* = try engine.io.concurrent(HeldCall.run, .{&ordinary});
        ordinary_started += 1;
    }
    for (0..ordinary_workers.len) |_| try ordinary.entered.wait(engine.io);
    try std.testing.expectEqual(error.ResourceLimit, engine.run(laneControl(&engine, false), HeldCall.complete, .{}).outcome.failed);
    try std.testing.expectEqual(@as(u8, 42), engine.run(laneControl(&engine, true), HeldCall.complete, .{}).outcome.completed);
    // Two standing reads at once; a third is refused before anything is sent.
    for (&standing_workers) |*worker| {
        worker.* = try engine.io.concurrent(HeldCall.run, .{&standing});
        standing_started += 1;
    }
    for (0..standing_workers.len) |_| try standing.entered.wait(engine.io);
    const refused = engine.run(laneControl(&engine, true), HeldCall.complete, .{});
    try std.testing.expectEqual(error.ResourceLimit, refused.outcome.failed);
    try std.testing.expectEqual(contract.Send.not_sent, refused.send);
    try std.testing.expectEqual(contract.Phase.admission, refused.diagnostic.?.phase);
    // Held standing reads take none of the ordinary capacity: once ordinary
    // work ends, all of it is there again.
    ordinary.release.set(engine.io);
    for (ordinary_workers[0..ordinary_started]) |*worker| try std.testing.expectEqual(@as(u8, 1), worker.await(engine.io).outcome.completed);
    ordinary_started = 0;
    ordinary.release = .unset;
    for (&ordinary_workers) |*worker| {
        worker.* = try engine.io.concurrent(HeldCall.run, .{&ordinary});
        ordinary_started += 1;
    }
    for (0..ordinary_workers.len) |_| try ordinary.entered.wait(engine.io);
    try std.testing.expectEqual(error.ResourceLimit, engine.run(laneControl(&engine, false), HeldCall.complete, .{}).outcome.failed);
    // A continuation answers a held stream and is never one itself.
    var both = laneControl(&engine, true);
    both.continuation = true;
    try std.testing.expectEqual(error.InvalidRequest, engine.run(both, HeldCall.complete, .{}).outcome.failed);
}

/// Counts what reaches it through a small buffer, and refuses past `limit`.
const CountingSink = struct {
    writer: Io.Writer,
    total: usize = 0,
    drains: usize = 0,
    limit: usize = std.math.maxInt(usize),

    fn init(buffer: []u8, limit: usize) CountingSink {
        return .{ .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer }, .limit = limit };
    }
    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *CountingSink = @alignCast(@fieldParentPtr("writer", w));
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| consumed += bytes.len;
        consumed += data[data.len - 1].len * splat;
        self.total += w.end + consumed;
        self.drains += 1;
        w.end = 0;
        if (self.total > self.limit) return error.WriteFailed;
        return consumed;
    }
};

fn streamedGet(operation: *http.Operation, url: []const u8, sink: *CountingSink) http.Error!u16 {
    var request = try operation.open(.GET, std.Uri.parse(url) catch return error.InvalidRequest, .{});
    defer request.deinit();
    try request.send(null);
    var response = try request.receiveHead();
    try request.stream(&response, &sink.writer);
    return @intFromEnum(response.head.status);
}

fn runStreamed(engine: *http.Engine, url: []const u8, sink: *CountingSink, cancellation: ?http.Cancellation) http.Result(http.Error!u16) {
    var control = laneControl(engine, true);
    if (cancellation != null) control.budget = .{ .connect = .fromSeconds(5) };
    control.cancellation = cancellation;
    return engine.run(control, streamedGet, .{ url, sink });
}

test "HTTP streams a body into its reader's sink, which may refuse the rest" {
    const body = "0123456789abcdef" ** 8192;
    const pool = try Pool.create(.{ .connections = 1, .body = body });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = pool.url(&url_buffer);
    var buffer: [16]u8 = undefined;
    var sink: CountingSink = .init(&buffer, std.math.maxInt(usize));
    const result = runStreamed(&engine, url, &sink, null);
    try std.testing.expectEqual(@as(u16, 200), try result.outcome.completed);
    try std.testing.expectEqual(body.len, sink.total);
    try std.testing.expect(sink.drains > 1);
    // A fully read answer leaves a clean connection, reusable by anyone.
    var refusing: CountingSink = .init(&buffer, 100);
    const refused = runStreamed(&engine, url, &refusing, null);
    try std.testing.expect(refused.reused);
    try std.testing.expectError(error.ResponseTooLarge, refused.outcome.completed);
    try std.testing.expectEqual(contract.Cause.response_too_large, refused.diagnostic.?.cause);
}

test "HTTP hands each piece of a streamed body to its sink when it arrives, however large the sink's buffer" {
    const Pieces = struct {
        listener: Io.net.Server,
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }
        fn serve(self: *@This()) !void {
            var connection = try self.listener.accept(std.testing.io);
            defer connection.close(std.testing.io);
            var reads: [4096]u8 = undefined;
            var writes: [4096]u8 = undefined;
            var reader = connection.reader(std.testing.io, &reads);
            var writer = connection.writer(std.testing.io, &writes);
            var server: std.http.Server = .init(&reader.interface, &writer.interface);
            _ = try server.receiveHead();
            try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\n");
            try writer.interface.flush();
            for ([_][]const u8{ "abc", "def", "ghi" }) |piece| {
                try Io.sleep(std.testing.io, .fromMilliseconds(50), .awake);
                try writer.interface.writeAll(piece);
                try writer.interface.flush();
            }
        }
    };
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var pieces: Pieces = .{ .listener = try address.listen(std.testing.io, .{}) };
    defer pieces.listener.deinit(std.testing.io);
    var serving = try std.testing.io.concurrent(Pieces.run, .{&pieces});
    defer serving.cancel(std.testing.io);
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/pieces", .{pieces.listener.socket.address.getPort()});
    var buffer: [4096]u8 = undefined;
    var sink: CountingSink = .init(&buffer, std.math.maxInt(usize));
    const result = runStreamed(&engine, url, &sink, null);
    try std.testing.expectEqual(@as(u16, 200), try result.outcome.completed);
    serving.await(std.testing.io);
    try std.testing.expectEqual(@as(?anyerror, null), pieces.failure);
    try std.testing.expectEqual(@as(usize, 9), sink.total);
    try std.testing.expect(sink.drains >= 3);
}

/// Answers one request with `head` and then `pieces`, each flushed after a
/// pause, and closes the connection.
const OneAnswer = struct {
    listener: Io.net.Server,
    head: []const u8,
    pieces: []const []const u8,
    failure: ?anyerror = null,
    fn run(self: *@This()) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }
    fn serve(self: *@This()) !void {
        var connection = try self.listener.accept(std.testing.io);
        defer connection.close(std.testing.io);
        var reads: [4096]u8 = undefined;
        var writes: [4096]u8 = undefined;
        var reader = connection.reader(std.testing.io, &reads);
        var writer = connection.writer(std.testing.io, &writes);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        _ = try server.receiveHead();
        try writer.interface.writeAll(self.head);
        try writer.interface.flush();
        for (self.pieces) |piece| {
            try Io.sleep(std.testing.io, .fromMilliseconds(30), .awake);
            try writer.interface.writeAll(piece);
            try writer.interface.flush();
        }
    }

    const Answered = struct { failure: ?http.Error, cause: ?contract.Cause, length: usize };

    /// Streams the answer, or reads it whole when `whole` is set.
    fn ask(head: []const u8, pieces: []const []const u8, whole: bool) !Answered {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var answer: OneAnswer = .{ .listener = try address.listen(std.testing.io, .{}), .head = head, .pieces = pieces };
        defer answer.listener.deinit(std.testing.io);
        var serving = try std.testing.io.concurrent(OneAnswer.run, .{&answer});
        defer serving.cancel(std.testing.io);
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, std.testing.io);
        defer engine.deinit();
        var url_buffer: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/", .{answer.listener.socket.address.getPort()});
        var answered: Answered = undefined;
        var phase: ?contract.Phase = null;
        if (whole) {
            var output: [256]u8 = undefined;
            const read = engine.run(laneControl(&engine, false), fetch, .{ url, null, &output });
            const reply: http.Error!Reply = switch (read.outcome) {
                .completed => |value| value,
                .failed => |err| err,
            };
            answered = if (reply) |value| .{ .failure = null, .cause = null, .length = value.length } else |err| .{ .failure = err, .cause = read.diagnostic.?.cause, .length = 0 };
            if (read.diagnostic) |diagnostic| phase = diagnostic.phase;
        } else {
            var buffer: [64]u8 = undefined;
            var sink: CountingSink = .init(&buffer, std.math.maxInt(usize));
            const read = runStreamed(&engine, url, &sink, null);
            const status: http.Error!u16 = switch (read.outcome) {
                .completed => |value| value,
                .failed => |err| err,
            };
            answered = if (status) |_| .{ .failure = null, .cause = null, .length = sink.total } else |err| .{ .failure = err, .cause = read.diagnostic.?.cause, .length = sink.total };
            if (read.diagnostic) |diagnostic| phase = diagnostic.phase;
        }
        // A call that failed before its request went out never reached the
        // peer, which would wait for it forever; leaving cancels that wait.
        if (phase) |value| switch (value) {
            .admission, .resolve, .connect, .tls => return error.PeerNotReached,
            .send, .head, .body, .complete => {},
        };
        serving.await(std.testing.io);
        try std.testing.expectEqual(@as(?anyerror, null), answer.failure);
        return answered;
    }
};

test "HTTP a body its connection cuts short is a failed read; one without framing ends with its connection" {
    for ([_]bool{ false, true }) |whole| {
        const cut = try OneAnswer.ask("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n", &.{"abc"}, whole);
        try std.testing.expectEqual(@as(?http.Error, error.ReadFailed), cut.failure);
        try std.testing.expectEqual(@as(?contract.Cause, .read_failed), cut.cause);
        const unframed = try OneAnswer.ask("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n", &.{"abc"}, whole);
        try std.testing.expectEqual(@as(?http.Error, null), unframed.failure);
        try std.testing.expectEqual(@as(usize, 3), unframed.length);
    }
    // A gzip body ends before its chunked framing does: the last chunk,
    // sent later, is still read, and the answer is complete.
    const text = "hello";
    var gzip: [10 + 5 + text.len + 8]u8 = undefined;
    @memcpy(gzip[0..10], &[_]u8{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff });
    @memcpy(gzip[10..15], &[_]u8{ 1, text.len, 0, ~@as(u8, text.len), 0xff });
    @memcpy(gzip[15..][0..text.len], text);
    std.mem.writeInt(u32, gzip[15 + text.len ..][0..4], std.hash.Crc32.hash(text), .little);
    std.mem.writeInt(u32, gzip[19 + text.len ..][0..4], text.len, .little);
    var chunk: [64]u8 = undefined;
    const first = try std.fmt.bufPrint(&chunk, "{x}\r\n{s}\r\n", .{ gzip.len, &gzip });
    const gzipped = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Encoding: gzip\r\n\r\n";
    const framed = try OneAnswer.ask(gzipped, &.{ first, "0\r\n\r\n" }, false);
    try std.testing.expectEqual(@as(?http.Error, null), framed.failure);
    try std.testing.expectEqual(text.len, framed.length);
    const cut_gzip = try OneAnswer.ask(gzipped, &.{first}, false);
    try std.testing.expectEqual(@as(?http.Error, error.ReadFailed), cut_gzip.failure);
}

test "HTTP enforces the 64 KiB whole-head limit including the terminator" {
    const prefix = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nX-Padding: ";
    const head = try std.testing.allocator.alloc(u8, 64 * 1024 + 1);
    defer std.testing.allocator.free(head);
    for (0..2) |extra| {
        const n = 64 * 1024 + extra;
        @memcpy(head[0..prefix.len], prefix);
        @memset(head[prefix.len .. n - 4], 'p');
        @memcpy(head[n - 4 .. n], "\r\n\r\n");
        const answer = try OneAnswer.ask(head[0..n], &.{}, true);
        try std.testing.expectEqual(@as(?http.Error, if (extra == 0) null else error.InvalidResponse), answer.failure);
    }
}

test "HTTP distinguishes truncated chunk framing from malformed framing" {
    const head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
    for ([_]bool{ false, true }) |whole| {
        for ([_][]const u8{ "3\r\nabc\r\n", "3\r\nabc\r\n0\r\nX-Trailer: t\r\n" }) |short| {
            const answer = try OneAnswer.ask(head, &.{short}, whole);
            try std.testing.expectEqual(@as(?http.Error, error.ReadFailed), answer.failure);
        }
        const trailers = try OneAnswer.ask(head, &.{"3\r\nabc\r\n0\r\nX-Count: 3\r\n\r\n"}, whole);
        try std.testing.expectEqual(@as(?http.Error, null), trailers.failure);
        const bad_trailer = try OneAnswer.ask(head, &.{"3\r\nabc\r\n0\r\nbad trailer\r\n\r\n"}, whole);
        try std.testing.expectEqual(@as(?http.Error, error.InvalidResponse), bad_trailer.failure);
        const malformed = try OneAnswer.ask(head, &.{"3\r\nabcXX"}, whole);
        try std.testing.expectEqual(@as(?http.Error, error.InvalidResponse), malformed.failure);
    }
}

fn stallAlways(_: usize, _: usize) Pool.Action {
    return .stall;
}

test "HTTP a cancelled standing read wakes from its blocked read and keeps no connection" {
    var state: Io.Event = .unset;
    Pool.cancel_on_drop = &state;
    defer Pool.cancel_on_drop = null;
    const pool = try Pool.create(.{ .connections = 1, .action = stallAlways });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var url_buffer: [64]u8 = undefined;
    var buffer: [16]u8 = undefined;
    var sink: CountingSink = .init(&buffer, std.math.maxInt(usize));
    // The peer sends part of the body, then cancels the client and waits:
    // only the cancel can end the read.
    const result = runStreamed(&engine, pool.url(&url_buffer), &sink, .event(&state));
    try std.testing.expectEqual(error.Cancelled, result.outcome.failed);
    try pool.waitClosed(0);
    for (&engine.slots) |*slot| try std.testing.expectEqual(@as(usize, 0), slot.client.connection_pool.free_len);
}

test "HTTP field syntax and managed names" {
    for ([_]struct { []const u8, bool }{
        .{ "x-Token_123", true }, .{ "!#$%&'*+-.^_", true }, .{ "|~", true },
        .{ "", false },           .{ "has space", false },   .{ ":", false },
        .{ "(", false },          .{ "a\x00", false },       .{ "\xff", false },
    }) |case| try std.testing.expectEqual(case[1], contract.validHeaderName(case[0]));
    try std.testing.expect(contract.validHeaderName(&.{0x60}));
    try std.testing.expect(contract.validHeaderValue(""));
    for (0..256) |n| {
        const byte: u8 = @intCast(n);
        const expected = (byte >= 0x20 and byte != 0x7f) or byte == '\t';
        try std.testing.expectEqual(expected, contract.validHeaderValue(&.{ 'x', byte, 'y' }));
        if (byte == ' ' or byte == '\t') {
            try std.testing.expect(!contract.validHeaderValue(&.{ byte, 'x' }));
            try std.testing.expect(!contract.validHeaderValue(&.{ 'x', byte }));
        }
    }
    for (managed_names) |name| try std.testing.expect(contract.isEngineManagedHeader(name));
    for ([_][]const u8{ "X-Host", "Connection-Type", "Authorization", "Content-Type", "Accept", "" }) |name|
        try std.testing.expect(!contract.isEngineManagedHeader(name));
}

const managed_names = [_][]const u8{
    "hOsT",    "CONTENT-length", "Transfer-ENCODING", "connection",      "KEEP-alive", "Te",
    "trailer", "upGRADE",        "Proxy-CONNECTION",  "Accept-encoding", "user-AGENT",
};

test "HTTP invalid headers stop at admission before lookup or connect" {
    const Check = struct {
        fn lookup(_: ?*anyopaque, _: Io.net.HostName, _: *Io.Queue(Io.net.HostName.LookupResult), _: Io.net.HostName.LookupOptions) Io.net.HostName.LookupError!void {
            @panic("invalid headers reached name resolution");
        }
        fn connect(_: ?*anyopaque, _: *const Io.net.IpAddress, _: Io.net.IpAddress.ConnectOptions) Io.net.IpAddress.ConnectError!Io.net.Socket {
            @panic("invalid headers reached TCP");
        }
        fn open(operation: *http.Operation, options: http.Operation.Options) http.Error!void {
            var request = try operation.open(.GET, comptime std.Uri.parse("http://fixture.test/") catch unreachable, options);
            defer request.deinit();
        }
        fn rejected(engine: *http.Engine, options: http.Operation.Options) !void {
            const result = engine.run(.{ .consumer = .office_component, .isolation = .public, .budget = .{ .deadline = backstop(engine.io) } }, open, .{options});
            try std.testing.expectEqual(contract.Cause.invalid_request, result.diagnostic.?.cause);
            try std.testing.expectEqual(contract.Phase.admission, result.diagnostic.?.phase);
            try std.testing.expectEqual(contract.Send.not_sent, result.send);
        }
    };
    var vtable = std.testing.io.vtable.*;

    vtable.netConnectIp = Check.connect;
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, .{ .userdata = std.testing.io.userdata, .vtable = &vtable });
    engine.lookup = Check.lookup;
    defer engine.deinit();
    for (managed_names) |name| try Check.rejected(&engine, .{ .headers = &.{.{ .name = name, .value = "test" }} });
    for ([_][]const u8{ "", "a b", "a:", "a\x00", "a(", "\xff" }) |name|
        try Check.rejected(&engine, .{ .headers = &.{.{ .name = name, .value = "test" }} });
    for ([_][]const u8{ "\r", "\n", "\x00", "x\x1fy", "\x7f", " x", "x ", "\tx", "x\t" }) |value| {
        try Check.rejected(&engine, .{ .headers = &.{.{ .name = "X-Test", .value = value }} });
        inline for (@typeInfo(std.http.Client.Request.Headers).@"struct".fields) |field| {
            var options: http.Operation.Options = .{};
            @field(options.standard_headers, field.name) = .{ .override = value };
            try Check.rejected(&engine, options);
        }
    }
}

test "connect budget alone refuses admission and boot time expires connections across suspend" {
    const Clock = struct {
        var slept: std.atomic.Value(bool) = .init(false);
        fn now(_: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
            const value = clock.now(std.testing.io);
            return if (clock == .boot and slept.load(.acquire)) value.addDuration(.fromSeconds(7200)) else value;
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    const io: Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const pool = try Pool.create(.{ .connections = 2 });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, io);
    defer engine.deinit();
    var output: [16]u8 = undefined;
    const refused = engine.run(.{ .consumer = .completion, .isolation = .public, .budget = .{ .connect = .fromSeconds(1) } }, plainGet, .{ "http://fixture.test/", &output });
    try std.testing.expectEqual(error.InvalidRequest, refused.outcome.failed);
    try std.testing.expectEqual(contract.Send.not_sent, refused.send);

    var url_buffer: [64]u8 = undefined;
    const url = pool.url(&url_buffer);
    try std.testing.expect(!(try runScoped(&engine, url, "sleep")));
    Clock.slept.store(true, .release);
    try std.testing.expect(!(try runScoped(&engine, url, "sleep")));
}

test "progress budget ends a blocked upload or body read in the stalled phase" {
    const idle = comptime Io.Duration.fromMilliseconds(150);
    const Stall = struct {
        var received: usize = 0;

        /// The one transfer that stalls: exactly the idle budget passes on a
        /// frozen clock, once the progress watch sleeps on it, and nothing else
        /// moves it. A call not ended by that gets another error in the end.
        fn stalled() Io.Cancelable!void {
            try Faults.pass(.zero);
            Faults.advanceBy(idle);
            try Io.sleep(Faults.original, .fromSeconds(5), .awake);
        }
        fn write(_: ?*anyopaque, _: Io.net.Socket.Handle, _: []const u8, _: []const []const u8, _: usize) Io.net.Stream.Writer.Error!usize {
            try stalled();
            return error.NetworkDown;
        }
        fn read(userdata: ?*anyopaque, handle: Io.net.Socket.Handle, data: [][]u8) Io.net.Stream.Reader.Error!usize {
            if (received == Pool.stalled_answer.len) {
                try stalled();
                return error.NetworkDown;
            }
            const count = try Faults.original.vtable.netRead(userdata, handle, data);
            received += count;
            return count;
        }
    };
    inline for (.{ false, true }) |upload| {
        const pool = try Pool.create(.{ .connections = 1, .action = stallAlways });
        defer pool.destroy();
        var threaded: Io.Threaded = .init(std.testing.allocator, .{});
        defer threaded.deinit();
        var vtable: Io.VTable = undefined;
        const io = faultIo(&threaded, &vtable, .direct);
        Faults.freeze();
        Stall.received = 0;
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, io);
        defer engine.deinit();
        if (upload) engine.socket_vtable.netWrite = Stall.write else engine.socket_vtable.netRead = Stall.read;
        var output: [64]u8 = undefined;
        var url_buffer: [64]u8 = undefined;
        const result = engine.run(.{ .consumer = .feedback, .isolation = .public, .budget = .{ .progress = .{
            .connect = .fromSeconds(3),
            .idle = idle,
        } } }, fetch, .{ pool.url(&url_buffer), @as(?[]const u8, if (upload) "upload" else null), &output });
        try std.testing.expectEqual(error.DeadlineExceeded, result.outcome.failed);
        try std.testing.expectEqual(if (upload) contract.Phase.send else contract.Phase.body, result.diagnostic.?.phase);
    }
}

test "DNS on a fresh retry is bounded after the original connect timer released it" {
    const Dns = struct {
        var calls: std.atomic.Value(u32) = .init(0);
        var release: Io.Event = .unset;
        var exited: Io.Event = .unset;
        fn lookup(_: ?*anyopaque, _: Io.net.HostName, q: *Io.Queue(Io.net.HostName.LookupResult), _: Io.net.HostName.LookupOptions) Io.net.HostName.LookupError!void {
            const retry = calls.fetchAdd(1, .acq_rel) != 0;
            defer if (retry) exited.set(std.testing.io);
            defer q.close(std.testing.io);
            if (retry) release.waitUncancelable(std.testing.io);
            q.putOne(std.testing.io, .{ .address = .{ .ip4 = .loopback(0) } }) catch return error.Canceled;
        }
    };
    const pool = try Pool.create(.{ .connections = 1, .action = dropSecond });
    defer pool.destroy();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    engine.lookup = Dns.lookup;
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://retry.test:{d}/", .{pool.listener.socket.address.getPort()});
    var source: Io.Event = .unset;
    const control: http.Control = .{ .consumer = .completion, .isolation = .public, .cancellation = .event(&source), .budget = .{ .connect = .fromMilliseconds(500) } };
    var body: [64]u8 = undefined;
    _ = try engine.run(control, plainGet, .{ url, &body }).outcome.completed;
    // The lookup is let go only once the call has returned: it did not wait for it.
    const result = engine.run(control, plainGet, .{ url, &body });
    Dns.release.set(std.testing.io);
    try Dns.exited.waitTimeout(std.testing.io, .{ .duration = .{ .clock = .boot, .raw = .fromSeconds(3) } });
    try std.testing.expect(result.retried);
    try std.testing.expectError(error.DnsFailed, completedReply(result));
}

test "a slow upload and download outlive the idle budget while socket bytes advance" {
    // Each transfer takes 30 ms on a frozen clock, so a runner that stalls
    // between two of them uses up none of the idle budget.
    const Slow = struct {
        fn write(userdata: ?*anyopaque, handle: Io.net.Socket.Handle, header: []const u8, data: []const []const u8, splat: usize) Io.net.Stream.Writer.Error!usize {
            try Faults.pass(.fromMilliseconds(30));
            const piece = if (header.len > 0) header else piece: {
                for (data, 0..) |part, i| {
                    if (part.len > 0 and (i + 1 < data.len or splat > 0)) break :piece part;
                }
                return 0;
            };
            return Faults.original.vtable.netWrite(userdata, handle, piece[0..@min(32, piece.len)], &.{""}, 1);
        }
        fn read(userdata: ?*anyopaque, handle: Io.net.Socket.Handle, data: [][]u8) Io.net.Stream.Reader.Error!usize {
            try Faults.pass(.fromMilliseconds(30));
            var short = [_][]u8{data[0][0..@min(16, data[0].len)]};
            return Faults.original.vtable.netRead(userdata, handle, &short);
        }
    };
    const bytes = "0123456789abcdef" ** 40;
    const pool = try Pool.create(.{ .connections = 1, .body = bytes });
    defer pool.destroy();
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var vtable: Io.VTable = undefined;
    const io = faultIo(&threaded, &vtable, .direct);
    Faults.freeze();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, io);
    defer engine.deinit();
    engine.socket_vtable.netRead = Slow.read;
    engine.socket_vtable.netWrite = Slow.write;
    var url_buffer: [64]u8 = undefined;
    var output: [bytes.len]u8 = undefined;
    const control: http.Control = .{ .consumer = .feedback, .isolation = .public, .budget = .{ .progress = .{ .connect = .fromSeconds(5), .idle = .fromMilliseconds(350) } } };
    const reply = try completedReply(engine.run(control, fetch, .{ pool.url(&url_buffer), @as(?[]const u8, bytes), &output }));
    try std.testing.expectEqual(bytes.len, reply.length);
    try std.testing.expectEqualStrings(bytes, &output);
    try std.testing.expect(Faults.frozen_ns.load(.acquire) > 350 * std.time.ns_per_ms);
}

test "equal-sized chunks keep a buffered socket read alive past its idle budget" {
    const io = std.testing.io;
    const count = 48;
    const payload = "ping";
    // OneAnswer flushes each piece separately, 30 ms apart. Chunk headers
    // refill the socket reader after the preceding chunk has been consumed.
    const pieces = [_][]const u8{"4\r\n" ++ payload ++ "\r\n"} ** count ++ [_][]const u8{"0\r\n\r\n"};
    const loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server: OneAnswer = .{
        .listener = try loopback.listen(io, .{}),
        .head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
        .pieces = &pieces,
    };
    defer server.listener.deinit(io);
    var serving = try io.concurrent(OneAnswer.serve, .{&server});
    defer serving.cancel(io) catch {};
    // No read brings more than one piece, and each takes 30 ms on a frozen
    // clock: a runner that stalls uses up none of the idle budget.
    const Slow = struct {
        fn read(userdata: ?*anyopaque, handle: Io.net.Socket.Handle, data: [][]u8) Io.net.Stream.Reader.Error!usize {
            try Faults.pass(.fromMilliseconds(30));
            var short = [_][]u8{data[0][0..@min(pieces[0].len, data[0].len)]};
            return Faults.original.vtable.netRead(userdata, handle, &short);
        }
    };
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var vtable: Io.VTable = undefined;
    const engine_io = faultIo(&threaded, &vtable, .direct);
    Faults.freeze();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, engine_io);
    defer engine.deinit();
    engine.socket_vtable.netRead = Slow.read;
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/", .{server.listener.socket.address.getPort()});
    var output: [count * payload.len]u8 = undefined;
    const idle: Io.Duration = .fromMilliseconds(500);
    const reply = try completedReply(engine.run(.{ .consumer = .completion, .isolation = .public, .budget = .{ .progress = .{
        .connect = .fromSeconds(5),
        .idle = idle,
    } } }, plainGet, .{ url, &output }));
    try std.testing.expectEqual(@as(u16, 200), reply.status);
    try std.testing.expectEqualStrings(payload ** count, output[0..reply.length]);
    try std.testing.expect(Faults.frozen_ns.load(.acquire) > idle.nanoseconds);
    try serving.await(io);
}

test "an answer that never stops arriving ends at the call's cap, however long it is not idle" {
    const io = std.testing.io;
    const Endless = struct {
        const head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
        const piece = "4\r\nping\r\n";
        const cap: Io.Duration = .fromSeconds(2);
        var sent: usize = 0;
        /// Takes the request and stays until the engine closes the connection.
        fn serve(listener: *Io.net.Server) !void {
            var connection = try listener.accept(std.testing.io);
            defer connection.close(std.testing.io);
            var reads: [4096]u8 = undefined;
            var writes: [4096]u8 = undefined;
            var reader = connection.reader(std.testing.io, &reads);
            var writer = connection.writer(std.testing.io, &writes);
            var server: std.http.Server = .init(&reader.interface, &writer.interface);
            _ = try server.receiveHead();
            _ = reader.interface.takeByte() catch return;
        }
        fn discard(operation: *http.Operation, url: []const u8) http.Error!void {
            var request = try operation.open(.GET, std.Uri.parse(url) catch return error.InvalidRequest, .{});
            defer request.deinit();
            try request.send(null);
            var response = try request.receiveHead();
            var buffer: [64]u8 = undefined;
            var sink: Io.Writer.Discarding = .init(&buffer);
            try request.stream(&response, &sink.writer);
        }
        /// The answer, one piece more on every read for as long as it is read.
        /// Each read takes 30 ms on the frozen clock, far inside the idle
        /// budget. The one that reaches the cap waits for the engine to end the
        /// call; an engine that does not is let go after a real while.
        fn read(_: ?*anyopaque, _: Io.net.Socket.Handle, data: [][]u8) Io.net.Stream.Reader.Error!usize {
            Faults.advanceBy(.fromMilliseconds(30));
            if (Faults.frozen_ns.load(.acquire) >= cap.nanoseconds) {
                try Io.sleep(Faults.original, .fromSeconds(30), .awake);
                return error.ConnectionResetByPeer;
            }
            const part = data[0][0..@min(data[0].len, piece.len)];
            for (part) |*byte| {
                byte.* = if (sent < head.len) head[sent] else piece[(sent - head.len) % piece.len];
                sent += 1;
            }
            return part.len;
        }
    };
    Endless.sent = 0;
    const loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try loopback.listen(io, .{});
    defer listener.deinit(io);
    var serving = try io.concurrent(Endless.serve, .{&listener});
    defer serving.cancel(io) catch {};
    var threaded: Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    var vtable: Io.VTable = undefined;
    const engine_io = faultIo(&threaded, &vtable, .direct);
    Faults.freeze();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, engine_io);
    defer engine.deinit();
    engine.socket_vtable.netRead = Endless.read;
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/", .{listener.socket.address.getPort()});
    const result = engine.run(.{ .consumer = .completion, .isolation = .public, .budget = .{ .progress = .{
        .connect = .fromSeconds(5),
        .idle = .fromMilliseconds(500),
        .deadline = .fromNow(engine.io, .{ .raw = Endless.cap, .clock = .boot }),
    } } }, Endless.discard, .{url});
    try std.testing.expect(result.outcome == .failed);
    try std.testing.expectEqual(error.DeadlineExceeded, result.outcome.failed);
    try std.testing.expectEqual(contract.Phase.body, result.diagnostic.?.phase);
    try serving.await(io);
}

test "a suspend jump expires a blocked network read on the next boot clock check" {
    const Sleep = struct {
        var jumped: std.atomic.Value(bool) = .init(false);
        fn now(_: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
            const value = clock.now(std.testing.io);
            return if (clock == .boot and jumped.load(.acquire)) value.addDuration(.fromSeconds(7200)) else value;
        }
        fn read(_: ?*anyopaque, _: Io.net.Socket.Handle, _: [][]u8) Io.net.Stream.Reader.Error!usize {
            jumped.store(true, .release);
            // Far longer than the next check takes, and a different failure if
            // that does not come: the idle budget alone is a minute.
            try Io.sleep(std.testing.io, .fromSeconds(30), .awake);
            return 0;
        }
    };
    const pool = try Pool.create(.{ .connections = 1, .action = silentAlways });
    defer pool.destroy();
    var vtable = std.testing.io.vtable.*;
    vtable.now = Sleep.now;
    vtable.netRead = Sleep.read;
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, .{ .userdata = std.testing.io.userdata, .vtable = &vtable });
    defer engine.deinit();
    var output: [16]u8 = undefined;
    var url_buffer: [64]u8 = undefined;
    const result = engine.run(.{ .consumer = .office_component, .isolation = .public, .budget = .{ .progress = .{
        .connect = .fromSeconds(30),
        .idle = .fromSeconds(60),
    } } }, plainGet, .{ pool.url(&url_buffer), &output });
    try std.testing.expectEqual(error.DeadlineExceeded, result.outcome.failed);
    try std.testing.expectEqual(contract.Phase.head, result.diagnostic.?.phase);
}

test "HTTP sends a body as it is read, whole and between its two ends" {
    const Body = struct {
        listener: *Io.net.Server,
        bytes: []const u8,
        received: bool = false,

        fn serve(self: *@This()) void {
            self.receive() catch {};
        }
        fn receive(self: *@This()) !void {
            var connection = try self.listener.accept(std.testing.io);
            defer connection.close(std.testing.io);
            var reads: [4096]u8 = undefined;
            var writes: [4096]u8 = undefined;
            var reader = connection.reader(std.testing.io, &reads);
            var writer = connection.writer(std.testing.io, &writes);
            var server: std.http.Server = .init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            var buffer: [1024]u8 = undefined;
            const whole = try request.readerExpectNone(&buffer).allocRemaining(std.testing.allocator, .unlimited);
            defer std.testing.allocator.free(whole);
            self.received = whole.len == self.bytes.len + 2 and whole[0] == '<' and std.mem.eql(u8, whole[1 .. whole.len - 1], self.bytes) and whole[whole.len - 1] == '>';
            try request.respond("{}", .{ .keep_alive = false });
        }
        fn send(operation: *http.Operation, url: []const u8, bytes: []const u8) http.Error!u16 {
            var request = try operation.open(.POST, std.Uri.parse(url) catch return error.InvalidRequest, .{});
            defer request.deinit();
            var source: Io.Reader = .fixed(bytes);
            try request.sendFrom("<", &source, bytes.len, ">");
            return @intFromEnum((try request.receiveHead()).head.status);
        }
    };
    const io = std.testing.io;
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, io);
    defer engine.deinit();
    const bytes = try std.testing.allocator.alloc(u8, 200_000);
    defer std.testing.allocator.free(bytes);
    for (bytes, 0..) |*byte, index| byte.* = @truncate(index *% 31);
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var body: Body = .{ .listener = &listener, .bytes = bytes };
    var serving = try io.concurrent(Body.serve, .{&body});
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/files", .{listener.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    const result = engine.run(.{ .consumer = .knowledge, .isolation = .public, .budget = .{ .progress = .{ .connect = .fromSeconds(20), .idle = .fromSeconds(20) } } }, Body.send, .{ url, bytes });
    serving.await(io);
    try std.testing.expectEqual(200, try result.outcome.completed);
    try std.testing.expect(body.received);
}
