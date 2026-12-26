//! The Task driver and its execution table
//! (docs/product-architecture.md §1.1).
//!
//! `drive` is the only caller of Task's `step` and `settle`. Before each
//! step it computes the Task's facts by value; for a need it runs the
//! execution table, which holds Control only as an opaque handle and does
//! only work that does not change Task's state; it hands the facts back
//! with `settle` and then executes the leaf effects Task returns.
//!
//! An admission begins and ends inside one Task's pass: what Control lends
//! a Run (the Workspace order, a borrowed attachment batch, image, video,
//! delivery and instruction preparations) lives in that pass's `RunSlot`
//! until Task commits or releases it.

const std = @import("std");
const product_log = @import("metawork_log_contract");
const control = @import("runtime.zig");
const Runtime = control.Runtime;
const Error = control.Error;
const TaskRunInput = control.TaskRunInput;
const exec_resources = @import("exec_resources.zig");
const history_writer = @import("history_writer.zig");
const product_task = @import("metawork_product_task");
const protocol = product_task.protocol;
const product_workspace = @import("metawork_product_workspace");
const product_attachment = @import("metawork_product_attachment");
const skill_runtime = @import("metawork_product_skill").runtime;
const product_instructions = @import("metawork_product_instructions").source;

/// The driver's own state, a Control component.
pub const Driver = struct {
    /// A tripwire, not the mechanism: Schedule effects and Application's
    /// ports reach Control through function pointers no guard can follow.
    driving: bool = false,
    /// A credential registered for a need changed Schedule's projections;
    /// they publish once the pass ends, outside the execution table.
    schedule_changed: bool = false,
    /// Schedule changed inside another owner's transition and was published
    /// there; Task's plan dues are refreshed once a pass ends.
    plan_dues_stale: bool = false,
};

/// What Control lends one Task's admission for the pass, until Task commits
/// or releases it. Lives on the pass's stack; nothing points into it after.
pub const RunSlot = struct {
    lent: bool = false,
    order: product_workspace.OrderPreparation = .inactive(),
    order_context: control.TaskWorkspaceOrderContext = undefined,
    workspace_order: ?product_task.WorkspaceOrderEffect = null,
    image: ?product_task.OwnedImageExecution = null,
    video: ?product_task.OwnedMediaJobExecution = null,
    audio: ?product_task.OwnedMediaJobExecution = null,
    delivery: ?product_task.OwnedFileDelivery = null,
    instructions: ?product_instructions.Preparation = null,
    /// The memory the Run is to carry, owned until the Run is prepared.
    memory: ?control.memory_requests.OwnedPreparation = null,
    /// The Workspace root a Run's file readers read under. The driver
    /// attaches Control's reader to it when it lends Task its leaves: the
    /// table's state holds no Control.
    file_readers_root: ?[]const u8 = null,
    staged: Runtime.StagedTaskInput = .{},
    acceptance: control.AttachmentRunAcceptanceContext = undefined,
    run_acceptance: product_task.RunAcceptanceEffect = .{},
    /// Credentials registered for this need, for Task's own scrub: at most the
    /// model's and one for each kind of media.
    learned: [4][]const u8 = undefined,
    learned_count: usize = 0,
    mcp_prepared: ?Runtime.McpTaskReference = null,
    catalog: ?Runtime.TaskCatalogOffer = null,

    pub fn learn(self: *RunSlot, credential: []const u8) void {
        self.learned[self.learned_count] = credential;
        self.learned_count += 1;
    }

    fn learnedSlice(self: *const RunSlot) []const []const u8 {
        return self.learned[0..self.learned_count];
    }
};

/// What the execution table may touch: other owners, the slot and Control
/// as an opaque handle. Holding neither Control's Runtime nor a mutable
/// Task Runtime, it cannot reach `step`, `settle`, the driver or a command
/// (G4, checked by type in ownership.zig).
pub const ExecContext = struct {
    control: exec_resources.Handle,
    skill: *skill_runtime.Runtime,
    command_input: ?*const TaskRunInput,
    slot: *RunSlot,
};

// guard: reentry-root
pub fn drive(self: *Runtime) void {
    if (self.task_driver.driving) @panic("Task driver reentered");
    self.task_driver.driving = true;
    defer self.task_driver.driving = false;
    // No need is asynchronous yet: a persist before submit commits on this
    // thread. The writer's completions come back here first once one is.
    var units = self.task_runtime.unitsWithWork();
    while (units.next()) |task_id| {
        // A Task the budget stopped has more to do: the next wake goes on.
        if (driveTask(self, task_id, self.limits.max_task_steps_per_pass, null))
            _ = self.change_notifier.notify();
    }
    publishScheduleChanges(self);
}

