//! Task-owned aggregate state and product-visible Run/Compact lifecycle facts.
//! Executor jobs, Agent event pumping, persistence effects, revision publication,
//! and root snapshot orchestration remain composition responsibilities; Task
//! subtree derivation and encoding belong to the sibling view kernel.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const models_contract = @import("metawork_product_models_contract");
const checkpoint_record = @import("product_task_checkpoint_record");
pub const shared_session = @import("product_task_shared_session");
pub const sharing = @import("product_task_sharing");
pub const sharing_job = @import("product_task_sharing_job");
const task_attachment = @import("product_task_attachment");
const task_deletion = @import("product_task_deletion");
const task_recovery = @import("product_task_recovery");
const worker_lease = @import("product_task_worker_lease");
const execution_credentials = @import("product_task_execution_binding").credential;
const permission_decision = @import("product_permission_decision");
pub const product_instructions = @import("metawork_product_instructions").source;
pub const quote = @import("product_task_quote");
pub const run_phases = @import("run_phases.zig");

pub const automatic_title_result_capacity: usize = 512;
pub const ui_record_detail_capacity: usize = 512;
pub const permission_summary_field_capacity: usize = 128;
pub const tool_route_digest_bytes = agent.tool_route_digest_bytes;
pub const tool_product_id_capacity = "tool-".len + 20;
/// The longest name of its own an MCP server's tool keeps in a Tool record.
/// A longer one is left out whole.
pub const max_mcp_tool_name_bytes = 256;
/// At most this many calls of a Run wait for their Tool record with a name.
pub const max_pending_mcp_tool_names = 128;
pub const file_change_route_digest_bytes = std.crypto.hash.sha2.Sha256.digest_length;
pub const file_change_product_id_capacity = "change-".len + (20 * 3) + 2;
pub const max_displayable_unix_ms: u64 = 8_640_000_000_000_000;

pub const Protocol = models_contract.Protocol;

/// Product-owned execution permission policy. These values deliberately do
/// not mirror every AgentCore PermissionMode: only profiles whose end-to-end
/// behavior MetaWork has admitted belong here.
pub const PermissionProfile = enum {
    approval_required,
    full_access,
};

/// User-facing approval choice, distinct from the Core execution profile.
pub const ApprovalMode = enum {
    manual,
    auto_review,
    full_access,

    /// The mode new Tasks start in on a first install, before anyone chose
    /// one (requirements §5.5).
    pub const first_install: ApprovalMode = .auto_review;

    pub fn profile(self: ApprovalMode) PermissionProfile {
        return if (self == .full_access) .full_access else .approval_required;
    }

    pub fn fromFacts(profile_value: PermissionProfile, reviewed: bool) ApprovalMode {
        return if (profile_value == .full_access) .full_access else if (reviewed) .auto_review else .manual;
    }
};

/// Whether somebody is expected to be there to answer an approval request.
///
/// It means two different things on the two records that carry it:
/// - On a Run (`RunRecord.permission_interaction`): `noninteractive` is a
///   scheduled occurrence's Run, which nobody may be watching. Its approval
///   waits are bounded (two hours, or until its plan is due again) and end
///   unanswered; its prompt says so. Every Run the user starts is
///   `interactive`, also in a Task a schedule created.
/// - On a Task (`DurableTaskRecord.permission_interaction`): `noninteractive`
///   only says that a schedule created the Task. It no longer says whether
///   anyone is there: read the active Run's value for that. It still keeps
///   what a scheduled Task cannot do (change approval mode, take a
///   message hand-off). Immutable for the Task's lifetime.
pub const PermissionInteraction = enum {
    interactive,
    noninteractive,
};

pub const ToolState = enum { running, completed, failed };

/// The kinds of tool a step is shown and counted as.
pub const ToolKind = enum { read, write, edit, glob, grep, bash, bash_output, kill_shell, web_search, web_fetch, view_image, generate_image, generate_video, generate_audio, deliver_file, skill, manage_mcp, scheduled_tasks, memory, knowledge, mcp, other };

pub const RunPhase = enum {
    queued,
    running,
    waiting_ui,
    stopping,
    completed,
    stopped,
    cancelled,
    interrupted,
    failed,
};

/// Mutable Run lifecycle before the write-once terminal publication. Terminal
/// phases are derived exclusively from `ProductTerminalFacts` and therefore
/// cannot be stored here.
pub const ActiveRunPhase = enum {
    queued,
    running,
    waiting_ui,
    stopping,
};

pub const RunOutcome = enum {
    completed,
    stopped,
    cancelled,
    interrupted,
    failed,
    dependency_contract_failure,
};

pub const CompactPhase = enum(u8) {
    queued,
    compacting,
    stopping,
    compacted,
    no_change,
    degraded,
    aborted,
    interrupted,
    failed,
};

pub const CompactCause = enum {
    user_cancel,
    account_logout,
    session_close,
    app_shutdown,
    resource_limit,
    agent_failure,
    dependency_contract_failure,
};

pub const CompactTerminationDispatch = enum {
    queued_aborted,
    requested,
    already_requested,
    already_terminal,
    session_closing,
};

pub const ActiveOperation = task_attachment.ActiveOperation;

/// Task-owned durable product cause.
pub const RunCause = enum {
    user_cancel,
    approval_mode_change,
    /// The person signed out of the Metask login the Run used.
    account_logout,
    edit_and_rerun,
    timeout,
    session_close,
    app_shutdown,
    event_pipeline_failure,
    event_payload_too_large,
    queue_capacity_failure,
    ui_pipeline_failure,
    permission_required,
    agent_failure,
    provider_failure,
    tool_failure,
    /// AgentCore's environment-fault breaker ended the Run: tool results it
    /// classed as faults retrying cannot fix reached its limit.
    environment_unavailable,
    image_input_unsupported,
    stale_catalog,
    skill_not_found,
    invalid_skill_arguments,
    skill_policy_violation,
    skill_unavailable,
    conversation_too_large,
    checkpoint_item_too_large,
    admission_budget_unknown,
    max_turns,
    resource_limit,
    dependency_contract_failure,
};

pub const TaskLifecycle = enum { open, closing };
pub const ContinuationUnavailableReason = task_recovery.UnavailableReason;
pub const ContinuationCapability = task_recovery.Capability;
pub const CloseCompletion = task_attachment.CloseCompletion;

pub const TrackedText = struct {
    list: std.ArrayList(u8) = .empty,
    /// Bytes before this offset are final sanitized output. Bytes at and after
    /// it are the only suffix that can still become a cross-chunk credential.
    committed_len: usize = 0,
};

pub const AssistantOutputKind = enum { final, partial };

pub const ContextPressureSeverity = enum { warning, critical };

pub const ContextPressureObservation = struct {
    source_run_id: u64,
    current_tokens: u64,
    warning_threshold: u64,
    auto_compact_threshold: u64,
    blocking_limit: u64,
    severity: ContextPressureSeverity,
};

/// How much of its model's window the Conversation takes up: read when an
/// operation ends, moved by what Core reports in between.
pub const ContextUsageObservation = struct {
    tokens: agent.ContextUsage,
    /// An operation Core took ended after this was read. The reading that
    /// ends with it replaces this one; without one, this one is dropped.
    outdated: bool = false,
};

/// A size Core measured the Conversation at, and the model whose window it is
/// a part of.
pub const ContextReading = struct {
    model: models_contract.ModelRef,
    tokens: agent.ContextUsage,
};

/// Runtime-only facts for the currently attached Conversation. They survive
/// across Runs that reuse the same Session, but never cross attachment or
/// process boundaries and are not part of Task history persistence: the size
/// alone is also kept with each checkpoint, which a restored Session starts
/// from.
pub const ConversationObservation = struct {
    usage: ?ContextUsageObservation = null,
    pressure: ?ContextPressureObservation = null,

    /// A reading Core took of the idle Session. Core warns of pressure and
    /// never says it has passed: a reading below the size it warns from does.
    pub fn read(self: *ConversationObservation, tokens: agent.ContextUsage) void {
        self.usage = if (tokens.window_tokens == 0) null else .{ .tokens = tokens };
        if (self.pressure) |pressure| if (tokens.used_tokens < pressure.warning_threshold) {
            self.pressure = null;
        };
    }

    /// The Conversation was cut back or its model replaced: nothing said of
    /// its size holds any more.
    pub fn forgetSize(self: *ConversationObservation) void {
        self.usage = null;
        self.pressure = null;
    }

    pub fn operationEnded(self: *ConversationObservation) void {
        if (self.usage) |*usage| usage.outdated = true;
    }

    /// Core reported the size while a Run is under way.
    fn move(self: *ConversationObservation, used_tokens: u64) void {
        if (self.usage) |*usage| usage.tokens.used_tokens = used_tokens;
    }
};

pub const RetryObservation = struct {
    attempt: ?u32 = null,
    max: ?u32 = null,
    delay_ms: ?u64 = null,
};

pub const RunActivity = union(enum) {
    queued,
    starting,
    /// Stable wire name for the coarse model-processing phase.
    waiting_model,
    /// Recent model activity within the current generating scope.
    thinking,
    writing_response,
    executing_tools: struct { in_flight: ?u32 = null },
    retrying_provider: RetryObservation,
    waiting_user,
    compacting_context,
    finalizing,
    stopping,
};

const ModelActivity = enum { none, thinking, writing };

/// What memory a Run carried (docs/product-architecture.md, 记忆存储). Only
/// what was put in the Run's system prompt is known, not what the model used.
pub const MemoryUse = union(enum) {
    /// Memory is off, or the Run is a scheduled one.
    off,
    applied: struct {
        /// Index lines the section listed for each scope.
        global: u32,
        project: u32,
        /// Notes the budget left out of the section.
        omitted: u32,
        /// The Session's profile was installed for this Run.
        reinstalled: bool,
    },
    unavailable: MemoryUnavailable,
};

pub const MemoryUnavailable = enum {
    /// The memory directory could not be read.
    store,
    /// Core would not take the section; the Run carries none.
    not_installed,
};

/// What memory a Run is to carry, as Control prepared it from the Memory
/// store at the turn's start. Task never reads memory files: it installs
/// the section, gives the tool and reports what the Run carried.
pub const MemoryPreparation = union(enum) {
    /// The user turned memory off.
    off,
    /// The memory directory could not be read: the Run carries none.
    unavailable,
    ready: struct {
        /// The whole `host:memory` section.
        section: []const u8,
        /// SHA-256 of `section`: what the Session's profile is compared by.
        key: [32]u8,
        global: u32,
        project: u32,
        omitted: u32,
        /// The project scope the Run's calls mean; null without a project.
        project_scope: ?MemoryProject,
    },
};

/// What a Run may search, as Control prepared it at the turn's start: the
/// whole `host:knowledge` section, and the search for what it lists. The Run
/// that carries the section owns this to its end. It lives in memory of its
/// own, since every Run has room for what one may own, those of history too.
pub const OwnedKnowledge = struct {
    section: []const u8,
    input: agent.search_knowledge.Input,
    release_fn: *const fn (*anyopaque) void,

    pub fn deinit(self: *OwnedKnowledge) void {
        self.release_fn(self.input.context);
    }
};

/// What a Session's profile carries besides the user's files, to compare:
/// `memory` is the memory section's key, `knowledge` that section's text.
pub fn sectionsKey(memory: ?[32]u8, knowledge: ?[]const u8) ?[32]u8 {
    const text = knowledge orelse return memory;
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    hash.update(&(memory orelse @as([32]u8, @splat(0))));
    hash.update(text);
    return hash.finalResult();
}

/// A Run's project scope: the Workspace it was filed under and the key of
/// that Workspace's canonical identity when the Run was prepared.
pub const MemoryProject = struct {
    workspace_id: u64,
    key: [16]u8,
};

/// First local processing failure with bounded, payload-free event details.
pub const EventRejection = struct {
    event: ?agent.CoreEventKind,
    failure: EventApplyError,
    observed_segment: ?struct { index: u32, turn: u32, group: u32, bytes: u64 = 0 },
    text_bytes: ?usize,
    input_adoption: ?struct { id: u64, sequence: u32, turn: u32 },
};

/// A bounded, redaction-safe permission decision summary. It contains no raw
/// arguments or response and may be attached to Run and UI occurrence history.
pub const PermissionSummary = struct {
    decision: agent.PermissionDecision,
    source: agent.PermissionDecisionSource,
    policy_generation: u64,
    used_session_rule: bool,
    callback_outcome: ?agent.PermissionCallbackOutcome,
    tool_namespace: agent.PermissionToolNamespace,
    request_id: [permission_summary_field_capacity]u8 = undefined,
    request_id_len: usize = 0,
    matched_rule_id: [permission_summary_field_capacity]u8 = undefined,
    matched_rule_id_len: usize = 0,
    tool_name: [permission_summary_field_capacity]u8 = undefined,
    tool_name_len: usize = 0,
    tool_binding: [permission_summary_field_capacity]u8 = undefined,
    tool_binding_len: usize = 0,
    canonical_arguments_digest: [permission_summary_field_capacity]u8 = undefined,
    canonical_arguments_digest_len: usize = 0,

    pub fn toolName(self: *const PermissionSummary) []const u8 {
        return self.tool_name[0..self.tool_name_len];
    }

    pub fn toolBinding(self: *const PermissionSummary) []const u8 {
        return self.tool_binding[0..self.tool_binding_len];
    }

    pub fn requestId(self: *const PermissionSummary) []const u8 {
        return self.request_id[0..self.request_id_len];
    }

    pub fn matchedRuleId(self: *const PermissionSummary) []const u8 {
        return self.matched_rule_id[0..self.matched_rule_id_len];
    }

    pub fn canonicalArgumentsDigest(self: *const PermissionSummary) []const u8 {
        return self.canonical_arguments_digest[0..self.canonical_arguments_digest_len];
    }
};

pub const FileReferencePositionView = struct {
    line: u32,
    column: u32,
};

pub const FileReferenceRangeView = struct {
    start: FileReferencePositionView,
    end: FileReferencePositionView,
};

pub const FileReferenceLocatorKind = enum { workspace_path, absolute_path, uri };

pub const PresentationAnchor = struct {
    after_output_count: u32,
    presentation_order: u64,
};

pub const FileReferenceView = struct {
    id: []u8,
    title: []u8,
    display_path: []u8,
    kind: []u8,
    locator_kind: FileReferenceLocatorKind,
    locator: []u8,
    range: ?FileReferenceRangeView = null,
};

pub const FileChangeObservation = enum {
    collecting,
    complete,
    incomplete,
};

pub const FileChangeKind = enum {
    created,
    modified,
    deleted,
    moved,
};

pub const FileChangeStatus = enum {
    applied,
    partial,
};

pub const FileChangeArtifact = struct {
    run_generation: u64,
    change_order: u64,
    digest: [std.crypto.hash.sha2.Sha256.digest_length]u8,
    byte_size: u64,
};

pub const FileChangeView = struct {
    /// One-way correlation key over Agent event id plus record index. Raw Tool
    /// and event ids never enter Product history.
    route_digest: [file_change_route_digest_bytes]u8,
    id: []u8,
    order: u64,
    kind: FileChangeKind,
    status: FileChangeStatus,
    display_path: []u8,
    from_display_path: ?[]u8 = null,
    before_bytes: u64,
    after_bytes: u64,
    artifact: ?FileChangeArtifact = null,
    diff_complete: bool,
    redacted: bool = false,
};

pub const thinking_block_limit = 256 * 1024;
pub const thinking_run_limit = 1024 * 1024;

pub const ThinkingBlock = struct {
    order: u64,
    after_output_count: u32,
    segment_index: ?u32 = null,
    started_at_ms: ?u64 = null,
    started_monotonic_ms: ?u64 = null,
    last_chunk_ms: ?u64 = null,
    elapsed_ms: ?u64 = null,
    text: TrackedText = .{},
    // Core withdraws original bytes, including credentials and omitted bytes.
    bytes: u64 = 0,
    redacted: bool = false,
    truncated: bool = false,

    pub fn visible(self: *const ThinkingBlock) []const u8 {
        return self.text.list.items[0..self.text.committed_len];
    }
};

pub const ToolView = struct {
    after_output_count: ?u32 = null,
    started_at_ms: ?u64 = null,
    /// One-way correlation key for Agent event correlation. The raw tool ID is
    /// never retained in product history.
    route_digest: [tool_route_digest_bytes]u8,
    id: []u8,
    order: u64,
    /// The name the model calls the tool by, as AgentCore reports it. For a
    /// connector's tool it is an alias, which only the model reads.
    name: []u8,
    /// The name the tool has at its MCP server. Null for any other tool, in
    /// history written before it was kept, and when the server's name could
    /// not be kept.
    mcp_tool_name: ?[]u8 = null,
    input: []u8,
    progress: []u8,
    content: []u8,
    state: ToolState,
    is_error: bool = false,
    elapsed_ms: u64 = 0,
    input_truncated: bool = false,
    progress_truncated: bool = false,
    content_truncated: bool = false,
    redacted: bool = false,
    file_refs: ?[]?FileReferenceView = null,
};

