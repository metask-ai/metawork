//! Task's message queue (docs/product-architecture.md §2.2):
//! what a Task accepts, what waits and why, what fails, what continues into
//! the next Run, and what an explicit resend may take again.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const log = @import("metawork_log_contract");
const task_state = @import("product_task_state");
const task_policy = @import("product_task_policy");
const holding = @import("holding.zig");
const task_permission = @import("permission.zig");
const run_logging = @import("run_logging.zig");
const office_request = @import("office_request.zig");
const goal = @import("goal.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const ControlError = runtime.ControlError;
const EditError = runtime.EditError;
const InputAction = runtime.InputAction;
const InputSubmission = runtime.InputSubmission;
const InputWaitReason = runtime.InputWaitReason;
const MultimodalAttachment = runtime.MultimodalAttachment;
const OperationEffects = runtime.OperationEffects;
const ProjectedText = runtime.ProjectedText;
const ProjectionEffects = runtime.ProjectionEffects;
const ReleaseEffects = runtime.ReleaseEffects;
const RunError = runtime.RunError;
const RunInput = runtime.RunInput;
const SendInputReason = runtime.SendInputReason;
const SendInputResult = runtime.SendInputResult;
const Submission = runtime.Submission;
const acceptsOrdinaryInput = runtime.acceptsOrdinaryInput;
const checkInputBudget = runtime.checkInputBudget;
const copyRunInput = runtime.copyRunInput;
const deinitRunInput = runtime.deinitRunInput;
const hasWaitingInputs = runtime.hasWaitingInputs;
const inputContinuationSlot = runtime.inputContinuationSlot;
const projectionAuthorityQuery = runtime.projectionAuthorityQuery;
const retry_input_budget_bytes = runtime.retry_input_budget_bytes;
const selectSkillInput = runtime.selectSkillInput;
const takeRunPresentationOrder = runtime.takeRunPresentationOrder;
const validateRunInput = runtime.validateRunInput;
const find = runtime.findTask;
const protocol = @import("protocol.zig");
const run_admission = @import("run_admission.zig");
const Leaves = runtime.Leaves;
const findConst = runtime.findTaskConst;

/// Message acceptance is Task-local and independent of execution readiness.
pub fn receiveInput(self: *Runtime, task_id: u64, operation_id: []const u8, input: RunInput, effects: OperationEffects) RunError!Submission {
    return self.receiveInputReplacingRetry(task_id, operation_id, input, effects, null);
}

pub fn receiveInputReplacingRetry(self: *Runtime, task_id: u64, operation_id: []const u8, input: RunInput, effects: OperationEffects, original: ?[]const u8) RunError!Submission {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (!acceptsOrdinaryInput(task)) return error.TaskClosing;
    if (operation_id.len == 0 or operation_id.len > 64) return error.InvalidInput;
    for (operation_id) |byte| if (byte < 0x21 or byte > 0x7e) return error.InvalidInput;
    for (task.input_submissions.items) |record| if (std.mem.eql(u8, operation_id, record.submission.operationId())) return error.InvalidInput;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.submission) |submission| if (std.mem.eql(u8, operation_id, submission.operationId())) return error.InvalidInput;
        for (run.additional_inputs) |additional| if (additional) |record| {
            if (std.mem.eql(u8, operation_id, record.operationId())) return error.InvalidInput;
        };
    };
    var retired: ?usize = null;
    if (task.input_submissions.items.len >= effects.limits.max_pending_inputs_per_task) {
        for (task.input_submissions.items, 0..) |record, index| if (record.state != .waiting) {
            if (original) |id| if (std.mem.eql(u8, id, record.submission.operationId())) continue;
            retired = index;
            break;
        };
        if (retired == null) return error.ProjectionCapacity;
    } else try task.input_submissions.ensureUnusedCapacity(self.allocator, 1);
    // One message at a time comes in; only a continuation merges several.
    const text = switch (input) {
        .text => |value| value,
        .quoted => |messages| if (messages.len == 1) messages[0].text else return error.InvalidInput,
        .multimodal => |value| value.text,
        .skill, .retry => null,
        .goal => return error.InvalidInput,
    };
    const quotes: []const task_state.quote.Quote = switch (input) {
        .text, .retry, .goal => &.{},
        .quoted => |messages| messages[0].quotes,
        inline .skill, .multimodal => |value| value.quotes,
    };
    if (!task_state.quote.valid(quotes) or (input == .quoted and quotes.len == 0)) return error.InvalidInput;
    if (text) |value| {
        if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidInput;
        // Quotes alone say nothing of what the user wants.
        if (input != .multimodal and std.mem.trim(u8, value, " \t\r\n").len == 0) return error.MissingInstruction;
    }
    var parts: [agent.multimodal_input_limits.max_parts]agent.InputPart = undefined;
    var input_arena = std.heap.ArenaAllocator.init(self.allocator);
    defer input_arena.deinit();
    const measured = try validateRunInput(task, input, effects.limits, &parts, effects.input_catalog, input_arena.allocator(), effects.reference_images);
    _ = try checkInputBudget(self.log_sink, task_id, null, measured, effects.limits);
    if (text) |value| if (value.len > effects.limits.max_user_message_bytes) return error.ProjectionCapacity;
    const selection = if (input.skillReference() != null) try selectSkillInput(input, effects.input_catalog orelse (if (task.runtime.pinnedCatalogConst()) |pinned| pinned.view() else return error.CatalogUnavailable)) else null;
    const replaced_bytes = if (original) |id| blk: {
        const run = self.refusedRoot(task_id, id) orelse break :blk 0;
        break :blk if (run.unsent_input) |owned| owned.bytes.len else 0;
    } else 0;
    var payload = try task_state.OwnedRunInput.cloneSelected(self.allocator, input, agent.max_submitted_input_bytes - self.pending_input_bytes + replaced_bytes, selection);
    errdefer payload.deinit(self.allocator);
    const credential = if (task.runtime.executionConst()) |execution| execution.projectedSecret() else &.{};
    var credentials: []const []const u8 = &.{credential};
    if (task.runtime.active_operation == .run) {
        if (task_state.findRun(task.durable.runs, task.runtime.active_operation.run)) |run|
            credentials = run.redactionSecrets();
    }
    var safe = try copyRunInput(self, task, input, credentials, effects);
    errdefer deinitRunInput(self, effects.release, &safe);
    try effects.text.reserveBytes(task_state.additional_input_projection_bytes);
    errdefer effects.text.releaseBytes(task_state.additional_input_projection_bytes);
    var submission: Submission = .{ .operation_id_len = @intCast(operation_id.len), .received_at_unix_ms = effects.run_clock.nowUnixMs(), .presentation_order = null };
    @memcpy(submission.operation_id[0..operation_id.len], operation_id);
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.id > (submission.anchor_run_id orelse 0)) {
            submission.anchor_run_id = run.id;
            submission.after_output_count = run.outputPartCount();
        }
    };
    submission.presentation_order = if (submission.anchor_run_id) |id|
        try takeRunPresentationOrder(task, task_state.findRun(task.durable.runs, id).?)
    else
        try task.durable.takePresentationOrder();
    // Taken, it goes before a round that waits, which is always the last.
    goal.withdrawRound(self, task);
    if (retired) |index| {
        var previous = task.input_submissions.orderedRemove(index);
        invalidateSubmissionBoundary(task, previous.submission);
        self.releaseSubmissionPayload(&previous);
        self.releaseRetryInput(task_id, &previous, effects.release);
        deinitRunInput(self, effects.release, &previous.input);
        effects.release.releaseProjectionBytes(task_state.additional_input_projection_bytes);
    }
    // A newly accepted message owns a new preparation boundary. A direct
    // tasks.run caller may have abandoned a catalog_loading retry, leaving
    // a completed ticket behind. Keep tickets owned by existing queued or
    // continuation work so additional messages cannot restart its query.
    if (!hasWaitingInputs(task) and inputContinuation(self, task_id) == null)
        task.skill_preparation = null;
    task.input_submissions.appendAssumeCapacity(.{ .submission = submission, .input = safe, .payload = payload });
    task.shared_message_returned = false;
    task.shared_edit_returned = false;
    if (task.initial_personal_catalog) |catalog| self.allocator.free(catalog.revision);
    task.initial_personal_catalog = null;
    self.pending_input_bytes += payload.bytes.len;
    if (task.deletion == .failed) task.deletion = .idle;
    task.durable.recent_order = self.takeRecentOrder();
    // The user went on with a message: an Office card waiting for an
    // answer goes, also when the message joins the Run in flight.
    office_request.withdraw(task);
    return submission;
}

/// The Conversation position an edit-and-rerun would name, or why there
/// is none. The position itself was recorded when that Run's input was
/// submitted; nothing here recomputes it.
pub fn editablePosition(self: *const Runtime, task_id: u64, run_id: u64) EditError!u64 {
    const task = findConst(self, task_id) orelse return error.UnknownTask;
    if (!acceptsOrdinaryInput(task)) return error.TaskClosing;
    if (task.runtime.active_operation != .none or task.approval_change != null) return error.TaskBusy;
    const run = task_state.findRunConst(task.durable.runs, run_id) orelse return error.NoSuchRun;
    return switch (task_policy.editablePosition(task, run)) {
        .position => |position| position,
        .unavailable => |reason| switch (reason) {
            // A turn a previous rewind already took out of the
            // Conversation is not there to be replaced a second time.
            .superseded => error.RunChanged,
            .no_position, .no_message => error.RewindUnavailable,
            .continued_elsewhere, .not_in_conversation => error.ContinuedElsewhere,
            .compacted => error.RewindCompacted,
        },
    };
}

/// Accepts an edited earlier message while the Task has no active
/// operation. The queue still waits for Core quiescence before rewinding.
///
/// This is deliberately not the resend of #115/#149. That one is a new
/// submission appended to the Conversation; this one replaces a turn
/// inside it.
pub fn receiveEditedInput(
    self: *Runtime,
    task_id: u64,
    operation_id: []const u8,
    run_id: u64,
    input: RunInput,
    effects: OperationEffects,
) RunError!Submission {
    _ = self.editablePosition(task_id, run_id) catch |err| return switch (err) {
        error.RewindCompacted => error.RewindCompacted,
        error.RewindUnavailable => error.RewindPositionRejected,
        else => |other| other,
    };
    const submission = try self.receiveInput(task_id, operation_id, input, effects);
    const task = find(self, task_id) orelse unreachable;
    const index = task.input_submissions.items.len - 1;
    const record = &task.input_submissions.items[index];
    std.debug.assert(std.mem.eql(u8, record.submission.operationId(), submission.operationId()));
    // Never joins a Run already in flight (`insertBlocker` says `rewind`):
    // adoption would put the edited text into the very turn the rewind is
    // about to drop.
    record.edited_run_id = run_id;
    // What the goal rested on may be gone. The edited message may set one anew.
    goal.end(self, task);
    // The declared impact of this mutation, applied to the half of the
    // queue Core already adopted: those messages went into the turn this
    // rewind removes, and their text comes back for an explicit resend
    // while the turn is still shown, which it is until the rewind lands.
    self.applyMutationImpact(task_id, .rewind);
    // The other half never reached Core. Each stays in the record as
    // stopped, where the Conversation is cut, ahead of the rerun, and keeps
    // its one explicit resend (#701): nothing the user wrote is dropped or
    // merged into a draft.
    stopWaitingInputsForEdit(self, task_id, index, run_id);
    return submission;
}

