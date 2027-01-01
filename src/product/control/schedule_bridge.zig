//! Schedule ↔ Task in Product Control (docs/product-architecture.md
//! §2.3): one Account sample for a Schedule call, what a definition and a
//! due binding are checked against across aggregates, the Task callbacks
//! Schedule's transaction calls, the scheduled launch, and the translation of
//! Task and Workspace facts into Schedule's vocabulary.

const std = @import("std");
const control = @import("runtime.zig");
const Runtime = control.Runtime;
const Error = control.Error;
const account_contract = @import("metawork_account_contract");
const models_contract = @import("metawork_product_models_contract");
const models_aggregate = @import("metawork_product_models");
const product_schedule = @import("metawork_product_schedule");
const product_task = @import("metawork_product_task");
const task_runtime = product_task;
const ApprovalMode = control.ApprovalMode;
const RunOutcome = control.RunOutcome;
const NewTaskModelSelectionInput = control.NewTaskModelSelectionInput;
const ScheduledTaskBindingInput = control.ScheduledTaskBindingInput;
const ScheduledTaskDefinitionInput = control.ScheduledTaskDefinitionInput;
const PreparedAutomaticBinding = control.PreparedAutomaticBinding;
const PreparedTaskCreate = control.PreparedTaskCreate;
const redactFixedWidthNoFail = control.redactFixedWidthNoFail;
const ignoreTaskWorkspaceOrder = Runtime.ignoreTaskWorkspaceOrder;

/// One Account sample for one Schedule call: every definition it judges,
/// the timer it arms and the projection it writes see the same
/// authorization. A run then meets the Task's own admission, which reads
/// the Account again.
pub const ScheduleAuthority = struct {
    control: *Runtime,
    use: ?account_contract.Authorization.Use,

    pub fn binding(self: *const ScheduleAuthority) product_schedule.ExecutionBinding {
        return .{
            // While the automatic root is looked for, what is due waits: that
            // nobody knows yet changes no plan.
            .available = !self.control.shutting_down and self.control.skill.identitySourceTrusted() and
                !self.control.workspace.automaticRootChecking(),
            .automatic_workspace_available = self.control.automaticWorkspacesAvailable(),
            .context = self,
            .admit_fn = admit,
            .effort_fn = effort,
        };
    }

    fn effort(context: ?*const anyopaque, binding_value: product_schedule.ModelBinding) ?models_contract.ReasoningEffort {
        const self: *const ScheduleAuthority = @ptrCast(@alignCast(context.?));
        const kept = binding_value.reasoning_effort orelse .unset;
        return self.control.custom_providers.reasoningEffortToApply(binding_value.model_ref, kept.chosen());
    }

    fn admit(context: ?*const anyopaque, binding_value: product_schedule.ModelBinding) product_schedule.Admission {
        const self: *const ScheduleAuthority = @ptrCast(@alignCast(context.?));
        return self.control.scheduleAdmission(self.use, binding_value);
    }
};

pub fn scheduleAuthority(self: *Runtime) ScheduleAuthority {
    return .{ .control = self, .use = self.metaskUse() };
}

/// What one Scheduled Task binding allows now. Reads only `Use`, so the
/// Account states behind it are mapped in one place, `Authorization.use`.
pub fn scheduleAdmission(self: *Runtime, use: ?account_contract.Authorization.Use, binding: product_schedule.ModelBinding) product_schedule.Admission {
    // The one composition of the Account sample and the Models answer for
    // the account it follows; what it means for a plan is Schedule's.
    if (std.mem.eql(u8, binding.model_ref.source_id, models_contract.metask_source_id)) {
        if (self.metaskGate(use)) |gate| switch (gate) {
            .stop => return .{ .hold = .signed_out },
            .account_wait => return .wait,
            // Without a catalog for this account its content says
            // nothing yet; a renewal leaves the catalog as it is.
            .catalog_loading, .catalog_failed, .absent => return .catalog_loading,
            .ready => {},
        };
        if (self.shutting_down) return .catalog_loading;
    }
    return switch (self.custom_providers.lookup(binding.model_ref, .{ .route = .{ .source_generation = binding.source_generation, .protocol = binding.protocol } })) {
        .not_ready => .catalog_loading,
        // Models says whether the source's new identity lasts: then the
        // plan stops; otherwise it holds for the bound one to return.
        .source_changed => if (models_aggregate.Runtime.sourceChangeLasts(binding.model_ref)) .stop else .{ .hold = .other_account },
        // Gone, or now on another wire dialect.
        .missing => .skip,
        .present => |found| .{ .run = found.catalog_generation },
    };
}