/// An explicit command's Run: Task admits it in this one pass, and the
/// command reports what came of it.
// guard: reentry-root
pub fn driveCommand(self: *Runtime, task_id: u64, expected_binding_epoch: u64, input: *const TaskRunInput) Error!product_task.CommandResult {
    if (self.task_driver.driving) @panic("Task driver reentered");
    self.task_driver.driving = true;
    defer self.task_driver.driving = false;
    defer publishScheduleChanges(self);
    self.task_runtime.requestCommand(task_id, expected_binding_epoch, .{ .run = input.skillReference() });
    _ = driveTask(self, task_id, 1, input);
    return self.task_runtime.takeCommandResult().?;
}

/// A restore a command asks for: the user's, or a compaction's rebind. Task
/// admits it in this one pass, and the command reports how it ended.
// guard: reentry-root
pub fn driveRestore(self: *Runtime, task_id: u64, expected_binding_epoch: u64, origin: product_task.RestoreOrigin) product_task.CommandResult {
    if (self.task_driver.driving) @panic("Task driver reentered");
    self.task_driver.driving = true;
    defer self.task_driver.driving = false;
    defer publishScheduleChanges(self);
    self.task_runtime.requestCommand(task_id, expected_binding_epoch, .{ .restore = origin });
    return admitRestore(self, task_id);
}

/// Steps the restore a command asked for to its end.
fn admitRestore(self: *Runtime, task_id: u64) product_task.CommandResult {
    var slot: RunSlot = .{};
    defer releaseLeftovers(self, task_id, &slot);
    while (true) {
        if (self.task_runtime.takeCommandResult()) |result| return result;
        const facts = taskFacts(self, task_id);
        switch (self.task_runtime.step(task_id, &facts, taskLeaves(self, &slot))) {
            .idle => {},
            .progressed => |progress| {
                if (progress.changes.durable) self.history_writer.noteDurableChange();
                self.bumpRevision();
            },
            .need => |need| {
                var context: ExecContext = .{
                    .control = exec_resources.handle(self),
                    .skill = &self.skill,
                    .command_input = null,
                    .slot = &slot,
                };
                slot.learned_count = 0;
                const outcome = execute(&context, need);
                finishExecution(self, &slot, outcome);
                const settled = self.task_runtime.settle(need.ticket, outcome, taskLeaves(self, &slot));
                releaseCatalogOffer(self, &slot);
                applySettled(self, task_id, settled, &slot);
            },
        }
    }
}

/// Control's approval pass (docs/product-architecture.md §1.1): reaps the approval lane, hands the history writer what is its own,
/// then steps each Task's approval change until it waits, ends or has taken
/// its steps for this pass. A detached Task's change admits its restore in
/// the same pass, through the restore's one admission. True when something
/// a person sees changed.
// guard: reentry-root
pub fn driveApproval(self: *Runtime) bool {
    if (self.task_driver.driving) @panic("Task driver reentered");
    self.task_driver.driving = true;
    defer self.task_driver.driving = false;
    // A credential a change's restore learned changed Schedule: published
    // before the lifecycle pass goes on, as every driver entry does.
    defer publishScheduleChanges(self);
    var changed = false;
    const report = self.task_runtime.reapApprovalJobs(.{
        .lane = approvalLane(self),
        .store = self.checkpoint_store,
        .shutting_down = self.shutting_down,
    });
    for (report.items()) |event| switch (event) {
        .writer => |completion| self.history_writer.finishProjection(completion),
        .health => |learned| self.history_writer.noteLaneHealth(learned.health, learned.origin),
        .published => self.bumpRevision(),
        .model_intent => |done| {
            self.history_writer.finishModelIntentReadback(done.commit, done.failure_origin);
            if (done.installed) |installed| self.rememberInstalledModelIntent(installed);
        },
    };
    changed = report.changed;
    self.history_writer.noteAdoptionReadback();
    if (self.shutting_down) self.history_writer.takeShutdownWitness();
    var units = self.task_runtime.unitsWithWork().approving();
    while (units.next()) |task_id| changed = approveTask(self, task_id) or changed;
    if (changed) self.bumpRevision();
    return changed;
}

/// One Task's approval change, to the point where it waits again.
fn approveTask(self: *Runtime, task_id: u64) bool {
    var slot: RunSlot = .{};
    defer releaseLeftovers(self, task_id, &slot);
    var changed = false;
    while (true) {
        const facts = taskFacts(self, task_id);
        switch (self.task_runtime.step(task_id, &facts, approvalLeaves(self, &slot))) {
            .idle => return changed,
            .progressed => |progress| {
                changed = true;
                if (progress.changes.durable) self.history_writer.noteDurableChange();
                if (progress.pass_done) return changed;
            },
            .need => |need| {
                var context: ExecContext = .{
                    .control = exec_resources.handle(self),
                    .skill = &self.skill,
                    .command_input = null,
                    .slot = &slot,
                };
                slot.learned_count = 0;
                const outcome = execute(&context, need);
                finishExecution(self, &slot, outcome);
                const settled = self.task_runtime.settle(need.ticket, outcome, approvalLeaves(self, &slot));
                releaseCatalogOffer(self, &slot);
                if (applyApprovalSettled(self, settled, &changed)) return changed;
            },
        }
    }
}

