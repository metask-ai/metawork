//! How a Task's Run or compaction is prepared, reserved and started
//! (docs/product-architecture.md §2.2): the input it compiles,
//! the budget it checks and the record it reserves.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const log = @import("metawork_log_contract");
const models_contract = @import("metawork_product_models_contract");
const product_skill = @import("metawork_product_skill");
const task_state = @import("product_task_state");
const task_policy = @import("product_task_policy");
const task_execution = @import("product_task_execution");
const task_agent_session = @import("product_task_agent_session");
const holding = @import("holding.zig");
const input_queue = @import("input_queue.zig");
const model_binding = @import("model_binding.zig");
const recovery_runtime = @import("recovery_runtime.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const product_instructions = runtime.product_instructions;
const CompactError = runtime.CompactError;
const OperationEffects = runtime.OperationEffects;
const OperationLimits = runtime.OperationLimits;
const PreparedCompact = runtime.PreparedCompact;
const PreparedRun = runtime.PreparedRun;
const ReleaseEffects = runtime.ReleaseEffects;
const RunError = runtime.RunError;
const RunInput = runtime.RunInput;
const SkillReference = runtime.SkillReference;
const TextProjection = runtime.TextProjection;
const WorkspaceOrderEffect = runtime.WorkspaceOrderEffect;
const captureTrackedOutputs = runtime.captureTrackedOutputs;
const checkpointMutationPending = runtime.checkpointMutationPending;
const deinitCompact = runtime.deinitCompact;
const deinitRun = runtime.deinitRun;
const deinitRunInput = runtime.deinitRunInput;
const ensureUiHistory = runtime.ensureUiHistory;
const hasWaitingInputs = runtime.hasWaitingInputs;
const taskExecutionInput = runtime.taskExecutionInput;
const find = runtime.findTask;
const compactAdmission = Runtime.compactAdmission;
const pendingInput = input_queue.pendingInput;
const inputContinuation = input_queue.inputContinuation;

pub fn startRun(
    self: *Runtime,
    task_id: u64,
    expected_binding_epoch: u64,
    input: RunInput,
    trigger: RunTrigger,
    workspace: WorkspaceOrderEffect,
    effects: OperationEffects,
) RunError!PreparedRun {
    return self.prepareRun(task_id, expected_binding_epoch, input, workspace, effects, .{ .direct = trigger });
}

/// The first Run of a Task a schedule created: the occurrence's Run,
/// which nobody may be watching (`noninteractive`). Its approval waits
/// are bounded and end unanswered, and its prompt says so.
pub fn startOccurrenceRun(
    self: *Runtime,
    task_id: u64,
    expected_binding_epoch: u64,
    input: RunInput,
    trigger: RunTrigger,
    workspace: WorkspaceOrderEffect,
    effects: OperationEffects,
) RunError!PreparedRun {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (task.durable.permission_interaction != .noninteractive or task_policy.runHistoryHighWater(task) != 0)
        return error.InvalidInput;
    return self.prepareRun(task_id, expected_binding_epoch, input, workspace, effects, .{ .occurrence = trigger });
}

pub fn startWaitingRun(self: *Runtime, task_id: u64, index: usize, workspace: WorkspaceOrderEffect, effects: OperationEffects) RunError!PreparedRun {
    const task = find(self, task_id) orelse return error.UnknownTask;
    const record = pendingInput(self, task_id, index) orelse return error.InvalidInput;
    if (record.state != .waiting or record.payload == null) return error.InvalidInput;
    return self.prepareRun(task_id, task.durable.binding_epoch, effects.prepared_input orelse record.payload.?.input, workspace, effects, .{ .queued = index });
}

pub fn startInputContinuation(self: *Runtime, task_id: u64, binding_epoch: u64, source_id: u64, input: RunInput, workspace: WorkspaceOrderEffect, effects: OperationEffects) RunError!PreparedRun {
    const task = find(self, task_id) orelse return error.UnknownTask;
    const source = task_state.findRun(task.durable.runs, source_id) orelse return error.RunChanged;
    if (!source.input_continuation_attempted or source.input_continuation_pending or source.input_continuation_cancelled) return error.RunChanged;
    return self.prepareRun(task_id, binding_epoch, input, workspace, effects, .continuation);
}

pub const RunTrigger = enum { user, timer };
pub const RunInputOrigin = union(enum) {
    direct: RunTrigger,
    /// A scheduled occurrence's Run (`startOccurrenceRun`).
    occurrence: RunTrigger,
    queued: usize,
    continuation,

    fn trigger(self: RunInputOrigin) ?RunTrigger {
        return switch (self) {
            .direct, .occurrence => |value| value,
            .queued, .continuation => null,
        };
    }
};

pub fn prepareRun(
    self: *Runtime,
    task_id: u64,
    expected_binding_epoch: u64,
    input: RunInput,
    workspace: WorkspaceOrderEffect,
    effects: OperationEffects,
    origin: RunInputOrigin,
) RunError!PreparedRun {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (expected_binding_epoch == 0 or
        expected_binding_epoch != task.durable.binding_epoch)
        return error.BindingEpochMismatch;
    _ = try taskExecutionInput(task);
    if (origin.trigger() != null and hasWaitingInputs(task)) return error.TaskBusy;
    const interaction: task_state.PermissionInteraction = if (origin == .occurrence) .noninteractive else .interactive;
    if (inputContinuation(self, task_id) != null) return error.TaskBusy;
    if (task_policy.hasActiveOperation(task) or
        checkpointMutationPending(task, effects.worker.checkpoint.store_health))
        return error.TaskBusy;
    var access = task.runtime.acquireAccess() catch return error.TaskClosing;
    var access_live = true;
    errdefer if (access_live) access.deinit();
    try applyModelIntent(self, task, &access, effects);
    try applyReasoningEffort(self.log_sink, task, &access, effects.reasoning_effort);
    task.runtime.execution().?.reasoning_effort = task.durable.reasoning_effort orelse .unset;
    // The Session is idle and stays so until the Run is prepared: the one
    // place a changed instruction file reaches this Run and not a later one.
    const installed = try applyInstructions(self.log_sink, task, &access, effects, interaction);
    const instructions_used = installed.instructions;
    const execution = try taskExecutionInput(task);
    var input_parts: [agent.multimodal_input_limits.max_parts]agent.InputPart = undefined;
    var input_arena = std.heap.ArenaAllocator.init(self.allocator);
    defer input_arena.deinit();
    const image_input = models_contract.declaredFacts(execution.target.model_declarations, execution.target.model).image_input;
    const recovery: ?task_state.SubmittedRecovery = if (origin == .queued) task.input_submissions.items[origin.queued].recovery else null;
    var agent_input = try validateRunInput(task, input, effects.limits, &input_parts, null, input_arena.allocator(), image_input == false);
    // A continuation of a lost turn carries Product's account of it as the
    // Run's one context block (#701 §4). The Task has stayed idle since the
    // command was accepted, so the account is the one it was offered on;
    // one that cannot be written now refuses the Run.
    if (recovery) |value| if (value.with_note) {
        const source = task_state.findRunConst(task.durable.runs, value.source_run_id) orelse return error.RunRecoveryUnavailable;
        var note: task_policy.RecoveryNoteBuffer = .{ .bytes = try input_arena.allocator().alloc(u8, agent.max_recovery_note_bytes) };
        task_policy.writeRecoveryNote(task, source, &note) catch return error.RunRecoveryUnavailable;
        agent.validateRecoveryNote(note.written()) catch return error.RunRecoveryUnavailable;
        // Read before the union changes: the assignment writes in place.
        const visible = agent_input.text;
        agent_input = .{ .recovery = .{ .text = visible, .note = note.written() } };
    };
    const input_bytes = try checkInputBudget(self.log_sink, task_id, null, agent_input, effects.limits);
    var image = if (effects.image_execution) |owned| if (owned.*) |*value| value.input() else null else null;
    const video = if (effects.video_execution) |owned| if (owned.*) |*value| value.input() else null else null;
    const audio = if (effects.audio_execution) |owned| if (owned.*) |*value| value.input() else null else null;
    const delivery = if (effects.file_delivery) |owned| if (owned.*) |value| value.input else null else null;
    var mcp_manage = effects.mcp_manage;
    if (mcp_manage) |*value| value.task_id = task.durable.id;
    // Only a Run someone is there to answer may manage scheduled tasks: a
    // scheduled run never makes or changes one.
    var scheduled_tasks = if (interaction == .interactive) effects.schedule_tool else null;
    if (scheduled_tasks) |*value| value.task_id = task.durable.id;
    // Only a Run that carries memory may manage it; any other leaves the
    // tool out of its tools.
    var memory_tool = if (installed.memory == .applied) effects.memory_tool else null;
    if (memory_tool) |*value| value.task_id = task.durable.id;
    const knowledge = if (installed.knowledge) effects.knowledge.?.*.?.input else null;
    // The Session is idle here and stays so until the Run is prepared, so
    // this is the one place where the Conversation this input is about to
    // enter can be named. Both numbers come from one read.
    const bounds: ?agent.ConversationBounds = access.conversationBounds() catch null;
    if (bounds) |observed| if (observed.compact_boundary > task.durable.compact_boundary) {
        task.durable.compact_boundary = observed.compact_boundary;
    };
    // Asked again here rather than kept from when the edit was accepted: a
    // restore in between may have corrected where that turn is, or found that
    // it can no longer be placed.
    const edited_run_id = if (origin == .queued) task.input_submissions.items[origin.queued].edited_run_id else null;
    const rewind: ?u64 = if (edited_run_id) |id| switch (task_policy.editablePosition(
        task,
        task_state.findRun(task.durable.runs, id) orelse return error.RewindPositionRejected,
    )) {
        .position => |position| position,
        .unavailable => |reason| return switch (reason) {
            .compacted => error.RewindCompacted,
            // The shared conversation was opened for this edit, and there it
            // turned out that the turn can no longer be replaced. No Run was
            // prepared for it, and nothing was taken back: the message returns
            // to the input like any other written before what is there now.
            .continued_elsewhere, .not_in_conversation => error.ContinuedElsewhere,
            .no_position, .superseded, .no_message => error.RewindPositionRejected,
        },
    } else null;
    var readers = if (effects.file_readers) |prep| try prep.prepare_fn(prep.context, prep.workspace_root, task, task.runtime.execution().?, input, self.sensitive_places) else null;
    defer if (readers) |*value| value.deinit();
    if (image) |*value| value.images = if (readers) |prepared| prepared.images else null;
    const run_id = try access.prepareRunWithSchedule(agent_input, image, delivery, mcp_manage, video, audio, if (readers) |value| value.vision else null, if (readers) |value| value.office else null, scheduled_tasks, memory_tool, knowledge);
    var prepared = true;
    errdefer if (prepared)
        task_execution.cancelPreparedRunOrPanic(&access, run_id);
    if (run_id <= task_policy.runHistoryHighWater(task))
        return error.CoreCallFailed;
    const slot = try reserveRun(self, task, input, effects);
    var record_owned = true;
    errdefer if (record_owned) discardRun(self, task, slot, effects.release);
    const run_record = &task.durable.runs[slot].?;
    run_record.permission_interaction = interaction;
    run_record.start_approval_mode = task_state.ApprovalMode.fromFacts(task.durable.permission_profile, task.durable.permission_review_delegated);
    run_record.file_readers = readers;
    readers = null;
    run_record.id = run_id;
    run_record.route_id = task.runtime.routeId();
    run_record.recovery_source_run_id = if (recovery) |value| value.source_run_id else null;
    run_record.host_input_bytes = input_bytes;
    run_record.durable_budget = effects.limits.durable_budget;
    run_record.instructions = instructions_used;
    run_record.memory = installed.memory;
    run_record.memory_project = if (memory_tool != null) installed.project else null;
    run_record.instructions_project_path = try projectInstructionsPath(effects, instructions_used);
    // A rewind leaves the Conversation ending just below the position it
    // named, so the input takes that position exactly. Everything from
    // there on is out of the Conversation, and attributing it to this Run
    // is what makes the two durable together.
    run_record.conversation_position = if (rewind) |position| position else if (bounds) |observed|
        observed.message_count + 1
    else
        null;
    if (origin == .queued) run_record.submission = task.input_submissions.items[origin.queued].submission;
    if (effects.image_execution) |owned| {
        run_record.image_execution = owned.*;
        owned.* = null;
    }
    if (effects.video_execution) |owned| {
        run_record.video_execution = owned.*;
        owned.* = null;
    }
    if (effects.audio_execution) |owned| {
        run_record.audio_execution = owned.*;
        owned.* = null;
    }
    if (effects.file_delivery) |owned| {
        run_record.file_delivery = owned.*;
        owned.* = null;
        if (run_record.file_delivery != null) {
            run_record.execution.?.tracked_outputs = captureTrackedOutputs(self.allocator, task) catch &.{};
        }
    }

    if (installed.knowledge) {
        run_record.knowledge = effects.knowledge.?.*;
        effects.knowledge.?.* = null;
    }

    var run_lease = task.runtime.worker_leases.acquire() catch return error.TaskBusy;
    var run_lease_owned = true;
    errdefer if (run_lease_owned) run_lease.deinit();
    var checkpoint_lease = task.runtime.worker_leases.acquire() catch return error.TaskBusy;
    var checkpoint_lease_owned = true;
    errdefer if (checkpoint_lease_owned) checkpoint_lease.deinit();
    const job = try std.heap.c_allocator.create(task_execution.RunJob);
    var job_owned = true;
    errdefer if (job_owned) job.destroy();
    job.* = .{
        .run = run_record,
        .task_id = task.durable.id,
        .workspace_id = task.durable.workspace_id,
        .log_sink = self.log_sink,
        .run_trace = effects.worker.run_trace,
        .lease = run_lease.take(),
        .checkpoint_lease = checkpoint_lease.take(),
        .notifier = effects.worker.notifier,
        .projector = effects.worker.projector,
        .checkpoint = effects.worker.checkpoint,
        .exiting = &self.exiting,
    };
    run_lease_owned = false;
    checkpoint_lease_owned = false;
    run_record.execution.?.checkpoint_export_context = .{
        .task_id = task.durable.id,
        .binding_epoch = task.durable.binding_epoch,
        .terminal_kind = .run,
        .terminal_id = run_id,
        .last_run_id = run_id,
        .last_compact_id = task_policy.lastConversationCompactId(task),
        .model = run_record.execution_model,
        .shared = task.durable.shared.bindingConst() != null,
    };

    // Last of all that can fail before the Run starts. Where the Conversation
    // is shared, AgentCore cuts what others see as it rewinds, and nothing puts
    // that back.
    if (rewind) |position| supersedeFrom(self, task, position, edited_run_id.?, run_id, try rewindFor(self, task, &access, run_id, position, bounds));

    const previous_title = task.durable.title;
    const previous_title_redacted = task.durable.title_redacted;
    const provisional_title_applied = applyProvisionalTitle(
        task,
        run_record,
        effects.limits.max_task_title_bytes,
        effects.text,
        execution.projectedKey(),
    );
    run_record.execution.?.automatic_title.provisional_applied = provisional_title_applied;
    const previous_active_run_id = task.runtime.active_run_id;
    const previous_active_operation = task.runtime.active_operation;
    const previous_recent_order = task.durable.recent_order;
    const previous_next_recent_order = self.next_recent_order;
    task.runtime.active_run_id = run_id;
    task.runtime.active_operation = .{ .run = run_id };
    task.runtime.cancel_requested = false;
    // Queued input moved at submission. A timer launch moved at Task creation.
    if (origin.trigger() == .user) task.durable.recent_order = self.takeRecentOrder();
    workspace.apply();
    job.access = access.take();
    access_live = false;
    prepared = false;
    job_owned = false;
    record_owned = false;
    return .{
        .runtime = self,
        .task = task,
        .slot = slot,
        .run_id = run_id,
        .job = job,
        .workspace = workspace,
        .effects = cleanRunEffects(effects),
        .previous_active_run_id = previous_active_run_id,
        .previous_active_operation = previous_active_operation,
        .previous_recent_order = previous_recent_order,
        .previous_next_recent_order = previous_next_recent_order,
        .previous_title = previous_title,
        .previous_title_redacted = previous_title_redacted,
        .provisional_title_applied = provisional_title_applied,
        .rewound = rewind != null,
    };
}

/// Takes the Conversation back to before `position` for the prepared Run. Whether
/// the shorter one is what others find in the shared copy now. On an error the
/// Conversation is what it was, or the Session is given up: the next one opened
/// shows which.
fn rewindFor(self: *Runtime, task: *task_state.Task, access: *task_agent_session.Access, run_id: u64, position: u64, bounds: ?agent.ConversationBounds) RunError!bool {
    const outcome = access.rewindForPreparedRun(run_id, position) catch |err| {
        // Core quiescence is the one condition Product cannot observe
        // perfectly from its own facts. Being told to wait is not a
        // reason to destroy the user's edited message: the queue
        // treats this as busy and comes back.
        if (err == error.SessionNotIdle) return error.TaskBusy;
        // Core may have done it all the same.
        task.shared_tail = null;
        task.shared_unconfirmed = null;
        if (task.runtime.attached()) |attached| attached.health = .session_poisoned;
        return err;
    };
    switch (outcome) {
        .rewound => |saved| {
            task.conversation_observation.forgetSize();
            return saved == .written;
        },
        // The Conversation already ending where the rerun needs it to:
        // the edited Run's input never reached Core. Its turns still
        // leave Product history.
        .unchanged => return false,
        .refused => |refusal| switch (refusal.refusal) {
            .compacted => return error.RewindCompacted,
            .invalid_position, .out_of_range, .not_user_message => {
                // Product recorded this position itself, from a
                // describe taken when the input was submitted. Being
                // refused means that record and Core's history
                // disagree, so say so with the numbers rather than
                // telling the user the edit is unsupported.
                if (self.log_sink) |sink| sink.record(.@"error", .@"task.rewind_position_rejected", .{
                    .task_id = task.durable.id,
                    .position = position,
                    .refusal = refusal.refusal,
                    .source = refusal.source,
                    .message_count = if (bounds) |observed| observed.message_count else null,
                    .compact_boundary = if (bounds) |observed| observed.compact_boundary else null,
                    .origin = log.Origin.internal,
                });
                return error.RewindPositionRejected;
            },
        },
    }
}

pub fn recordCompactFinished(self: *Runtime, task_id: u64, compact: *const task_state.CompactRecord, terminal: *const task_state.CompactTerminalPayload) void {
    const sink = self.log_sink orelse return;
    const severity: struct { level: log.Level, origin: ?log.Origin } = if (terminal.cause) |cause| switch (cause) {
        .user_cancel, .account_logout, .session_close, .app_shutdown => .{ .level = .info, .origin = .user },
        .resource_limit, .agent_failure, .dependency_contract_failure => .{ .level = .@"error", .origin = .internal },
    } else switch (terminal.phase) {
        .failed => .{ .level = .@"error", .origin = .unknown },
        .degraded => .{ .level = .warn, .origin = .unknown },
        else => .{ .level = .info, .origin = null },
    };
    sink.record(severity.level, .@"task.compact_finished", .{
        .task_id = task_id,
        .compact_seq = compact.id,
        .phase = terminal.phase,
        .cause = terminal.cause,
        .origin = severity.origin,
        .before_tokens = terminal.before_context_tokens,
        .after_tokens = terminal.after_context_tokens,
        .duration_ms = self.log_clock.elapsed(compact.log_started_ms),
    });
}

pub fn startCompact(
    self: *Runtime,
    task_id: u64,
    expected_binding_epoch: u64,
    effects: OperationEffects,
) CompactError!PreparedCompact {
    const task = find(self, task_id) orelse return error.UnknownTask;
    const after_run_id = try compactAdmission(task, expected_binding_epoch, effects.worker.checkpoint.store_health.load(.acquire));
    const slot = findEmptyCompact(task.durable.compacts) orelse
        try growHistory(self.allocator, task_state.CompactRecord, &task.durable.compacts);
    var access = task.runtime.acquireAccess() catch return error.TaskClosing;
    var access_live = true;
    errdefer if (access_live) access.deinit();
    const operation_id = try access.prepareCompact();
    var prepared = true;
    errdefer if (prepared)
        task_execution.cancelPreparedCompactOrPanic(&access, operation_id);
    if (operation_id <= task_policy.compactHistoryHighWater(task))
        return error.CoreCallFailed;
    const diagnostic = try effects.text.allocateCapacity(
        effects.limits.max_terminal_diagnostic_bytes,
    );
    errdefer effects.text.discardCandidate(diagnostic);
    const execution = try taskExecutionInput(task);
    task.durable.compacts[slot] = .{
        .id = operation_id,
        .after_run_id = after_run_id,
        .log_started_ms = if (self.log_sink != null) self.log_clock.now() else null,
        .terminal_diagnostic = diagnostic,
        .redaction_secret = execution.projectedKey(),
    };
    var record_owned = true;
    errdefer if (record_owned)
        discardCompact(self, task, slot, effects.release);
    const compact = &task.durable.compacts[slot].?;
    var compact_lease = task.runtime.worker_leases.acquire() catch return error.TaskBusy;
    var compact_lease_owned = true;
    errdefer if (compact_lease_owned) compact_lease.deinit();
    var checkpoint_lease = task.runtime.worker_leases.acquire() catch return error.TaskBusy;
    var checkpoint_lease_owned = true;
    errdefer if (checkpoint_lease_owned) checkpoint_lease.deinit();
    const job = try std.heap.c_allocator.create(task_execution.CompactJob);
    var job_owned = true;
    errdefer if (job_owned) job.destroy();
    job.* = .{
        .compact = compact,
        .lease = compact_lease.take(),
        .checkpoint_lease = checkpoint_lease.take(),
        .notifier = effects.worker.notifier,
        .projector = effects.worker.projector,
        .checkpoint = effects.worker.checkpoint,
    };
    compact_lease_owned = false;
    checkpoint_lease_owned = false;
    compact.checkpoint_export_context = .{
        .task_id = task.durable.id,
        .binding_epoch = task.durable.binding_epoch,
        .terminal_kind = .compact,
        .terminal_id = operation_id,
        .last_run_id = after_run_id,
        .last_compact_id = operation_id,
        .model = task.durable.execution_model,
        .shared = task.durable.shared.bindingConst() != null,
    };
    const previous_active_operation = task.runtime.active_operation;
    task.runtime.active_operation = .{ .compact = operation_id };
    job.access = access.take();
    access_live = false;
    prepared = false;
    job_owned = false;
    record_owned = false;
    return .{
        .runtime = self,
        .task = task,
        .slot = slot,
        .operation_id = operation_id,
        .job = job,
        .effects = effects,
        .previous_active_operation = previous_active_operation,
    };
}

pub fn selectSkillInput(input: RunInput, current: product_skill.catalog.CatalogProjection) RunError!?task_state.SkillSelection {
    const selected = input.skillReference() orelse return null;
    return try selectSkillReference(selected, current);
}

/// Captures the logical selection an exact Skill reference makes against the
/// catalog the user saw.
pub fn selectSkillReference(selected: task_state.SkillReference, current: product_skill.catalog.CatalogProjection) RunError!task_state.SkillSelection {
    if (current.availability != .ready and current.availability != .degraded) return error.CatalogUnavailable;
    if (!std.mem.eql(u8, current.revision, selected.catalog_revision) or current.selection_revision != selected.selection_revision)
        return error.StaleCatalog;
    const skill = for (current.skills) |candidate| {
        if (std.mem.eql(u8, candidate.skill_id, selected.skill_id)) break candidate;
    } else return error.SkillNotFound;
    if (!skill.enabled) return error.SkillUnavailable;
    return .{ .policy_key = skill.skill_policy_key, .argument_shape = product_skill.catalog.argumentShape(skill) };
}

pub fn compileSkillInput(input: RunInput, selection: ?task_state.SkillSelection, current: product_skill.catalog.CatalogProjection) RunError!RunInput {
    if (input.skillReference() == null) return input;
    const intent = selection orelse return error.StaleCatalog;
    if (current.availability != .ready and current.availability != .degraded) return error.CatalogUnavailable;
    const skill = for (current.skills) |candidate| {
        if (std.mem.eql(u8, candidate.skill_policy_key, intent.policy_key)) break candidate;
    } else return error.SkillNotFound;
    if (!skill.enabled) return error.SkillUnavailable;
    const selection_revision = current.selection_revision orelse return error.CatalogUnavailable;
    return switch (input) {
        .text, .quoted, .retry, .goal => unreachable,
        .skill => |value| {
            if (!std.mem.eql(u8, &intent.argument_shape, &product_skill.catalog.argumentShape(skill)))
                return error.InvalidSkillArguments;
            return .{ .skill = .{
                .skill_id = skill.skill_id,
                .catalog_revision = current.revision,
                .selection_revision = selection_revision,
                .argument_values = value.argument_values,
                .quotes = value.quotes,
            } };
        },
        // A message with attachments sends no Skill arguments, so a changed
        // argument definition leaves it as executable as before.
        .multimodal => |value| .{ .multimodal = .{
            .text = value.text,
            .attachments = value.attachments,
            .skill = .{
                .skill_id = skill.skill_id,
                .catalog_revision = current.revision,
                .selection_revision = selection_revision,
            },
            .quotes = value.quotes,
        } },
    };
}

pub const PinnedSkill = struct {
    pinned: product_skill.catalog.CatalogProjection,
    skill: product_skill.catalog.SkillProjection,
};

/// The pinned catalog entry an exact Skill selection names; a Skill message
/// and a multimodal message with a selected Skill both require one.
pub fn pinnedSkill(
    task: *const task_state.Task,
    reference: task_state.SkillReference,
    input_catalog: ?product_skill.catalog.CatalogProjection,
) RunError!PinnedSkill {
    const pinned = input_catalog orelse (if (task.runtime.pinnedCatalogConst()) |snapshot| snapshot.view() else return error.CatalogUnavailable);
    if (!std.mem.eql(u8, reference.catalog_revision, pinned.revision) or
        reference.selection_revision != pinned.selection_revision)
        return error.StaleCatalog;
    const skill = for (pinned.skills) |candidate| {
        if (std.mem.eql(u8, candidate.skill_id, reference.skill_id)) break candidate;
    } else return error.SkillNotFound;
    if (!skill.enabled) return error.SkillUnavailable;
    return .{ .pinned = pinned, .skill = skill };
}

/// Bytes the host supplies. Core-generated context and Skill expansion are opaque.
pub fn checkInputBudget(sink: ?log.Sink, task_id: u64, run_id: ?u64, input: agent.RunInput, limits: OperationLimits) RunError!u64 {
    const bytes: u64 = switch (input) {
        .text => |text| text.len,
        .recovery => |recovery| recovery.text.len + recovery.note.len + agent.recovery_note_label.len,
        // Nothing is sent: the Conversation already holds the turn.
        .continue_history => 0,
        .goal => |objective| objective.len,
        .skill => |skill| blk: {
            var size: u64 = skill.skill_id.len + skill.catalog_revision.len;
            for (skill.argument_values) |arg| size += arg.len;
            break :blk size;
        },
        .multimodal => |multi| blk: {
            var size: u64 = if (multi.selected_skill) |skill| try agent.multimodal.selectedSkillTextSize(skill, multi.parts) + agent.multimodal.selected_skill_block_label.len else 0;
            for (multi.parts) |part| size += switch (part) {
                .text => |text| text.len,
                .text_attachment => |item| try agent.multimodal.textAttachmentEncodedSize(item.display_name, item.bytes),
                .image => |image| try agent.multimodal.imageBase64Size(image.bytes.len) + image.format.mediaType().len,
            };
            break :blk size;
        },
    };
    if (limits.durable_budget) |profile| if (bytes > profile.input_cap_bytes) {
        if (limits.rejected_size) |out| out.* = .{ .measured = bytes, .limit = profile.input_cap_bytes };
        if (sink) |logger| logger.record(.info, .@"run.budget_limit", .{
            .stage = .host_input,
            .task_id = task_id,
            .run_id = run_id,
            .host_input_bytes = bytes,
            .input_cap_bytes = profile.input_cap_bytes,
            .reason = .combined_input_too_large,
        });
        return error.RunInputTooLarge;
    };
    return bytes;
}

/// The input as Core takes it. `arena` holds what is written for the model
/// until Core has taken the input: a message with its quotes, and with
/// `reference_images` how to look at each image.
pub fn validateRunInput(
    task: *const task_state.Task,
    input: RunInput,
    limits: OperationLimits,
    parts: *[agent.multimodal_input_limits.max_parts]agent.InputPart,
    input_catalog: ?product_skill.catalog.CatalogProjection,
    arena: std.mem.Allocator,
    reference_images: bool,
) RunError!agent.RunInput {
    return switch (input) {
        .retry => .continue_history,
        .goal => |objective| .{ .goal = objective },
        .text => |value| .{ .text = value },
        .quoted => |messages| .{ .text = try task_state.quote.render(arena, messages) },
        .multimodal => |multimodal| blk: {
            if (multimodal.attachments.len == 0) return error.InvalidRunInput;
            var part_count: usize = 0;
            if (multimodal.quotes.len != 0) {
                parts[part_count] = .{ .text = try task_state.quote.render(arena, &.{.{ .text = multimodal.text, .quotes = multimodal.quotes }}) };
                part_count += 1;
            } else if (multimodal.text.len != 0) {
                parts[part_count] = .{ .text = multimodal.text };
                part_count += 1;
            }
            if (multimodal.attachments.len > parts.len - part_count)
                return error.RunInputTooLarge;
            for (multimodal.attachments) |item| {
                if (part_count >= parts.len) return error.RunInputTooLarge;
                if (item.kind == .image) {
                    if (reference_images) {
                        const reference = if (item.reference.len != 0)
                            try std.mem.concat(arena, u8, &.{ item.reference, "\n这是一张图片，你无法直接查看；需要时用 ViewImage 查看，传入上面的路径和你的问题。" })
                        else
                            "这是一张图片，缺少原件路径。";
                        parts[part_count] = .{ .text_attachment = .{ .display_name = item.display_name, .bytes = reference } };
                        part_count += 1;
                        continue;
                    }
                }
                parts[part_count] = switch (item.kind) {
                    .image => .{ .image = .{
                        .format = switch (item.format orelse return error.InvalidRunInput) {
                            .png => .png,
                            .jpeg => .jpeg,
                            .webp => .webp,
                        },
                        .bytes = item.bytes,
                    } },
                    .file => text: {
                        if (item.format != null) return error.InvalidRunInput;
                        break :text .{ .text_attachment = .{
                            .display_name = item.display_name,
                            .bytes = item.bytes,
                        } };
                    },
                };
                part_count += 1;
                if (item.reference.len != 0) {
                    if (part_count >= parts.len) return error.RunInputTooLarge;
                    parts[part_count] = .{ .text_attachment = .{ .display_name = item.display_name, .bytes = item.reference } };
                    part_count += 1;
                }
            }
            // The Agent renders the selection as the Run's one context block
            // from these two pinned catalog facts, never from caller text.
            const selected_skill: ?agent.SelectedSkill = if (multimodal.skill) |reference| selected: {
                const resolved = try pinnedSkill(task, reference, input_catalog);
                break :selected .{
                    .skill_id = resolved.skill.skill_id,
                    .invocation_name = resolved.skill.invocation_name,
                };
            } else null;
            break :blk .{ .multimodal = .{ .parts = parts[0..part_count], .selected_skill = selected_skill } };
        },
        .skill => |skill_input| blk: {
            const resolved = try pinnedSkill(task, input.skillReference().?, input_catalog);
            const pinned = resolved.pinned;
            const skill = resolved.skill;
            if (skill_input.argument_values.len > @min(
                @as(usize, @intCast(skill.max_values)),
                limits.max_skill_arguments,
            )) return error.InvalidSkillArguments;
            var bytes = std.math.add(
                usize,
                skill.skill_id.len,
                pinned.revision.len,
            ) catch return error.ProjectionCapacity;
            if (bytes > @min(limits.max_user_message_bytes, 64 * 1024))
                return error.ProjectionCapacity;
            for (skill_input.argument_values) |value| {
                if (!std.unicode.utf8ValidateSlice(value))
                    return error.InvalidSkillArguments;
                bytes = std.math.add(usize, bytes, value.len) catch
                    return error.ProjectionCapacity;
                if (bytes > @min(limits.max_user_message_bytes, 64 * 1024))
                    return error.ProjectionCapacity;
            }
            // Core's Skill input holds only the Skill's arguments. With quotes
            // the values are the user's message instead, as they are with
            // attachments (#201), and the model invokes the Skill itself.
            if (skill_input.quotes.len != 0) {
                const text = try std.mem.join(arena, "\n", skill_input.argument_values);
                parts[0] = .{ .text = try task_state.quote.render(arena, &.{.{ .text = text, .quotes = skill_input.quotes }}) };
                break :blk .{ .multimodal = .{ .parts = parts[0..1], .selected_skill = .{
                    .skill_id = skill.skill_id,
                    .invocation_name = skill.invocation_name,
                } } };
            }
            break :blk .{ .skill = .{
                .skill_id = skill.skill_id,
                .catalog_revision = pinned.revision,
                .argument_values = skill_input.argument_values,
            } };
        },
    };
}

pub fn copyRunInput(
    self: *Runtime,
    task: *const task_state.Task,
    input: RunInput,
    credentials: []const []const u8,
    effects: OperationEffects,
) RunError!task_state.RunInputRecord {
    return switch (input) {
        .retry => .retry,
        .goal => .{ .goal = .{ .run_id = (task.goal orelse return error.InvalidInput).run_id } },
        .text => |value| blk: {
            if (value.len > effects.limits.max_user_message_bytes)
                return error.ProjectionCapacity;
            const projected = try effects.text.project(
                value,
                effects.limits.max_user_message_bytes,
                credentials,
                0,
            );
            break :blk .{ .text = .{
                .value = projected.value,
                .redacted = projected.redacted,
            } };
        },
        // Messages merged into one turn read there as one text; each is still
        // shown where it was sent.
        .quoted => |messages| blk: {
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const texts = try scratch.allocator().alloc([]const u8, messages.len);
            var quotes: std.ArrayList(task_state.quote.Quote) = .empty;
            for (messages, texts) |message, *text| {
                text.* = message.text;
                try quotes.appendSlice(scratch.allocator(), message.quotes);
            }
            const value = try std.mem.join(scratch.allocator(), "\n\n", texts);
            defer std.crypto.secureZero(u8, value);
            if (value.len > effects.limits.max_user_message_bytes) return error.ProjectionCapacity;
            const kept = try copyQuotes(self, quotes.items, credentials, effects);
            errdefer discardQuotes(self, effects, kept.records);
            const projected = try effects.text.project(value, effects.limits.max_user_message_bytes, credentials, 0);
            break :blk .{ .text = .{
                .value = projected.value,
                .quotes = kept.records,
                .redacted = projected.redacted or kept.redacted,
            } };
        },
        .multimodal => |multimodal| blk: {
            if (multimodal.text.len > effects.limits.max_user_message_bytes)
                return error.ProjectionCapacity;
            var text: ?[]u8 = null;
            var redacted = false;
            if (multimodal.text.len != 0) {
                const projected = try effects.text.project(
                    multimodal.text,
                    effects.limits.max_user_message_bytes,
                    credentials,
                    0,
                );
                text = projected.value;
                redacted = projected.redacted;
            }
            errdefer if (text) |value| effects.text.discardCandidate(value);
            const records = try self.allocator.alloc(
                task_state.AttachmentRecord,
                multimodal.attachments.len,
            );
            errdefer self.allocator.free(records);
            var initialized: usize = 0;
            errdefer for (records[0..initialized]) |record|
                effects.text.discardCandidate(record.display_name);
            for (multimodal.attachments, records) |item, *record| {
                const display = try effects.text.project(
                    item.display_name,
                    effects.limits.max_tool_field_bytes,
                    credentials,
                    0,
                );
                record.* = .{
                    .resource_id = item.resource_id,
                    .kind = item.kind,
                    .format = item.source_format orelse item.format,
                    .display_name = display.value,
                    .size_bytes = item.size_bytes orelse item.bytes.len,
                    .redacted = display.redacted,
                    .media = item.media,
                    .referenced = item.referenced,
                    .original_name = if (display.redacted) null else item.original_name,
                };
                initialized += 1;
                redacted = redacted or display.redacted;
            }
            const skill: ?task_state.SelectedSkillRecord = if (multimodal.skill) |reference| selected: {
                const resolved = try pinnedSkill(task, reference, effects.input_catalog);
                const projected = try projectSelectedSkill(effects, resolved, credentials);
                redacted = redacted or projected.redacted;
                break :selected projected.record;
            } else null;
            errdefer if (skill) |record| discardSelectedSkill(effects, record);
            const quotes = try copyQuotes(self, multimodal.quotes, credentials, effects);
            break :blk .{ .multimodal = .{
                .text = text,
                .attachments = records,
                .skill = skill,
                .quotes = quotes.records,
                .redacted = redacted or quotes.redacted,
            } };
        },
        .skill => |skill_input| blk: {
            const resolved = try pinnedSkill(task, input.skillReference().?, effects.input_catalog);
            const selected = try projectSelectedSkill(effects, resolved, credentials);
            errdefer discardSelectedSkill(effects, selected.record);
            const values = try self.allocator.alloc(
                []u8,
                skill_input.argument_values.len,
            );
            errdefer self.allocator.free(values);
            var initialized: usize = 0;
            var redacted = selected.redacted;
            errdefer for (values[0..initialized]) |value|
                effects.text.discardCandidate(value);
            for (skill_input.argument_values, values) |value, *target| {
                const projected = try effects.text.project(
                    value,
                    effects.limits.max_user_message_bytes,
                    credentials,
                    0,
                );
                target.* = projected.value;
                initialized += 1;
                redacted = redacted or projected.redacted;
            }
            const quotes = try copyQuotes(self, skill_input.quotes, credentials, effects);
            break :blk .{ .skill = .{
                .skill_id = selected.record.skill_id,
                .catalog_revision = selected.record.catalog_revision,
                .invocation_name = selected.record.invocation_name,
                .display_name = selected.record.display_name,
                .argument_values = values,
                .quotes = quotes.records,
                .redacted = redacted or quotes.redacted,
            } };
        },
    };
}

/// The safe history form of what a message quotes, redacted like its text.
fn copyQuotes(self: *Runtime, quotes: []const task_state.quote.Quote, credentials: []const []const u8, effects: OperationEffects) RunError!struct { records: []task_state.quote.Record, redacted: bool } {
    const records = try self.allocator.alloc(task_state.quote.Record, quotes.len);
    errdefer self.allocator.free(records);
    var initialized: usize = 0;
    var redacted = false;
    errdefer for (records[0..initialized]) |record| effects.text.discardCandidate(record.text);
    for (quotes, records) |value, *record| {
        if (value.text.len > effects.limits.max_user_message_bytes) return error.ProjectionCapacity;
        const projected = try effects.text.project(value.text, effects.limits.max_user_message_bytes, credentials, 0);
        record.* = .{ .source = value.source, .text = projected.value };
        initialized += 1;
        redacted = redacted or projected.redacted;
    }
    return .{ .records = records, .redacted = redacted };
}

fn discardQuotes(self: *Runtime, effects: OperationEffects, records: []task_state.quote.Record) void {
    for (records) |record| effects.text.discardCandidate(record.text);
    self.allocator.free(records);
}

/// The safe history form of a pinned Skill: its identity as Core minted it,
/// and its names as the user saw them, redacted like any other text.
pub fn projectSelectedSkill(
    effects: OperationEffects,
    resolved: PinnedSkill,
    credentials: []const []const u8,
) RunError!struct { record: task_state.SelectedSkillRecord, redacted: bool } {
    const skill_id = (try effects.text.project(
        resolved.skill.skill_id,
        effects.limits.max_catalog_projection_bytes,
        &.{},
        0,
    )).value;
    errdefer effects.text.discardCandidate(skill_id);
    const revision = (try effects.text.project(
        resolved.pinned.revision,
        effects.limits.max_catalog_projection_bytes,
        &.{},
        0,
    )).value;
    errdefer effects.text.discardCandidate(revision);
    const invocation = try effects.text.project(
        resolved.skill.invocation_name,
        effects.limits.max_catalog_projection_bytes,
        credentials,
        0,
    );
    errdefer effects.text.discardCandidate(invocation.value);
    const display = try effects.text.project(
        resolved.skill.display_name,
        effects.limits.max_catalog_projection_bytes,
        credentials,
        0,
    );
    return .{
        .record = .{
            .skill_id = skill_id,
            .catalog_revision = revision,
            .invocation_name = invocation.value,
            .display_name = display.value,
        },
        .redacted = invocation.redacted or display.redacted,
    };
}

pub fn discardSelectedSkill(effects: OperationEffects, record: task_state.SelectedSkillRecord) void {
    effects.text.discardCandidate(record.skill_id);
    effects.text.discardCandidate(record.catalog_revision);
    effects.text.discardCandidate(record.invocation_name);
    effects.text.discardCandidate(record.display_name);
}

/// Takes every turn from `position` on out of the Conversation, attributing
/// each to the Run that rewound it. The turns stay in Product history, and so
/// do the files and other effects they produced: only the Conversation lost
/// them. A Run with no recorded position cannot be placed against the
/// position, so it is left alone rather than guessed at. Turns the
/// Conversation lost or never took in share the position of whatever came
/// after them; one before the edited turn is not part of what the edit
/// replaces. One an earlier edit replaced is out already, unless nothing came
/// of that edit: then the turn is back, and this edit replaces it.
///
/// Between the rewind and the write of the history that has the new Run, whose
/// place is set by then: all of it is stored at once. `written` says whether
/// AgentCore wrote the rewind to the shared copy as well. Where it did, the
/// turns have left it. Where it could not, they are there until the new Run is
/// saved, and `noteSavedCopy` says so then.
pub fn supersedeFrom(self: *Runtime, task: *task_state.Task, position: u64, edited_run_id: u64, by_run_id: u64, written: bool) void {
    // What is still read of the shared copy is of before. The binding cannot
    // tell: a turn that was never counted there leaves it as it is.
    task.shared_tail = null;
    task.shared_unconfirmed = null;
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        if (run.id == by_run_id or task_policy.runSuperseded(task, run)) continue;
        const recorded = run.conversation_position orelse continue;
        if (recorded < position) continue;
        if (recorded == position and run.id < edited_run_id and (run.coverage == .excluded or !task_policy.turnTakenIn(run))) continue;
        run.superseded_by_run_id = by_run_id;
        run.noteProjectionChange();
        // Its outputs leave the visible conversation. Their process-local
        // negative rename markers no longer have a record to describe.
        for (run.outputs.items) |output| {
            const id = std.fmt.bytesToHex(output.id, .lower);
            if (task_state.settledMissingIndex(task.settled_missing_output_ids.items, id)) |index|
                _ = task.settled_missing_output_ids.swapRemove(index);
        }
        // The one explicit resend a retired message gets is offered in its own
        // turn's card, and this turn no longer has one. Nothing can reach that
        // text again, so it is released here instead of being held for a
        // resend that can never be offered.
        for (run.additional_inputs) |*input| if (input.*) |*record| self.releaseAdditionalRetryInput(record);
    }
    if (written) if (task.durable.shared.binding()) |binding|
        task_policy.leaveCopy(task, binding, task_state.findRunConst(task.durable.runs, by_run_id) orelse return);
}

