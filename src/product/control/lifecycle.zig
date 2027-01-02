//! Product Control's lifecycle pass (docs/product-architecture.md
//! §1.2): what one wake reconciles, and in which order each owner moves on
//! once the others' facts have changed. The order is cross-aggregate: a
//! finished history write can confirm a restore candidate, settled restores
//! release Sessions, Task's reconciliation unblocks approval changes, and
//! every owner's facts have settled before Schedule and notifications look.

const std = @import("std");
const control = @import("runtime.zig");
const Runtime = control.Runtime;
const task_driver = @import("task_driver.zig");
const schedule_bridge = @import("schedule_bridge.zig");
const product_task = @import("metawork_product_task");
const task_runtime = product_task;
const product_schedule = @import("metawork_product_schedule");

/// Reconciles worker-owned lifecycle state into the main-thread product
/// projection, then schedules/reaps independently owned permission reviews.
// guard: reentry-root
pub fn syncLifecycle(self: *Runtime) void {
    syncLifecycleWithScheduleTimer(self, false);
}

// guard: reentry-root
pub fn syncLifecycleWithScheduleTimer(self: *Runtime, timer_elapsed: bool) void {
    const mcp_refresh_needed = syncLifecycleFactsWithScheduleTimer(self, timer_elapsed);
    // Before the queue: a conversation that opened lets its message go on.
    @import("shared_tasks.zig").advance(self);
    advanceTaskInputs(self);
    self.history_writer.flushProjection();
    self.syncPermissionReviews();
    // A request the reviewer just handed to a person waits on one from
    // now: its clock starts and it is announced here, not on whatever wakes
    // the next pass.
    if (self.task_runtime.startUnattendedWaits(self.run_clock.nowUnixMs())) self.bumpRevision();
    self.task_runtime.notifyUserWaits(self.run_notifier);
    self.rearmUnattendedWaitTimerNoFail();
    self.retireQuiescentCredentials();
    if (mcp_refresh_needed) self.recoverExpiredMcpCatalogNoFail();
}

/// Lifecycle facts alone never accept or start a reviewer decision. The
/// manual-response entry point uses this before Task's acceptance boundary.
// guard: reentry-root
pub fn syncLifecycleFacts(self: *Runtime) bool {
    return syncLifecycleFactsWithScheduleTimer(self, false);
}

