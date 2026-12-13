//! G4 synthetic Control: the execution table's state never holds Control
//! itself, which the type checks cannot see behind an `*anyopaque`. A
//! `G4 violation` comment marks a line scripts/product-ownership.test.mjs
//! expects the handle guard to report; no other line may be reported.

const product_task = @import("metawork_product_task");

pub const RunSlot = struct { context: ?*anyopaque = null, revision: ?*u64 = null };
pub const ExecContext = struct { slot: *RunSlot, control: Handle = undefined };
const Handle = struct { opaque_control: *anyopaque };
fn handle(control: *Runtime) Handle {
    return .{ .opaque_control = control };
}

pub const Runtime = struct {
    task_runtime: product_task.Runtime,
    revision: u64 = 0,

    fn gather(self: *Runtime, slot: *RunSlot) void {
        slot.context = self; // G4 violation: Control behind an *anyopaque in the slot
        slot.revision = &self.revision; // allowed: one of Control's own fields, typed
    }

    fn throughAlias(self: *Runtime, context: *ExecContext) void {
        const c = self;
        context.slot.* = .{ .context = c }; // G4 violation: the same through an alias
    }

    fn withHandle(self: *Runtime, context: *ExecContext) void {
        // allowed: the handle is what is stored, made by its one constructor
        context.control = handle(self);
    }

    fn elsewhere(self: *Runtime) ?*anyopaque {
        const kept: ?*anyopaque = self; // allowed: not the execution table's state
        return kept;
    }
};