/// Whether an MCP server's own name for a tool can be kept and shown: text of
/// at most `max_mcp_tool_name_bytes`, not blank and without control bytes.
pub fn validMcpToolName(value: []const u8) bool {
    if (value.len == 0 or value.len > max_mcp_tool_name_bytes or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return std.mem.indexOfNone(u8, value, " ") != null;
}

/// The name an MCP server gives the tool of one call, held from the call's
/// permission facts until its Tool record exists.
pub const PendingMcpToolName = struct {
    route_digest: [tool_route_digest_bytes]u8,
    bytes: [max_mcp_tool_name_bytes]u8 = undefined,
    len: u16,
    redacted: bool = false,

    pub fn value(self: *PendingMcpToolName) []u8 {
        return self.bytes[0..self.len];
    }
};

pub const UsageView = struct {
    pub fn plus(self: UsageView, other: anytype) error{ProjectionCapacity}!UsageView {
        var value: UsageView = undefined;
        inline for (@typeInfo(UsageView).@"struct".fields) |field| {
            @field(value, field.name) = std.math.add(u64, @field(self, field.name), @field(other, field.name)) catch return error.ProjectionCapacity;
        }
        return value;
    }
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_input_tokens: u64 = 0,
    cache_creation_input_tokens: u64 = 0,
};

pub const TerminalPublication = enum(u8) { open, publishing, published };
pub const EventProjectionFailure = enum {
    consumer_rejected,
    dependency_contract_failure,
};
pub const AgentHandoffState = enum(u8) { queued, starting, running, finishing };

/// Whether a Run's input was handed to Core (#701): what a continue of the
/// turn rests on.
pub const CoreHandoff = enum(u8) {
    /// Not known: not yet begun, or history saved before it said.
    unknown,
    /// The Agent began the Run, and Core has its input.
    handed,
    /// It ended without ever beginning: stopped before it began, a begin
    /// that failed, or an executor that did not take it.
    not_handed,
};

pub const RunTerminationDispatch = enum {
    pending,
    requested,
    already_requested,
    already_finishing,
    already_terminal,
    stale_run,
    session_closing,
    /// The request never reached the Session, so nothing is known about what
    /// it would have done. Mapped one-to-one from
    /// `TerminationRequestResult.dependency_contract`; every reader groups it
    /// with the answers that mean the request did not take.
    dependency_contract,
};

pub const PendingInterruption = enum(u8) {
    none,
    user_cancel,
    timeout,
    session_close,
    app_shutdown,
    /// A Run stopped because an approval change crossed the Core profile
    /// boundary. Core still observes a user cancellation.
    approval_mode_change,
    /// A Run stopped because the person signed out of its Metask login.
    /// Core still observes a user cancellation.
    account_logout,
};

/// Owned safe observation, separate from the decision about the Run outcome.
pub const RunModelError = struct {
    pub const Source = models_contract.Source;
    detail: agent.ModelError,
    source: ?Source = null,
    host_redacted: bool = false,
    host_truncated: bool = false,
};

pub const RefusedInput = agent.ModelError.InputRefusal;

pub const TerminalPayload = struct {
    /// Applied by the main thread only when the terminal event drain completes.
    exclude_on_product_terminal: bool,
    phase: RunPhase,
    outcome: RunOutcome,
    cause: ?RunCause,
    session_disposition_at_completion: agent.SessionDisposition,
    diagnostic_len: usize = 0,
    diagnostic_truncated: bool = false,
    diagnostic_redacted: bool = false,
    model_error: ?*RunModelError = null,
    /// The breaker fault, kept only with cause `environment_unavailable`.
    environment_fault: ?agent.EnvironmentFault = null,
    event_delivery_lost: bool = false,
};

pub const CompactTerminalPayload = struct {
    /// Applied by the main thread only when it observes this terminal fact.
    exclude_on_product_terminal: bool,
    phase: CompactPhase,
    cause: ?CompactCause,
    before_context_tokens: u64,
    after_context_tokens: u64,
    usage: UsageView,
    session_disposition_at_completion: agent.SessionDisposition,
    diagnostic_len: usize = 0,
    diagnostic_truncated: bool = false,
    diagnostic_redacted: bool = false,
};

pub const RunInputRecord = union(enum) {
    /// The last request to the model service, sent again (#701): nothing
    /// the user wrote. `recovery_source_run_id` names the Run whose turn it
    /// takes up, and `task_policy.requestTurns` finds the words.
    retry,
    /// A round toward a goal: nothing the user wrote either. `run_id` names
    /// the Run of the message that set it.
    goal: struct { run_id: u64 },
    text: struct {
        value: []u8,
        quotes: []quote.Record = &.{},
        redacted: bool = false,
        goal_open: bool = false,
    },
    skill: struct {
        skill_id: []u8,
        catalog_revision: []u8,
        invocation_name: []u8,
        display_name: []u8,
        argument_values: [][]u8,
        quotes: []quote.Record = &.{},
        redacted: bool = false,
    },
    multimodal: struct {
        text: ?[]u8,
        attachments: []AttachmentRecord,
        /// The Skill the user selected for this message (#201), as executed.
        skill: ?SelectedSkillRecord = null,
        quotes: []quote.Record = &.{},
        redacted: bool = false,
        goal_open: bool = false,
    },

    /// Whether the goal this message set is still to be reached: after a
    /// restart it is there again, paused. Null where no goal can be.
    pub fn goalOpen(self: *RunInputRecord) ?*bool {
        return switch (self.*) {
            .text => |*text| &text.goal_open,
            .multimodal => |*media| &media.goal_open,
            .skill, .retry, .goal => null,
        };
    }

    /// What the message quotes. Nobody reads it as the user's own words:
    /// not a title, a search, a site the user wrote or an instruction.
    pub fn quoted(self: *const RunInputRecord) []const quote.Record {
        return switch (self.*) {
            .retry, .goal => &.{},
            inline else => |value| value.quotes,
        };
    }

    /// The words a title is made of: of a message that sets a goal, the goal.
    pub fn titleText(self: *const RunInputRecord) ?[]const u8 {
        return switch (self.*) {
            .text => |text| Goal.objectiveOf(text.value) orelse text.value,
            .multimodal => |media| {
                const text = media.text orelse return null;
                return if (media.skill == null) Goal.objectiveOf(text) orelse text else text;
            },
            .skill, .retry, .goal => null,
        };
    }

    /// Whether the user wrote it.
    pub fn isMessage(self: *const RunInputRecord) bool {
        return self.* != .retry and self.* != .goal;
    }
};

pub const SelectedSkillRecord = struct {
    skill_id: []u8,
    catalog_revision: []u8,
    invocation_name: []u8,
    display_name: []u8,
};

pub const MultimodalAttachment = struct {
    resource_id: u64 = 0,
    kind: AttachmentKind,
    format: ?AttachmentFormat,
    display_name: []const u8,
    bytes: []const u8,
    reference: []const u8 = &.{},
    size_bytes: ?u64 = null,
    source_format: ?AttachmentFormat = null,
    referenced: bool = false,
    original_name: ?[attachment_media_name_bytes]u8 = null,
    media: ?AttachmentMedia = null,
};

/// The Skill a multimodal message names (#201): the same exact selection a
/// Skill message makes, without arguments. The message text is the user's.
pub const SkillReference = struct {
    skill_id: []const u8,
    catalog_revision: []const u8,
    selection_revision: u64,
};

/// Borrowed command input. An accepted submission owns its slices separately.
pub const RunInput = union(enum) {
    /// Sends the last request to the model service again. Only a recovery
    /// command makes one (`input_queue.receiveRecovery`).
    retry,
    /// Works on toward this objective. Only a goal begins one (`goal.zig`).
    goal: []const u8,
    /// A message without quotes.
    text: []const u8,
    /// A message that quotes earlier text, or several merged into one turn
    /// of which at least one does. Each keeps its own quotes; they become one
    /// text only where Core takes it (`quote.render`).
    quoted: []const quote.Message,
    skill: struct {
        skill_id: []const u8,
        catalog_revision: []const u8,
        selection_revision: u64,
        argument_values: []const []const u8,
        /// Required, so nothing that rebuilds an input can drop them unseen.
        quotes: []const quote.Quote,
    },
    multimodal: struct {
        text: []const u8,
        attachments: []const MultimodalAttachment,
        skill: ?SkillReference = null,
        quotes: []const quote.Quote,
    },

    /// The exact Skill selection this input makes, if any.
    pub fn skillReference(self: RunInput) ?SkillReference {
        return switch (self) {
            .text, .quoted, .retry, .goal => null,
            .skill => |skill| .{
                .skill_id = skill.skill_id,
                .catalog_revision = skill.catalog_revision,
                .selection_revision = skill.selection_revision,
            },
            .multimodal => |media| media.skill,
        };
    }
};

pub const Submission = struct {
    presentation_order: ?u64 = null,
    operation_id: [64]u8 = @splat(0),
    operation_id_len: u8,
    received_at_unix_ms: ?u64 = null,
    anchor_run_id: ?u64 = null,
    after_output_count: u32 = 0,

    pub fn operationId(self: *const Submission) []const u8 {
        return self.operation_id[0..self.operation_id_len];
    }
};

/// One owned execution buffer; never serialized or reconstructed from history.
pub const SkillSelection = struct {
    policy_key: []const u8,
    argument_shape: [32]u8,
};

pub const OwnedRunInput = struct {
    input: RunInput,
    bytes: []u8,
    arguments: []([]const u8) = &.{},
    attachments: []MultimodalAttachment = &.{},
    messages: []quote.Message = &.{},
    quotes: []quote.Quote = &.{},
    skill_selection: ?SkillSelection = null,

    pub fn clone(allocator: std.mem.Allocator, input: RunInput, budget: usize) error{ OutOfMemory, ProjectionCapacity }!OwnedRunInput {
        return cloneSelected(allocator, input, budget, null);
    }

    pub fn cloneSelected(allocator: std.mem.Allocator, input: RunInput, budget: usize, selection: ?SkillSelection) error{ OutOfMemory, ProjectionCapacity }!OwnedRunInput {
        var length: usize = 0;
        const quoted: []const quote.Quote = switch (input) {
            .retry, .goal, .text, .quoted => &.{},
            inline .skill, .multimodal => |value| value.quotes,
        };
        var quote_count = quoted.len;
        for (quoted) |value| length = std.math.add(usize, length, value.text.len) catch return error.ProjectionCapacity;
        switch (input) {
            .retry => {},
            .text, .goal => |text| length = text.len,
            .quoted => |messages| for (messages) |message| {
                length = std.math.add(usize, length, message.text.len) catch return error.ProjectionCapacity;
                for (message.quotes) |value| length = std.math.add(usize, length, value.text.len) catch return error.ProjectionCapacity;
                quote_count += message.quotes.len;
            },
            .skill => |skill| {
                for ([_][]const u8{ skill.skill_id, skill.catalog_revision }) |value| length = std.math.add(usize, length, value.len) catch return error.ProjectionCapacity;
                for (skill.argument_values) |value| length = std.math.add(usize, length, value.len) catch return error.ProjectionCapacity;
            },
            .multimodal => |media| {
                length = std.math.add(usize, length, media.text.len) catch return error.ProjectionCapacity;
                for (media.attachments) |part| {
                    for ([_][]const u8{ part.display_name, part.bytes, part.reference }) |value|
                        length = std.math.add(usize, length, value.len) catch return error.ProjectionCapacity;
                }
                if (media.skill) |skill|
                    length = std.math.add(usize, length, std.math.add(usize, skill.skill_id.len, skill.catalog_revision.len) catch return error.ProjectionCapacity) catch return error.ProjectionCapacity;
            },
        }
        if (selection) |skill| length = std.math.add(usize, length, skill.policy_key.len) catch return error.ProjectionCapacity;
        if (length > budget) return error.ProjectionCapacity;
        const bytes = try allocator.alloc(u8, length);
        errdefer allocator.free(bytes);
        const arguments = try allocator.alloc([]const u8, if (input == .skill) input.skill.argument_values.len else 0);
        errdefer allocator.free(arguments);
        const attachments = try allocator.alloc(MultimodalAttachment, if (input == .multimodal) input.multimodal.attachments.len else 0);
        errdefer allocator.free(attachments);
        const messages = try allocator.alloc(quote.Message, if (input == .quoted) input.quoted.len else 0);
        errdefer allocator.free(messages);
        const quotes = try allocator.alloc(quote.Quote, quote_count);
        var offset: usize = 0;
        for (quotes[0..quoted.len], quoted) |*target, value| target.* = .{ .source = value.source, .text = copy(bytes, &offset, value.text) };
        const owned: RunInput = switch (input) {
            .retry => .retry,
            .goal => |objective| .{ .goal = copy(bytes, &offset, objective) },
            .text => |text| .{ .text = copy(bytes, &offset, text) },
            .quoted => |values| blk: {
                var next: usize = 0;
                for (messages, values) |*target, message| {
                    const text = copy(bytes, &offset, message.text);
                    const own = quotes[next..][0..message.quotes.len];
                    next += own.len;
                    for (own, message.quotes) |*kept, value| kept.* = .{ .source = value.source, .text = copy(bytes, &offset, value.text) };
                    target.* = .{ .text = text, .quotes = own };
                }
                break :blk .{ .quoted = messages };
            },
            .skill => |skill| blk: {
                const id = copy(bytes, &offset, skill.skill_id);
                const revision = copy(bytes, &offset, skill.catalog_revision);
                for (arguments, skill.argument_values) |*target, value| target.* = copy(bytes, &offset, value);
                break :blk .{ .skill = .{ .skill_id = id, .catalog_revision = revision, .selection_revision = skill.selection_revision, .argument_values = arguments, .quotes = quotes } };
            },
            .multimodal => |media| blk: {
                const text = copy(bytes, &offset, media.text);
                for (attachments, media.attachments) |*target, part| {
                    target.* = part;
                    target.display_name = copy(bytes, &offset, part.display_name);
                    target.bytes = copy(bytes, &offset, part.bytes);
                    target.reference = copy(bytes, &offset, part.reference);
                }
                const skill: ?SkillReference = if (media.skill) |value| .{
                    .skill_id = copy(bytes, &offset, value.skill_id),
                    .catalog_revision = copy(bytes, &offset, value.catalog_revision),
                    .selection_revision = value.selection_revision,
                } else null;
                break :blk .{ .multimodal = .{ .text = text, .attachments = attachments, .skill = skill, .quotes = quotes } };
            },
        };
        return .{
            .input = owned,
            .bytes = bytes,
            .arguments = arguments,
            .attachments = attachments,
            .messages = messages,
            .quotes = quotes,
            .skill_selection = if (selection) |skill| .{
                .policy_key = copy(bytes, &offset, skill.policy_key),
                .argument_shape = skill.argument_shape,
            } else null,
        };
    }

    fn copy(bytes: []u8, offset: *usize, value: []const u8) []const u8 {
        const result = bytes[offset.*..][0..value.len];
        @memcpy(result, value);
        offset.* += value.len;
        return result;
    }

    pub fn deinit(self: *OwnedRunInput, allocator: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.bytes);
        allocator.free(self.bytes);
        allocator.free(self.arguments);
        allocator.free(self.attachments);
        allocator.free(self.messages);
        allocator.free(self.quotes);
        self.* = undefined;
    }
};

/// What the user asked to be reached, round after round (`goal.zig`).
pub const Goal = struct {
    pub const max_rounds = 10;
    pub const max_objective_codepoints = 4000;
    const prefix = "/goal ";

    pub const State = enum {
        /// A turn goes on, or whether its end reached the goal is being asked.
        active,
        /// A video or an audio file is still being made.
        files,
        /// Something only the user can give is missing (`answer` says what).
        ask,
        /// The user declined a step and has said nothing since.
        declined,
        /// A turn did not end well or was not saved, or a message or the next
        /// round could not go out.
        unfinished,
        limit,
        /// Nobody could tell whether the goal is reached.
        unconfirmed,
        /// It cannot be reached, or the user called it off (`answer`).
        blocked,
        /// The user stopped, or the conversation went on elsewhere.
        paused,
        /// MetaWork ended meanwhile.
        restarted,
        done,

        /// It goes on by itself.
        pub fn works(self: State) bool {
            return self == .active or self == .files;
        }

        /// It waits for the user, and the list and a notification say so.
        pub fn needsUser(self: State) bool {
            return switch (self) {
                .ask, .declined, .limit, .unconfirmed, .blocked => true,
                .active, .files, .unfinished, .paused, .restarted, .done => false,
            };
        }

        /// What the user says next has it go on. After the others only
        /// "continue" does.
        pub fn hearsUser(self: State) bool {
            return switch (self) {
                .ask, .declined, .unfinished, .limit, .unconfirmed => true,
                .active, .files, .blocked, .paused, .restarted, .done => false,
            };
        }
    };

    /// Whether the goal is reached, in the model's words (`goal_check.zig`).
    pub const Answer = struct {
        /// As the model writes it.
        pub const Verdict = enum { DONE, CONTINUE, ASK, BLOCKED };
        pub const max_reason = 120;

        verdict: Verdict,
        reason_bytes: [max_reason * 4]u8,
        reason_len: usize,

        /// One line in the goal's language, without its full stop.
        pub fn reason(self: *const Answer) []const u8 {
            return self.reason_bytes[0..self.reason_len];
        }
    };

    /// A step the user declined. Later ones are greater.
    pub const Denial = struct {
        run_id: u64 = 0,
        request_id: u64 = 0,

        pub fn after(self: Denial, other: Denial) bool {
            return if (self.run_id == other.run_id) self.request_id > other.request_id else self.run_id > other.run_id;
        }
    };

    /// What a waiting message of the user's means to the goal.
    pub const Said = struct {
        /// The goal had stopped for the user's word when this was said.
        goes_on: bool = false,
        /// The newest step declined before it.
        heard: Denial = .{},
    };

    /// The question whether the goal is reached, asked of the turn
    /// `seen_run_id` names.
    pub const Check = struct {
        phase: enum { none, wanted, asking } = .none,
        /// Names one question, so a late answer never lands on another.
        serial: u64 = 0,
        unanswered: u8 = 0,
        /// The model the user had chosen when it was asked.
        model_revision: u64 = 0,
    };

    /// The Run of the message that set it.
    run_id: u64,
    /// As the user wrote it, until a credential in it is learned or let go.
    /// Shown and reviewed only from that Run's record.
    objective: []u8,
    state: State = .active,
    /// The user asked it to go no further once this turn is over.
    pausing: bool = false,
    /// Rounds that began since the user last said something.
    rounds: u8 = 0,
    /// The newest Run whose end was looked at.
    seen_run_id: u64,
    check: Check = .{},
    answer: ?Answer = null,
    /// The Run the last answer was about.
    answered_run_id: u64 = 0,
    heard: Denial = .{},
    /// The Run the user had stopped for a message of theirs.
    interrupted_run_id: u64 = 0,

    /// The objective a message's text names. The Renderer sends every way to
    /// write the command in this one form.
    pub fn objectiveOf(text: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, text, prefix)) return null;
        const objective = std.mem.trim(u8, text[prefix.len..], " \t\r\n");
        const length = std.unicode.utf8CountCodepoints(objective) catch return null;
        return if (length == 0 or length > max_objective_codepoints) null else objective;
    }

    pub fn setBy(input: RunInput) ?[]const u8 {
        return objectiveOf(switch (input) {
            .text => |text| text,
            .quoted => |messages| if (messages.len == 1) messages[0].text else return null,
            .multimodal => |media| if (media.skill == null) media.text else return null,
            .skill, .retry, .goal => return null,
        });
    }
};

pub const InputSubmission = struct {
    size_limit: ?InputSizeLimit = null,
    submission: Submission,
    input: RunInputRecord,
    payload: ?OwnedRunInput,
    retry_payload: ?OwnedRunInput = null,
    retried_as: ?Submission = null,
    /// Where the user asked this message to go. Every message waits for a
    /// Run of its own; only an explicit insert names the Run in flight, and
    /// that intent ends with that Run. Runtime-only.
    delivery: InputDelivery = .next_run,
    /// Why the insert this message last asked for could not take place in
    /// that Run, for the queue. Runtime-only.
    insert_notice: ?InsertNotice = null,
    /// An edited earlier message: the Conversation rewinds to before this
    /// Run's turn, and this submission's Run takes its place. The Run is
    /// named rather than its position, which a restore while this waits may
    /// correct. Set only by edit-and-rerun, which is why such a submission
    /// never joins a Run already in flight. Runtime-only.
    edited_run_id: ?u64 = null,
    state: enum { waiting, failed, cancelled, interrupted } = .waiting,
    /// Only the stable reason of a failed submission is written to history.
    reason: ?SendInputReason = null,
    blocking_task_id: ?u64 = null,
    /// A required preparation is attempted once for this accepted message.
    preparation_attempted: bool = false,
    /// Account's attempt epoch when this message began waiting to connect to
    /// Metask; it waits for that one attempt only. Runtime-only.
    metask_recovery_epoch: ?u64 = null,
    /// The wait last logged for this message, so each wait and each change
    /// of reason is logged once. Runtime-only.
    waiting_reason: ?InputWaitReason = null,
    /// The model intent revision a restore or rebind failed for while this
    /// message waited: the message does not ask for that restore again
    /// (PA §4.6, no implicit retry). Runtime-only.
    restore_failed_revision: ?u64 = null,
    /// A retry or a continuation the user asked for from an ended turn
    /// (#701): the Run it takes up, and how. Its Run records the source.
    /// Runtime-only.
    recovery: ?SubmittedRecovery = null,
    /// Runtime-only.
    goal: Goal.Said = .{},
};

/// Which continuation an ended turn takes (#701). `plain` sends an ordinary
/// message into a Conversation that still holds the turn; `note` starts a
/// Run that also carries Product's account of a turn the Conversation no
/// longer holds.
pub const RecoveryKind = enum { plain, note };

/// What the user pressed on an ended turn's card (#701): `retry` sends the
/// last request to the model service again and says nothing; `continue`
/// carries the message the user sees, in the interface's language.
pub const RecoveryRequest = union(enum) { retry, @"continue": []const u8 };

pub const SubmittedRecovery = struct {
    source_run_id: u64,
    /// Whether its Run carries the account of a turn the Conversation lost.
    with_note: bool,
};

/// Why an execution process that took a Run with it went, as the execution
/// link judged it when it noticed the loss (#701 P3).
pub const ExecutionLoss = enum { resource_exhaustion, unexpected };

/// The most tools that never reported a result one Run's history names
/// (`RunRecord.unfinished_tool_names`).
pub const max_unfinished_tool_names = 32;

/// Where a waiting message goes: a Run of its own, or the Run in flight the
/// user explicitly inserted it into.
pub const InputDelivery = union(enum) {
    next_run,
    current_run: u64,

    pub fn insertsInto(self: InputDelivery, run_id: u64) bool {
        return switch (self) {
            .next_run => false,
            .current_run => |id| id == run_id,
        };
    }
};

/// Why a waiting message cannot be inserted into the Run in flight now.
/// Task answers this once (`task_policy.insertBlocker`) for the command,
/// for its queue and for the view.
pub const InsertBlocker = enum {
    /// It already left the queue: it started, joined, failed, stopped or
    /// was withdrawn.
    not_waiting,
    /// An edited earlier message, which needs its own rewind.
    rewind,
    /// Core takes inserted input as text only.
    unsupported_input,
    no_run,
    skill_run,
    run_finishing,
    run_stopping,
    capacity_reached,
};

/// Why an insert the user asked for did not fit the Run it named. The
/// message stays in the queue for its own Run.
pub const InsertNotice = enum {
    combined_input_too_large,
    checkpoint_budget_required,
    resource_limit,
};

/// Why an accepted message has neither started a Run nor joined one yet.
/// Diagnostic only: no decision reads it.
pub const InputWaitReason = enum {
    /// A Run is in progress and the message needs a Run of its own or a free
    /// slot in it.
    run_active,
    /// The Run in progress cannot take another message at this moment.
    run_not_ready,
    run_stopping,
    /// The Run has ended and its terminal events are still settling.
    run_finishing,
    run_changed,
    /// Other work holds the Task, such as a worker or a continuation.
    task_busy,
    compacting,
    session_closing,
    /// Restoring the Session, including one this message started.
    session_recovering,
    approval_mode_change,
    model_selection_preparing,
    /// Task history cannot be written, or its last write has no known outcome.
    history_blocked,
    models_catalog_loading,
    catalog_loading,
    metask_authorization_recovering,
    /// Nobody knows yet whether the Task's directory is still there.
    workspace_checking,
};

// Fixed message metadata is charged to the shared projection budget. Its
// sixfold JSON allowance covers identities and adoption structure even when
// redaction leaves the safe text empty.
pub const additional_input_projection_bytes: usize = 224;

pub const AdditionalInputState = enum { pending, adopted, unadopted, unknown, transferred };

/// Safe history fields plus separately owned, runtime-only execution text.
pub const AdditionalInput = struct {
    id: u64,
    /// Reading position at submission, independent of Core adoption order.
    after_output_count: u32,
    operation_id: [64]u8 = @splat(0),
    operation_id_len: u8,
    text: []u8,
    quotes: []quote.Record = &.{},
    redacted: bool,
    sequence: ?u32 = null,
    adopted_turn: ?u32 = null,
    order: ?u64 = null,
    state: AdditionalInputState = .pending,
    transferred_to_run_id: ?u64 = null,
    /// The message as sent, `text` or `quoted`, owned for execution only;
    /// never serialized or reconstructed from history.
    raw_input: ?OwnedRunInput = null,
    /// The same, kept for one explicit resend after a mutation retired this
    /// batch. Runtime-only, charged to the shared resend budget, never
    /// serialized.
    retry_input: ?OwnedRunInput = null,
    retried_as: ?Submission = null,
    /// Cancellation belongs to this accepted input, not later sends in the Run.
    continuation_cancel_reason: ?SendInputReason = null,
    submission: ?Submission = null,

    pub fn operationId(self: *const AdditionalInput) []const u8 {
        return self.operation_id[0..self.operation_id_len];
    }
};

pub const SendInputReason = enum {
    session_releasing,
    session_capacity,
    session_close_failed,
    binding_changed,
    binding_unavailable,
    models_catalog_loading,
    models_catalog_failed,
    metask_authorization_required,
    /// Account is confirming a stored login or renewing an expired Metask
    /// token; a message waits for one attempt's outcome.
    metask_authorization_recovering,
    /// The attempt a message waited for failed and Account will try again, or
    /// no attempt can be judged now.
    metask_connection_unavailable,
    session_poisoned,
    checkpoint_unavailable,
    execution_rebind_required,
    task_unavailable,
    task_busy,
    workspace_unavailable,
    workspace_changed,
    workspace_removing,
    catalog_loading,
    catalog_unavailable,
    stale_catalog,
    skill_not_found,
    skill_unavailable,
    invalid_skill_arguments,
    missing_instruction,
    unsupported_input,
    unsupported_attachment,
    capacity_reached,
    shutting_down,
    run_changed,
    run_not_ready,
    run_stopping,
    too_late,
    invalid_input,
    resource_limit,
    checkpoint_budget_required,
    admission_failed,
    continuation_cancelled,
    approval_mode_change,
    /// Queued messages were written for a continuation an edit-and-rerun then
    /// took out of the Conversation. The text is handed back for an explicit
    /// resend rather than running after a rewind it did not expect.
    edit_and_rerun,
    /// The edited message named a Conversation position that had been
    /// summarized away before its Run could start. Nothing can bring that
    /// turn back, so the text comes back to the user instead.
    rewind_compacted,
    /// The rewind was refused for a reason that can only mean Product named
    /// the wrong position. Distinct from `rewind_compacted` on purpose: this
    /// one is a defect to report, not a limit to explain.
    rewind_position_rejected,
    /// The rewind itself failed at the Core boundary.
    rewind_failed,
    combined_input_too_large,
    checkpoint_failed,
    schedule_failed,
    /// The Run before this queued message ended without completing, so the
    /// message did not start on its own; its text is kept for one explicit
    /// resend. Runtime-only.
    previous_run_ended,
    /// The ended turn a recovery command named may not be continued now:
    /// a later turn, queued work, or the facts changed since it was offered.
    /// Runtime-only (#701).
    continue_unavailable,
    /// Another product continued the shared conversation before this message
    /// was sent. The text goes back into the input, to be read against what is
    /// there now. Runtime-only.
    conversation_moved_on,
    /// The edited message can no longer be replaced: something written elsewhere
    /// has its place or stands behind it, or it is not in the shared
    /// conversation. The text goes back into the input. Runtime-only.
    edit_continued_elsewhere,
    /// The shared conversation could not be opened or was in use. Runtime-only.
    shared_conversation_unavailable,
    /// The model, or the effort for it, that the user chose was not taken. The
    /// message is not sent with the one the Task has instead; its text goes back
    /// into the input. Runtime-only.
    model_not_changed,
    /// The same of an edit: the message it was to replace is as it was, and what
    /// is sent again replaces nothing. Runtime-only.
    edit_model_not_changed,
};