// guard: reentry-root
pub fn syncLifecycleFactsWithScheduleTimer(self: *Runtime, timer_elapsed: bool) bool {
    self.scrubPublishedTerminalData();
    var changed = self.syncSkillCatalogsNoFail();
    changed = self.commitMcpRefreshJobNoFail() or changed;
    changed = self.syncMcpHealthNoFail() or changed;
    // Before what waits for a directory: a message, a plan that is due.
    changed = @import("workspace_checks.zig").sync(self) or changed;
    // What the watching thread saw of shared conversations.
    changed = @import("shared_watch.zig").serve(self) or changed;
    // A completed history writer can confirm a restore candidate. Consume
    // it before Task reconciliation so this wake also installs/rejects the
    // candidate; snapshot reads never supply another lifecycle turn.
    changed = task_driver.driveApproval(self) or changed;
    // A model choice that waited for that writer goes before its next write.
    changed = @import("model_choices.zig").advance(self) or changed;
    // Restore attempts whose jobs finished settle first, so this wake
    // also installs or rejects their candidates.
    var recovery = task_driver.driveRecovery(self);
    // One Account sample serves this pass's plan due times, reconcile
    // and timer alike.
    const schedule_authority = self.scheduleAuthority();
    // Titles that came back settle in this same reconciliation.
    self.syncAutomaticTitleJobs();
    const task_sync = self.task_runtime.reconcileLifecycle(.{
        .now_ms = self.run_clock.now(),
        .now_unix_ms = self.run_clock.nowUnixMs(),
        .successor_due = self.successor_due_tasks.items,
        .plan_dues = self.collectPlanDues(schedule_authority.binding()),
        .events = self.eventDrainStatus(),
        .join_rebind_closes = self.shutting_down and self.executor_shutdown,
        .max_title_bytes = self.limits.max_task_title_bytes,
        .text = self.taskRuntimeTextProjection(),
        .release = self.taskRuntimeReleaseEffects(),
        .checkpoint = self.taskRuntimeCheckpointEffects(),
        .notifier = .{
            .context = self.change_notifier.context,
            .notify_fn = self.change_notifier.wake,
        },
    });
    // What became of the Sessions other products may continue, now that this
    // pass settled their Runs and closes.
    if (!self.shutting_down) {
        self.shared_tails.sync(self);
        self.shared_holder.sync(self);
    }
    // A rebind's settled close lets its restore go on in this turn.
    if (task_sync.rebind_close_settled) recovery.include(task_driver.driveRecovery(self));
    changed = task_sync.changed or recovery.changed or changed;
    self.successor_due_tasks.clearRetainingCapacity();
    // A member only an ended Run kept can now be released.
    changed = self.syncMcpTaskRunsNoFail() or changed;
    // What a waiting ManageScheduledTasks request's card and reviewer show,
    // before reviews are prepared below.
    changed = @import("scheduled_task_requests.zig").attachPreviews(self) or changed;
    changed = task_driver.driveInitialCatalogs(self) or changed;
    // Reconciled Task facts can in turn unblock an approval transition.
    changed = task_driver.driveApproval(self) or changed;
    var durable_changed = task_sync.durable_changed or recovery.durable_changed;
    // What ended Runs were not given: Runs' callbacks noted it, and looks at it
    // came back.
    const media = @import("media_fetch.zig").sync(self);
    changed = media.projection_changed or media.durable_changed or changed;
    durable_changed = media.durable_changed or durable_changed;
    if (self.finalizeWorkspaceRemovalsNoFail()) {
        changed = true;
        durable_changed = true;
    }
    var pending_continuations = self.task_runtime.continuations(false);
    while (pending_continuations.next()) |task_id| {
        if (self.schedule.hasPendingSubmittedOccurrence(task_id)) self.task_runtime.gateScheduledContinuation(task_id);
    }
    // Without the Task history no occurrence can be told to have ended, and
    // a new one's Task cannot be kept: every plan waits, unjudged. The first
    // pass with a history settles and arms them.
    const plans_wait = self.history_writer.untaken();
    if (!plans_wait and self.schedule.reconcileNoFail(
        schedule_authority.binding(),
        self.scheduleRedaction(),
        self.scheduleTaskEffects(),
    )) changed = true;
    var gated_continuations = self.task_runtime.continuations(true);
    while (gated_continuations.next()) |task_id| {
        changed = self.task_runtime.settleScheduledContinuation(task_id, scheduleContinuationConfirmation(&self.schedule, task_id)) or changed;
    }
    if (durable_changed) self.history_writer.noteDurableChange();
    // An answer that a shared copy is gone lets its Task go in this wake, and a
    // mark written now has the copy deleted.
    if (self.syncSharedChanges()) changed = true;
    if (task_driver.driveDeletions(self).changed) changed = true;
    if (self.syncSharedChanges()) changed = true;
    // What waited for a title that is written by now.
    if (!self.shutting_down) self.shared_tails.sync(self);
    const schedule_was_waiting = !self.shutting_down and self.schedule.hasTaskHistoryWaits() and
        !self.history_writer.requiredBlocked() and self.schedule.releaseTaskHistoryWaits();
    if (!self.shutting_down and !plans_wait and (timer_elapsed or schedule_was_waiting)) {
        // A claimed occurrence is launched once Schedule's call has
        // returned; on the timer its failure is recorded, not reported.
        if (self.schedule.onTimer(
            schedule_authority.binding(),
            self.scheduleRedaction(),
            self.scheduleTaskEffects(),
        )) {
            _ = schedule_bridge.launchPendingOccurrence(self, &schedule_authority) catch {};
            self.syncAutomaticTitleJobs();
        }
    }
    if (self.schedule.takeChanged()) changed = true;
    // Before the announcement: a Task that goes on toward its goal is not done.
    if (@import("goal_job.zig").sync(self)) {
        changed = true;
        // Not every caller goes on to the queue, where a round waits now.
        _ = self.change_notifier.notify();
    }
    if (self.task_runtime.takeGoalRecordChange()) {
        durable_changed = true;
        self.history_writer.noteDurableChange();
    }
    // Every owner's facts have settled by here, so each observation is of
    // a published state: a Run that is terminal stays terminal, and the
    // scheduled-task notifications for this wake have already gone out.
    self.task_runtime.notifyRunAttention(
        self.run_notifier,
        &self.schedule,
        scheduleOwnsTerminalNotification,
    );
    self.rearmUnattendedWaitTimerNoFail();
    // Required history commits get this wake before an opportunistic projection.
    // A confirmed full snapshot already includes the ordinary lifecycle facts.
    if (durable_changed and self.history_writer.dirty) self.history_writer.commitProjection();
    for (0..self.skill.catalogScopeCount()) |index| {
        if (self.skill.retainedScopeAt(index)) |scope| self.releaseUnusedSkillScope(scope);
    }
    self.history_writer.flushProjection();
    if (changed) self.bumpRevision();
    return task_sync.mcp_refresh_needed or recovery.mcp_refresh_needed;
}

