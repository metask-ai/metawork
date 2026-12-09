//! Only this pre-send effect may outlive a call. All state reachable by a
//! resolver thread, including the Io used by std lookup, belongs to it or
//! to the process. No Engine allocator, task stack or application Io escapes.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Host = Io.net.HostName;
const Address = Io.net.IpAddress;
const Queue = Io.Queue(Host.LookupResult);

pub const Lookup = @FieldType(Io.VTable, "netLookup");
// In Zig 0.16 x64 Debug, lookupHosts and its nested wToPrefixedFileW
// alone require 263472 + 1049856 bytes before entering DnsQueryEx.
const stack_size = if (builtin.os.tag == .windows) 2 * 1024 * 1024 else 512 * 1024;
const allocator = std.heap.page_allocator;
var threaded: Io.Threaded = .init_single_threaded;
var lock: Io.Mutex = .init;
var pending: std.DoublyLinkedList = .{};
var draining = false;

pub fn systemLookup(_: ?*anyopaque, host: Host, queue: *Queue, options: Host.LookupOptions) Host.LookupError!void {
    // A native thread has no Io.Threaded worker TLS. On Windows std supplies
    // no completion routine to DnsQueryEx. On Darwin Syscall.start takes its
    // no-current-thread path around libc getaddrinfo.
    return host.lookup(threaded.io(), queue, options);
}

pub const Addresses = struct {
    values: [16]Address = undefined,
    count: usize = 0,

    fn add(self: *Addresses, value: Address) void {
        if (self.count == self.values.len) return;
        for (self.values[0..self.count]) |a| if (a.eql(&value)) return;
        self.values[self.count] = value;
        self.count += 1;
    }
};

pub const Query = struct {
    node: std.DoublyLinkedList.Node = .{},
    name: [Host.max_len]u8,
    len: usize,
    lane: usize,
    lookup: Lookup,
    subscribers: usize = 1,
    done: Io.Event = .unset,
    queue: Queue,
    buffer: [16]Host.LookupResult = undefined,
    result: Addresses = .{},

    pub fn subscribe(host: Host, lane: usize, limit: usize, lookup: Lookup) error{ DnsFailed, OutOfMemory }!*Query {
        if (host.bytes.len == 0 or host.bytes.len > Host.max_len) return error.DnsFailed;
        const io = threaded.io();
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        var live: usize = 0;
        var abandoned: usize = 0;
        var it = pending.first;
        while (it) |node| : (it = node.next) {
            const q: *Query = @fieldParentPtr("node", node);
            if (q.lookup == lookup and std.ascii.eqlIgnoreCase(q.name[0..q.len], host.bytes)) {
                q.subscribers += 1;
                return q;
            }
            if (q.lane == lane) {
                if (q.subscribers == 0) abandoned += 1 else live += 1;
            }
        }
        if (live >= limit or live + abandoned >= 2 * limit) return error.DnsFailed;
        const q = try allocator.create(Query);
        errdefer allocator.destroy(q);
        q.* = .{ .name = undefined, .len = host.bytes.len, .lane = lane, .lookup = lookup, .queue = .init(&q.buffer) };
        @memcpy(q.name[0..q.len], host.bytes);
        if (!draining) {
            try spawnNative(512 * 1024, drainWorker, null);
            draining = true;
        }
        try spawnNative(stack_size, lookupWorker, q);
        pending.append(&q.node);
        return q;
    }

    pub fn release(q: *Query) void {
        const io = threaded.io();
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        q.subscribers -= 1;
        if (q.subscribers == 0 and q.done.isSet()) allocator.destroy(q);
    }

    pub fn wait(q: *Query, io: Io, end: ?Io.Clock.Timestamp) error{ Canceled, DnsFailed }!Addresses {
        while (!q.done.isSet()) {
            try io.checkCancel();
            const remaining = if (end) |at| at.durationFromNow(io).raw.nanoseconds else 20 * std.time.ns_per_ms;
            if (remaining <= 0) return error.DnsFailed;
            // Both sides use the same Threaded parking buckets on Windows.
            // Checking the caller's Io also supports cancellation by other backends.
            q.done.waitTimeout(threaded.io(), .{ .duration = .{ .clock = .boot, .raw = .fromNanoseconds(@min(remaining, 20 * std.time.ns_per_ms)) } }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => {},
            };
        }
        if (q.result.count == 0) return error.DnsFailed;
        return q.result;
    }

    fn run(q: *Query) void {
        const io = threaded.io();
        const ok = if (q.lookup(io.userdata, .{ .bytes = q.name[0..q.len] }, &q.queue, .{ .port = 0 })) true else |_| false;
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        q.drain();
        if (!ok) q.result.count = 0;
        pending.remove(&q.node);
        q.done.set(io);
        if (q.subscribers == 0) allocator.destroy(q);
    }

    // Drain beyond the retained addresses as well: std's hosts file and
    // getaddrinfo implementations can emit more records than our fixed array.
    fn drain(q: *Query) void {
        var items: [16]Host.LookupResult = undefined;
        const n = q.queue.getUncancelable(threaded.io(), &items, 0) catch return;
        for (items[0..n]) |item| if (item == .address) q.result.add(item.address);
    }
};