pub const SendInputResult = struct {
    task_id: u64,
    operation_id: [64]u8 = @splat(0),
    operation_id_len: u8,
    outcome: enum { started, submitted, rejected, unknown } = .rejected,
    run_id: ?u64 = null,
    input_id: ?u64 = null,
    sequence: ?u32 = null,
    reason: ?SendInputReason = null,

    pub fn operationId(self: *const SendInputResult) []const u8 {
        return self.operation_id[0..self.operation_id_len];
    }
};

pub const InputSizeLimit = struct { measured: u64, limit: u64 };

pub const InputAcceptance = struct {
    size_limit: ?InputSizeLimit = null,
    task_id: u64,
    operation_id: [64]u8 = @splat(0),
    operation_id_len: u8,
    outcome: enum { accepted, rejected } = .rejected,
    reason: ?SendInputReason = null,

    pub fn operationId(self: *const InputAcceptance) []const u8 {
        return self.operation_id[0..self.operation_id_len];
    }
};

pub const AttachmentKind = enum { image, file };
pub const AttachmentFormat = enum { png, jpeg, webp };
pub const attachment_media_name_bytes = 32;
/// History's own copy of the two derivative ceilings. The aggregate that
/// derives a thumbnail owns the real numbers; Product Control asserts at
/// compile time that these are the same, so a record is never accepted into
/// history describing something that aggregate could not have produced.
pub const attachment_media_max_thumbnail_bytes: u32 = 160 * 1024;
pub const attachment_media_max_thumbnail_side: u32 = 256;

/// Logical identity of the Product-owned bytes behind an accepted image: the
/// store names of the retained original and of the bounded derivative written
/// when the message was sent, plus the derivative's own facts. Unlike
/// `resource_id` this is persisted with the message, which is what lets a
/// restarted app still show and open what the user attached. It names nothing
/// outside the Product-private store: no user-visible path, no message body,
/// and no model-input preview.
pub const AttachmentMedia = struct {
    original_name: [attachment_media_name_bytes]u8,
    thumbnail_name: [attachment_media_name_bytes]u8,
    thumbnail_size_bytes: u32,
    thumbnail_width: u32,
    thumbnail_height: u32,

    /// Strict decode of a persisted identity. Only MetaWork writes these, so a
    /// shape it does not mint is a corrupt record rather than something to
    /// repair, round down or guess at.
    pub fn decode(
        original_name: []const u8,
        thumbnail_name: []const u8,
        thumbnail_size_bytes: u32,
        thumbnail_width: u32,
        thumbnail_height: u32,
    ) error{InvalidAttachmentMedia}!AttachmentMedia {
        if (thumbnail_size_bytes == 0 or thumbnail_size_bytes > attachment_media_max_thumbnail_bytes or
            thumbnail_width == 0 or thumbnail_height == 0 or
            @max(thumbnail_width, thumbnail_height) > attachment_media_max_thumbnail_side)
            return error.InvalidAttachmentMedia;
        return .{
            .original_name = try decodeMediaName(original_name),
            .thumbnail_name = try decodeMediaName(thumbnail_name),
            .thumbnail_size_bytes = thumbnail_size_bytes,
            .thumbnail_width = thumbnail_width,
            .thumbnail_height = thumbnail_height,
        };
    }
};

pub fn decodeMediaName(text: []const u8) error{InvalidAttachmentMedia}![attachment_media_name_bytes]u8 {
    if (text.len != attachment_media_name_bytes) return error.InvalidAttachmentMedia;
    var name: [attachment_media_name_bytes]u8 = undefined;
    for (text, &name) |byte, *target| {
        if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return error.InvalidAttachmentMedia;
        target.* = byte;
    }
    return name;
}
pub const AttachmentRecord = struct {
    /// Runtime-only ownership correlation with the attachment aggregate.
    resource_id: u64 = 0,
    kind: AttachmentKind,
    format: ?AttachmentFormat,
    display_name: []u8,
    size_bytes: u64,
    redacted: bool = false,
    referenced: bool = false,
    /// Retained original for records without image preview metadata.
    original_name: ?[attachment_media_name_bytes]u8 = null,
    /// Present when an accepted image has a stored thumbnail.
    media: ?AttachmentMedia = null,

    pub fn retainedOriginal(self: AttachmentRecord) ?[attachment_media_name_bytes]u8 {
        return self.original_name orelse if (self.media) |image| image.original_name else null;
    }
};

/// Immutable checkpoint description facts captured before executor handoff.
/// Workers must not recover them by traversing mutable Task durable history.
pub const CheckpointExportContext = struct {
    task_id: u64,
    binding_epoch: u64,
    terminal_kind: std.meta.Tag(checkpoint_record.Terminal),
    terminal_id: u64,
    last_run_id: u64,
    last_compact_id: u64,
    model: []const u8,
    /// What the Conversation is saved as is told also where no checkpoint can
    /// be stored.
    shared: bool = false,
};

pub const AutomaticTitleState = enum(u8) {
    none,
    /// Asked for; not yet handed to Product Control.
    pending,
    /// Product Control is requesting it.
    running,
    /// An answer, or none, waits to settle against the Task's title.
    ready,
    settled,
};

pub const AutomaticTitle = struct {
    state: std.atomic.Value(AutomaticTitleState) = .init(.none),
    /// The app is shutting down: no answer is wanted any more.
    cancel_requested: std.atomic.Value(bool) = .init(false),
    /// Which request Product Control runs while `state` is `running`.
    serial: u64 = 0,
    /// The Run was submitted: from here its title may be asked for.
    submitted: bool = false,
    provisional_applied: bool = false,
    user_overrode: bool = false,
    generated: bool = false,
    generated_redacted: bool = false,
    result_len: usize = 0,
    result: [automatic_title_result_capacity]u8 = undefined,
};

pub const CheckpointAnchor = enum {
    none,
    available,
    blob_missing,
    blob_mismatch,

    /// What a failed read of the blob says of it: null when it says nothing,
    /// because the blob could not be read just now.
    pub fn ofFailure(err: anyerror) ?CheckpointAnchor {
        return switch (err) {
            error.BlobMissing => .blob_missing,
            error.BlobMismatch => .blob_mismatch,
            else => null,
        };
    }
};

pub const CheckpointAttempt = enum {
    none,
    export_size_limit,
    export_failed,
    describe_failed,
    cancelled,
    resource_limit,
    io_failed,
    outcome_unknown,
    dependency_contract,
};

pub const CheckpointPostprocessState = enum(u8) {
    none,
    exporting,
    failure_ready,
    candidate_ready,
    settled,
};

pub const SharedCopyReading = struct {
    /// Owned, and apart: every Run in memory has room for a candidate.
    content_id: []u8,
    count: u64,

    /// Null for a copy that holds nothing yet, or that cannot be named, and
    /// without memory for it: the copy is then only read again.
    pub fn from(allocator: std.mem.Allocator, content_id: ?[]const u8, count: u64) ?SharedCopyReading {
        const text = content_id orelse return null;
        if (!shared_session.validContentId(text) or std.mem.eql(u8, text, "none")) return null;
        return .{ .content_id = allocator.dupe(u8, text) catch return null, .count = count };
    }

    pub fn deinit(self: *SharedCopyReading, allocator: std.mem.Allocator) void {
        allocator.free(self.content_id);
        self.* = undefined;
    }
};

/// The version of the shared copy MetaWork wrote last, whose last message is
/// still to be read. Before that nothing says how much of the copy is
/// MetaWork's own (`task_policy.confirmSharedCopy`). It is dropped wherever the
/// Conversation goes back or is sorted anew: what is read then is of a
/// conversation there is no longer.
pub const SharedTail = struct {
    session_id: shared_session.SessionId,
    content_id: sharing.ContentId,
    count: u64,
    /// For the log.
    run_id: ?u64,
    /// What the binding said as this was taken down.
    before: ?Known,
    /// It is being read. One that took its place meanwhile is not.
    asked: bool = false,
    /// When the turn it is of had been saved, on the clock of
    /// `Task.shared_tail_unread_ms`. Null until the next pass.
    saved_ms: ?i64 = null,
    /// It waits for no quiet moment any more.
    now: bool = false,

    pub const Known = struct { content_id: sharing.ContentId, count: u64, tail_digest: ?[32]u8 };

    pub fn of(binding: *const shared_session.Binding, reading: *const SharedCopyReading, run_id: ?u64) ?SharedTail {
        return .{
            .session_id = binding.session_id,
            .content_id = sharing.ContentId.of(reading.content_id) orelse return null,
            .count = reading.count,
            .run_id = run_id,
            .before = if (binding.own) |own| .{
                .content_id = sharing.ContentId.of(own.content_id) orelse return null,
                .count = own.count,
                .tail_digest = own.tail_digest,
            } else null,
        };
    }
};

pub const CheckpointCandidate = struct {
    record: checkpoint_record.Record,
    /// The context at the export, for the Task to observe.
    context: ?agent.ContextUsage = null,
    /// The compact boundary at the export, for the Task to observe: a Run may
    /// have compacted by itself, which nothing else reports in time.
    compact_boundary: u64 = 0,
    /// The shared copy at the export, for the Task to take down.
    shared_copy: ?SharedCopyReading = null,
    /// It has all of that version, which is too large to be gone on with. Only
    /// that: every Run in memory has room for a candidate, and the Task takes
    /// the version down (`Task.large_copy`).
    copy_is_large: bool = false,
    metrics: struct {
        chunk_count: u64,
        export_duration_ns: i128,
    },

    pub fn deinit(self: *CheckpointCandidate, allocator: std.mem.Allocator) void {
        if (self.shared_copy) |*reading| reading.deinit(allocator);
        self.record.deinit(allocator);
        self.* = undefined;
    }
};

pub const CheckpointPostprocessPayload = union(enum) {
    /// Also of one that was not tried, for want of a place to store it.
    none,
    failure: CheckpointAttempt,
    candidate: CheckpointCandidate,
};

pub const CheckpointPostprocess = struct {
    state: std.atomic.Value(CheckpointPostprocessState) = .init(.none),
    cancelled: std.atomic.Value(bool) = .init(false),
    payload: CheckpointPostprocessPayload = .none,
    /// Where there is no candidate: the shared copy all the same. A candidate has
    /// its own.
    shared_copy: ?SharedCopyReading = null,
    /// Later than the immutable execution terminal; published with readiness.
    session_disposition: ?agent.SessionDisposition = null,
    binding_epoch: u64 = 0,
    lease: ?worker_lease.WorkerLease = null,
    /// The candidate was observed, and is kept until the history writer is
    /// done with another write.
    awaiting_writer: bool = false,
};

/// Whether this durable Product operation is present in the recoverable
/// AgentCore Conversation represented by the latest committed checkpoint.
pub const ConversationCoverage = enum {
    /// The live attachment may still advance a checkpoint over this operation.
    pending,
    /// A committed checkpoint is known to contain this operation.
    covered,
    /// This operation remains visible in Product history but is not part of
    /// the Conversation restored from the latest committed checkpoint.
    excluded,
};

/// Ephemeral Run authority. The output context is Application-owned; it is
/// released only after the worker and canonical event stream are quiescent.
/// Candidate credential is also the Product projection scrub copy.
pub const OwnedImageExecution = struct {
    candidate: models_contract.OwnedMediaCandidate,
    transport: agent.CompletionTransport,
    output: agent.ImageGenerationOutput,
    output_owner: *anyopaque,
    release_output_fn: *const fn (*anyopaque) void,
    authorization: MediaCredentials = .{},

    pub fn enableCredentialRenewal(self: *OwnedImageExecution, allocator: std.mem.Allocator, io: std.Io, generation: u64) std.mem.Allocator.Error!void {
        try self.authorization.enable(allocator, io, self.candidate.input().bearer, generation);
    }

    pub fn input(self: *const OwnedImageExecution) agent.ImageGenerationRunInput {
        const candidate = self.candidate.input();
        return .{ .binding = .{
            .endpoint = candidate.endpoint,
            .source = candidate.selection.source_id,
            .model = candidate.selection.model_id,
            .credential = candidate.bearer,
            .credential_reader = self.authorization.reader(),
            .output = self.output,
        }, .transport = self.transport };
    }

    pub fn deinit(self: *OwnedImageExecution) void {
        self.release_output_fn(self.output_owner);
        self.authorization.deinit();
        self.candidate.deinit();
        self.* = undefined;
    }
};

pub const MediaCredentialGeneration = struct {
    source: *execution_credentials.Source,

    pub fn current(self: MediaCredentialGeneration) u64 {
        return self.source.currentGeneration();
    }

    pub fn deinit(self: *MediaCredentialGeneration) void {
        self.source.release();
        self.* = undefined;
    }
};

pub const MediaCredentials = struct {
    generation: u64 = 0,
    source: ?*execution_credentials.Source = null,
    versions: std.ArrayList([]u8) = .empty,

    pub fn enable(self: *MediaCredentials, allocator: std.mem.Allocator, io: std.Io, bearer: []const u8, generation: u64) std.mem.Allocator.Error!void {
        std.debug.assert(self.source == null and generation != 0);
        const source = try execution_credentials.Source.create(allocator, io, bearer);
        source.generation = generation;
        self.source = source;
        self.generation = generation;
    }

    /// Follows the generation of the credential the execution sends, which
    /// a renewal replaces, for a transport that reports its refusal.
    pub fn watchGeneration(self: *const MediaCredentials) ?MediaCredentialGeneration {
        const source = self.source orelse return null;
        return .{ .source = source.retain() };
    }

    pub fn reader(self: *const MediaCredentials) ?agent.ImageGenerationCredentialReader {
        return if (self.source) |source| .{ .context = source, .read_fn = readCredential } else null;
    }

    pub fn deinit(self: *MediaCredentials) void {
        if (self.source) |source| {
            for (self.versions.items) |value| {
                std.crypto.secureZero(u8, value);
                source.allocator.free(value);
            }
            self.versions.deinit(source.allocator);
            source.release();
        }
    }

    fn readCredential(context: *anyopaque, buffer: []u8) ?usize {
        const source: *execution_credentials.Source = @ptrCast(@alignCast(context));
        return (source.copyInto(buffer) catch return null).len;
    }
};

pub const OutputKind = agent.OutputKind;

/// One file that is an output of a Run, however it became one: a model's
/// presentation, a Host generation or the user's addition. A Run holds one
/// record per path.
pub const OutputRecord = struct {
    id: [16]u8,
    /// Owned projection bytes; a redacted locator is never usable or persisted.
    locator: []u8,
    /// What the file was, from its content, when it was last read. Null only
    /// for a delivery recorded before outputs had kinds.
    kind: ?OutputKind,
    /// Where it shows in the Run's reply. Null only for history recorded
    /// before outputs had places, which shows at the end of the reply.
    anchor: ?PresentationAnchor,
    /// The bytes as they were last read. Null only for media generated
    /// before every output was read.
    digest: ?Digest,
    redacted: bool = false,
    /// What it was called before a later Run first renamed it. A reply's text
    /// keeps the names its Run ended with.
    renamed: ?Renamed = null,
    /// It came once the Run had ended, so the reply does not know it.
    /// Runtime-only.
    after_reply: bool = false,

    pub const Digest = struct { size_bytes: u64, sha256: [32]u8 };
    /// `run_id` is the Run that renamed it. `from` is owned projection bytes;
    /// one a credential was taken out of names nothing.
    pub const Renamed = struct { from: []u8, run_id: u64, redacted: bool = false };

    /// What the output was called as a Run ended, as far as it is known: null
    /// where that is its present name.
    pub fn nameAsRunEnded(self: *const OutputRecord, run_id: u64) ?[]const u8 {
        const renamed = self.renamed orelse return null;
        if (renamed.redacted or run_id >= renamed.run_id or std.mem.eql(u8, renamed.from, self.locator)) return null;
        return renamed.from;
    }
};

/// A file an earlier Run delivered, as this Run left it after changing it
/// without showing it again. History holds it in this shape.
pub const UpdatedOutput = struct {
    /// The identity the conversation knows the file by, in lowercase hex.
    id: [32]u8,
    /// Null for every update of a Run recorded before contents were.
    content: ?Content,

    pub const Content = struct {
        size_bytes: u64,
        /// Lowercase hex.
        sha256: [64]u8,
    };

    pub fn of(id: [32]u8, content: OutputRecord.Digest) UpdatedOutput {
        return .{ .id = id, .content = .{ .size_bytes = content.size_bytes, .sha256 = std.fmt.bytesToHex(content.sha256, .lower) } };
    }

    pub fn digest(self: *const UpdatedOutput) ?OutputRecord.Digest {
        const content = self.content orelse return null;
        var result: OutputRecord.Digest = .{ .size_bytes = content.size_bytes, .sha256 = undefined };
        _ = std.fmt.hexToBytes(&result.sha256, &content.sha256) catch return null;
        return result;
    }
};

pub const OwnedFileReaders = struct {
    vision: ?agent.view_image.Input,
    /// The pictures GenerateImage sends, with or without a vision model.
    images: agent.view_image.Reader,
    office: agent.read_office.Input,
    original_name_fn: *const fn (*anyopaque, []const u8) ?[]const u8,
    release_fn: *const fn (*anyopaque) void,
    pub fn deinit(self: *OwnedFileReaders) void {
        self.release_fn(self.office.context);
    }
};

pub const OwnedFileDelivery = struct {
    input: agent.FileDeliveryInput,
    release_fn: *const fn (*anyopaque) void,
    /// The error behind the last failed inspection, for the owner's log
    /// record. The inspection result itself crosses the execution link and
    /// names only the kind of failure.
    last_error_fn: ?*const fn (*anyopaque) ?anyerror = null,
    /// Whether a file is at its path, asked without reading the file.
    stamp_fn: ?*const fn (*anyopaque, []const u8, *const std.atomic.Value(bool)) OutputStamp = null,
    /// Capabilities required together to follow a renamed output in a bounded
    /// background scan. Grouping them prevents a file source from supplying
    /// folder lookup without retain or file identity numbers.
    rename_search: ?RenameSearch = null,

    pub const Facts = @FieldType(agent.FileDeliveryInspection, "verified");

    pub const RenameSearch = struct {
        /// Retains the frozen source for a bounded background check. A retained
        /// copy may finish after its Run has released the original.
        retain_fn: *const fn (*anyopaque) void,
        /// The names of the files right in a folder, empty for the Workspace
        /// root, that have one of these sizes. Null when the folder was not looked
        /// through to the end. Allocated in the caller's arena.
        files_of_size_fn: *const fn (*anyopaque, std.mem.Allocator, []const u8, []const u64, *const std.atomic.Value(bool)) ?[]const []const u8,
        /// The number the disk has for the file an inspection of this capability
        /// found at a path, by the facts it gave. Null when none gave them there,
        /// when two different files did, and on a disk without numbers.
        inode_fn: *const fn (*anyopaque, []const u8, *const Facts) ?std.Io.File.INode,
    };

    pub const OutputStamp = union(enum) {
        /// The check at the end of a Run reads a file again only when these
        /// moved since the Run last read it.
        file: struct { size_bytes: u64, modified_ns: i96 },
        /// The Workspace is there and the file is not.
        gone,
        /// Nothing certain: in use, no permission, being written, its disk
        /// away, or the check cut short.
        unknown,
    };

    pub fn lastError(self: *const OwnedFileDelivery) ?anyerror {
        const read = self.last_error_fn orelse return null;
        return read(self.input.context);
    }

    pub fn deinit(self: *OwnedFileDelivery) void {
        self.release_fn(self.input.context);
        self.* = undefined;
    }
};

/// A Run's authority to have the gateway make a video or an audio file, as an
/// `OwnedImageExecution` is for an image.
pub const OwnedMediaJobExecution = struct {
    candidate: models_contract.OwnedMediaCandidate,
    transport: agent.CompletionTransport,
    output: agent.MediaJobOutput,
    release_output_fn: *const fn (*anyopaque) void,
    /// What the Run's callbacks saw of its jobs since it was last asked, one
    /// at a time and in order. Read with the output's context.
    take_note_fn: ?*const fn (*anyopaque) ?MediaJobNote = null,
    authorization: MediaCredentials = .{},

    pub fn input(self: *const OwnedMediaJobExecution) ?agent.MediaJobInput {
        const candidate = self.candidate.input();
        return .{
            .endpoint = candidate.endpoint,
            .source = candidate.selection.source_id,
            .model = candidate.selection.model_id,
            .lengths = if (candidate.video_lengths) |lengths| lengths.* else @splat(@splat(0)),
            .credential = self.authorization.reader() orelse return null,
            .transport = self.transport,
            .output = self.output,
        };
    }

    pub fn takeNote(self: *OwnedMediaJobExecution) ?MediaJobNote {
        const take = self.take_note_fn orelse return null;
        return take(self.output.context);
    }

    pub fn deinit(self: *OwnedMediaJobExecution) void {
        self.release_output_fn(self.output.context);
        self.authorization.deinit();
        self.candidate.deinit();
        self.* = undefined;
    }
};