pub fn reserveRun(
    self: *Runtime,
    task: *task_state.Task,
    input: RunInput,
    effects: OperationEffects,
) RunError!usize {
    const execution = try taskExecutionInput(task);
    const slot = findEmptyRun(task.durable.runs) orelse growth: {
        // Every worker pointer into this array is protected by a Task lease.
        if (task.runtime.worker_leases.hasLive()) return error.TaskBusy;
        break :growth try growHistory(self.allocator, task_state.RunRecord, &task.durable.runs);
    };
    if (task.durable.next_run_generation == std.math.maxInt(u64))
        return error.RunGenerationExhausted;
    // Keep one no-allocation cancellation receipt beyond the next decision.
    try ensureUiHistory(self.allocator, task);
    const initial_credentials = [4][]const u8{
        execution.projectedKey(),
        if (effects.image_execution) |owned| if (owned.*) |*image| image.candidate.input().bearer else &.{} else &.{},
        if (effects.video_execution) |owned| if (owned.*) |*video| video.candidate.input().bearer else &.{} else &.{},
        if (effects.audio_execution) |owned| if (owned.*) |*audio| audio.candidate.input().bearer else &.{} else &.{},
    };
    var input_record = try copyRunInput(self, task, input, &initial_credentials, effects);
    errdefer deinitRunInput(self, effects.release, &input_record);
    // Tool slots grow as records arrive; a Run has no record count limit.
    const tools: []?task_state.ToolView = &.{};
    const commentary_ends = try self.allocator.alloc(
        u64,
        effects.limits.max_commentary_segments_per_run,
    );
    errdefer self.allocator.free(commentary_ends);
    const file_changes = try self.allocator.alloc(
        ?task_state.FileChangeView,
        effects.limits.max_file_changes_per_run,
    );
    errdefer self.allocator.free(file_changes);
    @memset(file_changes, null);
    const diagnostic = try effects.text.allocateCapacity(
        effects.limits.max_terminal_diagnostic_bytes,
    );
    errdefer effects.text.discardCandidate(diagnostic);
    const execution_model = (try effects.text.project(
        task.durable.execution_model,
        effects.limits.max_model_id_bytes,
        &.{},
        0,
    )).value;
    errdefer effects.text.discardCandidate(execution_model);
    const additional = try self.allocator.alloc(?task_state.AdditionalInput, agent.max_submitted_inputs);
    errdefer self.allocator.free(additional);
    @memset(additional, null);
    const run_execution = try self.allocator.create(task_state.RunExecution);
    errdefer self.allocator.destroy(run_execution);
    const model_error_storage = try self.allocator.create(task_state.RunModelError);
    errdefer self.allocator.destroy(model_error_storage);
    run_execution.* = .{ .allocator = self.allocator };
    task.durable.next_run_generation += 1;
    var title = task_state.AutomaticTitle{};
    if (task.durable.next_run_generation == 1 and task.durable.title.len == 0)
        title.state.store(.pending, .release);
    run_execution.automatic_title = title;
    task.durable.runs[slot] = .{
        .submitted_at_unix_ms = effects.run_clock.nowUnixMs(),
        .id = 0,
        .generation = task.durable.next_run_generation,
        .execution_generation = task.durable.execution_generation,
        .execution_protocol = task.durable.execution_protocol,
        .execution_model = execution_model,
        .execution_model_owned = true,
        .permission_profile = task.durable.permission_profile,
        // Every Run is attended unless `prepareRun` starts a scheduled
        // occurrence's, also in a Task a schedule created.
        .permission_interaction = .interactive,
        .input = input_record,
        .additional_inputs = additional,
        .commentary_ends = commentary_ends,
        .tools = tools,
        .file_change_observation = .collecting,
        .file_changes = file_changes,
        .terminal_diagnostic = diagnostic,
        .initial_credentials = initial_credentials,
        .execution = run_execution,
        .model_error_storage = model_error_storage,
        .model_error_source = if (std.mem.eql(u8, execution.target.provider_id, models_contract.metask_source_id)) .metask else .custom_provider,
    };
    return slot;
}

