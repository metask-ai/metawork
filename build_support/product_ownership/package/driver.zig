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

    // guard: reentry-root
    pub fn stop(self: *Runtime) void {
        _ = self;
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

    // guard: exec-table
    fn executeThroughAlias(self: *Runtime) void { // G4 violation: an alias of the receiver
        const c = self;
        c.syncLifecycle();
    }

    // guard: exec-table
    fn executeThroughAnytype(self: *Runtime) void { // G4 violation: a helper that takes anytype
        helpers.relay(self);
    }

    // guard: exec-table
    fn executeThroughField(self: *Runtime) void { // G4 violation: @field of a name
        @field(Runtime, "drive")(self);
    }

    // guard: exec-table
    fn executeThroughValue(self: *Runtime) void { // G4 violation: the function taken as a value
        const run = Runtime.syncLifecycle;
        run(self);
    }

    // guard: exec-table
    fn executeThroughLocalType(self: *Runtime) void { // G4 violation: a function of a local container
        const Local = struct {
            fn run(r: *Runtime) void {
                r.sendInput();
            }
        };
        Local.run(self);
    }

    // guard: exec-table
    fn executeCandidate(self: *Runtime) void {
        // allowed: a local value's own method is not the Runtime's of that name
        _ = self;
        var candidate: helpers.Candidate = .{};
        candidate.stop();
    }
};