const Win = struct {
    const Entry = *const fn (?*anyopaque) callconv(.winapi) u32;
    extern "kernel32" fn CreateThread(?*anyopaque, usize, Entry, ?*anyopaque, u32, ?*u32) callconv(.winapi) ?std.os.windows.HANDLE;
};

fn spawnNative(comptime reserve: usize, comptime function: fn (?*Query) void, query: ?*Query) error{DnsFailed}!void {
    if (builtin.os.tag == .windows) {
        // Thread.spawn in Zig 0.16 passes the initial commit to NtCreateThreadEx
        // and inherits the image's reservation. Bound the reservation itself.
        const Wrapper = struct {
            fn start(raw: ?*anyopaque) callconv(.winapi) u32 {
                function(@ptrCast(@alignCast(raw)));
                return 0;
            }
        };
        const stack_size_param_is_a_reservation = 0x00010000;
        const handle = Win.CreateThread(null, reserve, Wrapper.start, query, stack_size_param_is_a_reservation, null) orelse return error.DnsFailed;
        std.os.windows.CloseHandle(handle);
    } else {
        const thread = std.Thread.spawn(.{ .stack_size = reserve }, function, .{query}) catch return error.DnsFailed;
        thread.detach();
    }
}

fn lookupWorker(query: ?*Query) void {
    query.?.run();
}

// One helper for all producers. Normal answers fit in the queue and the
// producer publishes them immediately. Overflow must be drained even after
// every subscriber has left, or a completed lookup could keep its slot forever.
fn drainWorker(_: ?*Query) void {
    const io = threaded.io();
    while (true) {
        lock.lockUncancelable(io);
        if (pending.first == null) {
            draining = false;
            lock.unlock(io);
            return;
        }
        var it = pending.first;
        while (it) |node| : (it = node.next) {
            const q: *Query = @fieldParentPtr("node", node);
            q.drain();
        }
        lock.unlock(io);
        Io.sleep(io, .fromMilliseconds(100), .boot) catch unreachable;
    }
}

/// connectTcpOptions receives a numeric route and a separate TLS identity.
/// Its internal HostName.connect must never start another system lookup.
pub fn numericLookup(_: ?*anyopaque, host: Host, queue: *Queue, options: Host.LookupOptions) Host.LookupError!void {
    const io = threaded.io();
    defer queue.close(io);
    const address = Address.resolve(io, host.bytes, options.port) catch return error.UnknownHostName;
    queue.putOne(io, .{ .address = address }) catch return error.Canceled;
}