/// The launch resolves what the due-time judgment admitted, without
/// judging again.
pub fn validateScheduledLaunch(self: *Runtime, input: product_schedule.TaskLaunch) error{ OutOfMemory, ExecutionUnavailable, ExecutionGenerationMismatch }!void {
    var candidate = (self.custom_providers.resolveRoute(input.model_ref, .{ .source_generation = input.source_generation, .protocol = input.protocol }, input.catalog_generation) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ProtocolChanged => return error.ExecutionGenerationMismatch,
        error.InvalidProvider, error.CredentialStoreUnavailable => return error.ExecutionUnavailable,
    }) orelse return error.ExecutionUnavailable;
    defer candidate.deinit();
}

pub fn scheduleTaskEffects(self: *Runtime) product_schedule.TaskEffects {
    return .{
        .context = self,
        .has_active_fn = scheduleTaskHasActive,
        .preflight_fn = scheduleTaskPreflight,
        .observe_fn = scheduleTaskObservation,
        .unattended_run_fn = scheduleTaskUnattendedRun,
        .awaiting_approval_fn = scheduleTaskAwaitingApproval,
        .waiting_on_user_fn = scheduleTaskWaitingOnUser,
        .successor_due_fn = scheduleTaskSuccessorDue,
    };
}

// guard: owner-callback
fn scheduleTaskUnattendedRun(context: *anyopaque, task_id: u64) bool {
    const self: *Runtime = @ptrCast(@alignCast(context));
    return self.task_runtime.unattendedRunActive(task_id);
}

// guard: owner-callback
fn scheduleTaskAwaitingApproval(context: *anyopaque, task_id: u64) bool {
    const self: *Runtime = @ptrCast(@alignCast(context));
    return self.task_runtime.awaitingUnattendedApproval(task_id);
}

// guard: owner-callback
fn scheduleTaskWaitingOnUser(context: *anyopaque, task_id: u64) bool {
    const self: *Runtime = @ptrCast(@alignCast(context));
    return self.task_runtime.unattendedWaitingOnUser(task_id);
}

/// Called inside Schedule's trigger transaction: it registers the fact
/// and wakes the composition, and never changes the Task here. Task
/// takes it in the next lifecycle pass. A registration lost to memory
/// pressure comes again with Schedule's next retry.
// guard: owner-callback
fn scheduleTaskSuccessorDue(context: *anyopaque, task_id: u64) void {
    const self: *Runtime = @ptrCast(@alignCast(context));
    if (std.mem.indexOfScalar(u64, self.successor_due_tasks.items, task_id) == null)
        self.successor_due_tasks.append(self.allocator, task_id) catch return;
    _ = self.change_notifier.notify();
}

// guard: owner-callback
fn scheduleTaskHasActive(context: *anyopaque, task_id: u64) bool {
    const self: *Runtime = @ptrCast(@alignCast(context));
    return self.task_runtime.taskHasActiveOperation(task_id);
}

