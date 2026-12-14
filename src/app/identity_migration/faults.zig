//! Crash injection for the identity migration's tests: every step that
//! changes the disk or the credential store first calls `step`, and a test
//! that counts down to a step stops the migration there as a crash would.
//! Production passes null.
const builtin = @import("builtin");

pub const Faults = struct {
    /// Steps left before the injected crash; null never crashes.
    countdown: ?usize = null,
    /// Steps taken, so a test learns how many crash points a run has.
    taken: usize = 0,

    pub fn crashAt(index: usize) Faults {
        return .{ .countdown = index };
    }
};

pub const Crash = error{InjectedCrash};

pub fn step(faults: ?*Faults) Crash!void {
    if (!builtin.is_test) return;
    const self = faults orelse return;
    if (self.countdown) |*left| {
        if (left.* == 0) return error.InjectedCrash;
        left.* -= 1;
    }
    self.taken += 1;
}