pub fn growHistory(allocator: std.mem.Allocator, comptime T: type, records: *[]?T) std.mem.Allocator.Error!usize {
    const old = records.len;
    records.* = try allocator.realloc(records.*, @max(4, old * 2));
    @memset(records.*[old..], null);
    return old;
}

pub fn findEmptyRun(entries: []?task_state.RunRecord) ?usize {
    for (entries, 0..) |entry, index| if (entry == null) return index;
    return null;
}

pub fn findEmptyCompact(entries: []?task_state.CompactRecord) ?usize {
    for (entries, 0..) |entry, index| if (entry == null) return index;
    return null;
}

pub fn discardCompact(
    self: *Runtime,
    task: *task_state.Task,
    slot: usize,
    release: ReleaseEffects,
) void {
    const compact = &(task.durable.compacts[slot] orelse return);
    deinitCompact(self, release, compact);
    task.durable.compacts[slot] = null;
}

pub fn discardRun(
    self: *Runtime,
    task: *task_state.Task,
    slot: usize,
    release: ReleaseEffects,
) void {
    const run_record = &(task.durable.runs[slot] orelse return);
    deinitRun(self, release, run_record);
    task.durable.runs[slot] = null;
}

pub fn applyProvisionalTitle(
    task: *task_state.Task,
    run_record: *const task_state.RunRecord,
    max_title_bytes: usize,
    text: TextProjection,
    credential: []const u8,
) bool {
    if (task.durable.title.len != 0 or run_record.generation != 1) return false;
    const candidate = task_policy.automaticTitleCandidate(&run_record.input) orelse
        return false;
    const previous = task.durable.title;
    const projected = text.project(
        task_policy.boundAutomaticTitle(candidate),
        max_title_bytes,
        &.{credential},
        previous.len,
    ) catch return false;
    if (projected.value.len == 0) {
        text.discardCandidate(projected.value);
        text.restorePrevious(previous.len);
        return false;
    }
    task.durable.title = projected.value;
    task.durable.title_redacted = projected.redacted;
    task.durable.title_by_user = false;
    return true;
}