/// Every message waiting when an edit was accepted, other than the edit
/// itself, stops: shown after the last turn the rewind keeps, so it reads
/// before the rerun and never under a turn that leaves the Conversation.
fn stopWaitingInputsForEdit(self: *Runtime, task_id: u64, keep: usize, edited_run_id: u64) void {
    const task = find(self, task_id) orelse return;
    task.skill_preparation = null;
    var kept: ?*task_state.RunRecord = null;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.id >= edited_run_id or !task_policy.runProjected(task, run)) continue;
        if (kept == null or run.id > kept.?.id) kept = run;
    };
    for (task.input_submissions.items, 0..) |*record, index| {
        if (index == keep or record.state != .waiting) continue;
        stopWaitingInput(self, record);
        const order = if (kept) |run| takeRunPresentationOrder(task, run) catch continue else task.durable.takePresentationOrder() catch continue;
        invalidateSubmissionBoundary(task, record.submission);
        record.submission.anchor_run_id = if (kept) |run| run.id else null;
        record.submission.after_output_count = if (kept) |run| run.outputPartCount() else 0;
        record.submission.presentation_order = order;
        invalidateSubmissionBoundary(task, record.submission);
    }
}

/// A waiting message the user stopped, directly or by an edit, before it
/// started: it stays in the record as stopped and keeps a copy for one
/// explicit resend while the shared resend budget has room (#701 §3).
fn stopWaitingInput(self: *Runtime, record: *InputSubmission) void {
    std.debug.assert(record.state == .waiting);
    record.state = .cancelled;
    record.reason = .continuation_cancelled;
    record.delivery = .next_run;
    record.insert_notice = null;
    self.retainRetryInput(record);
    self.releaseSubmissionPayload(record);
}

pub fn inputAction(self: *Runtime, task_id: u64) InputAction {
    const task = find(self, task_id) orelse return .none;
    if (task.durable.archived or task.deletion != .idle) return .none;
    if (inputContinuation(self, task_id)) |source| {
        // A continuation opens a new Run after the durable policy is settled.
        if (task.approval_change != null or task.verifying_run_id != null) return .{ .wait = null };
        return .{ .continuation = source.id };
    }
    var next: ?usize = null;
    for (task.input_submissions.items, 0..) |record, index| if (record.state == .waiting and record.payload != null) {
        next = index;
        break;
    };
    const index = next orelse return .none;
    // An insert lasts as long as the Run it named can take it. Every other
    // message waits for a Run of its own (#73).
    for (task.input_submissions.items, 0..) |*record, position| switch (record.delivery) {
        .next_run => {},
        .current_run => |run_id| if (record.state == .waiting and record.payload != null) {
            const current = switch (task.runtime.active_operation) {
                .run => |id| id == run_id,
                .none, .compact, .restore => false,
            };
            if (!current or task_policy.insertBlocker(task, record) != null) return .{ .drop_insert = position };
        },
    };
    const wait = struct {
        fn at(position: usize, reason: InputWaitReason) InputAction {
            return .{ .wait = .{ .index = position, .reason = reason } };
        }
    }.at;
    if (task.runtime.close_failed) return .{ .fail = .{ .index = index, .reason = .session_close_failed, .blocking_task_id = task_id } };
    if (task.runtime.close_requested) return wait(index, .session_closing);
    if (task.runtime.cancel_requested) return wait(index, .run_stopping);
    if (task.approval_change) |change| {
        if (task.runtime.active_operation != .run or change.phase == .outcome_unknown or change.phase == .recovering) return wait(index, .approval_mode_change);
    }
    switch (task.runtime.active_operation) {
        .compact => return wait(index, .compacting),
        .restore => return wait(index, .session_recovering),
        .none => {
            // `close_requested` is over once the close has begun.
            if (task.runtime.hasClosingSession()) {
                if (task.runtime.close_overdue) return .{ .fail = .{ .index = index, .reason = .session_releasing } };
                return wait(index, .session_closing);
            }
            if (task.verifying_run_id != null) return wait(index, .approval_mode_change);
            if (task.runtime.worker_leases.hasLive()) return wait(index, .task_busy);
            // An edited message has to rewind the Conversation, and that
            // is idle-only at the Core boundary -- which is stricter than
            // having no active operation. Its declared impact says
            // `core_quiescence = .required`, and an unfinalized terminal
            // event means Core has not quiesced yet, so wait exactly as a
            // manual compaction waits.
            if (task.input_submissions.items[index].edited_run_id != null and
                task_state.hasUnfinalizedTerminalEvents(task)) return wait(index, .run_finishing);
            return .{ .start = index };
        },
        .run => |id| {
            // Only a message the user inserted joins the Run in flight, in
            // the order they were sent, ahead of the queue head if need be.
            var inserted: ?usize = null;
            for (task.input_submissions.items, 0..) |record, position| if (record.state == .waiting and record.payload != null and record.delivery.insertsInto(id)) {
                inserted = position;
                break;
            };
            const insert = inserted orelse return wait(index, .run_active);
            // `insertBlocker` cleared everything that ends this insert; what
            // is left here is readiness, which the insert waits for.
            const run = task_state.findRun(task.durable.runs, id) orelse return wait(insert, .run_changed);
            if (run.agent_handoff.load(.acquire) != .running) return wait(insert, .run_not_ready);
            var lease = run.execution.?.run_control.tryAcquireLease() orelse return wait(insert, .run_not_ready);
            defer lease.deinit();
            // No answer is not readiness, which is the same choice the
            // lease acquisition one line up already makes.
            const observation = lease.inputObservation() orelse return wait(insert, .run_not_ready);
            if (!observation.ready) return wait(insert, .run_not_ready);
            return .{ .submit = .{ .index = insert, .run_id = id } };
        },
    }
}

pub fn pendingInput(self: *Runtime, task_id: u64, index: usize) ?*InputSubmission {
    const task = find(self, task_id) orelse return null;
    if (index >= task.input_submissions.items.len) return null;
    return &task.input_submissions.items[index];
}

pub const WaitingInput = struct {
    input: RunInput,
    skill_selection: ?task_state.SkillSelection,
};

/// Borrows only the payload needed by synchronous Run preparation.
pub fn borrowWaitingInput(self: *Runtime, task_id: u64, index: usize) ?WaitingInput {
    const record = pendingInput(self, task_id, index) orelse return null;
    if (record.state != .waiting) return null;
    const payload = record.payload orelse return null;
    return .{ .input = payload.input, .skill_selection = payload.skill_selection };
}

/// Whether a waiting message waited through a restore or rebind that failed
/// for the Task's current intent: it does not ask for that restore again.
pub fn restoreFailedFor(task: *const task_state.Task, record: *const InputSubmission) bool {
    const revision = record.restore_failed_revision orelse return false;
    const intent = if (task.durable.model_intent) |value| value.revision else 0;
    return revision == intent;
}

pub fn beginInputPreparation(self: *Runtime, task_id: u64, index: usize) bool {
    const record = pendingInput(self, task_id, index) orelse return false;
    if (record.state != .waiting or record.preparation_attempted) return false;
    record.preparation_attempted = true;
    return true;
}

pub const InputFailure = struct {
    reason: SendInputReason,
    blocking_task_id: ?u64 = null,
    // Preserve allocation failures behind the product's capacity_reached result.
    cause: ?anyerror = null,
};

// ---------------------------------------------------------------- protocol

/// Whether the driver has input work to step for this Task: a message that
/// waits, a continuation, or an admission under way. Waiting work counts:
/// its facts may have changed since the last pass.
pub fn hasInputWork(self: *const Runtime, task: *const task_state.Task) bool {
    return hasWaitingInputs(task) or inputContinuationSlot(task) != null or
        run_admission.admissionInFlight(self, task.durable.id);
}

/// One transition of a Task's input units: the message at the head of its
/// queue, its continuation, or the admission one of them started. Null when
/// an admission ended here; `out` says how.
pub fn queueStep(self: *Runtime, task_id: u64, facts: *const protocol.TaskFacts, leaves: Leaves, out: *run_admission.Out) ?protocol.Step {
    if (run_admission.admissionFor(self, task_id)) |admission|
        return run_admission.admissionStep(self, admission, facts, leaves, out);
    _ = find(self, task_id) orelse return .idle;
    if (facts.shutting_down) {
        const cancelled = cancelWaitingInputs(self, task_id, .shutting_down, .all);
        const stopped = cancelInputContinuation(self, task_id, null, .shutting_down);
        return if (cancelled or stopped) .{ .progressed = .{ .pass_done = true } } else .idle;
    }
    switch (inputAction(self, task_id)) {
        .none => return .idle,
        .wait => |waiting| {
            if (waiting) |input| recordInputWaiting(self, task_id, input.index, input.reason);
            return .idle;
        },
        .fail => |action| {
            failWaitingInput(self, task_id, action.index, .{ .reason = action.reason, .blocking_task_id = action.blocking_task_id });
            return .{ .progressed = .{} };
        },
        .drop_insert => |index| {
            dropInsert(self, task_id, index, null);
            return .{ .progressed = .{} };
        },
        .continuation => switch (inspectInputContinuation(self, task_id)) {
            .wait => return .idle,
            .ended => return .{ .progressed = .{} },
            .ready => |batch| {
                const admission = run_admission.beginAdmission(self, task_id, .{ .continuation = batch.source_id }, batch.binding_epoch, .continuation_binding);
                return run_admission.admissionStep(self, admission, facts, leaves, out);
            },
        },
        .submit => |action| {
            switch (facts.workspace) {
                .available => {},
                .refused => |err| {
                    failWaitingInput(self, task_id, action.index, .{ .reason = task_policy.refusalReason(task_policy.admissionError(err)) });
                    return .{ .progressed = .{} };
                },
            }
            const receipt = submitWaitingInput(self, task_id, action.index, action.run_id, leaves.operation) catch |err| {
                switch (err) {
                    error.TaskBusy, error.RunChanged, error.RunStopping, error.RunNotReady => {
                        recordInputWaiting(self, task_id, action.index, switch (err) {
                            error.TaskBusy => .task_busy,
                            error.RunChanged => .run_changed,
                            error.RunStopping => .run_stopping,
                            else => .run_not_ready,
                        });
                        return .idle;
                    },
                    else => failWaitingInput(self, task_id, action.index, .{ .reason = task_policy.refusalReason(task_policy.admissionError(err)), .cause = err }),
                }
                return .{ .progressed = .{} };
            };
            if (receipt.outcome == .rejected) {
                // These rejections leave the message waiting.
                if (receipt.reason) |reason| switch (reason) {
                    .run_changed => recordInputWaiting(self, task_id, action.index, .run_changed),
                    .run_not_ready => recordInputWaiting(self, task_id, action.index, .run_not_ready),
                    .run_stopping => recordInputWaiting(self, task_id, action.index, .run_stopping),
                    .too_late => recordInputWaiting(self, task_id, action.index, .run_finishing),
                    .task_busy => recordInputWaiting(self, task_id, action.index, .task_busy),
                    else => {},
                };
                return .{ .progressed = .{ .pass_done = true } };
            }
            return .{ .progressed = .{ .changes = .{ .durable = task_permission.skipPendingForInput(self, task_id) } } };
        },
        .start => |index| return startWaitingInput(self, task_id, index, facts, leaves, out),
    }
}

