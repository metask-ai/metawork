//! Task's model intent and binding (docs/product-architecture.md
//! §2.1): the intent a person chooses for the Task's next model use and its
//! confirmation, the one binding plan projection and admission both read, and
//! the Metask credential the installed binding and its media run on, renewed
//! from Account and accounted for when a renewal fails.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const models_contract = @import("metawork_product_models_contract");
const log = @import("metawork_log_contract");
const task_state = @import("product_task_state");
const task_policy = @import("product_task_policy");
const task_persistence = @import("product_task_persistence");
const task_execution = @import("product_task_execution");
const owned_task_execution = @import("product_task_execution_binding");
const protocol = @import("protocol.zig");
const input_queue = @import("input_queue.zig");
const runtime_module = @import("runtime.zig");
const Runtime = runtime_module.Runtime;
const find = runtime_module.findTask;
const findConst = runtime_module.findTaskConst;
const OperationEffects = runtime_module.OperationEffects;
const ProjectionAuthority = runtime_module.ProjectionAuthority;
const SendInputReason = runtime_module.SendInputReason;

pub const ModelIntentError = std.mem.Allocator.Error || error{
    UnknownTask,
    TaskClosing,
    TaskBusy,
    TaskModelMismatch,
    InvalidTaskModel,
};

/// Synchronous history overlay: another model with the effort it starts at, or
/// another effort for the model the Task has. Control must complete the
/// durable write before completing this transaction, or roll it back before
/// publishing a snapshot. Neither path changes the installed Session, Run, or
/// permission authority.
pub const PreparedModelIntent = struct {
    allocator: std.mem.Allocator,
    task: *task_state.Task,
    change: union(enum) {
        /// The intent this one replaced.
        model: ?task_state.ModelIntent,
        /// The effort a person chose; the intent stays.
        effort: models_contract.ReasoningEffort,
    },
    previous_effort: ?task_state.KeptReasoningEffort,
    active: bool = true,
    /// The confirmed write's token when its outcome is unknown: the intent
    /// stays prepared until a readback on the approval lane decides it.
    unknown: ?task_persistence.CommitToken = null,

    pub fn complete(self: *PreparedModelIntent) void {
        std.debug.assert(self.active);
        switch (self.change) {
            .model => |*previous| if (previous.*) |*intent| intent.deinit(self.allocator),
            .effort => {},
        }
        self.task.model_intent_prepared = false;
        self.active = false;
    }

    pub fn rollback(self: *PreparedModelIntent) void {
        std.debug.assert(self.active);
        switch (self.change) {
            .model => |previous| {
                self.task.durable.model_intent.?.deinit(self.allocator);
                self.task.durable.model_intent = previous;
            },
            .effort => {},
        }
        self.task.durable.reasoning_effort = self.previous_effort;
        self.task.model_intent_prepared = false;
        self.active = false;
    }
};

/// Why a Task's next message would wait or fail for Metask now.
pub fn modelInputBlocker(self: *const Runtime, task_id: u64, authority: ProjectionAuthority) ?SendInputReason {
    const task = findConst(self, task_id) orelse return null;
    return metaskInput(task, authority).blocker;
}

pub fn modelIntentEditable(task: *const task_state.Task) bool {
    return task.read_only_history == null and !task.durable.archived and
        task.deletion == .idle and !task.runtime.close_requested;
}

pub fn modelSelectionScope(self: *const Runtime, task_id: u64) enum { unavailable, all_sources } {
    const task = findConst(self, task_id) orelse return .unavailable;
    return if (modelIntentEditable(task)) .all_sources else .unavailable;
}

pub fn committedModelRef(self: *const Runtime, task_id: u64) ?models_contract.ModelRef {
    const task = findConst(self, task_id) orelse return null;
    if (task.model_intent_prepared) return null;
    const intent = task.durable.model_intent orelse return null;
    return intent.modelRef();
}

pub fn modelIntentPending(self: *const Runtime) bool {
    return self.pending_model_intent != null;
}

