//! Foundation-owned HTTP execution. Business owners retain retry, response and
//! shutdown policy. A returned result always means all borrowed inputs are idle.
const std = @import("std");
const log = @import("metawork_log_contract");
const memory = @import("metawork_http_memory");
const contract = @import("metawork_http_contract");
const resolver = @import("resolver.zig");
const idle_probe = @import("idle_probe.zig");
const Io = std.Io;
const Client = std.http.Client;

pub const Error = error{
    InvalidRequest,
    DnsFailed,
    ConnectFailed,
    TlsFailed,
    WriteFailed,
    ReadFailed,
    InvalidResponse,
    ResponseTooLarge,
    OutOfMemory,
    ResourceLimit,
    Cancelled,
    DeadlineExceeded,
};
pub const Consumer = enum { office_component, completion, metask, mcp_oauth, mcp, inbox, feedback, knowledge };

/// The data projection of `Error`. The switch is exhaustive and the counts
/// must match, so neither vocabulary can gain or lose a member alone.
pub fn causeOf(err: Error) contract.Cause {
    return switch (err) {
        error.InvalidRequest => .invalid_request,
        error.DnsFailed => .dns_failed,
        error.ConnectFailed => .connect_failed,
        error.TlsFailed => .tls_failed,
        error.WriteFailed => .write_failed,
        error.ReadFailed => .read_failed,
        error.InvalidResponse => .invalid_response,
        error.ResponseTooLarge => .response_too_large,
        error.OutOfMemory => .out_of_memory,
        error.ResourceLimit => .resource_limit,
        error.Cancelled => .cancelled,
        error.DeadlineExceeded => .deadline_exceeded,
    };
}

comptime {
    if (@typeInfo(Error).error_set.?.len != @typeInfo(contract.Cause).@"enum".fields.len)
        @compileError("every HTTP Error needs exactly one Cause");
}

/// Milliseconds since admission, saturating; a clock that went backwards is 0.
fn elapsedMilliseconds(value: i64) u32 {
    if (value <= 0) return 0;
    return @intCast(@min(value, @as(i64, std.math.maxInt(u32))));
}

pub const Cancellation = struct {
    context: *const anyopaque,
    requested_fn: *const fn (*const anyopaque) bool,
    wait_fn: *const fn (Io, *const anyopaque) Io.Cancelable!void,

    /// Io.Event.set performs the state transition and wakes every waiter.
    pub fn event(source: *const Io.Event) Cancellation {
        return .{ .context = source, .requested_fn = isSet, .wait_fn = waitEvent };
    }

    fn isSet(context: *const anyopaque) bool {
        const source: *const Io.Event = @ptrCast(@alignCast(context));
        return source.isSet();
    }

    fn waitEvent(io: Io, context: *const anyopaque) Io.Cancelable!void {
        const source: *Io.Event = @ptrCast(@alignCast(@constCast(context)));
        try source.wait(io);
    }
};

/// The business owner's identity for connection reuse. Reuse is keyed by
/// origin, TLS configuration and this identity, never by token, path, query,
/// headers or body, so credential rotation keeps reuse. Only the digest of the
/// identity is retained.
pub const Isolation = struct {
    namespace: Namespace,
    digest: [32]u8,

    /// Distinct owners never share a connection even for equal identities.
    pub const Namespace = enum(u8) { public, metask_account, mcp_server, mcp_draft, completion_source, inbox };

    /// Credential-free endpoints owned by Application, such as updates.
    pub const public: Isolation = .{ .namespace = .public, .digest = @splat(0) };

    pub fn of(namespace: Namespace, identity: []const u8) Isolation {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, @intCast(identity.len), .little);
        hash.update(&.{@intFromEnum(namespace)});
        hash.update(&length);
        hash.update(identity);
        return .{ .namespace = namespace, .digest = hash.finalResult() };
    }

    pub fn eql(a: Isolation, b: Isolation) bool {
        return a.namespace == b.namespace and std.mem.eql(u8, &a.digest, &b.digest);
    }
};

/// Every caller bounds connection establishment explicitly.
pub const Budget = union(enum) {
    /// Absolute end of the whole call, including DNS, TCP and TLS.
    deadline: Io.Clock.Timestamp,
    /// The caller bounds the whole call by cancellation. This bounds only DNS,
    /// TCP and TLS, measured from admission.
    connect: Io.Duration,
    /// DNS, TCP and TLS from admission, then the answer from the first byte
    /// written. Both include time asleep.
    phased: struct { connect: Io.Duration, response: Io.Duration },
    /// The longest wait for socket bytes. Time processing a response locally
    /// is excluded. A caller can additionally cap the complete transfer.
    progress: struct { connect: Io.Duration, idle: Io.Duration, deadline: ?Io.Clock.Timestamp = null },
};

pub const Control = struct {
    consumer: Consumer,
    isolation: Isolation,
    budget: Budget,
    cancellation: ?Cancellation = null,
    /// Only an HTTP response to a server request on an already-held MCP stream.
    continuation: bool = false,
    /// A read that runs as long as its answer keeps coming, such as a sync
    /// read to its end or an event stream. The caller bounds it by its own
    /// idle watch through `cancellation`. It takes none of the ordinary
    /// capacity, so it can never starve short requests, and they never
    /// starve it.
    standing: bool = false,
};

pub fn Result(comptime T: type) type {
    return struct {
        outcome: union(enum) { completed: T, failed: Error },
        send: contract.Send,
        http_request: u64,
        /// The request was attempted on a pooled idle connection.
        reused: bool = false,
        /// That attempt failed safely and the request ran once more on a new
        /// connection. Implies `reused`.
        retried: bool = false,
        /// Present exactly when the engine recorded a failure, whether it
        /// surfaced as `outcome.failed` or as an error the caller's own
        /// function returned inside `outcome.completed`. The same facts the
        /// engine logs, in a form the caller may store and publish.
        diagnostic: ?contract.Diagnostic = null,
    };
}

pub const ProbeOutcome = idle_probe.Outcome;

/// Durations in buckets bounded above by `bounds_ms`, with one overflow bucket.
pub const Histogram = struct {
    pub const bounds_ms = [_]i64{ 50, 100, 250, 500, 1000, 2000, 5000 };
    buckets: [bounds_ms.len + 1]u64 = @splat(0),

    fn record(self: *Histogram, milliseconds: i64) void {
        for (bounds_ms, 0..) |bound, index| if (milliseconds <= bound) {
            self.buckets[index] += 1;
            return;
        };
        self.buckets[bounds_ms.len] += 1;
    }

    fn add(self: *Histogram, other: *const Histogram) void {
        for (&self.buckets, other.buckets) |*bucket, value| bucket.* += value;
    }

    pub fn count(self: *const Histogram) u64 {
        var total: u64 = 0;
        for (self.buckets) |value| total += value;
        return total;
    }
};

/// Counts and bucketed durations only: never URLs, hosts, addresses,
/// headers, bodies, credentials or isolation identities.
pub const ConsumerStats = struct {
    /// Requests opened.
    requests: u64 = 0,
    /// Requests whose first attempt used a pooled connection.
    reused: u64 = 0,
    /// Connections established, including those for retries.
    new_connections: u64 = 0,
    /// Pooled-connection attempts that failed before a response head.
    reuse_failed: u64 = 0,
    retried: u64 = 0,
    /// Idle connections closed for their idle limit or lifetime.
    expired: u64 = 0,
    /// Idle connections closed for slot reuse or the per-origin limit.
    evicted: u64 = 0,
    probe: std.EnumArray(ProbeOutcome, u64) = .initFill(0),
    /// DNS, TCP and TLS for each established connection.
    connect_ms: Histogram = .{},
    /// From opening the request to its response head.
    head_ms_new: Histogram = .{},
    head_ms_reused: Histogram = .{},

    fn add(self: *ConsumerStats, other: *const ConsumerStats) void {
        inline for (.{ "requests", "reused", "new_connections", "reuse_failed", "retried", "expired", "evicted" }) |name|
            @field(self, name) += @field(other, name);
        for (std.enums.values(ProbeOutcome)) |outcome| self.probe.getPtr(outcome).* += other.probe.get(outcome);
        self.connect_ms.add(&other.connect_ms);
        self.head_ms_new.add(&other.head_ms_new);
        self.head_ms_reused.add(&other.head_ms_reused);
    }
};

pub const Stats = struct {
    consumers: std.EnumArray(Consumer, ConsumerStats) = .initFill(.{}),
    /// Connections closed because their owner retired the isolation.
    retired: u64 = 0,
};

fn latencyBucketName(comptime index: usize) []const u8 {
    const bounds = Histogram.bounds_ms;
    return if (index < bounds.len) std.fmt.comptimePrint("le_{d}ms", .{bounds[index]}) else std.fmt.comptimePrint("over_{d}ms", .{bounds[bounds.len - 1]});
}

comptime {
    const buckets = Histogram.bounds_ms.len + 1;
    if (std.meta.fields(log.HttpLatency).len != buckets) @compileError("HTTP log latency bucket count changed");
    for (std.meta.fields(log.HttpLatency), 0..) |field, i| {
        if (!std.mem.eql(u8, field.name, latencyBucketName(i))) @compileError("HTTP log latency bounds changed");
    }
    if (std.meta.fields(log.HttpProbeCounts).len != std.meta.fields(ProbeOutcome).len) @compileError("HTTP log probe count changed");
    for (std.enums.values(ProbeOutcome)) |outcome| {
        if (!@hasField(log.HttpProbeCounts, @tagName(outcome))) @compileError("missing HTTP log probe outcome");
    }
}

