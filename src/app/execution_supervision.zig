//! When the UI half may start an execution process, and what it makes of one
//! it lost.
//!
//! Nothing here starts, waits or reads a clock. The execution owner asks on
//! every start whether one may happen now, and the answer is immediate: a
//! caller on the main thread holding the spawn lock is never made to wait for
//! a condition to clear. A start that may not happen is answered as a process
//! that died would answer it, and the next ask decides afresh, so a start is
//! still made on demand and never by a loop of this module's own.
//!
//! ## Why a process was lost
//!
//! Four facts are kept apart, by whoever has each one: the process's own
//! report that it is ending for want of memory or a thread, sent on the link
//! as its last frame and possibly lost with it; why this half gave the
//! process up (`execution.lost`'s reason); the machine's commit headroom, as
//! the process read it when it failed and as this half read it on noticing
//! the loss; and how the process ended, by its exit status and whether this
//! half ended it (`execution.reaped`). Only the first and third decide the
//! cause, and only together: a report with no low reading, or a low reading
//! with no report, is not evidence that the machine ran out. Without both the
//! cause is `unexpected`.
//!
//! ## What holds a start back
//!
//! Three things, checked in this order:
//!
//!   * a pause, after `loop_losses` losses within `loop_window_ms`, failed
//!     starts included and orderly stops not, or at once when a process says
//!     it will not run as it was started. Only `restart` ends it: a
//!     process that keeps being lost is not started again until someone asks
//!     for it in so many words;
//!   * a deferral, after a loss judged `resource_exhaustion`. It ends at the
//!     first ask that finds the machine's headroom back at
//!     `recovered_headroom_percent` of its limit, or once
//!     `deferral_cap_ms` has passed since the loss. Only a judged loss begins
//!     one and only those two things end it, so it begins and ends once per
//!     loss: a reading that dips again after it ended starts nothing, and the
//!     share that ends it is well above the share that judges a loss, so a
//!     machine hovering at one of them does not move between the two states;
//!   * a hold, after `quick_losses_allowed` processes in a row ended within
//!     `quick_loss_ms` of starting: two seconds, doubling with each further
//!     such loss up to a minute.

const std = @import("std");
const commit_headroom = @import("metawork_commit_headroom");

const Headroom = commit_headroom.Headroom;

/// Below this share of the limit the machine had too little left for a
/// failure to allocate to be anything but the machine's. Measured on the
/// machine of #51537: 0.15% at the moment of failure, 22% in ordinary use.
pub const low_headroom_percent: u64 = 2;
/// A deferral ends once the machine has this share of its limit again.
pub const recovered_headroom_percent: u64 = 5;
/// A deferral ends this long after the loss that began it, whatever the
/// machine reads.
pub const deferral_cap_ms: i64 = 30_000;

/// Losses that pause automatic starts once they all fall within the window.
pub const loop_losses: usize = 4;
pub const loop_window_ms: i64 = 60_000;

/// A process that ends within this of starting counts towards a hold.
pub const quick_loss_ms: i64 = 10_000;
/// Quick losses in a row before starts are held back.
pub const quick_losses_allowed: u32 = 3;
/// The first hold; each further quick loss doubles it, up to the cap.
pub const start_hold_first_ms: i64 = 2_000;
pub const start_hold_cap_ms: i64 = 60_000;

pub const Cause = enum {
    /// The process said it could not get memory or a thread, and the machine
    /// had all but run out.
    resource_exhaustion,
    /// Anything the evidence does not settle.
    unexpected,
};

/// What there is to judge a loss by.
pub const Evidence = struct {
    /// The process's own report, if one arrived before its link ended.
    reported: ?Report = null,
    /// This half's own reading when it noticed the loss.
    sampled: ?Headroom = null,
};

/// A process's report that it is ending for want of memory or a thread.
pub const Report = struct {
    /// The machine's headroom when the process failed, if it had a reading.
    headroom: ?Headroom,
};