/// The waiting message at the queue head may start a Run: Task's own gates,
/// then the restore or the admission it needs.
fn startWaitingInput(self: *Runtime, task_id: u64, index: usize, facts: *const protocol.TaskFacts, leaves: Leaves, out: *run_admission.Out) ?protocol.Step {
    const task = find(self, task_id) orelse return .idle;
    if (task.model_intent_prepared or task.model_choice_waits) return waitStep(self, task_id, index, .model_selection_preparing);
    if (task.approval_change != null) return waitStep(self, task_id, index, .approval_mode_change);
    if (facts.history_blocked) return waitStep(self, task_id, index, .history_blocked);
    if (facts.workspace_checking) return waitStep(self, task_id, index, .workspace_checking);
    // `sharing` opens the conversation and gives the message back if it has to.
    if (task_policy.sharedInputWaits(task)) return waitStep(self, task_id, index, .session_recovering);
    if (task.input_submissions.items[index].edited_run_id != null and self.editWaitsForSharedTail(task)) return waitStep(self, task_id, index, .session_recovering);
    const authority = facts.authority;
    const continuation = self.recoveryProjectionWithAuthority(task, authority).continuation;
    if (!authority.shutting_down and task_policy.taskLifecycle(task) == .open and
        (continuation == .available or continuation.unavailable == .execution_rebind_required))
    {
        const record = &task.input_submissions.items[index];
        const metask = runtime.metaskInput(task, authority);
        const recovering = if (metask.blocker) |reason|
            reason == .metask_authorization_recovering
        else
            false;
        if (!recovering) record.metask_recovery_epoch = null;
        if (metask.blocker) |reason| {
            if (reason == .models_catalog_loading) return waitStep(self, task_id, index, .models_catalog_loading);
            if (recovering) {
                // Wait for the one renewal attempt underway when this
                // message reached the queue head, not every retry after.
                const epoch = metask.recovery_epoch orelse 0;
                const waited = record.metask_recovery_epoch orelse {
                    record.metask_recovery_epoch = epoch;
                    return waitStep(self, task_id, index, .metask_authorization_recovering);
                };
                if (waited == epoch) return waitStep(self, task_id, index, .metask_authorization_recovering);
                failWaitingInput(self, task_id, index, .{ .reason = .metask_connection_unavailable });
                return .{ .progressed = .{} };
            }
            failWaitingInput(self, task_id, index, .{ .reason = reason });
            return .{ .progressed = .{} };
        }
    }
    if (authority.shutting_down or task_policy.taskLifecycle(task) != .open or
        !task_policy.continuationAvailable(continuation))
    {
        if (continuation == .unavailable) switch (continuation.unavailable) {
            .session_recovery_required, .session_recovery_failed, .runtime_unavailable => {
                // A message that waited through a restore that failed for
                // this intent fails as a capped preparation does.
                if (!restoreFailedFor(task, &task.input_submissions.items[index]) and beginInputPreparation(self, task_id, index)) {
                    const key = run_admission.OperationKey.of(task.input_submissions.items[index].submission.operationId());
                    const admission = run_admission.beginAdmission(self, task_id, .{ .queued = key }, task.durable.binding_epoch, .restore);
                    return run_admission.admissionStep(self, admission, facts, leaves, out);
                }
            },
            else => {},
        };
        const reason: SendInputReason = if (continuation == .unavailable) switch (continuation.unavailable) {
            .session_poisoned => .session_poisoned,
            .checkpoint_unavailable, .conversation_lost => .checkpoint_unavailable,
            .execution_rebind_required => .execution_rebind_required,
            .workspace_unavailable => .workspace_unavailable,
            // The Session has to be made anew, and was not given up.
            .session_recovery_required => if (holding.takeRefusal(task)) .shared_conversation_unavailable else .binding_unavailable,
            // The checkpoint could not be read; sending again reads it again.
            .session_recovery_failed => if (task.runtime.last_restore_failure == .checkpoint_io) .checkpoint_unavailable else .binding_unavailable,
            else => .binding_unavailable,
        } else .binding_unavailable;
        failWaitingInput(self, task_id, index, .{ .reason = reason });
        return .{ .progressed = .{} };
    }
    const key = run_admission.OperationKey.of(task.input_submissions.items[index].submission.operationId());
    const admission = run_admission.beginAdmission(self, task_id, .{ .queued = key }, task.durable.binding_epoch, .entry);
    return run_admission.admissionStep(self, admission, facts, leaves, out);
}

fn waitStep(self: *Runtime, task_id: u64, index: usize, reason: InputWaitReason) protocol.Step {
    recordInputWaiting(self, task_id, index, reason);
    return .idle;
}

/// An explicit command's Run joins no queue, and its admission ends in the
/// pass that drives it. It never overtakes a waiting message: its own Run
/// preparation refuses it then (`TaskBusy`), after what its admission meets
/// first (a rebind under way, a catalog still loading), as before the
/// protocol.
pub fn requestRun(self: *Runtime, task_id: u64, expected_binding_epoch: u64, skill: ?task_state.SkillReference) void {
    self.command_result = null;
    const admission = run_admission.beginAdmission(self, task_id, .command, expected_binding_epoch, .entry);
    admission.command_skill = skill;
}

pub fn cancelInputPreparation(self: *Runtime, task_id: u64, effects: OperationEffects) void {
    const task = find(self, task_id) orelse return;
    if (task.runtime.restore_job) |job| {
        job.requestCancellation();
        _ = effects.executor.cancel(job);
    }
}

/// Task decides when an original is cancelled or handed to a real Run;
/// composition executes that resource action in the attachment owner.
pub const InputResourceDisposition = union(enum) { discard, keep_original, retain_for_retry: u64 };

pub const InputResourceSettlement = struct { task_id: u64, resource_id: u64, disposition: InputResourceDisposition };

/// The next attachment original whose fate Task decided and Attachment has
/// not yet carried out, across every Task.
pub fn takeInputResourceSettlement(self: *Runtime) ?InputResourceSettlement {
    for (self.tasks) |entry| if (entry) |task| {
        const id = task.durable.id;
        if (takeInputResourceAction(self, id)) |action|
            return .{ .task_id = id, .resource_id = action.resource_id, .disposition = action.disposition };
    };
    return null;
}

pub fn takeInputResourceAction(self: *Runtime, task_id: u64) ?struct { resource_id: u64, disposition: InputResourceDisposition } {
    const task = find(self, task_id) orelse return null;
    for (task.input_submissions.items) |*record| {
        if (record.state == .waiting or record.input != .multimodal) continue;
        for (record.input.multimodal.attachments) |*item| if (item.resource_id != 0) {
            const id = item.resource_id;
            item.resource_id = 0;
            return .{ .resource_id = id, .disposition = if (record.retry_payload) |retry| .{ .retain_for_retry = retry.attachments[0].resource_id } else .discard };
        };
    }
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.input != .multimodal) continue;
        for (run.input.multimodal.attachments) |*item| if (item.resource_id != 0) {
            const id = item.resource_id;
            item.resource_id = 0;
            return .{ .resource_id = id, .disposition = .keep_original };
        };
    };
    return null;
}

pub fn releaseSubmissionPayload(self: *Runtime, record: *InputSubmission) void {
    if (record.payload) |*payload| {
        std.debug.assert(payload.bytes.len <= self.pending_input_bytes);
        self.pending_input_bytes -= payload.bytes.len;
        payload.deinit(self.allocator);
        record.payload = null;
    }
}

pub fn retainRetryInput(self: *Runtime, record: *InputSubmission) void {
    // A recovery's own text says nothing without the turn it continues; it
    // is never resent as an ordinary message (#701).
    if (record.recovery != null) return;
    const original = record.payload orelse return;
    var input = original.input;
    var attachments: [agent.multimodal_input_limits.max_parts]task_state.MultimodalAttachment = undefined;
    if (input == .multimodal) {
        for (input.multimodal.attachments, attachments[0..input.multimodal.attachments.len]) |part, *target| {
            target.* = part;
            if (part.resource_id != 0) {
                target.bytes = &.{};
                target.reference = &.{};
            }
        }
        input.multimodal.attachments = attachments[0..input.multimodal.attachments.len];
    }
    const retry = task_state.OwnedRunInput.cloneSelected(self.allocator, input, retry_input_budget_bytes - self.retry_input_bytes, original.skill_selection) catch return;
    self.retry_input_bytes += retry.bytes.len;
    record.retry_payload = retry;
}

pub fn releaseRetryInput(self: *Runtime, task_id: u64, record: *InputSubmission, discard: ?ReleaseEffects) void {
    if (record.retry_payload) |*retry| {
        if (discard) |effects| if (effects.discard_retry_attachment_fn) |release| {
            for (retry.attachments) |part| if (part.resource_id != 0) release(effects.context, task_id, part.resource_id);
        };
        self.retry_input_bytes -= retry.bytes.len;
        retry.deinit(self.allocator);
        record.retry_payload = null;
    }
}

pub fn releaseUnsentInput(self: *Runtime, run: *task_state.RunRecord) void {
    if (run.unsent_input) |*payload| {
        self.pending_input_bytes -= payload.bytes.len;
        payload.deinit(self.allocator);
        run.unsent_input = null;
        run.noteProjectionChange();
    }
}

pub fn refusedRoot(self: *Runtime, task_id: u64, operation_id: []const u8) ?*task_state.RunRecord {
    const task = find(self, task_id) orelse return null;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        const root = run.submission orelse continue;
        if (run.retryableBudgetRefusal() and std.mem.eql(u8, root.operationId(), operation_id)) return run;
    };
    return null;
}

/// A message that never started and may be resent: one that failed, or one
/// the user stopped (#701 §3).
pub fn retrySubmission(self: *Runtime, task_id: u64, operation_id: []const u8) ?*InputSubmission {
    const task = find(self, task_id) orelse return null;
    for (task.input_submissions.items) |*record| {
        if ((record.state == .failed or record.state == .cancelled) and std.mem.eql(u8, record.submission.operationId(), operation_id)) return record;
    }
    return null;
}

/// What a delete command found (docs/renderer-bridge-contract.md).
pub const DeleteOutcome = enum { deleted, not_stopped, task_unavailable };

/// One the user stopped, or one given back because the conversation went on
/// elsewhere or its model was not taken: once the input has its text, its copy
/// here can go.
fn deletable(record: *const task_state.InputSubmission) bool {
    return switch (record.state) {
        .cancelled => true,
        .failed => switch (record.reason orelse return false) {
            .conversation_moved_on, .edit_continued_elsewhere, .model_not_changed, .edit_model_not_changed => true,
            else => false,
        },
        else => false,
    };
}

/// The user deletes a message they stopped before it started: it leaves the
/// record outright, with its kept copy (#701 §3). Only one that is `deletable`
/// can be: one that is still waiting is withdrawn, and one that ran is history.
pub fn deleteStoppedInput(self: *Runtime, task_id: u64, operation_id: []const u8, effects: ReleaseEffects) DeleteOutcome {
    const task = find(self, task_id) orelse return .task_unavailable;
    for (task.input_submissions.items, 0..) |record, index| {
        if (!deletable(&record) or !std.mem.eql(u8, record.submission.operationId(), operation_id)) continue;
        var removed = task.input_submissions.orderedRemove(index);
        invalidateSubmissionBoundary(task, removed.submission);
        self.releaseSubmissionPayload(&removed);
        self.releaseRetryInput(task_id, &removed, effects);
        deinitRunInput(self, effects, &removed.input);
        effects.releaseProjectionBytes(task_state.additional_input_projection_bytes);
        if (self.log_sink) |sink| sink.record(.info, .@"input.deleted", .{
            .task_id = task_id,
            .input_order = removed.submission.presentation_order,
            .origin = log.Origin.user,
        });
        return .deleted;
    }
    // One AgentCore found too long: the input has it now. The Run stays, and
    // says why.
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        const root = run.submission orelse continue;
        if (run.unsent_input == null or run.refusedInput() == null or !std.mem.eql(u8, root.operationId(), operation_id)) continue;
        self.releaseUnsentInput(run);
        return .deleted;
    };
    return .not_stopped;
}