pub fn prepareModelIntent(
    self: *Runtime,
    task_id: u64,
    expected_revision: u64,
    target: models_contract.ModelRef,
    last_effort: task_state.KeptReasoningEffort,
) ModelIntentError!u64 {
    if (modelIntentPending(self)) return error.TaskBusy;
    const prepared = try prepareModelIntentOverlay(self, task_id, expected_revision, target, last_effort);
    self.pending_model_intent = prepared;
    return prepared.task.durable.model_intent.?.revision;
}

/// Prepares the effort a person chose for `model`, which must still be the
/// one the Task's next Run uses: a choice made for the model just left never
/// lands on the new one.
pub fn prepareReasoningEffort(
    self: *Runtime,
    task_id: u64,
    model: models_contract.ModelRef,
    effort: models_contract.ReasoningEffort,
) ModelIntentError!void {
    if (modelIntentPending(self)) return error.TaskBusy;
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (!modelIntentEditable(task)) return error.TaskClosing;
    if (task.approval_change != null or task.model_intent_prepared) return error.TaskBusy;
    if (!usesModel(self, task_id, model)) return error.TaskModelMismatch;
    self.pending_model_intent = .{
        .allocator = self.allocator,
        .task = task,
        .change = .{ .effort = effort },
        .previous_effort = task.durable.reasoning_effort,
    };
    task.durable.reasoning_effort = .of(effort);
    task.model_intent_prepared = true;
}

fn usesModel(self: *const Runtime, task_id: u64, model: models_contract.ModelRef) bool {
    const facts = modelFacts(self, task_id) orelse return false;
    return if (facts.next_model) |current| current.eql(model) else false;
}

/// What a Task keeps of the effort for the model of its next Run.
pub fn reasoningEffortChoice(self: *const Runtime, task_id: u64) ?models_contract.ReasoningEffort {
    const task = findConst(self, task_id) orelse return null;
    return (task.durable.reasoning_effort orelse return null).chosen();
}

/// What the history writer's confirmed write of a prepared intent came to.
pub const ModelIntentWrite = union(enum) {
    committed,
    failed,
    /// It was not tried: the choice was no good.
    refused,
    /// Its outcome is unknown: the intent stays prepared, frozen, until a
    /// readback of this token decides it (§1.5).
    unknown: task_persistence.CommitToken,
};

/// A confirmed change, for Models to remember.
pub const InstalledModelIntent = struct {
    task_id: u64,
    /// Set when what changed is the effort a person chose.
    effort: ?models_contract.ReasoningEffort,
};

/// Only confirmed history makes the new preference available to callers.
/// What was installed, or null.
pub fn settleModelIntent(self: *Runtime, write: ModelIntentWrite) ?InstalledModelIntent {
    var pending = self.pending_model_intent orelse return null;
    switch (write) {
        .committed => {},
        .failed, .refused => {
            self.pending_model_intent = null;
            pending.rollback();
            if (write == .failed) input_queue.returnInputsForModel(self, pending.task.durable.id);
            return null;
        },
        .unknown => |token| {
            std.debug.assert(pending.unknown == null);
            self.pending_model_intent.?.unknown = token;
            return null;
        },
    }
    self.pending_model_intent = null;
    const installed: InstalledModelIntent = .{
        .task_id = pending.task.durable.id,
        .effort = switch (pending.change) {
            .model => null,
            .effort => |effort| effort,
        },
    };
    pending.complete();
    return installed;
}

/// The unknown confirmed write of the prepared intent, for its readback.
pub fn modelIntentUnknown(self: *const Runtime) ?task_persistence.CommitToken {
    const pending = self.pending_model_intent orelse return null;
    return pending.unknown;
}

