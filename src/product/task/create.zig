//! Task creation (docs/product-architecture.md §2.2): a
//! new Task's candidate, its Session and its record, and the prepared
//! create Control commits or rolls back.
//!
//! What a create admits is Task's to decide: the approval mode a request
//! means (and the collection's remembered default), whether a refused MCP
//! selection is dropped for one more attempt, and what Session capacity means
//! for the request. Control hands in the facts and executes what Task reports
//! (`CreateReport`).

const std = @import("std");
const agent = @import("metawork_agent_contract");
const models_contract = @import("metawork_product_models_contract");
const task_state = @import("product_task_state");
const task_execution = @import("product_task_execution");
const task_attachment = @import("product_task_attachment");
const task_agent_session = @import("product_task_agent_session");
const owned_task_execution = @import("product_task_execution_binding");
const product_skill = @import("metawork_product_skill");
const agent_protocol = @import("product_agent_protocol_adapter");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const ReleaseEffects = runtime.ReleaseEffects;
const WorkspaceOrderEffect = runtime.WorkspaceOrderEffect;
const TextProjection = runtime.TextProjection;
const agentSessionPermission = runtime.agentSessionPermission;
const deinitTask = runtime.deinitTask;
const releaseProjectedSlice = runtime.releaseProjectedSlice;

pub const CreateCandidate = struct {
    execution_generation: u64,
    execution_protocol: task_state.Protocol,
    execution_model: []u8,
    model_intent: ?task_state.ModelIntent = null,
    reasoning_effort: task_state.KeptReasoningEffort,
    permission_profile: task_state.PermissionProfile,
    permission_review_delegated: bool = false,
    permission_interaction: task_state.PermissionInteraction,
    workspace_id: u64,
    workspace_epoch: u64,
    workspace_root: []u8,
    title: []u8,
    /// Null for a shared Task: its Session is made by its first message.
    session: ?NewSession,
    shared: task_state.shared_session.State = .none,

    pub const NewSession = struct {
        binding: task_agent_session.Binding,
        execution: owned_task_execution.OwnedTaskExecution,
        pinned_catalog: ?product_skill.catalog.Snapshot,
        mcp_authority: task_attachment.McpAuthority,
        mcp_digest: [32]u8,
    };
};

/// What a creation request asks of the Task's approval mode.
pub const ApprovalRequest = union(enum) {
    /// A person's: the mode they chose, or the collection's default.
    interactive: ?task_state.ApprovalMode,
    /// A Task a schedule creates, in the plan's approval mode.
    noninteractive: task_state.ApprovalMode,
};

/// Which way a Task comes to be created: the new-Task flow, a handed-over
/// MetaTeam task, a scheduled occurrence, or another Task's SeparateTask call.
pub const CreateEntry = enum { new_task, handoff, schedule, separate };

/// What a create did that Control executes: whether the MCP selection the
/// candidate carried was refused and dropped (MCP recovers its expired
/// catalog and releases the reference it retained for the Task), and whether
/// Task began releasing an idle Session (the change is published).
pub const CreateReport = struct {
    mcp_dropped: bool = false,
    session_release_started: bool = false,
};

pub const CreateWorkspaceTrust = union(enum) {
    explicitly_trusted,
    temporary: []const u8,
};

pub const CreateTaskInput = struct {
    durable_budget: ?agent.SessionOpenOptions.DurableBudget = null,
    agent_runtime: agent.RuntimePort,
    execution: models_contract.ConfigInput,
    protocol: task_state.Protocol,
    model: []const u8,
    model_ref: ?models_contract.ModelRef = null,
    /// The effort the Task starts with: its own from here on.
    reasoning_effort: task_state.KeptReasoningEffort = .unset,
    source_generation: u64 = 0,
    credential_generation: u64 = 0,
    approval: ApprovalRequest,
    entry: CreateEntry,
    workspace_id: u64,
    workspace_epoch: u64,
    workspace_root: []const u8,
    workspace_trust: CreateWorkspaceTrust,
    canonical_user_home: []const u8,
    skill_catalog: ?*agent.CatalogLease,
    granted_skill_ids: []const []const u8,
    mcp_selection: ?*const agent.McpSelection,
    mcp_authority: task_attachment.McpAuthority,
    /// Membership digest of `mcp_selection`, from Product MCP.
    mcp_digest: [32]u8,
    /// The membership of no MCP tool, for a Session that opens without the
    /// selection MCP refused.
    empty_mcp_digest: [32]u8,
    /// The history writer lets a Session be detached for a checkpoint now,
    /// and the checkpoint store is ready: an idle Session may be released.
    idle_release_open: bool = false,
    /// What a released Session's close worker wakes.
    close_notifier: ?task_execution.Notifier = null,
    pinned_catalog: *?product_skill.catalog.Snapshot,
    /// The saved session the Task is to share. The history has to hold its id
    /// before AgentCore is asked for the session, so the Task is created
    /// without one, as a restart would find it, and its first message opens
    /// the session through the ordinary restore.
    shared: ?SharedCreate = null,
    max_workspace_bytes: usize,
    max_title_bytes: usize,
    max_model_id_bytes: usize,
    max_runs: usize,
    max_compacts: usize,
    max_ui_history: usize,
    workspace_order: WorkspaceOrderEffect,
    text: TextProjection,
    release: ReleaseEffects,
};