fn latencyDelta(current: Histogram, previous: Histogram) log.HttpLatency {
    var counts: log.HttpLatency = undefined;
    inline for (0..current.buckets.len) |i|
        @field(counts, latencyBucketName(i)) = current.buckets[i] - previous.buckets[i];
    return counts;
}

fn recordConsumerStats(sink: log.Sink, consumer: Consumer, period_s: i64, current: *const ConsumerStats, previous: *const ConsumerStats) void {
    if (std.meta.eql(current.*, previous.*)) return;
    var probes: log.HttpProbeCounts = undefined;
    inline for (std.enums.values(ProbeOutcome)) |outcome|
        @field(probes, @tagName(outcome)) = current.probe.get(outcome) - previous.probe.get(outcome);

    sink.record(.info, .@"http.stats", .{
        .consumer = consumer,
        .period_s = period_s,
        .requests = current.requests - previous.requests,
        .reused = current.reused - previous.reused,
        .new_connections = current.new_connections - previous.new_connections,
        .reuse_failed = current.reuse_failed - previous.reuse_failed,
        .retried = current.retried - previous.retried,
        .expired = current.expired - previous.expired,
        .evicted = current.evicted - previous.evicted,
        .probe = probes,
        .connect_ms = latencyDelta(current.connect_ms, previous.connect_ms),
        .head_ms_new = latencyDelta(current.head_ms_new, previous.head_ms_new),
        .head_ms_reused = latencyDelta(current.head_ms_reused, previous.head_ms_reused),
    });
}

fn recordCaRescanFailure(sink: log.Sink, consumer: Consumer, err: std.crypto.Certificate.Bundle.RescanError) void {
    sink.record(.warn, .@"http.ca_rescan_failed", .{
        .consumer = consumer,
        .@"error" = err,
        .origin = if (err == error.OutOfMemory) log.Origin.internal else log.Origin.environment,
    });
}