pub fn inputRetryBlockedByClose(self: *const Runtime, task_id: u64) bool {
    const task = findConst(self, task_id) orelse return true;
    return switch (runtime.sessionState(task)) {
        // Taken, it waits like any message.
        .closing => task.runtime.close_overdue,
        .close_failed => true,
        .none, .live => false,
    };
}

pub fn finishRetrySubmission(self: *Runtime, task_id: u64, operation_id: []const u8, submission: Submission) void {
    if (self.retrySubmission(task_id, operation_id)) |record| {
        record.retried_as = submission;
        self.releaseRetryInput(task_id, record, null);
        return;
    }
    if (self.refusedRoot(task_id, operation_id)) |run| {
        run.resent_as = submission;
        self.releaseUnsentInput(run);
        return;
    }
    const record = self.retainedInputRecord(task_id, operation_id).?;
    record.retried_as = submission;
    self.releaseAdditionalRetryInput(record);
}

pub fn discardRetrySubmission(self: *Runtime, task_id: u64, operation_id: []const u8, effects: ReleaseEffects) bool {
    if (self.retrySubmission(task_id, operation_id)) |record| {
        if (record.retry_payload == null) return false;
        self.releaseRetryInput(task_id, record, effects);
        return true;
    }
    if (self.refusedRoot(task_id, operation_id)) |run| {
        if (run.unsent_input == null) return false;
        self.releaseUnsentInput(run);
        return true;
    }
    const record = self.retainedInputRecord(task_id, operation_id) orelse return false;
    if (record.retry_input == null) return false;
    self.releaseAdditionalRetryInput(record);
    return true;
}

/// Where a walk over the attachments kept for resends stands.
pub const RetryCursor = struct { slot: usize = 0, record: usize = 0, part: usize = 0 };
pub const RetryAttachment = struct { task_id: u64, resource_id: u64 };

/// The next attachment a failed message keeps for its resend.
pub fn nextRetryAttachment(self: *const Runtime, cursor: *RetryCursor) ?RetryAttachment {
    while (cursor.slot < self.tasks.len) : ({
        cursor.slot += 1;
        cursor.record = 0;
        cursor.part = 0;
    }) {
        const task = self.tasks[cursor.slot] orelse continue;
        while (cursor.record < task.input_submissions.items.len) : ({
            cursor.record += 1;
            cursor.part = 0;
        }) {
            const retry = task.input_submissions.items[cursor.record].retry_payload orelse continue;
            while (cursor.part < retry.attachments.len) {
                const part = retry.attachments[cursor.part];
                cursor.part += 1;
                if (part.resource_id != 0) return .{ .task_id = task.durable.id, .resource_id = part.resource_id };
            }
        }
    }
    return null;
}

/// Attachment no longer keeps one of a resend's originals: the resend
/// cannot be made, so its kept input goes.
pub fn dropRetryInput(self: *Runtime, task_id: u64, resource_id: u64, effects: ReleaseEffects) bool {
    const task = find(self, task_id) orelse return false;
    for (task.input_submissions.items) |*record| {
        const retry = record.retry_payload orelse continue;
        for (retry.attachments) |part| if (part.resource_id == resource_id) {
            self.releaseRetryInput(task_id, record, effects);
            return true;
        };
    }
    return false;
}

pub fn cancelWaitingInputsForShutdown(self: *Runtime) void {
    for (self.tasks) |entry| if (entry) |task| {
        _ = self.cancelWaitingInputs(task.durable.id, .shutting_down, .all);
    };
}

/// Which of the waiting batch a retirement leaves alone.
pub const WaitingInputScope = union(enum) {
    all,
    /// Edited messages waiting for their own rewind. One of them is the
    /// reason the Run that just ended was stopped, so it waits for its
    /// turn instead of failing with it.
    except_rewinds: *const task_state.RunRecord,
};

/// Freeze the current batch by changing its records, never a sticky Task flag.
pub fn cancelWaitingInputs(self: *Runtime, task_id: u64, reason: SendInputReason, scope: WaitingInputScope) bool {
    const task = find(self, task_id) orelse return false;
    var changed = goal.stop(self, task, goalStop(reason));
    task.skill_preparation = null;
    for (task.input_submissions.items) |*record| {
        switch (scope) {
            .all => {},
            .except_rewinds => if (record.edited_run_id != null) continue,
        }
        if (record.state != .waiting) continue;
        record.state = if (reason == .continuation_cancelled) .cancelled else .failed;
        record.reason = reason;
        record.delivery = .next_run;
        anchorAtTail(task, &record.submission);
        if (record.state == .failed) self.recordInputFailed(task_id, .{ .reason = reason }, switch (scope) {
            .all => null,
            .except_rewinds => |run| run,
        });
        // The Run before it ended badly: the message did not start on its
        // own, and one explicit resend is still the user's to make.
        if (reason == .previous_run_ended) self.retainRetryInput(record);
        self.releaseSubmissionPayload(record);
        changed = true;
    }
    return changed;
}

pub fn invalidateSubmissionBoundary(task: *task_state.Task, submission: Submission) void {
    if (submission.anchor_run_id) |id| if (task_state.findRun(task.durable.runs, id)) |run| {
        run.process_state_revision +%= 1;
        run.noteProjectionChange();
    };
}

/// Stop ends what the Task had waiting. Every waiting message stays in the
/// record as stopped, one by one, where the Conversation ends, and keeps a
/// copy for one explicit resend; none goes back to a draft
/// (docs/product-architecture.md §2.2, #701 §3).
pub fn stopInputs(self: *Runtime, task_id: u64) bool {
    const task = find(self, task_id) orelse return false;
    var changed = goal.stop(self, task, .paused);
    task.skill_preparation = null;
    for (task.input_submissions.items) |*record| {
        if (record.state != .waiting) continue;
        stopWaitingInput(self, record);
        anchorAtTail(task, &record.submission);
        changed = true;
    }
    const continuation_changed = self.cancelInputContinuation(task_id, null, .continuation_cancelled);
    if (task.runtime.active_operation == .run) {
        if (task_state.findRun(task.durable.runs, task.runtime.active_operation.run)) |run|
            run.input_stop_requested = true;
    }
    return changed or continuation_changed;
}

fn queuedIndexOf(task: *const task_state.Task, operation_id: []const u8) ?usize {
    for (task.input_submissions.items, 0..) |*record, index| {
        if (task_policy.inQueue(record) and record.input != .goal and std.mem.eql(u8, record.submission.operationId(), operation_id)) return index;
    }
    return null;
}

/// A message that waits, whatever for. One that replaces an earlier turn waits
/// like any other, though it stands in no queue (`task_policy.inQueue`).
fn waitingIndexOf(task: *const task_state.Task, operation_id: []const u8) ?usize {
    for (task.input_submissions.items, 0..) |*record, index| {
        if (record.state == .waiting and record.payload != null and std.mem.eql(u8, record.submission.operationId(), operation_id)) return index;
    }
    return null;
}

/// A queued message leaves the record entirely: it never ran, so nothing
/// about it stays in the Conversation, nor do its files.
fn removeQueuedInput(self: *Runtime, task_id: u64, index: usize, effects: ReleaseEffects) void {
    const task = find(self, task_id) orelse return;
    // Its preparation ticket, if it was the head, belongs to no one now.
    for (task.input_submissions.items, 0..) |record, position| if (record.state == .waiting and record.payload != null) {
        if (position == index) task.skill_preparation = null;
        break;
    };
    var record = task.input_submissions.orderedRemove(index);
    invalidateSubmissionBoundary(task, record.submission);
    self.releaseSubmissionPayload(&record);
    self.releaseRetryInput(task_id, &record, effects);
    if (effects.discard_input_attachment_fn) |discard| if (record.input == .multimodal) {
        for (record.input.multimodal.attachments) |item| if (item.resource_id != 0) discard(effects.context, task_id, item.resource_id);
    };
    deinitRunInput(self, effects, &record.input);
    effects.releaseProjectionBytes(task_state.additional_input_projection_bytes);
}

/// What an insert command found (docs/renderer-bridge-contract.md).
pub const InsertOutcome = union(enum) {
    accepted,
    blocked: task_state.InsertBlocker,
    task_unavailable,
};

/// The user asks for this queued message to join the Run in flight. Only
/// the intent is recorded here; the queue inserts it once the Run is
/// ready, in the same pass when it already is.
pub fn requestInsert(self: *Runtime, task_id: u64, operation_id: []const u8) InsertOutcome {
    const task = find(self, task_id) orelse return .task_unavailable;
    if (!acceptsOrdinaryInput(task)) return .task_unavailable;
    const index = queuedIndexOf(task, operation_id) orelse return .{ .blocked = .not_waiting };
    const record = &task.input_submissions.items[index];
    if (task_policy.insertBlocker(task, record)) |blocker| return .{ .blocked = blocker };
    const run_id = task.runtime.active_operation.run;
    if (record.delivery.insertsInto(run_id)) return .accepted;
    record.delivery = .{ .current_run = run_id };
    record.insert_notice = null;
    if (self.log_sink) |sink| sink.record(.info, .@"input.insert_requested", .{
        .task_id = task_id,
        .run_id = run_id,
        .input_order = record.submission.presentation_order,
        .origin = log.Origin.user,
    });
    return .accepted;
}

/// What asking for a queued message in place of the Run in flight found
/// (docs/renderer-bridge-contract.md).
pub const InterruptOutcome = union(enum) {
    accepted,
    blocked: task_state.InsertBlocker,
    /// The Run the user saw is not the one in flight any more: nothing is
    /// stopped in its place.
    run_changed,
    /// Nobody can tell yet whether the last change of the history was saved,
    /// and the message could not go before that: the Run goes on.
    history_unconfirmed,
    task_unavailable,
};

/// The user asks for this queued message to go next, in place of `run_id`,
/// the Run they saw in flight. That Run stops as Stop stops it; the message
/// goes to the front of the queue, and what else waits stays behind it in its
/// order. A stop that fails leaves the queue as it was. `history_unknown`:
/// nobody can tell whether the last change of the history was saved.
pub fn interruptWithInput(self: *Runtime, task_id: u64, run_id: u64, operation_id: []const u8, history_unknown: bool, effects: OperationEffects) ControlError!InterruptOutcome {
    const task = find(self, task_id) orelse return .task_unavailable;
    if (!acceptsOrdinaryInput(task)) return .task_unavailable;
    const index = queuedIndexOf(task, operation_id) orelse return .{ .blocked = .not_waiting };
    switch (task.runtime.active_operation) {
        .run => |id| if (id != run_id) return .run_changed,
        .none, .compact, .restore => return .run_changed,
    }
    if (task_policy.insertBlocker(task, &task.input_submissions.items[index])) |blocker| switch (blocker) {
        .not_waiting, .rewind, .no_run, .run_finishing, .run_stopping => return .{ .blocked = blocker },
        // These keep a message out of this Run, not from a Run of its own.
        .unsupported_input, .skill_run, .capacity_reached => {},
    };
    if (history_unknown) return .history_unconfirmed;
    _ = try self.cancelRun(task_id, run_id, .user_cancel, effects);
    // The user settled what this stop does to the queue: it goes on.
    task_state.findRun(task.durable.runs, run_id).?.input_stop_requested = true;
    if (self.log_sink) |sink| sink.record(.info, .@"input.interrupt_requested", .{
        .task_id = task_id,
        .run_id = run_id,
        .input_order = task.input_submissions.items[index].submission.presentation_order,
        .origin = log.Origin.user,
    });
    moveToQueueHead(task, index);
    return .accepted;
}