pub const SharedCreate = struct {
    session_id: task_state.shared_session.SessionId,
    /// The shared directory's real path.
    root: []const u8,
};

pub const CreateTaskError = CreateError || agent.Error || std.Thread.SpawnError || error{
    ProjectionCapacity,
    SessionReleasing,
    SessionReleaseFailed,
};

pub const CreateError = std.mem.Allocator.Error || error{
    InvalidTaskModel,
    TaskCapacity,
    TaskIdentityExhausted,
    TaskPersistenceFailed,
    TaskPersistenceOutcomeUnknown,
};

pub const PreparedCreate = struct {
    runtime: *Runtime,
    slot: usize,
    task_id: u64,
    previous_next_recent_order: u64,
    release: ReleaseEffects,
    /// The collection's default before this create remembered its mode.
    previous_default_approval_mode: ?task_state.ApprovalMode = null,
    active: bool = true,

    /// Keep an unconfirmed create alive and reserve its slot without publishing it.
    pub fn conceal(self: *PreparedCreate) void {
        std.debug.assert(self.runtime.held_create == null);
        self.runtime.held_create = .{ .slot = self.slot, .task = self.runtime.tasks[self.slot].? };
        self.runtime.tasks[self.slot] = null;
    }

    pub fn reveal(self: *PreparedCreate) void {
        const held = self.runtime.held_create.?;
        std.debug.assert(held.slot == self.slot and self.runtime.tasks[self.slot] == null);
        self.runtime.tasks[self.slot] = held.task;
        self.runtime.held_create = null;
    }

    pub fn id(self: *const PreparedCreate) u64 {
        return self.task_id;
    }

    pub fn complete(self: *PreparedCreate) u64 {
        std.debug.assert(self.active);
        self.runtime.noteSearchChange();
        self.active = false;
        return self.task_id;
    }

    pub fn rollback(self: *PreparedCreate) void {
        std.debug.assert(self.active);
        const removed = self.runtime.tasks[self.slot].?;
        self.runtime.tasks[self.slot] = null;
        if (self.runtime.next_task_id == self.task_id + 1) self.runtime.next_task_id = self.task_id;
        if (self.runtime.next_recent_order == self.previous_next_recent_order + 1)
            self.runtime.next_recent_order = self.previous_next_recent_order;
        if (self.previous_default_approval_mode) |mode| self.runtime.default_approval_mode = mode;
        deinitTask(self.runtime, removed, self.release);
        self.runtime.allocator.destroy(removed);
        self.active = false;
    }
};

/// The mode a request means: a person's choice, or the collection's default
/// when they made none; a schedule's plan mode.
pub fn requestedMode(self: *const Runtime, request: ApprovalRequest) task_state.ApprovalMode {
    return switch (request) {
        .interactive => |mode| mode orelse self.default_approval_mode,
        .noninteractive => |mode| mode,
    };
}

/// A person's new Task leaves its mode as the default for the next one. A
/// handed-over task's mode, a schedule's and a separate Task's are their own.
fn remembersMode(input: *const CreateTaskInput) bool {
    return input.entry == .new_task and input.approval == .interactive;
}

