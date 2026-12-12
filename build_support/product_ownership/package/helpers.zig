//! The other file of the G4 synthetic package.

const Runtime = @import("driver.zig").Runtime;

pub fn settle(self: *Runtime) void {
    self.syncLifecycle();
}

pub fn leaf() void {}