/// Puts a waiting message ahead of every other one that waits.
fn moveToQueueHead(task: *task_state.Task, index: usize) void {
    const items = task.input_submissions.items;
    const head = for (items, 0..) |record, position| {
        if (record.state == .waiting and record.payload != null) break position;
    } else return;
    if (head == index) return;
    // The preparation ticket was the previous head's.
    task.skill_preparation = null;
    std.mem.rotate(InputSubmission, items[head .. index + 1], index - head);
}

/// The Run an insert named will not take it: the message keeps its place
/// in the queue for a Run of its own. `notice` says why when the message
/// itself did not fit.
fn dropInsert(self: *Runtime, task_id: u64, index: usize, notice: ?task_state.InsertNotice) void {
    const record = pendingInput(self, task_id, index) orelse return;
    if (record.state != .waiting) return;
    record.delivery = .next_run;
    record.insert_notice = notice;
    // A size measured against that Run says nothing about the next one.
    record.size_limit = null;
}

/// What a stop of one waiting message found (docs/renderer-bridge-contract.md).
pub const StopInputOutcome = enum { stopped, not_waiting, task_unavailable };

/// The user stops one message, or takes it back to edit it (#701 §3), as long
/// as its Run has not begun: whether it was sent, replaces an earlier turn or
/// retries one, and whatever it waits for. A Session restored for it goes on:
/// whoever comes next needs it. The message does not leave the record: it
/// stops where the Conversation ends, as every message a Stop ends does, with
/// its copy for one resend while the shared budget has room. The Renderer
/// deletes it once it has the text elsewhere. Nothing is sent or dropped on
/// the way, and an answer that is lost is read back from this record by its
/// operation id.
pub fn stopQueuedInput(self: *Runtime, task_id: u64, operation_id: []const u8) StopInputOutcome {
    const task = find(self, task_id) orelse return .task_unavailable;
    const index = waitingIndexOf(task, operation_id) orelse return .not_waiting;
    // Its preparation ticket, if it was the head, belongs to no one now.
    for (task.input_submissions.items, 0..) |record, position| if (record.state == .waiting and record.payload != null) {
        if (position == index) task.skill_preparation = null;
        break;
    };
    const record = &task.input_submissions.items[index];
    // A round leaves nothing behind, and the user stopped what it was for.
    if (record.input == .goal) {
        _ = goal.stop(self, task, .paused);
        return .stopped;
    }
    stopWaitingInput(self, record);
    anchorAtTail(task, &record.submission);
    if (self.log_sink) |sink| sink.record(.info, .@"input.stopped", .{
        .task_id = task_id,
        .input_order = record.submission.presentation_order,
        .origin = log.Origin.user,
    });
    return .stopped;
}

/// What a withdraw command found (docs/renderer-bridge-contract.md).
pub const WithdrawOutcome = enum { withdrawn, not_waiting, starting, task_unavailable };

/// The user deletes a queued message. Only a message still in the queue
/// can be: once it started or joined a Run, Core has it and nothing can
/// take it back. An edit stops the message instead (`stopQueuedInput`).
pub fn withdrawInput(self: *Runtime, task_id: u64, operation_id: []const u8, effects: ReleaseEffects) WithdrawOutcome {
    const task = find(self, task_id) orelse return .task_unavailable;
    const index = queuedIndexOf(task, operation_id) orelse return .not_waiting;
    if (task_policy.queuedInputStarting(task, &task.input_submissions.items[index])) return .starting;
    const order = task.input_submissions.items[index].submission.presentation_order;
    removeQueuedInput(self, task_id, index, effects);
    if (self.log_sink) |sink| sink.record(.info, .@"input.withdrawn", .{
        .task_id = task_id,
        .input_order = order,
        .origin = log.Origin.user,
    });
    return .withdrawn;
}

/// The next presentation order after everything the Conversation shows
/// now, in the Task's clock and every Run's.
fn takeTailPresentationOrder(task: *task_state.Task) error{ProjectionCapacity}!u64 {
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        task.durable.next_presentation_order = @max(task.durable.next_presentation_order, run.next_activity_order);
    };
    return task.durable.takePresentationOrder();
}

/// A message that leaves the queue without a Run of its own is shown where
/// the Conversation ends at that moment, not where it was sent from.
fn anchorAtTail(task: *task_state.Task, submission: *Submission) void {
    var latest: ?*task_state.RunRecord = null;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (latest == null or run.id > latest.?.id) latest = run;
    };
    const order = if (latest) |run|
        takeRunPresentationOrder(task, run) catch return
    else
        task.durable.takePresentationOrder() catch return;
    invalidateSubmissionBoundary(task, submission.*);
    submission.anchor_run_id = if (latest) |run| run.id else null;
    submission.after_output_count = if (latest) |run| run.outputPartCount() else 0;
    submission.presentation_order = order;
    invalidateSubmissionBoundary(task, submission.*);
}

/// What an `admission_failed` was, for the log. The wire keeps that one
/// reason for refusals that have none of their own; the log names who
/// refused and how seriously. Null for a refusal no row names.
fn admissionFailedLog(cause: ?anyerror) ?struct { level: log.Level, origin: log.Origin } {
    const err = cause orelse return null;
    return switch (task_policy.admissionError(err)) {
        // A restore under way.
        error.RestoreBusy => .{ .level = .info, .origin = .internal },
        // The history store could not take the write, or its outcome is
        // not known yet.
        error.TaskPersistenceOutcomeUnknown, error.TaskPersistenceUnavailable => .{ .level = .warn, .origin = .environment },
        error.TaskPersistenceFailed => .{ .level = .@"error", .origin = .environment },
        error.RecoveryUnavailable => .{ .level = .warn, .origin = .unknown },
        else => null,
    };
}

pub fn inputFailureLevel(reason: SendInputReason, cause: ?anyerror) log.Level {
    if (cause) |err| if (err == error.OutOfMemory) return .@"error";
    if (reason == .admission_failed) if (admissionFailedLog(cause)) |entry| return entry.level;
    return switch (reason) {
        .admission_failed, .rewind_position_rejected, .rewind_failed, .session_close_failed, .session_poisoned, .schedule_failed, .checkpoint_failed => .@"error",
        .session_releasing, .binding_unavailable, .models_catalog_failed, .metask_connection_unavailable, .workspace_unavailable, .catalog_unavailable, .checkpoint_unavailable => .warn,
        .session_capacity, .binding_changed, .models_catalog_loading, .metask_authorization_recovering, .task_busy, .catalog_loading, .capacity_reached, .run_changed, .run_not_ready, .resource_limit => .info,
        .metask_authorization_required, .execution_rebind_required, .task_unavailable, .workspace_changed, .workspace_removing, .stale_catalog, .skill_not_found, .skill_unavailable, .invalid_skill_arguments, .missing_instruction, .unsupported_input, .unsupported_attachment, .shutting_down, .run_stopping, .too_late, .invalid_input, .checkpoint_budget_required, .continuation_cancelled, .approval_mode_change, .edit_and_rerun, .rewind_compacted, .combined_input_too_large, .previous_run_ended, .continue_unavailable, .conversation_moved_on, .edit_continued_elsewhere, .shared_conversation_unavailable, .model_not_changed, .edit_model_not_changed => .info,
    };
}

pub fn inputFailureOrigin(reason: SendInputReason, cause: ?anyerror) log.Origin {
    if (reason == .admission_failed) if (admissionFailedLog(cause)) |entry| return entry.origin;
    return switch (reason) {
        .session_releasing, .session_capacity, .session_close_failed, .session_poisoned, .binding_changed, .binding_unavailable, .models_catalog_loading, .metask_authorization_recovering, .task_busy, .catalog_loading, .capacity_reached, .run_changed, .run_not_ready, .resource_limit, .admission_failed, .rewind_position_rejected, .rewind_failed, .schedule_failed => .internal,
        .models_catalog_failed => .external_service,
        .workspace_unavailable, .metask_connection_unavailable, .shared_conversation_unavailable, .model_not_changed, .edit_model_not_changed => .environment,
        .catalog_unavailable, .checkpoint_unavailable, .checkpoint_failed => .unknown,
        .metask_authorization_required, .execution_rebind_required, .task_unavailable, .workspace_changed, .workspace_removing, .stale_catalog, .skill_not_found, .skill_unavailable, .invalid_skill_arguments, .missing_instruction, .unsupported_input, .unsupported_attachment, .shutting_down, .run_stopping, .too_late, .invalid_input, .checkpoint_budget_required, .continuation_cancelled, .approval_mode_change, .edit_and_rerun, .rewind_compacted, .combined_input_too_large, .continue_unavailable, .conversation_moved_on, .edit_continued_elsewhere => .user,
        // Follows the Run that ended; the Run's own record says why.
        .previous_run_ended => .internal,
    };
}

/// Logs when a waiting message starts to wait and when its reason
/// changes; the queue rechecks often, and a repeated reason is not news.
pub fn recordInputWaiting(self: *Runtime, task_id: u64, index: usize, reason: InputWaitReason) void {
    const record = pendingInput(self, task_id, index) orelse return;
    if (record.state != .waiting or record.waiting_reason == reason) return;
    record.waiting_reason = reason;
    if (self.log_sink) |sink| sink.record(.info, .@"input.waiting", .{
        .task_id = task_id,
        .input_order = record.submission.presentation_order,
        .reason = reason,
    });
}

pub fn keepInputWaiting(self: *Runtime, task_id: u64, index: usize, reason: InputWaitReason) bool {
    self.recordInputWaiting(task_id, index, reason);
    return false;
}

pub fn recordInputFailed(self: *Runtime, task_id: u64, failure: InputFailure, terminal_run: ?*const task_state.RunRecord) void {
    const sink = self.log_sink orelse return;
    const terminal = if (terminal_run) |run| run_logging.classify(run, task_state.productTerminalFacts(run).?, .live) else null;
    sink.record(if (terminal) |value| value.level else inputFailureLevel(failure.reason, failure.cause), .@"input.failed", .{
        .task_id = task_id,
        .run_id = if (terminal_run) |run| @as(?u64, run.id) else null,
        .reason = failure.reason,
        .blocking_task_id = failure.blocking_task_id,
        .origin = if (terminal) |value| value.origin else inputFailureOrigin(failure.reason, failure.cause),
    });
}