/// Why a create found no Session capacity, after releasing an idle Session
/// when that is open. The caller asks again once the release completes; no
/// work is cancelled and a failed close is never retried here.
fn sessionPressure(self: *Runtime, input: *const CreateTaskInput, report: *CreateReport) CreateTaskError {
    if (input.idle_release_open) if (input.close_notifier) |notifier| {
        if (self.releaseIdleSession(null, notifier) catch |err| return err) {
            report.session_release_started = true;
            return error.SessionReleasing;
        }
    };
    const blockers = self.sessionCloseBlockers();
    if (blockers.closing != null) return error.SessionReleasing;
    if (blockers.close_failed != null) return error.SessionReleaseFailed;
    return error.SessionCapacity;
}

/// Opens a new Task's Session and record. `report` says what Control
/// executes for it, whether the create succeeds or not.
pub fn openTask(
    self: *Runtime,
    input: CreateTaskInput,
    report: *CreateReport,
) CreateTaskError!PreparedCreate {
    const mode = requestedMode(self, input.approval);
    var model_intent = if (input.model_ref) |model|
        task_state.ModelIntent.init(self.allocator, model, 1) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidModelIntent => return error.InvalidTaskModel,
        }
    else
        null;
    var intent_live = true;
    errdefer if (intent_live) if (model_intent) |*intent| intent.deinit(self.allocator);
    const execution_model = (try input.text.project(
        input.model,
        input.max_model_id_bytes,
        &.{},
        0,
    )).value;
    var model_live = true;
    errdefer if (model_live) input.text.discardCandidate(execution_model);
    const projected_workspace = try input.text.project(
        input.workspace_root,
        input.max_workspace_bytes,
        &.{input.execution.projectedKey()},
        0,
    );
    var workspace_live = true;
    errdefer if (workspace_live)
        input.text.discardCandidate(projected_workspace.value);
    const title = (try input.text.project(
        "",
        input.max_title_bytes,
        &.{},
        0,
    )).value;
    var title_live = true;
    errdefer if (title_live) input.text.discardCandidate(title);
    var execution = try owned_task_execution.OwnedTaskExecution.clone(
        self.allocator,
        input.execution,
    );
    execution.source_generation = input.source_generation;
    execution.credential_generation = input.credential_generation;
    execution.model_intent_revision = if (input.source_generation != 0)
        if (model_intent) |intent| intent.revision else 0
    else
        0;
    errdefer execution.deinit();
    var epoch_storage: [32]u8 = undefined;
    const epoch_token = std.fmt.bufPrint(
        &epoch_storage,
        "{d}",
        .{input.workspace_epoch},
    ) catch unreachable;
    const permission = agentSessionPermission(mode.profile());
    // Read, not taken. A Session now carries the Task it belongs to, so
    // the identity has to exist before the Session does -- but *taking*
    // it here would burn an id whenever opening the Session fails, and
    // Task ids are durable and user-visible, so they would start
    // skipping for a reason nobody could see. `create` still takes it,
    // and asserts it got the one the Session was opened with: nothing
    // else can take an id in between, and that is now checked rather
    // than assumed.
    const task_id = try runtime.peekCreateTaskId(self);
    var model_declarations: [models_contract.max_model_declarations]agent.ModelDeclaration = undefined;
    std.debug.assert(input.execution.target.model_declarations.len <= model_declarations.len);
    for (input.execution.target.model_declarations, 0..) |entry, index| model_declarations[index] = .{ .model = entry.model, .image_input = entry.facts.image_input, .max_input_tokens = entry.facts.max_input_tokens, .max_output_tokens = entry.facts.max_output_tokens };
    if (input.shared) |shared| {
        const binding: task_state.shared_session.Binding = try .init(self.allocator, shared.session_id, .metawork, shared.root);
        // Nothing fails from here on: the candidate takes everything.
        var unused = execution.take();
        self.retireCredential(input.release, unused.projectedSecret());
        unused.deinit();
        if (input.pinned_catalog.*) |*snapshot| {
            input.release.releaseProjectionBytes(snapshot.projected_bytes);
            snapshot.deinit();
            input.pinned_catalog.* = null;
        }
        var candidate: CreateCandidate = .{
            .execution_generation = input.execution.execution_generation,
            .execution_protocol = input.protocol,
            .execution_model = execution_model,
            .model_intent = model_intent,
            .reasoning_effort = input.reasoning_effort,
            .permission_profile = mode.profile(),
            .permission_review_delegated = mode == .auto_review,
            .permission_interaction = .interactive,
            .workspace_id = input.workspace_id,
            .workspace_epoch = input.workspace_epoch,
            .workspace_root = projected_workspace.value,
            .title = title,
            .session = null,
            .shared = .{ .shared = binding },
        };
        model_live = false;
        intent_live = false;
        workspace_live = false;
        title_live = false;
        return install(self, &input, &candidate, task_id, mode);
    }
    // An MCP-bearing candidate whose selection MCP refuses opens once more
    // without it: the membership is optional authority. A refusal of a
    // create that carries no selection is not recoverable here.
    var mcp_selection = input.mcp_selection;
    var mcp_authority = input.mcp_authority;
    var mcp_digest = input.mcp_digest;
    var binding = while (true) break task_agent_session.Binding.open(input.agent_runtime, .{
        .durable_budget = input.durable_budget,
        .task_id = task_id,
        // A fresh Task starts at the durable default, and this is the one
        // place that has to agree with it.
        .binding_epoch = task_state.DurableTaskRecord.initial_binding_epoch,
        .model_binding = .{
            .model_declarations = model_declarations[0..input.execution.target.model_declarations.len],
            .target = .{
                .provider_id = input.execution.target.provider_id,
                .protocol = agent_protocol.toAgent(input.execution.target.protocol),
                .base_url = input.execution.target.base_url,
                .model = input.model,
            },
            .credential = input.execution.api_key,
        },
        .permission_mode = permission.mode,
        .shell_policy = permission.shell,
        .workspace = .{
            .canonical_root = input.workspace_root,
            .trust = switch (input.workspace_trust) {
                .explicitly_trusted => .explicitly_trusted,
                .temporary => |root| .{ .temporary = root },
            },
        },
        .canonical_user_home = input.canonical_user_home,
        .workspace_epoch = if (input.canonical_user_home.len != 0)
            epoch_token
        else
            "",
        .skill_catalog = input.skill_catalog,
        .skill_policy = if (input.skill_catalog != null) .{
            .granted_skill_ids = input.granted_skill_ids,
        } else null,
        .mcp_selection = mcp_selection,
    }) catch |err| switch (err) {
        error.SessionCapacity => return sessionPressure(self, &input, report),
        error.McpNotRefreshed, error.InvalidMcpSelection, error.StaleMcpSelection => {
            if (mcp_selection == null) return err;
            report.mcp_dropped = true;
            mcp_selection = null;
            mcp_authority = .unavailable;
            mcp_digest = input.empty_mcp_digest;
            continue;
        },
        else => return err,
    };
    var pinned: ?product_skill.catalog.Snapshot = input.pinned_catalog.*;
    input.pinned_catalog.* = null;
    var candidate = CreateCandidate{
        .execution_generation = input.execution.execution_generation,
        .execution_protocol = input.protocol,
        .execution_model = execution_model,
        .model_intent = model_intent,
        .reasoning_effort = input.reasoning_effort,
        .permission_profile = mode.profile(),
        .permission_review_delegated = mode == .auto_review,
        .permission_interaction = switch (input.approval) {
            .interactive => .interactive,
            .noninteractive => .noninteractive,
        },
        .workspace_id = input.workspace_id,
        .workspace_epoch = input.workspace_epoch,
        .workspace_root = projected_workspace.value,
        .title = title,
        .session = .{
            .binding = binding.take(),
            .execution = execution.take(),
            .pinned_catalog = pinned,
            .mcp_authority = mcp_authority,
            .mcp_digest = mcp_digest,
        },
    };
    model_live = false;
    intent_live = false;
    workspace_live = false;
    title_live = false;
    pinned = null;
    return install(self, &input, &candidate, task_id, mode);
}