pub fn prepareModelIntentOverlay(
    self: *Runtime,
    task_id: u64,
    expected_revision: u64,
    target: models_contract.ModelRef,
    last_effort: task_state.KeptReasoningEffort,
) ModelIntentError!PreparedModelIntent {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (!modelIntentEditable(task)) return error.TaskClosing;
    if (task.approval_change != null or task.model_intent_prepared) return error.TaskBusy;
    const revision = if (task.durable.model_intent) |intent| intent.revision else 0;
    if (expected_revision != revision) return error.TaskModelMismatch;
    const next_revision = std.math.add(u64, revision, 1) catch return error.InvalidTaskModel;
    const replacement = task_state.ModelIntent.init(self.allocator, target, next_revision) catch |err| switch (err) {
        error.InvalidModelIntent => return error.InvalidTaskModel,
        error.OutOfMemory => return error.OutOfMemory,
    };
    const prepared = PreparedModelIntent{
        .allocator = self.allocator,
        .task = task,
        .change = .{ .model = task.durable.model_intent },
        .previous_effort = task.durable.reasoning_effort,
    };
    // The same model chosen again keeps the Task's own effort; another one
    // starts at what was last chosen for it.
    if (!usesModel(self, task_id, target)) task.durable.reasoning_effort = last_effort;
    task.durable.model_intent = replacement;
    task.model_intent_prepared = true;
    return prepared;
}

pub const CredentialRenewal = enum { unrelated, unchanged, updated, deferred };

/// Account's delivery skips a generation that already failed; an admission
/// is the user asking again.
pub const CredentialOrigin = enum { delivery, admission };

/// What Control observed for one plan. None of it is a credential.
pub const BindingFacts = protocol.BindingFacts;

pub const BindingPlan = union(enum) {
    keep,
    renew,
    set_model: struct { renew: bool },
    /// The live Session cannot serve the intent.
    rebind,
    /// No Session is live.
    restore,
    blocked: enum { unknown_task, intent_unconfirmed, authorization, model_unavailable },
};

/// What Control asks Models and Account about a Task's model, in their own
/// terms: never the installed binding itself, so nothing outside Task
/// compares it (G5).
pub const ModelFacts = struct {
    /// The intent's model, as Models names it.
    intent: ?models_contract.ModelRef,
    /// The intent's revision; zero without one.
    intent_revision: u64 = 0,
    intent_pending: bool,
    /// The model the Task's next Run uses: the intent's, else the installed
    /// binding's.
    next_model: ?models_contract.ModelRef,
    /// The Task's model use is Metask's: its intent's source, else the
    /// installed binding's.
    uses_metask: bool,
    /// The installed binding runs on Metask.
    runs_on_metask: bool,
    /// The installed binding as Models is asked about it. Null without one,
    /// or for one Models never named.
    installed: ?models_contract.BoundModel,
};

pub fn modelFacts(self: *const Runtime, task_id: u64) ?ModelFacts {
    const task = findConst(self, task_id) orelse return null;
    const intent: ?models_contract.ModelRef = if (task.durable.model_intent) |value| value.modelRef() else null;
    const execution = task.runtime.executionConst();
    const installed_model: ?models_contract.ModelRef = if (execution) |value| value.modelRef() else null;
    const runs_on_metask = if (execution) |value| value.isMetask() else false;
    return .{
        .intent = intent,
        .intent_revision = if (task.durable.model_intent) |value| value.revision else 0,
        .intent_pending = task.model_intent_prepared,
        .next_model = intent orelse installed_model,
        .uses_metask = if (intent) |value| std.mem.eql(u8, value.source_id, models_contract.metask_source_id) else runs_on_metask,
        .runs_on_metask = runs_on_metask,
        .installed = if (execution) |value| if (installed_model) |target| .{
            .target = target,
            .route = .{ .source_generation = value.source_generation, .protocol = value.protocol },
        } else null else null,
    };
}

