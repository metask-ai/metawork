//! Effect-free Product Task lifecycle, terminal, interruption, and recovery policy.
//! This module owns no executor, Agent Runtime, persistence effect, revision,
//! projection buffer, or snapshot writer.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const task_state = @import("product_task_state");
const task_attachment = @import("product_task_attachment");
const task_recovery = @import("product_task_recovery");
const checkpoint_record = @import("product_task_checkpoint_record");

const automatic_title_max_codepoints: usize = 32;

pub fn automaticTitleCandidate(input: *const task_state.RunInputRecord) ?[]const u8 {
    return switch (input.*) {
        .text => |text| firstAutomaticTitleLine(text.value),
        .multimodal => |multimodal| if (multimodal.text) |text|
            firstAutomaticTitleLine(text)
        else if (multimodal.attachments.len != 0)
            firstAutomaticTitleLine(multimodal.attachments[0].display_name)
        else
            null,
        .skill => |skill| blk: {
            const display_name = std.mem.trim(u8, skill.display_name, " \t\r\n");
            if (display_name.len == 0 or !validAutomaticTitleText(display_name))
                break :blk null;
            break :blk display_name;
        },
    };
}

pub fn automaticTitleCompletionInput(input: *const task_state.RunInputRecord) ?[]const u8 {
    const value = switch (input.*) {
        .text => |text| text.value,
        .multimodal => |multimodal| multimodal.text orelse
            if (multimodal.attachments.len != 0)
                multimodal.attachments[0].display_name
            else
                "",
        .skill => |skill| skill.display_name,
    };
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0 or !std.unicode.utf8ValidateSlice(trimmed)) return null;
    return trimmed;
}

fn firstAutomaticTitleLine(value: []const u8) ?[]const u8 {
    if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) return null;
    var cursor: usize = 0;
    var in_fence = false;
    while (cursor < value.len) {
        const line_end = std.mem.indexOfScalarPos(u8, value, cursor, '\n') orelse value.len;
        var line = std.mem.trim(u8, value[cursor..line_end], " \t\r");
        const fence = std.mem.startsWith(u8, line, "```") or
            std.mem.startsWith(u8, line, "~~~");
        if (fence) {
            in_fence = !in_fence;
        } else if (!in_fence) {
            while (line.len != 0 and line[0] == '#')
                line = std.mem.trim(u8, line[1..], " \t");
            if (std.mem.startsWith(u8, line, "- ") or
                std.mem.startsWith(u8, line, "* ") or
                std.mem.startsWith(u8, line, "+ "))
                line = std.mem.trim(u8, line[2..], " \t");
            if (line.len != 0 and validAutomaticTitleText(line)) return line;
        }
        if (line_end == value.len) break;
        cursor = line_end + 1;
    }
    return null;
}

fn validAutomaticTitleText(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |byte| if (byte < 0x20) return false;
    return true;
}

pub fn generatedAutomaticTitleCandidate(value: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (!std.unicode.utf8ValidateSlice(trimmed) or
        !validAutomaticTitleText(trimmed) or
        std.mem.indexOfAny(u8, trimmed, "\r\n") != null)
        return null;
    const bounded = boundAutomaticTitle(trimmed);
    return if (bounded.len == 0) null else bounded;
}

pub fn boundAutomaticTitle(value: []const u8) []const u8 {
    var cursor: usize = 0;
    var codepoints: usize = 0;
    var preferred_boundary: usize = 0;
    while (cursor < value.len and codepoints < automatic_title_max_codepoints) {
        const start = cursor;
        cursor += std.unicode.utf8ByteSequenceLength(value[cursor]) catch unreachable;
        codepoints += 1;
        if (isAutomaticTitleBoundary(value[start..cursor]))
            preferred_boundary = start;
    }
    if (cursor == value.len) return value;
    const boundary = if (preferred_boundary > 0) preferred_boundary else cursor;
    var bounded = value[0..boundary];
    while (bounded.len != 0 and (bounded[bounded.len - 1] == ' ' or
        bounded[bounded.len - 1] == '\t'))
        bounded = bounded[0 .. bounded.len - 1];
    return bounded;
}

fn isAutomaticTitleBoundary(codepoint: []const u8) bool {
    if (codepoint.len == 1) return switch (codepoint[0]) {
        ' ', '\t', ',', '.', ';', ':', '!', '?' => true,
        else => false,
    };
    return std.mem.eql(u8, codepoint, "，") or
        std.mem.eql(u8, codepoint, "。") or
        std.mem.eql(u8, codepoint, "；") or
        std.mem.eql(u8, codepoint, "：") or
        std.mem.eql(u8, codepoint, "！") or
        std.mem.eql(u8, codepoint, "？") or
        std.mem.eql(u8, codepoint, "、");
}

/// Every operation that disturbs work in progress declares here, once, what it
/// actually affects. One executor acts on the declaration; call sites no longer
/// decide inline what they are allowed to interrupt.
pub const TaskMutation = union(enum) {
    /// An approval mode change. `profile_changes` is set when the target mode
    /// crosses the Core permission profile boundary.
    approval_mode: struct { profile_changes: bool },
    /// A manual compaction the user asked for.
    manual_compact,
    /// An edited earlier message: the Conversation rewinds to that message's
    /// position and the edited text reruns in its place.
    rewind,
};

pub const MutationImpact = struct {
    /// Execution configuration Core observes: permission mode, model, and
    /// Session identity.
    execution_config: enum { unchanged, changed },
    /// Whether Core must be quiescent before the mutation starts: no active
    /// operation, no live worker lease, no unfinalized terminal event.
    core_quiescence: enum { not_required, required },
    /// Input already admitted and waiting to drive the next execution.
    /// `held` keeps the batch intact; `resendable` retires it under the stated
    /// reason but hands the text to an explicit resend instead of destroying it.
    queued_input: union(enum) { unaffected, held, resendable: task_state.SendInputReason },
    /// Whether the mutation itself calls the model, and therefore requires the
    /// Task to hold the current login's credential.
    model_access: enum { none, required },
};

/// The declaration table. A mutation that does not declare its impact fails to
/// compile.
pub fn mutationImpact(mutation: TaskMutation) MutationImpact {
    return switch (mutation) {
        .approval_mode => |approval| MutationImpact{
            .execution_config = if (approval.profile_changes) .changed else .unchanged,
            .core_quiescence = .not_required,
            .queued_input = .unaffected,
            .model_access = .none,
        },
        .manual_compact => MutationImpact{
            .execution_config = .unchanged,
            .core_quiescence = .required,
            .queued_input = .held,
            .model_access = .required,
        },
        // Queued messages were written to follow a continuation this rewind
        // removes, and a rewind performed after them would drop their turns
        // too. Hand the text back for an explicit resend instead. The rewind
        // itself calls no model; the Run that follows it is admitted through
        // the ordinary input path, which requires the credential of its own.
        .rewind => MutationImpact{
            .execution_config = .unchanged,
            .core_quiescence = .required,
            .queued_input = .{ .resendable = .edit_and_rerun },
            .model_access = .none,
        },
    };
}

/// The declaration for the approval change a Task is currently running.
pub fn approvalMutation(task: *const task_state.Task) ?TaskMutation {
    const change = task.approval_change orelse return null;
    return .{ .approval_mode = .{
        .profile_changes = task.durable.permission_profile != change.target.profile(),
    } };
}

pub const TerminalDecision = struct {
    phase: task_state.RunPhase,
    outcome: task_state.RunOutcome,
    cause: ?task_state.RunCause,
};

pub const CompactTerminalDecision = struct {
    phase: task_state.CompactPhase,
    cause: ?task_state.CompactCause,
};

/// Whether a termination result says the RunControl was already stale the
/// moment it was published, which is the one thing either panic path treats as
/// a defect of ours.
///
/// Both panic sites compare rather than switch, because each sits in the
/// middle of a long function where an exhaustive switch would read badly. That
/// is why the question is asked here instead: a predicate that does one thing
/// can afford the switch, so a value added to the result is named by the
/// compiler once, in the one place that decides. An undelivered request
/// answers false -- the other half dying is not a stale control, and crashing
/// over it is the behaviour process isolation exists to remove.
pub fn publishedControlStale(result: agent.TerminationRequestResult) bool {
    return switch (result) {
        .stale_run => true,
        .requested,
        .already_requested,
        .already_terminal,
        .session_closing,
        .dependency_contract,
        => false,
    };
}

/// The same question asked of a dispatch the caller has already mapped. Two
/// spellings because the two sites hold different types, and each exhaustive
/// for the same reason: concentrating the risk in one predicate is only worth
/// anything if that predicate is the one the compiler checks.
pub fn dispatchedControlStale(dispatch: task_state.RunTerminationDispatch) bool {
    return switch (dispatch) {
        .stale_run => true,
        .pending,
        .requested,
        .already_requested,
        .already_finishing,
        .already_terminal,
        .session_closing,
        .dependency_contract,
        => false,
    };
}

pub fn pendingTerminationSignal(
    run: *const task_state.RunRecord,
) agent.TerminationSignal {
    return .{
        .interrupted = switch (run.pending_termination.load(.acquire)) {
            .none => unreachable,
            // Core has no Product stop reason of its own; every one of these
            // reaches it as a cancellation.
            .user_cancel, .approval_mode_change, .account_logout => .user_cancel,
            .timeout => .timeout,
            .session_close => .session_close,
            .app_shutdown => .app_shutdown,
        },
    };
}

pub fn pendingExternalInterruption(
    compact: *const task_state.CompactRecord,
) agent.ExternalInterruption {
    return switch (compact.pending_interruption.load(.acquire)) {
        // A change in approval mode cannot interrupt a Compact.
        .none, .approval_mode_change => unreachable,
        // Core has no Product stop reason: signing out reaches it as a
        // cancellation.
        .user_cancel, .account_logout => .user_cancel,
        .timeout => .timeout,
        .session_close => .session_close,
        .app_shutdown => .app_shutdown,
    };
}

/// Core reports a compaction stopped to sign out as the user's
/// cancellation; Product keeps its own reason.
pub fn productCompactCause(
    compact: *const task_state.CompactRecord,
    cause: ?task_state.CompactCause,
) ?task_state.CompactCause {
    if (cause != .user_cancel) return cause;
    return if (compact.pending_interruption.load(.acquire) == .account_logout) .account_logout else cause;
}

pub fn compactCauseForInterruption(
    interruption: agent.ExternalInterruption,
) task_state.CompactCause {
    return switch (interruption) {
        .user_cancel, .timeout => .user_cancel,
        .session_close => .session_close,
        .app_shutdown => .app_shutdown,
    };
}

pub fn closeFailureCompletion(
    disposition: agent.SessionDisposition,
) task_state.CloseCompletion {
    return switch (disposition) {
        .reusable => .failed_reusable,
        .poisoned => .failed_poisoned,
        .closing => .failed_closing,
    };
}

pub fn phaseForOutcome(outcome: task_state.RunOutcome) task_state.RunPhase {
    return switch (outcome) {
        .completed => .completed,
        .stopped => .stopped,
        .cancelled => .cancelled,
        .interrupted => .interrupted,
        .failed, .dependency_contract_failure => .failed,
    };
}