// guard: owner-callback
fn scheduleTaskPreflight(context: *anyopaque, input: product_schedule.TaskLaunch) product_schedule.TaskPreflight {
    const self: *Runtime = @ptrCast(@alignCast(context));
    if (self.history_writer.requiredBlocked()) return .wait;
    if (self.shutting_down or !self.skill.identitySourceTrusted()) return .{ .retry = .unavailable };
    validateScheduledLaunch(self, input) catch |err| return switch (err) {
        error.ExecutionUnavailable => .{ .retry = .unavailable },
        error.ExecutionGenerationMismatch => .{ .retry = .execution_changed },
        error.OutOfMemory => .out_of_memory,
    };
    return .ready;
}

/// The occurrence Schedule claimed and registered, launched once
/// Schedule's call has returned, outside its transaction, and settled
/// back: the Task it submitted, or why it started no Run. The caller saw
/// Schedule's trigger register it.
pub fn launchPendingOccurrence(self: *Runtime, authority: *const ScheduleAuthority) Error!u64 {
    const input = self.schedule.pendingLaunch().?;
    const launched = launchOccurrence(self, input);
    self.schedule.settleLaunch(launched.outcome, authority.binding(), self.scheduleRedaction());
    return switch (launched.outcome) {
        .submitted => |task_id| task_id,
        .rejected => launched.cause.?,
    };
}

const Launched = struct {
    outcome: product_schedule.TaskLaunchOutcome,
    /// Why nothing started, in Control's terms, for a manual run's answer.
    cause: ?Error = null,
};

fn launchOccurrence(self: *Runtime, input: product_schedule.TaskLaunch) Launched {
    // The same main-thread occurrence already resolved its exact Models
    // authority in preflight, before Schedule committed its claim.
    var prepared = prepareScheduledAdmission(self, input) catch |err| return rejected(err, 0);
    const task_id = prepared.taskId();
    switch (commitPreparedScheduleCandidate(self)) {
        .committed => {},
        .failed => {
            prepared.rollback();
            return .{ .outcome = .{ .rejected = .{ .reason = .task_start_failed, .task_id = 0 } }, .cause = error.TaskPersistenceFailed };
        },
        .outcome_unknown => {
            // The canonical replace may already reference this automatic
            // directory. Roll back only the in-memory candidate and
            // preserve the physical root until recovery proves its fate.
            prepared.abandon();
            return .{ .outcome = .{ .rejected = .{ .reason = .task_start_failed, .task_id = 0 } }, .cause = error.TaskPersistenceOutcomeUnknown };
        },
    }
    _ = prepared.submit() catch |err| {
        self.history_writer.commitProjection();
        self.bumpRevision();
        return rejected(err, task_id);
    };
    self.bumpRevision();
    return .{ .outcome = .{ .submitted = task_id } };
}

fn rejected(err: Error, task_id: u64) Launched {
    return .{ .outcome = .{ .rejected = .{ .reason = scheduledFailure(err), .task_id = task_id } }, .cause = err };
}

// guard: owner-callback
fn scheduleTaskObservation(
    context: *anyopaque,
    task_id: u64,
) product_schedule.TaskObservation {
    const self: *Runtime = @ptrCast(@alignCast(context));
    if (!self.task_runtime.taskExists(task_id)) return .unavailable;
    const terminal = self.task_runtime.initialRunTerminalSummary(task_id) orelse
        return .pending;
    return .{ .terminal = .{
        .outcome = scheduledTaskOutcome(terminal.outcome),
        .cause = if (terminal.cause) |cause| scheduledTaskCause(cause) else null,
        .unapproved_steps = terminal.unapproved_steps,
    } };
}

pub fn scheduleRedaction(self: *Runtime) product_schedule.Redaction {
    return .{
        .context = self,
        .redact_fn = redactScheduleProjection,
        .contains_fn = scheduleProjectionContainsCredential,
    };
}

