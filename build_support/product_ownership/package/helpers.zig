//! The other file of the G4 synthetic package.

const Runtime = @import("driver.zig").Runtime;

pub fn settle(self: *Runtime) void {
    self.syncLifecycle();
}

pub fn leaf() void {}

/// Whatever it is given, it calls `stop` on it.
pub fn relay(target: anytype) void {
    target.stop();
}

pub const Candidate = struct {
    stopped: bool = false,

    pub fn stop(self: *Candidate) void {
        self.stopped = true;
    }
};