/// A video or an audio file the gateway took from a Run and the Run has not
/// been given (task/media_jobs.zig).
pub const MediaJob = struct {
    kind: agent.MediaJobKind,
    /// Never logged, shown or told to a model.
    id: agent.MediaJobId,
    submitted_at_unix_ms: u64,
    /// Nothing will come of it any more.
    lost: bool = false,
    /// Runtime-only: its call left it to the Host while the Run goes on.
    left: bool = false,
    /// Runtime-only: the last look at it learned nothing.
    unanswered: bool = false,
    /// Runtime-only: the file the Run's own call saved, which is no output yet.
    saved: ?agent.MediaJobReceipt = null,
    /// Runtime-only: when it was last looked at, on the run clock, whether it
    /// is now, and the credential the gateway did not know it under.
    looked_at_ms: ?u64 = null,
    fetching: bool = false,
    /// An inspection failed; a newer background root check must decide
    /// whether this saved file waits or is truly lost.
    inspect_failure_after: ?u64 = null,
    workspace_missing: bool = false,
    refused_generation: ?u64 = null,
    /// Runtime-only: what the last look that failed got, as it was recorded.
    trouble: ?agent.MediaJobEvidence = null,
};

pub const MediaJobNote = union(enum) {
    submitted: MediaJob,
    /// Its file is in the Workspace. The receipt that makes it an output
    /// comes with the results of every call made beside this one, if the Run
    /// gets that far.
    saved: struct { id: agent.MediaJobId, file: agent.MediaJobReceipt },
    /// There will be no file; the Run was told.
    ended: agent.MediaJobId,
    /// Its call ended first, and makes no more requests about it.
    left: struct { id: agent.MediaJobId, unanswered: bool },
};

/// Worker control and the automatic title's state exist only while a Run owns
/// execution. History restoration deliberately never allocates this structure.
pub const RunExecution = struct {
    /// The Product runtime's: what the worker copies the Agent's terminal
    /// receipts with, and what the main loop frees them with.
    allocator: std.mem.Allocator = std.heap.page_allocator,
    run_control: agent.RunControl = undefined,
    checkpoint_export_context: CheckpointExportContext = undefined,
    automatic_title: AutomaticTitle = .{},
    /// Worker writes before terminal publication; the main loop consumes the
    /// bounded trusted tail before finalization, without borrowing Agent state.
    terminal_receipts: agent.TerminalReceipts = .{},
    tracked_outputs: []TrackedOutput = &.{},
    missing_outputs: MissingOutputs = .{},
};

/// The outputs whose files were gone from their paths when a Run ended, or
/// had another file in their place.
pub const MissingOutputs = struct {
    arena: ?std.heap.ArenaAllocator = null,
    items: []const Entry = &.{},
    settled_ids: []const [32]u8 = &.{},
    recovered_ids: []const [32]u8 = &.{},

    /// `now` is where the same file is; null for an output of that Run whose
    /// file is certainly nowhere it was looked for. Where another file took
    /// the path, only the records that mean the one that moved follow it:
    /// that Run's own, or those of the Runs before it.
    pub const Entry = struct { path: []const u8, now: ?[]const u8, of: enum { every_run, ended_run, earlier_runs } = .every_run };

    pub fn deinit(self: *MissingOutputs) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }
};

pub fn settledMissingIndex(ids: []const [32]u8, needle: [32]u8) ?usize {
    for (ids, 0..) |id, index| if (std.mem.eql(u8, id[0..], needle[0..])) return index;
    return null;
}

pub const TrackedOutput = struct {
    id: [32]u8,
    locator: []u8,
    /// This identity was absent after a complete rename search. Continue
    /// ordinary content observation and the original-path stamp.
    rename_settled: bool = false,
    /// What the file was as the Run began.
    before: ?OwnedFileDelivery.Facts = null,
    /// What the Run left in the file, once it changed it.
    after: ?OutputRecord.Digest = null,
};

pub const RunRecord = struct {
    // Stays charged to the pending-input pool until Core accepts the root or
    // the user resends/discards a budget-refused root. Never enters history.
    unsent_input: ?OwnedRunInput = null,
    resent_as: ?Submission = null,
    host_input_bytes: ?u64 = null,
    accepted_additional_bytes: u64 = 0,
    durable_budget: ?agent.SessionOpenOptions.DurableBudget = null,
    observed_budget: ?agent.control.DurableBudgetObservation = null,
    budget_status: ?agent.Status = null,
    budget_stop: ?agent.StopReason = null,
    execution: ?*RunExecution = null,
    /// Projection invalidation only; never persisted or supplied to AgentCore.
    projection_content_version: u64 = 1,
    /// What the last projection said of `task_policy.turnForgotten`; null
    /// before the first one. Never persisted.
    projected_forgotten: ?bool = null,
    /// The same of `task_policy.turnOutsideShared`.
    projected_outside_shared: ?bool = null,
    /// Advances whenever a Tool record of this Run is created or changes, so a
    /// paged read of the records can tell it is stale. Runtime-only.
    tool_revision: u64 = 0,
    process_state_revision: u64 = 0,
    thinking: std.ArrayList(ThinkingBlock) = .empty,
    thinking_open: bool = false,
    thinking_capacity: usize = 0,
    segment_index: ?u32 = null,
    in_flight: std.ArrayList([tool_route_digest_bytes]u8) = .empty,

    /// Never encoded in history or reconstructed from a checkpoint.
    image_execution: ?OwnedImageExecution = null,
    video_execution: ?OwnedMediaJobExecution = null,
    audio_execution: ?OwnedMediaJobExecution = null,
    file_readers: ?OwnedFileReaders = null,
    file_delivery: ?OwnedFileDelivery = null,
    knowledge: ?*OwnedKnowledge = null,
    updated_outputs: []const UpdatedOutput = &.{},
    media_jobs: std.ArrayList(MediaJob) = .empty,

    /// Runtime-only monotonic admission time. Never restored from history.
    admitted_at_ms: ?u64 = null,
    /// Durable elapsed time frozen from the monotonic Run clock when Product
    /// first exposes the Run as terminal. Active Runs derive their current
    /// elapsed time from `admitted_at_ms`; older history and unavailable
    /// clocks stay null rather than receiving a reconstructed duration.
    elapsed_ms: ?u64 = null,
    /// Durable wall-clock observation captured when Product accepts the Run
    /// input. Older history and unavailable clocks stay null rather than
    /// receiving a reconstructed time.
    submitted_at_unix_ms: ?u64 = null,
    /// Durable wall-clock observation captured exactly once when Product
    /// exposes the Run as terminal. Older history and unavailable clocks stay
    /// null rather than receiving a reconstructed time.
    finished_at_unix_ms: ?u64 = null,
    /// Runtime-only: the user instructions this Run's Session carried when it
    /// was prepared. Never persisted, so restored history reports null.
    instructions: ?product_instructions.InstructionsUse = null,
    /// Runtime-only and owned, a projected copy: the project instruction file
    /// that preparation opened, read or not. Null with no project source, or
    /// for a path longer than the Agent accepts, which is never shown cut.
    instructions_project_path: ?[]u8 = null,
    /// Runtime-only: what memory this Run carried when it was prepared.
    /// Never persisted, so restored history reports null.
    memory: ?MemoryUse = null,
    /// Runtime-only: the project scope this Run's ManageMemory calls mean,
    /// fixed when the Run was prepared. Null without memory or a project.
    memory_project: ?MemoryProject = null,
    id: u64,
    coverage: ConversationCoverage = .pending,
    /// The 1-based position of this Run's input in the Conversation, read
    /// from `describe` at the moment the input was submitted, in the numbering
    /// that only ever grows (`ConversationNumbering`). It is the only way back
    /// to this turn: the numbers count replies, tool results and runtime text,
    /// which Product history has no records for, so no arithmetic over `runs`
    /// can reproduce it. Changed only by a restore whose checkpoint does not
    /// hold this turn. Null for history written before migration 32 and for a
    /// Run whose submission could not read it.
    conversation_position: ?u64 = null,
    /// The Run whose rewind dropped this Run's turn from the Conversation.
    /// The turn stays in Product history, and the files and other effects it
    /// produced stay too; only the Conversation lost it. Read through
    /// `task_policy.runSuperseded`, which also knows when a supersession is
    /// not in force.
    superseded_by_run_id: ?u64 = null,
    /// The earlier Run whose ended turn this Run continues, when a recovery
    /// command started it (#701). Durable: a continuation that is lost in
    /// its own turn leads back through it to what the user asked for.
    recovery_source_run_id: ?u64 = null,
    /// Why the execution process that took this Run's turn went, recorded
    /// when the loss was noticed. Durable; null for every other ending. Main
    /// thread only: the loss can be noticed before or after the Run's own
    /// terminal arrives, and only `executionLoss` decides whether it is this
    /// Run's ending.
    execution_loss: ?ExecutionLoss = null,
    shared_copy: shared_session.RunCopy = .unknown,
    /// Worker writes before publishing terminal; readers require that publication.
    saved_copy: agent.control.SavedCopy = .none,
    /// Core compacted the Conversation by itself during this Run, once or
    /// more. Durable, so the reply still says so after a restart; false for
    /// history written before migration 38, which did not keep it.
    context_compacted: bool = false,
    /// Runtime-only, for the log: when Core last said it began compacting.
    compacting_since_ms: ?u64 = null,
    /// The route id of the Session this Run was prepared on, which a lost
    /// execution process names in its range. Runtime-only.
    route_id: ?u64 = null,
    /// Restored history only: this Run's tools that never reported a result,
    /// in the order they started. Nothing shows them; a recovery note tells
    /// each with what it was called to do and calls its result unknown (#720),
    /// and every save writes them back as they were read.
    unfinished_tools: []ToolView = &.{},
    /// The same, from history that kept only their names. Nothing adds to it.
    unfinished_tool_names: [][]u8 = &.{},
    generation: u64,
    execution_generation: u64,
    execution_protocol: Protocol,
    execution_model: []const u8,
    execution_model_owned: bool = false,
    permission_profile: PermissionProfile,
    /// `noninteractive`: this is a scheduled occurrence's Run, which nobody
    /// may be watching. See `PermissionInteraction`.
    permission_interaction: PermissionInteraction,
    /// The Task's approval mode when this Run was admitted. Runtime-only: a
    /// scheduled task the Run makes or changes is bounded by the narrower
    /// of it and the Task's mode now, so a mode the user widens while the
    /// Run waits on a card never widens what the card showed.
    start_approval_mode: ApprovalMode = .manual,
    input: RunInputRecord,
    submission: ?Submission = null,
    /// Actual safe history entries; active admission reserves the input capacity.
    additional_inputs: []?AdditionalInput = &.{},
    input_continuation_pending: bool = false,
    input_continuation_cancelled: bool = false,
    input_stop_requested: bool = false,
    input_continuation_attempted: bool = false,
    input_continuation_schedule_gate: bool = false,
    input_continuation_binding_epoch: u64 = 0,
    input_continuation_failure: ?SendInputReason = null,
    /// `agent.TerminalResult.background_commands`. Runtime-only.
    background_commands: agent.BackgroundCommands = .none,
    next_input_id: u64 = 1,
    /// Worker writes before publishing terminal; readers require that publication.
    completed_input_counts: ?agent.InputCounts = null,
    permission_verification: ?agent.PermissionVerification = null,
    previous_review_delegated: bool = false,
    prior_policy_request_id: ?u64 = null,
    assistant: TrackedText = .{},
    assistant_redacted: bool = false,
    /// Cumulative byte ends for each non-empty, closed commentary group in
    /// `assistant`. The backing storage is reserved with the Run; only the
    /// prefix through `commentary_count` is meaningful.
    commentary_ends: []u64,
    commentary_count: usize = 0,
    /// Host-only buffers for the currently open segment and a max-token
    /// continuation group. Only a closed commentary/final/partial group is
    /// appended to `assistant` and becomes durable.
    output_segment: TrackedText = .{},
    output_continued: TrackedText = .{},
    output_segment_open: bool = false,
    output_continued_group: ?u32 = null,
    output_segment_redacted: bool = false,
    output_continued_redacted: bool = false,
    output_segment_incomplete: bool = false,
    output_continued_incomplete: bool = false,
    /// Product classification over the sanitized canonical assistant text.
    /// Commentary boundaries partition bytes before `assistant_output_start`;
    /// the suffix is the final or partial answer.
    assistant_output_kind: ?AssistantOutputKind = null,
    assistant_output_start: ?usize = null,
    active_phase: ActiveRunPhase = .queued,
    tools: []?ToolView,
    /// Runtime-only, and released with the Run's other execution effects.
    pending_mcp_tool_names: std.ArrayList(PendingMcpToolName) = .empty,
    usage: UsageView = .{},
    /// Details enrich the Core retry phase; notices never establish a phase.
    retry_observation: RetryObservation = .{},
    /// Notices received, including those drained after worker publication.
    provider_retries: u32 = 0,
    permission_asks: u32 = 0,
    permission_auto_allowed: u32 = 0,
    /// Requests of an unattended Run that ended unanswered.
    permission_unanswered: u32 = 0,
    /// Latest monotonic Agent execution observation. These fields are
    /// runtime-only: an interrupted process never persists in-flight state.
    agent_phase: ?agent.RunStatePhase = null,
    agent_transition_seq: ?u64 = null,
    agent_turn: u32 = 0,
    agent_tool_calls: u32 = 0,
    agent_in_flight_tools: u32 = 0,
    agent_observation_degraded: bool = false,
    /// Distinct from diagnostics about optional context/retry details.
    core_activity_degraded: bool = false,
    model_activity: ModelActivity = .none,
    permission_provenance: ?PermissionSummary = null,
    /// Null is reserved for history written before typed File Changes existed.
    file_change_observation: ?FileChangeObservation = null,
    file_changes: []?FileChangeView = &.{},
    outputs: std.ArrayList(OutputRecord) = .empty,
    file_changes_known_loss: bool = false,
    pending_file_change_artifacts: u32 = 0,
    terminal_publication: std.atomic.Value(TerminalPublication) = .init(.open),
    terminal_payload: TerminalPayload = undefined,
    terminal_observed: bool = false,
    terminal_event_drain_marked: bool = false,
    event_stream_finalized: bool = false,
    event_projection_failure: ?EventProjectionFailure = null,
    /// Host failure is distinct from a bounded recording gap; the derived
    /// terminal outcome/cause uses the existing history contract.
    event_pipeline_failed: bool = false,
    first_event_rejection: ?EventRejection = null,
    event_rejection_reported: bool = false,
    terminal_diagnostic: []u8,
    /// Reserved before execution; publication only copies into this owned value.
    /// Restored history allocates it only when a model error is present.
    model_error_storage: ?*RunModelError = null,
    model_error_source: ?models_contract.Source = null,
    /// The model's, then the image's, the video's and the audio's, each empty
    /// when the Run has none.
    initial_credentials: [4][]const u8 = @splat(&.{}),
    /// Main-thread view of every version that may still reach this operation.
    /// Workers use initialRedactionSecrets and their owned request copies;
    /// mutable publication always crosses the main-thread sanitizer again.
    credential_views: std.ArrayList([]const u8) = .empty,
    next_activity_order: u64 = 1,
    agent_handoff: std.atomic.Value(AgentHandoffState) = .init(.queued),
    /// Set by the worker to `handed` once the Agent began the Run, before it
    /// publishes the Run as running, and to `not_handed` by a terminal that
    /// proves it never began; read on the main thread, saved with the Run.
    /// Never inferred from a phase or from Core's status code (#701).
    core_handoff: std.atomic.Value(CoreHandoff) = .init(.unknown),
    /// Main thread only: the handoff went out with a required history
    /// commit, or came from one.
    core_handoff_saved: bool = false,
    pending_termination: std.atomic.Value(PendingInterruption) = .init(.none),
    checkpoint: CheckpointPostprocess = .{},

    pub fn retryableBudgetRefusal(self: *const RunRecord) bool {
        const terminal = productTerminalFacts(self) orelse return false;
        return terminal.outcome == .failed and (terminal.cause == .admission_budget_unknown or terminal.cause == .conversation_too_large);
    }

    /// Why AgentCore took nothing of this Run's message in and sent nothing,
    /// when a message over the model's context window is why. The Conversation
    /// is as it was. One that grew over the window as a whole is not this: that
    /// request was sent, and its message is in the Conversation. Read from what
    /// history keeps, so it is the same after a restart.
    pub fn refusedInput(self: *const RunRecord) ?RefusedInput {
        const failure = (terminalPayload(self) orelse return null).model_error orelse return null;
        return failure.detail.inputRefusal();
    }

    pub fn processRevision(self: *const RunRecord) u64 {
        return self.tool_revision +% self.process_state_revision;
    }

    pub fn finishThinking(self: *RunRecord) bool {
        if (!self.thinking_open) return false;
        const block = &self.thinking.items[self.thinking.items.len - 1];
        if (block.last_chunk_ms) |end| if (block.started_monotonic_ms) |start| {
            block.elapsed_ms = end -| start;
        };
        // Never publish a possibly sensitive suffix that stopped mid-credential.
        if (block.text.committed_len != block.text.list.items.len) {
            const suffix = block.text.list.items[block.text.committed_len..];
            const marker_len = @min(3, suffix.len);
            @memset(suffix[0..marker_len], '*');
            block.text.committed_len += marker_len;
            block.text.list.shrinkRetainingCapacity(block.text.committed_len);
            block.redacted = true;
        }
        self.thinking_open = false;
        self.process_state_revision +%= 1;
        return true;
    }

    pub fn noteProcessBoundary(self: *RunRecord) void {
        if (!self.finishThinking()) return self.noteProcessGroupChange();
        self.noteProjectionChange();
    }

    pub fn noteProcessGroupChange(self: *RunRecord) void {
        self.process_state_revision +%= 1;
        self.noteProjectionChange();
    }

    /// Main-thread observable changes only. Zero is a permanent exhausted
    /// identity, never an ABA restart; the projection writer fails closed.
    pub fn noteProjectionChange(self: *RunRecord) void {
        if (self.projection_content_version != 0)
            self.projection_content_version = std.math.add(u64, self.projection_content_version, 1) catch 0;
    }

    /// Whether the Host fetches this job of the Run's: its call left it, or
    /// the Run ended without its file. Else its own call follows it.
    pub fn leftMediaJob(self: *const RunRecord, job: *const MediaJob) bool {
        return job.left or (self.event_stream_finalized and productTerminalFacts(self) != null);
    }

    pub fn initialRedactionSecrets(self: *const RunRecord) [4][]const u8 {
        return self.initial_credentials;
    }

    pub fn initialCredentialViews(self: *const RunRecord) []const []const u8 {
        var count = self.initial_credentials.len;
        while (count > 2 and self.initial_credentials[count - 1].len == 0) count -= 1;
        return self.initial_credentials[0..count];
    }

    pub fn redactionSecrets(self: *const RunRecord) []const []const u8 {
        return if (self.credential_views.items.len != 0) self.credential_views.items else self.initialCredentialViews();
    }

    pub fn provisionalRedacted(self: *const RunRecord) bool {
        return self.output_continued_redacted or self.output_segment_redacted;
    }

    /// Counts canonical output slots, including empty classified slots and
    /// redaction placeholders. Pending unframed text reserves its slot even
    /// while a credential-sensitive suffix is withheld.
    pub fn outputPartCount(self: *const RunRecord) u32 {
        const tail = self.assistant_output_kind != null or
            self.output_continued.list.items.len != 0 or
            self.output_segment.committed_len != 0 or self.provisionalRedacted() or
            (!self.output_segment_open and self.output_segment.list.items.len != 0);
        return @intCast(self.commentary_count + @intFromBool(tail));
    }
};

pub const CompactRecord = struct {
    log_started_ms: ?u64 = null,
    id: u64,
    coverage: ConversationCoverage = .pending,
    after_run_id: u64,
    agent_handoff: std.atomic.Value(AgentHandoffState) = .init(.queued),
    pending_interruption: std.atomic.Value(PendingInterruption) = .init(.none),
    terminal_publication: std.atomic.Value(TerminalPublication) = .init(.open),
    terminal_payload: CompactTerminalPayload = undefined,
    terminal_observed: bool = false,
    event_drain_marked: bool = false,
    event_stream_finalized: bool = false,
    terminal_diagnostic: []u8,
    redaction_secret: []const u8 = &.{},
    /// As `RunRecord.saved_copy`.
    saved_copy: agent.control.SavedCopy = .none,
    checkpoint_export_context: CheckpointExportContext = undefined,
    checkpoint: CheckpointPostprocess = .{},
};

pub const UiRecordKind = enum { permission };

pub const UiRecordState = enum {
    allowed_once,
    // Persisted history wire name remains `allowed_always`; the current product
    // choice exposed to users is `allow_session`.
    allowed_always,
    denied,
    denied_session,
    cancelled,
    /// Nobody answered: an unattended Run's wait reached its limit, or its
    /// plan was due again. AgentCore denied the step as one nobody could be
    /// asked about, and the Run went on. Never a person's decision, so
    /// `answered_by` is null.
    unanswered,
    /// The user inserted a message into the Run, and the model had not seen
    /// it yet: the step was dropped and the Run went on. Nobody decided
    /// about the step itself, so `answered_by` is null.
    skipped_for_input,
};