/// What settling an approval change's need, or its restore's, reports. True
/// when this Task's pass is done.
fn applyApprovalSettled(self: *Runtime, settled: protocol.Settled, changed: *bool) bool {
    for (settled.effects) |effect| switch (effect) {
        .recover_expired_mcp_catalog => self.recoverExpiredMcpCatalogNoFail(),
        else => unreachable,
    };
    if (settled.changes.durable) self.history_writer.noteDurableChange();
    changed.* = changed.* or settled.published;
    return settled.pass_done;
}

/// The approval lane: the approval executor, its notifier and the history
/// store a confirmed write goes to.
fn approvalLane(self: *Runtime) @typeInfo(@FieldType(product_task.Leaves, "approval_lane")).optional.child {
    return .{
        .approval_executor = self.approvalExecutor(),
        .approval_notifier = self.approvalNotifier(),
        .persistence = self.task_persistence,
    };
}

/// The leaves of the approval pass: a step's, and the approval lane.
fn approvalLeaves(self: *Runtime, slot: *RunSlot) product_task.Leaves {
    var leaves = taskLeaves(self, slot);
    leaves.approval_lane = approvalLane(self);
    return leaves;
}

/// What a lifecycle pass's settling of restore attempts changed.
pub const RecoveryPass = struct {
    changed: bool = false,
    durable_changed: bool = false,
    mcp_refresh_needed: bool = false,

    pub fn include(self: *RecoveryPass, next: RecoveryPass) void {
        self.changed = self.changed or next.changed;
        self.durable_changed = self.durable_changed or next.durable_changed;
        self.mcp_refresh_needed = self.mcp_refresh_needed or next.mcp_refresh_needed;
    }
};

/// Control's lifecycle pass settles the restore attempts whose jobs
/// finished: a recovery job's completion comes back to Task through
/// lifecycle coordination (§1.2), and only here is Task lent what settling
/// one takes. Twice over the Tasks: a confirmed result holds the shared
/// history writer until its Task adopts or rejects it, so a Task earlier in
/// the collection that found the writer busy asks again in the same wake.
// guard: reentry-root
pub fn driveRecovery(self: *Runtime) RecoveryPass {
    if (self.task_driver.driving) @panic("Task driver reentered");
    self.task_driver.driving = true;
    defer self.task_driver.driving = false;
    var pass: RecoveryPass = .{};
    for (0..2) |_| {
        var units = self.task_runtime.unitsWithWork().restoring();
        while (units.next()) |task_id| settleRestore(self, task_id, &pass);
    }
    return pass;
}

/// One Task's restore attempt, to the point where it waits again.
fn settleRestore(self: *Runtime, task_id: u64, pass: *RecoveryPass) void {
    var slot: RunSlot = .{};
    defer releaseLeftovers(self, task_id, &slot);
    while (true) {
        const facts = taskFacts(self, task_id);
        switch (self.task_runtime.step(task_id, &facts, recoveryLeaves(self, &slot))) {
            .idle => return,
            .progressed => |progress| {
                pass.changed = true;
                if (progress.changes.durable) pass.durable_changed = true;
                if (progress.pass_done) return;
            },
            .need => |need| {
                var context: ExecContext = .{
                    .control = exec_resources.handle(self),
                    .skill = &self.skill,
                    .command_input = null,
                    .slot = &slot,
                };
                slot.learned_count = 0;
                const outcome = execute(&context, need);
                finishExecution(self, &slot, outcome);
                const settled = self.task_runtime.settle(need.ticket, outcome, recoveryLeaves(self, &slot));
                if (applyRecoverySettled(pass, settled)) return;
            },
        }
    }
}

/// What settling a restore attempt reports goes into the lifecycle pass's
/// own report. True when this Task's pass is done.
fn applyRecoverySettled(pass: *RecoveryPass, settled: protocol.Settled) bool {
    for (settled.effects) |effect| switch (effect) {
        // The lifecycle pass asks MCP to refresh once it ends.
        .recover_expired_mcp_catalog => pass.mcp_refresh_needed = true,
        else => unreachable,
    };
    pass.changed = pass.changed or settled.published;
    if (settled.changes.durable) pass.durable_changed = true;
    return settled.pass_done;
}

