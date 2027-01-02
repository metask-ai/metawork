//! Task's permission requests (docs/product-architecture.md
//! §3, §4.3): answering a request from the Task's policy and remembered grants,
//! a person's answer, the automatic review's preparation and acceptance, and
//! the request records and grants they leave. The approval mode they answer
//! under is `approval.zig`'s.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const models_contract = @import("metawork_product_models_contract");
const log = @import("metawork_log_contract");
const credential_match = @import("product_credential_match");
const task_state = @import("product_task_state");
const quote = task_state.quote;
const task_persistence = @import("product_task_persistence");
const task_policy = @import("product_task_policy");
const task_view = @import("product_task_view");
const task_execution = @import("product_task_execution");
const task_attachment = @import("product_task_attachment");
const task_agent_session = @import("product_task_agent_session");
const owned_task_execution = @import("product_task_execution_binding");
const permission_review = @import("product_permission_review");
const permission_decision = @import("product_permission_decision");
const runtime_module = @import("runtime.zig");
const Runtime = runtime_module.Runtime;
const find = runtime_module.findTask;
const findConst = runtime_module.findTaskConst;
const ReviewState = runtime_module.ReviewState;
const PermissionReviewIdentity = runtime_module.PermissionReviewIdentity;
const PermissionReviewOutcome = runtime_module.PermissionReviewOutcome;
const TextProjection = runtime_module.TextProjection;
const OperationEffects = runtime_module.OperationEffects;
const ReleaseEffects = runtime_module.ReleaseEffects;
const ExecutorPort = runtime_module.ExecutorPort;
const DurableCommit = runtime_module.DurableCommit;
const ControlError = runtime_module.ControlError;
const hasInsertingInputs = runtime_module.hasInsertingInputs;
const growHistory = runtime_module.growHistory;
const takeActivityOrder = runtime_module.takeActivityOrder;
const PreparedUiResponse = runtime_module.PreparedUiResponse;
const failUiRequestIdentityCollision = runtime_module.failUiRequestIdentityCollision;

pub const PermissionChoice = enum {
    allow_once,
    allow_session,
    deny_once,
    deny_session,
};

pub const UiResponse = struct { permission: PermissionChoice };

pub const ReviewSubReason = enum {
    stale_request,
    request_unavailable,
    invalid_request,
    choice_unavailable,
    invalid_reason,
    projection_failed,
    response_failed,
    commit_failed,
    commit_outcome_unknown,
    delivery_failed,
    /// Not a defect: a known credential is an argument's key or a number,
    /// so the request was not sent to the reviewer. Its cause stays
    /// `unavailable`; this tells it apart in the log only.
    sensitive_arguments,

    /// A step of taking the reviewer's answer failed, as opposed to a
    /// request MetaWork chose not to send.
    fn defect(self: ReviewSubReason) bool {
        return self != .sensitive_arguments;
    }
};

pub const ReviewLogResult = struct {
    outcome: enum { allow_once, deny, needs_user, failed, not_started, abandoned, skipped },
    cause: ?ReviewState.Cause = null,
    sub_reason: ?ReviewSubReason = null,
    http_status: ?u16 = null,

    fn origin(self: @This()) ?log.Origin {
        if (self.sub_reason) |sub| if (sub.defect()) return .internal;
        return switch (self.cause orelse return null) {
            .reviewer_concern, .rejection_limit => null,
            .context_incomplete, .capacity => .internal,
            .invalid_response => .external_service,
            .call_failed => if (self.http_status != null) .external_service else .environment,
            .timeout => .environment,
            .input_changed => .user,
            .state_changed, .sensitive_location, .unverifiable_target => null,
            .unavailable => .unknown,
        };
    }
};