/// The one answer to what this Task's next model use asks of its Session.
/// Projection and admission both read it, so they cannot disagree.
pub fn bindingPlan(self: *const Runtime, task_id: u64, facts: BindingFacts) BindingPlan {
    const task = findConst(self, task_id) orelse return .{ .blocked = .unknown_task };
    if (task.model_intent_prepared) return .{ .blocked = .intent_unconfirmed };
    if (!facts.authorized) return .{ .blocked = .authorization };
    const intent = task.durable.model_intent orelse
        return if (facts.installed_available) .keep else .{ .blocked = .model_unavailable };
    const installed = task.runtime.executionConst();
    const same_intent = if (installed) |execution| execution.matchesIntentRevision(intent.revision) else false;
    const target = facts.target orelse
        return if (same_intent and facts.installed_available) .keep else .{ .blocked = .model_unavailable };
    const execution = installed orelse return .restore;
    // A Custom Provider's address and key wait for the user to choose it
    // again; a new statement about the model's own image input or token
    // limits on the same route rebuilds once.
    if (same_intent and !execution.isMetask())
        return if (execution.servesRoute(target) and !execution.declaresAsTarget(target)) .rebind else .keep;
    if (!execution.servesTarget(target)) return .rebind;
    const renew = facts.credential_generation != 0 and
        (task.runtime.credential_update_failed or execution.credential_generation != facts.credential_generation);
    if (!same_intent) return .{ .set_model = .{ .renew = renew } };
    return if (renew) .renew else .keep;
}

pub fn renewsMetaskCredential(self: *const Runtime, task_id: u64) bool {
    const task = findConst(self, task_id) orelse return false;
    if (task.runtime.restore_job != null) return false;
    const execution = task.runtime.executionConst() orelse return false;
    return execution.isMetask();
}

/// Account authority is checked by Product Control. This owner owns the
/// Session/Host atomic handoff; any current login renews the installed
/// credential in place. `value` is the token of `generation`, lent for the
/// call.
/// What a binding plan's candidate is for: a renewal only (`keep`), or the
/// model a rebind, a restore or a new model sets up (`install`).
pub const Adoption = enum { keep, install };

/// Takes the candidate Models resolved for the plan: renews the installed
/// binding's Metask credential where the plan says so, and accounts for a
/// renewal that failed on the binding. The one place a binding plan's
/// renewal is decided, for a Run's admission, a restore's and Control's.
pub fn adoptCandidate(
    self: *Runtime,
    task_id: u64,
    plan: BindingPlan,
    input: models_contract.SourceCandidateInput,
    effects: OperationEffects,
) error{ OutOfMemory, ExecutionUnavailable, TaskBusy }!Adoption {
    const renew = switch (plan) {
        .renew => true,
        .set_model => |change| change.renew,
        .rebind, .restore => false,
        .keep, .blocked => unreachable,
    };
    if (renew) {
        const renewal = renewMetaskCredential(self, task_id, input.credential_generation, input.api_key, .admission) catch |err| {
            failMetaskCredentialUpdate(self, task_id, input.credential_generation, err, effects);
            return if (err == error.OutOfMemory) error.OutOfMemory else error.ExecutionUnavailable;
        };
        switch (renewal) {
            .unrelated => return error.ExecutionUnavailable,
            .deferred => return error.TaskBusy,
            .updated, .unchanged => {},
        }
    }
    return if (plan == .renew) .keep else .install;
}