/// Fixed capacity, with no waiting request queue. Each held MCP parent can admit
/// one continuation even when ordinary capacity is full; a standing read has a
/// lane of its own beside both. Slots also bound TLS
/// buffers, CA bundles and idle connections; only one connection is retained per
/// slot. An exclusively leased Client gives every handshake a fresh TLS clock.
pub const Engine = struct {
    pub const request_limit = 8;
    pub const continuation_limit = request_limit;
    /// Standing reads in flight at once. Today the inbox holds at most two:
    /// its sync read and its event stream.
    pub const standing_limit = 2;
    const lane_limits = [_]usize{ request_limit, continuation_limit, standing_limit };
    pub const slot_count = request_limit + continuation_limit + standing_limit;
    /// Idle limit without a server hint, and the cap on any hint.
    const idle_seconds = 30;
    const lifetime_seconds = 300;
    /// Subtracted from a server's Keep-Alive timeout: our idle clock starts
    /// after reading the response, later than the server's, and a request
    /// needs about half a round trip to arrive. Covers RTT up to about 1 s.
    const keep_alive_margin_seconds = 1;
    /// Summaries go to the log at most this often while there is new activity,
    /// and once at deinit.
    const summary_seconds = 3600;
    /// Idle connections kept per origin across isolations. Two covers the usual
    /// concurrency per origin (for example Account with Models on Metask, or a
    /// title with a permission review) without one origin filling every slot.
    const origin_idle_limit = 2;
    /// A rescan costs about 2-4 ms (46 roots, 50 KB measured on Windows 10), so
    /// root store changes reach every slot within one connection lifetime.
    const ca_rescan_seconds = lifetime_seconds;

    io: Io,
    memory: memory.ZeroingAllocator,
    mutex: Io.Mutex = .init,
    /// In flight per lane: ordinary, continuation, standing.
    active: [lane_limits.len]usize = @splat(0),
    lookup: resolver.Lookup = resolver.systemLookup,
    dns_observer: ?DnsObserver = null,
    socket_vtable: Io.VTable,
    next_id: u64 = 1,
    slots: [slot_count]Slot = undefined,
    log_sink: ?log.Sink = null,
    statistics: Stats = .{},
    reported_stats: Stats = .{},
    reported: Io.Clock.Timestamp = undefined,
    unreported: bool = false,

    /// Observes this caller's DNS wait. A detached query never holds this context.
    pub const DnsObserver = struct {
        context: *anyopaque,
        begin: *const fn (*anyopaque) u64,
        end: *const fn (*anyopaque, u64, bool) void,
    };

    const Slot = struct {
        client: Client,
        state: enum { available, leased, evicting } = .available,
        isolation: Isolation = .public,
        /// The owner retired this isolation while the slot was busy.
        retire_on_release: bool = false,
        /// A socket write of the current request returned success.
        wrote: bool = false,
        socket_writes: *const Io.Writer.VTable = undefined,
        watched_writes: Io.Writer.VTable = undefined,
        socket_reads: *const Io.Reader.VTable = undefined,
        watched_reads: Io.Reader.VTable = undefined,
        progress: ?*Operation = null,
        created: Io.Clock.Timestamp = undefined,
        idle: Io.Clock.Timestamp = undefined,
        /// From the last response's Keep-Alive timeout, else the default.
        idle_limit: Io.Duration = .fromSeconds(idle_seconds),
        ca_scanned: ?Io.Clock.Timestamp = null,

        fn idleConnection(slot: *Slot) ?*Client.Connection {
            const node = slot.client.connection_pool.free.first orelse return null;
            return @alignCast(@fieldParentPtr("pool_node", node));
        }

        fn expired(slot: *const Slot, now: Io.Clock.Timestamp) bool {
            return slot.idle.durationTo(now).raw.nanoseconds >= slot.idle_limit.nanoseconds or
                slot.created.durationTo(now).raw.toSeconds() >= lifetime_seconds;
        }

        fn sameOrigin(connection: *Client.Connection, protocol: Client.Protocol, port: u16, host: Io.net.HostName) bool {
            return connection.protocol == protocol and connection.port == port and connection.host().eql(host);
        }
    };

    const Lease = struct {
        slot: *Slot,
        reuse: bool,
        /// This owner's expired idle connections, reserved for closing.
        expired: [slot_count]*Slot = undefined,
        expired_count: usize = 0,
    };

    /// The engine must stay at this address until deinit, after its callers join.
    pub fn init(self: *Engine, allocator: std.mem.Allocator, io: Io) void {
        self.* = .{ .io = io, .socket_vtable = io.vtable.*, .memory = .{ .backing = allocator }, .reported = .now(io, .boot) };
        self.socket_vtable.netLookup = resolver.numericLookup;
        // Each race worker already owns exactly one numeric address. Keep
        // std's nested lookup/connect on that worker (the queues hold one
        // result), so netConnectIp can observe this specific TLS attempt.
        self.socket_vtable.async = Io.noAsync;
        self.socket_vtable.groupAsync = Io.noGroupAsync;
        self.socket_vtable.netConnectIp = ConnectRace.connectIp;
        for (&self.slots) |*slot| slot.* = .{ .client = .{
            .io = .{ .vtable = &self.socket_vtable, .userdata = io.userdata },
            .allocator = self.memory.allocator(),
            .connection_pool = .{ .free_size = 1 },
            .read_buffer_size = max_head_bytes,
        } };
    }

    pub fn deinit(self: *Engine) void {
        for (self.active) |count| std.debug.assert(count == 0);
        self.report(true);
        for (&self.slots) |*slot| {
            std.debug.assert(slot.state == .available);
            slot.client.deinit();
        }
        self.* = undefined;
    }

    pub fn run(self: *Engine, requested: Control, comptime function: anytype, args: anytype) Result(@typeInfo(@TypeOf(function)).@"fn".return_type.?) {
        var control = requested;
        if (control.budget == .deadline and control.budget.deadline.clock != .boot)
            control.budget.deadline = .fromNow(self.io, .{ .raw = control.budget.deadline.durationFromNow(self.io).raw, .clock = .boot });
        if (control.budget == .progress) {
            if (control.budget.progress.deadline) |end| {
                if (end.clock != .boot) control.budget.progress.deadline = .fromNow(self.io, .{ .clock = .boot, .raw = end.durationFromNow(self.io).raw });
            }
        }
        const T = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
        const Outcome = union(enum) { completed: T, cancelled: void, deadline: void, connect_budget: void };
        const started: Io.Clock.Timestamp = .now(self.io, .boot);
        var operation: Operation = .{ .engine = self, .control = control, .started = started, .connect_end = switch (control.budget) {
            .deadline => |deadline| deadline,
            .connect => |duration| started.addDuration(.{ .raw = duration, .clock = .boot }),
            .progress => |limits| started.addDuration(.{ .raw = limits.connect, .clock = .boot }),
            .phased => |phases| started.addDuration(.{ .raw = phases.connect, .clock = .boot }),
        } };
        self.mutex.lockUncancelable(self.io);
        const id = self.next_id;
        self.next_id +%= 1;
        self.mutex.unlock(self.io);
        operation.check() catch |err| return .{ .http_request = id, .outcome = .{ .failed = err }, .send = .not_sent, .diagnostic = operation.recordFailure(id, err) };
        // A continuation answers a held stream; it is never itself one.
        if ((control.continuation and control.standing) or (control.budget == .connect and control.cancellation == null) or
            (control.budget == .progress and control.budget.progress.idle.nanoseconds <= 0))
            return .{ .http_request = id, .outcome = .{ .failed = operation.fail(error.InvalidRequest) }, .send = .not_sent, .diagnostic = operation.recordFailure(id, error.InvalidRequest) };
        const lane: usize = if (control.standing) 2 else @intFromBool(control.continuation);
        self.mutex.lockUncancelable(self.io);
        if (self.active[lane] == lane_limits[lane]) {
            self.mutex.unlock(self.io);
            return .{ .http_request = id, .outcome = .{ .failed = operation.fail(error.ResourceLimit) }, .send = .not_sent, .diagnostic = operation.recordFailure(id, error.ResourceLimit) };
        }
        self.active[lane] += 1;
        self.mutex.unlock(self.io);
        defer {
            self.mutex.lockUncancelable(self.io);
            self.active[lane] -= 1;
            var surplus: ?*Slot = null;
            var retired: ?*Slot = null;
            defer self.report(false);
            if (operation.slot) |slot| {
                std.debug.assert(slot.client.connection_pool.used.first == null);
                slot.progress = null;
                slot.idle = .now(self.io, .boot);
                slot.idle_limit = operation.idle_limit;
                if (slot.retire_on_release) {
                    slot.retire_on_release = false;
                    if (slot.idleConnection() != null) retired = slot;
                } else if (slot.idleConnection() != null) surplus = self.originSurplus(slot);
                // A retired slot stays busy until evict closes its connection.
                slot.state = if (retired == null) .available else .evicting;
            }
            if (surplus != null) operation.stats.evicted += 1;
            if (retired != null) self.statistics.retired += 1;
            if (operation.stats.requests != 0) {
                self.statistics.consumers.getPtr(control.consumer).add(&operation.stats);
                self.unreported = true;
            }
            self.mutex.unlock(self.io);
            if (retired) |slot| self.evict(slot);
            if (surplus) |victim| self.evict(victim);
        }
        var storage: [4]Outcome = undefined;
        var selection: Io.Select(Outcome) = .init(self.io, &storage);
        const selected: union(enum) { value: Outcome, failed: Error } = selected: {
            // Register controls first: a registration failure must close the send
            // gate before canceling any worker, even if a dependency eats cancel.
            switch (control.budget) {
                .deadline => selection.concurrent(.deadline, Operation.waitDeadline, .{ &operation, control.budget.deadline }) catch break :selected .{ .failed = error.ResourceLimit },
                .connect => selection.concurrent(.connect_budget, Operation.waitConnectBudget, .{&operation}) catch break :selected .{ .failed = error.ResourceLimit },
                .progress => |limits| {
                    if (limits.deadline) |end| selection.concurrent(.deadline, Operation.waitDeadline, .{ &operation, end }) catch break :selected .{ .failed = error.ResourceLimit };
                    selection.concurrent(.connect_budget, Operation.waitProgress, .{ &operation, limits.idle }) catch break :selected .{ .failed = error.ResourceLimit };
                },
                .phased => |phases| selection.concurrent(.connect_budget, Operation.waitPhasedBudget, .{ &operation, phases.response }) catch break :selected .{ .failed = error.ResourceLimit },
            }
            if (control.cancellation != null) selection.concurrent(.cancelled, Operation.waitCancellation, .{&operation}) catch break :selected .{ .failed = error.ResourceLimit };
            selection.concurrent(.completed, function, .{&operation} ++ args) catch break :selected .{ .failed = error.ResourceLimit };
            break :selected .{ .value = selection.await() catch break :selected .{ .failed = error.Cancelled } };
        };
        // Terminal selection precedes resource cleanup. A complete response that
        // won selection is never replaced by cancellation during this join.
        operation.stop();
        selection.cancelDiscard();
        var result: Result(T) = .{
            .http_request = id,
            .send = operation.sendFact(),
            .reused = operation.reused,
            .retried = operation.retried,
            .outcome = switch (selected) {
                .failed => |err| .{ .failed = err },
                .value => |value| switch (value) {
                    .completed => |completed| .{ .completed = completed },
                    .cancelled => .{ .failed = error.Cancelled },
                    .deadline => .{ .failed = if (operation.phase == .connect and operation.reachedTls()) error.TlsFailed else error.DeadlineExceeded },
                    // Read after the join: the worker no longer writes phase.
                    // A phased budget ends after the send only on its answer.
                    .connect_budget => .{ .failed = if (operation.sendFact() == .may_have_been_sent) error.DeadlineExceeded else operation.connectExpiry() },
                },
            },
        };
        if (result.outcome == .failed) operation.failure = result.outcome.failed;
        // The caller's function can also return a failure inside outcome.completed.
        if (operation.failure) |err| result.diagnostic = operation.recordFailure(id, err);
        return result;
    }

    /// An exact idle match (most recently used first), else a slot without an
    /// idle connection, else the least recently used idle slot, expired first.
    /// A fresh request takes no idle connection, so it never needs a probe.
    fn lease(self: *Engine, criteria: Client.ConnectionPool.Criteria, isolation: Isolation, fresh: bool) error{ResourceLimit}!Lease {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const now: Io.Clock.Timestamp = .now(self.io, .boot);
        var exact: ?*Slot = null;
        var empty: ?*Slot = null;
        var oldest: ?*Slot = null;
        for (&self.slots) |*slot| {
            if (slot.state != .available) continue;
            const connection = slot.idleConnection() orelse {
                if (empty == null) empty = slot;
                continue;
            };
            const stale = slot.expired(now);
            if (!fresh and !stale and isolation.eql(slot.isolation) and Slot.sameOrigin(connection, criteria.protocol, criteria.port, criteria.host)) {
                if (exact == null or slot.idle.raw.nanoseconds > exact.?.idle.raw.nanoseconds) exact = slot;
            }
            if (oldest) |current| {
                const current_stale = current.expired(now);
                if (stale and !current_stale) oldest = slot else if (stale == current_stale and slot.idle.raw.nanoseconds < current.idle.raw.nanoseconds) oldest = slot;
            } else oldest = slot;
        }
        var chosen: Lease = if (exact) |slot| .{ .slot = slot, .reuse = true } else .{ .slot = empty orelse oldest orelse return error.ResourceLimit, .reuse = false };
        chosen.slot.state = .leased;
        chosen.slot.retire_on_release = false;
        // An expired connection of this owner can never serve it again.
        for (&self.slots) |*slot| {
            if (slot.state != .available) continue;
            const connection = slot.idleConnection() orelse continue;
            if (!slot.expired(now) or !isolation.eql(slot.isolation) or !Slot.sameOrigin(connection, criteria.protocol, criteria.port, criteria.host)) continue;
            slot.state = .evicting;
            chosen.expired[chosen.expired_count] = slot;
            chosen.expired_count += 1;
        }
        // Under the mutex, so a concurrent retire sees the new owner.
        chosen.slot.isolation = isolation;
        return chosen;
    }

    /// A copy of the counters since init.
    pub fn stats(self: *Engine) Stats {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.statistics;
    }

    fn report(self: *Engine, final: bool) void {
        const sink = self.log_sink orelse return;
        const previous, const current, const period_s = snapshot: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.unreported) return;
            const now: Io.Clock.Timestamp = .now(self.io, .boot);
            const elapsed = self.reported.durationTo(now).raw.toSeconds();
            if (!final and elapsed < summary_seconds) return;
            const previous = self.reported_stats;
            self.reported_stats = self.statistics;
            self.reported = now;
            self.unreported = false;
            break :snapshot .{ previous, self.statistics, elapsed };
        };
        for (std.enums.values(Consumer)) |consumer|
            recordConsumerStats(sink, consumer, period_s, current.consumers.getPtrConst(consumer), previous.consumers.getPtrConst(consumer));
        if (current.retired > previous.retired)
            sink.record(.info, .@"http.connections_retired", .{ .period_s = period_s, .retired = current.retired - previous.retired });
    }

    /// Closes idle connections of this isolation now; one in use closes when
    /// its request ends. Owners call this when the identity stops being valid.
    pub fn retire(self: *Engine, isolation: Isolation) void {
        var idle: [slot_count]*Slot = undefined;
        var count: usize = 0;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (&self.slots) |*slot| {
                if (!slot.isolation.eql(isolation)) continue;
                if (slot.state == .evicting) continue;
                if (slot.state == .leased) {
                    slot.retire_on_release = true;
                } else if (slot.idleConnection() != null) {
                    slot.state = .evicting;
                    idle[count] = slot;
                    count += 1;
                    self.statistics.retired += 1;
                }
            }
        }
        for (idle[0..count]) |slot| self.evict(slot);
    }

    /// Caller holds the mutex. Returns the oldest other idle connection of the
    /// same origin when the origin is over its idle limit, reserved for evict.
    fn originSurplus(self: *Engine, released: *Slot) ?*Slot {
        const connection = released.idleConnection().?;
        var count: usize = 1;
        var oldest: ?*Slot = null;
        for (&self.slots) |*slot| {
            if (slot == released or slot.state != .available) continue;
            const other = slot.idleConnection() orelse continue;
            if (!Slot.sameOrigin(other, connection.protocol, connection.port, connection.host())) continue;
            count += 1;
            if (oldest == null or slot.idle.raw.nanoseconds < oldest.?.idle.raw.nanoseconds) oldest = slot;
        }
        if (count <= origin_idle_limit) return null;
        oldest.?.state = .evicting;
        return oldest;
    }

    fn evict(self: *Engine, slot: *Slot) void {
        discardIdle(slot);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        slot.retire_on_release = false;
        slot.state = .available;
    }

    fn discardIdle(slot: *Slot) void {
        while (slot.client.connection_pool.free.first) |node| {
            const connection: *Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
            slot.client.connection_pool.acquire(slot.client.io, connection);
            dispose(connection);
        }
    }
};