/// A message sent while a Run was answering that could not continue it.
/// The person sees the reason on the message; this is its one record,
/// with the error behind it.
pub fn recordContinuationFailed(self: *Runtime, task_id: u64, failure: InputFailure) void {
    const sink = self.log_sink orelse return;
    sink.record(inputFailureLevel(failure.reason, failure.cause), .@"input.failed", .{
        .task_id = task_id,
        .kind = InputFailureKind.additional,
        .reason = failure.reason,
        .@"error" = failure.cause,
        .blocking_task_id = failure.blocking_task_id,
        .origin = inputFailureOrigin(failure.reason, failure.cause),
    });
}

/// Which message an input.failed names: a queued one, or one sent to
/// continue the Run already answering.
const InputFailureKind = enum { additional };

/// What a goal stops for when a message, or its next round, could not go out.
fn goalStop(reason: SendInputReason) task_state.Goal.Stop {
    return switch (reason) {
        .continuation_cancelled, .conversation_moved_on, .edit_continued_elsewhere => .paused,
        else => .unfinished,
    };
}

pub fn failWaitingInput(self: *Runtime, task_id: u64, index: usize, failure: InputFailure) void {
    const reason = failure.reason;
    const blocking_task_id = failure.blocking_task_id;
    std.debug.assert((reason == .session_close_failed) == (blocking_task_id != null));
    std.debug.assert(blocking_task_id == null or blocking_task_id.? != 0);
    const record = pendingInput(self, task_id, index) orelse return;
    if (record.state != .waiting) return;
    const task = find(self, task_id).?;
    // Nothing of a round is kept to send again.
    if (record.input == .goal) {
        self.recordInputFailed(task_id, failure, null);
        _ = goal.stop(self, task, goalStop(reason));
        return;
    }
    defer _ = goal.stop(self, task, goalStop(reason));
    task.skill_preparation = null;
    record.state = .failed;
    self.input_failure_changed = true;
    record.reason = reason;
    if (reason == .edit_continued_elsewhere) task.shared_edit_returned = true;
    record.delivery = .next_run;
    anchorAtTail(task, &record.submission);
    record.blocking_task_id = blocking_task_id;
    self.recordInputFailed(task_id, failure, null);
    if (reason != .shutting_down and reason != .continuation_cancelled) self.retainRetryInput(record);
    self.releaseSubmissionPayload(record);
}

/// The model or the effort the user chose was not taken. What waits is given
/// back, all of it and in its order: it would go out with the model the user
/// meant to leave, and that may cost more. So is one the user asked to insert and
/// the Run in flight has not taken in: should that end before, it would begin a
/// Run of its own. While nobody can tell whether the choice was saved they wait
/// on.
pub fn returnInputsForModel(self: *Runtime, task_id: u64) void {
    const task = find(self, task_id) orelse return;
    if (task.model_intent_prepared) return;
    for (0..task.input_submissions.items.len) |index| {
        const edits = task.input_submissions.items[index].edited_run_id != null;
        failWaitingInput(self, task_id, index, .{ .reason = if (edits) .edit_model_not_changed else .model_not_changed });
    }
}

pub fn takeInputFailureChanges(self: *Runtime) bool {
    const changed = self.input_failure_changed;
    self.input_failure_changed = false;
    return changed;
}

/// Admission has already installed the real Run; only move correlation here.
pub fn finishWaitingInput(self: *Runtime, task_id: u64, index: usize, run_id: u64, input_id: ?u64, effects: ReleaseEffects) void {
    const task = find(self, task_id) orelse return;
    if (index >= task.input_submissions.items.len) return;
    const run = task_state.findRun(task.durable.runs, run_id) orelse return;
    const record = &task.input_submissions.items[index];
    if (input_id) |id| {
        for (run.additional_inputs) |*entry| if (entry.*) |*additional| {
            if (additional.id != id) continue;
            // Shown where it joined the Run, not where it was sent from.
            if (takeRunPresentationOrder(task, run)) |order| {
                invalidateSubmissionBoundary(task, record.submission);
                record.submission.anchor_run_id = run_id;
                record.submission.after_output_count = additional.after_output_count;
                record.submission.presentation_order = order;
            } else |_| {}
            additional.submission = record.submission;
        };
    } else {
        goal.begun(self, task, run_id, record);
        invalidateSubmissionBoundary(task, record.submission);
        // A queued message opens its own Run and is shown at its start.
        // An edited message keeps the place of the turn it replaces.
        if (record.edited_run_id == null) {
            if (takeTailPresentationOrder(task)) |order| {
                record.submission.anchor_run_id = null;
                record.submission.after_output_count = 0;
                record.submission.presentation_order = order;
            } else |_| {}
        }
        run.submission = record.submission;
        // Messages accepted before the first Run existed keep their
        // relative position after this root and before its first output.
        // Earlier failed/cancelled records stay before this root.
        for (task.input_submissions.items[index + 1 ..]) |*later| {
            if (later.submission.anchor_run_id == null) {
                later.submission.anchor_run_id = run_id;
                later.submission.after_output_count = 0;
                invalidateSubmissionBoundary(task, later.submission);
            }
        }
    }
    // A continuation keeps no copy to resend: its own text says nothing
    // without the turn it continues, and that turn is offered again in its
    // place (#701, `task_policy.recoveryTarget`).
    if (input_id == null and record.recovery == null and record.input != .goal and run.durable_budget != null and (!run.event_stream_finalized or run.retryableBudgetRefusal() or task_policy.returnedInput(task, run) != null)) {
        run.unsent_input = record.payload;
        record.payload = null;
        // Task history now owns these files. A resend uses the very same
        // reference and snapshot without transferring the files again.
        if (run.unsent_input) |*owned| for (owned.attachments) |*part| {
            part.resource_id = 0;
        };
    }
    self.releaseSubmissionPayload(record);
    // A round reserved nothing: it has no text to show.
    if (input_id == null and record.input != .goal) effects.releaseProjectionBytes(task_state.additional_input_projection_bytes);
    deinitRunInput(self, effects, &record.input);
    _ = task.input_submissions.orderedRemove(index);
}

/// Eligibility never depends on checkpoint storage health.
pub fn beginSendInputOperation(self: *Runtime, task_id: u64, operation_id: []const u8) RunError!*task_state.SendInputResult {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (operation_id.len == 0 or operation_id.len > 64) return error.InvalidInput;
    task.send_input_result = .{ .task_id = task_id, .operation_id_len = @intCast(operation_id.len) };
    const result = &task.send_input_result.?;
    @memcpy(result.operation_id[0..operation_id.len], operation_id);
    return result;
}

/// Immediately targets this Run. Safe history is reserved before the SDK
/// effect; neither a rejection nor an uncertain result can schedule work.
pub fn submitInput(self: *Runtime, task_id: u64, binding_epoch: u64, run_id: u64, text: []const u8, effects: OperationEffects) RunError!void {
    return self.submitInputImpl(task_id, binding_epoch, run_id, .{ .text = text }, effects, null);
}

pub fn submitWaitingInput(self: *Runtime, task_id: u64, index: usize, run_id: u64, effects: OperationEffects) RunError!SendInputResult {
    const task = find(self, task_id) orelse return error.UnknownTask;
    const record = pendingInput(self, task_id, index) orelse return error.InvalidInput;
    const input = (record.payload orelse return error.InvalidInput).input;
    if ((input != .text and input != .quoted) or record.state != .waiting) return error.UnsupportedInput;
    _ = try self.beginSendInputOperation(task_id, record.submission.operationId());
    self.submitInputImpl(task_id, task.durable.binding_epoch, run_id, input, effects, index) catch |err| return err;
    const result = task.send_input_result.?;
    switch (result.outcome) {
        .submitted, .unknown => self.finishWaitingInput(task_id, index, run_id, result.input_id, effects.release),
        .rejected => switch (result.reason orelse .invalid_input) {
            .run_changed, .run_not_ready, .task_busy => {},
            // This Run takes no more input; the message keeps its place in
            // the queue for a Run of its own.
            .run_stopping, .too_late => dropInsert(self, task_id, index, null),
            // It does not fit this Run, and the queue row says why.
            .combined_input_too_large => dropInsert(self, task_id, index, .combined_input_too_large),
            .checkpoint_budget_required => dropInsert(self, task_id, index, .checkpoint_budget_required),
            .resource_limit => dropInsert(self, task_id, index, .resource_limit),
            else => |reason| self.failWaitingInput(task_id, index, .{ .reason = reason }),
        },
        .started => unreachable,
    }
    return result;
}