pub fn renewMetaskCredential(self: *Runtime, task_id: u64, generation: u64, value: []const u8, origin: CredentialOrigin) !CredentialRenewal {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (task.runtime.restore_job != null) return .unrelated;
    const execution = task.runtime.execution() orelse return .unrelated;
    if (task.runtime.credential_update_failed and task.runtime.credential_failed_generation == generation and
        origin == .delivery) return .unrelated;
    task.runtime.credential_renewal_deferred = false;
    if (!execution.isMetask()) return .unrelated;
    if (task.durable.archived or task.deletion != .idle or task.runtime.close_requested or task.runtime.hasClosingSession()) return .unrelated;
    if (task.runtime.active_operation == .restore or task.runtime.active_operation == .compact) {
        task.runtime.credential_renewal_deferred = true;
        return .deferred;
    }
    if (!task.runtime.credential_update_failed and execution.credential_generation == generation) return .unchanged;
    var access = try task.runtime.acquireAccess();
    defer access.deinit();
    switch (access.sessionState()) {
        .compact_queued, .compacting, .checkpointing => {
            task.runtime.credential_renewal_deferred = true;
            return .deferred;
        },
        .poisoned => return error.SessionPoisoned,
        .closing, .closed => return .unrelated,
        else => {},
    }
    if (std.mem.eql(u8, execution.secret, value)) {
        execution.credential_generation = generation;
        if (execution.credential_source) |source| source.replace(value);
        task.runtime.credential_update_failed = false;
        return .unchanged;
    }
    const replacement = try execution.prepareCredential(value);
    var installed = false;
    defer if (!installed) {
        std.crypto.secureZero(u8, replacement);
        execution.allocator.free(replacement);
    };
    const run = if (task.runtime.active_operation == .run)
        task_state.findRun(task.durable.runs, task.runtime.active_run_id)
    else
        null;
    if (run) |record| try record.credential_views.ensureUnusedCapacity(self.allocator, if (record.credential_views.items.len == 0) record.initialCredentialViews().len + 1 else 1);
    access.updateCredential(replacement) catch |err| switch (err) {
        // The worker may enter checkpoint export after sessionState.
        error.SessionNotIdle => {
            task.runtime.credential_renewal_deferred = true;
            return .deferred;
        },
        error.SessionClosing => return .unrelated,
        else => return err,
    };
    execution.installCredential(replacement, generation);
    installed = true;
    if (run) |record| {
        if (record.credential_views.items.len == 0) record.credential_views.appendSliceAssumeCapacity(record.initialCredentialViews());
        record.credential_views.appendAssumeCapacity(replacement);
    }
    task.runtime.credential_update_failed = false;
    return .updated;
}

pub fn needsDeferredMetaskCredential(self: *const Runtime) bool {
    for (self.tasks) |entry| if (entry) |task| {
        if (task.runtime.credential_renewal_deferred and task.runtime.active_operation != .compact and
            renewsMetaskCredential(self, task.durable.id)) return true;
    };
    return false;
}

pub fn waitsForMetask(self: *const Runtime, epoch: u64) bool {
    for (self.tasks) |entry| if (entry) |task| {
        for (task.input_submissions.items) |record| {
            const waited = record.metask_recovery_epoch orelse continue;
            if (record.state == .waiting and waited == epoch) return true;
        }
    };
    return false;
}

/// A Run uses a Metask credential now: its model, or an image, a video or an
/// audio file it makes.
pub fn holdsMetaskCredential(self: *const Runtime) bool {
    for (self.tasks) |entry| if (entry) |task| {
        if (task.runtime.active_operation == .run and renewsMetaskCredential(self, task.durable.id)) return true;
        for (task.durable.runs) |*slot| if (slot.*) |*run| {
            if (run.image_execution) |*image| if (image.authorization.source != null) return true;
            if (run.video_execution) |*video| if (video.authorization.source != null) return true;
            if (run.audio_execution) |*audio| if (audio.authorization.source != null) return true;
        };
    };
    return false;
}

pub fn renewMetaskExecutions(self: *Runtime, generation: u64, credential: []const u8, effects: OperationEffects) bool {
    var changed = false;
    for (self.tasks) |entry| if (entry) |task| {
        const id = task.durable.id;
        changed = renewMetaskMedia(self, id, generation, credential) or changed;
        if (!renewsMetaskCredential(self, id)) continue;
        const outcome = renewMetaskCredential(self, id, generation, credential, .delivery) catch |err| {
            failMetaskCredentialUpdate(self, id, generation, err, effects);
            changed = true;
            continue;
        };
        changed = changed or outcome == .updated;
    };
    return changed;
}

pub fn failMetaskCredentialUpdate(self: *Runtime, task_id: u64, generation: u64, err: anyerror, effects: OperationEffects) void {
    failCredentialRenewal(self, task_id, generation, err == error.OutOfMemory or err == error.CredentialUpdateResourceLimit, err == error.CredentialUpdateContract);
    // Poisoned idle Sessions belong to the ordinary close owner.
    if ((err == error.CredentialUpdateContract or err == error.SessionPoisoned) and !self.taskHasActiveOperation(task_id))
        _ = self.beginDetach(task_id, effects) catch false;
}

