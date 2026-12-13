//! How a Task's Run or compaction is prepared, reserved and started
//! (docs/plans/product-owner-architecture.md §5.1): the input it compiles,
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
const owned_task_execution = @import("product_task_execution_binding");
const input_queue = @import("input_queue.zig");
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
    // The Session is idle and stays so until the Run is prepared: the one
    // place a changed instruction file reaches this Run and not a later one.
    const instructions_used = try applyInstructions(self.log_sink, task, &access, effects, interaction);
    const execution = try taskExecutionInput(task);
    var input_parts: [agent.multimodal_input_limits.max_parts]agent.InputPart = undefined;
    var input_arena = std.heap.ArenaAllocator.init(self.allocator);
    defer input_arena.deinit();
    const image_input = models_contract.declaredFacts(execution.target.model_declarations, execution.target.model).image_input;
    const agent_input = try validateRunInput(task, input, effects.limits, &input_parts, null, if (image_input == false) input_arena.allocator() else null);
    const input_bytes = try checkInputBudget(self.log_sink, task_id, null, agent_input, effects.limits);
    const image = if (effects.image_execution) |owned| if (owned.*) |*value| value.input() else null else null;
    const video = if (effects.video_execution) |owned| if (owned.*) |*value| value.input() else null else null;
    const delivery = if (effects.file_delivery) |owned| if (owned.*) |value| value.input else null else null;
    var mcp_installation = effects.mcp_installation;
    if (mcp_installation) |*value| value.task_id = task.durable.id;
    // The Session is idle here and stays so until the Run is prepared, so
    // this is the one place where the Conversation this input is about to
    // enter can be named. Both numbers come from one read.
    const bounds: ?agent.ConversationBounds = access.conversationBounds() catch null;
    if (bounds) |observed| if (observed.compact_boundary > task.durable.compact_boundary) {
        task.durable.compact_boundary = observed.compact_boundary;
    };
    const rewind = if (origin == .queued)
        task.input_submissions.items[origin.queued].rewind_to_position
    else
        null;
    var rewound = false;
    if (rewind) |position| {
        const outcome = access.rewindToUserMessage(position) catch |err| switch (err) {
            // Core quiescence is the one condition Product cannot observe
            // perfectly from its own facts. Being told to wait is not a
            // reason to destroy the user's edited message: the queue
            // treats this as busy and comes back.
            error.SessionNotIdle => return error.TaskBusy,
            else => |other| return other,
        };
        switch (outcome) {
            // `unchanged` is the Conversation already ending where the
            // rerun needs it to: the edited Run's input never reached
            // Core. Its turns still leave Product history below.
            .rewound, .unchanged => rewound = true,
            .refused => |refusal| return switch (refusal.refusal) {
                .compacted => error.RewindCompacted,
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
    // A rewind is only as durable as the Run that performs it, and from
    // here on any failure leaves no such Run. Poisoning the attachment
    // closes this Session so the next operation restores the committed
    // checkpoint, which predates the rewind and puts the dropped turns
    // back. Product history recorded nothing, so the two agree again.
    errdefer if (rewound) if (task.runtime.attached()) |attached| {
        attached.health = .session_poisoned;
    };
    var readers = if (effects.file_readers) |prep| try prep.prepare_fn(prep.context, prep.workspace_root, task, task.runtime.execution().?, input) else null;
    defer if (readers) |*value| value.deinit();
    const run_id = try access.prepareRunWithReaders(agent_input, image, delivery, mcp_installation, video, if (readers) |value| value.vision else null, if (readers) |value| value.office else null);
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
    run_record.file_readers = readers;
    readers = null;
    run_record.id = run_id;
    run_record.host_input_bytes = input_bytes;
    run_record.durable_budget = effects.limits.durable_budget;
    run_record.instructions = instructions_used;
    run_record.instructions_project_path = try projectInstructionsPath(effects, instructions_used);
    // A rewind leaves the Conversation ending just below the position it
    // named, so the input takes that position exactly. Everything from
    // there on is out of the Conversation, and attributing it to this Run
    // is what makes the two durable together.
    run_record.conversation_position = if (rewind) |position| position else if (bounds) |observed|
        observed.message_count + 1
    else
        null;
    if (rewound) supersedeFrom(self, task, rewind.?, run_id);
    if (origin == .queued) run_record.submission = task.input_submissions.items[origin.queued].submission;
    if (effects.image_execution) |owned| {
        run_record.image_execution = owned.*;
        owned.* = null;
    }
    if (effects.video_execution) |owned| {
        run_record.video_execution = owned.*;
        owned.* = null;
    }
    if (effects.file_delivery) |owned| {
        run_record.file_delivery = owned.*;
        owned.* = null;
        if (run_record.file_delivery != null) {
            run_record.execution.?.tracked_outputs = captureTrackedOutputs(self.allocator, task) catch &.{};
        }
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
        .run_trace = effects.worker.run_trace,
        .lease = run_lease.take(),
        .checkpoint_lease = checkpoint_lease.take(),
        .notifier = effects.worker.notifier,
        .projector = effects.worker.projector,
        .completion_factory = effects.worker.completion_factory,
        .checkpoint = effects.worker.checkpoint,
    };
    run_lease_owned = false;
    checkpoint_lease_owned = false;
    if (run_record.execution.?.automatic_title.state.load(.acquire) == .pending) {
        job.title_execution = owned_task_execution.OwnedTaskExecution.cloneTarget(self.allocator, .{
            .provider_id = execution.target.provider_id,
            .protocol = execution.target.protocol,
            .base_url = execution.target.base_url,
            .model = execution.target.model,
        }, execution.execution_generation) catch null;
        if (job.title_execution != null)
            job.title_credential = task.runtime.execution().?.reader(effects.worker.checkpoint.io) catch null;
        if (job.title_execution == null or job.title_credential == null)
            run_record.execution.?.automatic_title.state.store(.ready, .release);
    }
    run_record.execution.?.checkpoint_export_context = .{
        .task_id = task.durable.id,
        .binding_epoch = task.durable.binding_epoch,
        .terminal_kind = .run,
        .terminal_id = run_id,
        .last_run_id = run_id,
        .last_compact_id = task_policy.lastConversationCompactId(task),
        .model = run_record.execution_model,
    };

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
    };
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
        .text => unreachable,
        .skill => |value| {
            if (!std.mem.eql(u8, &intent.argument_shape, &product_skill.catalog.argumentShape(skill)))
                return error.InvalidSkillArguments;
            return .{ .skill = .{
                .skill_id = skill.skill_id,
                .catalog_revision = current.revision,
                .selection_revision = selection_revision,
                .argument_values = value.argument_values,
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
        .skill => |skill| blk: {
            var size: u64 = skill.skill_id.len + skill.catalog_revision.len;
            for (skill.argument_values) |arg| size += arg.len;
            break :blk size;
        },
        .multimodal => |multi| blk: {
            var size: u64 = if (multi.selected_skill) |skill| try agent.multimodal.selectedSkillTextSize(skill) + agent.multimodal.selected_skill_block_label.len else 0;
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

pub fn validateRunInput(
    task: *const task_state.Task,
    input: RunInput,
    limits: OperationLimits,
    parts: *[agent.multimodal_input_limits.max_parts]agent.InputPart,
    input_catalog: ?product_skill.catalog.CatalogProjection,
    image_reference_allocator: ?std.mem.Allocator,
) RunError!agent.RunInput {
    return switch (input) {
        .text => |value| .{ .text = value },
        .multimodal => |multimodal| blk: {
            if (multimodal.attachments.len == 0) return error.InvalidRunInput;
            var part_count: usize = 0;
            if (multimodal.text.len != 0) {
                parts[part_count] = .{ .text = multimodal.text };
                part_count += 1;
            }
            if (multimodal.attachments.len > parts.len - part_count)
                return error.RunInputTooLarge;
            for (multimodal.attachments) |item| {
                if (part_count >= parts.len) return error.RunInputTooLarge;
                if (item.kind == .image) {
                    if (image_reference_allocator) |allocator| {
                        const reference = if (item.reference.len != 0)
                            try std.mem.concat(allocator, u8, &.{ item.reference, "\n这是一张图片，你无法直接查看；需要时用 ViewImage 查看，传入上面的路径和你的问题。" })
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
            break :blk .{ .multimodal = .{
                .text = text,
                .attachments = records,
                .skill = skill,
                .redacted = redacted,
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
            break :blk .{ .skill = .{
                .skill_id = selected.record.skill_id,
                .catalog_revision = selected.record.catalog_revision,
                .invocation_name = selected.record.invocation_name,
                .display_name = selected.record.display_name,
                .argument_values = values,
                .redacted = redacted,
            } };
        },
    };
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
/// position, so it is left alone rather than guessed at.
pub fn supersedeFrom(self: *Runtime, task: *task_state.Task, position: u64, by_run_id: u64) void {
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        if (run.id == by_run_id or run.superseded_by_run_id != null) continue;
        const recorded = run.conversation_position orelse continue;
        if (recorded < position) continue;
        run.superseded_by_run_id = by_run_id;
        run.noteProjectionChange();
        // The one explicit resend a retired message gets is offered in its own
        // turn's card, and this turn no longer has one. Nothing can reach that
        // text again, so it is released here instead of being held for a
        // resend that can never be offered.
        for (run.additional_inputs) |*input| if (input.*) |*record| self.releaseAdditionalRetryText(record);
    }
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
    const initial_credentials = [3][]const u8{
        execution.projectedKey(),
        if (effects.image_execution) |owned| if (owned.*) |*image| image.candidate.input().bearer else &.{} else &.{},
        if (effects.video_execution) |owned| if (owned.*) |*video| video.candidate.input().bearer else &.{} else &.{},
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
    run_execution.* = .{};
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
    clean.file_readers = null;
    clean.file_delivery = null;
    clean.mcp_installation = null;
    return clean;
}

/// Installs this turn's user instructions in the idle Session and says what
/// the Run carries. Nothing about the user's files stops a Run: a file that
/// cannot be read or that Core refuses is left out, and a Session that cannot
/// be updated keeps what it had. A busy Session defers the Run, and a Session
/// lost on the way fails it, as any other use of a lost Session would.
pub fn applyInstructions(
    log_sink: ?log.Sink,
    task: *task_state.Task,
    access: *task_agent_session.Access,
    effects: OperationEffects,
    interaction: task_state.PermissionInteraction,
) RunError!?product_instructions.InstructionsUse {
    const preparation = effects.instructions orelse return null;
    const attached = task.runtime.attached() orelse return null;
    const unattended = interaction == .noninteractive;
    const candidate = switch (preparation.found) {
        .unchanged => {
            // Prepared for another kind of Run than this one: a Composition
            // bug, which must not carry the wrong section into the Run.
            if (attached.instructions) |installed| if (installed.fingerprint.unattended != unattended)
                return error.InvalidInput;
            return if (attached.instructions) |installed| installed.use else null;
        },
        .changed => |*value| value,
    };
    if (candidate.fingerprint.unattended != unattended) return error.InvalidInput;
    const carries = if (attached.instructions) |installed| installed.sections else false;
    // A Session without added sections needs no call to stay so.
    if (!candidate.hasDocuments() and !unattended and !carries) {
        const use = candidate.use(.{});
        attached.instructions = .{ .fingerprint = candidate.fingerprint, .use = use, .sections = false };
        return use;
    }
    const applied = access.setInstructions(candidate.instructions()) catch |err| switch (err) {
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
            return candidate.useKept(if (attached.instructions) |installed| installed.use else null);
        },
    };
    const use = candidate.use(applied);
    attached.instructions = .{
        .fingerprint = candidate.fingerprint,
        .use = use,
        .sections = applied.global or applied.project or unattended,
    };
    return use;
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
    task.durable.execution_model = replacement.value;
    effects.text.discardPrevious(previous);
    self.allocator.free(installed.model);
    installed.model = owned_model;
    installed.model_intent_revision = intent.revision;
}