/// Keeps the most specific stable reason Product knows for a cancellation.
/// Core reports every Product stop as a user cancellation.
pub fn productCancelCause(
    run: *const task_state.RunRecord,
    cause: ?task_state.RunCause,
) ?task_state.RunCause {
    if (cause != .user_cancel) return cause;
    return switch (run.pending_termination.load(.acquire)) {
        .approval_mode_change => .approval_mode_change,
        .account_logout => .account_logout,
        else => cause,
    };
}

pub fn classifyAgentTerminal(
    result: *const agent.TerminalResult,
) TerminalDecision {
    const contract_failure: TerminalDecision = .{
        .phase = .failed,
        .outcome = .dependency_contract_failure,
        .cause = .dependency_contract_failure,
    };
    if (result.failure == .dependency_contract) return contract_failure;
    const effective_signal = effectiveTerminationSignal(result);
    if (result.failure == .abi_status) return .{
        .phase = .failed,
        .outcome = .failed,
        .cause = if (effective_signal) |signal|
            causeForSignal(signal)
        else if (result.abi_status) |status|
            switch (status) {
                .stale_catalog => .stale_catalog,
                .skill_not_found => .skill_not_found,
                .invalid_skill_arguments => .invalid_skill_arguments,
                .skill_policy_violation => .skill_policy_violation,
                .skill_unavailable => .skill_unavailable,
                .resource_limit => .resource_limit,
                .checkpoint_budget_required => .admission_budget_unknown,
                .image_input_unsupported, .image_input_capability_unknown => .image_input_unsupported,
                else => null,
            }
        else
            null,
    };
    if (result.stop_reason) |reason| return switch (reason) {
        .end_turn => .{ .phase = .completed, .outcome = .completed, .cause = null },
        .max_turns => .{ .phase = .stopped, .outcome = .stopped, .cause = .max_turns },
        // AgentCore reports both its environment-fault breaker and other
        // controlled breakers as `tool_loop`; only the former carries a
        // tripped `environment_fault`. Core's terminal RunState is failed.
        .tool_loop => if (environmentBreaker(result))
            .{ .phase = .failed, .outcome = .failed, .cause = .environment_unavailable }
        else
            .{ .phase = .stopped, .outcome = .stopped, .cause = .tool_failure },
        .aborted => decisionForSignal(result.termination_signal),
        .tool_error => .{
            .phase = .failed,
            .outcome = .failed,
            .cause = if (effective_signal) |signal|
                causeForSignal(signal)
            else
                .tool_failure,
        },
        .api_error => .{
            .phase = .failed,
            .outcome = .failed,
            .cause = if (effective_signal) |signal|
                causeForSignal(signal)
            else
                .provider_failure,
        },
        .budget, .backgrounded => contract_failure,
        .checkpoint_resource_limit => .{ .phase = .stopped, .outcome = .stopped, .cause = .checkpoint_item_too_large },
        .checkpoint_budget_exhausted => .{
            .phase = .stopped,
            .outcome = .stopped,
            .cause = .conversation_too_large,
        },
    };
    if (result.termination_signal != null and !result.coreWasInvoked())
        return decisionForSignal(result.termination_signal);
    return contract_failure;
}

fn environmentBreaker(result: *const agent.TerminalResult) bool {
    const fault = result.environment_fault orelse return false;
    return fault.tripped();
}

pub const EnvironmentFaultKind = enum { connector, working_directory, command_start, other };

pub const EnvironmentFaultSubject = struct {
    kind: EnvironmentFaultKind,
    /// For `connector`: the namespace in AgentCore's model-facing MCP alias.
    connector_namespace: ?[]const u8 = null,
};

/// What a breaker fault is about, read only from the tool and code AgentCore
/// reported. A model-facing MCP Tool alias is `mcp__<namespace>__` plus a
/// digest (AGENTCORE_BINARY_ABI.md, MCP Permission rules), so the namespace is
/// what precedes the alias's last `__`.
pub fn environmentFaultSubject(fault: *const agent.EnvironmentFault) EnvironmentFaultSubject {
    const tool = fault.toolName();
    const prefix = "mcp__";
    if (std.mem.startsWith(u8, tool, prefix)) if (std.mem.lastIndexOf(u8, tool, "__")) |separator|
        if (separator > prefix.len) return .{ .kind = .connector, .connector_namespace = tool[prefix.len..separator] };
    const code = fault.codeName();
    if (std.mem.eql(u8, code, "working_dir_unavailable")) return .{ .kind = .working_directory };
    if (std.mem.eql(u8, code, "spawn_failed")) return .{ .kind = .command_start };
    return .{ .kind = .other };
}

fn effectiveTerminationSignal(result: *const agent.TerminalResult) ?agent.TerminationSignal {
    if (result.first_host_failure) |failure| return failure.asSignal();
    if (result.controlled_callback_close) |interruption|
        return .{ .interrupted = interruption };
    return switch (result.terminationEffect()) {
        .prevented_core_call, .aborted => result.termination_signal,
        .not_requested, .controlled_close, .not_aborted, .unknown => null,
    };
}

pub const RunGuidance = enum {
    none,
    account_settings,
    model_settings,
    recharge,
    review_context,
    revise_instruction,
    wait,
    prepare_retry,
    review_changes,
    review_permissions,
    review_image_input,
    compact_conversation,
    review_connector,
    review_workspace,
};

/// First-party provider failure reason recognized from an exact gateway code.
pub const RunProviderReason = enum {
    metask_insufficient_balance,
    /// The account itself is suspended; signing in again does not help.
    metask_account_suspended,
};

pub const RunFeedback = struct {
    guidance: RunGuidance,
    reason: ?RunProviderReason,
    offer_input_preparation: bool,
};

/// Metask gateway error codes with first-party account meaning. Codes are
/// matched byte-for-byte; message, type and HTTP status are never parsed.
const metask_error_codes = [_]struct { code: []const u8, reason: RunProviderReason }{
    .{ .code = "insufficient_balance", .reason = .metask_insufficient_balance },
    .{ .code = "account_suspended", .reason = .metask_account_suspended },
};

/// Advice never grants execution, login, payment, or model mutation authority.
pub fn runFeedback(
    outcome: task_state.RunOutcome,
    cause: ?task_state.RunCause,
    detail: ?*const task_state.RunModelError,
    environment_fault: ?*const agent.EnvironmentFault,
) RunFeedback {
    const provider_reason: ?RunProviderReason = if (outcome == .failed and cause == .provider_failure)
        if (detail) |observed| providerReason(observed) else null
    else
        null;
    const guidance: RunGuidance = if (provider_reason) |known| switch (known) {
        .metask_insufficient_balance => .recharge,
        // Only the Metask website can say why, so no action here helps.
        .metask_account_suspended => .none,
    } else switch (outcome) {
        .completed, .dependency_contract_failure => .none,
        .cancelled => if (cause == .timeout) .prepare_retry else .none,
        .stopped => if (cause) |reason| switch (reason) {
            .checkpoint_item_too_large => .revise_instruction,
            .conversation_too_large => .compact_conversation,
            .tool_failure => .review_changes,
            .permission_required => .review_permissions,
            else => .none,
        } else .none,
        .interrupted => .prepare_retry,
        .failed => if (cause) |reason| switch (reason) {
            .provider_failure => if (detail) |observed| providerGuidance(observed) else .prepare_retry,
            .agent_failure => .prepare_retry,
            .conversation_too_large, .admission_budget_unknown => .compact_conversation,
            .tool_failure => .review_changes,
            .image_input_unsupported => .review_image_input,
            .environment_unavailable => if (environment_fault) |fault| switch (environmentFaultSubject(fault).kind) {
                .connector => .review_connector,
                .working_directory => .review_workspace,
                .command_start, .other => .prepare_retry,
            } else .prepare_retry,
            else => .none,
        } else .none,
    };
    return .{
        .guidance = guidance,
        .reason = provider_reason,
        .offer_input_preparation = switch (outcome) {
            .completed => false,
            .cancelled => cause == .timeout,
            .stopped => cause == .tool_failure,
            .failed => cause != .conversation_too_large and cause != .admission_budget_unknown and cause != .resource_limit,
            .interrupted, .dependency_contract_failure => true,
        },
    };
}

fn providerGuidance(detail: *const task_state.RunModelError) RunGuidance {
    return switch (detail.detail.category) {
        // A settings entry is offered only where that page alone can fix the
        // failure: the Metask login lives in Account settings, and a Custom
        // Provider's key in Models settings. An unknown source names no page.
        .authentication => if (detail.source) |source| switch (source) {
            .metask => .account_settings,
            .custom_provider => .model_settings,
        } else .none,
        // A Custom Provider's quota is topped up with that provider, which
        // no MetaWork page can do.
        .payment_required => if (detail.source == .metask) .account_settings else .none,
        // No MetaWork settings page can repair a refused permission, a
        // missing model or a rejected request.
        .permission, .not_found, .invalid_request => .none,
        .context_window => .review_context,
        .output_limit => .revise_instruction,
        .rate_limited, .overloaded => .wait,
        .server_error, .timeout, .connection, .stream_interrupted => .prepare_retry,
        // Unknown means this failure could not be classified at all. Settings
        // advice belongs to the categories that name a configuration fault;
        // an unclassified failure gets the same retry advice as every other
        // outcome this table cannot explain.
        .unknown => .prepare_retry,
    };
}

fn providerReason(detail: *const task_state.RunModelError) ?RunProviderReason {
    if (detail.source != .metask) return null;
    const code = detail.detail.view().code orelse return null;
    for (metask_error_codes) |entry| {
        if (std.mem.eql(u8, code, entry.code)) return entry.reason;
    }
    return null;
}

// ---------------------------------------------------------------- input dispositions

const SendInputReason = task_state.SendInputReason;
const InputWaitReason = task_state.InputWaitReason;

/// An owner's refusal of a queued message's, a continuation's or a command's
/// Run, as Task's dispositions know it (docs/product-architecture.md
/// §1.1). Naming an error is not a decision: one no row names is
/// `Unclassified`, and each disposition decides about that explicitly.
pub const AdmissionError = error{
    RunChanged,
    RunNotReady,
    InvalidInput,
    RunStopping,
    UnsupportedInput,
    BindingEpochMismatch,
    ExecutionUnavailable,
    ExecutionGenerationMismatch,
    UnknownTask,
    TaskClosing,
    TaskBusy,
    SessionReleasing,
    SessionCapacity,
    SessionReleaseFailed,
    UnknownWorkspace,
    WorkspaceUnavailable,
    WorkspaceIdentityUntrusted,
    WorkspaceEpochMismatch,
    WorkspaceRemovalInProgress,
    CatalogLoading,
    CatalogUnavailable,
    StaleCatalog,
    SkillNotFound,
    SkillUnavailable,
    InvalidSkillArguments,
    RunInputTooLarge,
    MissingInstruction,
    RewindCompacted,
    RewindPositionRejected,
    RewindFailed,
    RunCapacity,
    RunGenerationExhausted,
    QueueFull,
    ProjectionCapacity,
    OutOfMemory,
    ExecutorShuttingDown,
    RestoreBusy,
    TaskPersistenceOutcomeUnknown,
    McpRestoreBusy,
    RecoveryUnavailable,
    TaskPersistenceUnavailable,
    TaskPersistenceFailed,
    Unclassified,
};