/// Transferable job data. No Task/Run pointer, Session access, lease or effect port.
pub const PreparedPermissionReview = struct {
    allocator: std.mem.Allocator,
    identity: PermissionReviewIdentity,
    input: permission_review.Input,
    bytes: []u8,
    execution: owned_task_execution.OwnedTaskExecution,
    observation: ReviewState.Observation,

    pub fn deinit(self: *PreparedPermissionReview) void {
        self.execution.deinit();
        std.crypto.secureZero(u8, self.bytes);
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// The reviewer's usage, in the shape a review audit keeps.
pub fn reviewUsage(value: @FieldType(permission_review.Suggestion, "usage")) ReviewState.Usage {
    return .{
        .input_tokens = value.input_tokens,
        .output_tokens = value.output_tokens,
        .cache_read_input_tokens = value.cache_read_input_tokens,
        .cache_creation_input_tokens = value.cache_creation_input_tokens,
    };
}

pub const PermissionReviewEffects = struct {
    context: *anyopaque,
    /// Required durable commit, unlike best-effort human approvals.
    commit_fn: *const fn (*anyopaque) DurableCommit,
    text: TextProjection,
};

pub const review_constraints = permission_review.review_constraints;
pub const review_authorization = permission_review.review_authorization;

pub fn recordPermissionAnswer(self: *Runtime, task_id: u64, record: *const task_state.UiRecord) void {
    const sink = self.log_sink orelse return;
    const Choice = enum { allow_once, allow_session, deny_once, deny_session, cancelled, unanswered, skipped_for_input };
    sink.record(.info, .@"permission.answered", .{
        .task_id = task_id,
        .run_id = record.run_id,
        .answered_by = record.answered_by,
        .choice = @as(Choice, switch (record.state) {
            .allowed_once => .allow_once,
            .allowed_always => .allow_session,
            .denied => .deny_once,
            .denied_session => .deny_session,
            .cancelled => .cancelled,
            .unanswered => .unanswered,
            .skipped_for_input => .skipped_for_input,
        }),
        .tool_namespace = record.log_namespace,
        .grant_id = record.grant_id,
    });
}

/// Answers the request Product is adopting when MetaWork's own decision
/// settles it without a person: a routine read, a hard limit, a host the
/// user wrote, an installed MCP tool, or an answer this Task remembered.
/// Core receives allow_once or deny_once; the history leaves out what
/// `answered` names. Every other outcome, and every failure here, leaves the
/// request to the reviewer or the card; one MetaWork keeps from the
/// reviewer is settled to a person at once.
pub const PolicyAnswer = enum {
    /// A person or the reviewer decides.
    unanswered,
    /// Answered without a history record: a routine read, a fetch in full
    /// access, which AgentCore alone would have allowed, or an installed MCP
    /// tool.
    answered,
    /// Answered, and the history records why.
    recorded,
};

fn isHostTool(tool: anytype, name: []const u8) bool {
    return tool.namespace == .host and std.mem.eql(u8, tool.name, name);
}

/// Keeps a ManageScheduledTasks or SeparateTask request's arguments for
/// Control, which writes what its card and the reviewer show. A copy that
/// cannot be made leaves the card with the arguments alone, and then a
/// separate Task cannot be allowed (`prepareUiRecord`).
fn noteScheduledTasksCall(allocator: std.mem.Allocator, task: *task_state.Task, observation: agent.SessionPort.PendingUiObservation, request: agent.PermissionRequest) void {
    const separate = isHostTool(request.tool, agent.separate_task.name);
    if (!separate and !isHostTool(request.tool, agent.scheduled_tasks.name)) return;
    if (task.scheduled_tasks_call) |*previous| {
        if (previous.matches(observation.run_id, observation.request_id)) return;
        previous.deinit(allocator);
        task.scheduled_tasks_call = null;
    }
    const arguments = allocator.dupe(u8, request.arguments_json) catch return;
    task.scheduled_tasks_call = .{ .separate = separate, .run_id = observation.run_id, .request_id = observation.request_id, .arguments = arguments };
}

/// Whether a separate Task's card does not say yet what it starts: then nobody
/// can allow it, and the card offers no allow.
pub fn startUnready(allocator: std.mem.Allocator, task: *const task_state.Task, run_id: u64, request_id: u64, request: agent.PermissionRequest) bool {
    if (!isHostTool(request.tool, agent.separate_task.name)) return false;
    var refusal: agent.separate_task.Refusal = .unavailable;
    var parsed = agent.separate_task.parse(allocator, request.arguments_json, &refusal) catch |err| return err == error.OutOfMemory;
    defer parsed.deinit();
    if (parsed.request != .start) return false;
    const call = task.scheduled_tasks_call orelse return true;
    return !call.matches(run_id, request_id) or call.presentation == null;
}

pub fn answerFromPolicy(
    self: *Runtime,
    task: *task_state.Task,
    access: *task_agent_session.Access,
    observation: agent.SessionPort.PendingUiObservation,
) PolicyAnswer {
    var pending = access.copyPendingUiRequest(self.allocator) catch return .unanswered;
    defer {
        std.crypto.secureZero(u8, pending.json);
        pending.deinit();
    }
    if (pending.run_id != observation.run_id or pending.request_id != observation.request_id) return .unanswered;
    var parsed = agent.decodePermissionRequest(self.allocator, pending.json) catch return .unanswered;
    defer {
        std.crypto.secureZero(u8, @constCast(parsed.value().arguments_json));
        parsed.deinit();
    }
    const answer = settleFromPolicy(self, task, access, observation, parsed.value(), pending.facts);
    // Whatever left it to a person, the card says what it does.
    if (answer == .unanswered) noteScheduledTasksCall(self.allocator, task, observation, parsed.value());
    return answer;
}

fn settleFromPolicy(
    self: *Runtime,
    task: *task_state.Task,
    access: *task_agent_session.Access,
    observation: agent.SessionPort.PendingUiObservation,
    request: agent.PermissionRequest,
    facts: agent.PermissionFacts,
) PolicyAnswer {
    // A Task changing approval mode, stopping or closing decides by hand;
    // a request raised under the previous policy also stays a person's.
    if (task.approval_change != null or task.runtime.cancel_requested or
        task.runtime.close_requested or task.deletion != .idle or
        task.runtime.active_run_id != observation.run_id)
        return .unanswered;
    const run = task_state.findRun(task.durable.runs, observation.run_id) orelse return .unanswered;
    if (run.prior_policy_request_id == observation.request_id or
        task_state.terminalPayload(run) != null or run.pending_termination.load(.acquire) != .none)
        return .unanswered;
    if (request.run_id != observation.run_id) return .unanswered;
    const input = self.allocator.create(PolicyInput) catch return .unanswered;
    defer self.allocator.destroy(input);
    input.* = .{};
    const outcome = input.decide(self, task, request, facts) catch return .unanswered;
    const Answer = struct { choice: agent.PermissionChoice, state: task_state.UiRecordState, source: permission_decision.Source };
    const answer: Answer = switch (outcome) {
        .ask => |ask| {
            // Settled at once so the card shows its reason; review
            // preparation decides again whatever happens here.
            if (!ask.reviewable and reviewTaskEligible(task)) {
                const previous_approval_order = task.pendingApprovalOrder(run.id);
                task.runtime.permission_review.settle(observation.request_id, .{ .cause = policyHandoffCause(ask) });
                notePendingApprovalGroupChange(task, previous_approval_order);
            }
            return .unanswered;
        },
        .allow => |source| .{ .choice = .allow_once, .state = .allowed_once, .source = source },
        .deny => |source| .{ .choice = .deny_once, .state = .denied, .source = source },
    };
    if (std.mem.indexOfScalar(agent.PermissionChoice, request.responses, answer.choice) == null) return .unanswered;
    const basis = policyBasis(answer.source) orelse {
        access.respondPermission(observation.run_id, observation.request_id, answer.choice) catch return .unanswered;
        recordPolicyAnswer(self, task.durable.id, observation, request.tool.namespace, answer.choice, logBasis(answer.source), null);
        return .answered;
    };
    ensureUiHistory(self.allocator, task) catch return .unanswered;
    var record = task_state.UiRecord{
        .request_id = observation.request_id,
        .run_id = observation.run_id,
        .kind = .permission,
        .state = answer.state,
        .answered_by = .policy,
        .grant_id = sourceGrant(answer.source),
        .policy_basis = basis,
    };
    fillUiRecord(&record, request, run.redactionSecrets());
    access.respondPermission(observation.run_id, observation.request_id, answer.choice) catch return .unanswered;
    // Classified as new by the caller in this same pass.
    const inserted = pushUiRecord(task, record);
    std.debug.assert(inserted == .inserted);
    recordPolicyAnswer(self, task.durable.id, observation, request.tool.namespace, answer.choice, logBasis(answer.source), record.grant_id);
    return .recorded;
}

/// Why MetaWork answered, as the log names it.
pub const LogBasis = enum { routine, grant, hard_limit, user_named_host, mcp_tool, routine_host_tool };

pub fn logBasis(source: permission_decision.Source) LogBasis {
    return switch (source) {
        .routine => .routine,
        .grant => .grant,
        .hard_limit => .hard_limit,
        .user_named_host => .user_named_host,
        .mcp_tool => .mcp_tool,
        .routine_host_tool => .routine_host_tool,
    };
}

/// One policy answer, with how long the request waited from the moment
/// the Agent raised it: the callback, the link and Product's main thread.
pub fn recordPolicyAnswer(
    self: *Runtime,
    task_id: u64,
    observation: agent.SessionPort.PendingUiObservation,
    namespace: agent.PermissionToolNamespace,
    choice: agent.PermissionChoice,
    basis: LogBasis,
    grant_id: ?u64,
) void {
    const sink = self.log_sink orelse return;
    const latency_ms: ?u64 = if (observation.raised_boot_ms == 0) null else if (self.log_clock.now()) |now| now -| observation.raised_boot_ms else null;
    // Answers the history does not record are logged at debug.
    const recorded = switch (basis) {
        .routine, .mcp_tool, .routine_host_tool => false,
        .grant, .hard_limit, .user_named_host => true,
    };
    sink.record(if (recorded) .info else .debug, .@"permission.answered", .{
        .task_id = task_id,
        .run_id = observation.run_id,
        .answered_by = .policy,
        .choice = choice,
        .tool_namespace = namespace,
        .policy_basis = basis,
        .grant_id = grant_id,
        .latency_ms = latency_ms,
    });
}

/// `remember_text` is the projection a card is drawn with; a remembered
/// allow is checked against it. Null for an answer that remembers
/// nothing, and then a remembered allow is refused.
pub fn respondUi(
    self: *Runtime,
    task_id: u64,
    run_id: u64,
    request_id: u64,
    response: UiResponse,
    remember_text: ?task_view.TextProjection,
) ControlError!PreparedUiResponse {
    const task = find(self, task_id) orelse return error.UnknownTask;
    const run_record = task_state.findRun(task.durable.runs, run_id) orelse
        return error.NoSuchRun;
    var access = task.runtime.acquireAccess() catch return error.TaskClosing;
    errdefer access.deinit();
    const pending = access.pendingUiObservation() orelse
        return error.NoPendingUiRequest;
    if (pending.run_id != run_id or pending.request_id != request_id)
        return error.StaleUiResponse;
    var grant: ?task_state.PermissionGrant = null;
    const record = try prepareUiRecord(
        self,
        task,
        &access,
        run_id,
        request_id,
        response,
        run_record.redactionSecrets(),
        &grant,
        remember_text,
    );
    defer if (grant) |value| self.allocator.free(value.key);
    try ensureUiHistory(self.allocator, task);
    if (grant != null) try task.durable.permission_grants.items.ensureUnusedCapacity(self.allocator, 1);
    const history_slot = task.durable.ui_history_next;
    const previous_history_record = task.durable.ui_history[history_slot];
    const previous_history_next = task.durable.ui_history_next;
    const previous_history_count = task.durable.ui_history_count;
    const previous_pending_request_id = task.runtime.pending_ui_request_id;
    const previous_pending_order = task.runtime.pending_ui_order;
    const previous_activity_order = run_record.next_activity_order;
    const previous_review_state = task.runtime.permission_review;
    const insertion = pushUiRecord(task, record);
    switch (insertion) {
        .inserted => task.runtime.permission_review.settle(request_id, .{}),
        .already_resolved => {},
        .identity_collision => {
            failUiRequestIdentityCollision(task, &access, run_id);
            return error.UiRequestIdentityCollision;
        },
    }
    // Installed with the history record it belongs to, so the next
    // request of this Run already sees it; rollback removes both.
    const grant_installed = insertion == .inserted and grant != null;
    if (grant_installed) {
        const grants = &task.durable.permission_grants;
        var value = grant.?;
        grant = null;
        value.id = grants.next_id;
        grants.next_id += 1;
        grants.items.appendAssumeCapacity(value);
        task.durable.ui_history[history_slot].?.grant_id = value.id;
    }
    return .{
        .runtime = self,
        .task = task,
        .run = run_record,
        .access = access.take(),
        .run_id = run_id,
        .request_id = request_id,
        .response = response,
        .history_slot = history_slot,
        .previous_history_record = previous_history_record,
        .previous_review_state = previous_review_state,
        .previous_history_next = previous_history_next,
        .previous_history_count = previous_history_count,
        .previous_pending_request_id = previous_pending_request_id,
        .previous_pending_order = previous_pending_order,
        .previous_activity_order = previous_activity_order,
        .history_inserted = insertion == .inserted,
        .grant_installed = grant_installed,
    };
}

/// Main-thread preparation. A failed attempt remains manual for this
/// request; polling never retries it implicitly.
pub fn preparePermissionReview(
    self: *Runtime,
    task_id: u64,
    text: TextProjection,
) !?PreparedPermissionReview {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (self.permission_reviews_closed) return null;
    if (!reviewTaskEligible(task)) return null;
    const run = task_state.findRun(task.durable.runs, task.runtime.active_run_id) orelse return null;
    if (task_state.terminalPayload(run) != null or run.pending_termination.load(.acquire) != .none)
        return null;
    var access = task.runtime.acquireAccess() catch return null;
    defer access.deinit();
    const observation = access.pendingUiObservation() orelse return null;
    if (observation.run_id != run.id or task.runtime.pending_ui_request_id != observation.request_id or
        run.prior_policy_request_id == observation.request_id or task.runtime.permission_review.settled_request_id == observation.request_id)
        return null;
    if (task.runtime.permission_review.identity) |identity| {
        if (identity.request_id == observation.request_id) return null;
    }
    const previous_approval_order = task.pendingApprovalOrder(run.id);
    defer notePendingApprovalGroupChange(task, previous_approval_order);
    task.runtime.permission_review.invalidate();
    const review = &task.runtime.permission_review;
    // Timed whether or not anything is logged: the record keeps how long
    // the review took, and the card shows it while it runs.
    review.observation = .{ .started_ms = self.log_clock.now(), .started_unix_ms = self.log_clock.nowUnixMs() };
    errdefer |err| {
        const cause: ReviewState.Cause = switch (@as(anyerror, err)) {
            error.ReviewInputLimit, error.ReviewIntentUnavailable, error.WriteFailed => .context_incomplete,
            error.OutOfMemory => .capacity,
            else => .unavailable,
        };
        recordReview(self, task_id, run.id, review.observation, .{ .outcome = if (review.phase == .reviewing) .failed else .not_started, .cause = cause });
        review.settle(observation.request_id, .{ .cause = cause, .duration_ms = self.log_clock.elapsed(review.observation.started_ms) });
    }
    var pending = try access.copyPendingUiRequest(self.allocator);
    defer {
        std.crypto.secureZero(u8, pending.json);
        pending.deinit();
    }
    if (pending.run_id != run.id or pending.request_id != observation.request_id) return null;
    var parsed = try agent.decodePermissionRequest(self.allocator, pending.json);
    defer {
        std.crypto.secureZero(u8, @constCast(parsed.value().arguments_json));
        parsed.deinit();
    }
    const request = parsed.value();
    if (request.run_id != run.id or classifyUiRecordIdentity(task.durable.ui_history, run.id, pending.request_id) != .inserted)
        return null;
    // MetaWork's own decision keeps a sensitive or unverifiable request
    // from the reviewer, whether or not adoption could settle it (an
    // approval change, a Task not yet reviewable, a failure there).
    // Deciding fails closed: the error above settles it to a person.
    {
        const input = try self.allocator.create(PolicyInput);
        defer self.allocator.destroy(input);
        input.* = .{};
        switch (try input.decide(self, task, request, pending.facts)) {
            .ask => |ask| if (!ask.reviewable) {
                review.settle(observation.request_id, .{ .cause = policyHandoffCause(ask) });
                return null;
            },
            .allow, .deny => {},
        }
    }
    const identity = reviewIdentity(task, run, pending.request_id, request.policy_generation);
    task.runtime.permission_review.identity = identity;
    task.runtime.permission_review.phase = .reviewing;
    review.observation.tool_namespace = request.tool.namespace;
    if (hasInsertingInputs(task, run.id) or inputBlocksAutomaticAllow(run)) {
        _ = finishPermissionReview(self, identity, .{ .cause = .input_changed });
        return null;
    }
    const execution = task.runtime.execution() orelse return error.ReviewUnavailable;
    var config = execution.input();
    if (config.execution_generation != run.execution_generation or config.target.protocol != run.execution_protocol)
        return error.ReviewUnavailable;
    config.target.model = run.execution_model;
    var owned_execution = try owned_task_execution.OwnedTaskExecution.clone(self.allocator, config);
    errdefer owned_execution.deinit();
    // The intent is held twice when it quotes something.
    const bytes = try self.allocator.alloc(u8, permission_review.max_input_bytes + max_review_intent_bytes);
    errdefer {
        std.crypto.secureZero(u8, bytes);
        self.allocator.free(bytes);
    }
    var writer = std.Io.Writer.fixed(bytes);
    var intent_buffer: [max_review_intent_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &intent_buffer);
    const intent = try currentReviewIntent(task.durable.runs, run, pending.input_adopted_count, &intent_buffer);
    if (std.mem.trim(u8, intent, " \t\r\n").len == 0) return error.ReviewIntentUnavailable;
    const context = latestReviewContext(run);
    const constraints = if (agent.hostToolPermissionContext(request.tool.namespace, request.tool.name)) |effects| blk: {
        const start = writer.end;
        try writer.print("{s}\n{s}", .{ review_constraints, effects });
        // What a ManageScheduledTasks call does to which plan, from the
        // Host's records: the arguments name a plan only by its id.
        if (task.scheduled_tasks_call) |call| if (call.matches(run.id, pending.request_id)) if (call.review_facts) |facts| if (facts.len != 0)
            try writer.print("\n{s}", .{facts});
        break :blk writer.buffered()[start..];
    } else review_constraints;
    const user_intent = try copyReviewField(&writer, text, intent, max_review_intent_bytes, run.redactionSecrets());
    const user_intent_quoted = try copyReviewField(&writer, text, try quotedReviewIntent(task.durable.runs, run, pending.input_adopted_count, &intent_buffer), max_review_intent_bytes, run.redactionSecrets());
    var input: permission_review.Input = .{
        .host = .{ .delegated = true, .constraints = constraints, .authorization = review_authorization, .unseen_user_messages = mayHoldUnseenMessages(task) },
        .user_intent = user_intent,
        .user_intent_quoted = user_intent_quoted,
        .request = .{
            .tool_namespace = @tagName(request.tool.namespace),
            .tool_name = try copyReviewField(&writer, text, request.tool.name, 128, run.redactionSecrets()),
            .arguments_json = try copyReviewField(&writer, text, request.arguments_json, 16 * 1024, run.redactionSecrets()),
            .working_directory = try copyReviewField(&writer, text, task.durable.workspace_root, 2 * 1024, run.redactionSecrets()),
        },
        .context = try copyReviewField(&writer, text, context, 4 * 1024, run.redactionSecrets()),
    };
    try appendReviewHistory(task, run.id, text, run.redactionSecrets(), &writer, &input);
    return .{ .allocator = self.allocator, .identity = identity, .input = input, .bytes = bytes, .execution = owned_execution, .observation = review.observation };
}

pub fn prepareNextPermissionReview(self: *Runtime, text: TextProjection) ?PreparedPermissionReview {
    for (self.tasks) |*entry| {
        const task = entry.* orelse continue;
        if (preparePermissionReview(self, task.durable.id, text) catch null) |prepared| return prepared;
    }
    return null;
}

pub fn permissionReviewCurrent(self: *const Runtime, identity: PermissionReviewIdentity) bool {
    if (self.permission_reviews_closed) return false;
    const task = findConst(self, identity.task_id) orelse return false;
    if (!reviewTaskEligible(task) or !task.runtime.permission_review.matches(identity)) return false;
    const run = task_state.findRun(task.durable.runs, identity.run_id) orelse return false;
    return task.runtime.active_run_id == identity.run_id and
        std.meta.eql(identity, reviewIdentity(task, run, identity.request_id, identity.policy_generation)) and
        task_state.terminalPayload(run) == null and run.pending_termination.load(.acquire) == .none;
}

pub fn recordReview(self: *const Runtime, task_id: u64, run_id: u64, observation: ReviewState.Observation, result: ReviewLogResult) void {
    const sink = self.log_sink orelse return;
    const defect = if (result.sub_reason) |sub| sub.defect() else false;
    const level: log.Level = if (defect) .@"error" else switch (result.outcome) {
        .allow_once, .deny, .needs_user, .abandoned, .skipped => .info,
        .failed, .not_started => .warn,
    };
    sink.record(level, .@"permission.review_finished", .{
        .task_id = task_id,
        .run_id = run_id,
        .outcome = result.outcome,
        .cause = result.cause,
        .origin = result.origin(),
        .sub_reason = result.sub_reason,
        .http_status = result.http_status,
        .duration_ms = self.log_clock.elapsed(observation.started_ms),
        .tool_namespace = observation.tool_namespace,
    });
}

/// Control still owns the job after a user answer or Task deletion
/// invalidates the live review. Its observation survives until reap.
pub fn cancelPreparedPermissionReview(self: *Runtime, prepared: *const PreparedPermissionReview) void {
    if (!finishPermissionReview(self, prepared.identity, .{ .cause = .state_changed }))
        recordReview(self, prepared.identity.task_id, prepared.identity.run_id, prepared.observation, .{ .outcome = .abandoned, .cause = .state_changed });
}

/// Control could not prepare the review it was handed (it sanitizes, since
/// it holds the credentials); what that means for the request is Task's.
/// It never answers or expires the Agent request.
pub fn failPermissionReviewPreparation(self: *Runtime, identity: PermissionReviewIdentity, failure: permission_review.PreparationFailure) bool {
    return switch (failure) {
        .capacity => finishPermissionReview(self, identity, .{ .cause = .capacity }),
        .input_limit => finishPermissionReview(self, identity, .{ .cause = .context_incomplete }),
        // The person sees the same cause; the log says why.
        .sensitive_arguments => settleReview(self, identity, .{ .cause = .unavailable }, .sensitive_arguments, null),
        .unavailable => finishPermissionReview(self, identity, .{ .cause = .unavailable }),
    };
}

/// For capacity rejection/cancellation before a worker was started as well
/// as reviewer failure. It never answers or expires the Agent request.
pub fn finishPermissionReview(self: *Runtime, identity: PermissionReviewIdentity, explanation: task_attachment.PermissionReviewState.Explanation) bool {
    return settleReview(self, identity, explanation, null, null);
}

pub fn settleReview(self: *Runtime, identity: PermissionReviewIdentity, explanation: ReviewState.Explanation, sub_reason: ?ReviewSubReason, http_status: ?u16) bool {
    const task = find(self, identity.task_id) orelse return false;
    if (!task.runtime.permission_review.matches(identity)) return false;
    const observation = task.runtime.permission_review.observation;
    const previous_approval_order = task.pendingApprovalOrder(identity.run_id);
    var measured = explanation;
    if (measured.duration_ms == null) measured.duration_ms = self.log_clock.elapsed(observation.started_ms);
    task.runtime.permission_review.settle(identity.request_id, measured);
    notePendingApprovalGroupChange(task, previous_approval_order);
    recordReview(self, identity.task_id, identity.run_id, observation, .{
        .outcome = switch (explanation.cause) {
            .reviewer_concern => if (explanation.reviewer_denied) .deny else .needs_user,
            .state_changed => .abandoned,
            .input_changed => .skipped,
            else => .failed,
        },
        .cause = explanation.cause,
        .sub_reason = sub_reason,
        .http_status = http_status,
    });
    return true;
}

/// Called on the main thread. No LLM invocation or worker scheduling here.
/// Whether the reviewer's answer was taken; every way it was not is
/// settled and logged here (its sub-reason), so there is no error left for
/// the caller to decide on.
pub fn acceptPermissionReview(
    self: *Runtime,
    identity: PermissionReviewIdentity,
    outcome: permission_review.Outcome,
    effects: PermissionReviewEffects,
) bool {
    const task = find(self, identity.task_id) orelse return false;
    if (self.permission_reviews_closed) return false;
    if (!reviewTaskEligible(task) or !task.runtime.permission_review.matches(identity)) return false;
    const observation = task.runtime.permission_review.observation;
    var sub_reason: ReviewSubReason = .stale_request;
    // Once the model replied its usage is known, whatever happens next.
    var spent: ?ReviewState.Usage = null;
    defer _ = settleReview(self, identity, .{ .usage = spent }, sub_reason, null);
    if (task.runtime.active_run_id != identity.run_id) return false;
    const run = task_state.findRun(task.durable.runs, identity.run_id) orelse return false;
    if (!std.meta.eql(identity, reviewIdentity(task, run, identity.request_id, identity.policy_generation)) or
        task_state.terminalPayload(run) != null or run.pending_termination.load(.acquire) != .none)
        return false;
    const suggestion = switch (outcome) {
        .failure => |failure| {
            const status = switch (failure) {
                .completion => |failure_detail| if (failure_detail == .provider_rejected) @as(?u16, failure_detail.provider_rejected.status) else null,
                else => null,
            };
            _ = settleReview(self, identity, .{ .cause = switch (failure) {
                .timeout => .timeout,
                .completion => |completion_failure| switch (completion_failure) {
                    .malformed_response, .unsupported_response => .invalid_response,
                    else => .call_failed,
                },
                .invalid_output, .output_limit, .incomplete_output => .invalid_response,
                .invalid_input, .input_limit => .context_incomplete,
                .out_of_memory => .capacity,
                else => .unavailable,
            }, .usage = if (failure.usage()) |used| reviewUsage(used) else null }, null, status);
            return false;
        },
        .suggestion => |value| value,
    };
    spent = reviewUsage(suggestion.usage);
    // The reviewer allows once or hands the request to a person: it never
    // denies on its own. A step it would refuse goes to the person with its
    // reason, who may still allow it once; the audit keeps its deny.
    const allows = switch (suggestion.decision) {
        .needs_user, .deny => false,
        .allow_once => blk: {
            if (hasInsertingInputs(task, run.id) or inputBlocksAutomaticAllow(run)) {
                _ = finishPermissionReview(self, identity, .{ .cause = .input_changed, .usage = spent });
                return false;
            }
            break :blk true;
        },
    };
    // Check the exact current SDK request, not just a saved UI observation.
    var access = task.runtime.acquireAccess() catch {
        sub_reason = .request_unavailable;
        return false;
    };
    defer access.deinit();
    var pending = access.copyPendingUiRequest(self.allocator) catch |err| {
        sub_reason = switch (err) {
            error.NoPendingUiRequest, error.StaleUiResponse => .stale_request,
            else => .request_unavailable,
        };
        return false;
    };
    defer {
        std.crypto.secureZero(u8, pending.json);
        pending.deinit();
    }
    if (pending.run_id != identity.run_id or pending.request_id != identity.request_id) return false;
    var parsed = agent.decodePermissionRequest(self.allocator, pending.json) catch {
        sub_reason = .invalid_request;
        return false;
    };
    defer {
        std.crypto.secureZero(u8, @constCast(parsed.value().arguments_json));
        parsed.deinit();
    }
    const request = parsed.value();
    if (request.run_id != identity.run_id or request.policy_generation != identity.policy_generation) return false;
    if (allows and std.mem.indexOfScalar(agent.PermissionChoice, request.responses, .allow_once) == null) {
        sub_reason = .choice_unavailable;
        return false;
    }
    if (suggestion.reason.len == 0 or suggestion.reason.len > permission_review.max_reason_bytes or !validReviewReason(suggestion.reason.text())) {
        sub_reason = .invalid_reason;
        return false;
    }
    const projected = effects.text.project(suggestion.reason.text(), task_state.ui_record_detail_capacity, run.redactionSecrets(), 0) catch {
        sub_reason = .projection_failed;
        return false;
    };
    defer {
        std.crypto.secureZero(u8, projected.value);
        effects.text.discardCandidate(projected.value);
    }
    if (projected.truncated or !validReviewReason(projected.value)) {
        sub_reason = .invalid_reason;
        return false;
    }
    // A person decides what the reviewer would not allow. In an unattended
    // Run nobody answering ends the request as unanswered, not as denied.
    if (!allows) {
        _ = finishPermissionReview(self, identity, .{ .cause = .reviewer_concern, .reviewer_denied = suggestion.decision == .deny, .reason = projected.value, .usage = spent });
        return false;
    }
    var audit = task_attachment.PermissionReviewState.Audit{
        .outcome = .allow_once,
        .duration_ms = self.log_clock.elapsed(observation.started_ms),
        .usage = spent,
    };
    @memcpy(audit.reason[0..projected.value.len], projected.value);
    audit.reason_len = projected.value.len;
    task.runtime.permission_review.audit = audit;
    // The reviewer answers once only: nothing is remembered.
    var prepared = respondUi(self, identity.task_id, identity.run_id, identity.request_id, .{ .permission = .allow_once }, null) catch |err| {
        sub_reason = switch (err) {
            error.StaleUiResponse, error.NoPendingUiRequest => .stale_request,
            else => .response_failed,
        };
        return false;
    };
    if (!prepared.history_inserted) {
        prepared.rollback();
        return false;
    }
    const record = &task.durable.ui_history[prepared.history_slot].?;
    record.answered_by = .reviewer;
    record.review_authority = .{ .approval_revision = task.durable.approval_revision, .policy_generation = identity.policy_generation };
    @memcpy(record.review_reason[0..projected.value.len], projected.value);
    record.review_reason_len = projected.value.len;
    record.redacted = record.redacted or projected.redacted;
    const commit = effects.commit_fn(effects.context);
    switch (commit) {
        .committed => {},
        .failed, .outcome_unknown => {
            sub_reason = if (commit == .failed) .commit_failed else .commit_outcome_unknown;
            prepared.rollback();
            return false;
        },
    }
    prepared.deliver() catch |err| {
        sub_reason = switch (err) {
            error.StaleUiResponse, error.NoPendingUiRequest => .stale_request,
            else => .delivery_failed,
        };
        // Delivery rolls back its candidate; persist that new observation.
        _ = effects.commit_fn(effects.context);
        return false;
    };
    run.permission_auto_allowed +|= 1;
    recordReview(self, identity.task_id, run.id, observation, .{ .outcome = .allow_once });
    return true;
}

const reviewTaskEligible = task_policy.reviewTaskEligible;

pub fn reviewIdentity(task: *const task_state.Task, run: *const task_state.RunRecord, request_id: u64, policy_generation: u64) PermissionReviewIdentity {
    return .{
        .task_id = task.durable.id,
        .run_id = run.id,
        .run_generation = run.generation,
        .execution_generation = run.execution_generation,
        .binding_epoch = task.durable.binding_epoch,
        .workspace_epoch = task.durable.workspace_epoch,
        .route_id = task.runtime.routeId(),
        .request_id = request_id,
        .policy_generation = policy_generation,
        .delegation_generation = task.runtime.permission_review.generation,
    };
}

pub fn inputBlocksAutomaticAllow(run: *const task_state.RunRecord) bool {
    if (run.agent_handoff.load(.acquire) != .running) return true;
    var lease = run.execution.?.run_control.tryAcquireLease() orelse return true;
    defer lease.deinit();
    // The one caller whose restricting answer is `true`, and this function
    // already answers that way twice: a Run that is not running, and a lease
    // that cannot be acquired, both block automatic approval. An unreachable
    // link is the third of the same kind, and the only one that could not
    // happen while both halves shared an address space.
    const observation = lease.inputObservation() orelse return true;
    return observation.blocksAutomaticAllow();
}

/// Whether Core has taken a message the user inserted into this Run and the
/// model has not seen it yet. Until it does, whatever the Run asks for was
/// planned without that message. Core adopts nothing while a request waits,
/// and a request is adopted only after the events before it.
fn insertedInputUnseen(run: *const task_state.RunRecord) bool {
    for (run.additional_inputs) |entry| if (entry) |input| {
        if (input.state == .pending and input.sequence != null) return true;
    };
    return false;
}

/// Ends `request_id`, which would wait on a person or the reviewer, when the
/// user has inserted a message the model has not seen: the step is dropped,
/// the Run goes on, and the model reads the message next. False leaves the
/// request as it is.
pub fn skipForInput(self: *Runtime, task: *task_state.Task, access: *task_agent_session.Access, request_id: u64) bool {
    if (task.runtime.cancel_requested or task.runtime.close_requested or task.deletion != .idle) return false;
    const run = task_state.findRun(task.durable.runs, task.runtime.active_run_id) orelse return false;
    if (task_state.terminalPayload(run) != null or run.pending_termination.load(.acquire) != .none or
        !insertedInputUnseen(run)) return false;
    return endWithoutAnswer(self, task, access, run, request_id, .skipped_for_input);
}

/// The same for the request this Task already adopted, right after Core took
/// the message. One the Agent raised since is left to its own adoption: it
/// may come after the model saw the message.
pub fn skipPendingForInput(self: *Runtime, task_id: u64) bool {
    const task = find(self, task_id) orelse return false;
    const request_id = task.runtime.pending_ui_request_id;
    if (request_id == 0) return false;
    var access = task.runtime.acquireAccess() catch return false;
    defer access.deinit();
    return skipForInput(self, task, &access, request_id);
}

/// Ends a pending request nobody answered: records `ending`, then ends the
/// Agent's wait, and the Run goes on. The record and the ending stand or
/// fall together.
///
/// Like a policy answer, it is delivered before this pass's history
/// commit, not after it as a person's answer is. Nothing is lost by it:
/// a failed commit keeps the record in memory, and the next commit writes
/// it (history commits are best-effort for answers too); a crash before any
/// commit ends the Run as interrupted, so no result claims the step was
/// skipped.
pub fn endWithoutAnswer(
    self: *Runtime,
    task: *task_state.Task,
    access: *task_agent_session.Access,
    run: *task_state.RunRecord,
    request_id: u64,
    ending: enum { unanswered, skipped_for_input },
) bool {
    var pending = access.copyPendingUiRequest(self.allocator) catch return false;
    defer {
        std.crypto.secureZero(u8, pending.json);
        pending.deinit();
    }
    if (pending.run_id != run.id or pending.request_id != request_id) return false;
    var parsed = agent.decodePermissionRequest(self.allocator, pending.json) catch return false;
    defer {
        std.crypto.secureZero(u8, @constCast(parsed.value().arguments_json));
        parsed.deinit();
    }
    if (classifyUiRecordIdentity(task.durable.ui_history, run.id, request_id) != .inserted) return false;
    ensureUiHistory(self.allocator, task) catch return false;
    var record = task_state.UiRecord{
        .request_id = request_id,
        .run_id = run.id,
        .kind = .permission,
        .state = switch (ending) {
            .unanswered => .unanswered,
            .skipped_for_input => .skipped_for_input,
        },
        .review = task.runtime.permission_review.auditFor(run.id, request_id, self.log_clock.now()),
    };
    fillUiRecord(&record, parsed.value(), run.redactionSecrets());
    const history_slot = task.durable.ui_history_next;
    const previous_record = task.durable.ui_history[history_slot];
    const previous_next = task.durable.ui_history_next;
    const previous_count = task.durable.ui_history_count;
    const previous_request_id = task.runtime.pending_ui_request_id;
    const previous_order = task.runtime.pending_ui_order;
    const previous_activity_order = run.next_activity_order;
    const previous_review = task.runtime.permission_review;
    const inserted = pushUiRecord(task, record);
    std.debug.assert(inserted == .inserted);
    task.runtime.permission_review.settle(request_id, .{});
    (switch (ending) {
        .unanswered => access.releaseUiUnanswered(run.id, request_id),
        .skipped_for_input => access.cancelUiRequest(run.id, request_id),
    }) catch {
        rollbackUiRecord(task, run, history_slot, previous_record, previous_next, previous_count, previous_request_id, previous_order, previous_activity_order);
        task.runtime.permission_review = previous_review;
        return false;
    };
    recordPermissionAnswer(self, task.durable.id, &task.durable.ui_history[history_slot].?);
    return true;
}

pub fn latestReviewContext(run: *const task_state.RunRecord) []const u8 {
    if (run.commentary_count == 0) return "No closed Agent commentary is available; prior Tool output is omitted.";
    const end: usize = @intCast(run.commentary_ends[run.commentary_count - 1]);
    const start: usize = if (run.commentary_count < 2) 0 else @intCast(run.commentary_ends[run.commentary_count - 2]);
    return run.assistant.list.items[start..end];
}

/// The most a review holds of what the user asked for.
pub const max_review_intent_bytes: usize = 8 * 1024;

/// What the user asked this Run for. A retry works on the request of the
/// Run it retries, with what the user added to that one. A message that
/// quotes something only says so: `quotedReviewIntent` holds the text.
pub fn currentReviewIntent(runs: []const ?task_state.RunRecord, run: *const task_state.RunRecord, adopted_count: u32, buffer: []u8) ![]const u8 {
    const words = try measureReviewIntent(runs, run, adopted_count, buffer);
    var writer = std.Io.Writer.fixed(buffer);
    var room = quote.ReviewRoom.omitting(buffer.len - words.len);
    _ = try writeReviewIntent(runs, run, adopted_count, &room, &writer);
    return writer.buffered();
}

/// The same with what the messages quote, apart from the user's words and in
/// the room those leave; empty when nothing is quoted.
pub fn quotedReviewIntent(runs: []const ?task_state.RunRecord, run: *const task_state.RunRecord, adopted_count: u32, buffer: []u8) ![]const u8 {
    const words = try measureReviewIntent(runs, run, adopted_count, buffer);
    if (words.quotes == 0) return "";
    var writer = std.Io.Writer.fixed(buffer);
    var room = quote.ReviewRoom.init(buffer.len - words.len, words.quotes);
    _ = try writeReviewIntent(runs, run, adopted_count, &room, &writer);
    return writer.buffered();
}

fn measureReviewIntent(runs: []const ?task_state.RunRecord, run: *const task_state.RunRecord, adopted_count: u32, buffer: []u8) !struct { len: usize, quotes: usize } {
    var writer = std.Io.Writer.fixed(buffer);
    var nothing = quote.ReviewRoom.omitting(0);
    const quotes = try writeReviewIntent(runs, run, adopted_count, &nothing, &writer);
    return .{ .len = writer.end, .quotes = quotes };
}

/// Each message's words, then what it quotes as `room` allows. Returns how
/// many quotes there are.
fn writeReviewIntent(runs: []const ?task_state.RunRecord, run: *const task_state.RunRecord, adopted_count: u32, room: *quote.ReviewRoom, writer: *std.Io.Writer) !usize {
    var root_buffer: [max_review_intent_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &root_buffer);
    const request = task_policy.requestTurns(runs, run) orelse return error.ReviewIntentUnavailable;
    try writer.writeAll(try reviewIntent(request.words(), &root_buffer));
    try room.write(request.words().quoted(), writer);
    var quotes = request.words().quoted().len;
    if (goalMessage(&request)) |first| {
        // What the user said since the goal was set, in order, as far as it
        // still counts. What AgentCore writes for a round is none of it.
        for (runs) |*entry| if (entry.*) |*turn| {
            if (turn.id >= run.id or !inGoalIntent(first, turn)) continue;
            if (turn != first and turn.input.isMessage()) {
                try writer.writeAll(added_instruction);
                try writer.writeAll(try reviewIntent(&turn.input, &root_buffer));
                try room.write(turn.input.quoted(), writer);
                quotes += turn.input.quoted().len;
            }
            quotes += try writeAdopted(turn, room, writer);
        };
    } else {
        const earlier = request.turns();
        for (earlier[0 .. earlier.len - 1]) |turn| quotes += try writeAdopted(turn, room, writer);
    }
    for (1..@as(usize, adopted_count) + 1) |sequence| {
        const record = for (run.additional_inputs) |*entry| {
            const record = if (entry.*) |*value| value else continue;
            if (record.sequence == @as(u32, @intCast(sequence))) break record;
        } else return error.ReviewIntentUnavailable;
        quotes += try writeAddedInstruction(record, room, writer);
    }
    return quotes;
}

/// The Run of the message that set the goal `request` works on, if it does.
fn goalMessage(request: *const task_policy.RequestTurns) ?*const task_state.RunRecord {
    const turns = request.turns();
    return if (turns.len > 1 and turns[1].input == .goal) turns[0] else null;
}

/// Whether what the user said for `turn` is part of the intent of a goal set
/// by `first`. A message that was replaced, that the model never had, or that
/// left the shared conversation is not.
pub fn inGoalIntent(first: *const task_state.RunRecord, turn: *const task_state.RunRecord) bool {
    if (turn == first) return true;
    return turn.id > first.id and turn.superseded_by_run_id == null and task_policy.turnTakenIn(turn) and
        turn.shared_copy != .rewound and turn.shared_copy != .left_out;
}

fn writeAdopted(turn: *const task_state.RunRecord, room: *quote.ReviewRoom, writer: *std.Io.Writer) !usize {
    const adopted = task_policy.adoptedInputs(turn) catch return error.ReviewIntentUnavailable;
    var quotes: usize = 0;
    for (adopted.items()) |record| quotes += try writeAddedInstruction(record, room, writer);
    return quotes;
}

const added_instruction = "\n\n[Additional user instruction]\n";

fn writeAddedInstruction(record: *const task_state.AdditionalInput, room: *quote.ReviewRoom, writer: *std.Io.Writer) !usize {
    try writer.writeAll(added_instruction);
    try writer.writeAll(record.text);
    try room.write(record.quotes, writer);
    return record.quotes.len;
}

pub fn historicalReviewMessageCount(run: *const task_state.RunRecord) usize {
    // A retry or a goal's round has no message of its own.
    var count: usize = @intFromBool(run.input.isMessage());
    for (run.additional_inputs) |entry| if (entry) |record| {
        if (record.state == .adopted) count += 1;
    };
    return count;
}

/// An earlier message in the user's words. What it quoted is only mentioned:
/// the words of every message come first.
pub fn writeHistoricalReviewMessage(writer: *std.Io.Writer, text: TextProjection, value: []const u8, quotes: []const quote.Record, secrets: []const []const u8) !void {
    if (value.len > permission_review.max_input_bytes or !std.unicode.utf8ValidateSlice(value)) return error.ReviewInputLimit;
    const projected = try text.project(value, permission_review.max_input_bytes, secrets, 0);
    defer {
        std.crypto.secureZero(u8, projected.value);
        text.discardCandidate(projected.value);
    }
    if (projected.truncated) return error.ReviewInputLimit;
    try writer.writeByte('"');
    try std.json.Stringify.encodeJsonStringChars(projected.value, .{}, writer);
    if (quotes.len != 0) try std.json.Stringify.encodeJsonStringChars(quote.review_omitted, .{}, writer);
    try writer.writeByte('"');
}

pub fn writeReviewHistoryGroup(writer: *std.Io.Writer, run: *const task_state.RunRecord, text: TextProjection, secrets: []const []const u8) !void {
    var root_buffer: [8 * 1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &root_buffer);
    try writer.print("{{\"run_id\":\"{d}\",\"messages\":[", .{run.id});
    var separated = false;
    if (run.input.isMessage()) {
        try writeHistoricalReviewMessage(writer, text, try reviewIntent(&run.input, &root_buffer), run.input.quoted(), secrets);
        separated = true;
    }
    const count = historicalReviewMessageCount(run);
    var previous: u32 = 0;
    for (@intFromBool(separated)..count) |_| {
        var next: ?*const task_state.AdditionalInput = null;
        for (run.additional_inputs) |*entry| if (entry.*) |*record| {
            if (record.state != .adopted) continue;
            const sequence = record.sequence orelse return error.ReviewIntentUnavailable;
            if (sequence <= previous) continue;
            if (next == null or sequence < next.?.sequence.?) next = record;
        };
        const record = next orelse return error.ReviewIntentUnavailable;
        if (separated) try writer.writeByte(',');
        separated = true;
        try writeHistoricalReviewMessage(writer, text, record.text, record.quotes, secrets);
        previous = record.sequence.?;
    }
    try writer.writeAll("]}");
}

/// Whether the conversation may hold user messages the reviewer does not get:
/// its history is made of the Task's own Runs. Every part that was not told for
/// one of theirs counts, whoever it is said to be of. One said to be of
/// MetaWork's own (`interrupted_run`) may be somebody else's
/// (`task_policy.editablePosition`).
///
/// A Task that never shared has none. One that shares nothing any more keeps
/// them, as its conversation does. Nothing new waits to be sorted while a Run
/// asks for permission: a Session is opened for a Run only once all that is
/// there is sorted, and nobody else can write while it is open.
fn mayHoldUnseenMessages(task: *const task_state.Task) bool {
    return task.durable.foreign_segments.items.len != 0;
}

/// Host owns evidence selection and sanitization. Complete recent groups are
/// packed backwards so their final order remains chronological. The reviewer
/// later applies the exact encoded budget after Control's fresh secret scrub.
/// Only messages the conversation still shows are history, or counted as left
/// out of it.
pub fn appendReviewHistory(task: *const task_state.Task, current_id: u64, text: TextProjection, secrets: []const []const u8, writer: *std.Io.Writer, input: *permission_review.Input) !void {
    const runs = task.durable.runs;
    // From the message that set a goal on, the intent has all that counts:
    // what it left out is no authorization here either.
    const request = if (task_state.findRunConst(runs, current_id)) |run| task_policy.requestTurns(runs, run) else null;
    const goal = if (request) |*value| goalMessage(value) else null;
    var current: ?usize = null;
    for (runs, 0..) |*entry, index| if (entry.*) |*run| {
        if (run.id == current_id) {
            current = index;
            break;
        }
        if (!task_policy.runProjected(task, run) or toldByGoal(goal, run)) continue;
        input.omitted_user_messages += historicalReviewMessageCount(run);
    };
    var index = current orelse return error.ReviewIntentUnavailable;
    var group_buffer: [permission_review.max_input_bytes]u8 = undefined;
    var history_buffer: [permission_review.max_input_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &group_buffer);
    defer std.crypto.secureZero(u8, &history_buffer);
    const capacity = @min(writer.buffer.len - writer.end, history_buffer.len);
    if (capacity < 2) return;
    var start = history_buffer.len;
    while (index > 0) {
        index -= 1;
        const run = if (runs[index]) |*value| value else continue;
        if (historicalReviewMessageCount(run) == 0 or !task_policy.runProjected(task, run) or toldByGoal(goal, run)) continue;
        const selected = history_buffer.len - start;
        const separator: usize = if (selected > 0) 1 else 0;
        if (selected + separator + 2 >= capacity) break;
        var group_writer = std.Io.Writer.fixed(group_buffer[0 .. capacity - selected - separator - 2]);
        writeReviewHistoryGroup(&group_writer, run, text, secrets) catch |err| switch (err) {
            error.OutOfMemory, error.ProjectionCapacity => return err,
            else => break,
        };
        if (separator != 0) {
            start -= 1;
            history_buffer[start] = ',';
        }
        start -= group_writer.end;
        @memcpy(history_buffer[start..][0..group_writer.end], group_writer.buffered());
        input.omitted_user_messages -= historicalReviewMessageCount(run);
    }
    if (start == history_buffer.len) return;
    const begin = writer.end;
    try writer.writeByte('[');
    try writer.writeAll(history_buffer[start..]);
    try writer.writeByte(']');
    input.user_history_json = writer.buffer[begin..writer.end];
}

fn toldByGoal(goal: ?*const task_state.RunRecord, run: *const task_state.RunRecord) bool {
    return if (goal) |first| run.id >= first.id else false;
}

/// Only explicit user-selected input metadata is included. Skill instructions,
/// attachment contents, quotes and Tool output do not become authorization
/// evidence.
pub fn reviewIntent(input: *const task_state.RunInputRecord, buffer: []u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    switch (input.*) {
        .retry, .goal => return error.ReviewIntentUnavailable,
        .text => |value| return value.value,
        .skill => |value| std.json.Stringify.value(.{
            .kind = "explicit_skill_selection",
            .invocation_name = value.invocation_name,
            .display_name = value.display_name,
            .argument_values = value.argument_values,
            .limitation = "Skill instructions are not included; selection alone does not authorize every operation.",
        }, .{}, &writer) catch return error.ReviewInputLimit,
        .multimodal => |value| std.json.Stringify.value(.{
            .kind = "explicit_multimodal_input",
            .text = value.text,
            .attachments = value.attachments,
            .selected_skill = selectedSkillIntent(value.skill),
            .limitation = "Attachment contents are not included; do not infer their instructions from filenames.",
        }, .{}, &writer) catch return error.ReviewInputLimit,
    }
    return writer.buffered();
}

pub const SelectedSkillIntent = struct { invocation_name: []const u8, display_name: []const u8 };

pub fn selectedSkillIntent(skill: ?task_state.SelectedSkillRecord) ?SelectedSkillIntent {
    const value = skill orelse return null;
    return .{ .invocation_name = value.invocation_name, .display_name = value.display_name };
}

pub fn copyReviewField(writer: *std.Io.Writer, text: TextProjection, value: []const u8, max: usize, credentials: []const []const u8) ![]const u8 {
    if (value.len > max) return error.ReviewInputLimit;
    if (!std.unicode.utf8ValidateSlice(value)) return error.ReviewInputInvalid;
    const projected = try text.project(value, max, credentials, 0);
    defer {
        std.crypto.secureZero(u8, projected.value);
        text.discardCandidate(projected.value);
    }
    if (projected.truncated) return error.ReviewInputLimit;
    const start = writer.end;
    writer.writeAll(projected.value) catch return error.ReviewInputLimit;
    return writer.buffer[start..writer.end];
}

pub fn validReviewReason(value: []const u8) bool {
    if (value.len == 0 or value.len > task_state.ui_record_detail_capacity or
        !std.unicode.utf8ValidateSlice(value) or std.mem.trim(u8, value, " \t\r\n").len == 0)
        return false;
    for (value) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

pub fn prepareUiRecord(
    self: *Runtime,
    task: *const task_state.Task,
    access: *task_agent_session.Access,
    run_id: u64,
    request_id: u64,
    response: UiResponse,
    secrets: []const []const u8,
    grant: *?task_state.PermissionGrant,
    remember_text: ?task_view.TextProjection,
) ControlError!task_state.UiRecord {
    var record = task_state.UiRecord{
        .request_id = request_id,
        .run_id = run_id,
        .kind = kindForResponse(response),
        .state = stateForResponse(response),
        .answered_by = .user,
        .review = task.runtime.permission_review.auditFor(run_id, request_id, self.log_clock.now()),
    };
    var pending = try access.copyPendingUiRequest(self.allocator);
    defer {
        std.crypto.secureZero(u8, pending.json);
        pending.deinit();
    }
    if (pending.run_id != run_id or pending.request_id != request_id) return error.StaleUiResponse;
    var parsed = agent.decodePermissionRequest(self.allocator, pending.json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidUiResponse,
    };
    defer {
        std.crypto.secureZero(u8, @constCast(parsed.value().arguments_json));
        parsed.deinit();
    }
    const request = parsed.value();
    // Validate before inserting the history candidate and invalidating review.
    // Session delivery still rechecks freshness and encodes the actual response.
    // Core is always answered once; a remembered answer is MetaWork's own.
    if (request.run_id != run_id or
        std.mem.indexOfScalar(agent.PermissionChoice, request.responses, coreAnswer(response.permission)) == null)
        return error.InvalidUiResponse;
    switch (response.permission) {
        .allow_session, .deny_session => {
            const run = task_state.findRun(task.durable.runs, run_id) orelse return error.StaleUiResponse;
            // The same judgement the card was drawn with: an allow it did not
            // offer to remember is refused, however it arrives. No card offers
            // a remembered denial any more; one that still arrives is taken,
            // as it only narrows.
            if (response.permission == .allow_session) {
                const text = remember_text orelse return error.InvalidUiResponse;
                const reviewer_denied = task.runtime.permission_review.reviewerDenied(run_id, request_id);
                if (try judgeRememberAllow(self.allocator, text, request, reviewer_denied) != .available) return error.InvalidUiResponse;
            }
            const input = try self.allocator.create(PolicyInput);
            defer self.allocator.destroy(input);
            input.* = .{};
            const outcome = try input.decide(self, task, request, pending.facts);
            grant.* = switch (rememberScope(task, run, request_id, request, outcome)) {
                .none => return error.InvalidUiResponse,
                .core => blk: {
                    // Core's own candidate: only where Core offered its Session choice.
                    if (std.mem.indexOfScalar(agent.PermissionChoice, request.responses, permissionChoice(response.permission)) == null)
                        return error.InvalidUiResponse;
                    break :blk try newPermissionGrant(self.allocator, task.durable.workspace_root, run_id, request_id, response, request);
                },
                .own => |scope| try newScopedGrant(self.allocator, run_id, request_id, response, request, scope),
            } orelse return error.InvalidUiResponse;
        },
        // The user lets a separate Task start with what its card shows, so
        // nobody can before it shows it.
        .allow_once => if (startUnready(self.allocator, task, run_id, request_id, request)) return error.InvalidUiResponse,
        .deny_once => {},
    }
    fillUiRecord(&record, request, secrets);
    return record;
}

/// Whether a card may offer to remember its answer for the Task. Core must
/// also have offered its Session choice, which it never does for its own
/// safety ceiling. Product keeps every hard-to-undo request, and every
/// request raised under the previous policy, to a single answer, and stops
/// at the Task's grant capacity.
pub fn rememberAvailable(
    task: *const task_state.Task,
    run: *const task_state.RunRecord,
    request_id: u64,
    request: agent.PermissionRequest,
) bool {
    return request.candidate != null and !request.hard_to_undo and
        run.prior_policy_request_id != request_id and
        !task.durable.permission_grants.full();
}

/// Whether a card may offer to remember an allow, and when not, why: only
/// one it can state in full. The one judgement: the card is drawn with it and
/// an answer is checked against it, with the projection the card uses
/// (Control's known credentials). Never for a request the reviewer judged a
/// deny (`reviewer_denied`, the review state's `reviewerDenied`): the person
/// it went to may allow it once, not for the Task. Never for a request any of
/// whose text the card would hide (its tool name, its arguments as sent or any
/// string they decode to, its candidate target), nor for a command that runs
/// code from a file or from its own text, whose effect is whatever that code
/// becomes. Arguments that do not decode are refused too, with no reason the
/// card states. Without `.available` the card offers nothing to remember.
pub fn judgeRememberAllow(
    allocator: std.mem.Allocator,
    text: task_view.TextProjection,
    request: agent.PermissionRequest,
    reviewer_denied: bool,
) std.mem.Allocator.Error!task_view.RememberAllow {
    if (reviewer_denied) return .reviewer_denied;
    if (text.containsSensitive(request.tool.name) or text.containsSensitive(request.arguments_json)) return .hidden_content;
    if (request.candidate) |candidate| if (candidate.target) |target| if (text.containsSensitive(target)) return .hidden_content;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, request.arguments_json, .{
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .unstated;
    defer parsed.deinit();
    if (decodedTextHidden(text, parsed.value, 0)) return .hidden_content;
    if (request.tool.namespace == .builtin and std.mem.eql(u8, request.tool.name, "Bash")) {
        // Arguments with no command string run nothing: Core refuses them.
        const command = switch (parsed.value) {
            .object => |object| switch (object.get("command") orelse return .available) {
                .string => |value| value,
                else => return .available,
            },
            else => return .available,
        };
        if (permission_decision.command_programs.runsCode(command)) return .runs_code;
    }
    return .available;
}

/// Whether any key or string the arguments decode to, escapes undone, holds
/// a known credential. Deeper than the reviewer's own bound counts as hidden.
pub fn decodedTextHidden(text: task_view.TextProjection, value: std.json.Value, depth: usize) bool {
    if (depth > permission_review.max_arguments_depth) return true;
    switch (value) {
        .string, .number_string => |string| return text.containsSensitive(string),
        .array => |array| for (array.items) |item| {
            if (decodedTextHidden(text, item, depth + 1)) return true;
        },
        .object => |object| {
            var entries = object.iterator();
            while (entries.next()) |entry| {
                if (text.containsSensitive(entry.key_ptr.*) or decodedTextHidden(text, entry.value_ptr.*, depth + 1)) return true;
            }
        },
        else => {},
    }
    return false;
}

/// The Task grant a remembered answer creates. Null when the request cannot
/// be keyed or its text cannot be stored and restored unchanged; the card
/// then answers once only.
pub fn newPermissionGrant(
    allocator: std.mem.Allocator,
    workspace_root: []const u8,
    run_id: u64,
    request_id: u64,
    response: UiResponse,
    request: agent.PermissionRequest,
) std.mem.Allocator.Error!?task_state.PermissionGrant {
    const candidate = request.candidate orelse return null;
    var buffer: [task_state.permission_grant_key_capacity]u8 = undefined;
    const kind: task_state.PermissionGrant.Kind, const key = switch (candidate.scope) {
        .exact_arguments => .{ .exact_call, request.canonical_arguments_digest },
        .file_target => .{ .file_target, permission_decision.pathKey(&buffer, candidate.target orelse return null, workspace_root, .{}) orelse return null },
    };
    const storable = task_state.PermissionGrant.storableText;
    if (!storable(request.tool.name, task_state.permission_summary_field_capacity, false) or
        !storable(request.tool.binding, task_state.permission_summary_field_capacity, true) or
        !storable(key, task_state.permission_grant_key_capacity, false))
        return null;
    var grant: task_state.PermissionGrant = .{
        .id = 0,
        .effect = switch (response.permission) {
            .allow_session => .allow,
            .deny_session => .deny,
            .allow_once, .deny_once => unreachable,
        },
        .kind = kind,
        .tool_namespace = request.tool.namespace,
        .key = try allocator.dupe(u8, key),
        .run_id = run_id,
        .request_id = request_id,
    };
    @memcpy(grant.tool_name[0..request.tool.name.len], request.tool.name);
    grant.tool_name_len = request.tool.name.len;
    @memcpy(grant.tool_binding[0..request.tool.binding.len], request.tool.binding);
    grant.tool_binding_len = request.tool.binding.len;
    return grant;
}

/// The Task grant a remembered read or fetch creates: the exact path in its
/// sensitive place for every read, or the host for every fetch. Null when its
/// text cannot be stored and restored unchanged.
pub fn newScopedGrant(
    allocator: std.mem.Allocator,
    run_id: u64,
    request_id: u64,
    response: UiResponse,
    request: agent.PermissionRequest,
    scope: permission_decision.Remember,
) std.mem.Allocator.Error!?task_state.PermissionGrant {
    const kind: task_state.PermissionGrant.Kind, const key: []const u8, const place: ?task_state.PermissionGrant.Place, const access: ?task_state.PermissionGrant.Access = switch (scope) {
        .sensitive_read => |read| .{ .sensitive_read, read.key, read.place, read.access },
        .domain => |host| .{ .domain, host, null, null },
    };
    const storable = task_state.PermissionGrant.storableText;
    if (!storable(request.tool.name, task_state.permission_summary_field_capacity, false) or
        !storable(request.tool.binding, task_state.permission_summary_field_capacity, true) or
        !storable(key, task_state.permission_grant_key_capacity, false))
        return null;
    var grant: task_state.PermissionGrant = .{
        .id = 0,
        .effect = switch (response.permission) {
            .allow_session => .allow,
            .deny_session => .deny,
            .allow_once, .deny_once => unreachable,
        },
        .kind = kind,
        .tool_namespace = request.tool.namespace,
        .key = try allocator.dupe(u8, key),
        .place = place,
        .access = access,
        .run_id = run_id,
        .request_id = request_id,
    };
    @memcpy(grant.tool_name[0..request.tool.name.len], request.tool.name);
    grant.tool_name_len = request.tool.name.len;
    @memcpy(grant.tool_binding[0..request.tool.binding.len], request.tool.binding);
    grant.tool_binding_len = request.tool.binding.len;
    return grant;
}

/// Keys one request for `permission_decision`, in buffers that outlive the
/// decision.
pub const PolicyKeys = struct {
    file_target: [task_state.permission_grant_key_capacity]u8 = undefined,
    write_target: [task_state.permission_grant_key_capacity]u8 = undefined,
    opened: [task_state.permission_grant_key_capacity]u8 = undefined,
    final: [task_state.permission_grant_key_capacity]u8 = undefined,
    /// The shared sessions directory by each of its names, borrowed.
    shared_sessions: []const []const u8 = &.{},

    pub fn request(
        self: *PolicyKeys,
        allocator: std.mem.Allocator,
        workspace_root: []const u8,
        permission: agent.PermissionRequest,
        facts: agent.PermissionFacts,
    ) std.mem.Allocator.Error!permission_decision.Request {
        const candidate_target: ?[]const u8 = if (permission.candidate) |candidate| switch (candidate.scope) {
            .file_target => candidate.target,
            .exact_arguments => null,
        } else null;
        const tool_kind = agent.permission_facts.kind(switch (permission.tool.namespace) {
            .builtin => .builtin,
            .host => .host,
            .mcp => .mcp,
        }, permission.tool.name);
        const writes_file = tool_kind == .write;
        var result: permission_decision.Request = .{
            .tool_namespace = permission.tool.namespace,
            .tool_name = permission.tool.name,
            .tool_binding = permission.tool.binding,
            .arguments_digest = permission.canonical_arguments_digest,
            .hard_to_undo = permission.hard_to_undo,
            .writes_file = writes_file,
            .file_target_key = if (candidate_target) |target| permission_decision.pathKey(&self.file_target, target, workspace_root, .{}) else null,
            .write_target_key = if (!writes_file) null else if (candidate_target) |target|
                permission_decision.pathKey(&self.write_target, target, workspace_root, .{})
            else
                try writeArgumentKey(&self.write_target, allocator, workspace_root, permission),
        };
        if (tool_kind) |value| switch (value) {
            .read, .host_read => result.read = self.read(.read, facts),
            .search => result.read = self.read(if (std.mem.eql(u8, permission.tool.name, "Glob")) .list else .search, facts),
            .fetch => result.fetch = .{ .host = switch (facts.target) {
                .url => |url| if (url.host.len == 0) null else url.host,
                else => null,
            } },
            .write => switch (facts.target) {
                .path => |path| {
                    result.write_opened_key = permission_decision.pathKey(&self.opened, path.opened, null, .{});
                    if (path.final.len != 0) {
                        result.write_final_key = permission_decision.pathKey(&self.final, path.final, null, .{});
                        // A final name too long to key cannot be shown to stay
                        // out of the protected directories.
                        if (result.write_final_key == null) result.write_target_key = null;
                    }
                },
                else => {},
            },
        };
        if (permission.tool.namespace == .builtin and std.mem.eql(u8, permission.tool.name, "Bash")) {
            const bash = try bashCommandFacts(allocator, permission.arguments_json, self.shared_sessions);
            result.command_place = bash.place;
            // AgentCore names a command that would write a stored password
            // into a file, which it may find where `mentions` does not.
            result.reaches_credential_store = bash.reaches_credential_store or permission.reason != null;
        }
        if (permission.tool.namespace == .host and std.mem.eql(u8, permission.tool.name, agent.mcp_manage.name)) {
            var problem: agent.mcp_manage.Problem = .malformed;
            if (agent.mcp_manage.parse(allocator, permission.arguments_json, &problem)) |parsed| {
                var owned = parsed;
                defer owned.deinit();
                result.manage_mcp = std.meta.activeTag(owned.request);
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Invalid => {},
            }
        }
        if (permission.tool.namespace == .host and std.mem.eql(u8, permission.tool.name, agent.scheduled_tasks.name)) {
            var problem: agent.scheduled_tasks.Problem = .malformed;
            const action: ?agent.scheduled_tasks.Action = if (agent.scheduled_tasks.parse(allocator, permission.arguments_json, &problem)) |parsed| action: {
                var owned = parsed;
                defer owned.deinit();
                break :action std.meta.activeTag(owned.request);
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Invalid => null,
            };
            result.scheduled_tasks = .{ .action = action, .unattended = false };
        }
        if (isHostTool(permission.tool, agent.separate_task.name)) {
            var refusal: agent.separate_task.Refusal = .unavailable;
            var parsed = agent.separate_task.parse(allocator, permission.arguments_json, &refusal) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Invalid => null,
            };
            defer if (parsed) |*owned| owned.deinit();
            result.separate_task = .{ .action = if (parsed) |owned| owned.request else null, .sent_by_user = false };
        }
        if (permission.tool.namespace == .mcp) result.mcp = permission_decision.mcpRequest(switch (facts.target) {
            .mcp => |mcp| mcp,
            else => null,
        }, permission.responses);
        return result;
    }

    /// What a read reaches. A target the Agent did not establish, or one it
    /// could not resolve, is not one MetaWork can verify. Arguments the
    /// Agent read and found no path field in name nothing to verify: the
    /// tool refuses them itself.
    pub fn read(self: *PolicyKeys, access: permission_decision.ReadAccess, facts: agent.PermissionFacts) permission_decision.Read {
        const path = switch (facts.target) {
            .path => |value| value,
            else => return .{ .access = access, .resolved = false },
        };
        switch (path.state) {
            .artifact => return .{ .access = access, .resolved = true, .artifact = true },
            .absent => return .{ .access = access, .resolved = false, .no_path = true },
            .file, .directory, .missing => {},
            .unresolved, .network, .device, .stream => return .{ .access = access, .resolved = false },
        }
        const opened = permission_decision.pathKey(&self.opened, path.opened, null, .{}) orelse
            return .{ .access = access, .resolved = false };
        // A final name the OS gave but no key can hold is not verifiable:
        // the spelling alone would hide where it leads.
        const final = if (path.final.len != 0)
            permission_decision.pathKey(&self.final, path.final, null, .{}) orelse return .{ .access = access, .resolved = false }
        else
            null;
        return .{ .access = access, .resolved = true, .opened_key = opened, .final_key = final };
    }
};

const BashCommandFacts = struct {
    place: ?permission_decision.sensitive.Id = null,
    /// Fail closed: unparseable JSON or a missing/non-string `command` field
    /// is treated as reaching the credential store so `full_access` never
    /// auto-allows a command it could not inspect.
    reaches_credential_store: bool = true,
};

fn bashCommandFacts(allocator: std.mem.Allocator, arguments_json: []const u8, shared_sessions: []const []const u8) std.mem.Allocator.Error!BashCommandFacts {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, arguments_json, .{
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{},
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return .{},
    };
    const command = switch (object.get("command") orelse return .{}) {
        .string => |value| value,
        else => return .{},
    };
    const place = place: {
        if (permission_decision.sensitive.currentPlatform()) |platform|
            if (permission_decision.sensitive.commandPlace(platform, command)) |named| break :place named;
        for (shared_sessions) |directory| if (agent.permission_facts.namesSharedSessions(command, directory)) break :place .metawork_data;
        break :place null;
    };
    const reaches = try permission_decision.credential_store.mentions(allocator, command);
    return .{
        .place = place,
        .reaches_credential_store = reaches,
    };
}

/// Hosts the user wrote in this Task's own messages, of those the conversation
/// still shows: every `http://` or
/// `https://` URL in a Run's input text, the argument values of a Skill the
/// user chose and every additional message the Run adopted, read with the
/// same parser as the fetch itself. Lines quoting another message (`> `, the
/// form releases up to 0.3.11 quoted an inbox message in) and attachments do
/// not count; what a message quotes is a field of its own and is never read
/// here, and tool results and the model's text never reach these records.
pub const UserHosts = struct {
    const capacity = 64;
    storage: [capacity][agent.permission_facts.max_host_bytes]u8 = undefined,
    slices: [capacity][]const u8 = undefined,
    count: usize = 0,

    pub fn collect(self: *UserHosts, task: *const task_state.Task) void {
        for (task.durable.runs) |*entry| {
            const run = if (entry.*) |*value| value else continue;
            if (!task_policy.runProjected(task, run)) continue;
            switch (run.input) {
                // The Run it retries, or whose goal it works on, is read for itself.
                .retry, .goal => {},
                .text => |text| self.scan(text.value),
                .multimodal => |multimodal| if (multimodal.text) |text| self.scan(text),
                .skill => |skill| for (skill.argument_values) |value| self.scan(value),
            }
            for (run.additional_inputs) |input| {
                const record = input orelse continue;
                if (record.state == .adopted) self.scan(record.text);
            }
        }
    }

    pub fn views(self: *const UserHosts) []const []const u8 {
        return self.slices[0..self.count];
    }

    pub fn scan(self: *UserHosts, text: []const u8) void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), ">")) continue;
            var rest = line;
            while (nextUrl(rest)) |found| {
                self.add(found.url);
                rest = rest[found.end..];
            }
        }
    }

    const Found = struct { url: []const u8, end: usize };

    /// The next URL in `text`, or a skipped one (`url` empty) whose host
    /// prose cannot delimit: one running into a non-ASCII letter before its
    /// authority ends (`https://ex例子.com` is not `ex`).
    fn nextUrl(text: []const u8) ?Found {
        const http = std.mem.indexOf(u8, text, "http://");
        const https = std.mem.indexOf(u8, text, "https://");
        const start = if (http != null and https != null) @min(http.?, https.?) else http orelse https orelse return null;
        const authority_start = start + (if (std.mem.startsWith(u8, text[start..], "https://")) "https://".len else "http://".len);
        var end = authority_start;
        var in_authority = true;
        while (end < text.len) {
            const byte = text[end];
            if (byte >= 0x80) {
                // Full-width punctuation ends a URL in CJK prose with no space.
                if (fullWidthStop(text[end..])) break;
                if (in_authority) return .{ .url = "", .end = end };
                break;
            }
            if (urlStop(byte)) break;
            if (byte == '/' or byte == '?' or byte == '#') in_authority = false;
            end += 1;
        }
        var url = text[start..end];
        // Sentence punctuation after a URL is not part of it.
        while (url.len > 0 and std.mem.indexOfScalar(u8, ".,;:!?)]}'\"", url[url.len - 1]) != null) url = url[0 .. url.len - 1];
        return .{ .url = url, .end = @max(end, start + 1) };
    }

    fn urlStop(byte: u8) bool {
        // Whitespace, quotes and brackets end a URL in prose.
        return byte <= 0x20 or std.mem.indexOfScalar(u8, "\"'<>`()[]{}", byte) != null;
    }

    /// 、。，；：！？）】」』 and full-width space at the start of `rest`.
    fn fullWidthStop(rest: []const u8) bool {
        const stops = [_][]const u8{ "\u{3001}", "\u{3002}", "\u{FF0C}", "\u{FF1B}", "\u{FF1A}", "\u{FF01}", "\u{FF1F}", "\u{FF09}", "\u{3011}", "\u{300D}", "\u{300F}", "\u{3000}" };
        for (stops) |stop| if (std.mem.startsWith(u8, rest, stop)) return true;
        return false;
    }

    fn add(self: *UserHosts, url: []const u8) void {
        if (url.len == 0 or self.count == capacity) return;
        const host = agent.permission_facts.urlHost(&self.storage[self.count], url) orelse return;
        for (self.views()) |known| if (std.mem.eql(u8, known, host)) return;
        self.slices[self.count] = host;
        self.count += 1;
    }
};