pub const Operation = struct {
    engine: *Engine,
    control: Control,
    /// Admission of this call; the origin of every elapsed measurement.
    started: Io.Clock.Timestamp,
    // bit 0: first HTTP write admitted; bit 1: execution stopped.
    gate: std.atomic.Value(u8) = .init(0),
    slot: ?*Engine.Slot = null,
    phase: contract.Phase = .admission,
    failure: ?Error = null,
    reused: bool = false,
    retried: bool = false,
    /// Idle limit for the connection after this response.
    idle_limit: Io.Duration = .fromSeconds(Engine.idle_seconds),
    /// Merged into the engine's statistics when the call ends.
    stats: ConsumerStats = .{},
    opened: Io.Clock.Timestamp = undefined,
    /// End of DNS, TCP and TLS: the deadline, or admission plus the connect budget.
    connect_end: Io.Clock.Timestamp,
    // Worker-owned. The original timer may still be reading connect_end.
    retry_end: ?Io.Clock.Timestamp = null,
    /// 0 establishing, 1 established in time, 2 connect budget expired first.
    // Zero between network calls; positive while waiting for a transfer;
    // -1 once the timer has claimed this exact stall.
    idle_end_ms: std.atomic.Value(i64) = .init(0),
    connect_state: std.atomic.Value(u32) = .init(0),
    /// 1 once the first HTTP write was admitted; a phased budget waits on it.
    sent_at: Io.Clock.Timestamp = undefined,
    sent_signal: std.atomic.Value(u32) = .init(0),
    attempts: Attempts = .{},

    /// Written by connection lanes, read after they join.
    const Attempts = struct {
        handshake: std.atomic.Value(bool) = .init(false),
        addresses: usize = 0,
        attempted: std.atomic.Value(usize) = .init(0),
        tls: std.atomic.Value(usize) = .init(0),
        connect: std.atomic.Value(usize) = .init(0),
        capped: std.atomic.Value(usize) = .init(0),
    };

    pub fn io(self: *Operation) Io {
        return self.engine.io;
    }

    pub fn allocator(self: *Operation) std.mem.Allocator {
        return self.engine.memory.allocator();
    }

    pub fn fail(self: *Operation, err: Error) Error {
        self.failure = err;
        return err;
    }

    /// Read after the workers join: phase is no longer written concurrently.
    fn recordFailure(self: *const Operation, id: u64, err: Error) contract.Diagnostic {
        const diagnostic: contract.Diagnostic = .{
            .phase = if (err == error.TlsFailed or (self.phase == .connect and self.reachedTls())) .tls else self.phase,
            .cause = causeOf(err),
            .elapsed_ms = elapsedMilliseconds(self.started.untilNow(self.engine.io).raw.toMilliseconds()),
        };
        const sink = self.engine.log_sink orelse return diagnostic;
        const origin = log.httpFailureOrigin(diagnostic.cause, diagnostic.phase) orelse return diagnostic;
        sink.record(.info, .@"http.request_failed", .{
            .http_request = id,
            .summary = log.HttpSummary.init(self.control.consumer, diagnostic.phase, null, diagnostic.cause, self.retried, self.reused),
            .send = self.sendFact(),
            .elapsed_ms = diagnostic.elapsed_ms,
            .addresses = self.attempts.addresses,
            .attempted = self.attempts.attempted.load(.monotonic),
            .tls = self.attempts.tls.load(.monotonic),
            .connect = self.attempts.connect.load(.monotonic),
            .capped = self.attempts.capped.load(.monotonic),
            .origin = origin,
        });
        return diagnostic;
    }

    fn stop(self: *Operation) void {
        _ = self.gate.fetchOr(2, .acq_rel);
    }

    pub fn sendFact(self: *const Operation) contract.Send {
        return if (self.gate.load(.acquire) & 1 != 0) .may_have_been_sent else .not_sent;
    }

    pub fn check(self: *Operation) Error!void {
        const absolute: ?Io.Clock.Timestamp = switch (self.control.budget) {
            .deadline => |end| end,
            .progress => |limits| limits.deadline,
            else => null,
        };
        if (absolute) |deadline| {
            if (deadline.raw.nanoseconds <= deadline.clock.now(self.io()).nanoseconds) return self.fail(error.DeadlineExceeded);
        }
        if (self.control.cancellation) |cancellation| if (cancellation.requested_fn(cancellation.context)) return self.fail(error.Cancelled);
        if (self.gate.load(.acquire) & 2 != 0) return self.fail(error.Cancelled);
    }

    fn admitSend(self: *Operation) Error!void {
        try self.check();
        if (self.gate.cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) return self.fail(error.Cancelled);
        self.sent_at = .now(self.io(), .boot);
        self.sent_signal.store(1, .release);
        self.io().futexWake(u32, &self.sent_signal.raw, std.math.maxInt(u32));
        // Conservative evidence if the source changed just after the CAS.
        try self.check();
        self.phase = .send;
    }

    /// Kernel waits may count only awake time, including when the timestamp
    /// used to calculate that relative wait counts suspend.
    fn waitUntil(io_value: Io, end: Io.Clock.Timestamp) Io.Cancelable!void {
        while (true) {
            const now = Io.Clock.Timestamp.now(io_value, .boot);
            if (now.compare(.gte, end)) return;
            const next = now.addDuration(.{ .clock = .boot, .raw = .fromSeconds(1) });
            try (if (next.compare(.lt, end)) next else end).wait(io_value);
        }
    }

    fn waitDeadline(self: *Operation, end: Io.Clock.Timestamp) void {
        waitUntil(self.io(), end) catch return;
        self.stop();
    }

    /// Ends the call only if DNS, TCP and TLS are still running at the end of
    /// the connect budget. Once a connection is in hand the waiter parks until
    /// the call's own selection cancels it.
    fn waitConnectBudget(self: *Operation) void {
        waitUntil(self.io(), self.connect_end) catch return;
        if (self.connect_state.cmpxchgStrong(0, 2, .acq_rel, .acquire) == null) {
            self.stop();
            return;
        }
        var parked: Io.Event = .unset;
        parked.wait(self.io()) catch {};
    }

    fn waitEstablished(self: *Operation) bool {
        while (true) {
            const state = self.connect_state.load(.acquire);
            if (state == 1) return true;
            if (self.connect_end.raw.nanoseconds <= self.connect_end.clock.now(self.io()).nanoseconds) {
                if (self.connect_state.cmpxchgStrong(0, 2, .acq_rel, .acquire) == null) {
                    self.stop();
                    return false;
                }
                continue;
            }
            self.io().futexWaitTimeout(u32, &self.connect_state.raw, 0, .{ .duration = .{ .clock = .boot, .raw = .fromNanoseconds(@max(0, @min(std.time.ns_per_s, self.connect_end.durationFromNow(self.io()).raw.nanoseconds))) } }) catch return false;
        }
    }

    fn waitPhasedBudget(self: *Operation, response: Io.Duration) void {
        if (!self.waitEstablished()) return;
        while (self.sent_signal.load(.acquire) == 0)
            self.io().futexWait(u32, &self.sent_signal.raw, 0) catch return;
        waitUntil(self.io(), self.sent_at.addDuration(.{ .clock = .boot, .raw = response })) catch return;
        self.stop();
    }

    fn waitProgress(self: *Operation, idle: Io.Duration) void {
        if (!self.waitEstablished()) return;
        const tick_ms = @min(1000, @max(1, idle.toMilliseconds()));
        while (true) {
            const end = self.idle_end_ms.load(.acquire);
            var delay: i64 = tick_ms;
            if (end > 0) {
                const left = end - Io.Clock.boot.now(self.io()).toMilliseconds();
                if (left <= 0) {
                    // A positive transfer or a new wait might have won.
                    if (self.idle_end_ms.cmpxchgStrong(end, -1, .acq_rel, .acquire) != null) continue;
                    self.stop();
                    return;
                }
                delay = @min(delay, left);
            }
            Io.sleep(self.io(), .fromMilliseconds(delay), .boot) catch return;
        }
    }

    fn beginTransfer(self: *Operation) void {
        const end = Io.Clock.boot.now(self.io()).toMilliseconds() +| @max(1, self.control.budget.progress.idle.toMilliseconds());
        _ = self.idle_end_ms.cmpxchgStrong(0, end, .release, .monotonic);
    }

    fn transferred(self: *Operation) void {
        const end = self.idle_end_ms.load(.acquire);
        if (end > 0) _ = self.idle_end_ms.cmpxchgStrong(end, 0, .release, .monotonic);
    }

    fn reachedTls(self: *const Operation) bool {
        return self.attempts.handshake.load(.acquire) or self.attempts.tls.load(.monotonic) != 0;
    }

    /// The most specific connection failure: TLS over TCP over DNS.
    fn connectExpiry(self: *const Operation) Error {
        return switch (self.phase) {
            .resolve => error.DnsFailed,
            else => if (self.reachedTls()) error.TlsFailed else error.ConnectFailed,
        };
    }

    /// Claims the connection for this call unless the connect budget already
    /// ended it; a late connection never authorizes an HTTP write.
    fn established(self: *Operation) bool {
        if (self.connect_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) return false;
        self.io().futexWake(u32, &self.connect_state.raw, std.math.maxInt(u32));
        return true;
    }

    fn waitCancellation(self: *Operation) void {
        const cancellation = self.control.cancellation.?;
        cancellation.wait_fn(self.io(), cancellation.context) catch return;
        self.stop();
    }

    pub const Options = struct {
        headers: []const std.http.Header = &.{},
        standard_headers: Client.Request.Headers = .{},
        /// Whether a reused connection that failed before any response byte
        /// may resend this request; null means GET and HEAD only. POST is
        /// never replayable.
        replayable: ?bool = null,
        /// Takes a new connection, never an idle one: a request whose send
        /// must not be lost to a connection that died while idle.
        fresh: bool = false,
    };

    pub fn open(self: *Operation, method: std.http.Method, uri: std.Uri, options: Options) Error!Request {
        try self.check();
        if (self.slot != null) return self.fail(error.InvalidRequest);
        const protocol = Client.Protocol.fromUri(uri) orelse return self.fail(error.InvalidRequest);
        if (uri.user != null or uri.password != null) return self.fail(error.InvalidRequest);
        var host_storage: [Io.net.HostName.max_len]u8 = undefined;
        const host = uri.getHost(&host_storage) catch return self.fail(error.InvalidRequest);
        for (options.headers) |header| {
            if (!contract.validHeaderName(header.name) or contract.isEngineManagedHeader(header.name) or !contract.validHeaderValue(header.value)) return self.fail(error.InvalidRequest);
        }
        const replayable = options.replayable orelse (method == .GET or method == .HEAD);
        if (method == .POST and replayable) return self.fail(error.InvalidRequest);
        inline for (@typeInfo(Client.Request.Headers).@"struct".fields) |field| switch (@field(options.standard_headers, field.name)) {
            .default, .omit => {},
            .override => |bytes| if (!contract.validHeaderValue(bytes)) return self.fail(error.InvalidRequest),
        };
        const criteria: Client.ConnectionPool.Criteria = .{ .host = host, .port = uri.port orelse @as(u16, if (protocol == .tls) 443 else 80), .protocol = protocol };
        self.stats.requests += 1;
        self.opened = .now(self.io(), .boot);
        const lease = self.engine.lease(criteria, self.control.isolation, options.fresh) catch |err| return self.fail(err);
        for (lease.expired[0..lease.expired_count]) |stale| self.engine.evict(stale);
        self.stats.expired += lease.expired_count;
        const slot = lease.slot;
        self.slot = slot;
        const client = &slot.client;
        var connection: ?*Client.Connection = null;
        if (lease.reuse) {
            const candidate = slot.idleConnection().?;
            client.connection_pool.acquire(self.io(), candidate);
            const outcome = idle_probe.probe(self.io(), candidate);
            self.stats.probe.getPtr(outcome).* += 1;
            if (outcome == .idle) {
                connection = candidate;
                self.reused = true;
                self.stats.reused += 1;
            } else dispose(candidate);
        } else {
            if (slot.idleConnection() != null) {
                if (slot.expired(self.opened)) self.stats.expired += 1 else self.stats.evicted += 1;
            }
            Engine.discardIdle(slot);
        }
        if (connection == null) {
            if (protocol == .tls) try self.refreshTls(slot);
            connection = try self.connect(client, criteria);
            slot.created = .now(self.io(), .boot);
        }
        errdefer dispose(connection.?);
        if (!self.established()) return self.fail(error.Cancelled);
        slot.progress = if (self.control.budget == .progress) self else null;
        watchWrites(slot, connection.?);
        try self.check();
        return .{
            .operation = self,
            .raw = try self.request(client, connection.?, method, uri, options),
            .method = method,
            .uri = uri,
            .options = options,
            .replayable = replayable,
        };
    }

    fn request(self: *Operation, client: *Client, connection: *Client.Connection, method: std.http.Method, uri: std.Uri, options: Options) Error!Client.Request {
        return client.request(method, uri, .{ .connection = connection, .redirect_behavior = .unhandled, .extra_headers = options.headers, .headers = options.standard_headers }) catch |err| return self.fail(if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRequest);
    }

    /// Every new TLS connection validates certificates against the current
    /// time. The root store is rescanned into a fresh bundle when due; a failed
    /// rescan keeps the previous bundle and fails only when there is none.
    fn refreshTls(self: *Operation, slot: *Engine.Slot) Error!void {
        const client = &slot.client;
        const now = Io.Clock.real.now(self.io());
        const due = if (slot.ca_scanned) |scanned| scanned.untilNow(self.io()).raw.toSeconds() >= Engine.ca_rescan_seconds else true;
        if (due) {
            var bundle: std.crypto.Certificate.Bundle = .empty;
            defer bundle.deinit(client.allocator);
            if (bundle.rescan(client.allocator, self.io(), now)) {
                client.ca_bundle_lock.lockUncancelable(self.io());
                defer client.ca_bundle_lock.unlock(self.io());
                std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
                slot.ca_scanned = .now(self.io(), .boot);
            } else |err| {
                if (err == error.Canceled) return self.fail(error.Cancelled);
                if (slot.ca_scanned == null) return self.fail(error.TlsFailed);
                if (self.engine.log_sink) |sink| recordCaRescanFailure(sink, self.control.consumer, err);
            }
        }
        client.now = now;
    }

    fn resolve(self: *Operation, host: Io.net.HostName, port: u16, addresses: *[16]Io.net.IpAddress) Error!usize {
        if (Io.net.IpAddress.parse(host.bytes, port)) |address| {
            addresses[0] = address;
            return 1;
        } else |_| {}
        self.phase = .resolve;
        const observer = self.engine.dns_observer;
        const started = if (observer) |o| o.begin(o.context) else 0;
        var resolved_ok = false;
        defer if (observer) |o| o.end(o.context, started, resolved_ok);
        const lane: usize = if (self.control.standing) 2 else @intFromBool(self.control.continuation);
        const query = resolver.Query.subscribe(host, lane, Engine.lane_limits[lane], self.engine.lookup) catch |err| return self.fail(err);
        defer query.release();
        const resolved = query.wait(self.io(), if (self.retried) self.retry_end orelse self.connect_end else null) catch |err|
            return self.fail(if (err == error.Canceled) error.Cancelled else error.DnsFailed);
        resolved_ok = true;
        try self.check();
        const count = resolved.count;
        @memcpy(addresses[0..count], resolved.values[0..count]);
        for (addresses[0..count]) |*address| address.setPort(port);
        // Preserve order within each family, alternating families when possible.
        var family = addresses[0] == .ip4;
        for (1..count) |index| {
            family = !family;
            for (index..count) |candidate| if ((addresses[candidate] == .ip4) == family) {
                const address = addresses[candidate];
                std.mem.copyBackwards(Io.net.IpAddress, addresses[index + 1 .. candidate + 1], addresses[index..candidate]);
                addresses[index] = address;
                break;
            };
        }
        return count;
    }

    /// A retry has its own establishment window. Under a connect budget the
    /// budget waiter has already let go, so every attempt is capped instead.
    fn connect(self: *Operation, client: *Client, criteria: Client.ConnectionPool.Criteria) Error!*Client.Connection {
        const started: Io.Clock.Timestamp = .now(self.io(), .boot);
        const connection = try self.establish(client, criteria);
        self.stats.new_connections += 1;
        self.stats.connect_ms.record(started.untilNow(self.io()).raw.toMilliseconds());
        return connection;
    }

    fn establish(self: *Operation, client: *Client, criteria: Client.ConnectionPool.Criteria) Error!*Client.Connection {
        var addresses: [16]Io.net.IpAddress = undefined;
        const count = try self.resolve(criteria.host, criteria.port, &addresses);
        self.phase = .connect;
        self.attempts.handshake.store(false, .release);
        self.attempts.addresses = count;
        var race: ConnectRace = .{ .operation = self, .client = client, .criteria = criteria, .addresses = addresses[0..count], .end = self.retry_end orelse self.connect_end, .cap_last = self.retried };
        var storage: [ConnectRace.lanes]ConnectRace.Outcome = undefined;
        var selection: Io.Select(ConnectRace.Outcome) = .init(self.io(), &storage);
        defer {
            race.stopped.store(true, .release);
            while (selection.cancel()) |outcome| switch (outcome) {
                inline else => |lane| if (lane == .connected) dispose(lane.connected),
            };
        }
        const lanes: usize = @min(count, ConnectRace.lanes);
        selection.concurrent(.first, ConnectRace.run, .{&race}) catch return self.fail(error.ResourceLimit);
        if (lanes > 1) selection.concurrent(.second, ConnectRace.run, .{&race}) catch return self.fail(error.ResourceLimit);
        for (0..lanes) |_| {
            const outcome = selection.await() catch return self.fail(error.Cancelled);
            switch (switch (outcome) {
                inline else => |lane| lane,
            }) {
                .connected => |connection| return connection,
                .exhausted => {},
                .failed => |err| return self.fail(err),
            }
        }
        // Unattempted addresses are not failures; TLS outranks TCP.
        return self.fail(if (self.reachedTls()) error.TlsFailed else error.ConnectFailed);
    }
};