/// Names an owner's error for the dispositions below.
pub fn admissionError(err: anyerror) AdmissionError {
    inline for (@typeInfo(AdmissionError).error_set.?) |known| {
        const named = @field(AdmissionError, known.name);
        if (err == @as(anyerror, named)) return named;
    }
    return error.Unclassified;
}

/// The reason a message, a continuation or a resend reports for a refusal.
// guard: disposition
pub fn refusalReason(err: AdmissionError) SendInputReason {
    return switch (err) {
        error.RunChanged => .run_changed,
        error.RunNotReady => .run_not_ready,
        error.InvalidInput => .invalid_input,
        error.RunStopping => .run_stopping,
        error.UnsupportedInput => .unsupported_input,
        error.BindingEpochMismatch => .binding_changed,
        error.ExecutionUnavailable, error.ExecutionGenerationMismatch => .binding_unavailable,
        error.UnknownTask, error.TaskClosing => .task_unavailable,
        error.TaskBusy => .task_busy,
        error.SessionReleasing => .session_releasing,
        error.SessionCapacity => .session_capacity,
        error.SessionReleaseFailed => .session_close_failed,
        error.UnknownWorkspace, error.WorkspaceUnavailable, error.WorkspaceIdentityUntrusted => .workspace_unavailable,
        error.WorkspaceEpochMismatch => .workspace_changed,
        error.WorkspaceRemovalInProgress => .workspace_removing,
        error.CatalogLoading => .catalog_loading,
        error.CatalogUnavailable => .catalog_unavailable,
        error.StaleCatalog => .stale_catalog,
        error.SkillNotFound => .skill_not_found,
        error.SkillUnavailable => .skill_unavailable,
        error.InvalidSkillArguments => .invalid_skill_arguments,
        error.RunInputTooLarge => .combined_input_too_large,
        error.MissingInstruction => .missing_instruction,
        error.RewindCompacted => .rewind_compacted,
        error.RewindPositionRejected => .rewind_position_rejected,
        error.RewindFailed => .rewind_failed,
        error.RunCapacity, error.RunGenerationExhausted, error.QueueFull, error.ProjectionCapacity, error.OutOfMemory => .capacity_reached,
        error.ExecutorShuttingDown => .shutting_down,
        // No reason of their own on the wire (the Bridge contract has none):
        // a refusal here fails as `admission_failed`, logged by its cause.
        error.RestoreBusy,
        error.TaskPersistenceOutcomeUnknown,
        error.McpRestoreBusy,
        error.RecoveryUnavailable,
        error.TaskPersistenceUnavailable,
        error.TaskPersistenceFailed,
        error.Unclassified,
        => .admission_failed,
    };
}

/// Which input unit, and which of its steps, a refusal reached.
pub const InputUnit = enum {
    /// A queued message's Run admission.
    queued_run,
    /// The restore a queued message asked for.
    queued_restore,
    /// A continuation's binding or rebind.
    continuation_binding,
    /// A continuation's Skill or MCP preparation.
    continuation_preparation,
    /// A continuation's Run admission.
    continuation_run,
    /// An explicit command's Run admission: the command reports the error.
    command_run,
};

pub const InputFailure = struct {
    reason: SendInputReason,
    /// Preserve allocation failures behind the product's capacity_reached
    /// result, and log by what actually refused.
    cause: ?anyerror = null,
};

pub const InputDisposition = union(enum) {
    /// The unit waits; a continuation's wait names no reason.
    wait: ?InputWaitReason,
    fail: InputFailure,
};

/// What a refusal means for the unit it reached. Every row is explicit.
// guard: disposition
pub fn dispose(unit: InputUnit, err: AdmissionError) InputDisposition {
    const fail: InputDisposition = .{ .fail = .{ .reason = refusalReason(err), .cause = err } };
    return switch (unit) {
        .queued_run => switch (err) {
            error.TaskBusy => .{ .wait = .task_busy },
            error.CatalogLoading => .{ .wait = .catalog_loading },
            error.RestoreBusy => .{ .wait = .session_recovering },
            error.TaskPersistenceOutcomeUnknown => .{ .wait = .history_blocked },
            // D3 (§7 Q1): MCP applying its configuration holds the restore
            // back for a moment; its apply ends with a wake.
            error.McpRestoreBusy => .{ .wait = .session_recovering },
            error.RunChanged, error.RunNotReady, error.InvalidInput, error.RunStopping, error.UnsupportedInput, error.BindingEpochMismatch, error.ExecutionUnavailable, error.ExecutionGenerationMismatch, error.UnknownTask, error.TaskClosing, error.SessionReleasing, error.SessionCapacity, error.SessionReleaseFailed, error.UnknownWorkspace, error.WorkspaceUnavailable, error.WorkspaceIdentityUntrusted, error.WorkspaceEpochMismatch, error.WorkspaceRemovalInProgress, error.CatalogUnavailable, error.StaleCatalog, error.SkillNotFound, error.SkillUnavailable, error.InvalidSkillArguments, error.RunInputTooLarge, error.MissingInstruction, error.RewindCompacted, error.RewindPositionRejected, error.RewindFailed, error.RunCapacity, error.RunGenerationExhausted, error.QueueFull, error.ProjectionCapacity, error.OutOfMemory, error.ExecutorShuttingDown, error.RecoveryUnavailable, error.TaskPersistenceUnavailable, error.TaskPersistenceFailed, error.Unclassified => fail,
        },
        // The restore entry already reported the refusal as the user would
        // see it; every refusal it reports fails the message
        // (renderer-bridge-contract). MCP applying its configuration is asked
        // before the entry is called, and the message waits for it (D3).
        .queued_restore => switch (err) {
            error.McpRestoreBusy => .{ .wait = .session_recovering },
            error.RunChanged, error.RunNotReady, error.InvalidInput, error.RunStopping, error.UnsupportedInput, error.BindingEpochMismatch, error.ExecutionUnavailable, error.ExecutionGenerationMismatch, error.UnknownTask, error.TaskClosing, error.TaskBusy, error.SessionReleasing, error.SessionCapacity, error.SessionReleaseFailed, error.UnknownWorkspace, error.WorkspaceUnavailable, error.WorkspaceIdentityUntrusted, error.WorkspaceEpochMismatch, error.WorkspaceRemovalInProgress, error.CatalogLoading, error.CatalogUnavailable, error.StaleCatalog, error.SkillNotFound, error.SkillUnavailable, error.InvalidSkillArguments, error.RunInputTooLarge, error.MissingInstruction, error.RewindCompacted, error.RewindPositionRejected, error.RewindFailed, error.RunCapacity, error.RunGenerationExhausted, error.QueueFull, error.ProjectionCapacity, error.OutOfMemory, error.ExecutorShuttingDown, error.RestoreBusy, error.TaskPersistenceOutcomeUnknown, error.RecoveryUnavailable, error.TaskPersistenceUnavailable, error.TaskPersistenceFailed, error.Unclassified => fail,
        },
        .continuation_binding, .continuation_run, .command_run => fail,
        .continuation_preparation => switch (err) {
            error.CatalogLoading, error.TaskBusy => .{ .wait = null },
            error.RunChanged, error.RunNotReady, error.InvalidInput, error.RunStopping, error.UnsupportedInput, error.BindingEpochMismatch, error.ExecutionUnavailable, error.ExecutionGenerationMismatch, error.UnknownTask, error.TaskClosing, error.SessionReleasing, error.SessionCapacity, error.SessionReleaseFailed, error.UnknownWorkspace, error.WorkspaceUnavailable, error.WorkspaceIdentityUntrusted, error.WorkspaceEpochMismatch, error.WorkspaceRemovalInProgress, error.CatalogUnavailable, error.StaleCatalog, error.SkillNotFound, error.SkillUnavailable, error.InvalidSkillArguments, error.RunInputTooLarge, error.MissingInstruction, error.RewindCompacted, error.RewindPositionRejected, error.RewindFailed, error.RunCapacity, error.RunGenerationExhausted, error.QueueFull, error.ProjectionCapacity, error.OutOfMemory, error.ExecutorShuttingDown, error.RestoreBusy, error.TaskPersistenceOutcomeUnknown, error.McpRestoreBusy, error.RecoveryUnavailable, error.TaskPersistenceUnavailable, error.TaskPersistenceFailed, error.Unclassified => fail,
        },
    };
}

/// Who ends a wait, and how the wake reaches the driver
/// (docs/product-architecture.md §1.1).
pub const Wake = enum {
    /// Run adoption and terminal events: the event pump wakes the drain.
    agent_events,
    /// A Task worker lease's release notifies.
    worker_lease,
    /// The Session close worker notifies when it finishes.
    close_worker,
    /// The restore job notifies when it finishes.
    restore_job,
    /// An MCP configuration apply notifies when it settles.
    mcp_apply,
    /// The approval job, or a transition in the same pass.
    approval_job,
    /// The history writer's job notifies when it finishes.
    history_writer,
    /// The Skill catalog job notifies when it finishes.
    skill_catalog_job,
    /// The Models coordinator's drain, in the same wake.
    models_catalog,
    /// Account's tick in the same wake.
    account,
};

/// Every input wait names who ends it. Exhaustive: a new reason has no
/// default wake.
// guard: disposition
pub fn wakeOf(reason: InputWaitReason) []const Wake {
    return switch (reason) {
        .run_active, .run_not_ready, .run_stopping, .run_finishing, .run_changed, .compacting => &.{.agent_events},
        .task_busy => &.{.worker_lease},
        .session_closing => &.{.close_worker},
        // A restore this message started, or one MCP's apply holds back.
        .session_recovering => &.{ .restore_job, .mcp_apply },
        .approval_mode_change => &.{.approval_job},
        .model_selection_preparing, .history_blocked => &.{.history_writer},
        .catalog_loading => &.{.skill_catalog_job},
        .models_catalog_loading => &.{.models_catalog},
        .metask_authorization_recovering => &.{.account},
    };
}

test "every input wait names who ends it, and every refusal row is a decision" {
    for (std.enums.values(InputWaitReason)) |reason| try std.testing.expect(wakeOf(reason).len != 0);
    // A message that waits on a restore is ended by the restore job, or by
    // MCP's apply when that is what holds the restore back (D3).
    try std.testing.expectEqualSlices(Wake, &.{ .restore_job, .mcp_apply }, wakeOf(.session_recovering));
    // Naming an error is total: one no row names is Unclassified, which the
    // dispositions decide about like any other.
    try std.testing.expectEqual(error.Unclassified, admissionError(error.NotAnAdmissionError));
    try std.testing.expectEqual(SendInputReason.admission_failed, refusalReason(error.Unclassified));
    for (std.enums.values(InputUnit)) |unit| switch (dispose(unit, error.Unclassified)) {
        .fail => |failure| try std.testing.expectEqual(SendInputReason.admission_failed, failure.reason),
        .wait => return error.TestUnexpectedResult,
    };
}