pub const UiRecord = struct {
    pub const PolicyBasis = enum {
        /// A remembered grant answered it (`grant_id`).
        grant,
        /// A hard limit denied it.
        hard_limit,
        /// A fetch of a host the user wrote in this Task.
        user_named_host,
    };
    pub const ReviewAuthority = struct { approval_revision: u64, policy_generation: u64 };
    pub const Review = task_attachment.PermissionReviewState.Audit;
    pub const ReviewOutcome = task_attachment.PermissionReviewState.Outcome;
    pub const ReviewCause = task_attachment.PermissionReviewState.Cause;
    request_id: u64,
    run_id: u64,
    order: u64 = 0,
    after_output_count: ?u32 = null,
    kind: UiRecordKind,
    log_namespace: ?agent.PermissionToolNamespace = null,
    state: UiRecordState,
    /// `policy`: MetaWork's own decision layer answered without a person,
    /// for the reason `policy_basis` names. Routine reads are answered
    /// without a record.
    answered_by: ?enum { user, reviewer, policy } = null,
    /// The Task grant this record created (a remembered user answer) or that
    /// answered it (`policy`). Null for answers that touch no grant.
    grant_id: ?u64 = null,
    /// Present exactly when `answered_by` is `policy`.
    policy_basis: ?PolicyBasis = null,
    review_authority: ?ReviewAuthority = null,
    review: ?Review = null,
    review_reason: [ui_record_detail_capacity]u8 = undefined,
    review_reason_len: usize = 0,
    agent_request_id: [permission_summary_field_capacity]u8 = undefined,
    agent_request_id_len: usize = 0,
    /// The call it asked about, by the identity that call's events carry. Not
    /// saved: `tool_order` says which it was from then on.
    tool_call: ?[tool_route_digest_bytes]u8 = null,
    /// The order of that call's own record, once it was reported.
    tool_order: ?u64 = null,
    permission: ?PermissionSummary = null,
    detail: [ui_record_detail_capacity]u8 = undefined,
    detail_len: usize = 0,
    item_count: u32 = 0,
    detail_truncated: bool = false,
    redacted: bool = false,

    /// The step did not run because someone or something said no: the
    /// user, the reviewer, or MetaWork's own policy (a hard limit or a
    /// remembered denial).
    pub fn isDenial(self: *const UiRecord) bool {
        return self.answered_by != null and (self.state == .denied or self.state == .denied_session);
    }

    /// The conversation shows a line of its own at this record, so the Run's
    /// process groups split there: a step that did not run, whoever denied
    /// it, a step nobody answered, or one an inserted message dropped.
    /// Steps that ran stay inside their group.
    pub fn splitsProcessGroup(self: *const UiRecord) bool {
        return self.isDenial() or self.state == .unanswered or self.state == .skipped_for_input;
    }

    pub fn detailSlice(self: *const UiRecord) []const u8 {
        return self.detail[0..self.detail_len];
    }

    pub fn reviewReason(self: *const UiRecord) ?[]const u8 {
        return if (self.review_reason_len == 0) null else self.review_reason[0..self.review_reason_len];
    }
};

/// Most remembered answers one Task keeps. When full the card stops offering
/// to remember, so a remembered answer is never silently dropped.
pub const permission_grant_capacity: usize = 64;
/// Longest grant key: a canonical arguments digest, or a normalized file path.
pub const permission_grant_key_capacity: usize = 4096;

/// A remembered answer that holds for one Task: MetaWork's replacement for
/// AgentCore's Session grants, which Core clears on every rule update and on
/// a mode switch. Matched only by Product's decision layer; Core only ever
/// receives allow_once or deny_once.
pub const PermissionGrant = struct {
    pub const Effect = enum { allow, deny };
    /// `exact_call`: the same tool with the same canonical arguments digest.
    /// `file_target`: the same tool changing the same file.
    /// `sensitive_read`: the same access (`access`) to the same path in a
    /// sensitive place, by any tool.
    /// `domain`: any fetch of the same host.
    pub const Kind = enum { exact_call, file_target, sensitive_read, domain };
    pub const Place = permission_decision.sensitive.Id;
    pub const Access = permission_decision.ReadAccess;

    id: u64,
    effect: Effect,
    kind: Kind,
    tool_namespace: agent.PermissionToolNamespace,
    tool_name: [permission_summary_field_capacity]u8 = undefined,
    tool_name_len: usize = 0,
    tool_binding: [permission_summary_field_capacity]u8 = undefined,
    tool_binding_len: usize = 0,
    /// Digest for `exact_call`; normalized path key for `file_target` and
    /// `sensitive_read`; host for `domain`.
    key: []u8,
    /// The sensitive place a `sensitive_read` is in; null for other kinds.
    place: ?Place = null,
    /// What a `sensitive_read` covers: reading the file, listing names under
    /// the root, or searching contents under it. Null for other kinds.
    access: ?Access = null,
    /// The answer that created it.
    run_id: u64,
    request_id: u64,

    pub fn toolName(self: *const PermissionGrant) []const u8 {
        return self.tool_name[0..self.tool_name_len];
    }

    pub fn toolBinding(self: *const PermissionGrant) []const u8 {
        return self.tool_binding[0..self.tool_binding_len];
    }

    /// Text a grant may hold and history restores unchanged: valid UTF-8
    /// within capacity, no control characters.
    pub fn storableText(value: []const u8, capacity: usize, allow_empty: bool) bool {
        if ((!allow_empty and value.len == 0) or value.len > capacity or !std.unicode.utf8ValidateSlice(value)) return false;
        for (value) |byte| if (byte < 0x20 or byte == 0x7f) return false;
        return true;
    }
};

/// The Task's remembered answers, deny and allow, in creation order.
pub const PermissionGrants = struct {
    items: std.ArrayList(PermissionGrant) = .empty,
    next_id: u64 = 1,

    pub fn full(self: *const PermissionGrants) bool {
        return self.items.items.len >= permission_grant_capacity;
    }

    pub fn find(self: *const PermissionGrants, id: u64) ?*const PermissionGrant {
        for (self.items.items) |*grant| if (grant.id == id) return grant;
        return null;
    }

    pub fn deinit(self: *PermissionGrants, allocator: std.mem.Allocator) void {
        for (self.items.items) |grant| allocator.free(grant.key);
        self.items.deinit(allocator);
        self.* = .{};
    }
};

/// Owned, secret-free intent for the next Run; independent of the installed
/// execution and every historical Run. Absence preserves an unknown legacy
/// source instead of inventing a binding from today's global default.
pub const ReasoningEffort = models_contract.ReasoningEffort;
pub const KeptReasoningEffort = models_contract.KeptReasoningEffort;

pub const ModelIntent = struct {
    source_id: []u8,
    model_id: []u8,
    revision: u64,

    pub fn valid(model: models_contract.ModelRef, revision: u64) bool {
        if (revision == 0 or !model.valid()) return false;
        for ([_][]const u8{ model.source_id, model.model_id }) |value| {
            for (value) |byte| if (std.ascii.isControl(byte)) return false;
        }
        return true;
    }

    pub fn init(allocator: std.mem.Allocator, model: models_contract.ModelRef, revision: u64) (std.mem.Allocator.Error || error{InvalidModelIntent})!ModelIntent {
        if (!valid(model, revision)) return error.InvalidModelIntent;
        const source_id = try allocator.dupe(u8, model.source_id);
        errdefer allocator.free(source_id);
        return .{ .source_id = source_id, .model_id = try allocator.dupe(u8, model.model_id), .revision = revision };
    }

    pub fn modelRef(self: *const ModelIntent) models_contract.ModelRef {
        return .{ .source_id = self.source_id, .model_id = self.model_id };
    }

    pub fn deinit(self: *ModelIntent, allocator: std.mem.Allocator) void {
        allocator.free(self.source_id);
        allocator.free(self.model_id);
        self.* = undefined;
    }
};

test "Task model intent owns independent bounded identity and revision" {
    var source = "source-one".*;
    var model = "model-one".*;
    var intent = try ModelIntent.init(std.testing.allocator, .{ .source_id = &source, .model_id = &model }, 3);
    defer intent.deinit(std.testing.allocator);
    source[0] = 'X';
    model[0] = 'X';
    try std.testing.expectEqualStrings("source-one", intent.modelRef().source_id);
    try std.testing.expectEqualStrings("model-one", intent.modelRef().model_id);
    try std.testing.expectEqual(@as(u64, 3), intent.revision);
    const Checks = struct {
        fn create(allocator: std.mem.Allocator) !void {
            var owned = try ModelIntent.init(allocator, .{ .source_id = "source", .model_id = "model" }, 1);
            defer owned.deinit(allocator);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Checks.create, .{});
}

/// Who started a separate Task. Only Control writes it, and it alone decides
/// which Task may read this one; what a message quotes says nothing of it.
pub const StartedBy = struct { task_id: u64, run_id: u64 };

/// A task's external source. The first identifier is the most recently
/// confirmed one; all other identifiers were observed for that same task.
pub const HandoffLink = struct {
    account: []const u8,
    ids: []const []const u8,
    preferred: bool,

    pub fn contains(self: HandoffLink, id: []const u8) bool {
        for (self.ids) |known| if (std.mem.eql(u8, known, id)) return true;
        return false;
    }

    pub fn valid(self: HandoffLink) bool {
        if (self.account.len != 64 or self.ids.len == 0 or self.ids.len > 256) return false;
        for (self.account) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return false;
        for (self.ids, 0..) |id, i| {
            if (id.len == 0 or id.len > 128 or std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
            for (id) |c| if (c < 0x21 or c > 0x7e) return false;
            for (self.ids[0..i]) |seen| if (std.mem.eql(u8, seen, id)) return false;
        }
        return true;
    }

    pub fn clone(self: HandoffLink, a: std.mem.Allocator) !HandoffLink {
        const account = try a.dupe(u8, self.account);
        errdefer a.free(account);
        const ids = try a.alloc([]const u8, self.ids.len);
        errdefer a.free(ids);
        for (self.ids, 0..) |id, i| {
            errdefer for (ids[0..i]) |owned| a.free(owned);
            ids[i] = try a.dupe(u8, id);
        }
        return .{ .account = account, .ids = ids, .preferred = self.preferred };
    }

    pub fn deinit(self: HandoffLink, a: std.mem.Allocator) void {
        for (self.ids) |id| a.free(id);
        a.free(self.ids);
        a.free(self.account);
    }
};

pub const DurableTaskRecord = struct {
    /// What a fresh Task's binding epoch is.
    ///
    /// Named because a Session now carries the epoch it was opened at, so the
    /// one place that opens a Session for a brand-new Task has to agree with
    /// the default below rather than repeat the literal.
    pub const initial_binding_epoch: u64 = 1;

    next_presentation_order: u64 = 1,

    id: u64,
    recent_order: u64,
    completion_seen_run_id: u64 = 0,
    execution_generation: u64,
    execution_protocol: Protocol,
    execution_model: []u8,
    model_intent: ?ModelIntent = null,
    /// What a person chose for the model of the next Run. It goes with that
    /// model: another model takes its own. Null as an earlier version left
    /// it, until a start fills it in; it counts as `unset`.
    reasoning_effort: ?KeptReasoningEffort = .unset,
    permission_profile: PermissionProfile,
    /// `noninteractive`: a schedule created this Task. Not whether anyone is
    /// there to answer; see `PermissionInteraction`.
    permission_interaction: PermissionInteraction,
    binding_epoch: u64 = initial_binding_epoch,
    approval_revision: u64 = 1,
    /// Most recent Run whose cross-profile selection was durably committed.
    last_live_profile_run_id: u64 = 0,
    /// Persisted current Task delegation; Run authority is captured separately.
    permission_review_delegated: bool = false,
    project_id: ?u64 = null,
    handoff: ?HandoffLink = null,
    /// Independent of subsequent unlink/relink. Scoped to the creating account.
    creation_receipt: ?[32]u8 = null,
    /// Another Task's turn that started this one; null where the user or a
    /// schedule did.
    started_by: ?StartedBy = null,
    workspace_id: u64,
    workspace_epoch: u64 = 1,
    workspace_root: []u8,
    title: []u8,
    title_redacted: bool = false,
    /// Whether the user gave the title in MetaWork, and not the model, the
    /// first message or another application. Null as an earlier version left
    /// it, which did not say.
    title_by_user: ?bool = false,
    archived: bool = false,
    /// The user pinned this Task. Kept while archived; navigation decides
    /// where an archived Task shows, not this fact.
    pinned: bool = false,
    runs: []?RunRecord,
    compacts: []?CompactRecord,
    /// The highest compact boundary this Task has observed, in the numbering
    /// of `RunRecord.conversation_position`: read with the message count
    /// whenever an input is submitted, and from every checkpoint. Positions at
    /// or below it were summarized away and can no longer be named, so it is
    /// what hides the edit entry. It rises until a restore sets it to where
    /// the restored Conversation begins, and because it lags a compaction
    /// until the next observation, the check the rewind itself makes is the
    /// authoritative one.
    compact_boundary: u64 = 0,
    next_run_generation: u64 = 0,
    ui_history: []?UiRecord,
    ui_history_count: usize = 0,
    ui_history_next: usize = 0,
    /// Remembered answers for this Task; deleted with it.
    permission_grants: PermissionGrants = .{},
    checkpoint: ?checkpoint_record.Record = null,
    checkpoint_anchor: CheckpointAnchor = .none,
    checkpoint_attempt: CheckpointAttempt = .none,
    /// The saved session this Task shares with other products.
    shared: shared_session.State = .none,
    /// What other products wrote into it, by where it belongs among the Runs.
    foreign_segments: std.ArrayList(shared_session.Segment) = .empty,
    pub fn takePresentationOrder(self: *DurableTaskRecord) error{ProjectionCapacity}!u64 {
        if (self.next_presentation_order == 0 or self.next_presentation_order == std.math.maxInt(u64)) return error.ProjectionCapacity;
        const order = self.next_presentation_order;
        self.next_presentation_order += 1;
        return order;
    }
};

pub const RuntimeAttachment = task_attachment.State;

pub const ApprovalFailureReason = @import("product_task_view_contract").ApprovalFailureReason;
pub const MessageIdentity = @import("product_task_view_contract").MessageIdentity;

pub const ApprovalRecoveryWait = union(enum) {
    session_close: u64,
};

pub const ApprovalChange = struct {
    revision: u64,
    target: ApprovalMode,
    phase: enum {
        waiting,
        baseline_export,
        baseline_commit,
        mutation_export,
        mode_commit,
        recovering,
        outcome_unknown,
    } = .waiting,
    baseline_confirmed: bool = false,
    live_run_id: ?u64 = null,
    correcting_mode: bool = false,
    recovery_attempt_id: ?u64 = null,
    recovery_wait: ?struct { binding_epoch: u64, reason: ApprovalRecoveryWait } = null,
    /// A shared Task's conversation was asked to be opened for it.
    shared_open_asked: bool = false,
    unknown_history: ?struct { token: [32]u8, mode_commit: bool } = null,
    candidate: ?checkpoint_record.Record = null,
    failure: ?ApprovalFailureReason = null,
    /// The step and error behind `failure`, kept while recovery runs.
    failure_cause: ?ApprovalFailureCause = null,
};

/// The step of an approval change that failed with an error, for its one
/// record.
pub const ApprovalFailureCause = struct {
    stage: enum { store_begin, mode_update, @"export", commit, verify, queue_checkpoint, queue_history, persist, prepare_commit, detach },
    err: anyerror,
};

pub const ApprovalResult = struct {
    revision: u64,
    outcome: @import("product_task_view_contract").ApprovalOutcome,
    reason: ?ApprovalFailureReason = null,
};

/// A Run's LoadPythonRuntime call that waits (office_request.zig).
pub const OfficeRequest = struct {
    call: agent.load_python_runtime.Waiting,
    /// What it waits for: not weighed against the component yet, a job that
    /// runs, or the user.
    state: enum { new, working, asks } = .new,
    /// The Task took its place in the list for it, and the user was told, as
    /// for an approval. Asking again after a job that ran is news again.
    ranked: bool = false,
    announced: bool = false,
};

pub const Task = struct {
    durable: DurableTaskRecord,
    runtime: RuntimeAttachment,
    /// Complete, negative rename searches in this application launch only.
    settled_missing_output_ids: std.ArrayList([32]u8) = .empty,
    /// One synchronous model-intent history overlay may own this Task at a time.
    model_intent_prepared: bool = false,
    /// Product Control has a model choice for this Task that waits for the
    /// history. Its messages wait for that.
    model_choice_waits: bool = false,
    /// Main-thread observation used to refresh action projections on worker wakes.
    observed_live_workers: bool = false,
    /// A bounded correlation receipt, never a deferred input.
    send_input_result: ?SendInputResult = null,
    input_submissions: std.ArrayList(InputSubmission) = .empty,
    conversation_observation: ConversationObservation = .{},
    /// Runtime-only first catalog binding; never persisted or used for recovery eligibility.
    initial_catalog_preparation: enum { uninitialized, loading, unavailable } = .uninitialized,
    /// Automatic creation can validate a personal selection before the Task has
    /// a workspace catalog. This version pair is only for first input acceptance.
    initial_personal_catalog: ?struct { revision: []u8, selection_revision: u64 } = null,
    /// One query ticket for the next Run, including a queued input or public
    /// run retry. No payload or lease is owned by this preparation marker.
    skill_preparation: ?struct { generation: u64, binding_epoch: u64 } = null,
    skills_unavailable: bool = false,
    approval_change: ?ApprovalChange = null,
    approval_result: ?ApprovalResult = null,
    verifying_run_id: ?u64 = null,
    /// One recovery step may retire its candidate plus the three finishRecovery
    /// records. Further checkpoint transitions wait for this batch to enqueue.
    pending_checkpoint_retirements: [4]?@FieldType(checkpoint_record.Record, "blob") = @splat(null),
    deletion: task_deletion.State = .idle,
    /// What this process has already announced to the user as a system
    /// notification. `null` until the first lifecycle observation, which
    /// seeds the marks from current facts and announces nothing: a Run that
    /// ended before launch is history, not news, so restoring it must never
    /// replay a banner. Deliberately runtime-only for the same reason — a
    /// completion is worth announcing when it happens or not at all.
    notification_marks: ?NotificationMarks = null,
    /// The approval request an unattended Run has been waiting on a person
    /// for, since when by the wall clock. Runtime-only: a restart interrupts
    /// the Run, so there is no wait to resume.
    unattended_wait: ?UnattendedWait = null,
    /// The unattended Run whose plan is due again: its waiting request, and
    /// any it raises later, end unanswered at once. Runtime-only.
    successor_due_run_id: u64 = 0,
    /// When the plan that created this Task is due again, as Control read
    /// it from Schedule on the last pass: an unattended wait ends then at
    /// the latest. Runtime-only, and only for display.
    plan_due_unix_ms: ?u64 = null,
    /// Original history frame of a Task restored by ignoring unknown fields.
    /// Such a Task is read-only and commits write this frame back unchanged.
    read_only_history: ?ReadOnlyHistory = null,
    /// The Office request of the Run under way.
    office_request: ?OfficeRequest = null,
    /// Where the user last said no to the Office download, and how many of
    /// the messages they had added to that Run the model had read.
    office_declined: ?struct { run_id: u64, input_adopted_count: u32 } = null,
    /// Runtime-only but for the mark on the message that set it
    /// (`RunInputRecord.goalOpen`).
    goal: ?Goal = null,
    /// Runtime-only, for the log: where the active Run's time goes.
    run_phases: run_phases.Meter = .{},
    /// The ManageScheduledTasks or SeparateTask request waiting on a card or
    /// the reviewer, and what Control worked out for it. Runtime-only.
    scheduled_tasks_call: ?ScheduledTasksCall = null,
    /// What the Task may do with the conversation it shares, and what is
    /// under way. Runtime-only: a restart looks again. Changed only by
    /// `Runtime.stepSharing`.
    sharing: sharing.State = .closed,
    /// Renaming, archiving and deleting what it shares (shared_changes.zig).
    shared_progress: sharing.manage.Progress = .{},
    /// How opening the shared conversation ended, until `sharing` is told.
    sharing_answer: ?sharing.Answer = null,
    /// When it is to be opened, by the clock of `sharing`.
    sharing_open_at_ms: ?i64 = null,
    /// Something other than a message needs the conversation open: an approval
    /// change, or a Session that was let go for another model.
    sharing_open_wanted: bool = false,
    /// The one call on its Session that is under way.
    sharing_job: ?*sharing_job.Job = null,
    /// The adoption is applied, and history has not confirmed it.
    sharing_commit_pending: bool = false,
    /// The history is not known to hold the id of its session. Only while the
    /// Task is new: one that was read from the history is named there.
    shared_id_unrecorded: bool = false,
    /// It was made to share its conversation, and shares nothing. Unlike
    /// `sharing_ended` that stays so whoever has read of it.
    gave_up_sharing: bool = false,
    /// What is still to be read of the shared copy, and whether some of it is
    /// being read, not whether it waits for that (control/shared_tail.zig).
    shared_tail: ?SharedTail = null,
    shared_tail_reading: bool = false,
    /// The last version MetaWork saved whose tail read failed. Runtime-only;
    /// cleared everywhere `shared_tail` is invalidated or confirmed.
    shared_unconfirmed: ?SharedTail = null,
    /// Since when a saved turn is there of which nothing was read, and when the
    /// reading under way began (`Runtime.shared_tail_ms`).
    shared_tail_unread_ms: ?i64 = null,
    shared_tail_began_ms: i64 = 0,
    /// The request that waits for a reading, or did, and since when.
    shared_tail_waited: ?struct { by: sharing.facts.RequestId, since_ms: i64 } = null,
    /// Up to where the shared copy was compacted in the version the binding
    /// names, once opening it has put what is there now into
    /// `durable.compact_boundary`. Until that is sorted, and the binding names
    /// it as well.
    shared_boundary_before: ?u64 = null,
    /// Who wrote the shared copy last, as far as it was seen.
    sharing_last_writer: sharing.adoption.Writer = .other,
    /// The conversation went on from the shared copy instead of the
    /// checkpoint, and the user is told so.
    sharing_from_copy: bool = false,
    /// What a view tells of it: Control's, made anew after each event and
    /// look. Null while nothing is known. Runtime-only.
    shared_shown: ?sharing.shown.Shown = null,
    /// Scheduled prompts that ended when the Session was let go; 0 once told.
    shared_wakeups_ended: u32 = 0,
    /// A message was not sent because somebody had just written. Told until it
    /// is dismissed or something is sent.
    shared_message_returned: bool = false,
    /// The same of an edit that can replace nothing any more.
    shared_edit_returned: bool = false,
    /// It shares nothing any more, and nobody asked for that: its session could
    /// not be made. Told until it is dismissed.
    sharing_ended: bool = false,
    /// The version of the shared copy that is too large to be gone on with and
    /// that the last checkpoint was exported with. Only this launch has seen
    /// that: after a start a checkpoint may be missing though the history names
    /// the version, or what others wrote may have come in since.
    large_copy: ?sharing.ContentId = null,
    /// AgentCore let go of that very version, and the history is to take that
    /// the Task leaves it. Until that is settled nothing opens or changes it.
    leaves_large_copy: bool = false,
    /// It shares nothing any more because of that. Told until it is dismissed.
    sharing_outgrown: bool = false,

    /// Its arguments wait for Control, which writes the card's
    /// presentation and the reviewer's Host facts from Schedule's own
    /// records (Product owns the plans; Task only shows them).
    pub const ScheduledTasksCall = struct {
        /// A SeparateTask request, whatever its arguments look like.
        separate: bool = false,
        run_id: u64,
        request_id: u64,
        arguments: ?[]u8 = null,
        presentation: ?[]u8 = null,
        review_facts: ?[]u8 = null,

        pub fn deinit(self: *ScheduledTasksCall, allocator: std.mem.Allocator) void {
            for ([_]?[]u8{ self.arguments, self.presentation, self.review_facts }) |entry| if (entry) |bytes| {
                std.crypto.secureZero(u8, bytes);
                allocator.free(bytes);
            };
            self.* = undefined;
        }

        pub fn matches(self: *const ScheduledTasksCall, run_id: u64, request_id: u64) bool {
            return self.run_id == run_id and self.request_id == request_id;
        }
    };

    pub const NotificationMarks = struct {
        /// Highest Run id already announced as having reached a terminal phase.
        terminal_run_id: u64 = 0,
        /// Pending UI request already announced as waiting for the user.
        approval_request_id: u64 = 0,
    };

    pub const ReadOnlyHistory = struct {
        recent_order: u64,
        payload: []u8,
    };

    pub const UnattendedWait = struct {
        run_id: u64,
        request_id: u64,
        since_unix_ms: u64,
        /// After a release that failed: not before this.
        retry_at_unix_ms: u64 = 0,
    };

    pub fn permissionReviewPhase(self: *const Task) task_attachment.PermissionReviewState.Phase {
        if (ApprovalMode.fromFacts(self.durable.permission_profile, self.durable.permission_review_delegated) != .auto_review) return .idle;
        if (self.runtime.pending_ui_request_id != 0) {
            if (findRunConst(self.durable.runs, self.runtime.active_run_id)) |run| {
                if (run.prior_policy_request_id == self.runtime.pending_ui_request_id) return .needs_user;
            }
        }
        return self.runtime.permission_review.phaseForRequest(self.runtime.active_run_id, self.runtime.pending_ui_request_id);
    }

    pub fn pendingApprovalOrder(self: *const Task, run_id: u64) ?u64 {
        if (self.runtime.active_run_id != run_id or self.runtime.pending_ui_request_id == 0 or
            self.runtime.pending_ui_order == 0 or self.permissionReviewPhase() == .reviewing)
            return null;
        return self.runtime.pending_ui_order;
    }
};

/// A prepared Run may already appear in a history candidate while acceptance
/// still owns its input. Publish only the execution's copy of that message.
pub fn submissionHasExecution(task: *const Task, operation_id: []const u8) bool {
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.submission) |submission| if (std.mem.eql(u8, operation_id, submission.operationId())) return true;
        for (run.additional_inputs) |additional| if (additional) |record| {
            if (std.mem.eql(u8, operation_id, record.operationId())) return true;
        };
    };
    return false;
}