/// The leaves of the lifecycle pass: what settling a restore attempt takes.
fn recoveryLeaves(self: *Runtime, slot: *RunSlot) product_task.Leaves {
    var leaves = taskLeaves(self, slot);
    leaves.settle_restores = .{
        .approval_executor = self.approvalExecutor(),
        .approval_notifier = self.approvalNotifier(),
        .persistence = self.task_persistence,
    };
    return leaves;
}

/// What a deletion pass did, for the command or lifecycle pass that ran it.
pub const DeletionPass = struct {
    changed: bool = false,
    failed: ?protocol.RemovalFailure = null,

    fn include(self: *DeletionPass, report: protocol.RemovalReport) void {
        self.changed = self.changed or report.changed;
        if (report.failed) |failure| self.failed = failure;
    }
};

/// Control's deletion pass (S8): each deleting Task takes one step of its
/// deletion. Releasing the Session is Task's own; the history write without
/// the record is `commit_removal`, and what the record owned goes as leaf
/// effects once it committed.
// guard: reentry-root
pub fn driveDeletions(self: *Runtime) DeletionPass {
    if (self.task_driver.driving) @panic("Task driver reentered");
    self.task_driver.driving = true;
    defer self.task_driver.driving = false;
    defer publishScheduleChanges(self);
    var pass: DeletionPass = .{};
    var units = self.task_runtime.unitsWithWork().deleting();
    while (units.next()) |task_id| stepDeletion(self, task_id, &pass);
    return pass;
}

fn stepDeletion(self: *Runtime, task_id: u64, pass: *DeletionPass) void {
    var slot: RunSlot = .{};
    defer releaseLeftovers(self, task_id, &slot);
    const facts = taskFacts(self, task_id);
    switch (self.task_runtime.step(task_id, &facts, deletionLeaves(self, &slot))) {
        .idle => {},
        .progressed => |progress| includeRemoval(self, pass, progress.removal),
        .need => |need| {
            var context: ExecContext = .{
                .control = exec_resources.handle(self),
                .skill = &self.skill,
                .command_input = null,
                .slot = &slot,
            };
            slot.learned_count = 0;
            const outcome = execute(&context, need);
            finishExecution(self, &slot, outcome);
            const settled = self.task_runtime.settle(need.ticket, outcome, deletionLeaves(self, &slot));
            for (settled.effects) |effect| switch (effect) {
                .task_removed => |removed| self.releaseRemovedTask(task_id, removed),
                .delete_task_storage => self.deleteRemovedTaskStorage(task_id),
                else => unreachable,
            };
            includeRemoval(self, pass, settled.removal);
        },
    }
}

/// A deletion that failed is recorded once where the pass learns it,
/// whoever asked: the person's command or a later lifecycle pass. The
/// pass then keeps only the last failure for the command to answer with.
fn includeRemoval(self: *Runtime, pass: *DeletionPass, report: protocol.RemovalReport) void {
    if (report.failed) |failure| if (self.log_sink) |sink| sink.record(.@"error", .@"task.delete_failed", .{
        .task_id = failure.task_id,
        .stage = if (failure.write == null) DeletionStage.detach else .write,
        .write = failure.write,
        .@"error" = failure.err,
        .origin = if (failure.err) |err| (if (err == error.OutOfMemory) product_log.Origin.internal else .unknown) else product_log.Origin.unknown,
    });
    pass.include(report);
}

const DeletionStage = enum { detach, write };

/// Control's initial-catalog pass (S12): each Automatic Task's first Skill
/// catalog moves on with what the Workspace and Skill say now. Task decides
/// whether to begin, wait, install or give up; Control does Skill's work.
/// Runs where the lifecycle pass and a new Automatic Task ask for it.
/// True when any Task's first catalog moved on.
// guard: reentry-root
pub fn driveInitialCatalogs(self: *Runtime) bool {
    if (self.shutting_down) return false;
    if (self.task_driver.driving) @panic("Task driver reentered");
    self.task_driver.driving = true;
    defer self.task_driver.driving = false;
    var changed = false;
    for (0..self.workspace.slotCount()) |index| {
        const workspace = self.workspace.factsAt(index) orelse continue;
        if (workspace.kind != .automatic or workspace.automatic_task_id == 0) continue;
        const task_id = workspace.automatic_task_id;
        const projection = self.task_runtime.catalogProjection(task_id) orelse continue;
        if (!self.task_runtime.initialCatalogNeeded(task_id) and projection.availability != .loading) continue;
        changed = stepInitialCatalog(self, task_id, workspace) or changed;
    }
    return changed;
}