pub fn failCredentialRenewal(self: *Runtime, task_id: u64, generation: u64, resource: bool, contract: bool) void {
    const task = find(self, task_id) orelse return;
    task.runtime.credential_renewal_deferred = false;
    task.runtime.credential_update_failed = true;
    task.runtime.credential_failed_generation = generation;
    if (task.runtime.execution()) |execution| if (execution.credential_source) |source| source.invalidate();
    if (task.runtime.active_operation != .run) return;
    var access = task.runtime.acquireAccess() catch return;
    defer access.deinit();
    access.requestTermination(task.runtime.active_run_id, .{ .credential_update_failure = if (contract) .dependency_contract else if (resource) .resource_limit else .rejected }) catch {};
}

pub fn renewMetaskMedia(self: *Runtime, task_id: u64, generation: u64, value: []const u8) bool {
    const task = find(self, task_id) orelse return false;
    var changed = false;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.image_execution) |*image|
            changed = renewMediaCredential(self.allocator, run, &image.authorization, generation, value) or changed;
        if (run.video_execution) |*video|
            changed = renewMediaCredential(self.allocator, run, &video.authorization, generation, value) or changed;
        if (run.audio_execution) |*audio|
            changed = renewMediaCredential(self.allocator, run, &audio.authorization, generation, value) or changed;
    };
    return changed;
}

pub fn renewMediaCredential(allocator: std.mem.Allocator, run: *task_state.RunRecord, authorization: *task_state.MediaCredentials, generation: u64, value: []const u8) bool {
    if (authorization.generation == generation) return false;
    const source = authorization.source orelse return false;
    authorization.generation = generation;
    installMediaCredential(allocator, run, authorization, value) catch source.invalidate();
    return true;
}

pub fn installMediaCredential(allocator: std.mem.Allocator, run: *task_state.RunRecord, authorization: *task_state.MediaCredentials, value: []const u8) !void {
    const source = authorization.source.?;
    if (!source.matches(value)) {
        try authorization.versions.ensureUnusedCapacity(source.allocator, 1);
        try run.credential_views.ensureUnusedCapacity(allocator, if (run.credential_views.items.len == 0) run.initialCredentialViews().len + 1 else 1);
        const owned = try source.allocator.dupe(u8, value);
        authorization.versions.appendAssumeCapacity(owned);
        if (run.credential_views.items.len == 0) run.credential_views.appendSliceAssumeCapacity(run.initialCredentialViews());
        run.credential_views.appendAssumeCapacity(owned);
    }
    source.replaceAt(value, authorization.generation);
}

/// What a Metask use means for this Task's next message: a reason it waits
/// or fails, and the renewal epoch a wait is for. Only a Task that uses
/// Metask is held by it.
pub const MetaskInput = struct {
    blocker: ?SendInputReason = null,
    /// The renewal epoch a message waits out while Account connects.
    recovery_epoch: ?u64 = null,
};

pub fn metaskInput(task: *const task_state.Task, authority: ProjectionAuthority) MetaskInput {
    const uses_metask = if (task.durable.model_intent) |intent|
        std.mem.eql(u8, intent.modelRef().source_id, models_contract.metask_source_id)
    else if (task.runtime.executionConst()) |execution|
        execution.isMetask()
    else
        false;
    if (!uses_metask) return .{};
    return switch (authority.metask_gate orelse return .{}) {
        .account_wait => |epoch| .{ .blocker = .metask_authorization_recovering, .recovery_epoch = epoch },
        .stop => .{ .blocker = .metask_authorization_required },
        // Account has a login and Models has not followed it yet: the
        // catalog for it is on its way, as every consumer of the pair says.
        .absent => .{ .blocker = .models_catalog_loading },
        .ready => .{},
        .catalog_loading => .{ .blocker = .models_catalog_loading },
        .catalog_failed => .{ .blocker = .models_catalog_failed },
    };
}