pub const ProductTerminalFacts = struct {
    phase: RunPhase,
    outcome: RunOutcome,
    cause: ?RunCause,
    diagnostic_disposition: TerminalDiagnosticDisposition,
    session_disposition_at_completion: agent.SessionDisposition,
};

pub const TerminalDiagnosticDisposition = enum {
    absent,
    withheld,
};

pub const RunProjectionFacts = struct {
    phase: RunPhase,
    activity: ?RunActivity,
    terminal: ?ProductTerminalFacts,
};

pub fn runElapsedMs(run: *const RunRecord, now_ms: ?u64) ?u64 {
    if (runProjectionFacts(run).terminal != null) return run.elapsed_ms;
    return sampledRunElapsedMs(run, now_ms);
}

pub fn freezeRunElapsedMs(run: *RunRecord, now_ms: ?u64) void {
    if (run.elapsed_ms != null) return;
    run.elapsed_ms = sampledRunElapsedMs(run, now_ms);
}

fn sampledRunElapsedMs(run: *const RunRecord, now_ms: ?u64) ?u64 {
    const started = run.admitted_at_ms orelse return null;
    const now = now_ms orelse return null;
    if (now < started) return null;
    return now - started;
}

pub const CompactProjectionFacts = struct {
    phase: CompactPhase,
    terminal: ?*const CompactTerminalPayload,
};

/// Test-only handshake; the address can name a copied Run without adding a
/// field to every RunRecord or changing the production record size.
pub var terminal_read_test_probe: if (@import("builtin").is_test) struct {
    target_run_id: std.atomic.Value(u64) = .init(0),
    observed_address: std.atomic.Value(usize) = .init(0),
} else void = if (@import("builtin").is_test) .{} else {};

pub fn terminalPayload(run: *const RunRecord) ?*const TerminalPayload {
    while (true) switch (run.terminal_publication.load(.acquire)) {
        .open => return null,
        .publishing => {
            if (@import("builtin").is_test) {
                if (run.id == terminal_read_test_probe.target_run_id.load(.acquire))
                    terminal_read_test_probe.observed_address.store(@intFromPtr(run), .release);
            }
            std.atomic.spinLoopHint();
        },
        .published => return &run.terminal_payload,
    };
}

pub fn productTerminalPayload(run: *const RunRecord) ?*const TerminalPayload {
    if (!run.event_stream_finalized) return null;
    return terminalPayload(run);
}

/// Why the execution process that took this Run's turn went, when that is
/// how the Run ended: it ended `session_close`, and the loss of its Session's
/// process was recorded for it. Null for every other Run.
/// When a Run may carry why its execution process went (#701): it ended
/// interrupted because its Session closed. History's triggers, restore, the
/// projection and the Renderer's decoder all hold this one rule.
pub fn executionLossBelongsTo(outcome: RunOutcome, cause: ?RunCause) bool {
    return outcome == .interrupted and cause == .session_close;
}

pub fn executionLoss(run: *const RunRecord) ?ExecutionLoss {
    const terminal = productTerminalFacts(run) orelse return null;
    if (!executionLossBelongsTo(terminal.outcome, terminal.cause)) return null;
    return run.execution_loss;
}

pub fn productTerminalFacts(run: *const RunRecord) ?ProductTerminalFacts {
    const terminal = productTerminalPayload(run) orelse return null;
    const diagnostic_disposition: TerminalDiagnosticDisposition = if (terminal.diagnostic_len == 0 and
        !terminal.diagnostic_truncated and
        !terminal.diagnostic_redacted) .absent else .withheld;
    if (run.event_projection_failure == .dependency_contract_failure) return .{
        .phase = .failed,
        .outcome = .dependency_contract_failure,
        .cause = .dependency_contract_failure,
        .diagnostic_disposition = diagnostic_disposition,
        .session_disposition_at_completion = terminal.session_disposition_at_completion,
    };
    if (run.event_pipeline_failed) return .{
        .phase = .failed,
        .outcome = .failed,
        .cause = .event_pipeline_failure,
        .diagnostic_disposition = diagnostic_disposition,
        .session_disposition_at_completion = terminal.session_disposition_at_completion,
    };
    return .{
        .phase = terminal.phase,
        .outcome = terminal.outcome,
        .cause = terminal.cause,
        .diagnostic_disposition = diagnostic_disposition,
        .session_disposition_at_completion = terminal.session_disposition_at_completion,
    };
}

/// Called only after event drain and all file-change writes have settled.
/// Completion describes the observation stream, not whether the Run succeeded.
pub fn finalizedFileChangeObservation(run: *const RunRecord) FileChangeObservation {
    std.debug.assert(run.event_stream_finalized and run.pending_file_change_artifacts == 0);
    if (run.file_change_observation == .incomplete or run.file_changes_known_loss)
        return .incomplete;
    const terminal = productTerminalFacts(run).?;
    for (run.tools) |entry| {
        const tool = entry orelse continue;
        if (tool.state == .running) return .incomplete;
    }
    const intact = if (terminal.cause) |cause| switch (cause) {
        .provider_failure,
        .tool_failure,
        .environment_unavailable,
        .image_input_unsupported,
        .stale_catalog,
        .skill_not_found,
        .invalid_skill_arguments,
        .skill_policy_violation,
        .skill_unavailable,
        => true,
        .conversation_too_large, .checkpoint_item_too_large, .admission_budget_unknown, .max_turns => true,
        .resource_limit => terminal.phase == .stopped,
        .user_cancel,
        .approval_mode_change,
        .account_logout,
        .edit_and_rerun,
        .timeout,
        .session_close,
        .app_shutdown,
        .permission_required,
        .event_pipeline_failure,
        .event_payload_too_large,
        .queue_capacity_failure,
        .ui_pipeline_failure,
        .agent_failure,
        .dependency_contract_failure,
        => false,
    } else terminal.phase == .completed or terminal.phase == .stopped;
    return if (intact) .complete else .incomplete;
}

pub fn runProjectionFacts(run: *const RunRecord) RunProjectionFacts {
    if (productTerminalFacts(run)) |terminal| return .{
        .phase = terminal.phase,
        .activity = null,
        .terminal = terminal,
    };
    if (terminalPayload(run) != null) return .{
        .phase = .running,
        .activity = .finalizing,
        .terminal = null,
    };
    return switch (run.active_phase) {
        .queued => .{ .phase = .queued, .activity = .queued, .terminal = null },
        .running => .{ .phase = .running, .activity = runningActivity(run), .terminal = null },
        .waiting_ui => .{ .phase = .waiting_ui, .activity = .waiting_user, .terminal = null },
        .stopping => .{ .phase = .stopping, .activity = .stopping, .terminal = null },
    };
}

pub fn runPhase(run: *const RunRecord) RunPhase {
    return runProjectionFacts(run).phase;
}

pub fn currentActivity(run: *const RunRecord) ?RunActivity {
    return runProjectionFacts(run).activity;
}

fn runningActivity(run: *const RunRecord) RunActivity {
    // Check confidence before consulting retained validation history.
    if (run.core_activity_degraded) return modelActivity(run);
    const phase = run.agent_phase orelse
        return if (run.assistant_output_kind != null) .finalizing else .starting;
    return switch (phase) {
        .starting, .waiting => .starting,
        .generating => if (run.assistant_output_kind != null) .finalizing else modelActivity(run),
        .executing_tools => .{ .executing_tools = .{
            .in_flight = if (run.agent_in_flight_tools == 0) null else run.agent_in_flight_tools,
        } },
        .waiting_ui => .waiting_user,
        .retrying => .{ .retrying_provider = run.retry_observation },
        .compacting => .compacting_context,
        .finalizing, .completed, .failed, .aborted, .poisoned => .finalizing,
    };
}

fn modelActivity(run: *const RunRecord) RunActivity {
    return switch (run.model_activity) {
        .none => .waiting_model,
        .thinking => .thinking,
        .writing => .writing_response,
    };
}

fn observeModelActivity(run: *RunRecord, observation: ModelActivity) EventApplication {
    if (run.active_phase != .running or terminalPayload(run) != null or
        (!run.core_activity_degraded and run.agent_phase != .generating)) return .unchanged;
    const previous = currentActivity(run);
    run.model_activity = observation;
    return activityChange(run, previous);
}

fn activityChange(run: *const RunRecord, previous: ?RunActivity) EventApplication {
    return if (std.meta.eql(previous, currentActivity(run))) .unchanged else .{ .applied = .{ .durable_boundary = false } };
}

fn degradeCoreActivity(run: *RunRecord) EventApplication {
    const previous = currentActivity(run);
    run.agent_observation_degraded = true;
    run.core_activity_degraded = true;
    run.model_activity = .none;
    run.retry_observation = .{};
    // Keep the accepted identity/sequence/phase for all subsequent validation.
    return activityChange(run, previous);
}

fn checkCoreToolCount(run: *RunRecord) void {
    if (run.agent_phase == null or run.core_activity_degraded or
        run.event_projection_failure == .consumer_rejected) return;
    var running: usize = 0;
    for (run.tools) |entry| if (entry) |tool| {
        if (tool.state == .running) running += 1;
    };
    // Core emits the snapshot first. Compare only after the matching raw
    // start/result has updated its record, never at snapshot arrival.
    if (running != run.agent_in_flight_tools) _ = degradeCoreActivity(run);
}

pub fn setActivePhase(run: *RunRecord, phase: ActiveRunPhase) bool {
    if (run.terminal_publication.load(.acquire) != .open) return false;
    if (run.active_phase != phase) run.noteProjectionChange();
    if (phase != .running) run.model_activity = .none;
    run.active_phase = phase;
    return run.terminal_publication.load(.acquire) == .open;
}

pub fn compactTerminalPayload(
    compact: *const CompactRecord,
) ?*const CompactTerminalPayload {
    while (true) switch (compact.terminal_publication.load(.acquire)) {
        .open => return null,
        .publishing => std.atomic.spinLoopHint(),
        .published => return &compact.terminal_payload,
    };
}

pub fn activeCompactPhase(compact: *const CompactRecord) CompactPhase {
    if (compact.pending_interruption.load(.acquire) != .none) return .stopping;
    return switch (compact.agent_handoff.load(.acquire)) {
        .queued, .starting => .queued,
        .running, .finishing => .compacting,
    };
}

/// Compact terminal publication belongs to the worker. It becomes a Product
/// fact only after the main thread folds the terminal disposition and marks
/// the record observed in the same lifecycle reconciliation step.
pub fn compactProjectionFacts(compact: *const CompactRecord) CompactProjectionFacts {
    if (!compact.terminal_observed) return .{
        .phase = activeCompactPhase(compact),
        .terminal = null,
    };
    const terminal = compactTerminalPayload(compact) orelse unreachable;
    return .{
        .phase = terminal.phase,
        .terminal = terminal,
    };
}

pub fn isTerminalPhase(phase: RunPhase) bool {
    return switch (phase) {
        .queued, .running, .waiting_ui, .stopping => false,
        .completed, .stopped, .cancelled, .interrupted, .failed => true,
    };
}

pub fn isTerminalCompactPhase(phase: CompactPhase) bool {
    return switch (phase) {
        .queued, .compacting, .stopping => false,
        .compacted, .no_change, .degraded, .aborted, .interrupted, .failed => true,
    };
}

pub fn findRun(entries: []?RunRecord, run_id: u64) ?*RunRecord {
    if (run_id == 0) return null;
    for (entries) |*entry| if (entry.*) |*run| if (run.id == run_id) return run;
    return null;
}

pub fn findRunConst(entries: []const ?RunRecord, run_id: u64) ?*const RunRecord {
    if (run_id == 0) return null;
    for (entries) |*entry| if (entry.*) |*run| if (run.id == run_id) return run;
    return null;
}

pub fn findCompact(entries: []?CompactRecord, operation_id: u64) ?*CompactRecord {
    for (entries) |*entry| {
        const compact = &(entry.* orelse continue);
        if (compact.id == operation_id) return compact;
    }
    return null;
}

pub fn hasUnfinalizedTerminalEvents(task: *const Task) bool {
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        if (!run.event_stream_finalized and terminalPayload(run) != null) return true;
    }
    return false;
}

pub fn markTerminalRunsBeforeEventDrain(task: *Task) bool {
    var changed = false;
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        if (run.event_stream_finalized or run.terminal_event_drain_marked) continue;
        const terminal = terminalPayload(run) orelse continue;
        if (terminal.event_delivery_lost) _ = recordEventProjectionFailure(run);
        run.model_activity = .none;
        run.terminal_event_drain_marked = true;
        changed = true;
    }
    return changed;
}

/// Takes a Run out of the Conversation.
///
/// A Run that performed a rewind cannot leave the Conversation quietly while
/// its Session is still attached: Core has already dropped those turns, and
/// the history that is about to say they are back no longer describes the
/// live Conversation. Poisoning the attachment closes that Session, and the
/// next operation restores the committed checkpoint, which predates the
/// rewind. A Session that is already closing needs none of this: the restore
/// is what it will do anyway.
pub fn excludeRunFromConversation(task: *Task, run: *RunRecord) void {
    run.coverage = .excluded;
    for (task.durable.runs) |*entry| {
        const other = &(entry.* orelse continue);
        if (other.superseded_by_run_id != run.id) continue;
        if (task.runtime.attached()) |attached| attached.health = .session_poisoned;
        return;
    }
}

pub fn finalizeMarkedTerminalRunAfterEventDrain(
    task: *Task,
    run: *RunRecord,
    finished_at_ms: ?u64,
    finished_at_unix_ms: ?u64,
) bool {
    if (!run.terminal_event_drain_marked) return false;
    std.debug.assert(terminalPayload(run) != null);
    if (run.execution) |execution| if (!execution.terminal_receipts.isEmpty()) return false;
    run.terminal_event_drain_marked = false;
    if (run.output_segment_open or
        run.output_continued_group != null or
        run.output_segment.list.items.len != 0 or
        run.output_continued.list.items.len != 0)
    {
        run.output_segment_open = false;
        run.output_continued_group = null;
        clearTrackedText(&run.output_segment);
        clearTrackedText(&run.output_continued);
        run.output_segment_redacted = false;
        run.output_continued_redacted = false;
    }
    _ = run.finishThinking();
    freezeRunElapsedMs(run, finished_at_ms);
    if (terminalPayload(run).?.exclude_on_product_terminal and run.coverage == .pending)
        excludeRunFromConversation(task, run);
    run.noteProjectionChange();
    run.event_stream_finalized = true;
    if (run.finished_at_unix_ms == null)
        run.finished_at_unix_ms = if (finished_at_unix_ms) |value|
            if (value > 0 and value <= max_displayable_unix_ms) value else null
        else
            null;
    run.assistant.committed_len = run.assistant.list.items.len;
    if (run.assistant_output_start == null and run.commentary_count != 0) {
        std.debug.assert(run.commentary_ends.len >= run.commentary_count);
        run.commentary_ends[run.commentary_count - 1] =
            @intCast(run.assistant.committed_len);
    }
    if (run.file_change_observation == .collecting and
        run.pending_file_change_artifacts == 0)
    {
        run.file_change_observation = finalizedFileChangeObservation(run);
    }
    return true;
}

pub fn recordEventProjectionFailure(run: *RunRecord) bool {
    if (run.event_projection_failure != null) return false;
    run.noteProjectionChange();
    run.event_projection_failure = .consumer_rejected;
    return true;
}

pub fn recordEventPipelineFailure(run: *RunRecord) bool {
    if (run.event_pipeline_failed) return false;
    run.noteProjectionChange();
    run.event_pipeline_failed = true;
    _ = recordEventProjectionFailure(run);
    return true;
}

pub const EventProjectionError = std.mem.Allocator.Error || error{
    ProjectionCapacity,
    ToolCapacity,
    InvalidDeliveryReceipt,
};
pub const EventApplyError = EventProjectionError || error{
    NoSuchRun,
    InvalidInputRecord,
    InvalidUsage,
};

pub const TextProjectionResult = struct {
    truncated: bool,
    redacted: bool,
};

/// Callback-scoped access to the composition-owned bounded projection arena and
/// credential sanitizer. Task state owns event semantics; this capability only
/// performs memory mechanics and never retains Task, Run, or Agent values.
pub const EventProjection = struct {
    allocator: std.mem.Allocator,
    unix_ms: ?u64,
    now_ms: ?u64,
    free_text_fn: *const fn (*anyopaque, *TrackedText) void,
    context: *anyopaque,
    /// Makes the file a receipt names an output of the Run, at the place the
    /// Run has reached. Absent where nothing may become an output.
    admit_output_fn: ?*const fn (*anyopaque, *Task, *RunRecord, *const agent.OutputReceipt) EventProjectionError!void = null,
    max_assistant_message_bytes: usize,
    max_commentary_segments_per_run: usize,
    max_tool_field_bytes: usize,
    append_assistant_fn: *const fn (
        context: *anyopaque,
        target: *TrackedText,
        suffix: []const u8,
        max: usize,
        credential: []const u8,
    ) EventProjectionError!bool,
    append_group_fn: *const fn (
        context: *anyopaque,
        target: *TrackedText,
        first: []const u8,
        second: []const u8,
        max: usize,
        credential: []const u8,
    ) EventProjectionError!bool,
    replace_text_fn: *const fn (
        context: *anyopaque,
        target: *[]u8,
        value: []const u8,
        max: usize,
        credential: []const u8,
    ) EventProjectionError!TextProjectionResult,
    find_or_create_tool_fn: *const fn (
        context: *anyopaque,
        run: *RunRecord,
        id: []const u8,
        name: []const u8,
        input: []const u8,
    ) EventProjectionError!*ToolView,
    replace_file_references_fn: *const fn (
        context: *anyopaque,
        tool: *ToolView,
        envelope: *const agent.OwnedCoreEvent,
        credential: []const u8,
        task_id: u64,
        run_generation: u64,
    ) EventProjectionError!void,
    record_file_changes_fn: *const fn (
        context: *anyopaque,
        run: *RunRecord,
        envelope: *const agent.OwnedCoreEvent,
        task_id: u64,
        workspace_root: []const u8,
    ) bool,

    fn appendAssistant(
        self: EventProjection,
        target: *TrackedText,
        suffix: []const u8,
        credential: []const u8,
    ) EventProjectionError!bool {
        return self.append_assistant_fn(
            self.context,
            target,
            suffix,
            self.max_assistant_message_bytes,
            credential,
        );
    }

    /// Atomically appends an already-owned output group. The callback performs
    /// every fallible reserve before mutating `target`; Product state only
    /// clears the source buffers after this operation succeeds.
    fn appendGroup(
        self: EventProjection,
        target: *TrackedText,
        first: []const u8,
        second: []const u8,
        credential: []const u8,
    ) EventProjectionError!bool {
        return self.append_group_fn(
            self.context,
            target,
            first,
            second,
            self.max_assistant_message_bytes,
            credential,
        );
    }

    fn replaceText(
        self: EventProjection,
        target: *[]u8,
        value: []const u8,
        credential: []const u8,
    ) EventProjectionError!TextProjectionResult {
        return self.replace_text_fn(
            self.context,
            target,
            value,
            self.max_tool_field_bytes,
            credential,
        );
    }

    fn findOrCreateTool(
        self: EventProjection,
        run: *RunRecord,
        id: []const u8,
        name: []const u8,
        input: []const u8,
    ) EventProjectionError!*ToolView {
        return self.find_or_create_tool_fn(self.context, run, id, name, input);
    }

    fn replaceFileReferences(
        self: EventProjection,
        tool: *ToolView,
        envelope: *const agent.OwnedCoreEvent,
        credential: []const u8,
        task_id: u64,
        run_generation: u64,
    ) EventProjectionError!void {
        return self.replace_file_references_fn(
            self.context,
            tool,
            envelope,
            credential,
            task_id,
            run_generation,
        );
    }

    fn recordFileChanges(
        self: EventProjection,
        run: *RunRecord,
        envelope: *const agent.OwnedCoreEvent,
        task_id: u64,
        workspace_root: []const u8,
    ) bool {
        return self.record_file_changes_fn(
            self.context,
            run,
            envelope,
            task_id,
            workspace_root,
        );
    }
};