/// RFC 8305 style establishment with at most two attempts in flight. The next
/// address starts once the previous start is at least 250 ms old and a lane is
/// free. Only an attempt with later addresses behind it is capped, so the last
/// or only address keeps the whole remaining budget.
const ConnectRace = struct {
    const lanes = 2;
    const attempt_delay: Io.Duration = .fromMilliseconds(250);
    const minimum_attempt: Io.Duration = .fromSeconds(2);
    const Lane = union(enum) { connected: *Client.Connection, exhausted: void, failed: Error };
    const Outcome = union(enum) { first: Lane, second: Lane };
    const Attempt = union(enum) { connected: *Client.Connection, tls: void, connect: void, capped: void, failed: Error };

    operation: *Operation,
    client: *Client,
    criteria: Client.ConnectionPool.Criteria,
    addresses: []const Io.net.IpAddress,
    end: Io.Clock.Timestamp,
    /// Without a waiter on the budget, the last attempt is capped as well.
    cap_last: bool,
    mutex: Io.Mutex = .init,
    next: usize = 0,
    last_start: ?Io.Clock.Timestamp = null,
    stopped: std.atomic.Value(bool) = .init(false),

    const Reservation = struct { index: usize, start: Io.Clock.Timestamp };

    fn reserve(self: *ConnectRace, io: Io) ?Reservation {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.next == self.addresses.len) return null;
        var start: Io.Clock.Timestamp = .now(io, .boot);
        if (self.last_start) |previous| {
            const paced = previous.addDuration(.{ .raw = attempt_delay, .clock = .boot });
            if (paced.raw.nanoseconds > start.raw.nanoseconds) start = paced;
        }
        self.last_start = start;
        defer self.next += 1;
        return .{ .index = self.next, .start = start };
    }

    /// Shares the remaining budget among the addresses not yet started, with a
    /// two-second floor; never more than what remains.
    fn cap(self: *const ConnectRace, io: Io, index: usize) ?Io.Duration {
        const last = index + 1 == self.addresses.len;
        if (last and !self.cap_last) return null;
        const remaining = self.end.durationFromNow(io).raw.nanoseconds;
        if (remaining <= 0) return .fromNanoseconds(0);
        if (last) return .fromNanoseconds(remaining);
        const share = @divTrunc(remaining, @as(i96, @intCast(self.addresses.len - index)));
        return .fromNanoseconds(@min(remaining, @max(share, minimum_attempt.nanoseconds)));
    }

    fn stopping(self: *const ConnectRace) bool {
        return self.stopped.load(.acquire) or self.operation.gate.load(.acquire) & 2 != 0;
    }

    fn run(self: *ConnectRace) Lane {
        const io = self.operation.io();
        while (true) {
            // Workers only read control state; phase/failure belong to the caller.
            if (self.stopping()) return .{ .failed = error.Cancelled };
            const reservation = self.reserve(io) orelse return .exhausted;
            const wait = reservation.start.durationFromNow(io).raw;
            if (wait.nanoseconds > 0) Io.sleep(io, wait, .boot) catch return .{ .failed = error.Cancelled };
            if (self.stopping()) return .{ .failed = error.Cancelled };
            const attempts = &self.operation.attempts;
            _ = attempts.attempted.fetchAdd(1, .monotonic);
            switch (self.attempt(io, reservation.index)) {
                .connected => |connection| {
                    if (self.stopping()) {
                        dispose(connection);
                        return .{ .failed = error.Cancelled };
                    }
                    return .{ .connected = connection };
                },
                .tls => _ = attempts.tls.fetchAdd(1, .monotonic),
                .connect => _ = attempts.connect.fetchAdd(1, .monotonic),
                .capped => _ = attempts.capped.fetchAdd(1, .monotonic),
                .failed => |err| return .{ .failed = err },
            }
        }
    }

    threadlocal var dialing: ?*ConnectRace = null;

    fn dial(self: *ConnectRace, options: Client.ConnectTcpOptions) Client.ConnectTcpError!*Client.Connection {
        const previous = dialing;
        dialing = self;
        defer dialing = previous;
        return self.client.connectTcpOptions(options);
    }

    fn connectIp(userdata: ?*anyopaque, address: *const Io.net.IpAddress, options: Io.net.IpAddress.ConnectOptions) Io.net.IpAddress.ConnectError!Io.net.Socket {
        const race = dialing.?;
        const socket = try race.operation.io().vtable.netConnectIp(userdata, address, options);
        if (race.criteria.protocol == .tls and !race.stopping()) {
            race.operation.attempts.handshake.store(true, .release);
        }
        return socket;
    }

    fn attempt(self: *ConnectRace, io: Io, index: usize) Attempt {
        var buffer: [128]u8 = undefined;
        var writer: Io.Writer = .fixed(&buffer);
        self.addresses[index].formatResolved(io, &writer) catch return .connect;
        const formatted = writer.buffered();
        const options: Client.ConnectTcpOptions = .{
            .host = .{ .bytes = switch (self.addresses[index]) {
                .ip4 => formatted[0..std.mem.lastIndexOfScalar(u8, formatted, ':').?],
                .ip6 => formatted[1..std.mem.lastIndexOfScalar(u8, formatted, ']').?],
            } },
            .port = self.criteria.port,
            .protocol = self.criteria.protocol,
            // Public seam: numeric routing, original SNI/certificate identity.
            .proxied_host = self.criteria.host,
            .proxied_port = self.criteria.port,
        };
        const limit = self.cap(io, index) orelse return classify(self.dial(options));
        const Capped = union(enum) { connected: Client.ConnectTcpError!*Client.Connection, timeout: void };
        var storage: [2]Capped = undefined;
        var selection: Io.Select(Capped) = .init(io, &storage);
        defer while (selection.cancel()) |outcome| switch (outcome) {
            .connected => |result| if (result) |connection| dispose(connection) else |_| {},
            .timeout => {},
        };
        selection.concurrent(.timeout, sleepFor, .{ io, limit }) catch return .{ .failed = error.ResourceLimit };
        selection.concurrent(.connected, dial, .{ self, options }) catch return .{ .failed = error.ResourceLimit };
        return switch (selection.await() catch return .{ .failed = error.Cancelled }) {
            .timeout => .capped,
            .connected => |result| classify(result),
        };
    }

    fn sleepFor(io: Io, duration: Io.Duration) void {
        Operation.waitUntil(io, .fromNow(io, .{ .clock = .boot, .raw = duration })) catch {};
    }

    fn classify(result: Client.ConnectTcpError!*Client.Connection) Attempt {
        const connection = result catch |err| return switch (err) {
            error.Canceled => .{ .failed = error.Cancelled },
            error.OutOfMemory => .{ .failed = error.OutOfMemory },
            error.TlsInitializationFailed => .tls,
            else => .connect,
        };
        return .{ .connected = connection };
    }
};