/// Puts the candidate, which this takes, among the Tasks.
fn install(self: *Runtime, input: *const CreateTaskInput, candidate: *CreateCandidate, task_id: u64, mode: task_state.ApprovalMode) CreateError!PreparedCreate {
    input.workspace_order.apply();
    var result = create(
        self,
        candidate,
        task_id,
        input.max_runs,
        input.max_compacts,
        input.max_ui_history,
        input.release,
    ) catch |err| {
        input.workspace_order.rollback();
        return err;
    };
    if (remembersMode(input)) {
        result.previous_default_approval_mode = self.default_approval_mode;
        self.default_approval_mode = mode;
    }
    return result;
}

/// Takes every owned field in `candidate` on entry. Failure closes the
/// fresh Session and releases all candidate resources; success publishes a
/// fully formed Task as a prepared candidate for the composition-owned
/// durable decision.
pub fn create(
    self: *Runtime,
    candidate: *CreateCandidate,
    task_id: u64,
    max_runs: usize,
    max_compacts: usize,
    max_ui_history: usize,
    release: ReleaseEffects,
) CreateError!PreparedCreate {
    var owned = candidate.*;
    candidate.* = undefined;
    var owned_live = true;
    errdefer if (owned_live) deinitCreateCandidate(self, &owned, release);
    const slot = try runtime.reserveCreateSlot(self);
    const runs = try self.allocator.alloc(?task_state.RunRecord, max_runs);
    var runs_owned = true;
    errdefer if (runs_owned) self.allocator.free(runs);
    @memset(runs, null);
    const compacts = try self.allocator.alloc(?task_state.CompactRecord, max_compacts);
    var compacts_owned = true;
    errdefer if (compacts_owned) self.allocator.free(compacts);
    @memset(compacts, null);
    const ui_history = try self.allocator.alloc(?task_state.UiRecord, max_ui_history);
    var ui_history_owned = true;
    errdefer if (ui_history_owned) self.allocator.free(ui_history);
    @memset(ui_history, null);
    // The Session was opened for this id, so the two must be the same id.
    // Checked rather than trusted: the gap between the read and the take
    // is where a second taker would show up.
    const taken = try runtime.takeCreateTaskId(self);
    std.debug.assert(taken == task_id);
    const previous_next_recent_order = self.next_recent_order;
    const record = try self.allocator.create(task_state.Task);
    record.* = .{
        .durable = .{
            .id = task_id,
            .recent_order = self.takeRecentOrder(),
            .execution_generation = owned.execution_generation,
            .execution_protocol = owned.execution_protocol,
            .execution_model = owned.execution_model,
            .model_intent = owned.model_intent,
            .reasoning_effort = owned.reasoning_effort,
            .permission_profile = owned.permission_profile,
            .permission_review_delegated = owned.permission_review_delegated,
            .permission_interaction = owned.permission_interaction,
            .workspace_id = owned.workspace_id,
            .workspace_epoch = owned.workspace_epoch,
            .workspace_root = owned.workspace_root,
            .title = owned.title,
            .runs = runs,
            .compacts = compacts,
            .ui_history = ui_history,
            .shared = owned.shared,
        },
        .shared_id_unrecorded = owned.shared == .shared,
        .runtime = if (owned.session) |*session| .{
            .mcp_authority = session.mcp_authority,
            .mcp_digest = session.mcp_digest,
            .attachment = .{ .attached = .{
                .binding = session.binding.take(),
                .execution = session.execution.take(),
                .pinned_catalog = session.pinned_catalog,
            } },
        } else .{},
    };
    self.tasks[slot] = record;
    runs_owned = false;
    compacts_owned = false;
    ui_history_owned = false;
    owned_live = false;
    owned = undefined;
    return .{
        .runtime = self,
        .slot = slot,
        .task_id = task_id,
        .previous_next_recent_order = previous_next_recent_order,
        .release = release,
    };
}

