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