/// `input` is a `text` or `quoted` message; Core takes it as one text.
pub fn submitInputImpl(self: *Runtime, task_id: u64, binding_epoch: u64, run_id: u64, input: RunInput, effects: OperationEffects, queued_index: ?usize) RunError!void {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (task.durable.binding_epoch != binding_epoch) return error.BindingEpochMismatch;
    if (inputContinuation(self, task_id) != null) return error.TaskBusy;
    if (task.read_only_history != null or task.durable.archived or task.runtime.close_requested or task.deletion != .idle) return error.TaskClosing;
    if (task.approval_change) |change| {
        if (change.phase == .recovering or change.phase == .outcome_unknown) return error.TaskBusy;
    }
    switch (task.runtime.active_operation) {
        .run => |id| if (id != run_id) return error.RunChanged,
        else => return error.RunChanged,
    }
    const run = task_state.findRun(task.durable.runs, run_id) orelse return error.RunChanged;
    if (run.input == .skill) return error.UnsupportedInput;
    if (task.runtime.cancel_requested or run.pending_termination.load(.acquire) != .none) return error.RunStopping;
    if (task_state.terminalPayload(run) != null) return error.RunChanged;
    if (run.agent_handoff.load(.acquire) != .running) return error.RunNotReady;
    var lease = run.execution.?.run_control.tryAcquireLease() orelse return error.RunNotReady;
    defer lease.deinit();
    // As above: a Run whose readiness cannot be observed is not ready.
    const observation = lease.inputObservation() orelse return error.RunNotReady;
    if (!observation.ready) return error.RunNotReady;
    const own_text = if (input == .quoted) input.quoted[0].text else input.text;
    if (!std.unicode.utf8ValidateSlice(own_text) or std.mem.trim(u8, own_text, " \t\r\n").len == 0) return error.MissingInstruction;
    const rendered: ?[]u8 = if (input == .quoted) try task_state.quote.render(self.allocator, input.quoted) else null;
    defer if (rendered) |value| {
        std.crypto.secureZero(u8, value);
        self.allocator.free(value);
    };
    const text = rendered orelse own_text;
    const submitted = (run.host_input_bytes orelse 0) +| run.accepted_additional_bytes +| text.len;
    if (run.durable_budget) |budget| if (submitted > budget.input_cap_bytes) {
        task.send_input_result.?.reason = .combined_input_too_large;
        if (queued_index) |index| task.input_submissions.items[index].size_limit = .{ .measured = submitted, .limit = budget.input_cap_bytes };
        if (self.log_sink) |logger| logger.record(.info, .@"run.budget_limit", .{ .task_id = task_id, .run_id = run_id, .stage = .additional_input, .host_input_bytes = submitted, .input_cap_bytes = budget.input_cap_bytes, .cause = .combined_input_too_large });
        return;
    };
    if (text.len > effects.limits.max_user_message_bytes) return error.ProjectionCapacity;
    if (run.next_input_id == std.math.maxInt(u64)) return error.ProjectionCapacity;
    var slot: ?usize = null;
    for (run.additional_inputs, 0..) |entry, i| if (entry == null) {
        slot = i;
        break;
    };
    const index = slot orelse return error.ProjectionCapacity;
    if (queued_index == null and text.len > agent.max_submitted_input_bytes - self.pending_input_bytes)
        return error.ProjectionCapacity;
    const raw = if (queued_index) |queued| task.input_submissions.items[queued].payload.? else try task_state.OwnedRunInput.clone(self.allocator, input, agent.max_submitted_input_bytes - self.pending_input_bytes);
    if (queued_index == null) self.pending_input_bytes += raw.bytes.len;
    var raw_owned = queued_index == null;
    defer if (raw_owned) self.releaseInputPayload(raw);
    if (queued_index == null) try effects.text.reserveBytes(task_state.additional_input_projection_bytes);
    errdefer if (queued_index == null) effects.text.releaseBytes(task_state.additional_input_projection_bytes);
    // Only a queued message quotes; its safe projection moves as it is.
    const projected: ProjectedText = if (queued_index) |queued| .{
        .value = task.input_submissions.items[queued].input.text.value,
        .redacted = task.input_submissions.items[queued].input.text.redacted,
        .truncated = false,
    } else try effects.text.project(text, effects.limits.max_user_message_bytes, run.redactionSecrets(), 0);
    const result = &task.send_input_result.?;
    const id = run.next_input_id;
    run.next_input_id += 1;
    var record: task_state.AdditionalInput = .{
        .id = id,
        .after_output_count = run.outputPartCount(),
        .operation_id_len = result.operation_id_len,
        .text = projected.value,
        .quotes = if (queued_index) |queued| task.input_submissions.items[queued].input.text.quotes else &.{},
        .redacted = projected.redacted,
        .raw_input = raw,
    };
    @memcpy(record.operation_id[0..record.operation_id_len], result.operationId());
    run.additional_inputs[index] = record;
    run.input_continuation_binding_epoch = binding_epoch;
    result.run_id = run_id;
    switch (lease.submitInput(id, text)) {
        .accepted => |sequence| {
            self.noteSearchChange();
            run.noteProjectionChange();
            raw_owned = false;
            if (queued_index) |queued| self.transferQueuedInput(task, queued);
            run.accepted_additional_bytes += text.len;
            run.additional_inputs[index].?.sequence = sequence;
            run.input_continuation_cancelled = false;
            run.input_continuation_failure = null;
            result.outcome = .submitted;
            result.input_id = id;
            result.sequence = sequence;
        },
        .unknown => {
            self.noteSearchChange();
            run.noteProjectionChange();
            raw_owned = false;
            if (queued_index) |queued| self.transferQueuedInput(task, queued);
            run.additional_inputs[index].?.state = .unknown;
            result.outcome = .unknown;
            result.input_id = id;
        },
        .rejected => |reason| {
            if (queued_index == null) {
                effects.text.discardCandidate(projected.value);
                effects.text.releaseBytes(task_state.additional_input_projection_bytes);
            }
            run.additional_inputs[index] = null;
            if (reason == .checkpoint_budget_required) if (self.log_sink) |logger| logger.record(.info, .@"run.budget_limit", .{ .task_id = task_id, .run_id = run_id, .stage = .additional_input, .host_input_bytes = submitted, .status = reason });
            result.reason = switch (reason) {
                .stale_run => .run_changed,
                .not_ready => .run_not_ready,
                .stopping => .run_stopping,
                .unsupported_input => .unsupported_input,
                .invalid_input => .invalid_input,
                .resource_limit => .resource_limit,
                .checkpoint_budget_required => .checkpoint_budget_required,
                .too_late => .too_late,
                .unavailable => .binding_unavailable,
            };
            result.run_id = null;
        },
    }
}

pub fn transferQueuedInput(_: *Runtime, task: *task_state.Task, index: usize) void {
    const record = &task.input_submissions.items[index];
    std.debug.assert(record.payload.?.input == .text or record.payload.?.input == .quoted);
    // The Run now owns the exact message, its safe projection and charge.
    record.payload = null;
    record.input = .{ .text = .{ .value = &.{} } };
}

pub fn releaseInputPayload(self: *Runtime, raw: task_state.OwnedRunInput) void {
    std.debug.assert(self.pending_input_bytes >= raw.bytes.len);
    self.pending_input_bytes -= raw.bytes.len;
    var owned = raw;
    owned.deinit(self.allocator);
}

pub fn discardInputPayloads(self: *Runtime, run: *task_state.RunRecord) void {
    for (run.additional_inputs) |*entry| if (entry.*) |*record| {
        if (record.raw_input) |raw| self.releaseInputPayload(raw);
        record.raw_input = null;
    };
}

pub fn hasInputContinuation(self: *const Runtime, task_id: u64) bool {
    const task = findConst(self, task_id) orelse return false;
    return inputContinuationSlot(task) != null;
}

pub fn inputContinuation(self: *Runtime, task_id: u64) ?*task_state.RunRecord {
    const task = find(self, task_id) orelse return null;
    const slot = inputContinuationSlot(task) orelse return null;
    return &task.durable.runs[slot].?;
}

pub const ScheduleConfirmation = enum { confirmed, pending, failed };

/// The Tasks with a continuation pending, and of those the ones a
/// scheduled occurrence holds back (`gated`).
pub const ContinuationIterator = struct {
    runtime: *Runtime,
    gated: bool,
    slot: usize = 0,

    pub fn next(self: *ContinuationIterator) ?u64 {
        while (self.slot < self.runtime.tasks.len) {
            const entry = self.runtime.tasks[self.slot];
            self.slot += 1;
            const task = entry orelse continue;
            const source = inputContinuation(self.runtime, task.durable.id) orelse continue;
            if (self.gated and !source.input_continuation_schedule_gate) continue;
            return task.durable.id;
        }
        return null;
    }
};

/// A scheduled occurrence still owns this Task's submission: its
/// continuation waits for Schedule's confirmation.
pub fn gateScheduledContinuation(self: *Runtime, task_id: u64) void {
    const source = inputContinuation(self, task_id) orelse return;
    source.input_continuation_schedule_gate = true;
}

/// What Schedule confirmed for a gated continuation.
pub fn settleScheduledContinuation(self: *Runtime, task_id: u64, confirmation: ScheduleConfirmation) bool {
    const source = inputContinuation(self, task_id) orelse return false;
    if (!source.input_continuation_schedule_gate) return false;
    switch (confirmation) {
        .confirmed => source.input_continuation_schedule_gate = false,
        .pending => {},
        .failed => return self.cancelInputContinuation(task_id, source.id, .schedule_failed),
    }
    return false;
}

/// The single executor for a declared impact. Operations that disturb work
/// in progress call this instead of deciding inline what they may destroy.
pub fn applyMutationImpact(self: *Runtime, task_id: u64, mutation: task_policy.TaskMutation) void {
    switch (task_policy.mutationImpact(mutation).queued_input) {
        .held, .unaffected => {},
        .resendable => |reason| _ = self.retainInputContinuationForResend(task_id, reason),
    }
}

/// Retire the queued batch but hand its text to one explicit resend instead
/// of destroying it. Bytes move into the shared resend budget; the text is
/// never copied, and a batch that does not fit is released as before.
pub fn retainInputContinuationForResend(self: *Runtime, task_id: u64, reason: SendInputReason) bool {
    const task = find(self, task_id) orelse return false;
    var changed = false;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        var has_payload = false;
        for (run.additional_inputs) |input| if (input) |record| {
            has_payload = has_payload or record.raw_input != null;
        };
        if (!run.input_continuation_pending and !has_payload) continue;
        run.noteProjectionChange();
        run.input_continuation_cancelled = true;
        run.input_continuation_pending = false;
        run.input_continuation_failure = reason;
        for (run.additional_inputs) |*input| if (input.*) |*record| {
            const raw = record.raw_input orelse continue;
            record.continuation_cancel_reason = reason;
            record.raw_input = null;
            if (self.moveIntoRetryBudget(raw.bytes.len)) record.retry_input = raw else self.releaseInputPayload(raw);
        };
        changed = true;
    };
    if (changed) task.skill_preparation = null;
    return changed;
}

pub fn moveIntoRetryBudget(self: *Runtime, len: usize) bool {
    if (len > retry_input_budget_bytes - self.retry_input_bytes) return false;
    std.debug.assert(self.pending_input_bytes >= len);
    self.pending_input_bytes -= len;
    self.retry_input_bytes += len;
    return true;
}

pub fn releaseAdditionalRetryInput(self: *Runtime, record: *task_state.AdditionalInput) void {
    const raw = if (record.retry_input) |*value| value else return;
    std.debug.assert(self.retry_input_bytes >= raw.bytes.len);
    self.retry_input_bytes -= raw.bytes.len;
    raw.deinit(self.allocator);
    record.retry_input = null;
}

/// A message a mutation retired and kept for one explicit resend. `input` is
/// null once the resend has been accepted; `retried_as` then identifies it.
pub const RetainedInput = struct { input: ?RunInput, retried_as: ?Submission };

pub fn retainedInputForRetry(self: *Runtime, task_id: u64, operation_id: []const u8) ?RetainedInput {
    const record = self.retainedInputRecord(task_id, operation_id) orelse return null;
    return .{ .input = if (record.retry_input) |kept| kept.input else null, .retried_as = record.retried_as };
}

/// An accepted resend keeps the record reachable, so a repeated command
/// answers with the submission it already produced.
pub fn retainedInputRecord(self: *Runtime, task_id: u64, operation_id: []const u8) ?*task_state.AdditionalInput {
    const task = find(self, task_id) orelse return null;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        for (run.additional_inputs) |*input| if (input.*) |*record| {
            if (record.retry_input == null and record.retried_as == null) continue;
            if (std.mem.eql(u8, record.operationId(), operation_id)) return record;
        };
    };
    return null;
}

pub fn cancelInputContinuation(self: *Runtime, task_id: u64, source_id: ?u64, reason: SendInputReason) bool {
    const task = find(self, task_id) orelse return false;
    var changed = false;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (source_id) |id| if (run.id != id) continue;
        var has_payload = false;
        for (run.additional_inputs) |input| if (input) |record| {
            has_payload = has_payload or record.raw_input != null;
        };
        if (!run.input_continuation_pending and !has_payload) continue;
        run.noteProjectionChange();
        run.input_continuation_cancelled = true;
        run.input_continuation_pending = false;
        run.input_continuation_failure = reason;
        for (run.additional_inputs) |*input| if (input.*) |*record| {
            if (record.raw_input != null) record.continuation_cancel_reason = reason;
        };
        self.discardInputPayloads(run);
        changed = true;
    };
    if (changed) task.skill_preparation = null;
    return changed;
}