pub fn judge(evidence: Evidence) Cause {
    const report = evidence.reported orelse return .unexpected;
    for ([_]?Headroom{ report.headroom, evidence.sampled }) |reading| {
        if (reading) |value| if (low(value)) return .resource_exhaustion;
    }
    return .unexpected;
}

/// Whether a reading is low enough to show the machine ran out.
pub fn low(reading: Headroom) bool {
    return below(reading, low_headroom_percent);
}

/// Whether a reading shows the machine has room again.
pub fn recovered(reading: Headroom) bool {
    return !below(reading, recovered_headroom_percent);
}

fn below(reading: Headroom, percent: u64) bool {
    return @as(u128, reading.available_bytes) * 100 < @as(u128, reading.limit_bytes) * percent;
}

/// Whether starts are held back now, and by what.
pub const Availability = enum { available, held, deferred, paused };

pub const Admission = union(enum) {
    start,
    /// Held back after quick losses, until this time.
    held: i64,
    deferred,
    paused,
};

/// How an ask was answered, and anything it changed, for the caller to log.
pub const Decision = struct {
    admission: Admission,
    /// A deferral this ask ended, and why.
    resumed: ?Resumption = null,
};

pub const Resumption = union(enum) {
    /// The machine has room again: this reading.
    recovered: Headroom,
    /// The cap passed.
    cap,
};

/// What a loss began, for the caller to log.
pub const Change = struct {
    /// A hold, and how long it lasts.
    hold_ms: ?i64 = null,
    deferred: bool = false,
    paused: bool = false,
    /// Losses counted when the pause began.
    losses: usize = 0,
};