test "Metask first-party reason requires the exact Metask code on the primary provider failure" {
    var detail: task_state.RunModelError = .{ .source = .metask, .detail = try agent.ModelError.init(.{
        .run_id = 1,
        .category = .payment_required,
        .code = "insufficient_balance",
        .type = "insufficient_balance",
        .message = "可用余额和套餐额度不足，请充值、兑换或订阅后再试",
        .http_status = 402,
        .retry = .not_retryable,
        .attempts = 1,
    }) };
    const recognized = runFeedback(.failed, .provider_failure, &detail, null);
    try std.testing.expectEqual(@as(?RunProviderReason, .metask_insufficient_balance), recognized.reason);
    try std.testing.expectEqual(.recharge, recognized.guidance);
    try std.testing.expect(recognized.offer_input_preparation);
    // The code, not the category, carries the first-party meaning.
    detail.detail.category = .unknown;
    try std.testing.expectEqual(.recharge, runFeedback(.failed, .provider_failure, &detail, null).guidance);
    detail.detail.category = .payment_required;

    // Supplemental observations and other outcomes never surface the reason.
    for ([_]struct { outcome: task_state.RunOutcome, cause: ?task_state.RunCause }{
        .{ .outcome = .failed, .cause = .event_pipeline_failure },
        .{ .outcome = .failed, .cause = .agent_failure },
        .{ .outcome = .dependency_contract_failure, .cause = .dependency_contract_failure },
        .{ .outcome = .interrupted, .cause = .app_shutdown },
        .{ .outcome = .failed, .cause = null },
    }) |case| {
        const feedback = runFeedback(case.outcome, case.cause, &detail, null);
        try std.testing.expectEqual(@as(?RunProviderReason, null), feedback.reason);
        try std.testing.expect(feedback.guidance != .recharge);
    }

    // Other sources keep the generic advice, which names no MetaWork page
    // for a payment failure.
    for ([_]?task_state.RunModelError.Source{ .custom_provider, null }) |source| {
        detail.source = source;
        const feedback = runFeedback(.failed, .provider_failure, &detail, null);
        try std.testing.expectEqual(@as(?RunProviderReason, null), feedback.reason);
        try std.testing.expectEqual(.none, feedback.guidance);
    }
    detail.source = .metask;

    // Other, absent, or merely similar codes are not recognized.
    for ([_]?[]const u8{ null, "", "Insufficient_Balance", "insufficient_balance ", "x_insufficient_balance", "insufficient_quota" }) |code| {
        var other: task_state.RunModelError = .{ .source = .metask, .detail = try agent.ModelError.init(.{
            .run_id = 1,
            .category = .payment_required,
            .code = code,
            .type = "insufficient_balance",
            .message = "insufficient_balance",
            .retry = .not_retryable,
            .attempts = 1,
        }) };
        const feedback = runFeedback(.failed, .provider_failure, &other, null);
        try std.testing.expectEqual(@as(?RunProviderReason, null), feedback.reason);
        try std.testing.expectEqual(.account_settings, feedback.guidance);
        other.source = .custom_provider;
        try std.testing.expectEqual(.none, runFeedback(.failed, .provider_failure, &other, null).guidance);
    }

    // No structured detail keeps the generic retry advice.
    const absent = runFeedback(.failed, .provider_failure, null, null);
    try std.testing.expectEqual(@as(?RunProviderReason, null), absent.reason);
    try std.testing.expectEqual(.prepare_retry, absent.guidance);
}

test "a suspended Metask account is told apart from a refused login" {
    var detail: task_state.RunModelError = .{ .source = .metask, .detail = try agent.ModelError.init(.{
        .run_id = 1,
        .category = .permission,
        .code = "account_suspended",
        .type = "account_suspended",
        .message = "account suspended",
        .http_status = 403,
        .retry = .not_retryable,
        .attempts = 1,
    }) };
    const suspended = runFeedback(.failed, .provider_failure, &detail, null);
    try std.testing.expectEqual(@as(?RunProviderReason, .metask_account_suspended), suspended.reason);
    // Signing in again or changing settings would not help.
    try std.testing.expectEqual(.none, suspended.guidance);
    detail.source = .custom_provider;
    try std.testing.expectEqual(@as(?RunProviderReason, null), runFeedback(.failed, .provider_failure, &detail, null).reason);
}

test "settings advice names a page only when that page alone can fix the provider failure" {
    var detail: task_state.RunModelError = .{ .detail = try agent.ModelError.init(.{
        .run_id = 1,
        .category = .authentication,
        .message = "provider failure",
        .retry = .retryable,
        .attempts = 1,
    }) };
    const Case = struct {
        category: agent.ModelError.Category,
        metask: RunGuidance,
        custom_provider: RunGuidance,
    };
    for ([_]Case{
        .{ .category = .authentication, .metask = .account_settings, .custom_provider = .model_settings },
        // Without the recognized balance code, which turns it into recharge.
        .{ .category = .payment_required, .metask = .account_settings, .custom_provider = .none },
        .{ .category = .permission, .metask = .none, .custom_provider = .none },
        .{ .category = .not_found, .metask = .none, .custom_provider = .none },
        .{ .category = .invalid_request, .metask = .none, .custom_provider = .none },
    }) |case| {
        detail.detail.category = case.category;
        for ([_]struct { source: ?task_state.RunModelError.Source, guidance: RunGuidance }{
            .{ .source = .metask, .guidance = case.metask },
            .{ .source = .custom_provider, .guidance = case.custom_provider },
            // A history that never recorded its source names no page.
            .{ .source = null, .guidance = .none },
        }) |cell| {
            detail.source = cell.source;
            const feedback = runFeedback(.failed, .provider_failure, &detail, null);
            try std.testing.expectEqual(cell.guidance, feedback.guidance);
            try std.testing.expectEqual(@as(?RunProviderReason, null), feedback.reason);
            try std.testing.expect(feedback.offer_input_preparation);
        }
    }
}

test "model recovery advice respects the primary cause without granting replay authority" {
    var detail: task_state.RunModelError = .{ .source = .metask, .detail = try agent.ModelError.init(.{
        .run_id = 1,
        .category = .authentication,
        .message = "provider failure",
        .retry = .retryable,
        .attempts = 1,
    }) };
    try std.testing.expectEqual(.none, runFeedback(.dependency_contract_failure, .dependency_contract_failure, &detail, null).guidance);
    try std.testing.expectEqual(.none, runFeedback(.failed, .event_pipeline_failure, &detail, null).guidance);
    detail.detail.category = .context_window;
    try std.testing.expectEqual(.review_context, runFeedback(.failed, .provider_failure, &detail, null).guidance);
    for ([_]struct { category: agent.ModelError.Category, guidance: RunGuidance }{
        .{ .category = .output_limit, .guidance = .revise_instruction },
        .{ .category = .rate_limited, .guidance = .wait },
        .{ .category = .overloaded, .guidance = .wait },
        .{ .category = .server_error, .guidance = .prepare_retry },
        .{ .category = .timeout, .guidance = .prepare_retry },
        .{ .category = .connection, .guidance = .prepare_retry },
        .{ .category = .stream_interrupted, .guidance = .prepare_retry },
        .{ .category = .unknown, .guidance = .prepare_retry },
    }) |case| {
        detail.detail.category = case.category;
        const feedback = runFeedback(.failed, .provider_failure, &detail, null);
        try std.testing.expectEqual(case.guidance, feedback.guidance);
        try std.testing.expectEqual(@as(?RunProviderReason, null), feedback.reason);
        try std.testing.expect(feedback.offer_input_preparation);
    }
}

test "an unclassified provider failure asks for a retry instead of a settings change" {
    var detail: task_state.RunModelError = .{ .detail = try agent.ModelError.init(.{
        .run_id = 1,
        .category = .unknown,
        .message = "provider failure",
        .retry = .retryable,
        .attempts = 1,
    }) };
    // The unknown category states only that the failure could not be
    // classified, so the advice may never claim the model or the account is
    // misconfigured, whichever provider the Run was served by.
    for ([_]?task_state.RunModelError.Source{ .metask, .custom_provider, null }) |source| {
        detail.source = source;
        const feedback = runFeedback(.failed, .provider_failure, &detail, null);
        try std.testing.expectEqual(.prepare_retry, feedback.guidance);
        try std.testing.expectEqual(@as(?RunProviderReason, null), feedback.reason);
        // The retry advice arrives with the input preparation that serves it.
        try std.testing.expect(feedback.offer_input_preparation);
    }
}

pub fn classifyCompactTerminal(
    result: *const agent.CompactTerminalResult,
) CompactTerminalDecision {
    if (result.failure == .dependency_contract) return .{
        .phase = .failed,
        .cause = .dependency_contract_failure,
    };
    if (result.failure == .abi_status) return .{
        .phase = .failed,
        .cause = if (result.abi_status == .resource_limit)
            .resource_limit
        else
            .agent_failure,
    };
    if (result.outcome) |outcome| return switch (outcome) {
        .compacted => .{ .phase = .compacted, .cause = null },
        .no_change => .{ .phase = .no_change, .cause = null },
        .degraded => .{ .phase = .degraded, .cause = null },
        .aborted => .{
            .phase = .aborted,
            .cause = if (result.interruption) |interruption|
                compactCauseForInterruption(interruption)
            else
                .agent_failure,
        },
    };
    return .{ .phase = .failed, .cause = .dependency_contract_failure };
}

pub fn decisionForSignal(signal: ?agent.TerminationSignal) TerminalDecision {
    const value = signal orelse
        return .{ .phase = .failed, .outcome = .failed, .cause = null };
    return switch (value) {
        .interrupted => |interruption| switch (interruption) {
            .user_cancel, .timeout => .{
                .phase = .cancelled,
                .outcome = .cancelled,
                .cause = causeForSignal(value),
            },
            .session_close, .app_shutdown => .{
                .phase = .interrupted,
                .outcome = .interrupted,
                .cause = causeForSignal(value),
            },
        },
        .callback_failure,
        .event_pump_failure,
        .event_consumer_notification_failure,
        .credential_update_failure,
        => .{ .phase = .failed, .outcome = .failed, .cause = causeForSignal(value) },
    };
}

pub fn causeForSignal(signal: agent.TerminationSignal) task_state.RunCause {
    return switch (signal) {
        .interrupted => |interruption| switch (interruption) {
            .user_cancel => .user_cancel,
            .timeout => .timeout,
            .session_close => .session_close,
            .app_shutdown => .app_shutdown,
        },
        .callback_failure => |failure| switch (failure) {
            .event => .event_pipeline_failure,
            .ui => .ui_pipeline_failure,
        },
        .event_pump_failure => |failure| switch (failure) {
            .event_too_large => .event_payload_too_large,
            .capacity => .queue_capacity_failure,
            .invalid_event, .allocation, .consumer_rejected => .event_pipeline_failure,
        },
        .event_consumer_notification_failure => .event_pipeline_failure,
        .credential_update_failure => |failure| switch (failure) {
            .rejected => .agent_failure,
            .resource_limit => .resource_limit,
            .dependency_contract => .dependency_contract_failure,
        },
    };
}