fn redactScheduleProjection(
    context: *anyopaque,
    projection: product_schedule.MutableProjection,
    additional_credential: []const u8,
) bool {
    const self: *Runtime = @ptrCast(@alignCast(context));
    var changed = false;
    const title_changed = self.redactWithKnownCredentialsNoFail(projection.title);
    const model_changed = self.redactWithKnownCredentialsNoFail(projection.binding_model);
    const input_changed = self.redactWithKnownCredentialsNoFail(projection.input);
    projection.title_redacted.* = projection.title_redacted.* or title_changed;
    projection.input_redacted.* = projection.input_redacted.* or input_changed;
    changed = changed or title_changed or model_changed or input_changed;
    if (additional_credential.len != 0) {
        const additional_title_changed = redactFixedWidthNoFail(
            projection.title,
            additional_credential,
        );
        const additional_model_changed = redactFixedWidthNoFail(
            projection.binding_model,
            additional_credential,
        );
        const additional_input_changed = redactFixedWidthNoFail(
            projection.input,
            additional_credential,
        );
        projection.title_redacted.* = projection.title_redacted.* or
            additional_title_changed;
        projection.input_redacted.* = projection.input_redacted.* or
            additional_input_changed;
        changed = changed or additional_title_changed or
            additional_model_changed or additional_input_changed;
    }
    return changed;
}

fn scheduleProjectionContainsCredential(
    context: *anyopaque,
    bytes: []const u8,
) bool {
    const self: *Runtime = @ptrCast(@alignCast(context));
    return self.containsKnownCredential(bytes);
}

pub fn scheduledTaskDefinition(
    self: *Runtime,
    input: ScheduledTaskDefinitionInput,
    retained: ?ScheduledTaskBindingInput,
    id: ?u64,
) Error!product_schedule.Definition {
    var binding: ScheduledTaskBindingInput = if (input.model_selection) |selection| selected: {
        const found = self.exactSelection(selection) orelse return error.ModelSelectionChanged;
        try self.checkMetaskAuthorization(selection.target.source_id);
        break :selected .{ .model_ref = selection.target, .source_generation = selection.expected_source_generation, .protocol = found.target.protocol };
    } else retained orelse return error.InvalidScheduledTaskInput;
    binding.reasoning_effort = switch (input.reasoning_effort) {
        .run => |kept| kept,
        .picked => |effort| picked: {
            if (!self.custom_providers.offersReasoningEffort(binding.model_ref, effort)) return error.ModelSelectionChanged;
            break :picked .of(effort);
        },
        .unsaid => if (retained != null and retained.?.model_ref.eql(binding.model_ref))
            retained.?.reasoning_effort
        else
            self.custom_providers.lastReasoningEffort(binding.model_ref),
    };
    // Schedule's rule and limits; called here, in this order, only so a
    // request with several faults reports the same one. The Store applies
    // the rule again on create and update.
    const title = try self.schedule.normalizedTitle(input.title);
    if (!self.workspace.automaticRootAvailable()) return error.WorkspaceUnavailable;
    const recurrence = if (input.local_recurrence) |local| resolved: {
        if (input.recurrence != null) return error.InvalidSchedule;
        break :resolved try self.schedule.resolveLocalRecurrence(local, id);
    } else input.recurrence orelse return error.InvalidSchedule;
    try recurrence.validate();
    const instruction = try self.schedule.normalizedInstruction(input.input);
    return .{ .title = title, .binding = binding, .permission_profile = scheduledPermissionProfile(input.approval_mode), .input = instruction, .recurrence = recurrence, .timezone = input.timezone };
}