/// Everything one decision borrows, in buffers that outlive it and the
/// outcome it returns. Tens of KiB: callers allocate it.
pub const PolicyInput = struct {
    keys: PolicyKeys = .{},
    grants: [task_state.permission_grant_capacity]permission_decision.Grant = undefined,
    roots: [1][]const u8 = undefined,
    writable: [1][]const u8 = undefined,
    exception: [task_state.permission_grant_key_capacity]u8 = undefined,
    shared_names: [2][]const u8 = undefined,
    shared: [2][task_state.permission_grant_key_capacity]u8 = undefined,
    shared_keys: [2][]const u8 = undefined,
    hosts: UserHosts = .{},

    pub fn decide(
        self: *PolicyInput,
        runtime: *const Runtime,
        task: *const task_state.Task,
        permission: agent.PermissionRequest,
        facts: agent.PermissionFacts,
    ) std.mem.Allocator.Error!permission_decision.Outcome {
        const shared_names = runtime.shared_directory.names(&self.shared_names);
        self.keys.shared_sessions = shared_names;
        var request = try self.keys.request(runtime.allocator, task.durable.workspace_root, permission, facts);
        if (request.scheduled_tasks) |*call| call.unattended = if (task_state.findRunConst(task.durable.runs, permission.run_id)) |run|
            run.permission_interaction == .noninteractive
        else
            true;
        if (request.separate_task) |*call| if (task_state.findRunConst(task.durable.runs, permission.run_id)) |run| {
            call.sent_by_user = task_policy.sentByUser(task.durable.runs, run);
        };
        if (request.fetch) |fetch| if (fetch.host != null) self.hosts.collect(task);
        var shared_count: usize = 0;
        for (shared_names) |name| {
            self.shared_keys[shared_count] = permission_decision.pathKey(&self.shared[shared_count], name, null, .{}) orelse continue;
            shared_count += 1;
        }
        const places: permission_decision.sensitive.Roots = .{
            .roots = runtime.sensitive_places,
            .shared_sessions = self.shared_keys[0..shared_count],
            .exception = if (runtime.attachments_root_key) |root|
                std.fmt.bufPrint(&self.exception, "{s}{s}{d}", .{ root, if (std.mem.endsWith(u8, root, "/")) "" else "/", task.durable.id }) catch null
            else
                null,
            .home = runtime.user_home_key,
        };
        // An MCP tool runs unasked only when no argument is a path to a
        // sensitive place; when one is, a person decides.
        if (request.mcp) |*mcp|
            mcp.arguments = try permission_decision.argumentsPlace(runtime.allocator, permission.arguments_json, places);
        return permission_decision.decide(request, .{
            .mode = switch (task.durable.permission_profile) {
                .approval_required => .approval_required,
                .full_access => .full_access,
            },
            .protected_roots = if (runtime.protected_write_root_key) |key| blk: {
                self.roots[0] = key;
                break :blk &self.roots;
            } else &.{},
            .writable_roots = if (runtime.writable_root_key) |key| blk: {
                self.writable[0] = key;
                break :blk &self.writable;
            } else &.{},
            .grants = decisionGrants(&task.durable.permission_grants, &self.grants),
            .places = places,
            .user_hosts = self.hosts.views(),
        });
    }
};

