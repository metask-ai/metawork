//! A second file of the synthetic Control that names it through its module,
//! the way a component split out of Control does.

const control = @import("runtime.zig");
const Runtime = control.Runtime;

pub fn nextTask(self: *Runtime) u64 {
    return self.task_runtime.next_task_id; // G5 violation: Task's own field from a split-out file
}

pub fn modelFacts(self: *control.Runtime, id: u64) bool {
    return self.task_runtime.modelFacts(id) != null; // allowed: a Task query
}

/// A component of the synthetic Control that reaches its owner through a
/// method, the way the history writer does.
pub const Component = struct {
    pending: bool = false,

    fn owner(self: *Component) *control.Runtime {
        return @alignCast(@fieldParentPtr("component", self));
    }

    pub fn ownerTask(self: *Component) u64 {
        const c = self.owner();
        return c.task_runtime.next_task_id; // G5 violation: Task's own field through the component's owner
    }
};