pub const EventApplication = union(enum) {
    unknown,
    late_terminal,
    unchanged,
    applied: struct {
        durable_boundary: bool,
    },
};

fn outputBytes(run: *const RunRecord) EventProjectionError!usize {
    var total = std.math.add(
        usize,
        run.assistant.list.items.len,
        run.output_continued.list.items.len,
    ) catch return error.ProjectionCapacity;
    total = std.math.add(
        usize,
        total,
        run.output_segment.list.items.len,
    ) catch return error.ProjectionCapacity;
    return total;
}

/// Finalizes only retained bytes. Capacity failures never become Core violations.
fn commitPendingOutput(projection: EventProjection, run: *RunRecord, kind: enum { commentary, partial }, continued_only: bool) EventProjectionError!void {
    defer {
        clearTrackedText(&run.output_continued);
        run.output_continued_group = null;
        run.output_continued_redacted = false;
        run.output_continued_incomplete = false;
        if (!continued_only) {
            clearTrackedText(&run.output_segment);
            run.output_segment_redacted = false;
            run.output_segment_incomplete = false;
        }
    }
    const first = run.output_continued.list.items;
    const second: []const u8 = if (continued_only) &.{} else run.output_segment.list.items;
    if (run.output_continued_incomplete or (!continued_only and run.output_segment_incomplete)) _ = recordEventProjectionFailure(run);
    if (first.len == 0 and second.len == 0) return;
    if (kind == .commentary and (run.commentary_count >= projection.max_commentary_segments_per_run or run.commentary_count >= run.commentary_ends.len)) {
        _ = recordEventProjectionFailure(run);
        return;
    }
    const start = run.assistant.committed_len;
    const redacted = projection.appendGroup(&run.assistant, first, second, run.initial_credentials[0]) catch |err| {
        _ = recordEventProjectionFailure(run);
        if (err == error.ProjectionCapacity) return;
        return err;
    };
    // The sanitizer examined the whole closed part. A held prefix cannot
    // continue into the next product part; no raw suffix crosses that boundary.
    run.assistant.committed_len = run.assistant.list.items.len;
    run.assistant_redacted = run.assistant_redacted or redacted or run.output_continued_redacted or (!continued_only and run.output_segment_redacted);
    switch (kind) {
        .commentary => {
            run.commentary_ends[run.commentary_count] = @intCast(run.assistant.committed_len);
            run.commentary_count += 1;
        },
        .partial => {
            run.assistant_output_start = start;
            run.assistant_output_kind = .partial;
        },
    }
}

pub fn finishRetainedOutput(run: *RunRecord, projection: EventProjection) EventProjectionError!void {
    if (!run.output_segment_open and run.output_segment.list.items.len != 0)
        try commitPendingOutput(projection, run, .commentary, false);
    if (run.output_continued.list.items.len != 0 or run.output_segment.list.items.len != 0)
        try commitPendingOutput(projection, run, .partial, false);
}

fn appendNewOutput(
    projection: EventProjection,
    run: *RunRecord,
    target: *TrackedText,
    suffix: []const u8,
) EventProjectionError!bool {
    const used = try outputBytes(run);
    if (used > projection.max_assistant_message_bytes or
        suffix.len > projection.max_assistant_message_bytes - used)
        return error.ProjectionCapacity;
    return projection.appendAssistant(target, suffix, run.initial_credentials[0]);
}

/// Product history retains an image-read receipt, while Core keeps the full
/// multimodal result for the model. This grants no file/preview authority.
fn imageReadSummary(name: []const u8, is_error: bool, content: []const u8) ?[]const u8 {
    if (is_error or !std.mem.eql(u8, name, "Read")) return null;
    var scratch: [2048]u8 = undefined;
    var memory = std.heap.FixedBufferAllocator.init(&scratch);
    const value = std.json.parseFromSliceLeaky(struct {
        type: []const u8,
        media_type: []const u8,
        data: []const u8,
    }, memory.allocator(), content, .{ .allocate = .alloc_if_needed }) catch return null;
    if (!std.mem.eql(u8, value.type, "image") or value.data.len == 0) return null;
    const size = std.base64.standard.Decoder.calcSizeForSlice(value.data) catch return null;
    if (size > agent.multimodal_input_limits.max_image_raw_bytes) return null;
    const unpadded = std.mem.trimEnd(u8, value.data, "=");
    for (unpadded) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '+' and byte != '/') return null;
    inline for (.{ "png", "jpeg", "gif", "webp" }) |format| {
        if (std.mem.eql(u8, value.media_type, "image/" ++ format)) return "[Image read: image/" ++ format ++ "]";
    }
    return null;
}

test "image Read projection accepts the canonical full payload with fixed scratch and rejects unrelated content" {
    const prefix = "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"";
    const data_len = std.base64.standard.Encoder.calcSize(agent.multimodal_input_limits.max_image_raw_bytes);
    const content = try std.testing.allocator.alloc(u8, prefix.len + data_len + 2);
    defer std.testing.allocator.free(content);
    @memcpy(content[0..prefix.len], prefix);
    @memset(content[prefix.len..][0..data_len], 'A');
    @memcpy(content[content.len - 2 ..], "\"}");
    try std.testing.expectEqualStrings("[Image read: image/png]", imageReadSummary("Read", false, content).?);
    try std.testing.expect(imageReadSummary("Bash", false, content) == null);
    try std.testing.expect(imageReadSummary("Read", true, content) == null);
    content[prefix.len] = '!';
    try std.testing.expect(imageReadSummary("Read", false, content) == null);
    try std.testing.expect(imageReadSummary("Read", false, "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"AAAA\",\"unknown\":true}") == null);
    try std.testing.expect(imageReadSummary("Read", false, "ordinary text") == null);
}

/// Applies one canonical Agent event to the Task aggregate. Event pumping,
/// late-event diagnostics, durable commit, and revision publication remain at
/// the composition boundary and are selected from the returned outcome.
pub fn applyEvent(
    task: *Task,
    envelope: *const agent.OwnedCoreEvent,
    projection: EventProjection,
) EventApplyError!EventApplication {
    const run = findRun(task.durable.runs, envelope.run_id) orelse
        return error.NoSuchRun;
    if (run.event_stream_finalized) return .late_terminal;
    errdefer |failure| {
        if (failure != error.ProjectionCapacity and failure != error.ToolCapacity and
            run.first_event_rejection == null)
        {
            const known = switch (envelope.event.value) {
                .known => |event| event,
                .unknown => null,
            };
            run.first_event_rejection = .{
                .event = if (known) |event| std.meta.activeTag(event) else null,
                .failure = failure,
                .observed_segment = if (known) |event| switch (event) {
                    .output_segment_begin => |segment| .{ .index = segment.index, .turn = segment.turn, .group = segment.group },
                    .output_segment_end => |segment| .{ .index = segment.index, .turn = segment.turn, .group = segment.group, .bytes = segment.bytes },
                    else => null,
                } else null,
                .text_bytes = if (known) |event| switch (event) {
                    .text_chunk => |text| text.len,
                    else => null,
                } else null,
                .input_adoption = if (known) |event| switch (event) {
                    .input_adopted => |value| .{ .id = value.input_id, .sequence = value.sequence, .turn = value.turn },
                    else => null,
                } else null,
            };
        }
    }
    const event = switch (envelope.event.value) {
        .unknown => return if (envelope.output_receipts.len != 0) error.InvalidDeliveryReceipt else .unknown,
        .known => |known| known,
    };
    if (envelope.output_receipts.len != 0 and event != .tool_result) return error.InvalidDeliveryReceipt;
    // The persisted output model has one classified response. Additional
    // legal Core output is a recording gap, never a second response/boundary.
    if (run.assistant_output_kind != null) switch (event) {
        .text_chunk, .output_segment_begin, .output_segment_end => {
            _ = recordEventProjectionFailure(run);
            return .{ .applied = .{ .durable_boundary = false } };
        },
        else => {},
    };
    switch (event) {
        .text_chunk, .output_segment_begin, .output_segment_end, .tool_start, .input_adopted => _ = run.finishThinking(),
        else => {},
    }
    var durable_boundary = false;
    switch (event) {
        .prompt_manifest, .model_error => return .unchanged,
        // The Agent boundary rejects unopened event families before projection.
        else => return .unknown,
        .input_adopted => |input| {
            var found = false;
            for (run.additional_inputs) |*entry| if (entry.*) |*record| {
                if (record.id != input.input_id) continue;
                if (record.adopted_turn != null or input.sequence == 0 or input.turn == 0 or
                    (record.sequence != null and record.sequence.? != input.sequence) or
                    run.next_activity_order == std.math.maxInt(u64)) return error.InvalidInputRecord;
                record.sequence = input.sequence;
                record.adopted_turn = input.turn;
                record.state = .adopted;
                record.order = run.next_activity_order;
                run.next_activity_order += 1;
                run.process_state_revision +%= 1;
                found = true;
                break;
            };
            if (!found) return error.InvalidInputRecord;
            durable_boundary = true;
        },
        .thinking_chunk => |text| {
            if (text.len == 0) return .unchanged;
            const previous_revision = run.process_state_revision;
            try appendThinking(projection, run, text);
            const activity = observeModelActivity(run, .thinking);
            if (previous_revision == run.process_state_revision) return activity;
        },
        .thinking_discarded => |withdrawn| {
            // The ABI names all chunks of this attempt. Validate before mutation.
            var bytes: u64 = 0;
            for (run.thinking.items) |block| {
                if (block.segment_index == withdrawn.index) bytes += block.bytes;
            }
            if (bytes != withdrawn.bytes) _ = recordEventProjectionFailure(run);
            var i = run.thinking.items.len;
            while (i != 0) {
                i -= 1;
                if (run.thinking.items[i].segment_index != withdrawn.index) continue;
                if (i + 1 == run.thinking.items.len) run.thinking_open = false;
                var block = run.thinking.orderedRemove(i);
                run.thinking_capacity -= block.text.list.capacity;
                projection.free_text_fn(projection.context, &block.text);
            }
            run.process_state_revision +%= 1;
            durable_boundary = true;
        },
        .text_chunk => |text| {
            if (run.output_segment_open) {
                if (!run.output_segment_incomplete and !run.output_continued_incomplete) {
                    const redacted = appendNewOutput(projection, run, &run.output_segment, text) catch |err| switch (err) {
                        error.ProjectionCapacity => lost: {
                            run.output_segment_incomplete = true;
                            break :lost false;
                        },
                        else => {
                            run.output_segment_incomplete = true;
                            return @as(EventApplyError!EventApplication, err);
                        },
                    };
                    run.output_segment_redacted = run.output_segment_redacted or redacted;
                }
            } else {
                if (run.output_continued_group != null) try commitPendingOutput(projection, run, .commentary, true);
                if (text.len != 0 and (run.commentary_count >= projection.max_commentary_segments_per_run or run.commentary_count >= run.commentary_ends.len)) return error.ProjectionCapacity;
                const redacted = appendNewOutput(projection, run, &run.output_segment, text) catch |err| {
                    run.output_segment_incomplete = true;
                    return @as(EventApplyError!EventApplication, err);
                };
                run.output_segment_redacted = run.output_segment_redacted or redacted;
            }
            if (text.len != 0) _ = observeModelActivity(run, .writing);
        },
        .tool_start => |tool_event| {
            // The revision moves only when a record changes; a call left out
            // for capacity changes none and publishes no snapshot.
            const tool = try projection.findOrCreateTool(
                run,
                tool_event.id,
                tool_event.name,
                tool_event.input,
            );
            if (tool.after_output_count == null) {
                tool.after_output_count = run.outputPartCount();
                tool.started_at_ms = projection.unix_ms;
                noteRequestedCall(task, run, tool);
            }
            tool.state = .running;
            run.tool_revision +%= 1;
            checkCoreToolCount(run);
            // Saved from its start: should the application go while the tool
            // runs, its record is what says it may have taken effect (#720).
            durable_boundary = true;
        },
        .tool_progress => |progress| {
            const tool = findTool(run.tools, progress.id) orelse
                return error.ToolCapacity;
            const projected = try projection.replaceText(
                &tool.progress,
                progress.text,
                run.initial_credentials[0],
            );
            tool.progress_truncated = projected.truncated;
            tool.redacted = tool.redacted or projected.redacted;
            run.tool_revision +%= 1;
        },
        // Core also emits progress before model requests. Generic notices must
        // not replace typed activity or in-flight counts.
        .progress => return .unchanged,
        .tool_result => |result| {
            // Only a successful result of a tool that shows or saves files
            // carries receipts; the Agent matched them to this result.
            if (envelope.output_receipts.len != 0 and (result.is_error or !agent.outputTool(result.name)))
                return error.InvalidDeliveryReceipt;
            if (envelope.output_receipts.len != 0) {
                const admit = projection.admit_output_fn orelse return error.InvalidDeliveryReceipt;
                for (envelope.output_receipts) |*receipt| try admit(projection.context, task, run, receipt);
            }
            projectToolResultDetails(task.durable.id, run, envelope, projection) catch |failure| switch (failure) {
                error.ProjectionCapacity, error.ToolCapacity => _ = recordEventProjectionFailure(run),
                else => return @as(EventApplyError!EventApplication, failure),
            };
            checkCoreToolCount(run);
            durable_boundary = true;
        },
        .file_changes => {
            if (!projection.recordFileChanges(
                run,
                envelope,
                task.durable.id,
                task.durable.workspace_root,
            )) return .unchanged;
            durable_boundary = true;
        },
        .usage => |usage| {
            const input = try addU64(run.usage.input_tokens, usage.input_tokens);
            const output = try addU64(run.usage.output_tokens, usage.output_tokens);
            const cache_read = try addU64(run.usage.cache_read_input_tokens, usage.cache_read_input_tokens);
            const cache_creation = try addU64(run.usage.cache_creation_input_tokens, usage.cache_creation_input_tokens);
            run.usage = .{ .input_tokens = input, .output_tokens = output, .cache_read_input_tokens = cache_read, .cache_creation_input_tokens = cache_creation };
        },
        .context_warning => |warning| {
            if (!validContextWarning(warning)) {
                run.agent_observation_degraded = true;
                return .unchanged;
            }
            task.conversation_observation.pressure = .{
                .source_run_id = run.id,
                .current_tokens = warning.current_tokens,
                .warning_threshold = warning.warning_threshold,
                .auto_compact_threshold = warning.auto_compact_threshold,
                .blocking_limit = warning.blocking_limit,
                .severity = if (warning.current_tokens >= warning.auto_compact_threshold)
                    .critical
                else
                    .warning,
            };
            task.conversation_observation.move(warning.current_tokens);
        },
        .auto_compact => |compact| {
            if (!validAutoCompact(compact)) {
                run.agent_observation_degraded = true;
                return .unchanged;
            }
            run.context_compacted = true;
            task.conversation_observation.pressure = null;
            // Both sizes are zero where Core could not measure them.
            if (compact.before_tokens != 0)
                task.conversation_observation.move(compact.after_tokens)
            else
                task.conversation_observation.usage = null;
        },
        .retry_notice => |retry| {
            run.provider_retries +|= 1;
            if (terminalPayload(run) != null or run.core_activity_degraded or run.agent_phase != .retrying) {
                run.agent_observation_degraded = true;
                return .unchanged;
            }
            const details_valid = retry.attempt != 0 and retry.max != 0 and
                retry.attempt <= retry.max;
            if (!details_valid) run.agent_observation_degraded = true;
            const details: RetryObservation = if (details_valid) .{
                .attempt = retry.attempt,
                .max = retry.max,
                .delay_ms = retry.delay_ms,
            } else .{};
            if (std.meta.eql(run.retry_observation, details)) return .unchanged;
            run.retry_observation = details;
        },
        .run_state => |state| {
            if (state.run_id != run.id) {
                return degradeCoreActivity(run);
            }
            if (run.agent_transition_seq) |last|
                if (state.transition_seq <= last) return .unchanged;
            if (!validRunStateTransition(run.agent_phase, state.phase)) {
                return degradeCoreActivity(run);
            }
            const in_flight = std.math.cast(u32, state.in_flight_tools.len) orelse {
                return degradeCoreActivity(run);
            };
            try run.in_flight.ensureTotalCapacity(projection.allocator, in_flight);
            if (state.phase != .generating or (run.agent_phase == .generating and state.turn != run.agent_turn))
                _ = run.finishThinking();
            if (run.core_activity_degraded or state.phase != .generating or
                run.agent_phase != .generating or run.agent_turn != state.turn)
                run.model_activity = .none;
            if (state.phase != .retrying or run.agent_phase != .retrying or run.agent_turn != state.turn)
                run.retry_observation = .{};
            run.agent_transition_seq = state.transition_seq;
            run.agent_phase = state.phase;
            run.agent_turn = state.turn;
            run.agent_tool_calls = state.tool_calls;
            var changed = run.in_flight.items.len != in_flight;
            const previous_len = run.in_flight.items.len;
            run.in_flight.items.len = in_flight;
            for (state.in_flight_tools, 0..) |tool, i| {
                const digest = toolRouteDigest(tool.tool_call_id);
                if (i >= previous_len or !std.mem.eql(u8, &run.in_flight.items[i], &digest)) changed = true;
                run.in_flight.items[i] = digest;
            }
            if (changed) run.process_state_revision +%= 1;
            run.agent_in_flight_tools = in_flight;
            run.core_activity_degraded = false;
        },
        .permission_provenance => |provenance| {
            keepMcpToolName(run, projection.allocator, provenance);
            const summary = try permissionSummary(provenance);
            run.permission_provenance = summary;
            if (provenance.request_id) |request_id|
                if (findUiRecordByAgentRequestId(
                    task.durable.ui_history,
                    request_id,
                    run.id,
                )) |record| {
                    record.permission = summary;
                    durable_boundary = true;
                };
        },
        .output_segment_begin => |segment| {
            if (!run.output_segment_open and run.output_segment.list.items.len != 0)
                try commitPendingOutput(projection, run, .commentary, false);
            if (run.output_continued_group != null and run.output_continued_group.? != segment.group)
                try commitPendingOutput(projection, run, .commentary, true);
            if (run.output_segment_incomplete) _ = recordEventProjectionFailure(run);
            run.output_segment_incomplete = false;
            run.segment_index = segment.index;
            run.output_segment_open = true;
            run.model_activity = .none;
        },
        .output_segment_end => |segment| {
            if (!run.output_segment_open) {
                _ = recordEventProjectionFailure(run);
                clearTrackedText(&run.output_segment);
                run.output_segment_redacted = false;
                run.output_segment_incomplete = false;
                return .{ .applied = .{ .durable_boundary = true } };
            }
            var retention_failure: ?EventProjectionError = null;
            defer run.segment_index = null;
            defer run.output_segment_open = false;
            switch (segment.disposition) {
                .discarded => {
                    clearTrackedText(&run.output_segment);
                    run.output_segment_redacted = false;
                    run.output_segment_incomplete = false;
                },
                .continued => {
                    if (run.output_segment.list.items.len != 0 and !run.output_continued_incomplete) {
                        run.output_continued_redacted = (projection.appendGroup(
                            &run.output_continued,
                            run.output_segment.list.items,
                            &.{},
                            run.initial_credentials[0],
                        ) catch |err| switch (err) {
                            error.ProjectionCapacity => lost: {
                                run.output_continued_incomplete = true;
                                break :lost false;
                            },
                            else => failed: {
                                retention_failure = err;
                                run.output_continued_incomplete = true;
                                break :failed false;
                            },
                        }) or run.output_segment_redacted or run.output_continued_redacted;
                    }
                    clearTrackedText(&run.output_segment);
                    run.output_segment_redacted = false;
                    run.output_continued_incomplete = run.output_continued_incomplete or run.output_segment_incomplete;
                    run.output_segment_incomplete = false;
                    run.output_continued_group = segment.group;
                },
                .commentary, .final, .partial => {
                    const output_start = run.assistant.committed_len;
                    const group_non_empty = run.output_continued.list.items.len != 0 or
                        run.output_segment.list.items.len != 0;
                    if (segment.disposition == .commentary and group_non_empty and
                        (run.commentary_count >= projection.max_commentary_segments_per_run or
                            run.commentary_count >= run.commentary_ends.len))
                    {
                        _ = recordEventProjectionFailure(run);
                        clearTrackedText(&run.output_continued);
                        clearTrackedText(&run.output_segment);
                        run.output_continued_group = null;
                        run.output_continued_redacted = false;
                        run.output_segment_redacted = false;
                        run.output_continued_incomplete = false;
                        run.output_segment_incomplete = false;
                        durable_boundary = true;
                        return .{ .applied = .{ .durable_boundary = durable_boundary } };
                    }
                    var incomplete = run.output_continued_incomplete or run.output_segment_incomplete;
                    run.assistant_redacted = (projection.appendGroup(
                        &run.assistant,
                        run.output_continued.list.items,
                        run.output_segment.list.items,
                        run.initial_credentials[0],
                    ) catch |err| switch (err) {
                        error.ProjectionCapacity => lost: {
                            incomplete = true;
                            break :lost false;
                        },
                        else => failed: {
                            retention_failure = err;
                            incomplete = true;
                            break :failed false;
                        },
                    }) or run.output_continued_redacted or run.output_segment_redacted or run.assistant_redacted;
                    if (incomplete) _ = recordEventProjectionFailure(run);
                    run.output_segment_incomplete = false;
                    run.output_continued_incomplete = false;
                    clearTrackedText(&run.output_continued);
                    clearTrackedText(&run.output_segment);
                    run.output_continued_group = null;
                    run.output_continued_redacted = false;
                    run.output_segment_redacted = false;
                    switch (segment.disposition) {
                        .commentary => {
                            if (group_non_empty) {
                                std.debug.assert(run.commentary_count < run.commentary_ends.len);
                                run.commentary_ends[run.commentary_count] =
                                    @intCast(run.assistant.committed_len);
                                run.commentary_count += 1;
                            }
                        },
                        .final => {
                            run.assistant_output_kind = if (incomplete) .partial else .final;
                            run.assistant_output_start = output_start;
                        },
                        .partial => {
                            run.assistant_output_kind = .partial;
                            run.assistant_output_start = output_start;
                        },
                        .continued, .discarded => unreachable,
                    }
                    durable_boundary = true;
                },
            }
            if (retention_failure) |failure| return @as(EventApplyError!EventApplication, failure);
        },
        .stream_done => {
            const previous = currentActivity(run);
            run.model_activity = .none;
            if (run.finishThinking()) return .{ .applied = .{ .durable_boundary = true } };
            return activityChange(run, previous);
        },
    }
    return .{ .applied = .{ .durable_boundary = durable_boundary } };
}

