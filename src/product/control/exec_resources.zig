//! The only place an execution-table handle turns back into Control
//! (docs/product-architecture.md §1.1).
//!
//! The driver's execution table (task_driver.zig) holds Control only as an
//! opaque handle, so it cannot call `step`, `settle`, the driver, lifecycle
//! sync or a command: none of them is reachable from its types. What it
//! needs of Control is one function below, a one-line forwarder to the
//! Control function that does it. Guards: only this file reads the handle;
//! no forwarder reaches a reentry root (drive, lifecycle sync, a command
//! entry).

const control = @import("runtime.zig");
const Runtime = control.Runtime;
const Error = control.Error;
const TaskRunInput = control.TaskRunInput;
const task_driver = @import("task_driver.zig");
const product_task = @import("metawork_product_task");
const protocol = product_task.protocol;
const models_contract = @import("metawork_product_models_contract");
const agent = @import("metawork_agent_contract");

/// Control, as the execution table holds it: nothing to call on.
pub const Handle = struct { opaque_control: *anyopaque };

pub fn handle(self: *Runtime) Handle {
    return .{ .opaque_control = self };
}

fn controlOf(h: Handle) *Runtime {
    return @ptrCast(@alignCast(h.opaque_control));
}

// guard: exec-table
pub fn prepareTurnStart(h: Handle, task_id: u64, request: protocol.TurnStartRequest) protocol.TurnStartResult {
    const self = controlOf(h);
    return self.prepareTurnStart(task_id, request);
}

// guard: exec-table
pub fn prepareTurnSkillStart(h: Handle, task_id: u64, scope: protocol.CatalogScope, restart: bool) protocol.SkillStepResult {
    const self = controlOf(h);
    return self.prepareTurnSkillStart(task_id, scope, restart);
}

// guard: exec-table
pub fn pollTurnSkill(h: Handle, task_id: u64, scope: protocol.CatalogScope, generation: u64) protocol.SkillStepResult {
    const self = controlOf(h);
    return self.pollTurnSkill(task_id, scope, generation);
}

// guard: exec-table
pub fn bindSkillWorkspace(h: Handle, workspace_id: u64) Error!void {
    const self = controlOf(h);
    return self.bindSkillWorkspace(workspace_id);
}

// guard: exec-table
pub fn beginAutomaticCatalog(h: Handle, scope: product_task.protocol.CatalogScope) Error!void {
    const self = controlOf(h);
    return self.beginAutomaticCatalog(scope);
}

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

// guard: exec-table
pub fn recheckRestore(h: Handle, task_id: u64, scope: Runtime.RecheckScope, captured_skill: ?*agent.SkillRestoreInputs) protocol.RestoreAuthority {
    const self = controlOf(h);
    return self.recheckTaskRestore(task_id, scope, captured_skill);
}

// guard: exec-table
pub fn captureRecoveryBinding(h: Handle) protocol.PersistResult {
    const self = controlOf(h);
    return self.history_writer.captureRecoveryBinding();
}

// guard: exec-table
pub fn captureApprovalConfirmation(h: Handle) protocol.PersistResult {
    const self = controlOf(h);
    return self.history_writer.captureApproval();
}

// guard: exec-table
pub fn gatherRestoreInputs(h: Handle, task_id: u64, candidate: models_contract.OwnedSourceCandidate, captured: ?agent.SessionRestoreInputs, scope: Runtime.RestoreScope, slot: *task_driver.RunSlot) Error!protocol.RestoreInputs {
    const self = controlOf(h);
    return self.gatherTaskRestoreInputs(task_id, candidate, captured, scope, slot);
}

// guard: exec-table
pub fn commitRemoval(h: Handle, workspace_id: u64) protocol.RemovalResult {
    const self = controlOf(h);
    return self.commitTaskRemoval(workspace_id);
}

// guard: exec-table
pub fn commitDeletionMark(h: Handle) protocol.RemovalResult {
    const self = controlOf(h);
    self.history_writer.commitIfConfigured(.required) catch |err| return switch (err) {
        error.TaskBusy => .writer_busy,
        error.TaskPersistenceOutcomeUnknown => .outcome_unknown,
        else => .failed,
    };
    return .committed;
}

// guard: exec-table
pub fn retireCredentialOutside(h: Handle, credential: []const u8) protocol.RetirementResult {
    const self = controlOf(h);
    return self.retireTaskCredentialOutside(credential);
}