fn stepInitialCatalog(self: *Runtime, task_id: u64, workspace: product_workspace.Facts) bool {
    var changed = false;
    // Begin, then install what Skill already has: at most both in a pass.
    for (0..3) |_| {
        var slot: RunSlot = .{};
        defer releaseLeftovers(self, task_id, &slot);
        var facts = taskFacts(self, task_id);
        facts.initial_catalog = initialCatalogFacts(self, workspace);
        switch (self.task_runtime.step(task_id, &facts, initialCatalogLeaves(self, &slot))) {
            .idle => return changed,
            .progressed => changed = true,
            .need => |need| {
                var context: ExecContext = .{
                    .control = exec_resources.handle(self),
                    .skill = &self.skill,
                    .command_input = null,
                    .slot = &slot,
                };
                slot.learned_count = 0;
                const outcome = execute(&context, need);
                finishExecution(self, &slot, outcome);
                const settled = self.task_runtime.settle(need.ticket, outcome, initialCatalogLeaves(self, &slot));
                for (settled.effects) |effect| switch (effect) {
                    .catalog_installed => |installed| {
                        self.projection_bytes -= installed.released_bytes;
                        self.projection_bytes += installed.charged_bytes;
                        self.bumpRevision();
                    },
                    else => unreachable,
                };
                changed = true;
            },
        }
    }
    return changed;
}

/// What the Workspace and Skill say of an Automatic Task's first catalog.
fn initialCatalogFacts(self: *Runtime, workspace: product_workspace.Facts) protocol.InitialCatalogFacts {
    const authority = self.skill.workspaceCatalogAuthority(workspace.id, workspace.epoch) catch null;
    return .{
        .scope = .{ .workspace_id = workspace.id, .workspace_epoch = workspace.epoch },
        .home = self.canonical_user_home != null,
        .workspace_available = workspace.authorization == .available,
        .catalog = if (authority) |value| switch (value) {
            .loading => .loading,
            .ready, .degraded => .ready,
            .uninitialized, .unavailable => .unavailable,
        } else .unavailable,
    };
}

fn initialCatalogLeaves(self: *Runtime, slot: *RunSlot) product_task.Leaves {
    var leaves = taskLeaves(self, slot);
    leaves.initial_catalogs = true;
    return leaves;
}

fn deletionLeaves(self: *Runtime, slot: *RunSlot) product_task.Leaves {
    var leaves = taskLeaves(self, slot);
    leaves.deletions = true;
    return leaves;
}

/// Control's retirement pass (S8): each Task lets go of the credentials it
/// retired once nothing can borrow them. Schedule prepares and Control
/// scrubs outside Task (`retire_credential`); Task scrubs itself and
/// releases; the history store learns the set without it after.
// guard: reentry-root
pub fn driveRetirements(self: *Runtime) void {
    if (self.task_driver.driving) @panic("Task driver reentered");
    self.task_driver.driving = true;
    defer self.task_driver.driving = false;
    defer publishScheduleChanges(self);
    var units = self.task_runtime.unitsWithWork().retiring();
    while (units.next()) |task_id| retireTaskCredentials(self, task_id);
}

fn retireTaskCredentials(self: *Runtime, task_id: u64) void {
    var slot: RunSlot = .{};
    defer releaseLeftovers(self, task_id, &slot);
    var leaves = taskLeaves(self, &slot);
    leaves.retirements = true;
    while (true) {
        const facts = taskFacts(self, task_id);
        switch (self.task_runtime.step(task_id, &facts, leaves)) {
            .idle => return,
            .progressed => unreachable,
            .need => |need| {
                var context: ExecContext = .{
                    .control = exec_resources.handle(self),
                    .skill = &self.skill,
                    .command_input = null,
                    .slot = &slot,
                };
                slot.learned_count = 0;
                const outcome = execute(&context, need);
                finishExecution(self, &slot, outcome);
                const settled = self.task_runtime.settle(need.ticket, outcome, leaves);
                for (settled.effects) |effect| switch (effect) {
                    .credential_retired => |retired| self.finishCredentialRetirement(retired),
                    else => unreachable,
                };
                if (settled.pass_done) return;
            },
        }
    }
}

/// Test seam: the MCP step of a Run's admission, without the Run.
// guard: reentry-root
pub fn testMcpStep(self: *Runtime, task_id: u64, binding_epoch: u64) Error!void {
    if (self.task_driver.driving) @panic("Task driver reentered");
    self.task_driver.driving = true;
    defer self.task_driver.driving = false;
    self.task_runtime.requestMcpStep(task_id, binding_epoch);
    _ = driveTask(self, task_id, 1, null);
    return switch (self.task_runtime.takeCommandResult().?) {
        .failed => |err| @errorCast(err),
        .started, .published_then_failed => {},
    };
}