pub fn classifyBeginFailure(
    run: *const task_state.RunRecord,
    failure: agent.BeginRunFailure,
) TerminalDecision {
    if (run.pending_termination.load(.acquire) != .none)
        return decisionForSignal(pendingTerminationSignal(run));
    if (failure.err == error.SessionClosing) return .{
        .phase = .interrupted,
        .outcome = .interrupted,
        .cause = .session_close,
    };
    return .{
        .phase = .failed,
        .outcome = .dependency_contract_failure,
        .cause = .dependency_contract_failure,
    };
}

pub fn checkpointFailureAttempt(
    failure: agent.CheckpointFailure,
) task_state.CheckpointAttempt {
    return switch (failure.reason) {
        .cancelled => .cancelled,
        .resource_limit => if (failure.stage == .checkpoint_export) .export_size_limit else .resource_limit,
        .io_failed => .io_failed,
        .dependency_contract => .dependency_contract,
        else => if (failure.stage == .describe) .describe_failed else .export_failed,
    };
}

/// The latest terminal Run the user is told about: the Task row's state, the
/// unread completion badge, the acknowledgement that clears it and a Run
/// notification all read this one answer. A Run a rewind replaced is not among
/// them -- the edited message took its turn's place, so the outcome of that
/// turn is not the Task's latest news either.
pub fn latestTerminalRun(
    task: *const task_state.Task,
) ?*const task_state.RunRecord {
    var latest: ?*const task_state.RunRecord = null;
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        if (task_state.productTerminalFacts(run) == null) continue;
        if (!runProjected(task, run)) continue;
        if (latest == null or run.id > latest.?.id) latest = run;
    }
    return latest;
}

pub fn unreadCompletionRunId(task: *const task_state.Task) ?u64 {
    // A read-only Task cannot record acknowledgement, so it never reminds.
    if (task.durable.archived or task.read_only_history != null) return null;
    const run = latestTerminalRun(task) orelse return null;
    const terminal = task_state.productTerminalFacts(run) orelse unreachable;
    if (terminal.outcome != .completed or
        task.durable.completion_seen_run_id == run.id)
        return null;
    return run.id;
}

pub fn currentRunProjection(
    task: *const task_state.Task,
) ?task_state.RunProjectionFacts {
    const run = task_state.findRun(
        task.durable.runs,
        task.runtime.active_run_id,
    ) orelse return null;
    const projection = task_state.runProjectionFacts(run);
    return if (task_state.isTerminalPhase(projection.phase)) null else projection;
}

pub fn currentRunPhase(task: *const task_state.Task) ?task_state.RunPhase {
    const projection = currentRunProjection(task) orelse return null;
    return projection.phase;
}

pub const NavigationSignal = enum { attention, running, failed, interrupted };

pub fn navigationSignal(task: *const task_state.Task) ?NavigationSignal {
    if (currentRunPhase(task)) |phase| return switch (phase) {
        .waiting_ui => if (task.permissionReviewPhase() == .reviewing) .running else .attention,
        .queued, .running, .stopping => .running,
        else => unreachable,
    };
    switch (task.runtime.active_operation) {
        .compact, .restore => return .running,
        .none, .run => {},
    }
    if (task.deletion == .failed) return .failed;
    const run = latestTerminalRun(task) orelse return null;
    return switch (task_state.productTerminalFacts(run).?.outcome) {
        .failed, .dependency_contract_failure => .failed,
        .interrupted => .interrupted,
        .completed, .stopped, .cancelled => null,
    };
}

pub fn hasActiveOperation(task: *const task_state.Task) bool {
    if (task.approval_change != null or task.verifying_run_id != null) return true;
    return switch (task.runtime.active_operation) {
        .none => false,
        .run => |id| if (task_state.findRun(task.durable.runs, id)) |run|
            !task_state.isTerminalPhase(task_state.runPhase(run))
        else
            false,
        .compact => |id| if (task_state.findCompact(task.durable.compacts, id)) |compact|
            !task_state.isTerminalCompactPhase(
                task_state.compactProjectionFacts(compact).phase,
            )
        else
            false,
        .restore => true,
    };
}

pub fn runHistoryHighWater(task: *const task_state.Task) u64 {
    var latest: u64 = 0;
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        latest = @max(latest, run.id);
    }
    return latest;
}

pub fn compactHistoryHighWater(task: *const task_state.Task) u64 {
    var latest: u64 = 0;
    for (task.durable.compacts) |*entry| {
        const compact = &(entry.* orelse continue);
        latest = @max(latest, compact.id);
    }
    return latest;
}

pub fn uiRequestHistoryHighWater(task: *const task_state.Task) u64 {
    var latest: u64 = 0;
    for (task.durable.ui_history) |entry| {
        const record = entry orelse continue;
        latest = @max(latest, record.request_id);
    }
    return latest;
}

pub fn maxCoveredRunId(task: *const task_state.Task) u64 {
    var latest: u64 = 0;
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        if (run.coverage == .covered) latest = @max(latest, run.id);
    }
    return latest;
}

pub fn maxCoveredCompactId(task: *const task_state.Task) u64 {
    var latest: u64 = 0;
    for (task.durable.compacts) |*entry| {
        const compact = &(entry.* orelse continue);
        if (compact.coverage == .covered) latest = @max(latest, compact.id);
    }
    return latest;
}

pub fn hasPendingConversationCoverage(task: *const task_state.Task) bool {
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        if (run.coverage == .pending) return true;
    }
    for (task.durable.compacts) |*entry| {
        const compact = &(entry.* orelse continue);
        if (compact.coverage == .pending) return true;
    }
    return false;
}

/// Whether a rewind has taken this Run's turn out of the Conversation.
///
/// A rewind is only as durable as the Run that performed it. Core keeps no
/// record of one, and the rewind reaches disk only when a committed
/// checkpoint covers that Run; until then a restart restores a Conversation
/// that predates it. So a supersession attributed to a Run that never made it
/// into the Conversation is not in force, and the turn it named is back.
pub fn runSuperseded(task: *const task_state.Task, run: *const task_state.RunRecord) bool {
    const by = run.superseded_by_run_id orelse return false;
    const performer = task_state.findRunConst(task.durable.runs, by) orelse return true;
    return performer.coverage != .excluded;
}

/// Whether the Renderer sees this Run at all. An edited message stands in the
/// place of the turn a rewind replaced, so a superseded Run is projected
/// nowhere: not in the snapshot, not in a history page, and not in the Run
/// manifest -- which is also what closes a file-change panel still pointed at
/// it. The record stays in Product history and in the store, which is what
/// restore and the file-change record read. Stated here so every projection
/// asks the same question.
pub fn runProjected(task: *const task_state.Task, run: *const task_state.RunRecord) bool {
    return !runSuperseded(task, run);
}

/// Runs retain the evidence for a delivery. The first visible registration
/// supplies the identity of the file in the conversation.
pub fn conversationOutput(task: *const task_state.Task, delivered: *const task_state.OutputRecord) *const task_state.OutputRecord {
    if (delivered.redacted or delivered.locator.len == 0) return delivered;
    return outputAtLocator(task, delivered.locator) orelse delivered;
}

pub fn outputAtLocator(task: *const task_state.Task, locator: []const u8) ?*const task_state.OutputRecord {
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (!runProjected(task, run)) continue;
        for (&run.outputs) |*slot| if (slot.*) |*output| {
            if (!output.redacted and std.mem.eql(u8, output.locator, locator)) return output;
        };
    };
    return null;
}

pub const GeneratedOutput = struct {
    run: *const task_state.RunRecord,
    reference: *const task_state.FileReferenceView,
    /// A learned credential was scrubbed from the Tool's record, its
    /// references included: the path left may not name the file.
    redacted: bool,
    order: u64,
    index: usize,

    fn before(_: void, a: GeneratedOutput, b: GeneratedOutput) bool {
        return a.order < b.order or (a.order == b.order and a.index < b.index);
    }
};

/// An image or video the Host saved for a Run is an output of that Run: the
/// Agent verified the save, so nothing has to deliver it. A path a visible
/// registration holds is listed once, under that registration; a path two
/// generated references name is listed under the earlier one. The list runs
/// in Run order and, within a Run, in the order its Tools ran. Stated here so
/// every projection asks the same question; one pass over the Task.
pub fn generatedOutputs(task: *const task_state.Task, scratch: std.mem.Allocator) std.mem.Allocator.Error![]GeneratedOutput {
    var list: std.ArrayList(GeneratedOutput) = .empty;
    errdefer list.deinit(scratch);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(scratch);
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (!runProjected(task, run)) continue;
        const start = list.items.len;
        for (run.tools) |*slot| if (slot.*) |*tool| {
            const refs = tool.file_refs orelse continue;
            for (refs, 0..) |*item, index| if (item.*) |*reference| {
                if (!reference.generated() or reference.locator_kind != .workspace_path or reference.locator.len == 0) continue;
                try list.append(scratch, .{ .run = run, .reference = reference, .redacted = tool.redacted, .order = tool.order, .index = index });
            };
        };
        std.mem.sort(GeneratedOutput, list.items[start..], {}, GeneratedOutput.before);
        var kept = start;
        for (start..list.items.len) |position| {
            const item = list.items[position];
            if (outputAtLocator(task, item.reference.locator) != null) continue;
            if ((try seen.getOrPut(scratch, item.reference.locator)).found_existing) continue;
            list.items[kept] = item;
            kept += 1;
        }
        list.shrinkRetainingCapacity(kept);
    };
    return list.toOwnedSlice(scratch);
}

pub fn outputByIdentity(task: *const task_state.Task, id: [16]u8) ?*const task_state.OutputRecord {
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (!runProjected(task, run)) continue;
        for (&run.outputs) |*slot| if (slot.*) |*output| {
            if (!std.mem.eql(u8, &output.id, &id)) continue;
            const canonical = conversationOutput(task, output);
            return if (canonical == output) output else null;
        };
    };
    return null;
}

pub fn outputRegistrationCandidate(task: *const task_state.Task, run: *const task_state.RunRecord, change: *const task_state.FileChangeView) bool {
    return task.deletion == .idle and task.read_only_history == null and runProjected(task, run) and
        task_state.productTerminalPayload(run) != null and !change.redacted and
        change.status == .applied and (change.kind == .created or change.kind == .modified);
}

pub const EditUnavailable = enum {
    /// No position was ever recorded for this Run: history written before
    /// #114, or a submission that could not read the Conversation. Product
    /// will not derive one from its own records.
    no_position,
    /// The position was summarized away. Nothing can name that turn again.
    compacted,
    /// A rewind already took this turn out of the Conversation.
    superseded,
};

pub const EditablePosition = union(enum) {
    position: u64,
    unavailable: EditUnavailable,
};

/// The Conversation position an edit-and-rerun would name for this Run, or
/// why there is none. Both the acceptance path and the projection that offers
/// the edit entry read this, so the answer is the same in the window the user
/// sees and in the call they make from it. Task lifecycle is each caller's
/// own gate: this one answers only for the position.
pub fn editablePosition(
    task: *const task_state.Task,
    run: *const task_state.RunRecord,
) EditablePosition {
    if (runSuperseded(task, run)) return .{ .unavailable = .superseded };
    const position = run.conversation_position orelse return .{ .unavailable = .no_position };
    if (position <= task.durable.compact_boundary) return .{ .unavailable = .compacted };
    return .{ .position = position };
}

