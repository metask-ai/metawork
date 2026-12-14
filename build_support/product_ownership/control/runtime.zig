//! G5 and G8 synthetic Control. A `G5 violation` or `G8 violation` comment
//! marks a line scripts/product-ownership.test.mjs expects that guard to
//! report; no other line may be reported.

const mcp_runtime = @import("mcp.zig");
const product_task = @import("metawork_product_task");
const task_runtime = product_task;

pub const Runtime = struct {
    mcp: ?mcp_runtime.Runtime,
    task_runtime: task_runtime.Runtime,
    shutting_down: bool = false,
    revision: u64 = 0,
    component: @import("writer.zig").Component = .{},

    pub fn aliasedFacade(self: *Runtime) bool {
        const m = &self.mcp;
        return m.*.?.inner.state.management != null; // G5 violation: facade field through an alias
    }

    pub fn capturedFacade(self: *Runtime) void {
        if (self.mcp) |*facade| {
            if (facade.pending) |_| {} // G5 violation: facade field through a capture
            facade.apply(); // allowed: an answer, not a field
        }
    }

    fn ownerOf(context: *anyopaque) *Runtime {
        return @ptrCast(@alignCast(context));
    }

    pub fn throughHelper(context: *anyopaque) u64 {
        const owner = ownerOf(context);
        return owner.task_runtime.next_task_id; // G5 violation: Task's own field
    }

    pub fn renamedRecord(self: *Runtime, id: u64, x: u8) bool {
        const facts = self.task_runtime.modelFacts(id) orelse return false;
        const b = facts.installed.?;
        if (b.protocol != x) return false; // G5 violation: a record nested in a Task query
        return facts.intent != null; // allowed: one level, what the query answers
    }

    // CR:8853 at 9ec33f29, as written there.
    pub fn installedModelAvailable(self: *Runtime, facts: task_runtime.Runtime.ModelFacts) bool {
        _ = self;
        const installed = facts.installed orelse return false;
        const target = installed.target orelse return false; // G5 violation: same record, read for its target
        return target.protocol == installed.protocol; // G5 violation: the comparison itself
    }

    // guard: command
    pub fn thinCommand(self: *Runtime, id: u64, expected_revision: u64) !void {
        if (self.shutting_down) return error.ShuttingDown;
        if (expected_revision != self.revision) return error.StaleRevision;
        self.task_runtime.sendInput(id);
        self.revision += 1;
    }

    /// A doc comment above the marker hides nothing.
    // guard: command
    pub fn fatCommand(self: *Runtime, id: u64) void { // G8 violation: two Task calls
        if (self.mcp) |*facade| if (facade.applying()) return; // G8 violation: decides on an aggregate fact
        switch (id) { // G8 violation: a switch
            0 => {},
            else => self.task_runtime.sendInput(id),
        }
        self.task_runtime.setApprovalMode(id);
    }
};

test "test code may read anything" {
    var control: Runtime = undefined;
    _ = control.task_runtime.next_task_id;
}
