//! G4 synthetic package: the execution table and an owner callback must not
//! reach a reentry root through any chain of package calls.

const helpers = @import("helpers.zig");

pub const Runtime = struct {
    driving: bool = false,

    // guard: reentry-root
    pub fn drive(self: *Runtime) void {
        if (self.driving) @panic("Task driver reentered");
        self.driving = true;
        defer self.driving = false;
    }

    // guard: reentry-root
    pub fn syncLifecycle(self: *Runtime) void {
        self.drive();
    }

    /// A doc comment above the marker hides nothing.
    // guard: exec-table
    fn executeRestore(self: *Runtime) void { // G4 violation: three calls away from syncLifecycle
        self.refreshAfterRestore();
    }

    fn refreshAfterRestore(self: *Runtime) void {
        helpers.settle(self);
    }

    // guard: exec-table
    fn executePersist(self: *Runtime) void {
        // allowed: only another owner's work
        _ = self;
        helpers.leaf();
    }

    // guard: owner-callback
    /// Nor does one below it.
    fn scheduleLaunch(context: *anyopaque) void { // G4 violation: runs a command entry on the spot
        const self: *Runtime = @ptrCast(@alignCast(context));
        self.sendInput();
    }

    // guard: reentry-root
    pub fn sendInput(self: *Runtime) void {
        _ = self;
    }
};