test "abandoned lookups keep capacity and can acquire a new subscriber" {
    const Fixture = struct {
        var gate: Io.Event = .unset;
        fn lookup(_: ?*anyopaque, _: Host, q: *Queue, _: Host.LookupOptions) Host.LookupError!void {
            const io = threaded.io();
            defer q.close(io);
            gate.waitUncancelable(io);
            // Exercise overflow even for a query with no remaining subscribers.
            for (0..33) |i| {
                var ip = Io.net.Ip4Address.loopback(0);
                ip.bytes[3] = @intCast(i);
                q.putOne(io, .{ .address = .{ .ip4 = ip } }) catch return error.Canceled;
            }
        }
    };
    Fixture.gate = .unset;
    defer Fixture.gate.set(threaded.io());
    const a: Host = .{ .bytes = "a.test" };
    const b: Host = .{ .bytes = "b.test" };
    const first = try Query.subscribe(a, 0, 1, Fixture.lookup);
    const shared = try Query.subscribe(.{ .bytes = "A.test" }, 1, 1, Fixture.lookup);
    try std.testing.expect(first == shared);
    shared.release();
    try std.testing.expectError(error.DnsFailed, Query.subscribe(b, 0, 1, Fixture.lookup));
    first.release();
    const second = try Query.subscribe(b, 0, 1, Fixture.lookup);
    second.release();
    try std.testing.expectError(error.DnsFailed, Query.subscribe(.{ .bytes = "c.test" }, 0, 1, Fixture.lookup));
    const resumed = try Query.subscribe(a, 0, 1, Fixture.lookup);
    defer resumed.release();
    try std.testing.expect(first == resumed);
    const reserved = try Query.subscribe(.{ .bytes = "c.test" }, 1, 1, Fixture.lookup);
    defer reserved.release();
    Fixture.gate.set(threaded.io());
    const end: Io.Clock.Timestamp = .fromNow(std.testing.io, .{ .clock = .boot, .raw = .fromSeconds(5) });
    try std.testing.expectEqual(16, (try resumed.wait(std.testing.io, end)).count);
    try std.testing.expectEqual(16, (try reserved.wait(std.testing.io, end)).count);
}

test "system resolver returns a loopback address for localhost on the native worker" {
    const io = std.testing.io;
    const query = try Query.subscribe(.{ .bytes = "localhost" }, 0, 1, systemLookup);
    defer query.release();
    const addresses = try query.wait(io, .fromNow(io, .{ .clock = .boot, .raw = .fromSeconds(5) }));
    var found = false;
    for (addresses.values[0..addresses.count]) |address| {
        const loopback = switch (address) {
            .ip4 => |v4| v4.bytes[0] == 127,
            .ip6 => |v6| std.mem.eql(u8, &v6.bytes, &Io.net.Ip6Address.loopback(0).bytes),
        };
        if (loopback) {
            found = true;
            std.debug.print("systemLookup(localhost) on {s}: {f}\n", .{ @tagName(builtin.os.tag), address });
        }
    }
    try std.testing.expect(found);
}

test "system resolver returns on the configured native stack" {
    // Exercise the OS branch, including DnsQueryEx on Windows (localhost is
    // handled by std itself there). Either an address or a negative answer is
    // valid. The worker itself must return, not merely the subscriber.
    const Probe = struct {
        extern "c" fn pthread_get_stacksize_np(std.c.pthread_t) usize;
        extern "kernel32" fn GetCurrentThreadStackLimits(*usize, *usize) callconv(.winapi) void;
        var measured: usize = 0;

        fn lookup(ctx: ?*anyopaque, host: Host, q: *Queue, options: Host.LookupOptions) Host.LookupError!void {
            switch (builtin.os.tag) {
                .macos => measured = pthread_get_stacksize_np(std.c.pthread_self()),
                .windows => {
                    var low: usize = undefined;
                    var high: usize = undefined;
                    GetCurrentThreadStackLimits(&low, &high);
                    measured = high - low;
                },
                else => {},
            }
            return systemLookup(ctx, host, q, options);
        }
    };
    const query = try Query.subscribe(.{ .bytes = "metawork-resolver-stack-check.invalid." }, 0, 1, Probe.lookup);
    defer query.release();
    const io = std.testing.io;
    const end: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(30), .clock = .boot });
    _ = query.wait(io, end) catch |err| switch (err) {
        error.DnsFailed => {},
        else => return err,
    };
    try std.testing.expect(query.done.isSet());
    if (builtin.os.tag == .windows) try std.testing.expect(threaded.dl.DnsQueryEx.load(.acquire) != null);
    if (builtin.os.tag == .macos or builtin.os.tag == .windows) {
        std.debug.print("DNS stack on {s}: requested {d}, reported {d} bytes ({s})\n", .{
            @tagName(builtin.os.tag),                                                  stack_size, Probe.measured,
            if (builtin.os.tag == .macos) "getaddrinfo" else "synchronous DnsQueryEx",
        });
        // pthread can include padding to the next native page boundary.
        try std.testing.expect(Probe.measured >= stack_size and Probe.measured <= stack_size + std.heap.pageSize());
    }
}