const max_head_bytes = 64 * 1024;

pub const Request = struct {
    operation: *Operation,
    raw: Client.Request,
    body_complete: bool = false,
    method: std.http.Method,
    uri: std.Uri,
    options: Operation.Options,
    replayable: bool,
    /// Borrowed from the caller and kept only for a single retry.
    body: ?[]const u8 = null,

    pub fn deinit(self: *Request) void {
        const connection = self.raw.connection orelse return; // Re-establishment failed after disposal.
        const slot = self.operation.slot.?;
        const reusable = self.body_complete and
            self.operation.idle_limit.nanoseconds > 0 and
            slot.created.untilNow(self.operation.io()).raw.toSeconds() < Engine.lifetime_seconds;
        connection.closing = connection.closing or !reusable or self.operation.gate.load(.acquire) & 2 != 0;
        // A closing connection is freed through the wiping allocator instead.
        if (!connection.closing and !wipeIdle(connection)) connection.closing = true;
        // Do not let std Request.deinit drain an abandoned GET while canceling.
        self.raw.connection = null;
        self.raw.deinit();
        connection.client.connection_pool.release(connection, self.operation.io());
        self.* = undefined;
    }

    pub fn send(self: *Request, body: ?[]const u8) Error!void {
        try self.operation.admitSend();
        self.body = body;
        self.write() catch {
            self.noteFailure();
            if (!self.retryAllowed(.send, error.WriteFailed)) return self.operation.fail(error.WriteFailed);
            try self.retry();
            self.write() catch return self.operation.fail(error.WriteFailed);
        };
    }

    /// A body as it is read: `head`, then `length` bytes of `source`, then
    /// `tail`. It is never held whole, and so never sent again. A source that
    /// ends early or fails ends the call as `InvalidRequest`; what went wrong
    /// with it is the caller's own fact to keep.
    pub fn sendFrom(self: *Request, head: []const u8, source: *Io.Reader, length: u64, tail: []const u8) Error!void {
        std.debug.assert(!self.replayable);
        const operation = self.operation;
        try operation.admitSend();
        self.raw.transfer_encoding = .{ .content_length = head.len + length + tail.len };
        self.writeFrom(head, source, length, tail) catch |err| return operation.fail(switch (err) {
            error.WriteFailed => error.WriteFailed,
            error.ReadFailed, error.EndOfStream => error.InvalidRequest,
        });
    }

    fn writeFrom(self: *Request, head: []const u8, source: *Io.Reader, length: u64, tail: []const u8) error{ WriteFailed, ReadFailed, EndOfStream }!void {
        var writer = try self.raw.sendBodyUnflushed(&.{});
        try writer.writer.writeAll(head);
        var piece: [64 * 1024]u8 = undefined;
        var left = length;
        while (left != 0) {
            const some = piece[0..@intCast(@min(left, piece.len))];
            try source.readSliceAll(some);
            try writer.writer.writeAll(some);
            left -= some.len;
        }
        try writer.writer.writeAll(tail);
        try writer.end();
        try self.raw.connection.?.flush();
    }

    fn write(self: *Request) error{WriteFailed}!void {
        self.operation.slot.?.wrote = false;
        if (self.body) |bytes| {
            self.raw.transfer_encoding = .{ .content_length = bytes.len };
            var writer = try self.raw.sendBodyUnflushed(&.{});
            try writer.writer.writeAll(bytes);
            try writer.end();
            try self.raw.connection.?.flush();
        } else try self.raw.sendBodiless();
    }

    /// Only a pooled connection's failure may be retried, once, on a new
    /// connection, and never for POST: (a) the request wrote nothing to the
    /// socket, or (b) it is replayable and not one response byte arrived.
    fn retryAllowed(self: *Request, stage: enum { send, head }, cause: anyerror) bool {
        const operation = self.operation;
        if (!operation.reused or operation.retried or self.method == .POST) return false;
        const connection = self.raw.connection.?;
        switch (stage) {
            .send => if (!operation.slot.?.wrote) return true,
            .head => switch (cause) {
                // EOF before the first head byte.
                error.HttpConnectionClosing => {},
                // A transport reset, not a TLS protocol failure. Windows
                // reports a reset read as Unexpected.
                error.ReadFailed => switch (connection.getReadError() orelse return false) {
                    error.ConnectionResetByPeer, error.Unexpected => {},
                    else => return false,
                },
                else => return false,
            },
        }
        return self.replayable and connection.reader().bufferedLen() == 0;
    }

    /// A failure before the head on the first, pooled attempt.
    fn noteFailure(self: *Request) void {
        if (self.operation.reused and !self.operation.retried) self.operation.stats.reuse_failed += 1;
    }

    fn retry(self: *Request) Error!void {
        const operation = self.operation;
        try operation.check();
        if (operation.control.budget == .progress) operation.transferred();
        operation.retried = true;
        operation.stats.retried += 1;
        const slot = operation.slot.?;
        const failed = self.raw.connection.?;
        self.raw.connection = null;
        self.raw.deinit();
        self.raw.connection = null;
        dispose(failed);
        var host_storage: [Io.net.HostName.max_len]u8 = undefined;
        const host = self.uri.getHost(&host_storage) catch return operation.fail(error.InvalidRequest);
        const protocol = Client.Protocol.fromUri(self.uri).?;
        const criteria: Client.ConnectionPool.Criteria = .{ .host = host, .port = self.uri.port orelse @as(u16, if (protocol == .tls) 443 else 80), .protocol = protocol };
        operation.retry_end = switch (operation.control.budget) {
            .connect => |duration| .fromNow(operation.io(), .{ .clock = .boot, .raw = duration }),
            .progress => |limits| .fromNow(operation.io(), .{ .clock = .boot, .raw = limits.connect }),
            else => operation.connect_end,
        };
        if (protocol == .tls) try operation.refreshTls(slot);
        const connection = try operation.connect(&slot.client, criteria);
        slot.created = .now(operation.io(), .boot);
        watchWrites(slot, connection);
        self.raw = operation.request(&slot.client, connection, self.method, self.uri, self.options) catch |err| {
            dispose(connection);
            return err;
        };
        self.body_complete = false;
        try operation.check();
        operation.phase = .send;
    }

    pub fn receiveHead(self: *Request) Error!Response {
        self.operation.phase = .head;
        const response = self.raw.receiveHead(&.{}) catch |err| response: {
            self.noteFailure();
            if (!self.retryAllowed(.head, err)) return self.operation.fail(headError(err));
            try self.retry();
            self.write() catch return self.operation.fail(error.WriteFailed);
            self.operation.phase = .head;
            break :response self.raw.receiveHead(&.{}) catch |again| return self.operation.fail(headError(again));
        };
        if (response.head.bytes.len > max_head_bytes) return self.operation.fail(error.InvalidResponse);
        const operation = self.operation;
        const elapsed = operation.opened.untilNow(operation.io()).raw.toMilliseconds();
        if (operation.reused and !operation.retried) operation.stats.head_ms_reused.record(elapsed) else operation.stats.head_ms_new.record(elapsed);
        self.operation.idle_limit = idleLimit(&response.head);
        const status = response.head.status;
        const has_body = self.method != .HEAD and status != .no_content and status != .not_modified and status.class() != .informational;
        // std may expose a non-final informational response or a 101 upgrade.
        // Neither can begin another HTTP exchange on this connection.
        if (status.class() == .informational) self.raw.connection.?.closing = true;
        self.body_complete = !has_body;
        if (self.body_complete) self.raw.reader.state = .ready;
        self.operation.phase = if (self.body_complete) .complete else .body;
        return .{ .head = response.head, .has_body = has_body, .request = self };
    }

    pub fn readAll(self: *Request, response: *Response, output: []u8) Error![]u8 {
        var writer: Io.Writer = .fixed(output);
        try self.stream(response, &writer);
        return writer.buffered();
    }

    /// The body as it arrives, written to `sink`, for a caller that consumes
    /// it while reading instead of holding all of it. The sink is flushed
    /// after every read from the connection, so it sees each piece when it
    /// comes, however small. A sink that refuses more (`WriteFailed`) ends
    /// the read as `ResponseTooLarge`; why it refused is the caller's own
    /// fact to keep.
    pub fn stream(self: *Request, response: *Response, sink: *Io.Writer) Error!void {
        var body: Body = undefined;
        try response.openBody(&body, &.{});
        defer body.deinit();
        while (true) {
            _ = body.reader.stream(sink, .unlimited) catch |err| switch (err) {
                error.EndOfStream => return,
                error.WriteFailed => return self.operation.fail(error.ResponseTooLarge),
                error.ReadFailed => return body.failure.?,
            };
            sink.flush() catch return self.operation.fail(error.ResponseTooLarge);
        }
    }
};

