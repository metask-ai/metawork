//! A process's allowance for riding out a brief shortage on the execution
//! link.
//!
//! The link needs memory and threads to move a message: a copy for the
//! writer, room to reassemble what it reads, an encoding, a thread to serve a
//! request on. When the system refuses one of those, the process is in a
//! shortage. A machine whose commit limit is reached for a second refuses
//! every process at once and then recovers, and a link that ended on the
//! first refusal would end every Run in flight for a second's trouble.
//!
//! So a site refused for lack of room waits and tries again, within one
//! allowance the whole process shares: from the shortage's first refusal,
//! `budget_ms` of waiting in steps of `interval_ms`, whichever site is
//! waiting. Allowances of their own would add up, and the sum has to stay
//! well inside the UI half's heartbeat deadline, since a reader waiting here
//! is not reading pings. A site still refused when the allowance is spent
//! does what it did before there was one: the execution half exits, the UI
//! half gives the process up.
//!
//! A shortage ends once `quiet_ms` pass without a refusal. A refusal before
//! then belongs to the same shortage, whatever succeeded in between, so one
//! that comes after the allowance is spent stops at once instead of opening
//! another. That is deliberate: a machine that keeps running out is not
//! riding out a second, and repeated allowances would turn the bound into a
//! loop.
//!
//! Only a refusal that may pass is waited out: `error.OutOfMemory`, and
//! `error.SystemResources` from starting a thread. Any other failure is
//! returned as it came.
//!
//! Nothing is logged while a shortage lasts, because a record is itself an
//! allocation. When it ends -- waited out, or spent -- one summary is logged:
//! the refusals at each site, how long the shortage lasted and how long its
//! sites waited, and the system's commit headroom at either end when the
//! process can read it.

const std = @import("std");
const log = @import("metawork_log_contract");

pub const Policy = struct {
    /// The whole allowance of one shortage, from its first refusal.
    budget_ms: u32 = 1_500,
    /// Between one try at a site and the next.
    interval_ms: u32 = 50,
    /// A shortage ends this long after its last refusal.
    quiet_ms: u32 = 2_000,
};

/// Where a refusal happened, as the summary counts it.
pub const Site = enum {
    /// Room to reassemble a message being read.
    read_buffer,
    /// A copy of a message queued for the writer.
    send_copy,
    /// A copy of a message read, for the thread that handles it.
    receive_copy,
    /// Encoding a request or an answer.
    encode,
    /// Decoding a request or an answer.
    decode,
    /// What a call keeps while it is served: a Session's or a Run's entry,
    /// a lease, an answer held back, a stand-in, a callback's record.
    bookkeeping,
    /// An event read, made into the event the pump holds.
    event,
    /// The thread a request or a callback is served on.
    call_thread,
    /// The UI half's thread that watches a process.
    watch_thread,
    /// The UI half's thread that closes a Session.
    close_thread,
};

pub const Outcome = enum {
    /// No refusal for `quiet_ms`: every site got what it waited for.
    recovered,
    /// A site was still refused when the allowance ran out.
    exhausted,
};

/// The system's commit headroom, in bytes, when it can be read. Read at a
/// shortage's start and end; it must not allocate.
pub const Headroom = struct {
    context: ?*anyopaque = null,
    read_fn: *const fn (?*anyopaque) ?u64,
};

pub const Options = struct {
    policy: Policy = .{},
    /// Where a summary goes, read when one is logged: its owner may point
    /// its sink elsewhere after the allowance is made.
    log_sink: ?*const ?log.Sink = null,
    headroom: ?Headroom = null,
};

/// Whether `err` is a refusal that may pass.
pub fn recoverable(err: anyerror) bool {
    return err == error.OutOfMemory or err == error.SystemResources;
}

/// `shortage.wait(site)` where there may be no allowance: without one, the
/// first refusal is the last.
pub fn waitOut(shortage: ?*Shortage, site: Site) bool {
    const allowance = shortage orelse return false;
    return allowance.wait(site);
}