/// Test seam: one need through the execution table, outside a pass.
pub fn testExecute(self: *Runtime, need: protocol.Need) protocol.Outcome {
    var slot: RunSlot = .{};
    defer releaseLeftovers(self, need.ticket.task_id, &slot);
    var context: ExecContext = .{
        .control = exec_resources.handle(self),
        .skill = &self.skill,
        .command_input = null,
        .slot = &slot,
    };
    const outcome = execute(&context, need);
    finishExecution(self, &slot, outcome);
    return outcome;
}

/// Between `execute` and `settle`. A credential the execution table
/// registered for the need reaches every Task, which scrubs its projections
/// and preserved history of it, and the history store, before the outcome
/// is settled: so before the Run is prepared, and before anything of this
/// pass is published or captured for history. Run resources the table could
/// not hand over go back only after that, since they hold those
/// credentials' bytes.
fn finishExecution(self: *Runtime, slot: *RunSlot, outcome: protocol.Outcome) void {
    self.learnTaskCredentials(slot.learnedSlice());
    slot.learned_count = 0;
    switch (outcome) {
        .run_resources => |result| if (result == .refused and slot.lent) self.releaseRunSlot(slot, .rollback),
        else => {},
    }
}

fn publishScheduleChanges(self: *Runtime) void {
    if (self.task_driver.schedule_changed) {
        self.task_driver.schedule_changed = false;
        self.publishScheduleChangesNoFail();
    }
    if (self.task_driver.plan_dues_stale) {
        self.task_driver.plan_dues_stale = false;
        self.refreshTaskPlanDues();
    }
}

/// One Task's pass. True when its budget ran out with work left. An
/// admission under way is stepped to its end before another transition
/// counts against the budget.
fn driveTask(self: *Runtime, task_id: u64, budget_limit: usize, command_input: ?*const TaskRunInput) bool {
    var slot: RunSlot = .{};
    defer releaseLeftovers(self, task_id, &slot);
    var budget = budget_limit;
    while (true) {
        if (!self.task_runtime.admissionInFlight(task_id)) {
            if (budget == 0) return self.task_runtime.hasInputWork(task_id);
            budget -= 1;
        }
        const facts = taskFacts(self, task_id);
        switch (self.task_runtime.step(task_id, &facts, taskLeaves(self, &slot))) {
            .idle => return false,
            .progressed => |progress| {
                if (progress.changes.durable) self.history_writer.noteDurableChange();
                self.bumpRevision();
                if (progress.pass_done) return false;
            },
            .need => |need| {
                var context: ExecContext = .{
                    .control = exec_resources.handle(self),
                    .skill = &self.skill,
                    .command_input = command_input,
                    .slot = &slot,
                };
                slot.learned_count = 0;
                const outcome = execute(&context, need);
                finishExecution(self, &slot, outcome);
                const settled = self.task_runtime.settle(need.ticket, outcome, taskLeaves(self, &slot));
                // A catalog offer is lent for `settle` only: Task keeps its
                // own copy. The next Skill need of the pass makes a new one.
                releaseCatalogOffer(self, &slot);
                applySettled(self, task_id, settled, &slot);
                if (settled.pass_done) return false;
            },
        }
    }
}

/// What Control observes for one Task, by value, before each step.
pub fn taskFacts(self: *Runtime, task_id: u64) protocol.TaskFacts {
    const query = self.task_runtime.authorityQuery(task_id) orelse return .{
        .shutting_down = self.shutting_down,
        .authority = .{
            .shutting_down = self.shutting_down,
            .task_persistence_ready = false,
            .checkpoint_store_ready = false,
            .execution_admission = .unavailable,
            .workspace_identity_exact = false,
            .automatic_owner_exact = false,
            .restore_capacity = .{ .admission = .unavailable },
            .authority_stable = false,
            .model_selection_availability = .task_unavailable,
        },
        .binding = null,
        .workspace = .{ .refused = error.UnknownTask },
        .history_blocked = self.history_writer.blocked(),
        .mcp_applying = self.mcpApplying(),
        .checkpoint_detach_open = self.history_writer.gate(.checkpoint_detach) == .open,
        .workspace_catalog = .{ .refused = error.UnknownTask },
    };
    return .{
        .shutting_down = self.shutting_down,
        .authority = self.observeTaskRecoveryAuthority(query),
        .binding = self.taskBindingFacts(task_id, self.metaskUse()),
        .workspace = if (self.workspace.taskRunAuthority(query.workspace_id, query.workspace_epoch)) |_|
            .available
        else |err|
            .{ .refused = err },
        .history_blocked = self.history_writer.blocked(),
        .mcp_applying = self.mcpApplying(),
        .checkpoint_detach_open = self.history_writer.gate(.checkpoint_detach) == .open,
        .workspace_catalog = if (self.workspaceCatalog(query.workspace_id)) |catalog|
            .{ .projection = catalog }
        else |err|
            .{ .refused = err },
        .removal = .{
            .quiescent = self.taskRemovalQuiescent(task_id, query.workspace_id),
            .checkpoint_store_available = self.checkpoint_store_health.load(.acquire) != .unavailable,
        },
        .auxiliary_call_pending = self.taskAuxiliaryCallPending(task_id),
    };
}