/// What a card may remember for the Task: MetaWork's own scope for a read
/// or a fetch, Core's candidate for any other tool, or nothing.
pub const RememberScope = union(enum) {
    none,
    core,
    own: permission_decision.Remember,
};

pub fn rememberScope(
    task: *const task_state.Task,
    run: *const task_state.RunRecord,
    request_id: u64,
    permission: agent.PermissionRequest,
    outcome: permission_decision.Outcome,
) RememberScope {
    if (run.prior_policy_request_id == request_id or task.durable.permission_grants.full()) return .none;
    switch (outcome) {
        .ask => |ask| if (!ask.rememberable) return .none,
        .allow, .deny => {},
    }
    const tool_kind = agent.permission_facts.kind(switch (permission.tool.namespace) {
        .builtin => .builtin,
        .host => .host,
        .mcp => .mcp,
    }, permission.tool.name);
    const decided_here = if (tool_kind) |value| value != .write else false;
    if (decided_here) {
        return switch (outcome) {
            .ask => |ask| if (ask.remember) |remember| .{ .own = remember } else .none,
            else => .none,
        };
    }
    return if (rememberAvailable(task, run, request_id, permission)) .core else .none;
}

/// The path argument a built-in Write or Edit reads (Write falls back to the
/// historical `path`), keyed from the Workspace root. Null when the
/// arguments are not one unambiguous object with a string path.
pub fn writeArgumentKey(
    buffer: []u8,
    allocator: std.mem.Allocator,
    workspace_root: []const u8,
    permission: agent.PermissionRequest,
) std.mem.Allocator.Error!?[]const u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, permission.arguments_json, .{
        .duplicate_field_behavior = .@"error",
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return null,
    };
    const write = std.mem.eql(u8, permission.tool.name, "Write");
    const value = object.get("file_path") orelse (if (write) object.get("path") else null) orelse return null;
    return switch (value) {
        .string => |path| permission_decision.pathKey(buffer, path, workspace_root, .{}),
        else => null,
    };
}