fn appendThinking(projection: EventProjection, run: *RunRecord, text: []const u8) EventProjectionError!void {
    const fresh = !run.thinking_open;
    if (fresh) {
        if (run.next_activity_order == std.math.maxInt(u64)) return error.ProjectionCapacity;
        try run.thinking.append(projection.allocator, .{
            .order = run.next_activity_order,
            .after_output_count = @intCast(run.commentary_count + @intFromBool(run.assistant_output_kind != null)),
            .segment_index = run.segment_index,
            .started_at_ms = projection.unix_ms,
            .started_monotonic_ms = projection.now_ms,
        });
    }
    errdefer if (fresh) {
        _ = run.thinking.pop();
    };
    const block = &run.thinking.items[run.thinking.items.len - 1];
    block.last_chunk_ms = projection.now_ms orelse block.last_chunk_ms;
    block.bytes +|= text.len;
    if (block.truncated) return;
    const capacity = block.text.list.capacity;
    const block_max = @min(thinking_block_limit, capacity + thinking_run_limit - run.thinking_capacity);
    var keep = @min(text.len, block_max - block.text.list.items.len);
    while (keep != 0 and keep < text.len and text[keep] & 0xc0 == 0x80) keep -= 1;
    if (keep != 0) {
        // Start small blocks at their actual size. Amortize later growth within
        // the Run's remaining allocation budget, including spare capacity.
        const desired = @min(block_max, @max(block.text.list.items.len + keep, capacity + capacity / 2));
        const redacted = projection.append_assistant_fn(projection.context, &block.text, text[0..keep], desired, run.initial_credentials[0]) catch |err| switch (err) {
            error.ProjectionCapacity => limited: {
                keep = 0;
                break :limited false;
            },
            else => return err,
        };
        run.thinking_capacity += block.text.list.capacity - capacity;
        block.redacted = block.redacted or redacted;
    }
    block.truncated = keep < text.len;
    if (block.last_chunk_ms) |end| if (block.started_monotonic_ms) |start| {
        block.elapsed_ms = end -| start;
    };
    if (fresh) run.next_activity_order += 1;
    run.thinking_open = true;
    run.process_state_revision +%= 1;
}

/// A request is answered and recorded before its call is reported, whether
/// that call then runs or was refused.
fn noteRequestedCall(task: *Task, run: *const RunRecord, tool: *const ToolView) void {
    for (task.durable.ui_history) |*slot| {
        const record = &(slot.* orelse continue);
        if (record.run_id != run.id) continue;
        const call = record.tool_call orelse continue;
        if (std.mem.eql(u8, &call, &tool.route_digest)) record.tool_order = tool.order;
    }
}

/// Only the permission facts of a call name an MCP tool as its server does;
/// the call's own events carry the model's alias. A batch reports the facts of
/// all its calls before the first one starts, so a name is held by its call. A
/// name that cannot be held is left out: a call never fails over its name.
fn keepMcpToolName(run: *RunRecord, allocator: std.mem.Allocator, provenance: agent.PermissionProvenance) void {
    const name = provenance.tool.name;
    if (provenance.tool.namespace != .mcp or !validMcpToolName(name)) return;
    const digest = toolRouteDigest(provenance.tool_call_id);
    const pending = for (run.pending_mcp_tool_names.items) |*entry| {
        if (std.mem.eql(u8, &entry.route_digest, &digest)) break entry;
    } else added: {
        if (run.pending_mcp_tool_names.items.len >= max_pending_mcp_tool_names) return;
        break :added run.pending_mcp_tool_names.addOne(allocator) catch return;
    };
    pending.* = .{ .route_digest = digest, .len = @intCast(name.len) };
    @memcpy(pending.value(), name);
}

// Trusted receipts are accepted by applyEvent before these optional details.
// A detail capacity gap must still publish and persist this tool_result.
fn projectToolResultDetails(task_id: u64, run: *RunRecord, envelope: *const agent.OwnedCoreEvent, projection: EventProjection) EventProjectionError!void {
    const result = envelope.event.value.known.tool_result;
    const tool = try projection.findOrCreateTool(run, result.id, result.name, result.input);
    // The record changes from here on, even when a detail below is left out.
    run.tool_revision +%= 1;
    tool.is_error = result.is_error;
    tool.elapsed_ms = result.elapsed_ms;
    tool.state = if (result.is_error) .failed else .completed;
    const input = try projection.replaceText(
        &tool.input,
        result.input,
        run.initial_credentials[0],
    );
    tool.input_truncated = input.truncated;
    tool.redacted = tool.redacted or input.redacted;
    if (std.mem.eql(u8, result.name, agent.view_image.name)) {
        var storage: [512]u8 = undefined;
        if (visionSummary(run.file_readers, result.input, result.content, &storage)) |summary| {
            const projected = try projection.replaceText(&tool.progress, summary, run.initial_credentials[0]);
            tool.progress_truncated = projected.truncated;
            tool.redacted = tool.redacted or projected.redacted;
        }
    }
    const content = try projection.replaceText(
        &tool.content,
        imageReadSummary(result.name, result.is_error, result.content) orelse result.content,
        run.initial_credentials[0],
    );
    tool.content_truncated = content.truncated;
    tool.redacted = tool.redacted or content.redacted;
    try projection.replaceFileReferences(tool, envelope, run.initial_credentials[0], task_id, run.generation);
}

fn visionSummary(vision: ?OwnedFileReaders, input: []const u8, content: []const u8, buffer: []u8) ?[]const u8 {
    // Read display facts before ordinary field truncation. Only already
    // projected text leaves the Tool record.
    var scratch: [8192]u8 = undefined;
    var memory = std.heap.FixedBufferAllocator.init(&scratch);
    const args = std.json.parseFromSliceLeaky(struct { path: []const u8 }, memory.allocator(), input, .{ .ignore_unknown_fields = true }) catch return null;
    const original = if (vision) |v| v.original_name_fn(v.office.context, args.path) else null;
    const filename = original orelse std.fs.path.basename(args.path);
    const result = std.json.parseFromSliceLeaky(struct { model: []const u8 }, memory.allocator(), content, .{ .ignore_unknown_fields = true }) catch
        return std.fmt.bufPrint(buffer, "{s}", .{filename}) catch null;
    return std.fmt.bufPrint(buffer, "{s} · {s}", .{ filename, result.model }) catch null;
}

fn clearTrackedText(target: *TrackedText) void {
    target.list.clearRetainingCapacity();
    target.committed_len = 0;
}

pub fn permissionSummary(value: agent.PermissionProvenance) EventProjectionError!PermissionSummary {
    if (value.tool.name.len > permission_summary_field_capacity or
        value.tool.binding.len > permission_summary_field_capacity or
        value.canonical_arguments_digest.len > permission_summary_field_capacity or
        (if (value.request_id) |request_id| request_id.len else 0) > permission_summary_field_capacity or
        (if (value.matched_rule_id) |rule_id| rule_id.len else 0) > permission_summary_field_capacity)
        return error.ProjectionCapacity;
    var summary = PermissionSummary{
        .decision = value.decision,
        .source = value.source,
        .policy_generation = value.policy_generation,
        .used_session_rule = value.used_session_rule,
        .callback_outcome = value.callback_outcome,
        .tool_namespace = value.tool.namespace,
    };
    if (value.request_id) |request_id| {
        @memcpy(summary.request_id[0..request_id.len], request_id);
        summary.request_id_len = request_id.len;
    }
    if (value.matched_rule_id) |rule_id| {
        @memcpy(summary.matched_rule_id[0..rule_id.len], rule_id);
        summary.matched_rule_id_len = rule_id.len;
    }
    @memcpy(summary.tool_name[0..value.tool.name.len], value.tool.name);
    summary.tool_name_len = value.tool.name.len;
    @memcpy(summary.tool_binding[0..value.tool.binding.len], value.tool.binding);
    summary.tool_binding_len = value.tool.binding.len;
    @memcpy(
        summary.canonical_arguments_digest[0..value.canonical_arguments_digest.len],
        value.canonical_arguments_digest,
    );
    summary.canonical_arguments_digest_len = value.canonical_arguments_digest.len;
    return summary;
}

fn findUiRecordByAgentRequestId(
    entries: []?UiRecord,
    request_id: []const u8,
    run_id: u64,
) ?*UiRecord {
    for (entries) |*entry| {
        const record = &(entry.* orelse continue);
        if (record.run_id == run_id and
            std.mem.eql(
                u8,
                record.agent_request_id[0..record.agent_request_id_len],
                request_id,
            )) return record;
    }
    return null;
}

const toolRouteDigest = agent.toolRouteDigest;

fn findTool(entries: []?ToolView, id: []const u8) ?*ToolView {
    const digest = toolRouteDigest(id);
    for (entries) |*entry| if (entry.*) |*tool|
        if (std.mem.eql(u8, &tool.route_digest, &digest)) return tool;
    return null;
}

fn addU64(left: u64, right: u64) EventApplyError!u64 {
    return std.math.add(u64, left, right) catch error.InvalidUsage;
}

fn validContextWarning(warning: anytype) bool {
    return warning.warning_threshold != 0 and
        warning.warning_threshold <= warning.auto_compact_threshold and
        warning.auto_compact_threshold <= warning.blocking_limit and
        warning.current_tokens >= warning.warning_threshold;
}

fn validAutoCompact(compact: anytype) bool {
    return (compact.before_tokens == 0 and compact.after_tokens == 0) or
        (compact.before_tokens != 0 and
            compact.after_tokens <= compact.before_tokens);
}

fn validRunStateTransition(
    previous: ?agent.RunStatePhase,
    next: agent.RunStatePhase,
) bool {
    const current = previous orelse return true;
    return switch (current) {
        .completed, .failed, .aborted, .poisoned => false,
        .finalizing => switch (next) {
            .finalizing, .completed, .failed, .aborted, .poisoned => true,
            else => false,
        },
        else => next != .starting or current == .starting,
    };
}

test "compact projection withholds worker terminal until main-thread observation" {
    var compact = CompactRecord{
        .id = 9,
        .after_run_id = 7,
        .terminal_diagnostic = @constCast(""),
    };
    compact.agent_handoff.store(.running, .release);
    compact.terminal_payload = .{
        .exclude_on_product_terminal = false,
        .phase = .compacted,
        .cause = null,
        .before_context_tokens = 120,
        .after_context_tokens = 40,
        .usage = .{ .input_tokens = 3, .output_tokens = 5 },
        .session_disposition_at_completion = .reusable,
    };
    compact.terminal_publication.store(.published, .release);

    const before_observation = compactProjectionFacts(&compact);
    try std.testing.expectEqual(CompactPhase.compacting, before_observation.phase);
    try std.testing.expect(before_observation.terminal == null);

    compact.pending_interruption.store(.user_cancel, .release);
    try std.testing.expectEqual(
        CompactPhase.stopping,
        compactProjectionFacts(&compact).phase,
    );

    compact.terminal_observed = true;
    const observed = compactProjectionFacts(&compact);
    try std.testing.expectEqual(CompactPhase.compacted, observed.phase);
    try std.testing.expectEqual(@as(u64, 120), observed.terminal.?.before_context_tokens);
}

test "input reading anchors reserve unframed slots without exposing held suffixes" {
    var ends = [_]u64{ 0, 0 };
    var run: RunRecord = .{
        .id = 1,
        .generation = 1,
        .execution_generation = 1,
        .execution_protocol = .anthropic_messages,
        .execution_model = "model",
        .permission_profile = .approval_required,
        .permission_interaction = .interactive,
        .input = .{ .text = .{ .value = @constCast("prompt") } },
        .commentary_ends = &ends,
        .tools = &.{},
        .terminal_diagnostic = @constCast(""),
    };
    defer run.output_segment.list.deinit(std.testing.allocator);
    try run.output_segment.list.appendSlice(std.testing.allocator, "held credential prefix");
    try std.testing.expectEqual(@as(u32, 1), run.outputPartCount());
    run.commentary_count = 2; // Sanitized empty groups still own their slots.
    try std.testing.expectEqual(@as(u32, 3), run.outputPartCount());
    run.output_segment.committed_len = 4;
    try std.testing.expectEqual(@as(u32, 3), run.outputPartCount());
    run.output_segment.committed_len = 0;
    run.output_segment_redacted = true;
    try std.testing.expectEqual(@as(u32, 3), run.outputPartCount());
    run.output_segment_redacted = false;
    run.output_continued_redacted = true;
    try std.testing.expectEqual(@as(u32, 3), run.outputPartCount());
    run.output_continued_redacted = false;
    run.assistant_output_kind = .partial; // Even an empty classified tail.
    try std.testing.expectEqual(@as(u32, 3), run.outputPartCount());
}

test "event drain withholds terminal facts and assistant suffix until finalization" {
    var commentary_ends: [0]u64 = .{};
    var runs = [_]?RunRecord{.{
        .id = 7,
        .generation = 1,
        .execution_generation = 1,
        .execution_protocol = .anthropic_messages,
        .execution_model = "model",
        .permission_profile = .approval_required,
        .permission_interaction = .interactive,
        .input = .{ .text = .{ .value = @constCast("prompt") } },
        .commentary_ends = &commentary_ends,
        .active_phase = .running,
        .tools = &.{},
        .terminal_diagnostic = @constCast(""),
    }};
    var compacts: [0]?CompactRecord = .{};
    var ui_history: [0]?UiRecord = .{};
    var task = Task{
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
    const run = &task.durable.runs[0].?;
    run.admitted_at_ms = 200;
    run.assistant.list = .empty;
    try run.assistant.list.appendSlice(std.testing.allocator, "suffix");
    defer run.assistant.list.deinit(std.testing.allocator);
    run.terminal_payload = .{
        .exclude_on_product_terminal = false,
        .phase = .completed,
        .outcome = .completed,
        .cause = null,
        .session_disposition_at_completion = .reusable,
    };
    run.terminal_publication.store(.published, .release);

    run.model_activity = .thinking;
    for ([_]ActiveRunPhase{ .running, .queued, .waiting_ui, .stopping }) |phase| {
        run.active_phase = phase;
        const projection = runProjectionFacts(run);
        try std.testing.expectEqual(RunPhase.running, projection.phase);
        try std.testing.expectEqual(RunActivity.finalizing, projection.activity.?);
        try std.testing.expect(projection.terminal == null);
    }
    try std.testing.expect(markTerminalRunsBeforeEventDrain(&task));
    try std.testing.expectEqual(ModelActivity.none, run.model_activity);
    try std.testing.expect(finalizeMarkedTerminalRunAfterEventDrain(
        &task,
        run,
        900,
        1_000,
    ));
    try std.testing.expectEqual(@as(?u64, 700), run.elapsed_ms);
    try std.testing.expectEqual(@as(?u64, 700), runElapsedMs(run, 5_000));
    try std.testing.expectEqual(@as(?u64, 1_000), run.finished_at_unix_ms);
    try std.testing.expectEqual(@as(usize, 6), run.assistant.committed_len);
    const terminal_projection = runProjectionFacts(run);
    try std.testing.expectEqual(RunPhase.completed, terminal_projection.phase);
    try std.testing.expectEqual(RunOutcome.completed, terminal_projection.terminal.?.outcome);
    try std.testing.expectEqual(
        TerminalDiagnosticDisposition.absent,
        terminal_projection.terminal.?.diagnostic_disposition,
    );
    try std.testing.expect(terminal_projection.activity == null);

    run.terminal_payload.diagnostic_len = 1;
    try std.testing.expectEqual(
        TerminalDiagnosticDisposition.withheld,
        productTerminalFacts(run).?.diagnostic_disposition,
    );
    run.terminal_payload.diagnostic_len = 0;
    run.terminal_payload.diagnostic_truncated = true;
    try std.testing.expectEqual(
        TerminalDiagnosticDisposition.withheld,
        productTerminalFacts(run).?.diagnostic_disposition,
    );
    run.terminal_payload.diagnostic_truncated = false;
    run.terminal_payload.diagnostic_redacted = true;
    try std.testing.expectEqual(
        TerminalDiagnosticDisposition.withheld,
        productTerminalFacts(run).?.diagnostic_disposition,
    );
}

test "event drain applies Conversation exclusion even after queued cancellation was observed" {
    for ([_]bool{ false, true }) |exclude| {
        var runs = [_]?RunRecord{.{
            .id = 7,
            .generation = 1,
            .execution_generation = 1,
            .execution_protocol = .anthropic_messages,
            .execution_model = "model",
            .permission_profile = .approval_required,
            .permission_interaction = .interactive,
            .input = .{ .text = .{ .value = @constCast("prompt") } },
            .commentary_ends = &.{},
            .tools = &.{},
            .terminal_diagnostic = @constCast(""),
            .terminal_observed = true,
            .terminal_payload = .{
                .exclude_on_product_terminal = exclude,
                .phase = .cancelled,
                .outcome = .cancelled,
                .cause = .user_cancel,
                .session_disposition_at_completion = .reusable,
            },
            .terminal_publication = .init(.published),
        }};
        var task = Task{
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
                .compacts = &.{},
                .ui_history = &.{},
            },
            .runtime = .{},
        };
        const run = &runs[0].?;
        try std.testing.expectEqual(ConversationCoverage.pending, run.coverage);
        try std.testing.expect(productTerminalFacts(run) == null);
        try std.testing.expect(markTerminalRunsBeforeEventDrain(&task));
        try std.testing.expectEqual(ConversationCoverage.pending, run.coverage);
        try std.testing.expect(finalizeMarkedTerminalRunAfterEventDrain(&task, run, null, null));
        try std.testing.expectEqual(
            if (exclude) ConversationCoverage.excluded else ConversationCoverage.pending,
            run.coverage,
        );
        try std.testing.expectEqual(RunPhase.cancelled, runPhase(run));
        try std.testing.expect(!markTerminalRunsBeforeEventDrain(&task));
        try std.testing.expect(!finalizeMarkedTerminalRunAfterEventDrain(&task, run, null, null));
        try std.testing.expectEqual(
            if (exclude) ConversationCoverage.excluded else ConversationCoverage.pending,
            run.coverage,
        );
    }
}

test "event drain advances the final commentary boundary with the committed suffix" {
    var commentary_ends = [_]u64{3};
    var runs = [_]?RunRecord{.{
        .id = 7,
        .generation = 1,
        .execution_generation = 1,
        .execution_protocol = .anthropic_messages,
        .execution_model = "model",
        .permission_profile = .approval_required,
        .permission_interaction = .interactive,
        .input = .{ .text = .{ .value = @constCast("prompt") } },
        .commentary_ends = &commentary_ends,
        .commentary_count = 1,
        .active_phase = .running,
        .tools = &.{},
        .terminal_diagnostic = @constCast(""),
    }};
    var compacts: [0]?CompactRecord = .{};
    var ui_history: [0]?UiRecord = .{};
    var task = Task{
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
    const run = &task.durable.runs[0].?;
    try run.assistant.list.appendSlice(std.testing.allocator, "prefix-tail");
    defer run.assistant.list.deinit(std.testing.allocator);
    run.assistant.committed_len = 3;
    run.terminal_payload = .{
        .exclude_on_product_terminal = false,
        .phase = .completed,
        .outcome = .completed,
        .cause = null,
        .session_disposition_at_completion = .reusable,
    };
    run.terminal_publication.store(.published, .release);

    try std.testing.expect(markTerminalRunsBeforeEventDrain(&task));
    try std.testing.expect(finalizeMarkedTerminalRunAfterEventDrain(
        &task,
        run,
        null,
        null,
    ));
    try std.testing.expectEqual(@as(usize, "prefix-tail".len), run.assistant.committed_len);
    try std.testing.expectEqual(
        @as(u64, "prefix-tail".len),
        run.commentary_ends[run.commentary_count - 1],
    );
}

test "event drain does not infer Core protocol faults from local retained state" {
    for ([_]bool{ false, true }) |local_gap| {
        var commentary_ends: [0]u64 = .{};
        var runs = [_]?RunRecord{.{
            .id = 7,
            .generation = 1,
            .execution_generation = 1,
            .execution_protocol = .anthropic_messages,
            .execution_model = "model",
            .permission_profile = .approval_required,
            .permission_interaction = .interactive,
            .input = .{ .text = .{ .value = @constCast("prompt") } },
            .commentary_ends = &commentary_ends,
            .tools = &.{},
            .terminal_diagnostic = @constCast(""),
            .output_segment_open = true,
        }};
        var compacts: [0]?CompactRecord = .{};
        var ui_history: [0]?UiRecord = .{};
        var task = Task{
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
        const run = &task.durable.runs[0].?;
        try run.output_segment.list.appendSlice(std.testing.allocator, "draft");
        defer run.output_segment.list.deinit(std.testing.allocator);
        run.terminal_payload = .{
            .exclude_on_product_terminal = false,
            .phase = .completed,
            .outcome = .completed,
            .cause = null,
            .session_disposition_at_completion = .reusable,
        };
        run.terminal_payload.event_delivery_lost = local_gap;
        run.terminal_publication.store(.published, .release);

        try std.testing.expect(markTerminalRunsBeforeEventDrain(&task));
        try std.testing.expect(finalizeMarkedTerminalRunAfterEventDrain(
            &task,
            run,
            null,
            null,
        ));
        try std.testing.expectEqual(if (local_gap) @as(?EventProjectionFailure, .consumer_rejected) else null, run.event_projection_failure);
        try std.testing.expectEqual(RunOutcome.completed, productTerminalFacts(run).?.outcome);
        try std.testing.expectEqual(@as(usize, 0), run.output_segment.list.items.len);
        try std.testing.expect(run.first_event_rejection == null);
    }
}
