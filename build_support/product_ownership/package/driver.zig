//! G4 synthetic package: the execution table and an owner callback must not
//! reach a reentry root through any chain of package calls.

const helpers = @import("helpers.zig");

/// A context that holds the Runtime under a field of its own.
const Context = struct { runtime: *Runtime, revision: u64 = 0 };

const Ports = struct {
    context: *anyopaque,
    lent_fn: *const fn (*anyopaque) void,
    entry_fn: *const fn (*anyopaque) void,
    admit_fn: *const fn (*anyopaque) void,
};

/// A callback whose context reaches the Runtime through a field.
const Batch = struct {
    runtime: *Runtime,

    fn admit(context: *anyopaque) void { // G4 violation: through @This() and a local taken from its field
        const batch: *@This() = @ptrCast(@alignCast(context));
        const runtime = batch.runtime;
        runtime.syncLifecycle();
    }
};

// guard: exec-table
fn executeThroughContext(context: *Context) void { // G4 violation: a call through a context's field
    context.runtime.drive();
}

// guard: exec-table
fn executeContextField(context: *Context) void {
    // allowed: a field that holds no function's owner
    context.revision += 1;
}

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
    fn executeThroughValue(self: *Runtime) void {
        const run = Runtime.syncLifecycle; // G4 violation: a reentry root lent as a value
        run(self);
    }

    /// Lent to another owner without a marker: a root all the same.
    fn lentUnmarked(context: *anyopaque) void { // G4 violation: whoever holds it runs a command entry
        const self: *Runtime = @ptrCast(@alignCast(context));
        self.sendInput();
    }

    /// A top-level entry the Application calls from its main loop.
    // guard: entry-port
    fn mainLoopEntry(context: *anyopaque) void {
        // allowed: an entry may sync
        const self: *Runtime = @ptrCast(@alignCast(context));
        self.syncLifecycle();
    }

    pub fn ports(self: *Runtime) Ports {
        return .{ .context = self, .lent_fn = lentUnmarked, .entry_fn = mainLoopEntry, .admit_fn = Batch.admit };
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