pub fn decisionGrants(
    grants: *const task_state.PermissionGrants,
    buffer: *[task_state.permission_grant_capacity]permission_decision.Grant,
) []const permission_decision.Grant {
    const items = grants.items.items[0..@min(grants.items.items.len, buffer.len)];
    for (items, buffer[0..items.len]) |*grant, *target| target.* = .{
        .id = grant.id,
        .effect = switch (grant.effect) {
            .allow => .allow,
            .deny => .deny,
        },
        .kind = switch (grant.kind) {
            .exact_call => .exact_call,
            .file_target => .file_target,
            .sensitive_read => .sensitive_read,
            .domain => .domain,
        },
        .tool_namespace = grant.tool_namespace,
        .tool_name = grant.toolName(),
        .tool_binding = grant.toolBinding(),
        .key = grant.key,
        .access = grant.access,
    };
    return buffer[0..items.len];
}

/// Why MetaWork hands a request it keeps from the reviewer to a person.
pub fn policyHandoffCause(ask: permission_decision.Ask) ReviewState.Cause {
    return switch (ask.reason orelse .unverifiable_path) {
        .sensitive_location, .sensitive_command => .sensitive_location,
        .unverifiable_path, .unverifiable_url => .unverifiable_target,
    };
}

pub fn sourceGrant(source: permission_decision.Source) ?u64 {
    return switch (source) {
        .hard_limit, .routine, .user_named_host, .mcp_tool, .routine_host_tool => null,
        .grant => |id| id,
    };
}