pub fn prepareScheduledAdmission(
    self: *Runtime,
    input: product_schedule.TaskLaunch,
) Error!PreparedScheduledAdmission {
    if (!self.task_runtime.hasCapacity()) return error.TaskCapacity;
    if (!self.workspace.automaticCapacityAvailable())
        return error.WorkspaceCapacity;
    var automatic = try self.prepareAutomaticWorkspace();
    var automatic_live = true;
    errdefer if (automatic_live) automatic.rollback(self);
    const workspace = automatic.facts(self);
    // The catalog generation the due-time judgment admitted, under the
    // Task's own admission.
    const selection: NewTaskModelSelectionInput = .{ .target = input.model_ref, .expected_source_generation = input.source_generation, .expected_catalog_generation = input.catalog_generation };
    var task = try self.prepareTaskInWorkspaceInternal(workspace.id, workspace.epoch, selection, input.reasoning_effort, null, null, .{ .noninteractive = taskModeFromSchedule(input.permission_profile) }, true, .schedule, .by_default);
    var task_live = true;
    errdefer if (task_live) task.rollback(self);
    self.workspace.setAutomaticOwner(workspace.id, task.id());
    const binding_epoch = self.task_runtime.taskBindingEpoch(task.id()) orelse
        unreachable;
    var binding = try gatherOccurrenceBinding(self, task.id());
    defer binding.deinit();
    var run_effects = self.taskRuntimeOperationEffects();
    const image_workspace = try self.workspace.taskRunAuthority(workspace.id, workspace.epoch);
    var image = self.prepareRunImage(image_workspace);
    defer if (image) |*value| value.deinit();
    var audio = self.prepareRunAudio(image_workspace);
    defer if (audio) |*value| value.deinit();
    var delivery = if (self.file_delivery_preparation) |preparation| preparation.prepare(image_workspace) else null;
    defer if (delivery) |*value| value.deinit();
    run_effects.image_execution = &image;
    run_effects.audio_execution = &audio;
    run_effects.file_delivery = &delivery;
    run_effects.file_readers = self.taskFileReaders(image_workspace.canonical_root);
    run_effects.reasoning_effort = self.taskReasoningEffort(task.id());
    // A scheduled Task always runs in its own Automatic Workspace, so only
    // the global file applies. The occurrence's Run is unattended and
    // carries no memory: a section an earlier Run left has the files read
    // again, so the profile is installed without it.
    const carries_memory = self.task_runtime.installedSectionsKey(task.id()) != null;
    var instructions = try self.prepareRunInstructionsFor(task.id(), image_workspace, true, carries_memory);
    defer instructions.deinit();
    run_effects.instructions = &instructions;
    var run = try self.task_runtime.startOccurrence(
        task.id(),
        binding_epoch,
        input.title,
        self.limits.max_task_title_bytes,
        .{ .text = input.input },
        switch (input.source) {
            .manual => .user,
            .timer => .timer,
        },
        binding.forTask(),
        .{
            .context = self,
            .manual = false,
            .recent_order = 0,
            .apply_fn = ignoreTaskWorkspaceOrder,
            .rollback_fn = ignoreTaskWorkspaceOrder,
        },
        run_effects,
    );
    errdefer run.rollback();
    task_live = false;
    automatic_live = false;
    return .{
        .control = self,
        .workspace = automatic,
        .task = task,
        .run = run,
    };
}

/// What a new occurrence Task's binding starts from: Models' and the
/// Account's facts, and the candidate Control resolved when the Task's plan
/// installs one. The plan and any renewal are Task's, in its occurrence
/// start.
pub const OccurrenceBinding = struct {
    facts: task_runtime.Runtime.BindingFacts,
    candidate: ?models_contract.OwnedSourceCandidate = null,

    pub fn deinit(self: *OccurrenceBinding) void {
        if (self.candidate) |*value| value.deinit();
    }

    pub fn forTask(self: *const OccurrenceBinding) task_runtime.Runtime.OccurrenceBinding {
        return .{ .facts = self.facts, .candidate = if (self.candidate) |*value| value.input() else null };
    }
};

pub fn gatherOccurrenceBinding(self: *Runtime, task_id: u64) Error!OccurrenceBinding {
    const facts = self.taskBindingFacts(task_id, self.metaskUse()) orelse return error.UnknownTask;
    return .{ .facts = facts, .candidate = switch (self.task_runtime.bindingPlan(task_id, facts)) {
        .blocked, .keep => null,
        .renew, .set_model, .rebind, .restore => try resolveOccurrenceCandidate(self, task_id),
    } };
}