/// The leaf capabilities a step or a settle is lent.
fn taskLeaves(self: *Runtime, slot: *RunSlot) product_task.Leaves {
    var operation = self.taskRuntimeOperationEffects();
    if (slot.file_readers_root) |root| operation.file_readers = self.taskFileReaders(root);
    operation.run_acceptance = slot.run_acceptance;
    return .{
        .operation = operation,
        .redaction = self.taskRedactionEffects(),
        .workspace_order = slot.workspace_order orelse self.ignoredWorkspaceOrder(),
        .recovery = .{ .agent_runtime = self.agent_runtime.*, .io = self.io, .durable_budget = control.durable_budget },
    };
}

// ---------------------------------------------------------------- execution table

/// Does what a need asks of other owners and reports only what happened.
/// What it means for the unit is Task's to decide in `settle`.
// guard: exec-table
fn execute(context: *ExecContext, need: protocol.Need) protocol.Outcome {
    const task_id = need.ticket.task_id;
    return switch (need.work) {
        .prepare_skills => |skill_step| .{ .skills = prepareSkills(context, task_id, need.ticket.binding_epoch, skill_step) },
        .prepare_initial_catalog => |initial_step| .{ .initial_catalog = prepareInitialCatalog(context, task_id, need.ticket.binding_epoch, initial_step) },
        .prepare_mcp_reference => |membership| .{ .mcp = prepareMcp(context, task_id, membership) },
        .resolve_binding => .{ .binding = resolveBinding(context, task_id) },
        .gather_run_resources => |request| .{ .run_resources = if (exec_resources.gatherRunResources(context.control, task_id, request, context.command_input, context.slot)) |resources|
            .{ .ready = resources }
        else |err|
            .{ .refused = err } },
        .persist => |purpose| switch (purpose) {
            .projection_before_submit => .{ .persist = if (exec_resources.commitBeforeSubmit(context.control)) |_|
                .committed
            else |err|
                .{ .failed = err } },
            .restore_adoption => .{ .persist = exec_resources.captureRecoveryBinding(context.control) },
            .approval_confirmation => .{ .persist = exec_resources.captureApprovalConfirmation(context.control) },
        },
        .commit_removal => |removal| .{ .removal = exec_resources.commitRemoval(context.control, removal.workspace_id) },
        .commit_deletion_mark => .{ .deletion_mark = exec_resources.commitDeletionMark(context.control) },
        .retire_credential => |retiring| .{ .retirement = exec_resources.retireCredentialOutside(context.control, retiring.value) },
        .gather_restore_inputs => |request| .{ .restore_inputs = switch (request) {
            .admit => |admit| if (exec_resources.gatherRestoreInputs(context.control, task_id, admit.candidate, admit.captured, .{
                .workspace_id = admit.workspace_id,
                .workspace_epoch = admit.workspace_epoch,
                .source_execution_generation = admit.source_execution_generation,
                .recheck_mcp = admit.recheck_mcp,
            }, context.slot)) |inputs|
                .{ .ready = inputs }
            else |err|
                .{ .refused = err },
            .recheck => |recheck| .{ .checked = exec_resources.recheckRestore(context.control, task_id, .{
                .workspace_id = recheck.workspace_id,
                .workspace_epoch = recheck.workspace_epoch,
                .target = if (recheck.check_target) .{
                    .source_generation = recheck.target_source_generation,
                    .catalog_generation = recheck.target_catalog_generation,
                    .protocol = recheck.target_protocol,
                } else null,
                .metask_provider = recheck.metask_provider,
                .filters = recheck.filters,
                .copy_failed = recheck.copy_failed,
            }, recheck.captured_skill) },
        } },
    };
}