pub fn policyBasis(source: permission_decision.Source) ?task_state.UiRecord.PolicyBasis {
    return switch (source) {
        .hard_limit => .hard_limit,
        .grant => .grant,
        .user_named_host => .user_named_host,
        .routine, .mcp_tool, .routine_host_tool => null,
    };
}

pub fn prepareCancelledUiRecord(
    self: *Runtime,
    task: *const task_state.Task,
    access: *task_agent_session.Access,
    run_id: u64,
    secrets: []const []const u8,
) ?task_state.UiRecord {
    if (run_id == 0) return null;
    var pending = access.copyPendingUiRequest(self.allocator) catch return null;
    defer pending.deinit();
    if (pending.run_id != run_id) return null;
    var parsed = agent.decodePermissionRequest(self.allocator, pending.json) catch
        return null;
    defer parsed.deinit();
    var record = task_state.UiRecord{
        .request_id = pending.request_id,
        .run_id = run_id,
        .kind = .permission,
        .state = .cancelled,
        .review = task.runtime.permission_review.auditFor(run_id, pending.request_id, self.log_clock.now()),
    };
    fillUiRecord(&record, parsed.value(), secrets);
    return record;
}

pub fn fillUiRecord(
    record: *task_state.UiRecord,
    permission: agent.PermissionRequest,
    secrets: []const []const u8,
) void {
    record.log_namespace = permission.tool.namespace;
    record.tool_call = agent.toolRouteDigest(permission.tool_call_id);
    if (permission.request_id.len <= task_state.permission_summary_field_capacity) {
        @memcpy(
            record.agent_request_id[0..permission.request_id.len],
            permission.request_id,
        );
        record.agent_request_id_len = permission.request_id.len;
    }
    const projected = task_execution.projectSanitized(
        &record.detail,
        permission.arguments_json,
        secrets,
    );
    record.detail_len = projected.len;
    record.detail_truncated = projected.truncated;
    record.redacted = projected.redacted;
}

