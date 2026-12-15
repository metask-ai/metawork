//! G4 synthetic Control: the execution table changes Task's state only
//! through its outcome, never by calling a Task method that changes it. A
//! `G4 violation` comment marks a line scripts/product-ownership.test.mjs
//! expects the guard to report; no other line may be reported.

const product_task = @import("metawork_product_task");
const task_facade = product_task;

/// What another owner is lent to call back with.
const Scrub = struct { context: ?*anyopaque, apply_fn: *const fn (?*anyopaque, u64) bool };

pub const Runtime = struct {
    task_runtime: product_task.Runtime,
    revision: u64 = 0,

    // guard: exec-table
    fn execute(self: *Runtime, id: u64) u64 {
        // allowed: a query answers through a const receiver
        return self.task_runtime.facts(id);
    }

    // guard: exec-table
    fn executeMutation(self: *Runtime, id: u64) void { // G4 violation: a Task method that changes Task
        self.task_runtime.scrub(id);
    }

    // guard: exec-table
    fn executeThroughAlias(self: *Runtime, id: u64) void { // G4 violation: the Task field through an alias
        const task = &self.task_runtime;
        task.scrub(id);
    }

    // guard: exec-table
    fn executeThroughHelper(self: *Runtime, id: u64) void { // G4 violation: two calls away
        self.prepare(id);
    }

    fn prepare(self: *Runtime, id: u64) void {
        self.registerCredential(id);
    }

    fn registerCredential(self: *Runtime, id: u64) void {
        self.revision += 1;
        self.task_runtime.scrub(id);
    }

    // guard: owner-callback
    fn scheduleObservation(context: *anyopaque, id: u64) void { // G4 violation: an owner callback changes Task
        const self: *Runtime = @ptrCast(@alignCast(context));
        self.task_runtime.renew(id);
    }

    fn syncStore(self: *Runtime) Scrub {
        return .{ .context = &self.task_runtime, .apply_fn = task_facade.scrubRetained }; // G4 violation: Task's own write function lent through the facade
    }

    /// Another owner's walk hands its callback the context it was given.
    const Batch = struct {
        control: *Runtime,

        // guard: owner-callback
        fn retire(context: *anyopaque, id: u64) void { // G4 violation: Control reached through a cast of the context
            const control = @as(*@This(), @ptrCast(@alignCast(context))).control;
            control.task_runtime.renew(id);
        }
    };

    // guard: exec-table
    fn executePrivate(self: *Runtime, id: u64) u64 {
        // allowed: a query and Control's own field
        return self.task_runtime.facts(id) + self.revision;
    }
};