pub const Policy = struct {
    /// Quick losses in a row, and the time before which none is started
    /// because of them.
    quick_losses: u32 = 0,
    starts_held_until_ms: i64 = 0,
    /// The loss a deferral began at; null when starts are not deferred.
    deferred_since_ms: ?i64 = null,
    /// When the latest losses happened, oldest first.
    losses: [loop_losses]i64 = @splat(0),
    loss_count: usize = 0,
    paused: bool = false,

    /// Counts a loss: a process given up `lived_ms` after it started, or a
    /// start that failed (`lived_ms` zero). An orderly stop is not one.
    pub fn noteLoss(self: *Policy, now_ms: i64, lived_ms: i64, cause: Cause) Change {
        var change: Change = .{};
        if (lived_ms >= quick_loss_ms) {
            self.quick_losses = 0;
        } else {
            self.quick_losses +|= 1;
            if (self.quick_losses >= quick_losses_allowed) {
                const doublings: u6 = @intCast(@min(self.quick_losses - quick_losses_allowed, 5));
                const hold_ms = @min(start_hold_first_ms << doublings, start_hold_cap_ms);
                self.starts_held_until_ms = now_ms + hold_ms;
                change.hold_ms = hold_ms;
            }
        }
        if (cause == .resource_exhaustion) {
            self.deferred_since_ms = now_ms;
            change.deferred = true;
        }
        if (self.loss_count == loop_losses) {
            std.mem.copyForwards(i64, self.losses[0 .. loop_losses - 1], self.losses[1..]);
            self.loss_count -= 1;
        }
        self.losses[self.loss_count] = now_ms;
        self.loss_count += 1;
        if (!self.paused and self.loss_count == loop_losses and now_ms - self.losses[0] <= loop_window_ms) {
            self.paused = true;
            change.paused = true;
            change.losses = self.loss_count;
        }
        return change;
    }

    /// Whether an ask needs a reading of the machine to be answered: only
    /// while deferred, and not once the cap has passed.
    pub fn wantsReading(self: *const Policy, now_ms: i64) bool {
        if (self.paused) return false;
        const since = self.deferred_since_ms orelse return false;
        return now_ms - since < deferral_cap_ms;
    }

    /// Whether a start may happen now. `reading` is the machine as it reads
    /// now, when `wantsReading` said one was needed; null when there is no
    /// reading, which ends a deferral only at its cap.
    pub fn admit(self: *Policy, now_ms: i64, reading: ?Headroom) Decision {
        if (self.paused) return .{ .admission = .paused };
        var decision: Decision = .{ .admission = .start };
        if (self.deferred_since_ms) |since| {
            if (now_ms - since >= deferral_cap_ms) {
                decision.resumed = .cap;
            } else if (reading) |value| {
                if (recovered(value)) decision.resumed = .{ .recovered = value };
            }
            if (decision.resumed == null) return .{ .admission = .deferred };
            self.deferred_since_ms = null;
        }
        if (now_ms < self.starts_held_until_ms) decision.admission = .{ .held = self.starts_held_until_ms };
        return decision;
    }

    /// What an ask now would meet, without a reading: a deferral stands
    /// until an ask ends it.
    pub fn availability(self: *const Policy, now_ms: i64) Availability {
        if (self.paused) return .paused;
        if (self.deferred_since_ms) |since| if (now_ms - since < deferral_cap_ms) return .deferred;
        if (now_ms < self.starts_held_until_ms) return .held;
        return .available;
    }

    /// A process said that the next one started the same way would not run
    /// either: none is until someone asks.
    pub fn pause(self: *Policy) void {
        self.paused = true;
    }

    /// Someone asked for the process in so many words: every count starts
    /// over, and nothing holds the next start back.
    pub fn restart(self: *Policy) void {
        self.* = .{};
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const gib: u64 = 1024 * 1024 * 1024;
/// The machine of #51537 when it failed, and in ordinary use.
const exhausted: Headroom = .{ .available_bytes = 110 * 1024 * 1024, .limit_bytes = 74 * gib };
const ordinary: Headroom = .{ .available_bytes = 10 * gib, .limit_bytes = 47 * gib };
/// Between the share that judges a loss and the share that ends a deferral.
const between: Headroom = .{ .available_bytes = 3 * gib, .limit_bytes = 100 * gib };

test "a loss is the machine's only with the process's report and a low reading together" {
    // Report and low reading, by either side.
    try testing.expectEqual(Cause.resource_exhaustion, judge(.{ .reported = .{ .headroom = exhausted } }));
    try testing.expectEqual(Cause.resource_exhaustion, judge(.{ .reported = .{ .headroom = null }, .sampled = exhausted }));
    try testing.expectEqual(Cause.resource_exhaustion, judge(.{ .reported = .{ .headroom = exhausted }, .sampled = ordinary }));
    // A report alone: the machine had room, or nobody could read it.
    try testing.expectEqual(Cause.unexpected, judge(.{ .reported = .{ .headroom = ordinary }, .sampled = ordinary }));
    try testing.expectEqual(Cause.unexpected, judge(.{ .reported = .{ .headroom = null } }));
    try testing.expectEqual(Cause.unexpected, judge(.{ .reported = .{ .headroom = between }, .sampled = between }));
    // A low reading alone: the process ended for some other reason.
    try testing.expectEqual(Cause.unexpected, judge(.{ .sampled = exhausted }));
    // Neither.
    try testing.expectEqual(Cause.unexpected, judge(.{}));
}

test "low and recovered leave a band between them" {
    try testing.expect(low(exhausted));
    try testing.expect(!recovered(exhausted));
    try testing.expect(!low(between));
    try testing.expect(!recovered(between));
    try testing.expect(!low(ordinary));
    try testing.expect(recovered(ordinary));
    // At the boundaries.
    try testing.expect(low(.{ .available_bytes = 1_999, .limit_bytes = 100_000 }));
    try testing.expect(!low(.{ .available_bytes = 2_000, .limit_bytes = 100_000 }));
    try testing.expect(!recovered(.{ .available_bytes = 4_999, .limit_bytes = 100_000 }));
    try testing.expect(recovered(.{ .available_bytes = 5_000, .limit_bytes = 100_000 }));
    // No overflow at the largest readings.
    try testing.expect(recovered(.{ .available_bytes = std.math.maxInt(u64), .limit_bytes = std.math.maxInt(u64) }));
}

test "a process that will not run as it was started is not started again until someone asks" {
    var policy: Policy = .{};
    policy.pause();
    try testing.expectEqual(Availability.paused, policy.availability(0));
    // No time passing ends it.
    try testing.expectEqual(Admission.paused, policy.admit(loop_window_ms * 1_000, null).admission);
    policy.restart();
    try testing.expectEqual(Admission.start, policy.admit(1, null).admission);
}

test "a deferral answers at once and ends when the machine has room again" {
    var policy: Policy = .{};
    const change = policy.noteLoss(1_000, 60_000, .resource_exhaustion);
    try testing.expect(change.deferred);
    try testing.expectEqual(Availability.deferred, policy.availability(1_000));

    // Every ask is answered now, without a start, while the machine is low
    // or unread.
    try testing.expect(policy.wantsReading(1_001));
    try testing.expectEqual(Admission.deferred, policy.admit(1_001, exhausted).admission);
    try testing.expectEqual(Admission.deferred, policy.admit(2_000, null).admission);
    try testing.expectEqual(Admission.deferred, policy.admit(3_000, between).admission);

    // The first ask that finds room starts one, and says so once.
    const resumed = policy.admit(4_000, ordinary);
    try testing.expectEqual(Admission.start, resumed.admission);
    try testing.expectEqual(ordinary, resumed.resumed.?.recovered);
    try testing.expectEqual(Availability.available, policy.availability(4_000));
    // A reading that dips again afterwards defers nothing: only a judged
    // loss begins a deferral.
    try testing.expect(!policy.wantsReading(4_001));
    const after = policy.admit(4_001, exhausted);
    try testing.expectEqual(Admission.start, after.admission);
    try testing.expect(after.resumed == null);
}

test "a deferral ends at its cap however the machine reads" {
    var policy: Policy = .{};
    _ = policy.noteLoss(0, 60_000, .resource_exhaustion);
    try testing.expectEqual(Admission.deferred, policy.admit(deferral_cap_ms - 1, exhausted).admission);
    try testing.expect(!policy.wantsReading(deferral_cap_ms));
    const resumed = policy.admit(deferral_cap_ms, null);
    try testing.expectEqual(Admission.start, resumed.admission);
    try testing.expectEqual(Resumption.cap, resumed.resumed.?);
    try testing.expectEqual(Admission.start, policy.admit(deferral_cap_ms + 1, exhausted).admission);
}

test "only a loss judged the machine's defers a start" {
    var policy: Policy = .{};
    const change = policy.noteLoss(0, 60_000, .unexpected);
    try testing.expect(!change.deferred);
    try testing.expect(!policy.wantsReading(1));
    try testing.expectEqual(Admission.start, policy.admit(1, exhausted).admission);
}

test "a new judged loss during a deferral restarts its cap" {
    var policy: Policy = .{};
    _ = policy.noteLoss(0, 60_000, .resource_exhaustion);
    _ = policy.noteLoss(20_000, 60_000, .resource_exhaustion);
    try testing.expectEqual(Admission.deferred, policy.admit(deferral_cap_ms + 1, null).admission);
    try testing.expectEqual(Admission.start, policy.admit(20_000 + deferral_cap_ms, null).admission);
}

test "a deferral that ends still meets a hold the same losses began" {
    var policy: Policy = .{};
    _ = policy.noteLoss(0, 0, .unexpected);
    _ = policy.noteLoss(10, 0, .unexpected);
    const change = policy.noteLoss(20, 0, .resource_exhaustion);
    try testing.expectEqual(@as(?i64, start_hold_first_ms), change.hold_ms);
    const resumed = policy.admit(30, ordinary);
    try testing.expectEqual(Admission{ .held = 20 + start_hold_first_ms }, resumed.admission);
    try testing.expect(resumed.resumed != null);
    try testing.expectEqual(Availability.held, policy.availability(30));
    try testing.expectEqual(Admission.start, policy.admit(20 + start_hold_first_ms, null).admission);
}

test "quick losses hold starts back, doubling up to the cap, and a long life clears them" {
    // Losses a window apart, so the loop guard, tested on its own, stays out.
    var policy: Policy = .{};
    var now_ms: i64 = 0;
    const Step = struct {
        fn loss(state: *Policy, at: *i64, lived_ms: i64) Change {
            at.* += loop_window_ms + 1;
            return state.noteLoss(at.*, lived_ms, .unexpected);
        }
    };
    try testing.expect(Step.loss(&policy, &now_ms, 100).hold_ms == null);
    try testing.expect(Step.loss(&policy, &now_ms, 100).hold_ms == null);
    try testing.expectEqual(@as(?i64, 2_000), Step.loss(&policy, &now_ms, 100).hold_ms);
    try testing.expectEqual(Admission{ .held = now_ms + 2_000 }, policy.admit(now_ms, null).admission);
    try testing.expectEqual(@as(?i64, 4_000), Step.loss(&policy, &now_ms, 100).hold_ms);
    for (0..10) |_| _ = Step.loss(&policy, &now_ms, 100);
    try testing.expectEqual(@as(?i64, start_hold_cap_ms), Step.loss(&policy, &now_ms, 100).hold_ms);
    try testing.expect(!policy.paused);
    try testing.expect(Step.loss(&policy, &now_ms, quick_loss_ms).hold_ms == null);
    try testing.expectEqual(@as(u32, 0), policy.quick_losses);
}

test "four losses within a minute pause starts, failed starts included" {
    var policy: Policy = .{};
    // Lived long enough that no hold is involved; three are not enough.
    try testing.expect(!policy.noteLoss(0, 60_000, .unexpected).paused);
    try testing.expect(!policy.noteLoss(20_000, 60_000, .unexpected).paused);
    // A start that failed counts as a loss.
    try testing.expect(!policy.noteLoss(40_000, 0, .unexpected).paused);
    try testing.expectEqual(Availability.available, policy.availability(40_000));
    const change = policy.noteLoss(loop_window_ms, 60_000, .unexpected);
    try testing.expect(change.paused);
    try testing.expectEqual(loop_losses, change.losses);

    // Paused: answered at once, however long it has been and however the
    // machine reads, and a further loss does not pause it again.
    try testing.expectEqual(Availability.paused, policy.availability(loop_window_ms * 10));
    try testing.expectEqual(Admission.paused, policy.admit(loop_window_ms * 10, ordinary).admission);
    try testing.expect(!policy.wantsReading(loop_window_ms * 10));
    try testing.expect(!policy.noteLoss(loop_window_ms + 1, 60_000, .unexpected).paused);

    // Only a restart ends it, and the count starts over.
    policy.restart();
    try testing.expectEqual(Availability.available, policy.availability(loop_window_ms + 2));
    try testing.expectEqual(Admission.start, policy.admit(loop_window_ms + 2, null).admission);
    for (0..loop_losses - 1) |index| try testing.expect(!policy.noteLoss(loop_window_ms + 3 + @as(i64, @intCast(index)), 60_000, .unexpected).paused);
    try testing.expect(policy.noteLoss(loop_window_ms + 10, 60_000, .unexpected).paused);
}

test "losses spread wider than the window never pause" {
    var policy: Policy = .{};
    var now_ms: i64 = 0;
    for (0..20) |_| {
        try testing.expect(!policy.noteLoss(now_ms, 60_000, .unexpected).paused);
        now_ms += @divTrunc(loop_window_ms, @as(i64, loop_losses - 1)) + 1;
    }
    try testing.expectEqual(Availability.available, policy.availability(now_ms));
}

test "a restart also ends a deferral and a hold" {
    var policy: Policy = .{};
    for (0..3) |_| _ = policy.noteLoss(0, 0, .resource_exhaustion);
    try testing.expectEqual(Availability.deferred, policy.availability(1));
    policy.restart();
    try testing.expectEqual(Availability.available, policy.availability(1));
    try testing.expectEqual(Admission.start, policy.admit(1, null).admission);
}