/// The newest Run whose turn is still in the Conversation. It is also the
/// `last_run_id` a checkpoint export expects Core to report, and skipping
/// superseded Runs cannot break that: a rewind leaves Core's `last_run_id`
/// alone, and the Run that performed one is always newer than the Runs it
/// superseded, so it is the maximum either way. Should that Run itself leave
/// the Conversation, its supersessions lapse with it and the Runs it named
/// are the frontier again.
pub fn lastConversationRunId(task: *const task_state.Task) ?u64 {
    var latest: u64 = 0;
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        if (run.coverage == .excluded or
            runSuperseded(task, run) or
            !run.event_stream_finalized or
            task_state.productTerminalFacts(run) == null)
            continue;
        latest = @max(latest, run.id);
    }
    return if (latest == 0) null else latest;
}

pub fn lastConversationCompactId(task: *const task_state.Task) u64 {
    var latest: u64 = 0;
    for (task.durable.compacts) |*entry| {
        const compact = &(entry.* orelse continue);
        if (compact.coverage == .excluded or
            task_state.compactProjectionFacts(compact).terminal == null)
            continue;
        latest = @max(latest, compact.id);
    }
    return latest;
}

pub fn continuationAvailable(capability: task_state.ContinuationCapability) bool {
    return switch (capability) {
        .available => true,
        .unavailable => false,
    };
}

pub fn taskLifecycle(task: *const task_state.Task) task_state.TaskLifecycle {
    if (task.deletion == .deleting or task.runtime.close_requested) return .closing;
    return switch (task.runtime.attachment) {
        .closing => .closing,
        .detached, .attached => .open,
    };
}

pub fn recoveryAttachment(
    attachment: task_attachment.Attachment,
) task_recovery.Attachment {
    return switch (attachment) {
        .detached => .detached,
        .closing => .closing,
        .attached => |attached| switch (attached.health) {
            .available => .attached_available,
            .session_poisoned => .attached_session_poisoned,
        },
    };
}

pub fn recoveryOperation(
    operation: task_state.ActiveOperation,
) task_recovery.Operation {
    return switch (operation) {
        .none => .none,
        .run => .run,
        .compact => .compact,
        .restore => .restore,
    };
}

pub fn checkpointMatchesCurrentHistory(
    task: *const task_state.Task,
    record: checkpoint_record.Record,
) bool {
    if (hasPendingConversationCoverage(task) or
        record.session.last_run_id != maxCoveredRunId(task) or
        record.session.last_compact_id != maxCoveredCompactId(task))
        return false;
    return switch (record.anchor.terminal) {
        .run => |id| id == record.session.last_run_id and
            if (task_state.findRun(task.durable.runs, id)) |run|
                run.coverage == .covered and
                    run.event_stream_finalized and
                    task_state.productTerminalFacts(run) != null
            else
                false,
        // Like a compact anchor, an approval anchor is not tied to the
        // mutable Task model. Restore verifies the recorded model in Core.
        .approval => |revision| revision <= task.durable.approval_revision,
        .compact => |id| id == record.session.last_compact_id and
            if (task_state.findCompact(task.durable.compacts, id)) |compact|
                compact.coverage == .covered and
                    task_state.compactProjectionFacts(compact).terminal != null
            else
                false,
    };
}

pub fn foldTerminalDisposition(
    task: *task_state.Task,
    disposition: agent.SessionDisposition,
) void {
    const attached = task.runtime.attached() orelse return;
    switch (disposition) {
        .reusable => attached.health = .available,
        .poisoned => attached.health = .session_poisoned,
        .closing => std.debug.assert(task.runtime.beginClosing()),
    }
}

test "a breaker fault names its subject only from AgentCore's tool and code" {
    const Case = struct { tool: []const u8, code: []const u8, kind: EnvironmentFaultKind, namespace: ?[]const u8, guidance: RunGuidance };
    for ([_]Case{
        .{ .tool = "Bash", .code = "working_dir_unavailable", .kind = .working_directory, .namespace = null, .guidance = .review_workspace },
        .{ .tool = "Bash", .code = "spawn_failed", .kind = .command_start, .namespace = null, .guidance = .prepare_retry },
        .{ .tool = "mcp__metateam__a3a93d9e801b144047ef6e3d9778488c", .code = "instance_unavailable", .kind = .connector, .namespace = "metateam", .guidance = .review_connector },
        // The digest never holds `__`; a namespace may.
        .{ .tool = "mcp__team__docs__0123456789abcdef", .code = "other", .kind = .connector, .namespace = "team__docs", .guidance = .review_connector },
        // A connector is named by the tool, whatever the code.
        .{ .tool = "mcp__files__0123456789abcdef", .code = "working_dir_unavailable", .kind = .connector, .namespace = "files", .guidance = .review_connector },
        .{ .tool = "mcp____0123", .code = "other", .kind = .other, .namespace = null, .guidance = .prepare_retry },
        .{ .tool = "mcp__nodigest", .code = "other", .kind = .other, .namespace = null, .guidance = .prepare_retry },
        .{ .tool = "Read", .code = "io_error", .kind = .other, .namespace = null, .guidance = .prepare_retry },
    }) |case| {
        const fault = agent.EnvironmentFault.init(case.tool, case.code, 3, 3);
        const subject = environmentFaultSubject(&fault);
        try std.testing.expectEqual(case.kind, subject.kind);
        if (case.namespace) |namespace|
            try std.testing.expectEqualStrings(namespace, subject.connector_namespace.?)
        else
            try std.testing.expectEqual(@as(?[]const u8, null), subject.connector_namespace);
        const feedback = runFeedback(.failed, .environment_unavailable, null, &fault);
        try std.testing.expectEqual(case.guidance, feedback.guidance);
        try std.testing.expect(feedback.offer_input_preparation);
    }
    try std.testing.expectEqual(RunGuidance.prepare_retry, runFeedback(.failed, .environment_unavailable, null, null).guidance);
}

test "a compaction stopped to sign out keeps its own reason" {
    var compact: task_state.CompactRecord = undefined;
    compact.pending_interruption = .init(.account_logout);
    // Core is told it is a cancellation, and reports one.
    try std.testing.expectEqual(agent.ExternalInterruption.user_cancel, pendingExternalInterruption(&compact));
    try std.testing.expectEqual(@as(?task_state.CompactCause, .account_logout), productCompactCause(&compact, .user_cancel));
    try std.testing.expectEqual(@as(?task_state.CompactCause, .session_close), productCompactCause(&compact, .session_close));
    compact.pending_interruption = .init(.user_cancel);
    try std.testing.expectEqual(@as(?task_state.CompactCause, .user_cancel), productCompactCause(&compact, .user_cancel));
}

test "Agent terminal facts map into Product Task outcomes" {
    var terminal = agent.TerminalResult{
        .allocator = std.testing.allocator,
        .diagnostic_storage = &.{},
        .diagnostic_len = 0,
        .diagnostic_truncated = false,
        .abi_status = .ok,
        .raw_status_code = @intFromEnum(agent.Status.ok),
        .stop_reason = .end_turn,
        .raw_stop_reason_code = @intFromEnum(agent.StopReason.end_turn),
        .abort_status = null,
        .raw_abort_status_code = null,
        .termination_signal = null,
        .failure = null,
        .session_disposition_at_completion = .reusable,
    };
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .completed, .outcome = .completed, .cause = null },
        classifyAgentTerminal(&terminal),
    );

    terminal.stop_reason = .max_turns;
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .stopped, .outcome = .stopped, .cause = .max_turns },
        classifyAgentTerminal(&terminal),
    );
    terminal.stop_reason = .tool_loop;
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .stopped, .outcome = .stopped, .cause = .tool_failure },
        classifyAgentTerminal(&terminal),
    );
    // Only a tripped environment fault names the breaker: an earlier fault
    // under the limit leaves `tool_loop` to another breaker.
    terminal.environment_fault = .init("Bash", "working_dir_unavailable", 2, 3);
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .stopped, .outcome = .stopped, .cause = .tool_failure },
        classifyAgentTerminal(&terminal),
    );
    terminal.environment_fault = .init("Bash", "working_dir_unavailable", 3, 3);
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .failed, .outcome = .failed, .cause = .environment_unavailable },
        classifyAgentTerminal(&terminal),
    );
    terminal.stop_reason = .end_turn;
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .completed, .outcome = .completed, .cause = null },
        classifyAgentTerminal(&terminal),
    );
    terminal.environment_fault = null;

    terminal.abi_status = .callback_failed;
    terminal.raw_status_code = @intFromEnum(agent.Status.callback_failed);
    terminal.stop_reason = null;
    terminal.raw_stop_reason_code = null;
    terminal.failure = .abi_status;
    terminal.termination_signal = .{ .event_pump_failure = .event_too_large };
    terminal.first_host_failure = .{ .event_pump_failure = .event_too_large };
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .failed, .outcome = .failed, .cause = .event_payload_too_large },
        classifyAgentTerminal(&terminal),
    );
    terminal.termination_signal = .{ .event_pump_failure = .capacity };
    terminal.first_host_failure = .{ .event_pump_failure = .capacity };
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .failed, .outcome = .failed, .cause = .queue_capacity_failure },
        classifyAgentTerminal(&terminal),
    );
    terminal.termination_signal = null;
    terminal.first_host_failure = null;

    terminal.abi_status = .checkpoint_budget_required;
    terminal.raw_status_code = @intFromEnum(agent.Status.checkpoint_budget_required);
    terminal.stop_reason = null;
    terminal.raw_stop_reason_code = null;
    terminal.failure = .abi_status;
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .failed, .outcome = .failed, .cause = .admission_budget_unknown },
        classifyAgentTerminal(&terminal),
    );

    terminal.abi_status = .image_input_unsupported;
    terminal.raw_status_code = @intFromEnum(agent.Status.image_input_unsupported);
    try std.testing.expectEqual(
        TerminalDecision{
            .phase = .failed,
            .outcome = .failed,
            .cause = .image_input_unsupported,
        },
        classifyAgentTerminal(&terminal),
    );

    terminal.abi_status = .ok;
    terminal.raw_status_code = @intFromEnum(agent.Status.ok);
    terminal.stop_reason = .checkpoint_budget_exhausted;
    terminal.raw_stop_reason_code = @intFromEnum(agent.StopReason.checkpoint_budget_exhausted);
    terminal.failure = null;
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .stopped, .outcome = .stopped, .cause = .conversation_too_large },
        classifyAgentTerminal(&terminal),
    );

    terminal.abi_status = null;
    terminal.raw_status_code = null;
    terminal.stop_reason = null;
    terminal.raw_stop_reason_code = null;
    terminal.termination_signal = .{ .interrupted = .user_cancel };
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .cancelled, .outcome = .cancelled, .cause = .user_cancel },
        classifyAgentTerminal(&terminal),
    );

    terminal.raw_status_code = @intFromEnum(agent.Status.callback_failed);
    terminal.failure = .abi_status;
    terminal.termination_signal = .{ .callback_failure = .ui };
    terminal.first_host_failure = .{ .callback_failure = .ui };
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .failed, .outcome = .failed, .cause = .ui_pipeline_failure },
        classifyAgentTerminal(&terminal),
    );

    terminal.failure = .dependency_contract;
    try std.testing.expectEqual(
        TerminalDecision{
            .phase = .failed,
            .outcome = .dependency_contract_failure,
            .cause = .dependency_contract_failure,
        },
        classifyAgentTerminal(&terminal),
    );

    terminal.failure = null;
    terminal.first_host_failure = null;
    terminal.abi_status = .ok;
    terminal.raw_status_code = @intFromEnum(agent.Status.ok);
    terminal.stop_reason = .api_error;
    terminal.raw_stop_reason_code = @intFromEnum(agent.StopReason.api_error);
    terminal.termination_signal = null;
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .failed, .outcome = .failed, .cause = .provider_failure },
        classifyAgentTerminal(&terminal),
    );

    terminal.termination_signal = .{ .interrupted = .timeout };
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .failed, .outcome = .failed, .cause = .provider_failure },
        classifyAgentTerminal(&terminal),
    );

    terminal.stop_reason = .tool_error;
    terminal.raw_stop_reason_code = @intFromEnum(agent.StopReason.tool_error);
    terminal.termination_signal = null;
    try std.testing.expectEqual(
        TerminalDecision{ .phase = .failed, .outcome = .failed, .cause = .tool_failure },
        classifyAgentTerminal(&terminal),
    );
}