pub const Shortage = struct {
    io: std.Io,
    policy: Policy,
    log_sink: ?*const ?log.Sink,
    headroom: ?Headroom,

    mutex: std.Io.Mutex = .init,
    episode: ?Episode = null,
    /// Whether a shortage may be open, read without the lock so that the
    /// clock's `poll` costs nothing when none is.
    open: std.atomic.Value(bool) = .init(false),

    const Episode = struct {
        started_ms: i64,
        last_refusal_ms: i64,
        spent: bool = false,
        refusals: std.EnumArray(Site, u32) = .initFill(0),
        waited_ms: u64 = 0,
        headroom_start: ?u64,
    };

    /// What one shortage came to.
    pub const Summary = struct {
        outcome: Outcome,
        refusals: std.EnumArray(Site, u32),
        /// From the first refusal to the last, or to the one that spent the
        /// allowance.
        span_ms: u64,
        /// The pauses its sites took, summed over every thread that waited.
        waited_ms: u64,
        headroom_start: ?u64,
    };

    const Decision = union(enum) {
        pause_ms: u64,
        spent,
    };

    pub fn init(io: std.Io, options: Options) Shortage {
        return .{
            .io = io,
            .policy = options.policy,
            .log_sink = options.log_sink,
            .headroom = options.headroom,
        };
    }

    /// After a refusal at `site` that may pass: waits one interval and
    /// returns true while the allowance lasts, for the site to try again.
    /// False once it is spent; the site then does what it did before there
    /// was an allowance.
    pub fn wait(self: *Shortage, site: Site) bool {
        switch (self.decide(site)) {
            .spent => return false,
            .pause_ms => |pause| {
                std.Io.sleep(self.io, .fromMilliseconds(@intCast(pause)), .awake) catch {};
                return true;
            },
        }
    }

    /// The same decision as `wait`, for a caller that must not block: how
    /// long until the site may try again, or null once the allowance is
    /// spent. The caller arranges the next try itself.
    pub fn later(self: *Shortage, site: Site) ?u64 {
        return switch (self.decide(site)) {
            .spent => null,
            .pause_ms => |pause| pause,
        };
    }

    /// Calls `function(args)` until it returns anything other than a refusal
    /// that may pass, or the allowance is spent; returns what the last call
    /// returned.
    pub fn retry(
        self: *Shortage,
        site: Site,
        comptime function: anytype,
        args: anytype,
    ) @TypeOf(@call(.auto, function, args)) {
        while (true) {
            if (@call(.auto, function, args)) |value| {
                return value;
            } else |err| {
                if (!recoverable(err) or !self.wait(site)) return err;
            }
        }
    }

    /// Ends a shortage that has gone quiet, and logs it. For a clock the
    /// process keeps anyway; without one the next refusal ends it instead.
    pub fn poll(self: *Shortage) void {
        if (!self.open.load(.acquire)) return;
        const now = self.nowMs();
        self.mutex.lockUncancelable(self.io);
        const ended = self.endQuietLocked(now);
        self.mutex.unlock(self.io);
        if (ended) |summary| self.record(summary);
    }

    fn decide(self: *Shortage, site: Site) Decision {
        const now = self.nowMs();
        self.mutex.lockUncancelable(self.io);
        const ended = self.endQuietLocked(now);
        if (self.episode == null) {
            self.episode = .{
                .started_ms = now,
                .last_refusal_ms = now,
                .headroom_start = self.readHeadroom(),
            };
            self.open.store(true, .release);
        }
        const episode = &self.episode.?;
        episode.last_refusal_ms = now;
        episode.refusals.set(site, episode.refusals.get(site) +| 1);
        var spent: ?Summary = null;
        const decision: Decision = decision: {
            // Spent already: whoever comes after stops at once.
            if (episode.spent) break :decision .spent;
            const deadline = episode.started_ms + self.policy.budget_ms;
            if (now >= deadline) {
                episode.spent = true;
                spent = summarize(episode, .exhausted, now);
                break :decision .spent;
            }
            const pause: u64 = @intCast(@min(self.policy.interval_ms, deadline - now));
            episode.waited_ms += pause;
            break :decision .{ .pause_ms = pause };
        };
        self.mutex.unlock(self.io);
        // Outside the lock: a record may itself wait.
        if (ended) |summary| self.record(summary);
        if (spent) |summary| self.record(summary);
        return decision;
    }

    /// The summary of a shortage quiet since `quiet_ms` before `now`, if
    /// there is one to log; the shortage is over either way.
    fn endQuietLocked(self: *Shortage, now: i64) ?Summary {
        const episode = &(self.episode orelse return null);
        if (now - episode.last_refusal_ms < self.policy.quiet_ms) return null;
        const summary: ?Summary = if (episode.spent)
            null // logged when it was spent
        else
            summarize(episode, .recovered, episode.last_refusal_ms);
        self.episode = null;
        self.open.store(false, .release);
        return summary;
    }

    fn summarize(episode: *const Episode, outcome: Outcome, end_ms: i64) Summary {
        return .{
            .outcome = outcome,
            .refusals = episode.refusals,
            .span_ms = @intCast(end_ms - episode.started_ms),
            .waited_ms = episode.waited_ms,
            .headroom_start = episode.headroom_start,
        };
    }

    fn readHeadroom(self: *const Shortage) ?u64 {
        const source = self.headroom orelse return null;
        return source.read_fn(source.context);
    }

    fn nowMs(self: *const Shortage) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    fn record(self: *Shortage, summary: Summary) void {
        const sink = (self.log_sink orelse return).* orelse return;
        const counts = summary.refusals;
        const fields = .{
            .outcome = summary.outcome,
            .span_ms = summary.span_ms,
            .waited_ms = summary.waited_ms,
            .commit_headroom_start_bytes = summary.headroom_start,
            .commit_headroom_end_bytes = self.readHeadroom(),
            .read_buffer = refused(counts, .read_buffer),
            .send_copy = refused(counts, .send_copy),
            .receive_copy = refused(counts, .receive_copy),
            .encode = refused(counts, .encode),
            .decode = refused(counts, .decode),
            .bookkeeping = refused(counts, .bookkeeping),
            .event = refused(counts, .event),
            .call_thread = refused(counts, .call_thread),
            .watch_thread = refused(counts, .watch_thread),
            .close_thread = refused(counts, .close_thread),
            // Whether the machine or this process ran short takes the
            // headroom to tell, which the exit's own record weighs.
            .origin = log.Origin.unknown,
        };
        switch (summary.outcome) {
            .recovered => sink.record(.warn, .@"execution.shortage_ended", fields),
            .exhausted => sink.record(.@"error", .@"execution.shortage_ended", fields),
        }
    }

    fn refused(counts: std.EnumArray(Site, u32), site: Site) ?u32 {
        const count = counts.get(site);
        return if (count == 0) null else count;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A clock that moves only when told to, or when a pause sleeps on it.
const Clock = struct {
    ms: i64 = 0,
    vtable: std.Io.VTable = undefined,

    fn io(self: *Clock) std.Io {
        self.vtable = testing.io.vtable.*;
        self.vtable.now = now;
        self.vtable.sleep = sleep;
        return .{ .userdata = self, .vtable = &self.vtable };
    }

    fn now(context: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
        const self: *Clock = @ptrCast(@alignCast(context.?));
        return std.Io.Timestamp.zero.addDuration(.fromMilliseconds(self.ms));
    }

    fn sleep(context: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const self: *Clock = @ptrCast(@alignCast(context.?));
        self.ms += timeout.duration.raw.toMilliseconds();
    }
};

const Summaries = struct {
    records: log.testing.Records = .{ .only = .@"execution.shortage_ended" },
    current: ?log.Sink = null,

    fn sink(self: *Summaries) *const ?log.Sink {
        self.current = self.records.sink();
        return &self.current;
    }
};

test "refusals at different sites share one deadline instead of adding up" {
    var clock: Clock = .{};
    var summaries: Summaries = .{};
    var shortage = Shortage.init(clock.io(), .{ .log_sink = summaries.sink() });
    var turns: usize = 0;
    // Two sites refused in turn, each waiting as if alone.
    while (shortage.wait(if (turns % 2 == 0) .send_copy else .call_thread)) turns += 1;
    // 1.5 s of 50 ms steps, and not a step more.
    try testing.expectEqual(@as(usize, 30), turns);
    try testing.expectEqual(@as(i64, 1_500), clock.ms);
    try testing.expectEqual(@as(usize, 1), summaries.records.count);
    try summaries.records.expect(0, .@"execution.shortage_ended", .@"error", .{
        .outcome = "exhausted",
        .span_ms = 1_500,
        .waited_ms = 1_500,
        .send_copy = 16,
        .call_thread = 15,
        .read_buffer = null,
        .origin = "unknown",
    });
}

test "a refusal within the quiet time of the last belongs to the same shortage and stops at once once it is spent" {
    // 0 s refused, 0.2 s recovered, 1.6 s refused again: still the same
    // shortage, whose 1.5 s are gone, so the site stops without waiting.
    var clock: Clock = .{};
    var summaries: Summaries = .{};
    var shortage = Shortage.init(clock.io(), .{ .log_sink = summaries.sink() });
    try testing.expect(shortage.wait(.receive_copy));
    try testing.expectEqual(@as(i64, 50), clock.ms);
    clock.ms = 200; // the next try succeeded
    clock.ms = 1_600;
    try testing.expect(!shortage.wait(.receive_copy));
    try testing.expectEqual(@as(i64, 1_600), clock.ms);
    try testing.expectEqual(@as(usize, 1), summaries.records.count);
    try summaries.records.expect(0, .@"execution.shortage_ended", .@"error", .{
        .outcome = "exhausted",
        .span_ms = 1_600,
        .waited_ms = 50,
        .receive_copy = 2,
        .origin = "unknown",
    });
    // Everyone after stops at once too, and nothing more is logged.
    try testing.expect(!shortage.wait(.encode));
    try testing.expectEqual(@as(usize, 1), summaries.records.count);
}

test "a shortage quiet for two seconds is over, and the next refusal has a whole allowance" {
    var clock: Clock = .{};
    var summaries: Summaries = .{};
    var shortage = Shortage.init(clock.io(), .{ .log_sink = summaries.sink() });
    try testing.expect(shortage.wait(.decode));
    try testing.expect(shortage.wait(.decode));
    // Nothing is logged while it lasts.
    try testing.expectEqual(@as(usize, 0), summaries.records.count);
    // Quiet is counted from the last refusal, at 50 ms.
    clock.ms = 50 + 1_999;
    shortage.poll();
    try testing.expectEqual(@as(usize, 0), summaries.records.count);
    clock.ms = 50 + 2_000;
    shortage.poll();
    try testing.expectEqual(@as(usize, 1), summaries.records.count);
    try summaries.records.expect(0, .@"execution.shortage_ended", .warn, .{
        .outcome = "recovered",
        .span_ms = 50,
        .waited_ms = 100,
        .decode = 2,
        .commit_headroom_start_bytes = null,
        .origin = "unknown",
    });
    // Polled again, it is already over.
    shortage.poll();
    try testing.expectEqual(@as(usize, 1), summaries.records.count);
    // A new shortage, with a whole allowance of its own.
    const started = clock.ms;
    var turns: usize = 0;
    while (shortage.wait(.encode)) turns += 1;
    try testing.expectEqual(@as(usize, 30), turns);
    try testing.expectEqual(started + 1_500, clock.ms);
}

test "a quiet shortage is also ended by the next refusal when nothing polled it" {
    var clock: Clock = .{};
    var summaries: Summaries = .{};
    var shortage = Shortage.init(clock.io(), .{ .log_sink = summaries.sink() });
    try testing.expect(shortage.wait(.event));
    clock.ms += 5_000;
    try testing.expect(shortage.wait(.bookkeeping));
    try testing.expectEqual(@as(usize, 1), summaries.records.count);
    try summaries.records.expect(0, .@"execution.shortage_ended", .warn, .{ .outcome = "recovered", .event = 1, .bookkeeping = null, .origin = "unknown" });
}

test "only a refusal that may pass is tried again" {
    var clock: Clock = .{};
    var shortage = Shortage.init(clock.io(), .{});
    const Flaky = struct {
        refusals: usize,
        calls: usize = 0,

        fn call(self: *@This(), failure: anyerror) anyerror!u32 {
            self.calls += 1;
            if (self.calls <= self.refusals) return failure;
            return 7;
        }
    };
    var memory: Flaky = .{ .refusals = 2 };
    try testing.expectEqual(@as(u32, 7), try shortage.retry(.encode, Flaky.call, .{ &memory, error.OutOfMemory }));
    try testing.expectEqual(@as(usize, 3), memory.calls);
    try testing.expectEqual(@as(i64, 100), clock.ms);

    var threads: Flaky = .{ .refusals = 1 };
    try testing.expectEqual(@as(u32, 7), try shortage.retry(.call_thread, Flaky.call, .{ &threads, error.SystemResources }));
    try testing.expectEqual(@as(i64, 150), clock.ms);

    // Anything else comes back at once, with no wait and no try after it.
    var broken: Flaky = .{ .refusals = 5 };
    try testing.expectError(error.Malformed, shortage.retry(.decode, Flaky.call, .{ &broken, error.Malformed }));
    try testing.expectEqual(@as(usize, 1), broken.calls);
    var quota: Flaky = .{ .refusals = 5 };
    try testing.expectError(error.ThreadQuotaExceeded, shortage.retry(.call_thread, Flaky.call, .{ &quota, error.ThreadQuotaExceeded }));
    try testing.expectEqual(@as(i64, 150), clock.ms);
}

test "without an allowance the first refusal is the last" {
    try testing.expect(!waitOut(null, .send_copy));
}

test "a caller that must not block is told when to try again, until the allowance is spent" {
    var clock: Clock = .{};
    var shortage = Shortage.init(clock.io(), .{});
    try testing.expectEqual(@as(?u64, 50), shortage.later(.close_thread));
    // It did not sleep.
    try testing.expectEqual(@as(i64, 0), clock.ms);
    clock.ms = 1_480;
    // The last pause ends on the deadline, not past it.
    try testing.expectEqual(@as(?u64, 20), shortage.later(.close_thread));
    clock.ms = 1_500;
    try testing.expectEqual(@as(?u64, null), shortage.later(.close_thread));
}

test "the summary carries the headroom at either end when the process can read it" {
    var clock: Clock = .{};
    var summaries: Summaries = .{};
    const Readings = struct {
        values: [2]u64 = .{ 64 << 20, 3 << 30 },
        next: usize = 0,

        fn read(context: ?*anyopaque) ?u64 {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            defer self.next += 1;
            return self.values[self.next];
        }
    };
    var readings: Readings = .{};
    var shortage = Shortage.init(clock.io(), .{
        .log_sink = summaries.sink(),
        .headroom = .{ .context = &readings, .read_fn = Readings.read },
    });
    try testing.expect(shortage.wait(.read_buffer));
    clock.ms += 2_000;
    shortage.poll();
    try summaries.records.expect(0, .@"execution.shortage_ended", .warn, .{
        .commit_headroom_start_bytes = 64 << 20,
        .commit_headroom_end_bytes = 3 << 30,
        .read_buffer = 1,
        .outcome = "recovered",
        .origin = "unknown",
    });
}
