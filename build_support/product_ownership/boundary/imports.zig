//! G1 synthetic Control file: Control holds Task only through its facade. A
//! `G1 violation` comment marks a line scripts/product-ownership.test.mjs
//! expects the imports guard to report; no other line may be reported.

const product_task = @import("metawork_product_task"); // allowed: the facade
const store = @import("product_task_persistence"); // allowed: the history store port
const task_state = @import("product_task_state"); // G1 violation: a Task-internal module
const policy = @import("../../../src/product/task/policy.zig"); // G1 violation: a Task file by its path
const forwarders = @import("handle.zig"); // allowed: Control's own file

pub fn facts() void {
    const runtime = @import("product_task_runtime"); // G1 violation: also inside a function
    _ = runtime;
    _ = .{ product_task, store, task_state, policy, forwarders };
}

test "a test reaches Task's internals only through the facade's testing namespace" {
    _ = @import("product_task_policy"); // allowed: test code is not Control's
}