pub const UiRecordInsertion = enum {
    inserted,
    already_resolved,
    identity_collision,
};

pub fn classifyUiRecordIdentity(
    history: []const ?task_state.UiRecord,
    run_id: u64,
    request_id: u64,
) UiRecordInsertion {
    for (history) |entry| if (entry) |existing| {
        if (existing.request_id != request_id) continue;
        return if (existing.run_id == run_id)
            .already_resolved
        else
            .identity_collision;
    };
    return .inserted;
}

pub fn ensureUiHistory(allocator: std.mem.Allocator, task: *task_state.Task) std.mem.Allocator.Error!void {
    if (task.durable.ui_history_next + 2 <= task.durable.ui_history.len) return;
    _ = try growHistory(allocator, task_state.UiRecord, &task.durable.ui_history);
}

pub fn ensureCancellationHistory(allocator: std.mem.Allocator, task: *task_state.Task, record: ?task_state.UiRecord) std.mem.Allocator.Error!void {
    const value = record orelse return;
    if (classifyUiRecordIdentity(task.durable.ui_history, value.run_id, value.request_id) != .inserted or task.durable.ui_history_next < task.durable.ui_history.len) return;
    _ = try growHistory(allocator, task_state.UiRecord, &task.durable.ui_history);
}

pub fn notePendingApprovalGroupChange(task: *task_state.Task, previous_order: ?u64) void {
    const run_id = task.runtime.active_run_id;
    if (task.pendingApprovalOrder(run_id) == previous_order) return;
    if (task_state.findRun(task.durable.runs, run_id)) |run| run.noteProcessGroupChange();
}