pub fn cleanRunEffects(effects: OperationEffects) OperationEffects {
    var clean = effects;
    clean.model_target = null;
    clean.instructions = null;
    clean.input_catalog = null;
    clean.prepared_input = null;
    clean.image_execution = null;
    clean.video_execution = null;
    clean.audio_execution = null;
    clean.file_readers = null;
    clean.file_delivery = null;
    clean.knowledge = null;
    clean.mcp_manage = null;
    clean.schedule_tool = null;
    return clean;
}

/// Installs this turn's user instructions in the idle Session and says what
/// the Run carries. Nothing about the user's files stops a Run: a file that
/// cannot be read or that Core refuses is left out, and a Session that cannot
/// be updated keeps what it had. A busy Session defers the Run, and a Session
/// lost on the way fails it, as any other use of a lost Session would.
/// What a Run's start left on its Session's profile.
pub const Installed = struct {
    instructions: ?product_instructions.InstructionsUse,
    memory: task_state.MemoryUse,
    /// The project scope of the memory the Run carries.
    project: ?task_state.MemoryProject = null,
    /// The Run carries the list of what it may search.
    knowledge: bool = false,
};

/// Installs the user instructions, the memory section and the list of
/// knowledge spaces this turn found, when they differ from what the Session's
/// profile carries.
///
/// The last two fail closed (docs/product-architecture.md, 记忆存储):
/// when they must change and no new profile can be installed, the Run is not
/// prepared, so it never goes on with what the Session had, which may be
/// another account's list. A profile Core refuses with them is tried without
/// the list and then without either first, by the Agent.
pub fn applyInstructions(
    log_sink: ?log.Sink,
    task: *task_state.Task,
    access: *task_agent_session.Access,
    effects: OperationEffects,
    interaction: task_state.PermissionInteraction,
) RunError!Installed {
    // A scheduled Run carries neither: nobody sees its cards.
    const memory: runtime.MemoryPreparation = if (interaction == .interactive)
        (if (effects.memory) |value| value.* else .off)
    else
        .off;
    const memory_key: ?[32]u8 = switch (memory) {
        .ready => |ready| ready.key,
        .off, .unavailable => null,
    };
    const found: ?*const task_state.OwnedKnowledge = if (interaction == .interactive) (if (effects.knowledge) |value| value.* else null) else null;
    const knowledge: ?[]const u8 = if (found) |value| value.section else null;
    const wanted = task_state.sectionsKey(memory_key, knowledge);
    const attached = task.runtime.attached() orelse return .{ .instructions = null, .memory = memoryLeftOut(memory) };
    const sections_change = !std.meta.eql(wanted, attached.sections_key);
    const preparation = effects.instructions orelse {
        // Only a Composition that never prepares instructions gets here,
        // and it never installed a section either.
        if (attached.sections_key != null and sections_change) return error.InvalidInput;
        return .{ .instructions = null, .memory = memoryLeftOut(memory) };
    };
    const unattended = interaction == .noninteractive;
    const candidate = switch (preparation.found) {
        .unchanged => {
            // Prepared for another kind of Run than this one: a Composition
            // bug, which must not carry the wrong section into the Run.
            if (attached.instructions) |installed| if (installed.fingerprint.unattended != unattended)
                return error.InvalidInput;
            // Control reads the files again whenever one of these sections
            // changes, so the profile can be installed whole.
            if (sections_change) return error.InvalidInput;
            return memoryKept(.{ .instructions = if (attached.instructions) |installed| installed.use else null, .memory = .off, .knowledge = knowledge != null }, memory, false);
        },
        .changed => |*value| value,
    };
    if (candidate.fingerprint.unattended != unattended) return error.InvalidInput;
    const carries = if (attached.instructions) |installed| installed.sections else false;
    // A Session without added sections needs no call to stay so.
    if (!candidate.hasDocuments() and !unattended and !carries and wanted == null and attached.sections_key == null) {
        const use = candidate.use(.{});
        attached.instructions = .{ .fingerprint = candidate.fingerprint, .use = use, .sections = false };
        return .{ .instructions = use, .memory = memoryLeftOut(memory) };
    }
    var request = candidate.instructions();
    request.memory = switch (memory) {
        .ready => |ready| ready.section,
        .off, .unavailable => null,
    };
    request.knowledge = knowledge;
    const applied = access.setInstructions(request) catch |err| switch (err) {
        error.SessionNotIdle => return error.TaskBusy,
        // The Session itself is lost, not just this update: no Run can start
        // on it. Marking it poisoned hands it to the ordinary close, and the
        // next message's recovery builds a Session that installs the files.
        error.SessionPoisoned => {
            attached.health = .session_poisoned;
            return error.SessionPoisoned;
        },
        else => {
            // The profile Core had stays, so this Run carries what the last
            // install left, which may be nothing of the user's; the
            // unchanged fingerprint makes the next turn retry.
            if (log_sink) |sink| sink.record(.warn, .@"task.instructions_update_failed", .{
                .task_id = task.durable.id,
                .@"error" = err,
                .origin = log.Origin.internal,
            });
            // That profile carries other memory or spaces than this turn's:
            // the Run does not start with it.
            if (sections_change) return err;
            // The user chose to send without a temporarily unreadable
            // project file. Falling back to an older installed project
            // section would break that choice, so this Run cannot start.
            if (preparation.must_omit_project) {
                if (attached.instructions) |installed| {
                    if (installed.use.project) |previous| {
                        if (previous.state == .applied) return err;
                    }
                }
            }
            return memoryKept(.{ .instructions = candidate.useKept(if (attached.instructions) |installed| installed.use else null), .memory = .off, .knowledge = knowledge != null }, memory, false);
        },
    };
    const use = candidate.use(applied);
    attached.instructions = .{
        .fingerprint = candidate.fingerprint,
        .use = use,
        .sections = applied.global or applied.project or unattended or applied.memory or applied.knowledge,
    };
    attached.sections_key = task_state.sectionsKey(if (applied.memory) memory_key else null, if (applied.knowledge) knowledge else null);
    if (!applied.memory) return .{ .instructions = use, .memory = memoryLeftOut(memory), .knowledge = applied.knowledge };
    return memoryKept(.{ .instructions = use, .memory = .off, .knowledge = applied.knowledge }, memory, true);
}