/// The next Run's input for what this one did not adopt: one text, or, once a
/// message quotes something, each message with its own quotes. Core reads
/// both as one text of at most `max` bytes.
pub fn mergeInputContinuation(self: *Runtime, run: *task_state.RunRecord, max: usize) (std.mem.Allocator.Error || error{ InputContinuationTooLarge, MissingInputPayload })!task_state.OwnedRunInput {
    var storage: [agent.max_submitted_inputs]task_state.quote.Message = undefined;
    var count: usize = 0;
    var quoted = false;
    for (run.additional_inputs) |*entry| if (entry.*) |*record| {
        if (record.state != .unadopted or record.continuation_cancel_reason != null) continue;
        const raw = if (record.raw_input) |*value| value else return error.MissingInputPayload;
        storage[count] = switch (raw.input) {
            .text => |text| .{ .text = text, .quotes = &.{} },
            .quoted => |messages| messages[0],
            .skill, .multimodal, .retry, .goal => unreachable,
        };
        quoted = quoted or storage[count].quotes.len != 0;
        count += 1;
    };
    if (count == 0) return error.MissingInputPayload;
    const messages = storage[0..count];
    if (quoted) {
        if (task_state.quote.renderedLen(messages) > max) return error.InputContinuationTooLarge;
        return task_state.OwnedRunInput.clone(self.allocator, .{ .quoted = messages }, std.math.maxInt(usize)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ProjectionCapacity => return error.InputContinuationTooLarge,
        };
    }
    var size: usize = 2 * (count - 1);
    for (messages) |message| size +|= message.text.len;
    if (size > max) return error.InputContinuationTooLarge;
    const merged = try self.allocator.alloc(u8, size);
    var offset: usize = 0;
    for (messages) |message| {
        if (offset != 0) {
            @memcpy(merged[offset..][0..2], "\n\n");
            offset += 2;
        }
        @memcpy(merged[offset..][0..message.text.len], message.text);
        offset += message.text.len;
    }
    return .{ .input = .{ .text = merged }, .bytes = merged };
}

pub fn inspectInputContinuation(self: *Runtime, task_id: u64) union(enum) {
    wait,
    ended,
    ready: struct { source_id: u64, binding_epoch: u64 },
} {
    const task = find(self, task_id) orelse return .wait;
    const source = inputContinuation(self, task_id) orelse return .wait;
    if (task.runtime.worker_leases.hasLive() or !source.event_stream_finalized or source.input_continuation_schedule_gate) return .wait;
    switch (source.checkpoint.state.load(.acquire)) {
        .exporting, .candidate_ready, .failure_ready => return .wait,
        .settled => if (source.coverage != .covered) {
            _ = self.cancelInputContinuation(task_id, source.id, .checkpoint_failed);
            return .ended;
        },
        .none => {},
    }
    if (source.input_continuation_binding_epoch != task.durable.binding_epoch) {
        _ = self.cancelInputContinuation(task_id, source.id, .binding_changed);
        return .ended;
    }
    return .{ .ready = .{ .source_id = source.id, .binding_epoch = source.input_continuation_binding_epoch } };
}

pub fn prepareInputContinuation(self: *Runtime, task_id: u64, max_bytes: usize) union(enum) {
    wait,
    ended,
    ready: struct { source_id: u64, binding_epoch: u64, input: task_state.OwnedRunInput },
} {
    const ready = switch (inspectInputContinuation(self, task_id)) {
        .wait => return .wait,
        .ended => return .ended,
        .ready => |value| value,
    };
    const task = find(self, task_id).?;
    const source = task_state.findRun(task.durable.runs, ready.source_id).?;
    source.noteProjectionChange();
    source.input_continuation_pending = false;
    source.input_continuation_attempted = true;
    const input = self.mergeInputContinuation(source, max_bytes) catch |err| {
        task.skill_preparation = null;
        // Together they are too long; each still sends on its own.
        if (err == error.InputContinuationTooLarge) {
            _ = self.retainInputContinuationForResend(task_id, .combined_input_too_large);
        } else {
            source.input_continuation_failure = .resource_limit;
            self.discardInputPayloads(source);
        }
        return .ended;
    };
    return .{ .ready = .{ .source_id = source.id, .binding_epoch = source.input_continuation_binding_epoch, .input = input } };
}

pub fn finishInputContinuation(self: *Runtime, task_id: u64, source_id: u64, reason: ?SendInputReason) void {
    const task = find(self, task_id) orelse return;
    const source = task_state.findRun(task.durable.runs, source_id) orelse return;
    source.noteProjectionChange();
    if (reason) |failure| source.input_continuation_failure = failure;
    self.discardInputPayloads(source);
}

pub fn markInputTransferred(self: *Runtime, task_id: u64, source_id: u64, target_id: ?u64) void {
    const task = find(self, task_id) orelse unreachable;
    const run = task_state.findRun(task.durable.runs, source_id) orelse unreachable;
    run.noteProjectionChange();
    for (run.additional_inputs) |*entry| if (entry.*) |*record| {
        if (record.state != .unadopted and record.state != .transferred) continue;
        if (record.continuation_cancel_reason != null) continue;
        record.state = if (target_id != null) .transferred else .unadopted;
        record.transferred_to_run_id = target_id;
    };
}

// ---------------------------------------------------------------- commands

/// Which command a message came in through, as `input.rejected` logs it.
pub const InputCommand = enum { send, edit, retry, office_continue, recover };

fn logInputRejected(self: *Runtime, task_id: u64, action: InputCommand, reason: SendInputReason, cause: ?anyerror) void {
    const sink = self.log_sink orelse return;
    sink.record(inputFailureLevel(reason, cause), .@"input.rejected", .{ .task_id = task_id, .action = action, .reason = reason, .origin = inputFailureOrigin(reason, cause) });
}

/// A command refused before acceptance: the reason it reports is Task's,
/// from what refused it.
pub fn rejectInput(self: *Runtime, task_id: u64, action: InputCommand, result: *task_state.InputAcceptance, cause: anyerror) void {
    const reason = task_policy.refusalReason(task_policy.admissionError(cause));
    result.reason = reason;
    logInputRejected(self, task_id, action, reason, cause);
}

/// A command that failed outright, without a result.
pub fn noteInputRejected(self: *Runtime, task_id: u64, action: InputCommand, cause: anyerror) void {
    logInputRejected(self, task_id, action, task_policy.refusalReason(task_policy.admissionError(cause)), cause);
}

pub const RetryPlan = union(enum) {
    /// The result says it all: the earlier resend, or why there is none.
    answered,
    /// Resend through acceptance what was kept for it: history's own input,
    /// or the retained input the command stages again.
    resend: union(enum) { history: RunInput, retained: RunInput },
};

/// Which kept input an explicit resend takes, and whether it may now
/// (docs/product-architecture.md §2.2). A repeated
/// command answers with the submission it already produced.
pub fn planRetry(self: *Runtime, task_id: u64, original: []const u8, facts: *const protocol.TaskFacts, result: *task_state.InputAcceptance) RetryPlan {
    var retried_as: ?Submission = null;
    var retained: ?RunInput = null;
    var history: ?RunInput = null;
    if (retrySubmission(self, task_id, original)) |record| {
        retried_as = record.retried_as;
        if (record.retry_payload) |payload| {
            retained = payload.input;
            if (payload.input == .multimodal and payload.input.multimodal.attachments[0].resource_id == 0) history = payload.input;
        }
    } else if (refusedRoot(self, task_id, original)) |run| {
        retried_as = run.resent_as;
        if (run.unsent_input) |owned| history = owned.input;
    } else if (retainedInputForRetry(self, task_id, original)) |kept| {
        // A batch a Task mutation retired resends through the same surface.
        retried_as = kept.retried_as;
        retained = kept.input;
    } else return refuseRetry(self, task_id, result, .invalid_input);
    if (retried_as) |existing| {
        result.operation_id = existing.operation_id;
        result.operation_id_len = existing.operation_id_len;
        result.reason = null;
        result.outcome = .accepted;
        return .answered;
    }
    if (retained == null and history == null) return refuseRetry(self, task_id, result, .invalid_input);
    if (inputRetryBlockedByClose(self, task_id)) return refuseRetry(self, task_id, result, .session_releasing);
    // A resend waits on a loading catalog or a renewal like any message.
    if (findConst(self, task_id)) |task| if (runtime.metaskInput(task, facts.authority).blocker) |reason|
        if (reason != .models_catalog_loading and reason != .metask_authorization_recovering)
            return refuseRetry(self, task_id, result, reason);
    return .{ .resend = if (history) |input| .{ .history = input } else .{ .retained = retained.? } };
}

/// What a recovery command found (#701 §2): the continuation it asked for
/// already exists, or the one it was accepted as now.
pub const RecoveryReceipt = union(enum) {
    /// An earlier command already continued this turn: its submission, still
    /// waiting or already the Run it started.
    existing: Submission,
    accepted: Submission,
};

/// The user asked to retry or continue the ended turn of `source_run_id`,
/// the Run whose card offered it. The decision is made again here, on the
/// Task as it is now and on the facts Control read for it
/// (`task_policy.recoveryDecision`); one that no longer offers what the user
/// pressed refuses the command, and the card shows what is offered now. The
/// turn taken up is that Run's own, or, for a recovery Core never took in,
/// the turn it stands for (`task_policy.recoveryTarget`). One turn is taken
/// up at most once at a time, whichever way: a waiting recovery of it, or a
/// Run recovering it that Core took in or still holds, answers a repeated
/// command with its own submission and refuses the other one. A continue's
/// message is taken as an ordinary input, and a lost turn's account goes
/// with it when its Run is prepared.
pub fn receiveRecovery(self: *Runtime, task_id: u64, operation_id: []const u8, source_run_id: u64, request: task_state.RecoveryRequest, facts: task_policy.RecoveryFacts, effects: OperationEffects) RunError!RecoveryReceipt {
    const task = find(self, task_id) orelse return error.UnknownTask;
    const named = task_state.findRunConst(task.durable.runs, source_run_id) orelse return error.RunRecoveryUnavailable;
    const target = task_policy.recoveryTarget(task, named) orelse return error.RunRecoveryUnavailable;
    for (task.input_submissions.items) |record| if (record.recovery) |recovery| {
        if (recovery.source_run_id != target.id or record.state != .waiting) continue;
        if ((record.input == .retry) != (request == .retry)) return error.RunRecoveryUnavailable;
        return .{ .existing = record.submission };
    };
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.recovery_source_run_id != target.id) continue;
        // One Core never took in stands for the turn again.
        if (task_state.terminalPayload(run) != null and !task_policy.turnTakenIn(run)) continue;
        if ((run.input == .retry) != (request == .retry)) return error.RunRecoveryUnavailable;
        if (run.submission) |submission| return .{ .existing = submission };
    };
    const offered = task_policy.recoveryDecision(task, named, facts);
    const input: RunInput, const with_note = switch (request) {
        .retry => switch (offered) {
            .retry => .{ .retry, false },
            .none, .@"continue", .blocked => return error.RunRecoveryUnavailable,
        },
        .@"continue" => |text| switch (offered) {
            .@"continue" => |kind| .{ .{ .text = text }, kind == .note },
            .none, .retry, .blocked => return error.RunRecoveryUnavailable,
        },
    };
    const target_id = target.id;
    const submission = try self.receiveInput(task_id, operation_id, input, effects);
    const record = &task.input_submissions.items[task.input_submissions.items.len - 1];
    std.debug.assert(std.mem.eql(u8, record.submission.operationId(), submission.operationId()));
    record.recovery = .{ .source_run_id = target_id, .with_note = with_note };
    // The offers change now; a reader holding them reads again.
    if (task_state.findRun(task.durable.runs, source_run_id)) |run| run.noteProjectionChange();
    if (task_state.findRun(task.durable.runs, target_id)) |run| run.noteProjectionChange();
    return .{ .accepted = submission };
}

fn refuseRetry(self: *Runtime, task_id: u64, result: *task_state.InputAcceptance, reason: SendInputReason) RetryPlan {
    result.reason = reason;
    logInputRejected(self, task_id, .retry, reason, null);
    return .answered;
}