pub fn scheduleOwnsTerminalNotification(context: *const anyopaque, task_id: u64) bool {
    const schedule: *const product_schedule.Runtime = @ptrCast(@alignCast(context));
    return schedule.ownsTerminalNotification(task_id);
}

pub fn scheduleContinuationConfirmation(schedule: *const product_schedule.Runtime, task_id: u64) task_runtime.Runtime.ScheduleConfirmation {
    return switch (schedule.continuationConfirmation(task_id)) {
        .confirmed => .confirmed,
        .pending => .pending,
        .failed => .failed,
    };
}

// guard: reentry-root
pub fn advanceTaskInputs(self: *Runtime) void {
    defer reapTaskInputResources(self);
    task_driver.drive(self);
    // After the queue: a message Core just took ends a wait too.
    if (@import("office_requests.zig").settle(self)) self.bumpRevision();
    self.pruneTurnStartWaits();
    self.rearmTurnStartTimerNoFail();
    // A first Run admitted here asks for its title now, beside the Run.
    self.syncAutomaticTitleJobs();
    self.flushDeferredMcpRetryNoFail();
}

pub fn reapTaskInputResources(self: *Runtime) void {
    while (self.task_runtime.takeInputResourceSettlement()) |settlement|
        settleTaskInputResource(self, settlement.task_id, settlement.resource_id, settlement.disposition);
    pruneInputRetries(self);
}

pub fn pruneInputRetries(self: *Runtime) void {
    var changed = false;
    var cursor: task_runtime.Runtime.RetryCursor = .{};
    while (self.task_runtime.nextRetryAttachment(&cursor)) |kept| {
        if (self.attachments.hasRetryInput(kept.resource_id, kept.task_id)) continue;
        changed = self.task_runtime.dropRetryInput(kept.task_id, kept.resource_id, self.taskRuntimeReleaseEffects()) or changed;
    }
    if (changed) self.bumpRevision();
}

pub fn settleTaskInputResource(self: *Runtime, task_id: u64, resource_id: u64, disposition: task_runtime.Runtime.InputResourceDisposition) void {
    if (disposition == .retain_for_retry) {
        _ = self.attachments.retainTaskInputForRetry(resource_id, task_id, disposition.retain_for_retry);
        return;
    }
    self.attachments.settleTaskInput(resource_id, task_id, disposition == .keep_original) catch |err| switch (err) {
        error.CleanupFailed => self.bumpRevision(),
        else => @panic("Task attachment ownership invariant violated"),
    };
}