/// The Run carries no memory section: why, for its report.
fn memoryLeftOut(memory: runtime.MemoryPreparation) task_state.MemoryUse {
    return switch (memory) {
        .off => .off,
        .unavailable => .{ .unavailable = .store },
        .ready => .{ .unavailable = .not_installed },
    };
}

/// The Run carries the section `memory` describes, as its Session's
/// profile now does.
fn memoryKept(base: Installed, memory: runtime.MemoryPreparation, reinstalled: bool) Installed {
    var value = base;
    switch (memory) {
        .off, .unavailable => value.memory = memoryLeftOut(memory),
        .ready => |ready| {
            value.memory = .{ .applied = .{ .global = ready.global, .project = ready.project, .omitted = ready.omitted, .reinstalled = reinstalled } };
            value.project = ready.project_scope;
        },
    }
    return value;
}

/// The project instruction file this Run reports: the one its preparation
/// opened, projected like the Run's other display text. A path longer than
/// the Agent accepts is not shown at all rather than shown cut.
pub fn projectInstructionsPath(
    effects: OperationEffects,
    used: ?product_instructions.InstructionsUse,
) RunError!?[]u8 {
    const report = used orelse return null;
    if (report.project == null) return null;
    const preparation = effects.instructions orelse return null;
    const path = preparation.project_path orelse return null;
    if (path.len > product_instructions.max_path_bytes) return null;
    return (try effects.text.project(path, product_instructions.max_path_bytes, &.{}, 0)).value;
}