// guard: exec-table
fn prepareSkills(context: *ExecContext, task_id: u64, binding_epoch: u64, skill_step: protocol.SkillStep) protocol.SkillStepResult {
    switch (skill_step) {
        .start => |scope| {
            exec_resources.bindSkillWorkspace(context.control, scope.workspace_id) catch |err| return .{ .refused = err };
            const generation = context.skill.prepareWorkspaceCatalog(scope.workspace_id, scope.workspace_epoch) catch |err| return switch (err) {
                error.CatalogUnavailable => .unavailable,
                else => .{ .refused = err },
            };
            return .{ .started = generation };
        },
        .restart => |scope| {
            const generation = context.skill.prepareWorkspaceCatalog(scope.workspace_id, scope.workspace_epoch) catch |err| return .{ .refused = err };
            return .{ .restarted = generation };
        },
        .poll => |poll| {
            const result = context.skill.workspacePreparation(poll.scope.workspace_id, poll.scope.workspace_epoch, poll.generation) catch |err| return .{ .refused = err };
            return switch (result) {
                .pending => .pending,
                .stale => .stale,
                .ready => .ready,
                .unavailable => .unavailable,
            };
        },
        .install => {
            // The driver takes each offer back after its `settle`.
            std.debug.assert(context.slot.catalog == null);
            context.slot.catalog = exec_resources.prepareCatalogInstall(context.control, task_id, binding_epoch) catch |err| return .{ .refused = err };
            return .{ .install = context.slot.catalog.?.offer() };
        },
    }
}

// guard: exec-table
fn prepareInitialCatalog(context: *ExecContext, task_id: u64, binding_epoch: u64, initial_step: protocol.InitialCatalogStep) protocol.InitialCatalogResult {
    switch (initial_step) {
        .begin => |scope| {
            exec_resources.beginAutomaticCatalog(context.control, scope) catch |err| return .{ .refused = err };
            return .begun;
        },
        .install => {
            // The pass takes the offer back after its `settle`.
            std.debug.assert(context.slot.catalog == null);
            context.slot.catalog = exec_resources.prepareCatalogInstall(context.control, task_id, binding_epoch) catch |err| return .{ .refused = err };
            return .{ .install = context.slot.catalog.?.offer() };
        },
    }
}

// guard: exec-table
fn prepareMcp(context: *ExecContext, task_id: u64, membership: protocol.McpMembership) protocol.McpReferenceResult {
    const preparation = exec_resources.prepareMcpReference(context.control, task_id, membership.held_digest) catch |err| return .{ .refused = err };
    return switch (preparation) {
        .unchanged => |authority| .{ .unchanged = authority },
        .replace => |replacement| blk: {
            context.slot.mcp_prepared = replacement.prepared;
            break :blk .{ .replace = .{
                .selection = replacement.selection,
                .digest = replacement.digest,
                .authority = replacement.authority,
                .removes = replacement.removes,
                .empty_digest = Runtime.emptyMcpDigest(),
            } };
        },
    };
}

// guard: exec-table
fn resolveBinding(context: *ExecContext, task_id: u64) protocol.BindingResult {
    const candidate = exec_resources.resolveCandidate(context.control, task_id) catch |err| return .{ .refused = err };
    context.slot.learn(candidate.input().projectedKey());
    return .{ .candidate = .{ .value = candidate } };
}

// ---------------------------------------------------------------- leaf effects

fn applySettled(self: *Runtime, task_id: u64, settled: protocol.Settled, slot: *RunSlot) void {
    for (settled.effects) |effect| switch (effect) {
        .install_mcp_reference => {
            self.installTaskMcpReference(task_id, slot.mcp_prepared);
            slot.mcp_prepared = null;
        },
        .install_no_mcp_reference => self.installTaskMcpReference(task_id, null),
        .discard_mcp_reference => {
            if (slot.mcp_prepared) |*prepared| prepared.deinit();
            slot.mcp_prepared = null;
        },
        .mark_mcp_run_starting => self.markTaskMcpRunStartingFor(task_id),
        .recover_expired_mcp_catalog => self.recoverExpiredMcpCatalogNoFail(),
        .catalog_installed => |installed| {
            self.projection_bytes -= installed.released_bytes;
            self.projection_bytes += installed.charged_bytes;
        },
        .commit_run_resources => self.releaseRunSlot(slot, .commit),
        .release_run_resources => self.releaseRunSlot(slot, .rollback),
        .commit_history_now => self.history_writer.commitProjection(),
        // Only the deletion and retirement passes return these.
        .task_removed, .delete_task_storage, .credential_retired => unreachable,
    };
    if (settled.changes.durable) self.history_writer.noteDurableChange();
    if (settled.published) self.bumpRevision();
}

fn releaseCatalogOffer(self: *Runtime, slot: *RunSlot) void {
    if (slot.catalog) |*offer| offer.deinit(self.allocator);
    slot.catalog = null;
}

/// Whatever the pass left in the slot goes back: nothing outlives it.
fn releaseLeftovers(self: *Runtime, task_id: u64, slot: *RunSlot) void {
    _ = task_id;
    if (slot.mcp_prepared) |*prepared| prepared.deinit();
    slot.mcp_prepared = null;
    releaseCatalogOffer(self, slot);
    if (slot.lent) self.releaseRunSlot(slot, .rollback);
}