test "Host failure and controlled close stay attributable after an earlier Stop" {
    var terminal = agent.TerminalResult{
        .allocator = std.testing.allocator,
        .diagnostic_storage = &.{},
        .diagnostic_len = 0,
        .diagnostic_truncated = false,
        .abi_status = .callback_failed,
        .raw_status_code = @intFromEnum(agent.Status.callback_failed),
        .stop_reason = null,
        .raw_stop_reason_code = null,
        .abort_status = .too_late,
        .raw_abort_status_code = @intFromEnum(agent.Status.too_late),
        .termination_signal = .{ .interrupted = .user_cancel },
        .failure = .abi_status,
        .session_disposition_at_completion = .poisoned,
        .first_host_failure = .{ .event_pump_failure = .allocation },
    };
    try std.testing.expectEqual(@as(?task_state.RunCause, .event_pipeline_failure), classifyAgentTerminal(&terminal).cause);
    terminal.first_host_failure = null;
    terminal.controlled_callback_close = .session_close;
    try std.testing.expectEqual(@as(?task_state.RunCause, .session_close), classifyAgentTerminal(&terminal).cause);
    terminal.controlled_callback_close = null;
    terminal.abi_status = .ok;
    terminal.raw_status_code = @intFromEnum(agent.Status.ok);
    terminal.stop_reason = .api_error;
    terminal.failure = null;
    try std.testing.expectEqual(@as(?task_state.RunCause, .provider_failure), classifyAgentTerminal(&terminal).cause);
    terminal.first_host_failure = .{ .credential_update_failure = .rejected };
    try std.testing.expectEqual(@as(?task_state.RunCause, .agent_failure), classifyAgentTerminal(&terminal).cause);
    terminal.first_host_failure = .{ .credential_update_failure = .resource_limit };
    try std.testing.expectEqual(@as(?task_state.RunCause, .resource_limit), classifyAgentTerminal(&terminal).cause);
}

test "Compact terminal and interruption facts map into Product Task outcomes" {
    var terminal = agent.CompactTerminalResult{
        .allocator = std.testing.allocator,
        .diagnostic_storage = &.{},
        .diagnostic_len = 0,
        .diagnostic_truncated = false,
        .abi_status = .ok,
        .raw_status_code = @intFromEnum(agent.Status.ok),
        .abort_status = null,
        .raw_abort_status_code = null,
        .outcome = .compacted,
        .before_context_tokens = 0,
        .after_context_tokens = 0,
        .input_tokens = 0,
        .output_tokens = 0,
        .cache_read_input_tokens = 0,
        .cache_creation_input_tokens = 0,
        .interruption = null,
        .failure = null,
        .session_disposition_at_completion = .reusable,
    };
    try std.testing.expectEqual(
        CompactTerminalDecision{ .phase = .compacted, .cause = null },
        classifyCompactTerminal(&terminal),
    );

    terminal.outcome = .aborted;
    terminal.interruption = .app_shutdown;
    try std.testing.expectEqual(
        CompactTerminalDecision{ .phase = .aborted, .cause = .app_shutdown },
        classifyCompactTerminal(&terminal),
    );

    terminal.outcome = null;
    terminal.interruption = null;
    terminal.abi_status = .resource_limit;
    terminal.failure = .abi_status;
    try std.testing.expectEqual(
        CompactTerminalDecision{ .phase = .failed, .cause = .resource_limit },
        classifyCompactTerminal(&terminal),
    );

    terminal.abi_status = null;
    terminal.failure = .dependency_contract;
    try std.testing.expectEqual(
        CompactTerminalDecision{ .phase = .failed, .cause = .dependency_contract_failure },
        classifyCompactTerminal(&terminal),
    );
}

test "Run outcome phases remain truthful" {
    try std.testing.expectEqual(task_state.RunPhase.completed, phaseForOutcome(.completed));
    try std.testing.expectEqual(task_state.RunPhase.stopped, phaseForOutcome(.stopped));
    try std.testing.expectEqual(task_state.RunPhase.cancelled, phaseForOutcome(.cancelled));
    try std.testing.expectEqual(task_state.RunPhase.interrupted, phaseForOutcome(.interrupted));
    try std.testing.expectEqual(task_state.RunPhase.failed, phaseForOutcome(.dependency_contract_failure));
}

test "unobserved Compact terminal remains active and stays outside Conversation frontier" {
    var runs: [0]?task_state.RunRecord = .{};
    var compacts = [_]?task_state.CompactRecord{.{
        .id = 11,
        .after_run_id = 7,
        .agent_handoff = .init(.running),
        .terminal_publication = .init(.published),
        .terminal_payload = .{
            .exclude_on_product_terminal = false,
            .phase = .compacted,
            .cause = null,
            .before_context_tokens = 100,
            .after_context_tokens = 40,
            .usage = .{},
            .session_disposition_at_completion = .reusable,
        },
        .terminal_diagnostic = @constCast(""),
    }};
    var ui_history: [0]?task_state.UiRecord = .{};
    var task = task_state.Task{
        .durable = .{
            .id = 3,
            .recent_order = 1,
            .execution_generation = 1,
            .execution_protocol = .anthropic_messages,
            .execution_model = @constCast("model"),
            .permission_profile = .approval_required,
            .permission_interaction = .interactive,
            .workspace_id = 2,
            .workspace_root = @constCast("root"),
            .title = @constCast("title"),
            .runs = &runs,
            .compacts = &compacts,
            .ui_history = &ui_history,
        },
        .runtime = .{ .active_operation = .{ .compact = 11 } },
    };

    try std.testing.expect(hasActiveOperation(&task));
    try std.testing.expectEqual(@as(u64, 11), compactHistoryHighWater(&task));
    try std.testing.expectEqual(@as(u64, 0), lastConversationCompactId(&task));

    task.durable.compacts[0].?.terminal_observed = true;
    try std.testing.expect(!hasActiveOperation(&task));
    try std.testing.expectEqual(@as(u64, 11), lastConversationCompactId(&task));
}

fn terminalRun(id: u64, coverage: task_state.ConversationCoverage) task_state.RunRecord {
    return .{
        .id = id,
        .coverage = coverage,
        .generation = id,
        .execution_generation = 1,
        .execution_protocol = .anthropic_messages,
        .execution_model = @constCast("model"),
        .permission_profile = .approval_required,
        .permission_interaction = .interactive,
        .input = .{ .text = .{ .value = @constCast("input") } },
        .commentary_ends = @constCast(&[_]u64{}),
        .tools = @constCast(&[_]?task_state.ToolView{}),
        .terminal_publication = .init(.published),
        .terminal_payload = .{
            .exclude_on_product_terminal = false,
            .phase = .completed,
            .outcome = .completed,
            .cause = null,
            .session_disposition_at_completion = .reusable,
        },
        .terminal_observed = true,
        .event_stream_finalized = true,
        .terminal_diagnostic = @constCast(""),
    };
}

test "checkpoint matches covered frontier and permits only excluded Product tail" {
    var runs = [_]?task_state.RunRecord{
        terminalRun(1, .covered),
        terminalRun(3, .excluded),
    };
    var compacts: [0]?task_state.CompactRecord = .{};
    var ui_history: [0]?task_state.UiRecord = .{};
    var task = task_state.Task{
        .durable = .{
            .id = 3,
            .recent_order = 1,
            .execution_generation = 1,
            .execution_protocol = .anthropic_messages,
            .execution_model = @constCast("model"),
            .permission_profile = .approval_required,
            .permission_interaction = .interactive,
            .workspace_id = 2,
            .workspace_root = @constCast("root"),
            .title = @constCast("title"),
            .runs = &runs,
            .compacts = &compacts,
            .ui_history = &ui_history,
        },
        .runtime = .{},
    };
    const record: checkpoint_record.Record = .{
        .blob = .{
            .task_id = 3,
            .generation = 1,
            .digest = [_]u8{0x5a} ** 32,
            .byte_size = 1,
        },
        .session = .{
            .logical_session_id = @constCast("logical-session"),
            .last_run_id = 1,
            .last_compact_id = 0,
            .model = @constCast("model"),
        },
        .anchor = .{ .terminal = .{ .run = 1 }, .binding_epoch = 1 },
    };

    try std.testing.expectEqual(@as(u64, 3), runHistoryHighWater(&task));
    try std.testing.expectEqual(@as(u64, 1), maxCoveredRunId(&task));
    try std.testing.expectEqual(@as(?u64, 1), lastConversationRunId(&task));
    try std.testing.expect(checkpointMatchesCurrentHistory(&task, record));

    // A later covered Run may never be accepted by weakening exact equality
    // to `checkpoint <= history`.
    task.durable.runs[1].?.coverage = .covered;
    try std.testing.expect(!checkpointMatchesCurrentHistory(&task, record));

    task.durable.runs[1].?.coverage = .pending;
    try std.testing.expect(hasPendingConversationCoverage(&task));
    try std.testing.expect(!checkpointMatchesCurrentHistory(&task, record));

    task.durable.runs[1].?.coverage = .excluded;
    task.durable.runs[0].?.coverage = .excluded;
    try std.testing.expect(!checkpointMatchesCurrentHistory(&task, record));
}