/// A Session refusing the effort never keeps the message from running: the
/// Run goes on at whatever effort the Session had.
pub fn applyReasoningEffort(
    log_sink: ?log.Sink,
    task: *task_state.Task,
    access: *task_agent_session.Access,
    effort: ?models_contract.ReasoningEffort,
) RunError!void {
    const value: ?agent.ReasoningEffort = if (effort) |chosen| switch (chosen) {
        inline else => |tag| @field(agent.ReasoningEffort, @tagName(tag)),
    } else null;
    access.setReasoningEffort(value) catch |err| switch (err) {
        error.SessionNotIdle => return error.TaskBusy,
        // The Session itself is lost; the ordinary close and the next
        // message's recovery deal with it, as for the instructions.
        error.SessionPoisoned => {
            if (task.runtime.attached()) |attached| attached.health = .session_poisoned;
            return error.SessionPoisoned;
        },
        else => if (log_sink) |sink| sink.record(.warn, .@"task.reasoning_effort_update_failed", .{
            .task_id = task.durable.id,
            .@"error" = err,
            .origin = log.Origin.internal,
        }),
    };
}

pub fn applyModelIntent(
    self: *Runtime,
    task: *task_state.Task,
    access: *task_agent_session.Access,
    effects: OperationEffects,
) RunError!void {
    if (task.model_intent_prepared) return error.TaskPersistenceOutcomeUnknown;
    const intent = task.durable.model_intent orelse return;
    const installed = task.runtime.execution().?;
    if (installed.model_intent_revision == intent.revision and effects.model_target == null) return;
    const target = effects.model_target orelse return error.ExecutionUnavailable;
    if (!std.mem.eql(u8, intent.model_id, target.target.model)) return error.ExecutionGenerationMismatch;
    if (!installed.servesTarget(target.facts()))
        return error.ExecutionGenerationMismatch;
    if (std.mem.eql(u8, intent.model_id, task.durable.execution_model)) {
        installed.model_intent_revision = intent.revision;
        return;
    }
    const owned_model = try self.allocator.dupe(u8, intent.model_id);
    errdefer self.allocator.free(owned_model);
    const previous = task.durable.execution_model;
    const replacement = try effects.text.project(intent.model_id, effects.limits.max_model_id_bytes, &.{installed.projectedSecret()}, previous.len);
    errdefer {
        effects.text.discardCandidate(replacement.value);
        effects.text.restorePrevious(previous.len);
    }
    // Every fallible Host allocation precedes the Session mutation.
    try access.setModel(intent.model_id);
    task.conversation_observation.forgetSize();
    task.durable.execution_model = replacement.value;
    effects.text.discardPrevious(previous);
    self.allocator.free(installed.model);
    installed.model = owned_model;
    installed.model_intent_revision = intent.revision;
}

// ---------------------------------------------------------------- protocol

// How a queued message, a continuation or an explicit command gets its Run
// (docs/product-architecture.md §1.1). Control executes the
// needs; every transition of Task's state happens here, in `step` or
// `settle`. An admission begins and ends inside one pass of the driver: it
// holds nothing of another owner's between passes.

const protocol = @import("protocol.zig");
const Leaves = runtime.Leaves;
const InputFailure = input_queue.InputFailure;

