//! The only place an execution-table handle turns back into Control
//! (docs/plans/product-owner-architecture.md §1.2, G4).
//!
//! The driver's execution table (task_driver.zig) holds Control only as an
//! opaque handle, so it cannot call `step`, `settle`, the driver, lifecycle
//! sync or a command: none of them is reachable from its types. What it
//! needs of Control is one function below, a one-line forwarder to the
//! Control function that does it. Guards: only this file reads the handle;
//! no forwarder reaches a reentry root (drive, lifecycle sync, a command
//! entry) except the restore entries, registered as the transitional
//! `restore_legacy` exception that PR 2b removes.

const control = @import("runtime.zig");
const Runtime = control.Runtime;
const Error = control.Error;
const TaskRunInput = control.TaskRunInput;
const task_driver = @import("task_driver.zig");
const product_task = @import("metawork_product_task");
const protocol = product_task.protocol;
const models_contract = @import("metawork_product_models_contract");

/// Control, as the execution table holds it: nothing to call on.
pub const Handle = struct { opaque_control: *anyopaque };

pub fn handle(self: *Runtime) Handle {
    return .{ .opaque_control = self };
}

fn controlOf(h: Handle) *Runtime {
    return @ptrCast(@alignCast(h.opaque_control));
}

// guard: exec-table
pub fn bindSkillWorkspace(h: Handle, workspace_id: u64) Error!void {
    const self = controlOf(h);
    return self.bindSkillWorkspace(workspace_id);
}

// guard: exec-table
pub fn prepareCatalogInstall(h: Handle, task_id: u64, binding_epoch: u64) Error!Runtime.TaskCatalogOffer {
    const self = controlOf(h);
    return self.prepareTaskCatalogInstall(task_id, binding_epoch);
}

// guard: exec-table
pub fn prepareMcpReference(h: Handle, task_id: u64, held_digest: ?[32]u8) Error!Runtime.McpPreparation {
    const self = controlOf(h);
    return self.prepareTaskMcpReference(task_id, held_digest);
}

// guard: exec-table
pub fn resolveCandidate(h: Handle, task_id: u64) Error!models_contract.OwnedSourceCandidate {
    const self = controlOf(h);
    return self.resolveTaskCandidate(task_id);
}

// guard: exec-table
pub fn gatherRunResources(h: Handle, task_id: u64, request: protocol.RunResourceRequest, command_input: ?*const TaskRunInput, slot: *task_driver.RunSlot) Error!protocol.RunResources {
    const self = controlOf(h);
    return self.gatherTaskRunResources(task_id, request, command_input, slot);
}

// guard: exec-table
pub fn commitBeforeSubmit(h: Handle) Error!void {
    const self = controlOf(h);
    return self.history_writer.commitBestEffort();
}

/// Whether MCP applying its configuration holds a restore back now: what
/// today's restore entries would report as `RecoveryUnavailable` for a
/// queued message.
// guard: exec-table
pub fn mcpHoldsRestores(h: Handle) bool {
    const self = controlOf(h);
    return self.mcpHoldsRestores();
}

/// Transitional (`restore_legacy`, PR 2b removes it): today's restore entry
/// for a queued message, unchanged.
// guard: exec-table
pub fn restoreForQueuedInput(h: Handle, task_id: u64, binding_epoch: u64) Error!u64 {
    const self = controlOf(h);
    return self.admitUserTaskConversationRestore(task_id, binding_epoch);
}

/// Transitional (`restore_legacy`, PR 2b removes it): today's rebind entry
/// for a message's or a continuation's Run, unchanged.
// guard: exec-table
pub fn rebindForInput(h: Handle, task_id: u64, binding_epoch: u64, candidate: *const models_contract.OwnedSourceCandidate, continuation_source_id: ?u64) Error!u64 {
    const self = controlOf(h);
    return self.beginTaskModelRebind(task_id, binding_epoch, candidate, continuation_source_id, null);
}