test "a rewind leaves its turns in history and out of the Conversation" {
    var runs = [_]?task_state.RunRecord{
        terminalRun(1, .covered),
        terminalRun(3, .covered),
        terminalRun(5, .pending),
    };
    runs[0].?.conversation_position = 1;
    runs[1].?.conversation_position = 3;
    runs[2].?.conversation_position = 3;
    var compacts: [0]?task_state.CompactRecord = .{};
    var ui_history: [0]?task_state.UiRecord = .{};
    var task = task_state.Task{
        .durable = .{
            .id = 3,
            .recent_order = 1,
            .execution_generation = 1,
            .execution_protocol = .anthropic_messages,
            .execution_model = @constCast("model"),
            .permission_profile = .approval_required,
            .permission_interaction = .interactive,
            .workspace_id = 2,
            .workspace_root = @constCast("root"),
            .title = @constCast("title"),
            .runs = &runs,
            .compacts = &compacts,
            .ui_history = &ui_history,
        },
        .runtime = .{},
    };

    // Run 5 replaced run 3: it took that turn's position, and the turn stays
    // in history while leaving the Conversation.
    task.durable.runs[1].?.superseded_by_run_id = 5;
    try std.testing.expect(runSuperseded(&task, &task.durable.runs[1].?));
    try std.testing.expect(!runSuperseded(&task, &task.durable.runs[0].?));
    try std.testing.expect(!runProjected(&task, &task.durable.runs[1].?));
    try std.testing.expect(runProjected(&task, &task.durable.runs[0].?));
    try std.testing.expectEqual(@as(u64, 5), runHistoryHighWater(&task));
    // The replacement is the frontier, which is also what Core reports as its
    // `last_run_id`: a rewind leaves that alone, and the Run that performed
    // one is always newer than the Runs it superseded.
    try std.testing.expectEqual(@as(?u64, 5), lastConversationRunId(&task));

    // A rewind is only as durable as the Run that performed it: while that
    // Run is out of the Conversation, a restart restores a checkpoint that
    // predates the rewind, so the turn it named is back.
    task.durable.runs[2].?.coverage = .excluded;
    try std.testing.expect(!runSuperseded(&task, &task.durable.runs[1].?));
    try std.testing.expect(runProjected(&task, &task.durable.runs[1].?));
    try std.testing.expectEqual(@as(?u64, 3), lastConversationRunId(&task));
    task.durable.runs[2].?.coverage = .covered;

    // The declaration the executor acts on: queued messages were written to
    // follow a continuation this rewind removes, so their text comes back for
    // an explicit resend instead of running after it.
    const impact = mutationImpact(.rewind);
    try std.testing.expectEqual(task_state.SendInputReason.edit_and_rerun, impact.queued_input.resendable);
    try std.testing.expectEqual(.required, impact.core_quiescence);
    try std.testing.expectEqual(.unchanged, impact.execution_config);
    try std.testing.expectEqual(.none, impact.model_access);

    // What the edit entry asks, in the window and at the call.
    try std.testing.expectEqual(
        @as(u64, 1),
        editablePosition(&task, &task.durable.runs[0].?).position,
    );
    try std.testing.expectEqual(
        EditUnavailable.superseded,
        editablePosition(&task, &task.durable.runs[1].?).unavailable,
    );
    // A compaction summarized that turn away: nothing can name it again.
    task.durable.compact_boundary = 2;
    try std.testing.expectEqual(
        EditUnavailable.compacted,
        editablePosition(&task, &task.durable.runs[0].?).unavailable,
    );
    task.durable.compact_boundary = 0;
    // History written before positions were recorded. Product will not derive
    // one from its own Run list, because ABI numbering counts replies, tool
    // results and runtime text that have no records here.
    task.durable.runs[0].?.conversation_position = null;
    try std.testing.expectEqual(
        EditUnavailable.no_position,
        editablePosition(&task, &task.durable.runs[0].?).unavailable,
    );
}

test "conversation output identity survives different delivery bytes and follows Run visibility" {
    var runs = [_]?task_state.RunRecord{ terminalRun(1, .covered), terminalRun(2, .covered) };
    runs[0].?.outputs[0] = .{ .id = @splat(1), .locator = @constCast("report.xlsx"), .size_bytes = 11, .sha256 = @splat(11) };
    runs[1].?.outputs[0] = .{ .id = @splat(2), .locator = @constCast("report.xlsx"), .size_bytes = 22, .sha256 = @splat(22) };
    var task: task_state.Task = undefined;
    task.durable.runs = &runs;

    try std.testing.expectEqual(@as([16]u8, @splat(1)), conversationOutput(&task, &runs[1].?.outputs[0].?).id);
    runs[0].?.superseded_by_run_id = 2;
    try std.testing.expectEqual(@as([16]u8, @splat(2)), conversationOutput(&task, &runs[1].?.outputs[0].?).id);
}

fn testReference(locator: []const u8, media: ?task_state.GeneratedMedia) ?task_state.FileReferenceView {
    return .{
        .generated_image = media == .image,
        .generated_video = media == .video,
        .id = @constCast(locator),
        .title = @constCast(""),
        .display_path = @constCast(locator),
        .kind = @constCast("image"),
        .locator_kind = .workspace_path,
        .locator = @constCast(locator),
    };
}

fn testTool(order: u64, refs: []?task_state.FileReferenceView) ?task_state.ToolView {
    return .{ .route_digest = @splat(@intCast(order)), .id = @constCast("tool"), .order = order, .name = @constCast("GenerateImage"), .input = @constCast(""), .progress = @constCast(""), .content = @constCast(""), .state = .completed, .file_refs = refs };
}

test "generated media are outputs of their Run, once per path, after what a Run registered" {
    var later = [_]?task_state.FileReferenceView{ testReference("generated-images/a.png", .image), testReference("notes.txt", null) };
    var earlier = [_]?task_state.FileReferenceView{testReference("generated-images/b.png", .image)};
    var video = [_]?task_state.FileReferenceView{testReference("generated-videos/v.mp4", .video)};
    var again = [_]?task_state.FileReferenceView{testReference("generated-images/b.png", .image)};
    var first_tools = [_]?task_state.ToolView{ testTool(5, &later), testTool(2, &earlier), testTool(7, &video) };
    var second_tools = [_]?task_state.ToolView{testTool(3, &again)};
    var runs = [_]?task_state.RunRecord{ terminalRun(1, .covered), terminalRun(2, .covered) };
    runs[0].?.tools = &first_tools;
    runs[1].?.tools = &second_tools;
    var task: task_state.Task = undefined;
    task.durable.runs = &runs;

    const Expect = struct {
        fn list(owner: *const task_state.Task, expected: []const struct { u64, []const u8 }) !void {
            const listed = try generatedOutputs(owner, std.testing.allocator);
            defer std.testing.allocator.free(listed);
            try std.testing.expectEqual(expected.len, listed.len);
            for (expected, listed) |want, item| {
                try std.testing.expectEqual(want[0], item.run.id);
                try std.testing.expectEqualStrings(want[1], item.reference.locator);
            }
        }
    };
    // The Tool that ran first comes first; a plain reference is no output.
    try Expect.list(&task, &.{ .{ 1, "generated-images/b.png" }, .{ 1, "generated-images/a.png" }, .{ 1, "generated-videos/v.mp4" } });
    // A delivery of the same path, in any Run, stands for it.
    runs[1].?.outputs[0] = .{ .id = @splat(1), .locator = @constCast("generated-images/a.png"), .size_bytes = 1, .sha256 = @splat(1) };
    try Expect.list(&task, &.{ .{ 1, "generated-images/b.png" }, .{ 1, "generated-videos/v.mp4" } });
    // A redacted registration has no path left to stand for.
    runs[1].?.outputs[0].?.redacted = true;
    runs[1].?.outputs[0].?.locator = @constCast("");
    try Expect.list(&task, &.{ .{ 1, "generated-images/b.png" }, .{ 1, "generated-images/a.png" }, .{ 1, "generated-videos/v.mp4" } });
    runs[1].?.outputs[0] = null;
    // A Run a rewind replaced lists nothing, and the path is the next Run's.
    runs[0].?.superseded_by_run_id = 2;
    try Expect.list(&task, &.{.{ 2, "generated-images/b.png" }});
}

test "approval checkpoint survives a later Task model change but keeps revision and frontier exact" {
    var runs = [_]?task_state.RunRecord{
        terminalRun(1, .covered),
        terminalRun(2, .excluded),
    };
    runs[1].?.execution_model = @constCast("next-model");
    var compacts: [0]?task_state.CompactRecord = .{};
    var ui_history: [0]?task_state.UiRecord = .{};
    var task = task_state.Task{
        .durable = .{
            .id = 3,
            .recent_order = 1,
            .execution_generation = 1,
            .execution_protocol = .anthropic_messages,
            .execution_model = @constCast("next-model"),
            .permission_profile = .approval_required,
            .permission_interaction = .interactive,
            .approval_revision = 2,
            .workspace_id = 2,
            .workspace_root = @constCast("root"),
            .title = @constCast("title"),
            .runs = &runs,
            .compacts = &compacts,
            .ui_history = &ui_history,
        },
        .runtime = .{},
    };
    // A rebind or approval export anchors this checkpoint to `model`; the
    // interrupted next Run was admitted with a newly selected model.
    var record: checkpoint_record.Record = .{
        .blob = .{
            .task_id = 3,
            .generation = 1,
            .digest = [_]u8{0x5a} ** 32,
            .byte_size = 1,
        },
        .session = .{
            .logical_session_id = @constCast("logical-session"),
            .last_run_id = 1,
            .last_compact_id = 0,
            .model = @constCast("model"),
        },
        .anchor = .{ .terminal = .{ .approval = 2 }, .binding_epoch = 1 },
    };
    try std.testing.expect(checkpointMatchesCurrentHistory(&task, record));

    record.anchor.terminal = .{ .approval = 3 };
    try std.testing.expect(!checkpointMatchesCurrentHistory(&task, record));
    record.anchor.terminal = .{ .approval = 2 };
    task.durable.runs[1].?.coverage = .covered;
    try std.testing.expect(!checkpointMatchesCurrentHistory(&task, record));
    task.durable.runs[1].?.coverage = .pending;
    try std.testing.expect(!checkpointMatchesCurrentHistory(&task, record));
}

test "UI request history high-water follows the bounded ring contents" {
    var runs: [0]?task_state.RunRecord = .{};
    var compacts: [0]?task_state.CompactRecord = .{};
    var ui_history = [_]?task_state.UiRecord{
        .{ .request_id = 8, .run_id = 1, .kind = .permission, .state = .allowed_once },
        .{ .request_id = 11, .run_id = 3, .kind = .permission, .state = .cancelled },
        .{ .request_id = 9, .run_id = 2, .kind = .permission, .state = .denied },
    };
    const task = task_state.Task{
        .durable = .{
            .id = 3,
            .recent_order = 1,
            .execution_generation = 1,
            .execution_protocol = .anthropic_messages,
            .execution_model = @constCast("model"),
            .permission_profile = .approval_required,
            .permission_interaction = .interactive,
            .workspace_id = 2,
            .workspace_root = @constCast("root"),
            .title = @constCast("title"),
            .runs = &runs,
            .compacts = &compacts,
            .ui_history = &ui_history,
            .ui_history_count = ui_history.len,
            .ui_history_next = 1,
        },
        .runtime = .{},
    };

    try std.testing.expectEqual(@as(u64, 11), uiRequestHistoryHighWater(&task));
}