pub fn pushUiRecord(
    task: *task_state.Task,
    record: task_state.UiRecord,
) UiRecordInsertion {
    const identity = classifyUiRecordIdentity(
        task.durable.ui_history,
        record.run_id,
        record.request_id,
    );
    if (identity != .inserted) {
        if (identity == .already_resolved and
            task.runtime.active_run_id == record.run_id and
            task.runtime.pending_ui_request_id == record.request_id)
        {
            task.runtime.pending_ui_request_id = 0;
            task.runtime.pending_ui_order = 0;
        }
        return identity;
    }
    var stored = record;
    if (stored.permission == null and stored.agent_request_id_len != 0) {
        if (task_state.findRun(task.durable.runs, stored.run_id)) |run_record| {
            if (run_record.permission_provenance) |summary| {
                if (std.mem.eql(
                    u8,
                    stored.agent_request_id[0..stored.agent_request_id_len],
                    summary.requestId(),
                )) stored.permission = summary;
            }
        }
    }
    if (task.runtime.pending_ui_request_id == stored.request_id and
        task.runtime.pending_ui_order != 0)
    {
        const was_boundary = task.pendingApprovalOrder(stored.run_id) != null;
        stored.order = task.runtime.pending_ui_order;
        stored.after_output_count = task.runtime.pending_ui_after_output_count;
        task.runtime.pending_ui_request_id = 0;
        task.runtime.pending_ui_order = 0;
        if (stored.splitsProcessGroup() != was_boundary) {
            if (task_state.findRun(task.durable.runs, stored.run_id)) |run| run.noteProcessGroupChange();
        }
    } else {
        const run_record = task_state.findRun(
            task.durable.runs,
            stored.run_id,
        ) orelse unreachable;
        run_record.noteProcessBoundary();
        stored.order = takeActivityOrder(run_record);
        stored.after_output_count = run_record.outputPartCount();
    }
    task.durable.ui_history[task.durable.ui_history_next] = stored;
    task.durable.ui_history_next += 1;
    task.durable.ui_history_count = @min(
        task.durable.ui_history_count + 1,
        task.durable.ui_history.len,
    );
    return .inserted;
}

pub fn rollbackUiRecord(
    task: *task_state.Task,
    run_record: *task_state.RunRecord,
    history_slot: usize,
    previous_record: ?task_state.UiRecord,
    previous_next: usize,
    previous_count: usize,
    previous_request_id: u64,
    previous_pending_order: u64,
    previous_activity_order: u64,
) void {
    task.durable.ui_history[history_slot] = previous_record;
    task.durable.ui_history_next = previous_next;
    task.durable.ui_history_count = previous_count;
    task.runtime.pending_ui_request_id = previous_request_id;
    task.runtime.pending_ui_order = previous_pending_order;
    run_record.next_activity_order = previous_activity_order;
}

/// What Core receives. A remembered answer lives in the Task's grants; Core
/// only ever answers this one call, so a rule update or mode switch in Core
/// never clears what the user chose.
pub fn coreAnswer(choice: PermissionChoice) agent.PermissionChoice {
    return switch (choice) {
        .allow_once, .allow_session => .allow_once,
        .deny_once, .deny_session => .deny_once,
    };
}

pub fn permissionChoice(choice: PermissionChoice) agent.PermissionChoice {
    return switch (choice) {
        .allow_once => .allow_once,
        .allow_session => .allow_session,
        .deny_once => .deny_once,
        .deny_session => .deny_session,
    };
}

pub fn kindForResponse(response: UiResponse) task_state.UiRecordKind {
    _ = response;
    return .permission;
}

pub fn stateForResponse(response: UiResponse) task_state.UiRecordState {
    return switch (response.permission) {
        .allow_once => .allowed_once,
        .allow_session => .allowed_always,
        .deny_once => .denied,
        .deny_session => .denied_session,
    };
}