/// Header strings are borrowed until the first read. Open the body once and
/// keep it at a stable address for the duration of the synchronous consumer.
pub const Response = struct {
    head: Client.Response.Head,
    has_body: bool,
    request: *Request,

    pub fn openBody(self: *const Response, body: *Body, reader_buffer: []u8) Error!void {
        body.* = .{
            .request = self.request,
            .reader = .{ .vtable = &.{ .stream = Body.stream }, .buffer = reader_buffer, .seek = 0, .end = 0 },
        };
        if (self.request.body_complete) return;
        const size: usize = switch (self.head.content_encoding) {
            .identity => 0,
            .zstd => std.compress.zstd.default_window_len,
            .deflate, .gzip => std.compress.flate.max_window_len,
            .compress => return self.request.operation.fail(error.InvalidResponse),
        };
        body.window = self.request.operation.allocator().alloc(u8, size) catch return self.request.operation.fail(error.OutOfMemory);
        const raw = &self.request.raw.reader;
        body.source = raw.bodyReaderDecompressing(&body.transfer_buffer, self.head.transfer_encoding, self.head.content_length, self.head.content_encoding, &body.decompress, body.window);
        // A close-delimited response consumes the connection even on success.
        if (raw.state == .body_none) self.request.raw.connection.?.closing = true;
    }
};

pub const Body = struct {
    request: *Request,
    reader: Io.Reader,
    failure: ?Error = null,
    source: *Io.Reader = Io.Reader.ending,
    window: []u8 = &.{},
    transfer_buffer: [256]u8 = undefined,
    decompress: std.http.Decompress = undefined,

    pub fn deinit(self: *Body) void {
        std.crypto.secureZero(u8, &self.transfer_buffer);
        self.request.operation.allocator().free(self.window);
        self.* = undefined;
    }

    fn failed(self: *Body) error{ReadFailed} {
        const err: Error = if (self.request.raw.reader.body_err) |cause| switch (cause) {
            error.HttpChunkInvalid, error.HttpHeadersOversize => error.InvalidResponse,
            error.HttpChunkTruncated => error.ReadFailed,
        } else error.ReadFailed;
        self.failure = self.request.operation.fail(err);
        return error.ReadFailed;
    }

    fn stream(reader: *Io.Reader, sink: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *Body = @fieldParentPtr("reader", reader);
        if (self.failure != null) return error.ReadFailed;
        if (self.request.body_complete) return error.EndOfStream;
        return self.source.stream(sink, limit) catch |err| switch (err) {
            error.WriteFailed => error.WriteFailed,
            error.ReadFailed => self.failed(),
            error.EndOfStream => end: {
                const raw = &self.request.raw.reader;
                // A decoder can stop before the outer chunk terminator. Check
                // the framing before publishing EOF to any caller.
                if (self.window.len != 0 and raw.state != .ready) {
                    const transfer = if (raw.state == .body_none) raw.in else &raw.interface;
                    _ = transfer.discardRemaining() catch return self.failed();
                }
                if (raw.state != .ready and raw.state != .body_none) return self.failed();
                if (!validTrailers(raw.trailers)) {
                    self.failure = self.request.operation.fail(error.InvalidResponse);
                    return error.ReadFailed;
                }
                self.request.body_complete = true;
                self.request.operation.phase = .complete;
                break :end error.EndOfStream;
            },
        };
    }
};

// std locates the trailer terminator without parsing individual fields.
fn validTrailers(bytes: []const u8) bool {
    if (bytes.len == 0) return true;
    if (bytes.len > max_head_bytes or !std.mem.endsWith(u8, bytes, "\r\n\r\n")) return false;
    var lines = std.mem.splitSequence(u8, bytes[0 .. bytes.len - 4], "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return false;
        if (!contract.validHeaderName(line[0..colon]) or !contract.validHeaderValue(std.mem.trim(u8, line[colon + 1 ..], " \t"))) return false;
    }
    return true;
}