fn deinitCreateCandidate(
    self: *Runtime,
    candidate: *CreateCandidate,
    effects: ReleaseEffects,
) void {
    if (candidate.session) |*session| {
        switch (session.binding.state()) {
            .owned => {
                switch (session.binding.closeOutcome(.session_close)) {
                    .closed => {},
                    .failure => @panic("fresh Task Session close failed during create rollback"),
                }
                session.binding.releaseClosed() catch |err| {
                    if (err == error.RuntimeShuttingDown)
                        session.binding.abandonForRuntimeDeinit()
                    else
                        @panic("fresh Task Session release failed during create rollback");
                };
            },
            .closed => session.binding.releaseClosed() catch
                session.binding.abandonForRuntimeDeinit(),
            .released, .relinquished, .moved, .fixture, .abandoned => {},
        }
        const credential = session.execution.projectedSecret();
        self.retireCredential(effects, credential);
        session.execution.deinit();
        if (session.pinned_catalog) |*catalog| {
            effects.releaseProjectionBytes(catalog.projected_bytes);
            catalog.deinit();
        }
    }
    candidate.shared.deinit(self.allocator);
    if (candidate.model_intent) |*intent| intent.deinit(self.allocator);
    releaseProjectedSlice(self, effects, candidate.execution_model);
    releaseProjectedSlice(self, effects, candidate.workspace_root);
    releaseProjectedSlice(self, effects, candidate.title);
    candidate.* = undefined;
}