/// The candidate for a new occurrence Task's committed intent, its
/// credential learned: Control's half of the Task's binding plan.
fn resolveOccurrenceCandidate(self: *Runtime, task_id: u64) Error!models_contract.OwnedSourceCandidate {
    const intent = self.task_runtime.modelFacts(task_id).?.intent orelse return error.ExecutionUnavailable;
    const authority = self.taskModelIntentAuthority(task_id) orelse return error.ExecutionUnavailable;
    var candidate = (try Runtime.resolveError(self.custom_providers.resolveModel(intent, authority.source_generation, authority.catalog_generation))) orelse return error.ExecutionUnavailable;
    errdefer candidate.deinit();
    try self.prepareTaskCredential(candidate.input().projectedKey());
    return candidate;
}

pub fn commitPreparedScheduleCandidate(self: *Runtime) task_runtime.DurableCommit {
    self.history_writer.commitWith(null, .required) catch |err| return switch (err) {
        error.TaskPersistenceOutcomeUnknown => .outcome_unknown,
        else => .failed,
    };
    return .committed;
}

pub const PreparedScheduledAdmission = struct {
    control: *Runtime,
    workspace: PreparedAutomaticBinding,
    task: PreparedTaskCreate,
    run: task_runtime.PreparedRun,
    active: bool = true,

    fn taskId(self: *const PreparedScheduledAdmission) u64 {
        return self.task.id();
    }

    fn rollback(self: *PreparedScheduledAdmission) void {
        std.debug.assert(self.active);
        self.run.rollback();
        self.task.rollback(self.control);
        self.workspace.rollback(self.control);
        self.active = false;
    }

    fn abandon(self: *PreparedScheduledAdmission) void {
        std.debug.assert(self.active);
        self.run.rollback();
        self.task.rollback(self.control);
        self.workspace.abandon(self.control);
        self.active = false;
    }

    fn submit(
        self: *PreparedScheduledAdmission,
    ) error{ ExecutorShuttingDown, QueueFull }!u64 {
        std.debug.assert(self.active);
        const task_id = self.task.complete(self.control);
        self.workspace.complete(self.control);
        self.active = false;
        _ = try self.run.submit();
        return task_id;
    }
};

pub fn scheduledPermissionProfile(
    mode: ApprovalMode,
) product_schedule.PermissionProfile {
    return switch (mode) {
        .manual => .approval_required,
        .auto_review => .auto_review,
        .full_access => .full_access,
    };
}

pub fn taskModeFromSchedule(
    profile: product_schedule.PermissionProfile,
) ApprovalMode {
    return switch (profile) {
        .approval_required => .manual,
        .auto_review => .auto_review,
        .full_access => .full_access,
    };
}

pub fn scheduledTaskOutcome(
    outcome: RunOutcome,
) product_schedule.TaskOutcome {
    return switch (outcome) {
        .completed => .completed,
        .stopped => .stopped,
        .cancelled => .cancelled,
        .interrupted => .interrupted,
        .failed => .failed,
        .dependency_contract_failure => .dependency_contract_failure,
    };
}

/// Schedule keeps its own copy of the Task causes; each maps by name, so a
/// Task cause Schedule does not name fails to compile.
pub fn scheduledTaskCause(cause: product_task.RunCause) product_schedule.TaskCause {
    return switch (cause) {
        inline else => |tag| @field(product_schedule.TaskCause, @tagName(tag)),
    };
}

pub fn scheduledFailure(err: Error) product_schedule.FailureReason {
    return switch (err) {
        error.ExecutionGenerationMismatch,
        => .execution_changed,
        error.UnknownWorkspace,
        error.WorkspaceUnavailable,
        error.WorkspaceRemovalInProgress,
        => .workspace_unavailable,
        error.TaskCapacity,
        error.WorkspaceCapacity,
        error.RunCapacity,
        error.CompactCapacity,
        error.ExecutorShuttingDown,
        error.QueueFull,
        => .capacity_reached,
        else => .task_start_failed,
    };
}