/// min(Keep-Alive timeout - margin, default). A timeout at or below the margin
/// means the connection is not kept; no or an unparsable hint keeps the default.
fn idleLimit(head: *const Client.Response.Head) Io.Duration {
    const default: Io.Duration = .fromSeconds(Engine.idle_seconds);
    var headers = head.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "keep-alive")) continue;
        var parameters = std.mem.tokenizeScalar(u8, header.value, ',');
        while (parameters.next()) |parameter| {
            const trimmed = std.mem.trim(u8, parameter, " \t");
            const separator = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, trimmed[0..separator], " \t"), "timeout")) continue;
            const seconds = std.fmt.parseInt(u32, std.mem.trim(u8, trimmed[separator + 1 ..], " \t"), 10) catch return default;
            if (seconds <= Engine.keep_alive_margin_seconds) return .fromNanoseconds(0);
            return .fromSeconds(@min(seconds - Engine.keep_alive_margin_seconds, Engine.idle_seconds));
        }
    }
    return default;
}

fn headError(err: Client.Request.ReceiveHeadError) Error {
    return switch (err) {
        error.HttpHeadersInvalid, error.HttpHeadersOversize, error.HttpContentEncodingUnsupported => error.InvalidResponse,
        else => error.ReadFailed,
    };
}

/// std exposes no count of bytes written, so a slot interposes on the socket
/// writer's drain. Every plain and TLS write passes through it: the TLS client
/// holds a pointer to this interface and reads its vtable on each call. Tests
/// fail in both directions if a std change bypasses this.
fn watchWrites(slot: *Engine.Slot, connection: *Client.Connection) void {
    const writer = &connection.stream_writer.interface;
    if (writer.vtable == &slot.watched_writes) return;
    slot.socket_writes = writer.vtable;
    slot.watched_writes = writer.vtable.*;
    slot.watched_writes.drain = watchedDrain;
    writer.vtable = &slot.watched_writes;
    const reader = &connection.stream_reader.interface;
    slot.socket_reads = reader.vtable;
    slot.watched_reads = reader.vtable.*;
    slot.watched_reads.readVec = watchedRead;
    slot.watched_reads.stream = watchedStream;
    reader.vtable = &slot.watched_reads;
}

fn watchedDrain(writer: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    const stream: *Io.net.Stream.Writer = @alignCast(@fieldParentPtr("interface", writer));
    const connection: *Client.Connection = @alignCast(@fieldParentPtr("stream_writer", stream));
    const slot: *Engine.Slot = @alignCast(@fieldParentPtr("client", connection.client));
    if (slot.progress) |op| op.beginTransfer();
    const buffered = writer.end;
    const consumed = try slot.socket_writes.drain(writer, data, splat);
    // drain consumes buffered bytes by lowering `end`, then reports the rest.
    if (consumed != 0 or writer.end < buffered) {
        slot.wrote = true;
        if (slot.progress) |op| op.transferred();
    }
    return consumed;
}

fn watchedRead(reader: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
    const stream: *Io.net.Stream.Reader = @alignCast(@fieldParentPtr("interface", reader));
    const connection: *Client.Connection = @alignCast(@fieldParentPtr("stream_reader", stream));
    const slot: *Engine.Slot = @alignCast(@fieldParentPtr("client", connection.client));
    if (slot.progress) |op| op.beginTransfer();
    // readVec may reset both cursors before filling an exhausted buffer.
    const buffered = reader.bufferedLen();
    const count = try slot.socket_reads.readVec(reader, data);
    if (count != 0 or reader.bufferedLen() > buffered) {
        if (slot.progress) |op| op.transferred();
    }
    return count;
}

fn watchedStream(reader: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
    const dest = limit.slice(try writer.writableSliceGreedy(1));
    var data = [_][]u8{dest};
    const count = try watchedRead(reader, &data);
    writer.advance(count);
    return count;
}

comptime {
    // The write watch depends on these std shapes; a change fails the build.
    std.debug.assert(@FieldType(Client.Connection, "stream_writer") == Io.net.Stream.Writer);
    std.debug.assert(@FieldType(Io.net.Stream.Writer, "interface") == Io.Writer);
    std.debug.assert(@FieldType(Io.Writer, "vtable") == *const Io.Writer.VTable);
    std.debug.assert(@FieldType(Client, "connection_pool") == Client.ConnectionPool);
}

/// Clears the previous request head (such as Authorization) and response bytes
/// (such as tokens) before a connection idles in the pool: the plaintext and
/// socket buffers of both directions. A buffer still holding unread or unsent
/// bytes means the connection is not clean, so it is not kept.
fn wipeIdle(connection: *Client.Connection) bool {
    const writers = [_]*Io.Writer{ connection.writer(), &connection.stream_writer.interface };
    const readers = [_]*Io.Reader{ connection.reader(), &connection.stream_reader.interface };
    for (writers) |writer| if (writer.end != 0) return false;
    for (readers) |reader| if (reader.bufferedLen() != 0) return false;
    for (writers) |writer| std.crypto.secureZero(u8, writer.buffer);
    for (readers) |reader| {
        reader.seek = 0;
        reader.end = 0;
        std.crypto.secureZero(u8, reader.buffer);
    }
    return true;
}

fn dispose(connection: *Client.Connection) void {
    connection.closing = true;
    connection.client.connection_pool.release(connection, connection.client.io);
}

test "HTTP Keep-Alive timeout parsing keeps a one second margin under the default" {
    const cases = [_]struct { header: ?[]const u8, seconds: i64 }{
        .{ .header = null, .seconds = 30 },
        .{ .header = "timeout=5, max=100", .seconds = 4 },
        .{ .header = "max=5,timeout=20", .seconds = 19 },
        .{ .header = "Timeout = 75", .seconds = 30 },
        .{ .header = "timeout=2", .seconds = 1 },
        .{ .header = "timeout=1", .seconds = 0 },
        .{ .header = "timeout=0", .seconds = 0 },
        .{ .header = "timeout=soon", .seconds = 30 },
        .{ .header = "max=100", .seconds = 30 },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        const bytes = if (case.header) |value|
            try std.fmt.bufPrint(&buffer, "HTTP/1.1 200 OK\r\nKeep-Alive: {s}\r\n\r\n", .{value})
        else
            "HTTP/1.1 200 OK\r\n\r\n";
        const head = try Client.Response.Head.parse(bytes);
        try std.testing.expectEqual(@as(i96, case.seconds * std.time.ns_per_s), idleLimit(&head).nanoseconds);
    }
}

test "HTTP failure origin covers every cause and timeout phase" {
    const expected = std.EnumArray(contract.Cause, ?log.Origin).init(.{
        .dns_failed = .environment,
        .connect_failed = .environment,
        .tls_failed = .environment,
        .invalid_response = .external_service,
        .response_too_large = .unknown,
        .write_failed = .unknown,
        .read_failed = .unknown,
        .invalid_request = .internal,
        .out_of_memory = .internal,
        .resource_limit = .internal,
        .cancelled = null,
        .deadline_exceeded = .unknown,
    });
    for (std.enums.values(contract.Cause)) |cause| {
        for (std.enums.values(contract.Phase)) |phase| {
            const origin = if (cause == .deadline_exceeded and (phase == .connect or phase == .resolve or phase == .tls)) log.Origin.environment else expected.get(cause);
            try std.testing.expectEqual(origin, log.httpFailureOrigin(cause, phase));
        }
    }
}

test "HTTP CA fallback logs only typed consumer, error and origin" {
    var records: log.testing.Records = .{};
    recordCaRescanFailure(records.sink(), .feedback, error.OutOfMemory);
    recordCaRescanFailure(records.sink(), .office_component, error.AccessDenied);
    try records.expect(0, .@"http.ca_rescan_failed", .warn, .{ .consumer = "feedback", .@"error" = "OutOfMemory", .origin = "internal" });
    try records.expect(1, .@"http.ca_rescan_failed", .warn, .{ .consumer = "office_component", .@"error" = "AccessDenied", .origin = "environment" });
}

test {
    _ = @import("transport_test.zig");
    _ = @import("idle_probe.zig");
    _ = @import("metawork_http_contract");
}

test "HTTP error and cause vocabularies are one to one" {
    var seen: std.EnumSet(contract.Cause) = .initEmpty();
    inline for (@typeInfo(Error).error_set.?) |field| {
        const cause = causeOf(@field(anyerror, field.name));
        try std.testing.expect(!seen.contains(cause));
        seen.insert(cause);
    }
    try std.testing.expectEqual(@typeInfo(contract.Cause).@"enum".fields.len, seen.count());
}

test "admission overlapping pool eviction fails cleanly and retire belongs to the lease" {
    var engine: Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    const owner = Isolation.of(.mcp_server, "first");
    for (&engine.slots) |*slot| slot.state = .leased;
    defer for (&engine.slots) |*slot| {
        slot.state = .available;
    };
    const retiring = &engine.slots[0];
    retiring.state = .evicting;
    retiring.isolation = owner;
    const target: Client.ConnectionPool.Criteria = .{ .protocol = .plain, .host = .{ .bytes = "example.test" }, .port = 80 };
    try std.testing.expectError(error.ResourceLimit, engine.lease(target, .public, false));
    engine.retire(owner);
    try std.testing.expect(!retiring.retire_on_release);
    engine.evict(retiring);
    const lease = try engine.lease(target, .public, false);
    try std.testing.expect(lease.slot == retiring);
    engine.retire(owner);
    try std.testing.expect(!lease.slot.retire_on_release);
}