/// A queued message by its operation id: its index moves as records leave.
pub const OperationKey = struct {
    len: u8 = 0,
    bytes: [64]u8 = undefined,

    pub fn of(id: []const u8) OperationKey {
        var key: OperationKey = .{ .len = @intCast(id.len) };
        @memcpy(key.bytes[0..id.len], id);
        return key;
    }

    pub fn slice(self: *const OperationKey) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Origin = union(enum) {
    queued: OperationKey,
    /// A continuation, by its source Run.
    continuation: u64,
    /// An explicit command, which reads the result when the pass ends.
    command,
    /// Test seam: the MCP step alone.
    mcp_step,
};

pub const Stage = enum {
    /// A queued message's restore, through the restore's own admission.
    restore,
    /// A continuation's own preparation, before its batch is merged.
    continuation_binding,
    continuation_rebind,
    continuation_turn_start,
    continuation_skills,
    continuation_mcp,
    continuation_merge,
    /// Run admission, for every origin.
    entry,
    binding,
    rebind,
    gate,
    turn_start,
    skills,
    mcp,
    resources,
    persist,
};

/// What an explicit command's Run admission came to.
pub const CommandResult = union(enum) {
    started: u64,
    failed: anyerror,
    /// The Run's record was published and it could not be queued: the
    /// record is terminal, the command's input was not taken.
    published_then_failed: struct { run_id: u64, err: anyerror },
};

pub const Admission = struct {
    task_id: u64,
    origin: Origin,
    /// The binding epoch the admission was asked for.
    binding_epoch: u64,
    stage: Stage,
    awaiting: ?protocol.Ticket = null,
    plan: Runtime.BindingPlan = .keep,
    candidate: ?models_contract.OwnedSourceCandidate = null,
    /// Skill preparation completed: the ticket is released when the
    /// admission ends, whatever it ends with.
    skill_scope: bool = false,
    /// Control lent this admission Run resources.
    resources_lent: bool = false,
    /// The Skill step the last outcome asked for, taken by the next step.
    skill_action: ?Runtime.SkillPreparationAction = null,
    /// The binding epoch the continuation's own Skill preparation finished
    /// at. The Run admitted right after it, at the same epoch, takes the
    /// catalog that preparation installed instead of preparing it again.
    continuation_skills_epoch: ?u64 = null,
    /// A continuation's merged batch, owned.
    input: ?task_state.OwnedRunInput = null,
    /// The Skill an explicit command names, borrowed for the command, and
    /// what it selects in the Workspace catalog.
    command_skill: ?task_state.SkillReference = null,
    command_selection: ?task_state.SkillSelection = null,
    prepared: ?PreparedRun = null,
    /// The restore or rebind this admission asked for, while it is admitted.
    restore: ?recovery_runtime.RestoreAdmission = null,
};

fn unitOf(origin: Origin) protocol.Unit {
    return switch (origin) {
        .queued, .command, .mcp_step => .input,
        .continuation => .continuation,
    };
}

pub fn admissionFor(self: *Runtime, task_id: u64) ?*Admission {
    for (self.admissions.items) |*admission| if (admission.task_id == task_id) return admission;
    return null;
}

pub fn admissionInFlight(self: *const Runtime, task_id: u64) bool {
    for (self.admissions.items) |admission| if (admission.task_id == task_id) return true;
    return false;
}

pub fn beginAdmission(self: *Runtime, task_id: u64, origin: Origin, binding_epoch: u64, stage: Stage) *Admission {
    std.debug.assert(!admissionInFlight(self, task_id));
    self.admissions.appendAssumeCapacity(.{ .task_id = task_id, .origin = origin, .binding_epoch = binding_epoch, .stage = stage });
    return &self.admissions.items[self.admissions.items.len - 1];
}

fn endAdmission(self: *Runtime, admission: *Admission) void {
    std.debug.assert(admission.prepared == null);
    if (admission.candidate) |*candidate| candidate.deinit();
    if (admission.restore) |*restore| restore.deinit();
    if (admission.input) |*input| input.deinit(self.allocator);
    if (admission.skill_scope) if (find(self, admission.task_id)) |task| {
        task.skill_preparation = null;
    };
    const index = (@intFromPtr(admission) - @intFromPtr(self.admissions.items.ptr)) / @sizeOf(Admission);
    _ = self.admissions.swapRemove(index);
}

fn need(self: *Runtime, admission: *Admission, work: protocol.Work) protocol.Step {
    self.protocol_serial +%= 1;
    const epoch = if (find(self, admission.task_id)) |task| task.durable.binding_epoch else 0;
    const ticket: protocol.Ticket = .{ .task_id = admission.task_id, .unit = unitOf(admission.origin), .binding_epoch = epoch, .serial = self.protocol_serial };
    admission.awaiting = ticket;
    return .{ .need = .{ .ticket = ticket, .work = work } };
}

/// Whether a queued message waited through a failed rebind to the Task's
/// current intent.
fn restoreFailedFor(self: *Runtime, admission: *const Admission) bool {
    if (admission.origin != .queued) return false;
    const index = queuedIndex(self, admission) orelse return false;
    const task = find(self, admission.task_id) orelse return false;
    return input_queue.restoreFailedFor(task, &task.input_submissions.items[index]);
}

/// Where a queued message is now, or null once it left the queue.
fn queuedIndex(self: *Runtime, admission: *const Admission) ?usize {
    const task = find(self, admission.task_id) orelse return null;
    for (task.input_submissions.items, 0..) |record, index| {
        if (record.state == .waiting and std.mem.eql(u8, record.submission.operationId(), admission.origin.queued.slice())) return index;
    }
    return null;
}

/// How an admission ends, for the driver: whether it published and whether
/// this Task's pass is done.
const Ending = struct { published: bool, pass_done: bool };

fn finishEnding(self: *Runtime, admission: *Admission, ending: Ending, out: *Out) void {
    endAdmission(self, admission);
    out.published = out.published or ending.published;
    out.pass_done = ending.pass_done;
    out.changes.durable = out.changes.durable or input_queue.takeInputFailureChanges(self);
}

/// What a step or a settle reports while an admission advances.
pub const Out = struct {
    changes: protocol.DurableChanges = .{},
    published: bool = false,
    pass_done: bool = false,
    ended: bool = false,
    effects: [8]protocol.LeafEffect = undefined,
    effect_count: usize = 0,

    fn effect(self: *Out, value: protocol.LeafEffect) void {
        self.effects[self.effect_count] = value;
        self.effect_count += 1;
    }
};

/// An admission refused: what that means for its unit (Task's policy).
fn refuse(self: *Runtime, admission: *Admission, err: anyerror, out: *Out) void {
    const refusal = task_policy.admissionError(err);
    out.ended = true;
    switch (admission.origin) {
        .queued => {
            const index = queuedIndex(self, admission) orelse return finishEnding(self, admission, .{ .published = false, .pass_done = false }, out);
            // A shared Session being let go for this message is made anew soon.
            const reopening = refusal == error.RestoreBusy and if (find(self, admission.task_id)) |task| holding.lettingGo(task) else false;
            const unit: task_policy.InputUnit = if (admission.stage == .restore and !reopening) .queued_restore else .queued_run;
            switch (task_policy.dispose(unit, refusal)) {
                .wait => |reason| {
                    input_queue.recordInputWaiting(self, admission.task_id, index, reason.?);
                    finishEnding(self, admission, .{ .published = false, .pass_done = true }, out);
                },
                .fail => |failure| {
                    const blocking = if (failure.reason == .session_close_failed) self.sessionCloseBlockers().close_failed else null;
                    input_queue.failWaitingInput(self, admission.task_id, index, .{
                        // No close failed: a shared conversation was not let go
                        // of, and there is nothing to retry but the message.
                        .reason = if (failure.reason == .session_close_failed and blocking == null) .shared_conversation_unavailable else failure.reason,
                        .cause = err,
                        .blocking_task_id = blocking,
                    });
                    finishEnding(self, admission, .{ .published = true, .pass_done = false }, out);
                },
            }
        },
        .continuation => |source_id| {
            const unit: task_policy.InputUnit = switch (admission.stage) {
                .continuation_binding, .continuation_rebind => .continuation_binding,
                .continuation_turn_start, .continuation_skills, .continuation_mcp => .continuation_preparation,
                else => .continuation_run,
            };
            switch (task_policy.dispose(unit, refusal)) {
                .wait => finishEnding(self, admission, .{ .published = false, .pass_done = true }, out),
                .fail => |failure| {
                    self.recordContinuationFailed(admission.task_id, .{ .reason = failure.reason, .cause = failure.cause });
                    if (unit == .continuation_run)
                        input_queue.finishInputContinuation(self, admission.task_id, source_id, failure.reason)
                    else
                        _ = input_queue.cancelInputContinuation(self, admission.task_id, source_id, failure.reason);
                    finishEnding(self, admission, .{ .published = true, .pass_done = false }, out);
                },
            }
        },
        .command, .mcp_step => {
            self.command_result = .{ .failed = err };
            finishEnding(self, admission, .{ .published = false, .pass_done = true }, out);
        },
    }
}

/// The next need of an admission, or how it ends.
pub fn admissionStep(self: *Runtime, admission: *Admission, facts: *const protocol.TaskFacts, leaves: Leaves, out: *Out) ?protocol.Step {
    std.debug.assert(admission.awaiting == null);
    const task_id = admission.task_id;
    while (true) switch (admission.stage) {
        .restore, .continuation_rebind, .rebind => {
            // As the restore and rebind entries were asked: at the Task's
            // binding epoch now.
            const epoch = if (find(self, task_id)) |task| task.durable.binding_epoch else 0;
            if (admission.restore == null) admission.restore = recovery_runtime.RestoreAdmission.init(task_id, epoch, if (admission.stage == .restore) .queued else rebind: {
                const candidate = admission.candidate.?;
                admission.candidate = null;
                break :rebind .{ .rebind = .{
                    .candidate = candidate,
                    .continuation_source_id = if (admission.stage == .continuation_rebind) admission.origin.continuation else null,
                } };
            });
            var published = false;
            const result = recovery_runtime.restoreStep(self, &admission.restore.?, facts, leaves, &published);
            out.published = out.published or published;
            switch (result) {
                .need => |work| return need(self, admission, work),
                .ended => |end| {
                    finishRestore(self, admission, end, out);
                    return null;
                },
            }
        },
        .continuation_binding, .binding => {
            const plan = self.bindingPlan(task_id, facts.binding orelse .{ .authorized = false });
            admission.plan = plan;
            switch (plan) {
                .blocked => |reason| {
                    refuse(self, admission, switch (reason) {
                        .unknown_task => error.UnknownTask,
                        .intent_unconfirmed => error.TaskPersistenceOutcomeUnknown,
                        .authorization, .model_unavailable => error.ExecutionUnavailable,
                    }, out);
                    return null;
                },
                .keep => admission.stage = if (admission.stage == .binding) .gate else .continuation_turn_start,
                .rebind => if (restoreFailedFor(self, admission)) {
                    // This message waited through a rebind to this intent
                    // that failed before its target was confirmed. It fails
                    // as a capped preparation does (`binding_unavailable`)
                    // and keeps its retry; the user's retry, a new message
                    // or another intent rebinds once more.
                    refuse(self, admission, error.ExecutionUnavailable, out);
                    return null;
                } else return need(self, admission, .{ .resolve_binding = .{} }),
                .renew, .set_model, .restore => return need(self, admission, .{ .resolve_binding = .{} }),
            }
        },
        .continuation_turn_start, .turn_start => {
            const task = find(self, task_id) orelse return refused(self, admission, error.UnknownTask, out);
            // Scheduled occurrences have no person to answer and already
            // carry only the global instruction file through their existing
            // noninteractive preparation. They do not scan a working folder.
            if (task.durable.permission_interaction != .interactive) {
                admission.stage = if (admission.stage == .turn_start) .skills else .continuation_skills;
                continue;
            }
            var request: protocol.TurnStartRequest = .{
                .workspace_id = task.durable.workspace_id,
                .workspace_epoch = task.durable.workspace_epoch,
                .binding_epoch = admission.binding_epoch,
                .unattended = task.durable.permission_interaction == .noninteractive,
                .identity = switch (admission.origin) {
                    .queued => |key| .{ .queued = .{ .bytes = key.bytes, .len = key.len } },
                    .continuation => |id| .{ .continuation = id },
                    .command, .mcp_step => .command,
                },
            };
            if (admission.origin == .queued) {
                const index = queuedIndex(self, admission) orelse return refused(self, admission, error.InvalidInput, out);
                const record = &task.input_submissions.items[index];
                if (record.payload) |payload| if (payload.input == .multimodal) {
                    for (payload.input.multimodal.attachments) |part| if (part.referenced) {
                        request.references[request.reference_count] = part.resource_id;
                        request.reference_count += 1;
                    };
                };
            }
            return need(self, admission, .{ .prepare_turn_start = request });
        },
        .continuation_skills, .skills => {
            if (admission.stage == .skills and admission.continuation_skills_epoch == admission.binding_epoch) {
                finishSkills(admission);
                continue;
            }
            const action = admission.skill_action orelse self.advanceSkillPreparation(task_id, admission.binding_epoch, .inspect) catch |err| {
                refuse(self, admission, err, out);
                return null;
            };
            admission.skill_action = null;
            if (skillNeed(self, admission, action)) |step| return step;
        },
        .continuation_mcp, .mcp => {
            const held = self.mcpUpdateFacts(task_id, admission.binding_epoch) catch |err| {
                refuse(self, admission, err, out);
                return null;
            };
            return need(self, admission, .{ .prepare_mcp_reference = .{ .held_digest = held.digest } });
        },
        .continuation_merge => {
            switch (input_queue.prepareInputContinuation(self, task_id, leaves.operation.limits.max_user_message_bytes)) {
                .wait => {
                    finishEnding(self, admission, .{ .published = false, .pass_done = true }, out);
                    out.ended = true;
                    return null;
                },
                .ended => {
                    finishEnding(self, admission, .{ .published = true, .pass_done = false }, out);
                    out.ended = true;
                    return null;
                },
                .ready => |batch| {
                    admission.input = batch.input;
                    admission.binding_epoch = batch.binding_epoch;
                    admission.stage = .entry;
                },
            }
        },
        .entry => {
            if (facts.shutting_down) return refused(self, admission, error.ExecutorShuttingDown, out);
            if (inputContinuation(self, task_id) != null) return refused(self, admission, error.TaskBusy, out);
            const task = find(self, task_id) orelse return refused(self, admission, error.UnknownTask, out);
            if (admission.binding_epoch == 0 or admission.binding_epoch != task.durable.binding_epoch)
                return refused(self, admission, error.BindingEpochMismatch, out);
            const run_facts = self.runAdmissionFacts(task_id) catch |err| return refused(self, admission, err, out);
            if (facts.workspace == .refused) return refused(self, admission, error.TaskClosing, out);
            if (run_facts.validate_binding) self.validateExecutionBinding(task_id) catch |err| return refused(self, admission, err, out);
            admission.stage = .binding;
        },
        .gate => {
            const task = find(self, task_id) orelse return refused(self, admission, error.UnknownTask, out);
            if (!Runtime.continuationAdmitted(task, facts.authority.shutting_down, self.recoveryProjectionWithAuthority(task, facts.authority)))
                return refused(self, admission, error.TaskClosing, out);
            switch (facts.workspace) {
                .available => {},
                .refused => |err| return refused(self, admission, err, out),
            }
            if (admission.command_skill) |reference| {
                const catalog = switch (facts.workspace_catalog) {
                    .projection => |value| value,
                    .refused => |err| return refused(self, admission, err, out),
                };
                admission.command_selection = selectSkillReference(reference, catalog) catch |err| return refused(self, admission, err, out);
            }
            admission.stage = .turn_start;
        },
        .resources => {
            const task = find(self, task_id) orelse return refused(self, admission, error.UnknownTask, out);
            admission.resources_lent = true;
            return need(self, admission, .{ .gather_run_resources = .{
                .workspace_id = task.durable.workspace_id,
                .workspace_epoch = task.durable.workspace_epoch,
                .video = task.durable.permission_interaction == .interactive,
                .command_input = admission.origin == .command,
            } });
        },
        .persist => return need(self, admission, .{ .persist = .projection_before_submit }),
    };
}

fn refused(self: *Runtime, admission: *Admission, err: anyerror, out: *Out) ?protocol.Step {
    refuse(self, admission, err, out);
    return null;
}

/// The Skill step an action asks for, or null when preparation is done and
/// the admission moved on.
fn skillNeed(self: *Runtime, admission: *Admission, action: Runtime.SkillPreparationAction) ?protocol.Step {
    switch (action) {
        .done => {
            finishSkills(admission);
            return null;
        },
        .install => {
            const task = find(self, admission.task_id).?;
            return need(self, admission, .{ .prepare_skills = .{ .install = .{ .workspace_id = task.durable.workspace_id, .workspace_epoch = task.durable.workspace_epoch } } });
        },
        .start => |scope| return need(self, admission, .{ .prepare_skills = .{ .start = .{ .workspace_id = scope.workspace_id, .workspace_epoch = scope.workspace_epoch } } }),
        .restart => |scope| return need(self, admission, .{ .prepare_skills = .{ .restart = .{ .workspace_id = scope.workspace_id, .workspace_epoch = scope.workspace_epoch } } }),
        .poll => |poll| return need(self, admission, .{ .prepare_skills = .{ .poll = .{
            .scope = .{ .workspace_id = poll.workspace.workspace_id, .workspace_epoch = poll.workspace.workspace_epoch },
            .generation = poll.generation,
        } } }),
    }
}

/// Skill preparation is done. Only a Run's own admission releases its
/// ticket when it ends; a continuation's preparation leaves it for the Run.
fn finishSkills(admission: *Admission) void {
    if (admission.stage == .skills) {
        admission.skill_scope = true;
        admission.stage = .mcp;
    } else {
        admission.continuation_skills_epoch = admission.binding_epoch;
        admission.stage = .continuation_mcp;
    }
}

/// Takes what Control did for the admission's need.
pub fn admissionSettle(self: *Runtime, admission: *Admission, outcome: protocol.Outcome, leaves: Leaves, out: *Out) void {
    admission.awaiting = null;
    const task_id = admission.task_id;
    switch (admission.stage) {
        .restore, .continuation_rebind, .rebind => {
            var published = false;
            const end = recovery_runtime.restoreSettle(self, &admission.restore.?, outcome, leaves, &published);
            out.published = out.published or published;
            if (end) |value| finishRestore(self, admission, value, out);
        },
        .continuation_binding, .binding => switch (outcome.binding) {
            .refused => |err| refuse(self, admission, err, out),
            .candidate => |result| {
                admission.candidate = result.value;
                settleBinding(self, admission, leaves, out);
            },
        },
        .continuation_turn_start, .turn_start => switch (outcome.turn_start) {
            .ready => admission.stage = if (admission.stage == .turn_start) .skills else .continuation_skills,
            .pending => refuse(self, admission, error.CatalogLoading, out),
            .missing_reference => {
                if (admission.origin == .queued) {
                    _ = input_queue.stopQueuedInput(self, task_id, admission.origin.queued.slice());
                    out.published = true;
                    out.ended = true;
                    finishEnding(self, admission, .{ .published = true, .pass_done = true }, out);
                } else refuse(self, admission, error.UnknownAttachment, out);
            },
            .refused => |err| refuse(self, admission, err, out),
        },
        .continuation_skills, .skills => settleSkills(self, admission, outcome.skills, out),
        .continuation_mcp, .mcp => settleMcp(self, admission, outcome.mcp, out),
        .resources => switch (outcome.run_resources) {
            .refused => |err| {
                out.effect(.release_run_resources);
                admission.resources_lent = false;
                refuse(self, admission, err, out);
            },
            .ready => |resources| openRun(self, admission, resources, leaves, out),
        },
        .persist => switch (outcome.persist) {
            .failed => |err| {
                var prepared = admission.prepared.?;
                admission.prepared = null;
                if (admission.origin == .continuation) input_queue.markInputTransferred(self, task_id, admission.origin.continuation, null);
                prepared.rollback();
                out.effect(.release_run_resources);
                admission.resources_lent = false;
                refuse(self, admission, err, out);
            },
            .committed => submitRun(self, admission, leaves, out),
            // A Run's projection is an ordinary write: never captured for
            // the approval lane, never refused as busy.
            .writer_busy, .capture => unreachable,
        },
        .continuation_merge, .entry, .gate => unreachable,
    }
}

/// A restore or rebind the admission asked for has ended.
fn finishRestore(self: *Runtime, admission: *Admission, end: recovery_runtime.RestoreEnd, out: *Out) void {
    switch (end) {
        .refused => |err| refuse(self, admission, err, out),
        .started => switch (admission.stage) {
            .restore => {
                // The restore started; the message waits for it.
                out.published = true;
                if (queuedIndex(self, admission)) |index| input_queue.recordInputWaiting(self, admission.task_id, index, .session_recovering);
                out.ended = true;
                finishEnding(self, admission, .{ .published = true, .pass_done = true }, out);
            },
            .rebind => {
                out.published = true;
                refuse(self, admission, error.RestoreBusy, out);
            },
            .continuation_rebind => {
                out.published = true;
                out.ended = true;
                finishEnding(self, admission, .{ .published = true, .pass_done = true }, out);
            },
            else => unreachable,
        },
    }
}

fn settleBinding(self: *Runtime, admission: *Admission, leaves: Leaves, out: *Out) void {
    const task_id = admission.task_id;
    const adoption = model_binding.adoptCandidate(self, task_id, admission.plan, admission.candidate.?.input(), leaves.operation) catch |err|
        return refuse(self, admission, err, out);
    if (adoption == .keep) {
        admission.candidate.?.deinit();
        admission.candidate = null;
        admission.plan = .keep;
    }
    const continuation = admission.stage == .continuation_binding;
    if (admission.plan == .rebind) {
        if (admission.origin == .queued) {
            const index = queuedIndex(self, admission) orelse return refuse(self, admission, error.InvalidInput, out);
            if (!input_queue.beginInputPreparation(self, task_id, index)) return refuse(self, admission, error.ExecutionUnavailable, out);
        }
        admission.stage = if (continuation) .continuation_rebind else .rebind;
        return;
    }
    admission.stage = if (continuation) .continuation_turn_start else .gate;
}

fn settleSkills(self: *Runtime, admission: *Admission, result: protocol.SkillStepResult, out: *Out) void {
    const task_id = admission.task_id;
    const epoch = admission.binding_epoch;
    const next: Runtime.SkillPreparationResult = switch (result) {
        .refused => |err| return refuse(self, admission, err, out),
        .started => |generation| blk: {
            out.published = true;
            break :blk .{ .started = generation };
        },
        .restarted => |generation| .{ .restarted = generation },
        .pending => .pending,
        .stale => .stale,
        .ready => .ready,
        .unavailable => .unavailable,
        .install => |offer| {
            const installed = self.installCatalog(task_id, epoch, offer) catch |err|
                return refuse(self, admission, err, out);
            if (installed) |bytes| {
                out.effect(.{ .catalog_installed = bytes });
                out.published = true;
            }
            finishSkills(admission);
            return;
        },
    };
    const action = self.advanceSkillPreparation(task_id, epoch, next) catch |err| return refuse(self, admission, err, out);
    switch (action) {
        .done => finishSkills(admission),
        // A further Skill step: the next `step` asks for it.
        .start, .restart, .poll, .install => admission.skill_action = action,
    }
}

fn settleMcp(self: *Runtime, admission: *Admission, result: protocol.McpReferenceResult, out: *Out) void {
    const task_id = admission.task_id;
    const epoch = admission.binding_epoch;
    const next_stage: Stage = if (admission.stage == .mcp) .resources else .continuation_merge;
    switch (result) {
        .refused => |err| return refuse(self, admission, err, out),
        .unchanged => |authority| {
            const held = self.mcpUpdateFacts(task_id, epoch) catch |err| return refuse(self, admission, err, out);
            if (held.authority != authority) {
                self.noteTaskMcp(task_id, held.digest.?, authority);
                out.published = true;
            }
        },
        .replace => |replacement| {
            self.updateTaskMcp(task_id, epoch, replacement.selection, replacement.digest, replacement.authority) catch |err| {
                out.effect(.discard_mcp_reference);
                switch (err) {
                    // The Session keeps the selection it had, and the Run goes
                    // with that: it never waits for the connectors. Where that
                    // one has, or may have, what the user took away, the Run
                    // goes without any.
                    error.StaleMcpSelection, error.InvalidMcpSelection, error.McpNotRefreshed, error.McpCheckpointBudgetRequired, error.McpSelectionUpdateFailed => {
                        if (err == error.InvalidMcpSelection or err == error.McpNotRefreshed)
                            out.effect(.recover_expired_mcp_catalog);
                        if (replacement.removes) {
                            self.updateTaskMcp(task_id, epoch, null, replacement.empty_digest, .unavailable) catch |fallback| return refuse(self, admission, switch (fallback) {
                                error.InvalidMcpSelection, error.McpNotRefreshed, error.McpCheckpointBudgetRequired, error.McpSelectionUpdateFailed => error.McpSelectionUpdateFailed,
                                error.SessionNotIdle => error.TaskBusy,
                                else => fallback,
                            }, out);
                            out.effect(.install_no_mcp_reference);
                            out.published = true;
                        }
                    },
                    error.SessionNotIdle => return refuse(self, admission, error.TaskBusy, out),
                    else => return refuse(self, admission, err, out),
                }
                return mcpDone(self, admission, next_stage, out);
            };
            out.effect(.install_mcp_reference);
            out.published = true;
        },
    }
    mcpDone(self, admission, next_stage, out);
}

fn mcpDone(self: *Runtime, admission: *Admission, next_stage: Stage, out: *Out) void {
    out.effect(.mark_mcp_run_starting);
    admission.stage = next_stage;
    if (admission.origin == .mcp_step) {
        self.command_result = .{ .started = 0 };
        out.ended = true;
        finishEnding(self, admission, .{ .published = out.published, .pass_done = true }, out);
    }
}

fn openRun(self: *Runtime, admission: *Admission, resources: protocol.RunResources, leaves: Leaves, out: *Out) void {
    const task_id = admission.task_id;
    const input: input_queue.WaitingInput = switch (admission.origin) {
        .queued => blk: {
            const index = queuedIndex(self, admission) orelse return releaseAndRefuse(self, admission, error.InvalidInput, out);
            break :blk input_queue.borrowWaitingInput(self, task_id, index) orelse return releaseAndRefuse(self, admission, error.InvalidInput, out);
        },
        .continuation => .{ .input = admission.input.?.input, .skill_selection = null },
        .command => .{ .input = resources.command_input.?, .skill_selection = admission.command_selection },
        .mcp_step => unreachable,
    };
    const catalog = self.catalogProjection(task_id) orelse return releaseAndRefuse(self, admission, error.UnknownTask, out);
    const task_input = compileSkillInput(input.input, input.skill_selection, catalog) catch |err| return releaseAndRefuse(self, admission, err, out);
    var effects = leaves.operation;
    effects.prepared_input = task_input;
    effects.image_execution = resources.image;
    effects.video_execution = resources.video;
    effects.audio_execution = resources.audio;
    effects.file_delivery = resources.delivery;
    effects.model_target = if (admission.candidate) |*candidate| candidate.input() else null;
    effects.reasoning_effort = resources.reasoning_effort;
    effects.instructions = resources.instructions;
    effects.memory = resources.memory;
    effects.knowledge = resources.knowledge;
    const prepared = switch (admission.origin) {
        .queued => startWaitingRun(self, task_id, queuedIndex(self, admission).?, leaves.workspace_order, effects),
        .continuation => |source_id| startInputContinuation(self, task_id, admission.binding_epoch, source_id, task_input, leaves.workspace_order, effects),
        .command => startRun(self, task_id, admission.binding_epoch, task_input, .user, leaves.workspace_order, effects),
        .mcp_step => unreachable,
    } catch |err| return releaseAndRefuse(self, admission, err, out);
    admission.prepared = prepared;
    if (admission.origin == .continuation) input_queue.markInputTransferred(self, task_id, admission.origin.continuation, prepared.id());
    admission.stage = .persist;
}

fn releaseAndRefuse(self: *Runtime, admission: *Admission, err: anyerror, out: *Out) void {
    out.effect(.release_run_resources);
    admission.resources_lent = false;
    refuse(self, admission, err, out);
}

fn submitRun(self: *Runtime, admission: *Admission, leaves: Leaves, out: *Out) void {
    const task_id = admission.task_id;
    var prepared = admission.prepared.?;
    admission.prepared = null;
    const irreversible = prepared.effects.run_acceptance.irreversible;
    const submitted = prepared.submit();
    // Published either way: a Run that could not be queued still has its
    // reserved record, now terminal (published_then_failed).
    out.effect(.commit_run_resources);
    admission.resources_lent = false;
    out.published = true;
    const run_id = submitted catch |err| blk: {
        out.effect(.commit_history_now);
        switch (admission.origin) {
            .queued, .continuation => break :blk prepared.id(),
            .mcp_step => unreachable,
            .command => if (irreversible) break :blk prepared.id() else {
                self.command_result = .{ .published_then_failed = .{ .run_id = prepared.id(), .err = err } };
                out.ended = true;
                return finishEnding(self, admission, .{ .published = true, .pass_done = true }, out);
            },
        }
    };
    switch (admission.origin) {
        .queued => if (queuedIndex(self, admission)) |index|
            input_queue.finishWaitingInput(self, task_id, index, run_id, null, leaves.operation.release),
        .continuation => |source_id| input_queue.finishInputContinuation(self, task_id, source_id, null),
        .command => self.command_result = .{ .started = run_id },
        .mcp_step => unreachable,
    }
    out.ended = true;
    finishEnding(self, admission, .{ .published = true, .pass_done = admission.origin == .command }, out);
}

/// A ticket that no longer names a need: release what the outcome carries.
pub fn releaseOutcome(outcome: protocol.Outcome, port: ?agent.RuntimePort, out: *Out) void {
    switch (outcome) {
        .binding => |result| switch (result) {
            .candidate => |value| {
                var candidate = value.value;
                candidate.deinit();
            },
            .refused => {},
        },
        .mcp => |result| if (result == .replace) out.effect(.discard_mcp_reference),
        .run_resources => |result| if (result == .ready) out.effect(.release_run_resources),
        .restore_inputs => |result| recovery_runtime.releaseRestoreInputs(result, port),
        .persist => |result| if (result == .capture) recovery_runtime.releaseAttemptOutcome(outcome, port),
        // None holds anything to release: a catalog offer is lent.
        .turn_start, .skills, .removal, .deletion_mark, .retirement, .initial_catalog => {},
    }
}
