//! MetaWork Agent Runtime over the bundle-owned typed SDK and ABI v1.
//! Core callbacks validate through the SDK, retain only Agent-owned data, and
//! feed a bounded sink. No callback calls WebView or registers desktop tools.

const std = @import("std");
const multimodal = contract.multimodal;
const builtin = @import("builtin");
const sdk = @import("metask_agentcore");
const contract = @import("agent_contract");
const surface = contract.surface;
const session_surface = surface;
const session_shared_access = contract.shared_access;
const session_permission_facts = surface.permission_facts;
pub const permission_facts = session_permission_facts;
const wire = sdk.types;
const event_pump = @import("event_pump");
const catalog = @import("agent_catalog");
const mcp_runtime = @import("agent_mcp_runtime");
const mcp_catalog = @import("agent_mcp_catalog");
const checkpoint = @import("agent_checkpoint");
const checkpoint_restore = @import("agent_checkpoint_restore");
const session_control = contract.control;
const session_model_error = contract.model_error;
const session_environment_fault = contract.environment_fault;
const session_saved_session = contract.saved_session;
const session_saved_change = contract.saved_change;
const core_identity = @import("agentcore_identity");
const session_wire = contract.wire;
const capabilities = contract.capabilities;
const session_binding = @import("session/binding.zig");
const model_binding = @import("agent_model_binding");
const ModelBinding = model_binding.ModelBinding;
// Intentional same-module cycle: Runtime owns the runtime lifecycle while
// Session remains the composition root for the Session-bound domain object.
const session_runtime = @import("session/runtime.zig");
const session_prompt = @import("session/prompt.zig");
const session_guidance = @import("session/guidance.zig");
const image_generation = contract.image_generation;
const generate_image = contract.generate_image;
const media_job = contract.media_job;
const generate_video = contract.generate_video;
const generate_audio = contract.generate_audio;
const present_files = @import("agent_present_files");
const output_receipt = @import("agent_output_receipt");
const image_http = @import("agent_http_transport");

pub const Protocol = surface.Protocol;
pub const stream_retry_budget = surface.stream_retry_budget;
pub const max_submitted_inputs = surface.max_submitted_inputs;
pub const max_submitted_input_bytes = surface.max_submitted_input_bytes;
pub const PermissionModeUpdate = surface.PermissionModeUpdate;
pub const ConversationBounds = surface.ConversationBounds;
pub const RewindRefusal = surface.RewindRefusal;
pub const RewindOutcome = surface.RewindOutcome;
pub const RewindSaved = surface.RewindSaved;
pub const InstructionDocument = surface.InstructionDocument;
pub const Instructions = surface.Instructions;
pub const InstructionsApplied = surface.InstructionsApplied;
pub const ReasoningEffort = surface.ReasoningEffort;
pub const max_instruction_text_bytes = surface.max_instruction_text_bytes;
pub const max_instruction_path_bytes = surface.max_instruction_path_bytes;
pub const McpActivationUnavailableReason = surface.McpActivationUnavailableReason;
pub const McpActivationOutcome = surface.McpActivationOutcome;
pub const WorkspaceTrust = surface.WorkspaceTrust;
pub const WorkspaceInput = surface.WorkspaceInput;
pub const OperationIdFloor = surface.OperationIdFloor;
pub const SkillPolicyInput = surface.SkillPolicyInput;
pub const SessionOpenOptions = surface.SessionOpenOptions;
pub const SavedSession = surface.SavedSession;
pub const SessionRestoreOptions = surface.SessionRestoreOptions;
pub const CloseOutcome = surface.CloseOutcome;
pub const BeginRunFailure = surface.BeginRunFailure;
pub const RunInput = surface.RunInput;
pub const SelectedSkill = surface.SelectedSkill;
pub const PendingUiRequest = surface.PendingUiRequest;
pub const SessionSnapshot = surface.SessionSnapshot;
pub const ImageGenerationRunInput = surface.ImageGenerationRunInput;
pub const ImageGenerationTestOptions = surface.ImageGenerationTestOptions;
pub const Error = surface.Error;

pub const ImageGenerationTestBinding = image_generation.BindingInput;
pub const ImageGenerationOutput = image_generation.Output;
pub const ImageGenerationOutputResult = image_generation.OutputResult;
pub const ImageGenerationOutputFailure = image_generation.OutputFailure;
pub const ImageGenerationCancellation = image_http.Cancellation;
pub const ImageGenerationReceipt = image_generation.Receipt;
pub const ImageGenerationFormat = image_generation.Format;
pub const ImageGenerationLimits = image_generation.Limits;
pub const image_generation_limits = image_generation.production_limits;
pub const ImageGenerationCredentialReader = image_generation.CredentialReader;
pub const MediaJobInput = media_job.Input;
pub const MediaJobOutcome = media_job.Outcome;
pub const MediaJobReceipt = media_job.Receipt;
pub const MediaJobOutput = media_job.Output;
pub const MediaJobKind = media_job.Kind;
pub const MediaJobLeft = media_job.Left;
pub const MediaJobId = media_job.Id;
pub const submittedMediaJob = media_job.submitted;
pub const max_media_job_file_bytes = media_job.max_file_bytes;

const RunImage = struct {
    binding: image_generation.OwnedBinding,
    transport: image_http.Transport,
    images: ?view_image.Reader = null,

    fn deinit(self: *RunImage, allocator: std.mem.Allocator) void {
        self.binding.deinit(allocator);
        self.* = undefined;
    }
};

pub const OwnedCoreEvent = event_pump.OwnedCoreEvent;
pub const OutputReceipt = output_receipt.OutputReceipt;
pub const OutputKind = output_receipt.Kind;
pub const mcp_manage = contract.mcp_manage;
pub const McpManageInput = mcp_manage.Input;
pub const McpManageSubmission = mcp_manage.Submission;
pub const McpManageAnswer = mcp_manage.Answer;
pub const McpManageRunIdentity = mcp_manage.RunIdentity;
pub const parseMcpManage = mcp_manage.parse;
pub const scheduled_tasks = contract.scheduled_tasks;
pub const separate_task = contract.separate_task;
pub const ScheduledTasksInput = scheduled_tasks.Input;
pub const manage_memory = contract.manage_memory;
pub const ManageMemoryInput = manage_memory.Input;
pub const search_knowledge = contract.search_knowledge;
pub const read_office = contract.read_office;
pub const load_python_runtime = contract.load_python_runtime;
pub const view_image = @import("agent_contract").view_image;
pub const FileDeliveryInput = present_files.Input;
pub const FileDeliveryInspection = present_files.Inspection;
pub const max_outputs_per_run = contract.max_outputs_per_run;
pub const outputTool = contract.outputTool;
pub const generationTool = contract.generationTool;
pub const max_shown_outputs_per_run = contract.max_shown_outputs_per_run;
pub const max_generated_outputs_per_run = contract.max_generated_outputs_per_run;
pub const MultimodalInputLimits = multimodal.InputLimits;
pub const multimodal_input_limits = multimodal.input_limits;
comptime {
    std.debug.assert(stream_retry_budget > 0);
    std.debug.assert(stream_retry_budget <= wire.MAX_STREAM_RETRY_BUDGET_V1);
}
pub const Status = sdk.Status;
pub const StopReason = sdk.StopReason;
pub const HostFailure = session_control.HostFailure;
pub const TerminationEffect = session_control.TerminationEffect;
const UiRequest = sdk.UiRequest;
pub const PermissionChoice = sdk.protocol.PermissionChoice;
pub const PermissionDecision = sdk.protocol.PermissionDecision;
pub const PermissionDecisionSource = sdk.protocol.PermissionDecisionSource;
pub const PermissionCallbackOutcome = sdk.protocol.PermissionCallbackOutcome;
pub const PermissionProvenance = sdk.protocol.PermissionProvenance;
pub const PermissionToolNamespace = sdk.protocol.PermissionToolNamespace;

pub const hostToolPermissionContext = capabilities.hostToolPermissionContext;
pub const RunState = sdk.protocol.RunState;
pub const RunStatePhase = sdk.protocol.RunStatePhase;
pub const CatalogHealth = catalog.Health;
pub const CatalogIssueCode = catalog.IssueCode;
pub const CatalogIssueKind = catalog.IssueKind;
pub const CatalogResourceReason = catalog.ResourceReason;
pub const CatalogSourceScope = catalog.SourceScope;
pub const CatalogIssue = catalog.Issue;
pub const CatalogSkill = catalog.Skill;
pub const CatalogProjection = catalog.Projection;
pub const CatalogLease = catalog.Lease;
pub const CatalogAcquisition = catalog.Acquisition;
pub const CatalogQuery = catalog.Query;
pub const CatalogSourceLifetime = catalog.SourceLifetime;
pub const CatalogSource = catalog.Source;
pub const CatalogQueryTarget = catalog.QueryTarget;
pub const McpCatalogProjection = mcp_catalog.Projection;
pub const McpCatalogServer = mcp_catalog.Server;
pub const McpCatalogTool = mcp_catalog.Tool;
pub const McpCatalogIssue = mcp_catalog.Issue;
pub const McpSelection = mcp_catalog.Selection;
pub const McpSelector = mcp_catalog.Selector;
pub const McpServerAllowlist = mcp_catalog.ServerAllowlist;
pub const McpActivation = mcp_catalog.Activation;
pub const McpActivationState = mcp_catalog.ActivationState;
pub const McpActivationServer = mcp_catalog.ActivationServer;
pub const McpActivationTool = mcp_catalog.ActivationTool;
pub const McpActivationServerState = mcp_catalog.ActivationServerState;
pub const McpRuntimeInput = mcp_runtime.Input;
pub const McpServerInput = mcp_runtime.ServerInput;
pub const McpTransportKind = mcp_runtime.TransportKind;
pub const McpNegotiationPolicy = mcp_runtime.NegotiationPolicy;
pub const mcpBindingIdentity = mcp_runtime.bindingIdentity;

pub const SessionState = session_control.SessionState;
pub const ExternalInterruption = session_control.ExternalInterruption;
pub const CallbackFailure = session_control.CallbackFailure;
pub const EventPumpFailure = session_control.EventPumpFailure;
pub const EventConsumerNotificationFailure = session_control.EventConsumerNotificationFailure;
pub const TerminationSignal = session_control.TerminationSignal;
pub const TerminalFailure = session_control.TerminalFailure;
pub const SessionDisposition = session_control.SessionDisposition;
pub const DurableBudgetObservation = session_control.DurableBudgetObservation;
pub const TerminalResult = session_control.TerminalResult;
pub const TerminalReceipts = session_control.TerminalReceipts;
pub const tool_route_digest_bytes = session_control.tool_route_digest_bytes;
pub const toolRouteDigest = session_control.toolRouteDigest;
pub const ModelError = session_control.ModelError;
pub const EnvironmentFault = session_control.EnvironmentFault;
pub const CallbackRejection = session_control.CallbackRejection;
pub const CoreEventKind = session_control.CoreEventKind;
pub const core_manifest_sha256 = core_identity.manifest_sha256;
pub const core_abi_revision: u16 = core_identity.abi_revision;
pub const InputCounts = session_control.InputCounts;
pub const InputObservation = session_control.InputObservation;
pub const InputRejection = session_control.InputRejection;
pub const InputSubmission = session_control.InputSubmission;
pub const CompactOutcome = session_control.CompactOutcome;
pub const CompactTerminalResult = session_control.CompactTerminalResult;
pub const TerminationRequestResult = session_control.TerminationRequestResult;
pub const EventReadyNotification = session_control.EventReadyNotification;
pub const EventReadyNotifier = session_control.EventReadyNotifier;
pub const PermissionMode = session_control.PermissionMode;
pub const ShellPolicy = session_control.ShellPolicy;

pub const PermissionRequest = sdk.PermissionRequest;
pub const ParsedPermissionRequest = session_wire.ParsedPermissionRequest;
pub const decodePermissionRequest = session_wire.decodePermissionRequest;
const decodeUiRequest = session_wire.decodeUiRequest;
pub const decodeCoreEvent = session_wire.decodeCoreEvent;
const permissionModeCode = session_wire.permissionModeCode;
const shellPolicyCode = session_wire.shellPolicyCode;
pub const RunControl = session_binding.RunControl;
pub const RunControlLease = session_binding.RunControlLease;
const SessionControlBlock = session_binding.SessionControlBlock;
pub const Runtime = session_runtime.Runtime;
pub const checkPermissionRules = session_runtime.checkPermissionRules;

pub const saved_session = session_saved_session;
pub const saved_change = session_saved_change;
pub const session_handoff = contract.handoff;
pub const SessionDirectories = saved_session.Directories;
/// `saved_session.describeDirectories` over the installed AgentCore, for a
/// process that has no Runtime.
pub fn describeSessionDirectories(allocator: std.mem.Allocator) saved_session.DirectoriesError!SessionDirectories {
    return saved_session.describeDirectories(allocator, sdk.Api.discover() catch return error.DirectoriesUnavailable);
}

pub const McpConfigurationApplyOutcome = surface.McpConfigurationApplyOutcome;

pub const CheckpointLimits = checkpoint.Limits;
pub const CheckpointSink = checkpoint.Sink;
pub const CheckpointSinkWriteResult = checkpoint.SinkWriteResult;
pub const CheckpointOutcome = checkpoint.Outcome;
pub const CheckpointSuccess = checkpoint.Success;
pub const CheckpointFailure = checkpoint.Failure;
pub const CheckpointFailureReason = checkpoint.FailureReason;
pub const CheckpointDescription = checkpoint.Description;
pub const ContextUsage = checkpoint.ContextUsage;
pub const CheckpointLogicalSessionOrigin = checkpoint.LogicalSessionOrigin;
pub const CheckpointSessionLifecycle = checkpoint.SessionLifecycle;
pub const CheckpointDurableBudgetOutcome = checkpoint.DurableBudgetOutcome;
pub const CheckpointRestoreHealth = checkpoint.RestoreHealth;
pub const CheckpointSource = checkpoint_restore.Source;
pub const CheckpointSourceReadResult = checkpoint_restore.SourceReadResult;
pub const CheckpointRestoreExpectation = checkpoint_restore.Expectation;
pub const CheckpointRestoreReport = checkpoint_restore.Report;

pub const SessionRoute = struct {
    id: u64,
    session: *Session,
};

pub const BeginRunOutcome = union(enum) {
    run: Run,
    failure: BeginRunFailure,
};

/// The unique execution owner returned by `Session.beginRun`. This is a linear
/// value and must execute and deinitialize exactly once.
const port_impl = @import("session/port_impl.zig");

/// The Product-facing ports over this Runtime and its Sessions. The
/// declarations live in the contract module; these build the in-process
/// implementation of them.
pub const SessionPort = contract.port.SessionPort;
pub const RuntimePort = contract.port.RuntimePort;
pub const sessionPort = port_impl.sessionPort;
pub const runtimePort = port_impl.runtimePort;
pub const sessionBehind = port_impl.sessionBehind;

pub const Run = struct {
    session: *Session,
    run_id: u64,
    generation: u64,
    base_lease: RunControlLease,
    executed: bool = false,

    pub fn control(self: *const Run) RunControl {
        return .{
            .block = self.base_lease.block,
            .run_id = self.run_id,
            .generation = self.generation,
        };
    }

    pub fn execute(self: *Run) TerminalResult {
        std.debug.assert(!self.executed);
        self.executed = true;
        return self.session.executeBegunRun(self.run_id, self.generation);
    }

    pub fn deinit(self: *Run) void {
        std.debug.assert(self.executed);
        self.base_lease.deinit();
        self.* = undefined;
    }
};

pub const InputPart = multimodal.InputPart;
pub const ImageFormat = multimodal.ImageFormat;

const OwnedRunInput = union(enum) {
    multimodal: multimodal.OwnedInput,
    text: []u8,
    /// The visible message and Product's note on the lost turn, sent as the
    /// Run's one Host context block; `block` points into `storage`.
    recovery: struct {
        storage: []u8,
        text_len: usize,
        block: sdk.types.ContextBlockV1,
    },
    continue_history,
    goal: []u8,
    skill: struct {
        skill_id: []u8,
        catalog_revision: []u8,
        argument_values: [][]const u8,
        encoding_scratch: []u8,
    },

    fn init(
        allocator: std.mem.Allocator,
        input: RunInput,
        max_input_bytes: usize,
        input_budget: *multimodal.Budget,
    ) (Error || std.mem.Allocator.Error)!OwnedRunInput {
        return switch (input) {
            .multimodal => |value| .{ .multimodal = try multimodal.OwnedInput.init(
                allocator,
                value.parts,
                value.selected_skill,
                max_input_bytes,
                input_budget,
            ) },
            .text => |text| {
                if (text.len > max_input_bytes) return error.RunInputTooLarge;
                if (!std.unicode.utf8ValidateSlice(text))
                    return error.InvalidRunInput;
                return .{ .text = try allocator.dupe(u8, text) };
            },
            .recovery => |recovery| {
                if (recovery.text.len > max_input_bytes) return error.RunInputTooLarge;
                if (recovery.text.len == 0 or !std.unicode.utf8ValidateSlice(recovery.text))
                    return error.InvalidRunInput;
                surface.validateRecoveryNote(recovery.note) catch return error.InvalidRunInput;
                const storage = try allocator.alloc(u8, recovery.text.len + recovery.note.len);
                @memcpy(storage[0..recovery.text.len], recovery.text);
                @memcpy(storage[recovery.text.len..], recovery.note);
                var block = std.mem.zeroes(sdk.types.ContextBlockV1);
                block.struct_size = @sizeOf(sdk.types.ContextBlockV1);
                block.label = sdk.bytesView(surface.recovery_note_label);
                block.text = sdk.bytesView(storage[recovery.text.len..]);
                return .{ .recovery = .{ .storage = storage, .text_len = recovery.text.len, .block = block } };
            },
            .continue_history => .continue_history,
            .goal => |objective| {
                if (objective.len > sdk.types.MAX_GOAL_OBJECTIVE_BYTES_V1) return error.RunInputTooLarge;
                if (objective.len == 0 or !std.unicode.utf8ValidateSlice(objective)) return error.InvalidRunInput;
                return .{ .goal = try allocator.dupe(u8, objective) };
            },
            .skill => |skill| {
                if (skill.skill_id.len == 0 or skill.catalog_revision.len == 0 or
                    !std.unicode.utf8ValidateSlice(skill.skill_id) or
                    !std.unicode.utf8ValidateSlice(skill.catalog_revision) or
                    skill.argument_values.len > sdk.protocol.MAX_SKILL_ARGUMENT_VALUES_V1)
                    return error.InvalidRunInput;
                var total = std.math.add(
                    usize,
                    skill.skill_id.len,
                    skill.catalog_revision.len,
                ) catch return error.RunInputTooLarge;
                for (skill.argument_values) |value| {
                    if (!std.unicode.utf8ValidateSlice(value))
                        return error.InvalidRunInput;
                    total = std.math.add(usize, total, value.len) catch
                        return error.RunInputTooLarge;
                    if (total > max_input_bytes) return error.RunInputTooLarge;
                }

                const skill_id = try allocator.dupe(u8, skill.skill_id);
                errdefer allocator.free(skill_id);
                const revision = try allocator.dupe(
                    u8,
                    skill.catalog_revision,
                );
                errdefer allocator.free(revision);
                const values = try allocator.alloc(
                    []const u8,
                    skill.argument_values.len,
                );
                errdefer allocator.free(values);
                var initialized: usize = 0;
                errdefer for (values[0..initialized]) |value|
                    allocator.free(value);
                for (skill.argument_values, values) |value, *copy| {
                    copy.* = try allocator.dupe(u8, value);
                    initialized += 1;
                }
                const scratch = try allocator.alloc(
                    u8,
                    sdk.protocol.MAX_SKILL_ARGUMENT_JSON_BYTES_V1,
                );
                errdefer {
                    secureZero(scratch);
                    allocator.free(scratch);
                }
                var fixed = std.heap.FixedBufferAllocator.init(scratch);
                const encoded = sdk.encodeSkillArguments(
                    fixed.allocator(),
                    values,
                ) catch |err| switch (err) {
                    error.InvalidArguments => return error.InvalidRunInput,
                    error.ResourceLimit => return error.RunInputTooLarge,
                    error.OutOfMemory => return error.RunInputTooLarge,
                };
                fixed.allocator().free(encoded);
                secureZero(scratch);
                return .{ .skill = .{
                    .skill_id = skill_id,
                    .catalog_revision = revision,
                    .argument_values = values,
                    .encoding_scratch = scratch,
                } };
            },
        };
    }

    fn deinit(self: *OwnedRunInput, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .multimodal => |*parts| parts.deinit(allocator),
            .text => |text| allocator.free(text),
            .recovery => |recovery| allocator.free(recovery.storage),
            .continue_history => {},
            .goal => |objective| allocator.free(objective),
            .skill => |skill| {
                allocator.free(skill.skill_id);
                allocator.free(skill.catalog_revision);
                for (skill.argument_values) |value| allocator.free(value);
                allocator.free(skill.argument_values);
                secureZero(skill.encoding_scratch);
                allocator.free(skill.encoding_scratch);
            },
        }
        self.* = undefined;
    }
};

/// The handle and exact default-deny grant set remain in the Agent owner.
/// A captured copy shares the original immutable catalog lease, not a query
/// of today's global catalog. Each copy must be consumed by deinit.
pub const SkillRestoreInputs = opaque {
    pub fn init(runtime: *Runtime, lease: *CatalogLease, policy: SkillPolicyInput) (Error || std.mem.Allocator.Error)!*SkillRestoreInputs {
        if (!catalog.belongsTo(lease, runtime)) return error.CatalogBindingMismatch;
        const storage = try runtime.allocator.create(SkillRestoreStorage);
        errdefer runtime.allocator.destroy(storage);
        storage.* = .{ .runtime = runtime, .lease = lease, .arena = std.heap.ArenaAllocator.init(runtime.allocator), .ids = &.{} };
        errdefer storage.arena.deinit();
        const allocator = storage.arena.allocator();
        const ids = try allocator.alloc([]const u8, policy.granted_skill_ids.len);
        for (policy.granted_skill_ids, ids) |id, *target| target.* = try allocator.dupe(u8, id);
        storage.ids = ids;
        try catalog.retain(lease);
        return @ptrCast(storage);
    }

    pub fn borrow(self: *const SkillRestoreInputs) struct { catalog: *CatalogLease, policy: SkillPolicyInput } {
        const storage: *const SkillRestoreStorage = @ptrCast(@alignCast(self));
        return .{ .catalog = storage.lease, .policy = .{ .granted_skill_ids = storage.ids } };
    }

    pub fn clone(self: *const SkillRestoreInputs) (Error || std.mem.Allocator.Error)!*SkillRestoreInputs {
        const storage: *const SkillRestoreStorage = @ptrCast(@alignCast(self));
        return init(storage.runtime, storage.lease, .{ .granted_skill_ids = storage.ids });
    }

    /// A current Host policy may revoke original grants, never add a grant or
    /// replace the original catalog with a broader one.
    pub fn narrow(self: *const SkillRestoreInputs, ceiling: SkillPolicyInput) (Error || std.mem.Allocator.Error)!*SkillRestoreInputs {
        const storage: *const SkillRestoreStorage = @ptrCast(@alignCast(self));
        const ids = try storage.runtime.allocator.alloc([]const u8, storage.ids.len);
        defer storage.runtime.allocator.free(ids);
        var count: usize = 0;
        for (storage.ids) |id| {
            const allowed = for (ceiling.granted_skill_ids) |candidate| {
                if (std.mem.eql(u8, id, candidate)) break true;
            } else false;
            if (allowed) {
                ids[count] = id;
                count += 1;
            }
        }
        return init(storage.runtime, storage.lease, .{ .granted_skill_ids = ids[0..count] });
    }

    /// Consumes this copy even if the final Core catalog release fails.
    pub fn deinit(self: *SkillRestoreInputs) Error!void {
        const storage: *SkillRestoreStorage = @ptrCast(@alignCast(self));
        const allocator = storage.runtime.allocator;
        defer allocator.destroy(storage);
        defer storage.arena.deinit();
        try storage.runtime.releaseSkillCatalog(storage.lease);
    }
};

const SkillRestoreStorage = struct {
    runtime: *Runtime,
    lease: *CatalogLease,
    arena: std.heap.ArenaAllocator,
    ids: []const []const u8,
};

pub const SessionRestoreInputs = struct {
    skill: ?*SkillRestoreInputs,
    permission_mode: PermissionMode,
    shell_policy: ShellPolicy,

    pub fn deinit(self: *SessionRestoreInputs) Error!void {
        defer self.* = undefined;
        if (self.skill) |inputs| try inputs.deinit();
    }
};

pub const SessionRestoreRoute = struct {
    id: u64,
    session: *Session,
    report: CheckpointRestoreReport,
};

const default_event_limits: event_pump.Limits = .{ .session_slots = 1 };
pub const SharedSessionsRules = session_runtime.SharedSessionsRules;
/// Tests only: what every Session is made with.
pub const base_prompt_profile_for_testing = &@import("session/prompt.zig").base_profile;
pub const sharedSessionsRules = session_runtime.sharedSessionsRules;
pub const permissionRuleTextsForTesting = session_runtime.permissionRuleTextsForTesting;

pub const SharedSessions = struct {
    /// Absolute, and where it really is: no link is followed to judge it.
    directory: []const u8,
    writer_product: []const u8,
    /// What closes the directory to built-in Write and Edit, as
    /// `protected_write_patterns` are written, one for each of its names. A
    /// command that spells one is routed to MetaWork like one with a sensitive
    /// word. A Runtime that cannot give AgentCore every rule is not created.
    write_patterns: []const []const u8,
};

pub const Limits = struct {
    /// Absolute AgentCore state root, borrowed during Runtime creation.
    state_dir: ?[]const u8 = null,
    /// Where Sessions that keep a transcript are saved for another product to
    /// continue, and how AgentCore names this one as their writer. Borrowed
    /// during Runtime creation. Null leaves AgentCore's own choice, which no
    /// Session without a transcript uses.
    shared_sessions: ?SharedSessions = null,
    /// See `checkpoint.large_copy_bytes`. Less for a test alone.
    large_copy_bytes: u64 = checkpoint.large_copy_bytes,
    /// Absolute path patterns no built-in Write or Edit may target, in
    /// AgentCore's path syntax after its filesystem-root anchor: `*` within
    /// one segment, `**` across segments. Every Session this Runtime opens
    /// carries them as deny rules, in every permission mode. Borrowed during
    /// Runtime creation.
    protected_write_patterns: []const []const u8 = &.{},
    /// Words that name a sensitive location in a command's text. An
    /// interactive Session asks for every Bash command containing one, so
    /// MetaWork decides it; the match is literal (case and spelling as
    /// written), so it routes commands and is not a boundary. Borrowed during
    /// Runtime creation.
    sensitive_command_words: []const []const u8 = &.{},
    log_sink: ?@import("metawork_log_contract").Sink = null,
    max_sessions: usize,
    /// Consumed exactly once during successful Agent Runtime construction.
    /// Build this input before Runtime init so attributable MCP preparation
    /// failures can select the ordinary empty Runtime path.
    mcp_input: ?*McpRuntimeInput = null,
    max_prompt_bytes: usize = 1024 * 1024,
    /// Runtime-wide owned parts and encoded bytes, including concurrent prepareRun calls.
    max_multimodal_input_bytes: usize = 64 * 1024 * 1024,
    event_capacity: usize = 512,
    event_bytes: usize = default_event_limits.global_bytes,
    per_session_event_capacity: usize = 128,
    per_session_event_bytes: usize = default_event_limits.per_session_bytes,
    control_reserved_capacity: usize = 64,
    control_reserved_bytes: usize = 2 * 1024 * 1024,
    per_session_control_reserved_capacity: usize = 16,
    per_session_control_reserved_bytes: usize = 512 * 1024,
    max_event_bytes: usize = default_event_limits.max_event_bytes,
    max_ui_request_bytes: usize = 256 * 1024,
    max_ui_response_bytes: usize = 256 * 1024,
    /// ViewImage working memory, Runtime-wide: room for two images being
    /// read at once and many described. A call waits for its share, and so
    /// does a GenerateImage call for each picture it reads.
    vision_memory_bytes: usize = view_image.memory_bytes,
    max_terminal_diagnostic_bytes: usize = 512,
    event_ready_notifier: ?EventReadyNotifier = null,
    /// Every Session and route id this Runtime issues is above this.
    ///
    /// Zero in process, which is what it has always been. A Runtime started
    /// in a fresh execution process after another one died needs a range of
    /// its own: Product routes events to a Task by route id, and Tasks it has
    /// not touched since still hold the dead process's ids.
    session_id_floor: u64 = 0,
};

const max_core_session_id_bytes: usize = @intCast(wire.MAX_SESSION_ID_BYTES_V1);

pub const CoreSessionIdentity = union(enum) {
    unbound,
    bound: struct {
        len: usize,
        bytes: [max_core_session_id_bytes]u8,
    },
    failed,
};

/// A ViewImage or SearchKnowledge call in progress, as the Session keeps it
/// to stop it.
const HttpCall = struct {
    node: std.DoublyLinkedList.Node = .{},
    cancellation: *contract.CompletionCancellation,
};

/// The entry of each call in `list`, a list of `T.node`s.
fn calls(comptime T: type, list: *const std.DoublyLinkedList) CallIterator(T) {
    return .{ .next_node = list.first };
}

fn CallIterator(comptime T: type) type {
    return struct {
        next_node: ?*std.DoublyLinkedList.Node,
        fn next(self: *@This()) ?*T {
            const node = self.next_node orelse return null;
            self.next_node = node.next;
            return @alignCast(@fieldParentPtr("node", node));
        }
    };
}

/// What a Run holds for one tool whose generation is a job of the gateway's.
const MediaJobs = struct {
    /// Null for a Run that may not use the tool.
    input: ?MediaJobInput = null,
    /// A call of this Run submitted a job whose file it did not get: no other
    /// job of the tool is submitted, so none is charged twice.
    uncertain: bool = false,
    /// The tool's calls in progress, `image_generation.Call`s.
    calls: std.DoublyLinkedList = .{},
};

pub const Session = struct {
    agent_runtime: *Runtime,
    image_fixture_binding: ?image_generation.OwnedBinding = null,
    run_image: ?RunImage = null,
    /// Files the generation tools saved this Run, and the calls
    /// that may still save one.
    generated: usize = 0,
    /// GenerateImage calls in progress, `image_generation.Call`s: tracked to
    /// stop them, never counted against anything.
    image_calls: std.DoublyLinkedList = .{},
    run_office: ?read_office.Input = null,
    office_calls: [2]?*std.atomic.Value(bool) = @splat(null),
    run_vision: ?view_image.Input = null,
    vision_usage: view_image.Usage = .{},
    /// ViewImage calls in progress, `HttpCall`s.
    vision_calls: std.DoublyLinkedList = .{},
    /// Only Runs with a space to search have it.
    run_knowledge: ?search_knowledge.Input = null,
    /// SearchKnowledge calls in progress, `HttpCall`s.
    knowledge_calls: std.DoublyLinkedList = .{},
    run_delivery: ?FileDeliveryInput = null,
    run_mcp_manage: ?McpManageInput = null,
    /// Only Runs someone is there to answer have it.
    run_scheduled_tasks: ?ScheduledTasksInput = null,
    /// The ManageScheduledTasks call waiting for the Host's answer: one at
    /// a time per Session, the next waits for it.
    scheduled_tasks_wait: ?ScheduledTasksWait = null,
    scheduled_tasks_next_request: u64 = 0,
    /// Only Runs that use memory have it: interactive, with memory on.
    run_memory: ?ManageMemoryInput = null,
    /// The ManageMemory call waiting for the Host's answer: one at a time
    /// per Session, the next waits for it.
    memory_wait: ?MemoryWait = null,
    memory_next_request: u64 = 0,
    /// The LoadPythonRuntime call that waits for the Host's answer.
    python_wait: ?PythonWait = null,
    python_next_request: u64 = 0,
    /// A Run without memory or without a space to search: the run constraints
    /// that leave those tools out, as Core reads them. Owned; null for a Run
    /// with both.
    run_constraints_json: ?[]u8 = null,
    video_jobs: MediaJobs = .{},
    audio_jobs: MediaJobs = .{},
    /// The distinct paths this Run's presentations showed, as the SHA-256
    /// of each path, and the new paths calls are checking now: together never
    /// more than a Run may show. A path that is not shown takes no room.
    presented_paths: std.ArrayList([32]u8) = .empty,
    presenting: usize = 0,
    /// File tool calls whose receipts wait for Core's tool result, each
    /// matched by the exact result the model got. In call order.
    pending_outputs: std.ArrayList(PendingOutputs) = .empty,
    /// Their receipts, in the same order.
    pending_receipts: std.ArrayList(OutputReceipt) = .empty,
    next_pending_outputs: u64 = 0,
    /// The latest receipt of each path this Run made an output.
    shown_outputs: std.ArrayList(OutputReceipt) = .empty,
    delivery_calls: [present_files.max_active_calls]?*std.atomic.Value(bool) = @splat(null),
    id: u64,
    task_id: u64,
    provider_id: []u8,
    protocol: Protocol,
    raw: ?*wire.SessionHandle = null,
    workspace_root: []u8,
    workspace_home: []u8,
    workspace_epoch: []u8,
    control_block: *SessionControlBlock,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    state: SessionState = .idle,
    next_run_id: u64 = 0,
    next_run_generation: u64 = 0,
    active_run_id: u64 = 0,
    active_run_generation: u64 = 0,
    next_compact_id: u64 = 0,
    active_compact_id: u64 = 0,
    compact_started: bool = false,
    compact_done: bool = true,
    compact_cancel_requested: bool = false,
    compact_interruption: ?ExternalInterruption = null,
    compact_abort_status: ?sdk.Status = null,
    raw_compact_abort_status_code: ?u32 = null,
    compact_terminal_diagnostic: ?[]u8 = null,
    compact_terminal_diagnostic_len: usize = 0,
    compact_terminal_diagnostic_truncated: bool = false,
    run_started: bool = false,
    core_call_in_progress: bool = false,
    abort_calls_in_progress: usize = 0,
    credential_updates_in_progress: usize = 0,
    /// Requests for this Session being declined.
    declines_in_progress: usize = 0,
    /// AgentCore was asked to let go of it, and has not refused.
    letting_go: bool = false,
    input_calls_in_progress: usize = 0,
    input_ready: bool = false,
    input_window_started: bool = false,
    live_permission_target: ?PermissionMode = null,
    permission_update_in_progress: bool = false,
    submitted_inputs: session_control.SubmittedInputs = .{},
    input_counts: ?InputCounts = null,
    run_done: bool = true,
    run_input: ?OwnedRunInput = null,
    terminal_diagnostic: ?[]u8 = null,
    terminal_diagnostic_len: usize = 0,
    terminal_diagnostic_truncated: bool = false,
    model_error: ?ModelError = null,
    environment_fault: ?session_control.EnvironmentFault = null,
    output_segment: ?struct { index: u32, turn: u32, group: u32, bytes: u64 = 0 } = null,
    last_output_index: ?u32 = null,
    terminal_phase: ?RunStatePhase = null,
    callback_fatal_observed: bool = false,
    termination_signal: ?TerminationSignal = null,
    first_callback_rejection: ?CallbackRejection = null,
    first_host_failure: ?HostFailure = null,
    controlled_callback_close: ?ExternalInterruption = null,
    close_interruption: ExternalInterruption = .session_close,
    abort_status: ?sdk.Status = null,
    raw_abort_status_code: ?u32 = null,
    abort_retry_pending: bool = false,
    abort_retried_after_start: bool = false,
    dependency_contract_failure: bool = false,
    file_changes_lost: std.atomic.Value(bool) = .init(false),
    event_delivery_stopped: std.atomic.Value(bool) = .init(false),
    event_delivery_lost: std.atomic.Value(bool) = .init(false),
    shell_policy: ShellPolicy = .disabled,
    skill_restore_inputs: ?*SkillRestoreInputs = null,
    /// The MCP tools this Session selected, each with its server and what the
    /// server listed last. Replaced only while the Session is idle (the
    /// Runtime applies a selection then), read by the permission callback.
    mcp_tools: mcp_runtime.tool_observation.SessionTools = .{},
    /// AgentCore also saves this Session for other products.
    saved: bool = false,
    /// The id it is saved under, when it is.
    saved_id: ?[24]u8 = null,
    /// The Host's last Run and compaction when the Session was opened, where
    /// AgentCore did not know of them; else zero.
    opened_at: checkpoint.OperationIds = .{ .last_run_id = 0, .last_compact_id = 0 },
    /// See `checkpoint.Expectation.left_out_run_id`.
    left_out_run_id: u64 = 0,
    core_session_identity: CoreSessionIdentity = .unbound,
    cancel_requested: bool = false,
    active_refs: usize = 0,
    active_callback_refs: usize = 0,
    ui_active: bool = false,
    ui_request_id: u64 = 0,
    last_event_sequence: std.atomic.Value(u64) = .init(0),
    ui_preceding_event_sequence: u64 = 0,
    ui_input_adopted_count: u32 = 0,
    ui_answered: bool = false,
    /// `cancelUiRequest` ended this one request. Set and read under the
    /// lock like `ui_answered`; the next request starts without it.
    ui_request_cancelled: bool = false,
    ui_request_json: ?[]u8 = null,
    /// What the Agent established about the waiting request's target.
    ui_request_facts: surface.PermissionFacts = .{},
    ui_raised_boot_ms: u64 = 0,
    ui_request_value: ?*const sdk.UiRequest = null,
    ui_response_json: ?[]u8 = null,
    close_finished: bool = false,
    close_failed: bool = false,
    /// The kinds `noteDropped` has logged, as hashes. Only AgentCore's event
    /// callback touches them, and it is serialized within a Session.
    dropped_kinds: [16]u64 = @splat(0),
    dropped_kind_count: usize = 0,

    pub fn lock(self: *Session) void {
        self.mutex.lockUncancelable(self.agent_runtime.io);
    }

    pub fn unlock(self: *Session) void {
        self.mutex.unlock(self.agent_runtime.io);
    }

    fn wait(self: *Session) void {
        self.condition.waitUncancelable(self.agent_runtime.io, &self.mutex);
    }

    pub fn broadcast(self: *Session) void {
        self.condition.broadcast(self.agent_runtime.io);
    }

    /// Prepares an Agent Run after caller-owned admission. The caller owns queueing
    /// and must call exactly one of `beginRun` or `cancelPreparedRun`.
    pub fn prepareRun(
        self: *Session,
        input: RunInput,
    ) (Error || std.mem.Allocator.Error)!u64 {
        var image: ?RunImage = image: {
            self.lock();
            defer self.unlock();
            const fixture = if (self.image_fixture_binding) |*value| value else break :image null;
            break :image .{
                .binding = fixture.clone(self.agent_runtime.allocator) catch |err|
                    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRunInput,
                .transport = self.agent_runtime.image_test.?.transport,
            };
        };
        defer if (image) |*value| value.deinit(self.agent_runtime.allocator);
        return self.prepareRunOwnedTools(input, &image, null, null, null, null, null, null, null, null, null);
    }

    /// Freeze the Host-resolved tool inputs with the Run. A null input
    /// explicitly means unavailable; no Session fixture/default is consulted.
    pub fn prepareRunWithTools(
        self: *Session,
        input: RunInput,
        image_input: ?ImageGenerationRunInput,
        delivery_input: ?FileDeliveryInput,
        mcp_input: ?McpManageInput,
        video_input: ?MediaJobInput,
    ) (Error || std.mem.Allocator.Error)!u64 {
        return self.prepareRunWithVision(input, image_input, delivery_input, mcp_input, video_input, null);
    }

    pub fn prepareRunWithVision(self: *Session, input: RunInput, image_input: ?ImageGenerationRunInput, delivery_input: ?FileDeliveryInput, mcp_input: ?McpManageInput, video_input: ?MediaJobInput, vision: ?view_image.Input) (Error || std.mem.Allocator.Error)!u64 {
        return self.prepareRunWithReaders(input, image_input, delivery_input, mcp_input, video_input, vision, null);
    }

    pub fn prepareRunWithReaders(self: *Session, input: RunInput, image_input: ?ImageGenerationRunInput, delivery_input: ?FileDeliveryInput, mcp_input: ?McpManageInput, video_input: ?MediaJobInput, vision: ?view_image.Input, office: ?read_office.Input) (Error || std.mem.Allocator.Error)!u64 {
        return self.prepareRunWithSchedule(input, image_input, delivery_input, mcp_input, video_input, null, vision, office, null, null, null);
    }

    /// `memory` is the Run's ManageMemory capability: given, the Run may use
    /// memory; absent, ManageMemory is left out of the Run's tools. So is
    /// SearchKnowledge without `knowledge`.
    pub fn prepareRunWithSchedule(self: *Session, input: RunInput, image_input: ?ImageGenerationRunInput, delivery_input: ?FileDeliveryInput, mcp_input: ?McpManageInput, video_input: ?MediaJobInput, audio_input: ?MediaJobInput, vision: ?view_image.Input, office: ?read_office.Input, scheduled: ?ScheduledTasksInput, memory: ?ManageMemoryInput, knowledge: ?search_knowledge.Input) (Error || std.mem.Allocator.Error)!u64 {
        if (video_input) |video| video.validate(generate_video.tool) catch return error.InvalidRunInput;
        if (audio_input) |audio| audio.validate(generate_audio.tool) catch return error.InvalidRunInput;
        var image: ?RunImage = if (image_input) |value| .{
            .binding = image_generation.OwnedBinding.init(self.agent_runtime.allocator, value.binding) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidRunInput,
            .transport = value.transport,
            .images = value.images,
        } else null;
        defer if (image) |*value| value.deinit(self.agent_runtime.allocator);
        return self.prepareRunOwnedTools(input, &image, delivery_input, mcp_input, video_input, audio_input, vision, office, scheduled, memory, knowledge);
    }

    fn prepareRunOwnedTools(self: *Session, input: RunInput, image: *?RunImage, delivery: ?FileDeliveryInput, mcp_input: ?McpManageInput, video: ?MediaJobInput, audio: ?MediaJobInput, vision: ?view_image.Input, office: ?read_office.Input, scheduled: ?ScheduledTasksInput, memory: ?ManageMemoryInput, knowledge: ?search_knowledge.Input) (Error || std.mem.Allocator.Error)!u64 {
        var owned_input = try OwnedRunInput.init(
            self.agent_runtime.allocator,
            input,
            self.agent_runtime.max_prompt_bytes,
            &self.agent_runtime.multimodal_input_budget,
        );
        errdefer owned_input.deinit(self.agent_runtime.allocator);
        const terminal_diagnostic = try self.agent_runtime.allocator.alloc(
            u8,
            self.agent_runtime.max_terminal_diagnostic_bytes,
        );
        errdefer self.agent_runtime.allocator.free(terminal_diagnostic);
        self.lock();
        if (self.agent_runtime.shutting_down.load(.acquire)) {
            self.unlock();
            return error.RuntimeShuttingDown;
        }
        if (self.state == .closing or self.state == .closed) {
            self.unlock();
            return error.SessionClosing;
        }
        if (self.state == .poisoned) {
            self.unlock();
            return error.SessionPoisoned;
        }
        if (self.state != .idle) {
            self.unlock();
            return error.SessionNotIdle;
        }
        if (self.next_run_id == std.math.maxInt(u64)) {
            self.unlock();
            return error.RunIdExhausted;
        }
        if (self.next_run_generation == std.math.maxInt(u64)) {
            self.unlock();
            return error.RunGenerationExhausted;
        }
        // An idle Session must have completely quiesced the previous Run. Do
        // not reset these fields here: that would hide an unmatched abort or
        // an incomplete terminal transition.
        std.debug.assert(self.run_done);
        std.debug.assert(!self.run_started);
        std.debug.assert(!self.core_call_in_progress);
        std.debug.assert(self.abort_calls_in_progress == 0);
        std.debug.assert(self.input_calls_in_progress == 0);
        std.debug.assert(self.image_calls.first == null and self.vision_calls.first == null and self.knowledge_calls.first == null);
        std.debug.assert(self.video_jobs.calls.first == null and self.audio_jobs.calls.first == null);
        for (self.delivery_calls) |call| std.debug.assert(call == null);
        std.debug.assert(self.run_delivery == null);
        std.debug.assert(self.run_image == null);
        self.run_image = image.*;
        image.* = null;
        self.generated = 0;
        self.run_office = office;
        self.run_vision = vision;
        self.vision_usage = .{};
        self.run_delivery = delivery;
        self.run_mcp_manage = mcp_input;
        std.debug.assert(self.scheduled_tasks_wait == null);
        self.run_scheduled_tasks = scheduled;
        std.debug.assert(self.memory_wait == null and self.python_wait == null and self.run_constraints_json == null);
        self.run_memory = memory;
        self.run_knowledge = knowledge;
        // A Run without one of these leaves its tool out. What the Session
        // offers is read now, while it is idle. A describe that fails, or a
        // Core without the constrained entry, leaves the tool listed, and its
        // executor refuses every call.
        if ((memory == null or knowledge == null) and self.agent_runtime.api.session().runInputConstrained() != null)
            self.run_constraints_json = self.runConstraintsLocked(.{ .memory = memory == null, .knowledge = knowledge == null });
        std.debug.assert(self.video_jobs.input == null and self.audio_jobs.input == null);
        self.video_jobs = .{ .input = video };
        self.audio_jobs = .{ .input = audio };
        std.debug.assert(self.presenting == 0);
        self.presented_paths.clearRetainingCapacity();
        self.pending_outputs.clearRetainingCapacity();
        self.pending_receipts.clearRetainingCapacity();
        self.shown_outputs.clearRetainingCapacity();
        self.input_ready = false;
        self.input_window_started = false;
        self.submitted_inputs = .{};
        self.input_counts = null;
        self.next_run_id += 1;
        self.next_run_generation += 1;
        const run_id = self.next_run_id;
        self.active_run_id = run_id;
        self.active_run_generation = self.next_run_generation;
        self.run_started = false;
        self.core_call_in_progress = false;
        self.run_done = false;
        self.run_input = owned_input;
        self.terminal_diagnostic = terminal_diagnostic;
        self.terminal_diagnostic_len = 0;
        self.terminal_diagnostic_truncated = false;
        self.model_error = null;
        self.environment_fault = null;
        self.output_segment = null;
        self.last_output_index = null;
        self.terminal_phase = null;
        self.callback_fatal_observed = false;
        self.termination_signal = null;
        self.first_callback_rejection = null;
        self.first_host_failure = null;
        self.controlled_callback_close = null;
        self.abort_status = null;
        self.raw_abort_status_code = null;
        self.abort_retry_pending = false;
        self.abort_retried_after_start = false;
        self.dependency_contract_failure = false;
        self.file_changes_lost.store(false, .release);
        self.event_delivery_stopped.store(false, .release);
        self.event_delivery_lost.store(false, .release);
        self.cancel_requested = false;
        self.state = .queued;
        self.unlock();
        return run_id;
    }

    /// Installs the generation-checked termination control and transfers
    /// execution ownership from the caller to Agent. A successful call must be
    /// followed by exactly one `Run.execute` and `Run.deinit`.
    pub fn beginRun(self: *Session, run_id: u64) Error!Run {
        return switch (self.beginRunOutcome(run_id)) {
            .run => |run| run,
            .failure => |failure| failure.err,
        };
    }

    /// Typed worker handoff. Failure and disposition are captured under the
    /// same Session lock, before a concurrent close can destroy the Session.
    pub fn beginRunOutcome(self: *Session, run_id: u64) BeginRunOutcome {
        self.lock();
        if (run_id == 0 or run_id != self.active_run_id) {
            const failure = BeginRunFailure{
                .err = error.NoSuchRun,
                .session_disposition = self.dispositionLocked(),
            };
            self.unlock();
            return .{ .failure = failure };
        }
        if (self.state != .queued) {
            const begin_error: Error = switch (self.state) {
                .poisoned => error.SessionPoisoned,
                .closing, .closed => error.SessionClosing,
                .idle, .running, .waiting_ui, .queued, .compact_queued, .compacting, .checkpointing => error.NoSuchRun,
            };
            if ((self.state == .closing or self.state == .closed) and !self.run_done and
                !self.run_started)
                self.finishPreparedRunLocked();
            const failure = BeginRunFailure{
                .err = begin_error,
                .session_disposition = self.dispositionLocked(),
            };
            self.unlock();
            return .{ .failure = failure };
        }
        const generation = self.active_run_generation;
        std.debug.assert(generation != 0);
        const retained = self.control_block.tryRetain();
        std.debug.assert(retained);
        self.state = .running;
        self.run_started = true;
        self.core_call_in_progress = false;
        self.broadcast();
        self.unlock();
        _ = self.agent_runtime.notifyEventConsumer();
        return .{ .run = .{
            .session = self,
            .run_id = run_id,
            .generation = generation,
            .base_lease = .{
                .block = self.control_block,
                .run_id = run_id,
                .generation = generation,
            },
        } };
    }

    pub fn cancelPreparedRun(self: *Session, run_id: u64) Error!void {
        self.lock();
        // A rewind that went wrong poisons the Session with its Run prepared.
        const waiting = self.state == .queued or (self.state == .poisoned and !self.run_done and !self.run_started);
        if (run_id == 0 or run_id != self.active_run_id or !waiting) {
            self.unlock();
            return error.NoSuchRun;
        }
        self.finishPreparedRunLocked();
        self.unlock();
        _ = self.agent_runtime.notifyEventConsumer();
    }

    /// Reserves the Session's single operation slot for a caller-owned manual
    /// compact. The caller must either execute or cancel the reservation.
    pub fn prepareCompact(self: *Session) (Error || std.mem.Allocator.Error)!u64 {
        const diagnostic = try self.agent_runtime.allocator.alloc(
            u8,
            self.agent_runtime.max_terminal_diagnostic_bytes,
        );
        errdefer self.agent_runtime.allocator.free(diagnostic);
        self.lock();
        defer self.unlock();
        if (self.agent_runtime.shutting_down.load(.acquire))
            return error.RuntimeShuttingDown;
        if (self.credential_updates_in_progress != 0) return error.SessionNotIdle;
        switch (self.state) {
            .idle => {},
            .poisoned => return error.SessionPoisoned,
            .closing, .closed => return error.SessionClosing,
            .queued, .running, .waiting_ui, .compact_queued, .compacting, .checkpointing => return error.SessionNotIdle,
        }
        if (self.next_compact_id == std.math.maxInt(u64))
            return error.CompactIdExhausted;
        std.debug.assert(self.run_done);
        std.debug.assert(self.compact_done);
        std.debug.assert(!self.core_call_in_progress);
        std.debug.assert(self.abort_calls_in_progress == 0);
        self.next_compact_id += 1;
        self.active_compact_id = self.next_compact_id;
        self.compact_started = false;
        self.compact_done = false;
        self.compact_cancel_requested = false;
        self.compact_interruption = null;
        self.compact_abort_status = null;
        self.raw_compact_abort_status_code = null;
        self.compact_terminal_diagnostic = diagnostic;
        self.compact_terminal_diagnostic_len = 0;
        self.compact_terminal_diagnostic_truncated = false;
        self.dependency_contract_failure = false;
        self.state = .compact_queued;
        return self.active_compact_id;
    }

    pub fn cancelPreparedCompact(self: *Session, operation_id: u64) Error!void {
        self.lock();
        defer self.unlock();
        if (operation_id == 0 or operation_id != self.active_compact_id or
            self.state != .compact_queued)
            return error.NoSuchCompact;
        self.finishPreparedCompactLocked();
    }

    /// Called only by an executor worker after successful caller admission.
    pub fn executePreparedCompact(
        self: *Session,
        operation_id: u64,
    ) Error!CompactTerminalResult {
        self.lock();
        if (operation_id == 0 or operation_id != self.active_compact_id or
            self.state != .compact_queued)
        {
            self.unlock();
            return error.NoSuchCompact;
        }
        self.state = .compacting;
        self.compact_started = true;
        self.broadcast();
        if (self.compact_cancel_requested) {
            const terminal = self.finishCompactBeforeCoreCallLocked();
            self.unlock();
            return terminal;
        }
        self.core_call_in_progress = true;
        self.unlock();

        var result = std.mem.zeroes(wire.CompactResultV1);
        var diagnostic = emptyOwnedBytes();
        const status_code = self.agent_runtime.api.sessionControl().compact()(
            self.raw,
            operation_id,
            &result,
            &diagnostic,
        );
        const typed_status = sdk.Status.fromCode(status_code) catch null;
        const diagnostic_valid = self.copyCompactDiagnostic(diagnostic);
        releaseOwned(self.agent_runtime.api, &diagnostic);

        self.lock();
        self.core_call_in_progress = false;
        while (self.abort_calls_in_progress != 0) self.wait();
        var failure: ?TerminalFailure = null;
        var outcome: ?CompactOutcome = null;
        const copy = self.savedCopy(result.transcript_outcome_code, result.transcript_error_code);
        if (!diagnostic_valid) {
            self.dependency_contract_failure = true;
        } else if (typed_status) |status| {
            const disposition = compactStatusDisposition(status);
            if (disposition == null) {
                self.dependency_contract_failure = true;
            } else if (status == .ok) {
                if (result.struct_size != @sizeOf(wire.CompactResultV1) or
                    result.window_tokens == 0 or result.window_tokens > std.math.maxInt(u32) or
                    result.manual_compact_threshold != result.window_tokens / 2 or
                    copy == null or
                    !allZero(&result.reserved))
                {
                    self.dependency_contract_failure = true;
                } else {
                    outcome = compactOutcome(result.outcome_code) catch invalid: {
                        self.dependency_contract_failure = true;
                        break :invalid null;
                    };
                }
            } else {
                failure = .abi_status;
                if (disposition.? == .poisoned) self.state = .poisoned;
            }
        } else {
            self.dependency_contract_failure = true;
        }
        if (self.compact_abort_status == .ok and
            (typed_status == null or typed_status.? != .ok or outcome != .aborted))
        {
            self.dependency_contract_failure = true;
        }
        if (self.dependency_contract_failure) {
            failure = .dependency_contract;
            self.state = .poisoned;
        }
        self.compact_started = false;
        self.compact_done = true;
        if (self.state != .closing and self.state != .poisoned) self.state = .idle;
        var terminal = self.takeCompactTerminalResultLocked(
            typed_status,
            status_code,
            outcome,
            if (outcome == null) null else &result,
            failure,
        );
        terminal.saved_copy = copy orelse .none;
        self.broadcast();
        self.unlock();
        return terminal;
    }

    pub fn requestCompactCancellation(
        self: *Session,
        operation_id: u64,
        interruption: ExternalInterruption,
    ) error{ NoSuchCompact, SessionClosing }!void {
        self.lock();
        if (operation_id == 0 or operation_id != self.active_compact_id or
            self.compact_done)
        {
            self.unlock();
            return error.NoSuchCompact;
        }
        if (self.state == .closing or self.state == .closed) {
            self.unlock();
            return error.SessionClosing;
        }
        if (self.compact_cancel_requested) {
            self.unlock();
            return;
        }
        self.compact_cancel_requested = true;
        self.compact_interruption = interruption;
        const should_abort = self.state == .compacting and self.core_call_in_progress;
        if (should_abort) self.abort_calls_in_progress += 1;
        self.unlock();
        if (should_abort) self.abortCompact(operation_id);
    }

    /// Rebinds the Session's internal immutable Skill snapshot. The caller
    /// serializes lease borrowing with replacement/release and may call this
    /// only while the Session is idle.
    pub fn refreshSkillCatalog(
        self: *Session,
        lease: *CatalogLease,
        skill_policy: SkillPolicyInput,
    ) (Error || std.mem.Allocator.Error)!void {
        if (!catalog.belongsTo(lease, self.agent_runtime) or
            !catalog.matchesSession(
                lease,
                self.workspace_root,
                self.workspace_home,
                self.workspace_epoch,
            ))
            return error.CatalogBindingMismatch;
        const policy_views = try self.agent_runtime.allocator.alloc(
            wire.BytesViewV1,
            skill_policy.granted_skill_ids.len,
        );
        defer self.agent_runtime.allocator.free(policy_views);
        const policy = session_wire.skillPolicy(
            skill_policy.granted_skill_ids,
            policy_views,
        ) catch return error.InvalidSkillPolicy;
        const replacement = try SkillRestoreInputs.init(self.agent_runtime, lease, skill_policy);
        var replacement_owned = true;
        defer if (replacement_owned) replacement.deinit() catch unreachable;
        self.lock();
        var locked = true;
        defer if (locked) self.unlock();
        if (self.credential_updates_in_progress != 0) return error.SessionNotIdle;
        if (self.agent_runtime.shutting_down.load(.acquire))
            return error.RuntimeShuttingDown;
        switch (self.state) {
            .idle => {},
            .queued, .running, .waiting_ui, .compact_queued, .compacting, .checkpointing => return error.SessionNotIdle,
            .poisoned => return error.SessionPoisoned,
            .closing, .closed => return error.SessionClosing,
        }
        var diagnostic = emptyOwnedBytes();
        const status_code = self.agent_runtime.api.skill().bindPolicy()(
            self.raw,
            catalog.rawHandle(lease),
            &policy,
            &diagnostic,
        );
        releaseOwned(self.agent_runtime.api, &diagnostic);
        const status = sdk.Status.fromCode(status_code) catch
            return self.failSkillUpdateContract();
        const disposition = skillUpdateStatusDisposition(status) orelse
            return self.failSkillUpdateContract();
        if (disposition == .poisoned) {
            self.state = .poisoned;
            return error.SessionPoisoned;
        }
        return switch (status) {
            .ok => {
                const previous = self.skill_restore_inputs;
                self.skill_restore_inputs = replacement;
                replacement_owned = false;
                self.unlock();
                locked = false;
                if (previous) |inputs| inputs.deinit() catch {
                    self.lock();
                    self.dependency_contract_failure = true;
                    self.state = .poisoned;
                    self.unlock();
                    return error.SessionPoisoned;
                };
            },
            .busy, .session_handoff_in_progress => error.SessionNotIdle,
            else => error.CatalogRefreshFailed,
        };
    }

    /// Withdraws Skill grants after a failed fresh query. The original catalog
    /// remains an owned snapshot; it is never presented as a fresh empty one.
    pub fn clearSkillPolicy(self: *Session) (Error || std.mem.Allocator.Error)!void {
        self.lock();
        const installed = self.skill_restore_inputs orelse {
            self.unlock();
            return;
        };
        if (installed.borrow().policy.granted_skill_ids.len == 0) {
            self.unlock();
            return;
        }
        const inputs = installed.clone() catch |err| {
            self.unlock();
            return err;
        };
        self.unlock();
        const result = self.refreshSkillCatalog(inputs.borrow().catalog, .{ .granted_skill_ids = &.{} });
        inputs.deinit() catch {
            self.lock();
            defer self.unlock();
            return self.failSkillUpdateContract();
        };
        return result;
    }

    pub fn skillPolicyMatches(self: *Session, lease: *CatalogLease, policy: SkillPolicyInput) bool {
        self.lock();
        defer self.unlock();
        const inputs = self.skill_restore_inputs orelse return false;
        const installed = inputs.borrow();
        if (installed.catalog != lease or installed.policy.granted_skill_ids.len != policy.granted_skill_ids.len) return false;
        for (installed.policy.granted_skill_ids, policy.granted_skill_ids) |old, current|
            if (!std.mem.eql(u8, old, current)) return false;
        return true;
    }

    /// Rebinds the model of this Session while it is idle. AgentCore rejects
    /// the same operation while a Run is active; the caller uses that busy
    /// result to keep model changes out of the in-flight Run path.
    pub fn setModel(self: *Session, model: []const u8) Error!void {
        model_binding.validateModel(model) catch
            return error.CoreCallFailed;
        self.lock();
        defer self.unlock();
        if (self.credential_updates_in_progress != 0) return error.SessionNotIdle;
        if (self.agent_runtime.shutting_down.load(.acquire))
            return error.RuntimeShuttingDown;
        switch (self.state) {
            .idle => {},
            .queued, .running, .waiting_ui, .compact_queued, .compacting, .checkpointing => return error.SessionNotIdle,
            .poisoned => return error.SessionPoisoned,
            .closing, .closed => return error.SessionClosing,
        }
        var diagnostic = emptyOwnedBytes();
        const status_code = self.agent_runtime.api.sessionControl().setModel()(
            self.raw,
            sdk.bytesView(model),
            &diagnostic,
        );
        releaseOwned(self.agent_runtime.api, &diagnostic);
        const status = sdk.Status.fromCode(status_code) catch
            return self.failModelUpdateContract();
        return switch (status) {
            .ok => {},
            .busy, .session_handoff_in_progress => error.SessionNotIdle,
            .invalid_argument => error.CoreCallFailed,
            .invalid_state => self.failModelUpdateContract(),
            else => error.CoreCallFailed,
        };
    }

    /// Renames this idle Session's saved copy, whose lock it holds.
    pub fn renameSaved(self: *Session, title: []const u8) std.mem.Allocator.Error!saved_change.Outcome {
        const function = self.agent_runtime.api.sessionControl().renameSession() orelse return .failed;
        const allocator = self.agent_runtime.allocator;
        const request = std.json.Stringify.valueAlloc(allocator, .{ .custom_title = title }, .{}) catch return error.OutOfMemory;
        defer allocator.free(request);
        self.lock();
        defer self.unlock();
        if (self.agent_runtime.shutting_down.load(.acquire)) return .busy;
        if (self.state != .idle or self.credential_updates_in_progress != 0) return .busy;
        var reply = try saved_session.call(allocator, self.agent_runtime.api, function, self.raw, request);
        defer reply.deinit(allocator);
        return saved_change.outcomeOf(allocator, &reply);
    }

    /// Sets the effort every later provider request of this idle Session
    /// carries; null returns the provider to its default. Core refuses a
    /// provider that takes no effort, and keeps the effort across `setModel`
    /// but not across a checkpoint: a restored Session starts at the default.
    pub fn setReasoningEffort(self: *Session, effort: ?ReasoningEffort) Error!void {
        var request_storage: [64]u8 = undefined;
        const request: []const u8 = if (effort) |value|
            std.fmt.bufPrint(&request_storage, "{{\"reasoning_effort\":\"{s}\"}}", .{@tagName(value)}) catch unreachable
        else
            "{\"reasoning_effort\":null}";
        self.lock();
        defer self.unlock();
        if (self.credential_updates_in_progress != 0) return error.SessionNotIdle;
        if (self.agent_runtime.shutting_down.load(.acquire))
            return error.RuntimeShuttingDown;
        switch (self.state) {
            .idle => {},
            .queued, .running, .waiting_ui, .compact_queued, .compacting, .checkpointing => return error.SessionNotIdle,
            .poisoned => return error.SessionPoisoned,
            .closing, .closed => return error.SessionClosing,
        }
        var result = emptyOwnedBytes();
        var diagnostic = emptyOwnedBytes();
        const status_code = self.agent_runtime.api.sessionControl().setReasoningEffort()(
            self.raw,
            sdk.bytesView(request),
            &result,
            &diagnostic,
        );
        releaseOwned(self.agent_runtime.api, &result);
        releaseOwned(self.agent_runtime.api, &diagnostic);
        const status = sdk.Status.fromCode(status_code) catch
            return self.failModelUpdateContract();
        return switch (status) {
            .ok => {},
            .busy, .session_handoff_in_progress => error.SessionNotIdle,
            // `effort_unsupported` among others: the effort stays as it was.
            .invalid_argument => error.CoreCallFailed,
            .invalid_state => self.failModelUpdateContract(),
            else => error.CoreCallFailed,
        };
    }

    /// Core reads the current credential when sending a request. Retaining
    /// this Session protects the raw handle without serializing with a Run.
    pub fn updateCredential(self: *Session, credential: []const u8) Error!void {
        if (credential.len == 0 or credential.len > model_binding.max_credential_bytes)
            return error.InvalidCredential;
        for (credential) |byte| if (byte < 0x21 or byte > 0x7e) return error.InvalidCredential;
        if (!self.retainReference()) return error.SessionClosing;
        defer self.releaseReference();
        self.lock();
        const refusal: ?Error = if (self.agent_runtime.shutting_down.load(.acquire))
            error.RuntimeShuttingDown
        else switch (self.state) {
            .idle, .queued, .running, .waiting_ui => null,
            .compact_queued, .compacting, .checkpointing => error.SessionNotIdle,
            .poisoned => error.SessionPoisoned,
            .closing, .closed => error.SessionClosing,
        };
        if (refusal == null) self.credential_updates_in_progress += 1;
        self.unlock();
        if (refusal) |err| return err;
        defer {
            self.lock();
            self.credential_updates_in_progress -= 1;
            self.broadcast();
            self.unlock();
        }
        var diagnostic = emptyOwnedBytes();
        const code = self.agent_runtime.api.session().updateCredential()(self.raw, sdk.bytesView(credential), &diagnostic);
        releaseOwned(self.agent_runtime.api, &diagnostic);
        const status = sdk.Status.fromCode(code) catch return self.failCredentialUpdateContract();
        return switch (status) {
            .ok => {},
            .invalid_argument, .out_of_memory, .session_handoff_in_progress => error.CredentialUpdateFailed,
            .resource_limit => error.CredentialUpdateResourceLimit,
            else => self.failCredentialUpdateContract(),
        };
    }

    fn failCredentialUpdateContract(self: *Session) Error {
        self.lock();
        self.dependency_contract_failure = true;
        const active = !self.run_done;
        const run_id = self.active_run_id;
        const generation = self.active_run_generation;
        if (!active and self.state != .closing and self.state != .closed) self.state = .poisoned;
        self.broadcast();
        self.unlock();
        if (active) _ = self.requestControlledTermination(run_id, generation, .{ .credential_update_failure = .dependency_contract });
        return error.CredentialUpdateContract;
    }

    /// The lease pins the control block. Register the call before releasing the
    /// lock so Run return cannot race the final permission observation.
    pub fn updateRunPermissionMode(self: *Session, run_id: u64, generation: u64, target: PermissionMode) session_control.LivePermissionUpdate {
        self.lock();
        if (self.active_run_id != run_id or self.active_run_generation != generation or
            !self.core_call_in_progress or self.run_done or
            (self.state != .running and self.state != .waiting_ui) or self.permission_update_in_progress)
        {
            self.unlock();
            return .busy;
        }
        self.permission_update_in_progress = true;
        const pending: ?u64 = if (self.ui_active) self.ui_request_id else null;
        self.unlock();
        const status = self.callPermissionMutator(target);
        self.lock();
        defer self.unlock();
        self.permission_update_in_progress = false;
        self.broadcast();
        return switch (status orelse return .unavailable) {
            .ok => accepted: {
                self.live_permission_target = target;
                break :accepted .{ .accepted = pending orelse if (self.ui_active) self.ui_request_id else null };
            },
            .busy => .busy,
            .invalid_argument, .out_of_memory, .resource_limit, .checkpoint_budget_required => .rejected,
            else => .unavailable,
        };
    }

    fn callPermissionMutator(self: *Session, target: PermissionMode) ?sdk.Status {
        var diagnostic = emptyOwnedBytes();
        defer releaseOwned(self.agent_runtime.api, &diagnostic);
        const code = self.agent_runtime.api.sessionControl().updatePermissionMode()(self.raw, permissionModeCode(target), &diagnostic);
        return sdk.Status.fromCode(code) catch null;
    }

    /// Called after the synchronous Run returns and before releasing its
    /// Session to the checkpoint worker. Core can silently undo publication.
    fn verifyRunPermissionLocked(self: *Session, target: PermissionMode) session_control.PermissionVerification {
        if (self.state != .idle) return .unavailable;
        const before = self.permissionObservationLocked() catch return .unavailable;
        if (before.mode == target) return .matched;
        _ = self.updateObservedPermissionLocked(before, target) catch {
            if (self.state != .idle) return .unavailable;
            const actual = self.permissionObservationLocked() catch return .unavailable;
            return if (actual.mode == target) .matched else .{ .mismatch = actual.mode };
        };
        return .matched;
    }

    /// Product owns persistence; this changes only idle Core authority.
    pub fn updatePermissionMode(self: *Session, expected: PermissionMode, target: PermissionMode) Error!PermissionModeUpdate {
        self.lock();
        defer self.unlock();
        if (self.agent_runtime.shutting_down.load(.acquire)) return error.RuntimeShuttingDown;
        switch (self.state) {
            .idle => {},
            .poisoned => return error.SessionPoisoned,
            .closing, .closed => return error.SessionClosing,
            else => return error.SessionNotIdle,
        }
        if (self.core_call_in_progress or self.active_callback_refs != 0 or self.abort_calls_in_progress != 0 or self.credential_updates_in_progress != 0)
            return error.SessionNotIdle;
        const before = try self.permissionObservationLocked();
        if (before.mode != expected) return self.failPermissionModeContract();
        return self.updateObservedPermissionLocked(before, target);
    }

    fn updateObservedPermissionLocked(self: *Session, before: PermissionObservation, target: PermissionMode) Error!PermissionModeUpdate {
        const status = self.callPermissionMutator(target) orelse return self.failPermissionModeContract();
        switch (status) {
            .ok => {},
            .busy, .session_handoff_in_progress => return error.SessionNotIdle,
            .invalid_argument, .out_of_memory, .resource_limit => return error.PermissionModeUpdateFailed,
            .checkpoint_budget_required => return error.PermissionModeBudgetRequired,
            .invalid_state, .core_error => return self.poisonPermissionModeUpdate(),
            else => return self.failPermissionModeContract(),
        }
        // A failure after OK must close admission: Product restores its old
        // confirmed checkpoint instead of reversing a grant-revoking change.
        const after = self.permissionObservationLocked() catch return self.poisonPermissionModeUpdate();
        const changed = before.mode != target;
        const generation = if (changed)
            std.math.add(u64, before.policy_generation, 1) catch return self.failPermissionModeContract()
        else
            before.policy_generation;
        if (after.mode != target or after.policy_generation != generation)
            return self.failPermissionModeContract();
        return .{ .changed = changed, .policy_generation = after.policy_generation };
    }

    /// Reads the Conversation numbering a rewind position is expressed in.
    /// A caller submitting a Run input records `message_count + 1` as that
    /// input's position; Product owns persisting it.
    /// Idle-only, like the rewind it feeds: a count read while a Run or a
    /// compaction is in flight would be recorded against a Conversation that
    /// is still moving.
    pub fn conversationBounds(self: *Session) Error!ConversationBounds {
        self.lock();
        defer self.unlock();
        if (self.agent_runtime.shutting_down.load(.acquire)) return error.RuntimeShuttingDown;
        switch (self.state) {
            .idle => {},
            .poisoned => return error.SessionPoisoned,
            .closing, .closed => return error.SessionClosing,
            else => return error.SessionNotIdle,
        }
        return (try self.describeConversationLocked()).bounds;
    }

    /// Tells AgentCore that the caller showed version `content_id` of the saved
    /// copy. When that is what is on disk, what waited is written and the
    /// Session opens for changes. A refusal leaves it as it was: the caller
    /// closes it.
    pub fn confirmSynced(self: *Session, content_id: []const u8) (Error || std.mem.Allocator.Error)!surface.SyncConfirmation {
        const raw_session = try self.takeIdle();
        defer self.giveBackIdle();
        const allocator = self.agent_runtime.allocator;
        const handoff = self.agent_runtime.api.sessionControl().handoff() orelse return error.CoreCallFailed;
        const request = std.json.Stringify.valueAlloc(allocator, .{ .action = "confirm_synced", .content_id = content_id }, .{}) catch return error.OutOfMemory;
        defer allocator.free(request);
        var reply = try saved_session.call(allocator, self.agent_runtime.api, handoff, @as(?*wire.SessionHandle, raw_session), request);
        defer reply.deinit(allocator);
        switch (reply) {
            .contract_violation => return error.CoreCallFailed,
            .refused => |refused| return switch (refused.refusal) {
                .in_use => error.LogicalSessionConflict,
                .handing_over => error.SessionHandoffInProgress,
                .newer_format => error.TranscriptFormatUnsupported,
                .superseded => error.CoreCallFailed,
                .other => if (refused.status_code == wire.STATUS_CHECKPOINT_IO) error.SavedSessionUnavailable else error.CoreCallFailed,
            },
            .ok => |bytes| {
                const Answer = struct { synced: bool, wrote: ?surface.SyncConfirmation.Wrote = null, content_id: []const u8 };
                const parsed = std.json.parseFromSlice(Answer, allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.CoreCallFailed,
                };
                defer parsed.deinit();
                if (!parsed.value.synced) return .changed_elsewhere;
                return .{ .synced = .{
                    .content_id = surface.SyncConfirmation.ContentId.from(parsed.value.content_id) orelse return error.CoreCallFailed,
                    .wrote = parsed.value.wrote orelse return error.CoreCallFailed,
                } };
            },
        }
    }

    /// Where the turns of the saved copy begin, from message `from` on. Null
    /// when it could not be read.
    pub fn savedTurns(self: *Session, allocator: std.mem.Allocator, session_id: []const u8, from: u64) (Error || std.mem.Allocator.Error)!?surface.SavedTurns {
        _ = try self.takeIdle();
        defer self.giveBackIdle();
        return saved_session.readTurns(allocator, self.agent_runtime.api, self.agent_runtime.runtime.?, self.workspace_root, session_id, from);
    }

    /// Keeps an idle saved Session from everything else during one call that
    /// may block. The checkpoint export stands in the same place.
    fn takeIdle(self: *Session) Error!*wire.SessionHandle {
        if (!self.saved) return error.SavedSessionRefused;
        if (!self.retainReference()) return error.SessionClosing;
        errdefer self.releaseReference();
        self.lock();
        defer self.unlock();
        if (self.agent_runtime.shutting_down.load(.acquire)) return error.RuntimeShuttingDown;
        switch (self.state) {
            .idle => {},
            .poisoned => return error.SessionPoisoned,
            .closing, .closed => return error.SessionClosing,
            else => return error.SessionNotIdle,
        }
        const raw_session = self.raw orelse return error.SessionClosing;
        self.state = .checkpointing;
        return raw_session;
    }

    fn giveBackIdle(self: *Session) void {
        self.lock();
        if (self.state == .checkpointing) self.state = .idle;
        self.broadcast();
        self.unlock();
        self.releaseReference();
    }

    /// Drops the user message at `position` and everything after it, so the
    /// next Run's input takes its place after exactly the context before it.
    /// Idle-only, like `updatePermissionMode`, and that is all the two share:
    /// a rewind starts no generation and moves no operation id, which leaves
    /// Product's own history as the only record that one happened.
    ///
    /// The position is checked against a fresh `describe` before Core is
    /// called, so out-of-range and compacted positions are refused here. What
    /// remains from Core is `NOT_USER_MESSAGE`, which can only mean the
    /// caller's position mapping is wrong -- never a limitation to show the
    /// user. Nothing in Core records that a rewind happened.
    pub fn rewindToUserMessage(self: *Session, position: u64) Error!RewindOutcome {
        return self.rewind(position, null);
    }

    /// The same for the Run `prepared` names, which has not begun: everything
    /// that can fail before it starts is behind the caller then, and the
    /// rewind is the last of it. `cancelPreparedRun` gives the Run up
    /// afterwards all the same, and does not undo the rewind.
    pub fn rewindForPreparedRun(self: *Session, prepared: u64, position: u64) Error!RewindOutcome {
        return self.rewind(position, prepared);
    }

    fn rewind(self: *Session, position: u64, prepared: ?u64) Error!RewindOutcome {
        self.lock();
        defer self.unlock();
        if (self.agent_runtime.shutting_down.load(.acquire)) return error.RuntimeShuttingDown;
        switch (self.state) {
            .idle => if (prepared != null) return error.NoSuchRun,
            .queued => if (prepared == null) return error.SessionNotIdle else if (prepared.? != self.active_run_id) return error.NoSuchRun,
            .poisoned => return error.SessionPoisoned,
            .closing, .closed => return error.SessionClosing,
            else => return error.SessionNotIdle,
        }
        if (self.core_call_in_progress or self.active_callback_refs != 0 or
            self.abort_calls_in_progress != 0 or self.credential_updates_in_progress != 0)
            return error.SessionNotIdle;
        if (position == 0) return refusedRewind(.invalid_position, .host);
        const before = (try self.describeConversationLocked()).bounds;
        // The input recorded at this position never reached Core, so the
        // Conversation already ends where the rerun needs it to.
        if (position == before.message_count + 1) return .unchanged;
        if (position > before.message_count) return refusedRewind(.out_of_range, .host);
        if (position <= before.compact_boundary) return refusedRewind(.compacted, .host);
        var diagnostic = emptyOwnedBytes();
        const code = self.agent_runtime.api.sessionControl().rewindToUserMessage()(self.raw, position, &diagnostic);
        releaseOwned(self.agent_runtime.api, &diagnostic);
        const status = sdk.Status.fromCode(code) catch return self.failRewindContract();
        switch (status) {
            .ok => {},
            .busy, .session_handoff_in_progress => return error.SessionNotIdle,
            // Core refused a position this Session's own describe admitted.
            // Both readings cover the same history, so one of them is wrong.
            .message_position_out_of_range => return refusedRewind(.out_of_range, .core),
            .message_position_compacted => return refusedRewind(.compacted, .core),
            .not_user_message => return refusedRewind(.not_user_message, .core),
            .invalid_argument, .resource_limit, .out_of_memory => return error.RewindFailed,
            .invalid_state, .core_error => return self.poisonRewind(),
            else => return self.failRewindContract(),
        }
        // A rewind that reported OK must show up as a shorter Conversation.
        const after = self.describeConversationLocked() catch return self.poisonRewind();
        if (after.bounds.message_count != position - 1 or after.bounds.compact_boundary != before.compact_boundary)
            return self.failRewindContract();
        return .{ .rewound = after.saved };
    }

    /// Replaces the user instruction sections of this Session's prompt while
    /// it is idle; identity and guidance never change. The next Run renders
    /// from the result, and a Run already under way keeps what it began with.
    ///
    /// Core refuses a profile as a whole, so a refusal of what the documents
    /// add -- their content, or the durable budget the profile counts
    /// against -- is narrowed one document at a time: both, global only,
    /// project only, neither. The answer says which documents Core took. The
    /// last step is the base profile Core accepted at creation: refusing its
    /// content is Core's broken contract, while a budget or transient refusal
    /// of it leaves the profile Core had, as every refusal does. The ladder
    /// runs here, next to Core, so it costs no extra link round trips.
    ///
    /// `InstructionsUpdateFailed` means the previous profile stands and the
    /// Session is usable; `SessionPoisoned` means it is not, and the caller
    /// must not start a Run on it.
    pub fn setInstructions(self: *Session, instructions: Instructions) Error!InstructionsApplied {
        try surface.validateInstructions(instructions);
        // Every fallible Host allocation precedes the Core calls.
        var assembly = session_prompt.Assembly.init(self.agent_runtime.allocator, instructions) catch
            return error.InstructionsUpdateFailed;
        defer assembly.deinit();
        const offered = assembly.offered();
        // What the Run may search goes first, then memory: a profile Core
        // refuses with one is tried without it, and a Run never keeps such a
        // section it was not given.
        var ladder: [6]session_prompt.Keep = undefined;
        var steps: usize = 0;
        if (offered.knowledge) {
            ladder[steps] = offered;
            steps += 1;
        }
        if (offered.memory) {
            ladder[steps] = .{ .global = offered.global, .project = offered.project, .memory = true };
            steps += 1;
        }
        if (offered.global and offered.project) {
            ladder[steps] = .{ .global = true, .project = true };
            steps += 1;
        }
        if (offered.global) {
            ladder[steps] = .{ .global = true };
            steps += 1;
        }
        if (offered.project) {
            ladder[steps] = .{ .project = true };
            steps += 1;
        }
        ladder[steps] = .{};
        steps += 1;

        self.lock();
        defer self.unlock();
        if (self.agent_runtime.shutting_down.load(.acquire)) return error.RuntimeShuttingDown;
        switch (self.state) {
            .idle => {},
            .poisoned => return error.SessionPoisoned,
            .closing, .closed => return error.SessionClosing,
            else => return error.SessionNotIdle,
        }
        if (self.core_call_in_progress or self.active_callback_refs != 0 or
            self.abort_calls_in_progress != 0 or self.credential_updates_in_progress != 0)
            return error.SessionNotIdle;
        for (ladder[0..steps], 0..) |keep, index| {
            const last = index + 1 == steps;
            const profile = assembly.profile(keep);
            switch (session_prompt.set(self.agent_runtime.api, self.raw, &profile)) {
                .contract_violation => return self.failInstructionsContract(),
                .status => |status| switch (status) {
                    .ok => return .{ .global = keep.global, .project = keep.project, .memory = keep.memory, .knowledge = keep.knowledge },
                    .busy, .session_handoff_in_progress => return error.SessionNotIdle,
                    // Core took nothing; the profile it had stays.
                    .out_of_memory, .internal_error => return error.InstructionsUpdateFailed,
                    // The profile is durable Session state: a smaller one may
                    // fit where a larger one did not. Refused even without
                    // instructions, the profile Core had still stands.
                    .checkpoint_budget_required, .resource_limit => if (last)
                        return error.InstructionsUpdateFailed,
                    .invalid_argument => if (last) return self.failInstructionsContract(),
                    .invalid_state, .core_error => return self.poisonInstructions(),
                    else => return self.failInstructionsContract(),
                },
            }
        }
        unreachable;
    }

    fn poisonInstructions(self: *Session) Error {
        self.state = .poisoned;
        self.broadcast();
        return error.SessionPoisoned;
    }

    fn failInstructionsContract(self: *Session) Error {
        self.dependency_contract_failure = true;
        return self.poisonInstructions();
    }

    fn refusedRewind(refusal: surface.RewindRefusal, source: @FieldType(@FieldType(RewindOutcome, "refused"), "source")) RewindOutcome {
        return .{ .refused = .{ .refusal = refusal, .source = source } };
    }

    fn poisonRewind(self: *Session) Error {
        self.state = .poisoned;
        self.broadcast();
        return error.RewindFailed;
    }

    fn failRewindContract(self: *Session) Error {
        self.dependency_contract_failure = true;
        return self.poisonRewind();
    }

    /// Deliberate read-only use of describe: it invokes no Host callback, and
    /// the Session mutex is held across the describe and the call that reads
    /// its numbers, so no Run can start between them.
    fn describeConversationLocked(self: *Session) Error!struct { bounds: ConversationBounds, saved: RewindSaved } {
        var encoded = emptyOwnedBytes();
        defer releaseOwned(self.agent_runtime.api, &encoded);
        var diagnostic = emptyOwnedBytes();
        defer releaseOwned(self.agent_runtime.api, &diagnostic);
        const code = self.agent_runtime.api.sessionControl().describe()(self.raw, &encoded, &diagnostic);
        const status = sdk.Status.fromCode(code) catch return self.failRewindContract();
        if (status != .ok) {
            if (encoded.ptr != null or encoded.len != 0) return self.failRewindContract();
            return switch (status) {
                .busy, .session_handoff_in_progress => error.SessionNotIdle,
                .invalid_argument, .resource_limit => error.RewindFailed,
                .out_of_memory, .core_error, .invalid_state => self.poisonRewind(),
                else => self.failRewindContract(),
            };
        }
        const bytes = sdk.borrowedBytes(.{ .ptr = encoded.ptr, .len = encoded.len }) catch return self.failRewindContract();
        var parsed = sdk.decodeSessionDescription(self.agent_runtime.allocator, bytes) catch |err| {
            if (err == error.OutOfMemory) return error.RewindFailed;
            return self.failRewindContract();
        };
        defer parsed.deinit();
        const value = parsed.value;
        if (value.lifecycle != .idle or !value.registered) return self.failRewindContract();
        if (!self.bindDescribedIdentityLocked(value.session_id)) return self.failRewindContract();
        return .{
            .bounds = .{
                .message_count = value.conversation.message_count,
                .compact_boundary = value.conversation.compact_boundary,
            },
            .saved = savedAsDescribed(self.agent_runtime.allocator, bytes),
        };
    }

    /// How Core's last save of the Conversation went, by its describe. The
    /// SDK's `SessionDescription` leaves this part of it out.
    fn savedAsDescribed(allocator: std.mem.Allocator, description: []const u8) RewindSaved {
        const Described = struct { transcript: struct { persisting: bool, last_outcome: []const u8 } };
        const parsed = std.json.parseFromSlice(Described, allocator, description, .{ .ignore_unknown_fields = true }) catch return .unwritten;
        defer parsed.deinit();
        const transcript = parsed.value.transcript;
        if (!transcript.persisting) return .unkept;
        return if (std.mem.eql(u8, transcript.last_outcome, "written")) .written else .unwritten;
    }

    /// Admits the session id a describe reported, binding it on the first
    /// one. Every describe-backed read decides this the same way, so it is
    /// decided here once; the caller turns a false into its own contract
    /// failure.
    fn bindDescribedIdentityLocked(self: *Session, session_id: []const u8) bool {
        if (session_id.len == 0 or session_id.len > max_core_session_id_bytes) return false;
        switch (self.core_session_identity) {
            .unbound => {
                var identity = CoreSessionIdentity{ .bound = .{
                    .len = session_id.len,
                    .bytes = [_]u8{0} ** max_core_session_id_bytes,
                } };
                @memcpy(identity.bound.bytes[0..session_id.len], session_id);
                self.core_session_identity = identity;
                return true;
            },
            .bound => |identity| return std.mem.eql(u8, identity.bytes[0..identity.len], session_id),
            .failed => return false,
        }
    }

    const PermissionObservation = struct { mode: PermissionMode, policy_generation: u64 };

    fn permissionObservationLocked(self: *Session) Error!PermissionObservation {
        var encoded = emptyOwnedBytes();
        defer releaseOwned(self.agent_runtime.api, &encoded);
        var diagnostic = emptyOwnedBytes();
        defer releaseOwned(self.agent_runtime.api, &diagnostic);
        const code = self.agent_runtime.api.sessionControl().describe()(self.raw, &encoded, &diagnostic);
        const status = sdk.Status.fromCode(code) catch return self.failPermissionModeContract();
        if (status != .ok) {
            if (encoded.ptr != null or encoded.len != 0) return self.failPermissionModeContract();
            return switch (status) {
                .busy, .session_handoff_in_progress => error.SessionNotIdle,
                .invalid_argument, .resource_limit => error.PermissionModeUpdateFailed,
                .out_of_memory, .core_error, .invalid_state => self.poisonPermissionModeUpdate(),
                else => self.failPermissionModeContract(),
            };
        }
        const bytes = sdk.borrowedBytes(.{ .ptr = encoded.ptr, .len = encoded.len }) catch return self.failPermissionModeContract();
        var parsed = sdk.decodeSessionDescription(self.agent_runtime.allocator, bytes) catch |err| {
            if (err == error.OutOfMemory) return error.PermissionModeUpdateFailed;
            return self.failPermissionModeContract();
        };
        defer parsed.deinit();
        const value = parsed.value;
        if (value.lifecycle != .idle or !value.registered)
            return self.failPermissionModeContract();
        if (!self.bindDescribedIdentityLocked(value.session_id))
            return self.failPermissionModeContract();
        return .{ .mode = switch (value.permission_mode) {
            .default => .default,
            .accept_edits => .accept_edits,
            .auto => .auto,
            .dont_ask => .dont_ask,
            .full_access => .full_access,
        }, .policy_generation = value.policy_generation };
    }

    fn poisonPermissionModeUpdate(self: *Session) Error {
        self.state = .poisoned;
        self.broadcast();
        return error.PermissionModeUpdateFailed;
    }

    fn failPermissionModeContract(self: *Session) Error {
        self.dependency_contract_failure = true;
        return self.poisonPermissionModeUpdate();
    }

    fn failModelUpdateContract(self: *Session) Error {
        self.dependency_contract_failure = true;
        self.state = .poisoned;
        self.broadcast();
        return error.CoreCallFailed;
    }

    /// Applies a complete replacement of this idle Session's MCP authority.
    pub fn updateMcpSelection(
        self: *Session,
        selection: ?*const McpSelection,
    ) (Error || std.mem.Allocator.Error)!void {
        return self.agent_runtime.updateSessionMcpSelection(self, selection);
    }

    /// Owns the Session's Skill grants and permission inputs after
    /// close/release. MCP is not among them: a restore passes the selection a
    /// new Task would receive. It contains no SDK handle or permission grants.
    pub fn captureRestoreInputs(self: *Session) (Error || std.mem.Allocator.Error)!SessionRestoreInputs {
        self.lock();
        defer self.unlock();
        if (self.credential_updates_in_progress != 0) return error.SessionNotIdle;
        if (self.agent_runtime.shutting_down.load(.acquire)) return error.RuntimeShuttingDown;
        switch (self.state) {
            .idle => {},
            .poisoned => return error.SessionPoisoned,
            .closing, .closed => return error.SessionClosing,
            else => return error.SessionNotIdle,
        }
        const permission = try self.permissionObservationLocked();
        const skill = if (self.skill_restore_inputs) |inputs| try inputs.clone() else null;
        // This clone cannot own the last lease while the Session is locked.
        errdefer if (skill) |inputs| inputs.deinit() catch unreachable;
        return .{
            .skill = skill,
            .permission_mode = permission.mode,
            .shell_policy = self.shell_policy,
        };
    }

    pub fn failMcpUpdateContractLocked(self: *Session) Error {
        self.dependency_contract_failure = true;
        self.state = .poisoned;
        self.broadcast();
        return error.McpSelectionUpdateFailed;
    }

    fn failSkillUpdateContract(self: *Session) Error {
        self.dependency_contract_failure = true;
        self.state = .poisoned;
        self.broadcast();
        return error.CatalogRefreshFailed;
    }

    pub fn requestTermination(
        self: *Session,
        run_id: u64,
        signal: TerminationSignal,
    ) Error!void {
        self.lock();
        if (self.state == .closing or self.state == .closed) {
            self.unlock();
            return error.SessionClosing;
        }
        if (self.state == .poisoned) {
            self.unlock();
            return error.SessionPoisoned;
        }
        if (run_id == 0 or run_id != self.active_run_id) {
            self.unlock();
            return error.NoSuchRun;
        }
        if (!self.run_done) recordHostFailureLocked(self, signal);
        if (self.cancel_requested) {
            self.unlock();
            return;
        }
        if (self.state == .idle) {
            self.unlock();
            return error.NoSuchRun;
        }
        self.cancel_requested = true;
        setTerminationSignalLocked(self, signal);
        wakeUiLocked(self);
        const was_queued = self.state == .queued;
        const should_abort = !was_queued and self.registerRunAbortLocked(false);
        self.unlock();

        if (was_queued) {
            _ = self.agent_runtime.notifyEventConsumer();
            return;
        }
        if (should_abort) self.abortRun(run_id, signal);
    }

    /// Fails the active Run when Product observes a UI request identity that
    /// contradicts its durable history. The dependency-contract failure owns
    /// the terminal result; waking and aborting the callback only make the
    /// already-invalid Run converge promptly.
    pub fn failUiRequestIdentityContract(self: *Session, run_id: u64) Error!void {
        self.lock();
        if (self.state == .closing or self.state == .closed) {
            self.unlock();
            return error.SessionClosing;
        }
        if (self.state == .poisoned) {
            self.unlock();
            return error.SessionPoisoned;
        }
        if (run_id == 0 or run_id != self.active_run_id or self.run_done or
            self.state == .idle)
        {
            self.unlock();
            return error.NoSuchRun;
        }
        self.dependency_contract_failure = true;
        self.recordCallbackRejectionLocked(.{ .boundary = .ui_admission, .reason = .identity_mismatch });
        setTerminationSignalLocked(self, .{ .callback_failure = .ui });
        wakeUiLocked(self);
        const was_queued = self.state == .queued;
        const should_abort = !was_queued and self.registerRunAbortLocked(false);
        self.cancel_requested = true;
        self.unlock();

        if (was_queued) {
            _ = self.agent_runtime.notifyEventConsumer();
            return;
        }
        if (should_abort) self.abortRun(run_id, .{ .callback_failure = .ui });
    }

    fn inputObservationLocked(self: *const Session) InputObservation {
        return .{
            .ready = self.input_ready and self.core_call_in_progress and !self.run_done and
                !self.cancel_requested and !self.dependency_contract_failure and
                (self.state == .running or self.state == .waiting_ui),
            .accepted = self.submitted_inputs.accepted,
            .adopted = self.submitted_inputs.adopted,
            .submitting = self.input_calls_in_progress != 0,
        };
    }

    pub fn controlledInputObservation(self: *Session, run_id: u64, generation: u64) InputObservation {
        self.lock();
        defer self.unlock();
        if (run_id != self.active_run_id or generation != self.active_run_generation) return .{};
        return self.inputObservationLocked();
    }

    pub fn submitControlledInput(self: *Session, run_id: u64, generation: u64, input_id: u64, text: []const u8) InputSubmission {
        self.lock();
        if (run_id != self.active_run_id or generation != self.active_run_generation) {
            self.unlock();
            return .{ .rejected = .stale_run };
        }
        if (self.cancel_requested or self.state == .closing) {
            self.unlock();
            return .{ .rejected = .stopping };
        }
        if (!self.inputObservationLocked().ready) {
            self.unlock();
            return .{ .rejected = if (self.run_done) .too_late else .not_ready };
        }
        if (self.run_input == null or self.run_input.? == .skill) {
            self.unlock();
            return .{ .rejected = .unsupported_input };
        }
        if (text.len > self.agent_runtime.max_prompt_bytes or
            std.mem.trim(u8, text, " \t\r\n").len == 0 or !std.unicode.utf8ValidateSlice(text))
        {
            self.unlock();
            return .{ .rejected = .invalid_input };
        }
        const slot = self.submitted_inputs.register(input_id) catch |err| {
            self.unlock();
            return .{ .rejected = if (err == error.ResourceLimit) .resource_limit else .invalid_input };
        };
        self.input_calls_in_progress += 1;
        self.unlock();

        var receipt = std.mem.zeroes(wire.InputReceiptV1);
        var diagnostic = emptyOwnedBytes();
        const raw_status = self.agent_runtime.api.session().submitInput(
            self.raw,
            run_id,
            input_id,
            sdk.bytesView(text),
            &receipt,
            &diagnostic,
        );
        const valid_diagnostic = sdk.borrowedBytes(.{ .ptr = diagnostic.ptr, .len = diagnostic.len }) catch null;
        const diagnostic_valid = if (valid_diagnostic) |bytes| std.unicode.utf8ValidateSlice(bytes) else false;
        releaseOwned(self.agent_runtime.api, &diagnostic);
        const status = sdk.Status.fromCode(raw_status) catch null;

        self.lock();
        var outcome: InputSubmission = .unknown;
        if (diagnostic_valid) if (status) |known| {
            if (known == .ok) {
                if (receipt.struct_size == @sizeOf(wire.InputReceiptV1) and allZero(&receipt.reserved) and
                    self.submitted_inputs.receipt(slot, receipt.sequence)) outcome = .{ .accepted = receipt.sequence };
            } else {
                const rejection: ?InputRejection = switch (known) {
                    .invalid_argument => .invalid_input,
                    .resource_limit => .resource_limit,
                    .checkpoint_budget_required => .checkpoint_budget_required,
                    .stale_run => .stale_run,
                    .too_late => .too_late,
                    .invalid_state, .session_handoff_in_progress => .unavailable,
                    else => null,
                };
                if (rejection) |reason| if (self.submitted_inputs.refuse(slot)) {
                    outcome = .{ .rejected = reason };
                };
            }
        };
        if (outcome == .unknown) self.dependency_contract_failure = true;
        self.input_calls_in_progress -= 1;
        self.broadcast();
        self.unlock();
        if (outcome == .unknown) _ = self.requestControlledTermination(run_id, generation, .{ .callback_failure = .event });
        return outcome;
    }

    pub fn requestControlledTermination(
        self: *Session,
        run_id: u64,
        generation: u64,
        signal: TerminationSignal,
    ) TerminationRequestResult {
        self.lock();
        if (run_id != self.active_run_id or generation != self.active_run_generation) {
            self.unlock();
            return .stale_run;
        }
        if (self.run_done) {
            self.unlock();
            return .already_terminal;
        }
        recordHostFailureLocked(self, signal);
        if (self.state == .closing or self.state == .closed) {
            self.unlock();
            return .session_closing;
        }
        if (self.cancel_requested) {
            self.unlock();
            return .already_requested;
        }
        self.cancel_requested = true;
        setTerminationSignalLocked(self, signal);
        wakeUiLocked(self);
        const should_abort = self.registerRunAbortLocked(false);
        self.unlock();
        if (should_abort) self.abortRun(run_id, signal);
        return .requested;
    }

    pub fn respondPermission(
        self: *Session,
        run_id: u64,
        request_id: u64,
        choice: PermissionChoice,
    ) (Error || std.mem.Allocator.Error)!void {
        self.lock();
        defer self.unlock();
        const request = try self.pendingUiRequestLocked(run_id, request_id);
        const permission_request = switch (request.*) {
            .permission => |permission| permission,
            else => return error.InvalidUiResponse,
        };
        const rule_id = switch (choice) {
            .allow_tool, .deny_tool => return error.InvalidUiResponse,
            .allow_once, .deny_once => null,
            .allow_session, .deny_session => session_rule: {
                const candidate = permission_request.candidate orelse
                    return error.InvalidUiResponse;
                break :session_rule candidate.rule_id;
            },
        };
        try self.encodeUiResponseLocked(request, .{ .permission = .{
            .permission = choice,
            .request_id = permission_request.request_id,
            .policy_generation = permission_request.policy_generation,
            .rule_id = rule_id,
        } });
    }

    /// Ends the named request's wait with no answer, as if this Session had
    /// no way to ask: the callback returns `UI_UNAVAILABLE`, AgentCore denies
    /// the step with its own "nobody could be asked" text, and the Run goes
    /// on. Nothing is encoded and no termination is requested. The caller
    /// (Product) decides when nobody is going to answer. A stop or a close
    /// ends a wait as `UI_CANCELLED` instead (`handleUiRequest`).
    pub fn releaseUiUnanswered(self: *Session, run_id: u64, request_id: u64) Error!void {
        self.lock();
        defer self.unlock();
        _ = try self.pendingUiRequestLocked(run_id, request_id);
        self.ui_active = false;
        self.broadcast();
    }

    /// Ends the named request's wait as cancelled: the callback returns
    /// `UI_CANCELLED`, AgentCore tells the model that the step did not run
    /// and that the user did not decline it, and the Run goes on. Only this
    /// request ends; no termination is requested.
    pub fn cancelUiRequest(self: *Session, run_id: u64, request_id: u64) Error!void {
        self.lock();
        defer self.unlock();
        _ = try self.pendingUiRequestLocked(run_id, request_id);
        self.ui_request_cancelled = true;
        self.ui_active = false;
        self.broadcast();
    }

    fn pendingUiRequestLocked(
        self: *Session,
        run_id: u64,
        request_id: u64,
    ) Error!*const sdk.UiRequest {
        if (self.state == .closing or self.state == .closed) return error.SessionClosing;
        if (!self.ui_active) {
            if (self.ui_request_id != 0 and run_id == self.active_run_id and
                request_id == self.ui_request_id)
                return error.StaleUiResponse;
            return error.NoPendingUiRequest;
        }
        if (run_id != self.active_run_id or request_id != self.ui_request_id or self.ui_answered)
            return error.StaleUiResponse;
        const request = self.ui_request_value orelse return error.NoPendingUiRequest;
        return request;
    }

    fn encodeUiResponseLocked(
        self: *Session,
        request: *const sdk.UiRequest,
        response: sdk.UiResponse,
    ) (Error || std.mem.Allocator.Error)!void {
        const scratch = try self.agent_runtime.allocator.alloc(u8, self.agent_runtime.max_ui_response_bytes);
        defer self.agent_runtime.allocator.free(scratch);
        var fixed = std.heap.FixedBufferAllocator.init(scratch);
        const bounded = sdk.encodeUiResponse(fixed.allocator(), request.*, response) catch |err| switch (err) {
            error.OutOfMemory => return error.InvalidUiResponse,
            error.MismatchedResponse, error.InvalidResponse => return error.InvalidUiResponse,
        };
        const encoded = try self.agent_runtime.allocator.dupe(u8, bounded);
        std.debug.assert(self.ui_response_json == null);
        self.ui_response_json = encoded;
        self.ui_answered = true;
        self.ui_active = false;
        self.broadcast();
    }

    pub fn pendingUiRequest(self: *Session) ?u64 {
        self.lock();
        defer self.unlock();
        return if (self.ui_active) self.ui_request_id else null;
    }

    pub const PendingUiObservation = SessionPort.PendingUiObservation;

    /// What this Session waits on the Host for now. A LoadPythonRuntime call
    /// that has its answer no longer waits.
    pub fn pendingObservation(self: *Session) SessionPort.PendingObservation {
        self.lock();
        defer self.unlock();
        return .{
            .ui = self.pendingUiObservationLocked(),
            .python = if (self.python_wait) |*waiting| if (waiting.answer == null) waiting.call else null else null,
        };
    }

    /// Bounded execution observation that exposes neither Session lifecycle nor
    /// external owner identity.
    pub fn pendingUiObservation(self: *Session) ?PendingUiObservation {
        return self.pendingObservation().ui;
    }

    fn pendingUiObservationLocked(self: *const Session) ?PendingUiObservation {
        if (!self.ui_active) return null;
        return .{
            .run_id = self.active_run_id,
            .request_id = self.ui_request_id,
            .preceding_event_sequence = self.ui_preceding_event_sequence,
            .input_adopted_count = self.ui_input_adopted_count,
            .raised_boot_ms = self.ui_raised_boot_ms,
        };
    }

    pub fn copyPendingUiRequest(
        self: *Session,
        allocator: std.mem.Allocator,
    ) (Error || std.mem.Allocator.Error)!PendingUiRequest {
        self.lock();
        defer self.unlock();
        const json = self.ui_request_json orelse return error.NoPendingUiRequest;
        if (!self.ui_active) return error.StaleUiResponse;
        const json_copy = try allocator.dupe(u8, json);
        errdefer allocator.free(json_copy);
        return .{
            .session_id = self.id,
            .run_id = self.active_run_id,
            .request_id = self.ui_request_id,
            .input_adopted_count = self.ui_input_adopted_count,
            .json = json_copy,
            .facts = try self.ui_request_facts.clone(allocator),
            .allocator = allocator,
        };
    }

    pub fn waitForState(self: *Session, wanted: SessionState) Error!void {
        self.lock();
        defer self.unlock();
        while (self.state != wanted and self.state != .closed and !self.close_failed and
            !(self.run_done and isRunProgressState(wanted)))
            self.wait();
        if (self.state == wanted) return;
        if (self.close_failed) return error.SessionDestroyFailed;
        if (self.run_done and isRunProgressState(wanted)) return error.StateNotReached;
        return error.SessionClosing;
    }

    pub fn waitRun(self: *Session, run_id: u64) Error!void {
        self.lock();
        defer self.unlock();
        if (run_id != self.active_run_id and !(self.run_done and run_id == self.next_run_id))
            return error.NoSuchRun;
        while (!self.run_done) self.wait();
    }

    pub fn snapshot(self: *Session) SessionSnapshot {
        self.lock();
        defer self.unlock();
        return .{
            .session_id = self.id,
            .state = self.state,
            .workspace_root = self.workspace_root,
            .active_run_id = self.active_run_id,
            .active_compact_id = self.active_compact_id,
            .pending_ui_request_id = if (self.ui_active) self.ui_request_id else null,
            .input = self.inputObservationLocked(),
        };
    }

    /// What AgentCore said of the saved copy. Null when it broke its contract:
    /// a Session that saves nothing has nothing to report, a failed save has a
    /// reason, and only a save has one.
    fn savedCopy(self: *const Session, outcome_code: u32, error_code: u32) ?session_control.SavedCopy {
        const failed = error_code != wire.TRANSCRIPT_ERROR_NONE;
        if (outcome_code == wire.TRANSCRIPT_OUTCOME_NONE) return if (failed) null else .none;
        if (!self.saved) return null;
        return switch (outcome_code) {
            // The Conversation is on disk. With a reason, meta.json is not.
            wire.TRANSCRIPT_OUTCOME_WRITTEN => .{ .written = if (failed) saveFailure(error_code) else null },
            wire.TRANSCRIPT_OUTCOME_FAILED => if (failed) .{ .failed = saveFailure(error_code) } else null,
            else => null,
        };
    }

    fn saveFailure(error_code: u32) session_control.SaveFailure {
        return switch (error_code) {
            wire.TRANSCRIPT_ERROR_PERMISSION_DENIED => .permission_denied,
            wire.TRANSCRIPT_ERROR_NO_SPACE => .no_space,
            wire.TRANSCRIPT_ERROR_PATH_NOT_FOUND => .path_not_found,
            wire.TRANSCRIPT_ERROR_PATH_TOO_LONG => .path_too_long,
            wire.TRANSCRIPT_ERROR_LOCK_BUSY => .lock_busy,
            wire.TRANSCRIPT_ERROR_OUT_OF_MEMORY => .out_of_memory,
            wire.TRANSCRIPT_ERROR_IO => .io,
            wire.TRANSCRIPT_ERROR_UNSUPPORTED_FORMAT => .unsupported_format,
            else => .other,
        };
    }

    pub fn retainReference(self: *Session) bool {
        self.lock();
        defer self.unlock();
        if (self.state == .closing or self.state == .closed) return false;
        self.active_refs += 1;
        return true;
    }

    /// Runs the complete export -> describe Agent operation while holding the
    /// Session's single-operation lane. The sink owns bytes only for the
    /// duration of each callback; filesystem commit remains an external fact.
    pub fn exportCheckpoint(
        self: *Session,
        limits: CheckpointLimits,
        sink: CheckpointSink,
        expected_last_run_id: u64,
        expected_last_compact_id: u64,
        expected_model: []const u8,
    ) Error!CheckpointOutcome {
        try checkpoint.validateLimits(limits);
        model_binding.validateModel(expected_model) catch
            return error.InvalidLimits;

        if (!self.retainReference()) return error.SessionClosing;
        defer self.releaseReference();
        self.lock();
        // A Run can finish while its credential update is still returning.
        // Keep its checkpoint work pending until that update leaves the lane.
        while (self.credential_updates_in_progress != 0 and self.state == .idle and
            !self.agent_runtime.shutting_down.load(.acquire)) self.wait();
        if (self.agent_runtime.shutting_down.load(.acquire)) {
            self.unlock();
            return error.RuntimeShuttingDown;
        }
        switch (self.state) {
            .idle => {},
            .poisoned => {
                self.unlock();
                return error.SessionPoisoned;
            },
            .closing, .closed => {
                self.unlock();
                return error.SessionClosing;
            },
            .queued,
            .running,
            .waiting_ui,
            .compact_queued,
            .compacting,
            .checkpointing,
            => {
                self.unlock();
                return error.SessionNotIdle;
            },
        }
        const raw_session = self.raw orelse {
            self.unlock();
            return error.SessionClosing;
        };
        self.state = .checkpointing;
        self.unlock();

        // The copy is asked about before anything is exported: what a turn
        // could not save there is in no other place but a `full` one.
        const large = self.saved and if (self.savedVersion(raw_session)) |*version| (version.content_id.savedBytes() orelse 0) >= self.agent_runtime.large_copy_bytes else false;
        var outcome = checkpoint.create(
            self.agent_runtime.allocator,
            self.agent_runtime.api,
            raw_session,
            // A saved Session's own checkpoint has to be able to say which
            // version of the saved copy it goes with. Once that is too large
            // the Task goes on without it, and needs what it goes on from.
            if (self.saved and !large) .full else .active,
            limits,
            sink,
            expected_last_run_id,
            expected_last_compact_id,
            expected_model,
            self.opened_at,
            self.left_out_run_id,
        );
        // Without a checkpoint nothing else tells what is saved there. While
        // nothing else runs here, and from memory: the file is not read, so
        // that whoever waits for the Session does not wait for a disk.
        if (self.saved and outcome == .failure and outcome.failure.disposition == .reusable and outcome.failure.reason != .cancelled)
            outcome.failure.saved_version = self.savedVersion(raw_session);
        if (outcome == .success) outcome.success.copy_is_large = large;

        self.lock();
        if (outcome == .success) {
            const logical_id = outcome.success.description.session_id;
            const identity_matches = switch (self.core_session_identity) {
                .unbound => bind: {
                    if (logical_id.len == 0 or logical_id.len > max_core_session_id_bytes) break :bind false;
                    var binding = CoreSessionIdentity{ .bound = .{
                        .len = logical_id.len,
                        .bytes = [_]u8{0} ** max_core_session_id_bytes,
                    } };
                    @memcpy(binding.bound.bytes[0..logical_id.len], logical_id);
                    self.core_session_identity = binding;
                    break :bind true;
                },
                .bound => |binding| std.mem.eql(
                    u8,
                    binding.bytes[0..binding.len],
                    logical_id,
                ),
                .failed => false,
            };
            if (!identity_matches) {
                outcome.deinit();
                outcome = .{ .failure = .{
                    .stage = .describe,
                    .reason = .dependency_contract,
                    .disposition = .poisoned,
                } };
            }
        }
        switch (outcome) {
            .success => {},
            .failure => |failure| if (failure.disposition == .poisoned) {
                if (failure.reason == .dependency_contract)
                    self.dependency_contract_failure = true;
                if (self.state != .closing and self.state != .closed)
                    self.state = .poisoned;
            },
        }
        if (self.state == .checkpointing) self.state = .idle;
        self.unlock();
        return outcome;
    }

    /// Which version of the Conversation the saved copy holds, and how many
    /// messages. Null when AgentCore does not say so, or could not save all of
    /// it. For who has the Session's one operation.
    fn savedVersion(self: *const Session, raw_session: *wire.SessionHandle) ?checkpoint.SavedVersion {
        const allocator = self.agent_runtime.allocator;
        const api = self.agent_runtime.api;
        var encoded = emptyOwnedBytes();
        defer releaseOwned(api, &encoded);
        var diagnostic = emptyOwnedBytes();
        defer releaseOwned(api, &diagnostic);
        if (api.sessionControl().describe()(raw_session, &encoded, &diagnostic) != wire.STATUS_OK) return null;
        const bytes = sdk.borrowedBytes(.{ .ptr = encoded.ptr, .len = encoded.len }) catch return null;
        const Described = struct {
            conversation: struct { message_count: u64 },
            transcript: struct { persisting: bool, last_outcome: []const u8, content_id: ?[]const u8 = null },
        };
        const parsed = std.json.parseFromSlice(Described, allocator, bytes, .{ .ignore_unknown_fields = true }) catch return null;
        defer parsed.deinit();
        const transcript = parsed.value.transcript;
        if (!transcript.persisting or !std.mem.eql(u8, transcript.last_outcome, "written")) return null;
        return .of(transcript.content_id, parsed.value.conversation.message_count);
    }

    /// Whether somebody waits for this Session. The first call tells others
    /// that it can be handed over. Asked at any time: AgentCore takes requests
    /// whenever it is at rest itself, also while a Run waits for its turn or a
    /// checkpoint is written, and the call is in nobody's way. The caller holds
    /// a reference.
    pub fn pollHandoff(self: *Session) session_handoff.Poll {
        self.lock();
        const asks = switch (self.state) {
            .poisoned, .closing, .closed => false,
            else => self.raw != null and !self.agent_runtime.shutting_down.load(.acquire),
        };
        self.unlock();
        if (!asks) return .none;
        const api = self.agent_runtime.api;
        const function = api.sessionControl().handoff() orelse return .{ .failed = .other };
        // Without memory for the answer the next poll asks again.
        var reply = saved_session.call(self.agent_runtime.allocator, api, function, self.raw, session_handoff.poll_request) catch return .none;
        defer reply.deinit(self.agent_runtime.allocator);
        return switch (reply) {
            .ok => |bytes| session_handoff.decodePoll(self.agent_runtime.allocator, bytes),
            .refused => |refused| .{ .failed = refused.refusal },
            .contract_violation => .{ .failed = .other },
        };
    }

    /// Declines a request, or prepares to let go of the Session, or takes that
    /// back. The last two hold the Session's single-operation lane like an
    /// export: no Run starts meanwhile, and letting go may write the shared
    /// copy. Declining is for a busy Session and does not hold it.
    ///
    /// One request is never both granted and declined. Letting go waits for a
    /// decline under way, and AgentCore then says that nobody waits any more;
    /// from there on nothing is declined until it was refused or taken back.
    pub fn answerHandoff(self: *Session, answer: session_handoff.Answer) Error!session_handoff.Result {
        if (!self.retainReference()) return error.SessionClosing;
        defer self.releaseReference();
        const declines = answer == .decline;
        self.lock();
        if (!declines) while (self.declines_in_progress != 0) self.wait();
        const refusal: ?Error = if (self.agent_runtime.shutting_down.load(.acquire))
            error.RuntimeShuttingDown
        else if (if (declines) self.letting_go else self.credential_updates_in_progress != 0)
            error.SessionNotIdle
        else switch (self.state) {
            .poisoned => error.SessionPoisoned,
            .closing, .closed => error.SessionClosing,
            .idle => null,
            .queued, .running, .waiting_ui, .compact_queued, .compacting, .checkpointing => if (declines) null else error.SessionNotIdle,
        };
        if (refusal) |err| {
            self.unlock();
            return err;
        }
        // Closing waits for the reference above before it gives this up.
        const raw = self.raw orelse {
            self.unlock();
            return error.SessionClosing;
        };
        if (declines) {
            self.declines_in_progress += 1;
        } else {
            self.state = .checkpointing;
            if (answer == .prepare_yield) self.letting_go = true;
        }
        self.unlock();

        const result = self.callHandoff(raw, answer);

        self.lock();
        defer self.unlock();
        if (declines) {
            self.declines_in_progress -= 1;
        } else {
            if (self.state == .checkpointing) self.state = .idle;
            switch (answer) {
                .prepare_yield => self.letting_go = result == .ready,
                .abort_yield => if (result == .done) {
                    self.letting_go = false;
                },
                .decline => unreachable,
            }
        }
        self.broadcast();
        return result;
    }

    fn callHandoff(self: *Session, raw: *wire.SessionHandle, answer: session_handoff.Answer) session_handoff.Result {
        const api = self.agent_runtime.api;
        const function = api.sessionControl().handoff() orelse return .{ .failed = .other };
        var buffer: [session_handoff.max_request_bytes]u8 = undefined;
        var reply = saved_session.call(self.agent_runtime.allocator, api, function, @as(?*wire.SessionHandle, raw), session_handoff.encodeAnswer(answer, &buffer)) catch return .{ .failed = .other };
        defer reply.deinit(self.agent_runtime.allocator);
        return switch (reply) {
            .ok => |bytes| if (answer == .prepare_yield) session_handoff.decodeYield(self.agent_runtime.allocator, bytes) else .done,
            .refused => |refused| .{ .failed = refused.refusal },
            .contract_violation => .{ .failed = .other },
        };
    }

    pub fn releaseReference(self: *Session) void {
        self.lock();
        defer self.unlock();
        std.debug.assert(self.active_refs > 0);
        self.active_refs -= 1;
        if (self.active_refs == 0) self.broadcast();
    }

    pub fn recordTerminationSignal(self: *Session, signal: TerminationSignal) void {
        self.lock();
        defer self.unlock();
        if (!self.run_done) setTerminationSignalLocked(self, signal);
    }

    pub fn stopEventDelivery(self: *Session) void {
        self.lock();
        self.event_delivery_stopped.store(true, .release);
        const callbacks = self.active_callback_refs != 0;
        self.unlock();
        // A new callback sees the sticky state before waiting. Only existing
        // callback owners can already be asleep on the queue condition.
        if (callbacks) self.agent_runtime.events.stopWaiting(&self.event_delivery_stopped);
    }

    pub fn close(self: *Session, interruption: ExternalInterruption) Error!void {
        self.lock();
        if (self.state == .closed) {
            self.unlock();
            return;
        }
        if (self.state == .closing) {
            while (!self.close_finished) self.wait();
            if (!self.close_failed) {
                self.unlock();
                return;
            }
            self.close_finished = false;
            self.close_failed = false;
            self.unlock();
            return self.destroyRawSession();
        }
        self.control_block.disableNewLeases();
        const compact_active = self.state == .compact_queued or self.state == .compacting;
        const operation_done = if (compact_active) self.compact_done else self.run_done;
        var should_abort_now = compact_active and self.core_call_in_progress and !operation_done and
            self.abort_calls_in_progress == 0 and
            self.raw_compact_abort_status_code == null;
        if (should_abort_now) self.abort_calls_in_progress += 1;
        const run_id = self.active_run_id;
        const compact_id = self.active_compact_id;
        self.close_interruption = interruption;
        self.state = .closing;
        self.event_delivery_stopped.store(true, .release);
        const signal: TerminationSignal = .{ .interrupted = interruption };
        if (compact_active) {
            if (!self.compact_done) {
                self.compact_cancel_requested = true;
                if (self.compact_interruption == null)
                    self.compact_interruption = interruption;
            }
            if (!self.compact_done and !self.compact_started)
                self.finishPreparedCompactLocked();
        } else {
            if (!self.run_done) setTerminationSignalLocked(self, signal);
            if (self.ui_active) self.controlled_callback_close = interruption;
            wakeUiLocked(self);
            if (!self.run_done and !self.run_started) self.finishPreparedRunLocked();
            should_abort_now = self.registerRunAbortLocked(false);
        }
        self.broadcast();
        self.unlock();

        // Closing admission first prevents a concurrent prepare from resetting
        // the sticky exit state between installation and the callback join.
        self.stopEventDelivery();

        if (should_abort_now) {
            if (compact_active) self.abortCompact(compact_id) else self.abortRun(run_id, signal);
        }

        self.lock();
        while (if (compact_active)
            (!self.compact_done and !self.compact_started)
        else
            (!self.run_done and !self.run_started)) self.wait();
        const should_abort_late = if (!compact_active)
            !should_abort_now and self.registerRunAbortLocked(false)
        else
            !should_abort_now and self.core_call_in_progress and !self.compact_done and
                self.abort_calls_in_progress == 0 and
                self.raw_compact_abort_status_code == null;
        if (compact_active and should_abort_late) self.abort_calls_in_progress += 1;
        self.unlock();
        if (should_abort_late) {
            if (compact_active) self.abortCompact(compact_id) else self.abortRun(run_id, signal);
        }

        self.lock();
        while (!(if (compact_active) self.compact_done else self.run_done)) self.wait();
        while (self.abort_calls_in_progress != 0) self.wait();
        while (self.active_refs != 0) self.wait();
        self.unlock();

        // Never wait for Agent control references while holding a caller-owned or
        // Session lock. A worker may need both to publish terminal completion
        // and release the execution base lease.
        self.control_block.waitForLeaseQuiescence();

        return self.destroyRawSession();
    }

    pub fn closeOutcome(
        self: *Session,
        interruption: ExternalInterruption,
    ) CloseOutcome {
        self.close(interruption) catch |err| {
            self.lock();
            defer self.unlock();
            return .{ .failure = .{
                .err = err,
                .session_disposition = self.dispositionLocked(),
            } };
        };
        return .closed;
    }

    fn destroyRawSession(self: *Session) Error!void {
        self.lock();
        const skill = self.skill_restore_inputs;
        self.skill_restore_inputs = null;
        self.unlock();
        if (skill) |inputs| inputs.deinit() catch |err| {
            self.lock();
            self.close_finished = true;
            self.close_failed = true;
            self.broadcast();
            self.unlock();
            return err;
        };
        var diagnostic = emptyOwnedBytes();
        const status = self.agent_runtime.api.session().destroy()(self.raw, &diagnostic);
        releaseOwned(self.agent_runtime.api, &diagnostic);
        const typed_status = sdk.Status.fromCode(status) catch null;
        self.lock();
        self.close_finished = true;
        if (typed_status == null or !isSessionDestroyStatus(typed_status.?)) {
            self.dependency_contract_failure = true;
            self.close_failed = true;
        } else if (typed_status == .ok) {
            self.raw = null;
            self.state = .closed;
            self.close_failed = false;
        } else {
            self.close_failed = true;
        }
        self.broadcast();
        const failed = self.close_failed;
        self.unlock();
        if (failed) return error.SessionDestroyFailed;
    }

    pub fn executeBegunRun(self: *Session, run_id: u64, generation: u64) TerminalResult {
        // Read before Core has this Run: a stop or close that comes meanwhile
        // needs no abort and is found right below.
        const earlier_jobs = self.backgroundJobs() catch null;
        defer if (earlier_jobs) |jobs| jobs.deinit();
        self.lock();
        std.debug.assert(run_id == self.active_run_id);
        std.debug.assert(generation == self.active_run_generation);
        std.debug.assert(self.run_started and !self.run_done);
        if (self.cancel_requested or self.state == .closing) {
            const terminal = self.finishBeforeCoreCallLocked();
            self.unlock();
            _ = self.agent_runtime.notifyEventConsumer();
            return terminal;
        }
        const input = &self.run_input.?;
        const has_images = input.* == .multimodal and input.multimodal.has_images;

        var options = std.mem.zeroes(wire.RunOptionsV1);
        options.struct_size = @sizeOf(wire.RunOptionsV1);
        options.max_turns = wire.MAX_TURNS_V1;
        // Core samples the process date and timezone at Run admission.
        // Skill Runs carry the date block under the same SYSTEM policy.
        options.time_context_code = wire.TIME_CONTEXT_SYSTEM;
        options.stream_retry_budget = stream_retry_budget;
        // The Host context blocks MetaWork sends: the Skill the user
        // selected for a multimodal message (#201), and Product's note on a
        // turn the Conversation lost, for a recovery Run (#701). Each such
        // Run sends exactly one; every other Run sends none.
        if (input.* == .multimodal) if (input.multimodal.selected_skill_block) |*selected_skill_block| {
            options.context_blocks = @ptrCast(selected_skill_block);
            options.context_block_count = 1;
        };
        if (input.* == .recovery) {
            options.context_blocks = @ptrCast(&input.recovery.block);
            options.context_block_count = 1;
        }
        self.core_call_in_progress = true;
        self.unlock();
        // A successful Core call must still populate and validate the complete
        // fixed-layout result. Zero initialization makes a missing write fail
        // deterministically on `struct_size` instead of exposing undefined data.
        var result = std.mem.zeroes(wire.RunResultV1);
        var diagnostic = emptyOwnedBytes();
        // The Run's input as Core reads it. A Run that lacks a tool goes
        // through the constrained entry, whose policy leaves it out.
        var skill_scratch: std.heap.FixedBufferAllocator = undefined;
        const run_input: wire.RunInputV1 = switch (input.*) {
            .multimodal => |parts| .{
                .struct_size = @sizeOf(wire.RunInputV1),
                .kind_code = wire.RUN_INPUT_MULTIMODAL,
                .text = sdk.bytesView(""),
                .skill_id = sdk.bytesView(""),
                .catalog_revision = sdk.bytesView(""),
                .arguments_json = sdk.bytesView(""),
                .parts = if (parts.parts.len == 0) null else parts.parts.ptr,
                .part_count = parts.parts.len,
                .reserved = [_]u64{0} ** 2,
            },
            .text => |text| .{
                .struct_size = @sizeOf(wire.RunInputV1),
                .kind_code = wire.RUN_INPUT_TEXT,
                .text = sdk.bytesView(text),
                .skill_id = sdk.bytesView(""),
                .catalog_revision = sdk.bytesView(""),
                .arguments_json = sdk.bytesView(""),
                .parts = null,
                .part_count = 0,
                .reserved = [_]u64{0} ** 2,
            },
            .recovery => |recovery| .{
                .struct_size = @sizeOf(wire.RunInputV1),
                .kind_code = wire.RUN_INPUT_TEXT,
                .text = sdk.bytesView(recovery.storage[0..recovery.text_len]),
                .skill_id = sdk.bytesView(""),
                .catalog_revision = sdk.bytesView(""),
                .arguments_json = sdk.bytesView(""),
                .parts = null,
                .part_count = 0,
                .reserved = [_]u64{0} ** 2,
            },
            .continue_history, .goal => .{
                .struct_size = @sizeOf(wire.RunInputV1),
                .kind_code = if (input.* == .goal) wire.RUN_INPUT_GOAL_CONTINUATION else wire.RUN_INPUT_CONTINUE_HISTORY,
                .text = sdk.bytesView(""),
                .skill_id = sdk.bytesView(""),
                .catalog_revision = sdk.bytesView(""),
                .arguments_json = sdk.bytesView(""),
                .parts = null,
                .part_count = 0,
                .reserved = [_]u64{0} ** 2,
            },
            .skill => |skill| skill_input: {
                skill_scratch = std.heap.FixedBufferAllocator.init(skill.encoding_scratch);
                const arguments_json = sdk.encodeSkillArguments(
                    skill_scratch.allocator(),
                    skill.argument_values,
                ) catch unreachable;
                break :skill_input .{
                    .struct_size = @sizeOf(wire.RunInputV1),
                    .kind_code = wire.RUN_INPUT_SKILL,
                    .text = sdk.bytesView(""),
                    .skill_id = sdk.bytesView(skill.skill_id),
                    .catalog_revision = sdk.bytesView(skill.catalog_revision),
                    .arguments_json = sdk.bytesView(arguments_json),
                    .parts = null,
                    .part_count = 0,
                    .reserved = [_]u64{0} ** 2,
                };
            },
        };
        const session_api = self.agent_runtime.api.session();
        const constrained_entry = if (self.run_constraints_json != null) session_api.runInputConstrained() else null;
        // Set anew each time: Core's own copy may have gone with an older
        // checkpoint. One it does not take leaves the Run unasked for.
        const goal_status = if (input.* == .goal) self.setGoal(input.goal, &diagnostic) else wire.STATUS_OK;
        const status = if (goal_status != wire.STATUS_OK) goal_status else if (constrained_entry) |run_constrained| constrained: {
            const constraints: wire.RunConstraintsV1 = .{
                .struct_size = @sizeOf(wire.RunConstraintsV1),
                .reserved0 = 0,
                .policy_json = sdk.bytesView(self.run_constraints_json.?),
                .ctx = null,
                .on_request = null,
                .retain = null,
                .release = null,
                .reserved = [_]u64{0} ** 2,
            };
            break :constrained run_constrained(self.raw, run_id, &run_input, &options, &constraints, &result, &diagnostic);
        } else session_api.runInput()(self.raw, run_id, &run_input, &options, &result, &diagnostic);
        const typed_status = sdk.Status.fromCode(status) catch null;
        const diagnostic_valid = self.copyTerminalDiagnostic(diagnostic);
        releaseOwned(self.agent_runtime.api, &diagnostic);

        self.lock();
        self.core_call_in_progress = false;
        self.input_ready = false;
        while (self.input_calls_in_progress != 0 or self.permission_update_in_progress) self.wait();
        if (self.active_callback_refs != 0) {
            self.recordCallbackRejectionLocked(.{ .boundary = .core_return, .reason = .callbacks_in_flight });
            self.failCoreIdentityLocked();
            while (self.active_callback_refs != 0) self.wait();
        }
        while (self.abort_calls_in_progress != 0) self.wait();
        var closing = self.state == .closing;
        const continues_history = self.run_input.? == .continue_history;
        const goal_refused = goal_status != wire.STATUS_OK;
        const goal_given = self.run_input.? == .goal and !goal_refused;
        var completed_input = self.run_input.?;
        self.run_input = null;
        completed_input.deinit(self.agent_runtime.allocator);
        self.clearRunToolsLocked();
        var stop_reason: ?sdk.StopReason = null;
        var raw_stop_reason_code: ?u32 = null;
        var failure: ?TerminalFailure = null;
        var durable_budget: ?DurableBudgetObservation = null;
        var refused_before_admission = false;
        var background_commands: session_control.BackgroundCommands = .none;
        var saved_copy: session_control.SavedCopy = .none;
        if (!diagnostic_valid) {
            self.dependency_contract_failure = true;
            failure = .dependency_contract;
            self.state = .poisoned;
        } else if (typed_status) |known_status| {
            // Core reports a callback failure, but the failed boundary may be
            // unrouteable (for example an invalid Host tool context).
            if (known_status == .callback_failed and !self.dependency_contract_failure and
                self.first_host_failure == null and self.controlled_callback_close == null)
                setTerminationSignalLocked(self, .{ .callback_failure = .event });

            // Admission counts and transcript results are defined even on failed Runs.
            const copy = self.savedCopy(result.transcript_outcome_code, result.transcript_error_code);
            saved_copy = copy orelse .none;
            if (!self.submitted_inputs.reconcile(result.input_accepted_count, result.input_adopted_count) or copy == null) {
                self.dependency_contract_failure = true;
                failure = .dependency_contract;
                self.state = .poisoned;
            }
            const disposition = runStatusDisposition(known_status, has_images);
            if (disposition == null) {
                self.dependency_contract_failure = true;
                failure = .dependency_contract;
                self.state = .poisoned;
            }
            if (!self.dependency_contract_failure and known_status == .ok) {
                if (result.struct_size != @sizeOf(wire.RunResultV1) or
                    !allZero(&result.reserved) or
                    !runCheckpointFieldsValid(result))
                {
                    self.dependency_contract_failure = true;
                    failure = .dependency_contract;
                    self.state = .poisoned;
                } else {
                    durable_budget = .{
                        .durable_usage_bytes = result.durable_usage_bytes,
                        .required_checkpoint_bytes = result.required_checkpoint_bytes,
                    };
                    raw_stop_reason_code = result.stop_reason_code;
                    if (sdk.StopReason.fromCode(result.stop_reason_code)) |reason| {
                        if (runStopReasonValid(result.checkpoint_outcome_code, reason)) {
                            stop_reason = reason;
                        } else {
                            self.dependency_contract_failure = true;
                            failure = .dependency_contract;
                            self.state = .poisoned;
                        }
                    } else |_| {
                        self.dependency_contract_failure = true;
                        failure = .dependency_contract;
                        self.state = .poisoned;
                    }
                }
            } else if (!self.dependency_contract_failure) {
                if (known_status == .checkpoint_budget_required and
                    (result.struct_size != @sizeOf(wire.RunResultV1) or
                        !runCheckpointFieldsValid(result) or
                        result.checkpoint_outcome_code != wire.RUN_CHECKPOINT_BUDGET_REQUIRED))
                {
                    self.dependency_contract_failure = true;
                    failure = .dependency_contract;
                    self.state = .poisoned;
                } else {
                    if (known_status == .checkpoint_budget_required) durable_budget = .{
                        .durable_usage_bytes = result.durable_usage_bytes,
                        .required_checkpoint_bytes = result.required_checkpoint_bytes,
                    };
                    failure = .abi_status;
                    refused_before_admission = (goal_refused and disposition.? == .reusable) or
                        (continues_history and self.continueRefusedBeforeAdmissionLocked(known_status, run_id));
                    if (disposition.? == .poisoned and !refused_before_admission) self.state = .poisoned;
                }
            }
        } else {
            self.dependency_contract_failure = true;
            failure = .dependency_contract;
            self.state = .poisoned;
        }
        if (!self.dependency_contract_failure and typed_status == .ok and
            (self.callback_fatal_observed or self.output_segment != null or self.terminal_phase == null or
                self.terminal_phase == .poisoned or
                (stop_reason == .aborted and self.terminal_phase != .aborted)))
        {
            self.recordCallbackRejectionLocked(.{ .boundary = .core_return, .reason = if (self.callback_fatal_observed) .fatal_returned_ok else .invalid_terminal });
            self.failCoreIdentityLocked();
        }
        if (!self.dependency_contract_failure and self.state != .closing) {
            if (self.terminal_phase == .poisoned or
                (self.input_window_started and typed_status != .ok and self.terminal_phase == null))
            {
                self.state = .poisoned;
            } else if (self.input_window_started and self.terminal_phase == .failed and typed_status != .ok and
                self.state != .poisoned)
            {
                self.confirmRunDispositionLocked();
            }
        }
        // Reconcile while this Run still owns admission, before the common
        // dependency-failure/disposition epilogue can return the Session idle.
        if (!self.dependency_contract_failure and typed_status == .ok and stop_reason != null and
            ((stop_reason.? == .api_error) != (self.model_error != null)))
        {
            self.recordCallbackRejectionLocked(.{
                .boundary = .core_return,
                .reason = if (self.model_error == null) .missing_model_error else .unexpected_model_error,
                .event = .model_error,
            });
            self.failCoreIdentityLocked();
        }
        // The user stopped the Run, so what it left in the background stops
        // before anyone hears that it ended. Not the lock but `run_done` keeps
        // the Session from being closed or used meanwhile, and every call made
        // beside the Run has returned, as Core asks of the calls that follow.
        if (!self.dependency_contract_failure and typed_status == .ok and stop_reason == .aborted and self.stoppedByUserLocked()) {
            self.unlock();
            const stopped = self.stopRunCommands(run_id, earlier_jobs);
            self.lock();
            stopped catch {
                self.dependency_contract_failure = true;
            };
            closing = closing or self.state == .closing;
        } else if (!self.dependency_contract_failure and typed_status == .ok) {
            self.unlock();
            background_commands = self.backgroundCommands(earlier_jobs);
            self.lock();
            closing = closing or self.state == .closing;
        }
        // Not before every call made beside the Run has returned: Core takes one
        // change at a time.
        if (goal_given and !self.dependency_contract_failure) {
            self.unlock();
            self.clearGoal();
            self.lock();
            closing = closing or self.state == .closing;
        }
        if (self.dependency_contract_failure) {
            failure = .dependency_contract;
            self.state = .poisoned;
        } else {
            self.input_counts = .{ .accepted = result.input_accepted_count, .adopted = result.input_adopted_count };
        }
        if (closing) self.state = .closing;
        self.run_started = false;
        self.run_done = true;
        if (self.state != .closing and self.state != .poisoned) self.state = .idle;
        const verification = if (self.live_permission_target) |target| self.verifyRunPermissionLocked(target) else null;
        self.live_permission_target = null;
        if (verification) |value| if (value == .unavailable and self.state == .idle) {
            self.state = .poisoned;
        };
        var terminal = self.takeTerminalResultLocked(
            typed_status,
            status,
            stop_reason,
            raw_stop_reason_code,
            failure,
            durable_budget,
        );
        terminal.permission_verification = verification;
        terminal.saved_copy = saved_copy;
        terminal.background_commands = background_commands;
        if (terminal.failure == null) if (terminal.model_error) |*refusal| if (refusal.inputRefusal() != null) {
            self.left_out_run_id = refusal.run_id;
        };
        // A later check that found the Session unusable outranks the refusal.
        terminal.refused_before_admission = refused_before_admission and
            terminal.failure == .abi_status and terminal.session_disposition_at_completion != .poisoned;
        self.broadcast();
        self.unlock();
        _ = self.agent_runtime.notifyEventConsumer();
        return terminal;
    }

    /// AgentCore's `jobs->list`, as far as stopping commands needs it: the
    /// shell commands this Session has put in the background so far, ended
    /// ones too.
    const BackgroundJobs = struct {
        const Command = struct { id: []const u8, status: []const u8 };
        shell: []const Command,

        fn has(self: BackgroundJobs, id: []const u8) bool {
            for (self.shell) |command| if (std.mem.eql(u8, command.id, id)) return true;
            return false;
        }
    };

    /// Null when AgentCore refused or memory ran out.
    fn backgroundJobs(self: *Session) error{ContractViolation}!?std.json.Parsed(BackgroundJobs) {
        const allocator = self.agent_runtime.allocator;
        const api = self.agent_runtime.api;
        var reply = saved_session.call(allocator, api, api.jobs().list(), self.raw, "{}") catch return null;
        defer reply.deinit(allocator);
        return switch (reply) {
            .ok => |bytes| std.json.parseFromSlice(BackgroundJobs, allocator, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
                error.OutOfMemory => null,
                else => error.ContractViolation,
            },
            .refused => null,
            .contract_violation => error.ContractViolation,
        };
    }

    /// `earlier` was listed before this Run began.
    fn backgroundCommands(self: *Session, earlier: ?std.json.Parsed(BackgroundJobs)) session_control.BackgroundCommands {
        const now = (self.backgroundJobs() catch null) orelse return .own;
        defer now.deinit();
        var found: session_control.BackgroundCommands = .none;
        for (now.value.shell) |command| if (std.mem.eql(u8, command.status, "running")) {
            const before = earlier orelse return .own;
            if (!before.value.has(command.id)) return .own;
            found = .earlier;
        };
        return found;
    }

    /// Core's status for making `objective` the Session's goal, in place of
    /// any other and without a budget.
    fn setGoal(self: *Session, objective: []const u8, diagnostic: *wire.OwnedBytesV1) u32 {
        var request = std.mem.zeroes(wire.GoalSetV1);
        request.struct_size = @sizeOf(wire.GoalSetV1);
        request.objective = sdk.bytesView(objective);
        return self.agent_runtime.api.goal().set()(self.raw, &request, diagnostic);
    }

    /// The goal was that of one Run. Left there, Core would keep it in the
    /// checkpoint that follows, though it may be reached. Where Core does not
    /// take it back it stays until the next round sets its own: no reason to
    /// give up the turn.
    fn clearGoal(self: *Session) void {
        var diagnostic = emptyOwnedBytes();
        _ = self.agent_runtime.api.goal().clear()(self.raw, &diagnostic);
        releaseOwned(self.agent_runtime.api, &diagnostic);
    }

    fn stoppedByUserLocked(self: *const Session) bool {
        const signal = self.termination_signal orelse return false;
        return signal == .interrupted and signal.interrupted == .user_cancel;
    }

    /// Stops the commands this Run put in the background, whether the model
    /// asked for it or AgentCore moved them there. Those in `earlier`, listed
    /// before the Run began, stay: the user may be using a server an earlier
    /// Run started. Without that list nobody can tell them apart and none is
    /// stopped. Not under the lock: AgentCore stops one within seconds on
    /// Windows, but on macOS waits for the killed shell without a limit, as
    /// when it stops one in the foreground.
    ///
    /// What AgentCore does not reach goes on:
    /// - a process the command detached itself (`&`, `nohup`,
    ///   `Start-Process`) once its shell has ended: AgentCore lists none;
    /// - one that left the process group on macOS, or on Windows was started
    ///   by a service or the task scheduler, or whose command got no Job
    ///   Object. AgentCore reports such a command stopped all the same;
    /// - a command that only reads, which AgentCore started while the model
    ///   was still answering in a Session without Skills for the model: it is
    ///   listed under no Session. It writes no file.
    fn stopRunCommands(self: *Session, run_id: u64, earlier: ?std.json.Parsed(BackgroundJobs)) error{ContractViolation}!void {
        const began_ms = bootMilliseconds(self.agent_runtime.io);
        var stopped: u32 = 0;
        // Null when it is not known which commands are this Run's.
        var not_stopped: ?u32 = null;
        if (earlier) |before| if (try self.backgroundJobs()) |now| {
            defer now.deinit();
            var left: u32 = 0;
            for (now.value.shell) |command| {
                if (!std.mem.eql(u8, command.status, "running") or before.value.has(command.id)) continue;
                switch (try self.stopCommand(command.id)) {
                    .stopped => stopped += 1,
                    .ended_itself => {},
                    .not_stopped => left += 1,
                }
            }
            not_stopped = left;
        };
        if (stopped == 0 and not_stopped == 0) return;
        if (self.agent_runtime.log_sink) |sink| sink.record(if (not_stopped == 0) .info else .warn, .@"run.background_commands_stopped", .{
            .task_id = self.task_id,
            .run_id = run_id,
            .stopped = stopped,
            .not_stopped = not_stopped,
            .elapsed_ms = bootMilliseconds(self.agent_runtime.io) -| began_ms,
        });
    }

    fn stopCommand(self: *Session, id: []const u8) error{ContractViolation}!enum { stopped, ended_itself, not_stopped } {
        const allocator = self.agent_runtime.allocator;
        const api = self.agent_runtime.api;
        const request = std.json.Stringify.valueAlloc(allocator, .{ .kind = "shell", .id = id }, .{}) catch return .not_stopped;
        defer allocator.free(request);
        // Without memory for the answer nobody knows whether it stopped.
        var reply = saved_session.call(allocator, api, api.jobs().cancel(), self.raw, request) catch return .not_stopped;
        defer reply.deinit(allocator);
        return switch (reply) {
            .ok => .stopped,
            // The Session was usable a moment ago, so this is the command's state.
            .refused => |refused| if (refused.status_code == wire.STATUS_INVALID_STATE) .ended_itself else .not_stopped,
            .contract_violation => error.ContractViolation,
        };
    }

    fn finishBeforeCoreCallLocked(self: *Session) TerminalResult {
        std.debug.assert(!self.core_call_in_progress);
        if (self.run_input) |*input| {
            input.deinit(self.agent_runtime.allocator);
            self.run_input = null;
        }
        self.clearRunToolsLocked();
        self.run_started = false;
        self.run_done = true;
        if (self.state != .closing and self.state != .poisoned) self.state = .idle;
        if (self.dependency_contract_failure and self.state != .closing) self.state = .poisoned;
        const terminal = self.takeTerminalResultLocked(null, null, null, null, if (self.dependency_contract_failure) .dependency_contract else null, null);
        self.broadcast();
        return terminal;
    }

    /// Register the first delivery, or one retry at the Core admission edge.
    /// Core calls and queue waits must happen after releasing the Session lock.
    fn registerRunAbortLocked(self: *Session, after_start: bool) bool {
        if (self.run_done or !self.core_call_in_progress or
            self.termination_signal == null or self.abort_status == .ok) return false;
        if (after_start) {
            if (self.abort_retried_after_start) return false;
            if (self.abort_calls_in_progress != 0) {
                self.abort_retry_pending = true;
                return false;
            }
            self.abort_retried_after_start = true;
            self.abort_retry_pending = false;
        } else if (self.abort_calls_in_progress != 0 or self.raw_abort_status_code != null) {
            return false;
        }
        self.abort_calls_in_progress += 1;
        return true;
    }

    fn abortRun(self: *Session, run_id: u64, signal: TerminationSignal) void {
        while (true) {
            var diagnostic = emptyOwnedBytes();
            const status = self.agent_runtime.api.session().abort()(
                self.raw,
                run_id,
                abortReason(signal),
                &diagnostic,
            );
            releaseOwned(self.agent_runtime.api, &diagnostic);
            self.lock();
            std.debug.assert(self.abort_calls_in_progress != 0);
            if (self.active_run_id == run_id) {
                const known = sdk.Status.fromCode(status) catch null;
                if (known == null or !isAbortStatus(known.?))
                    self.dependency_contract_failure = true;
                // Acceptance is monotonic, even if another path reports late.
                if (self.abort_status != .ok) {
                    self.raw_abort_status_code = status;
                    self.abort_status = known;
                }
            }
            self.abort_calls_in_progress -= 1;
            const retry = self.active_run_id == run_id and
                self.abort_retry_pending and self.input_window_started and
                self.registerRunAbortLocked(true);
            self.broadcast();
            self.unlock();
            if (!retry) return;
        }
    }

    fn finishPreparedRunLocked(self: *Session) void {
        std.debug.assert(!self.run_started and !self.core_call_in_progress);
        if (self.run_input) |*input| {
            input.deinit(self.agent_runtime.allocator);
            self.run_input = null;
        }
        self.clearRunToolsLocked();
        if (self.terminal_diagnostic) |buffer| {
            self.agent_runtime.allocator.free(buffer);
            self.terminal_diagnostic = null;
        }
        self.model_error = null;
        self.environment_fault = null;
        self.terminal_phase = null;
        self.callback_fatal_observed = false;
        self.run_done = true;
        if (self.state != .closing and self.state != .poisoned) self.state = .idle;
        self.broadcast();
    }

    fn finishPreparedCompactLocked(self: *Session) void {
        std.debug.assert(!self.compact_started and !self.core_call_in_progress);
        if (self.compact_terminal_diagnostic) |buffer| {
            self.agent_runtime.allocator.free(buffer);
            self.compact_terminal_diagnostic = null;
        }
        self.compact_done = true;
        if (self.state != .closing and self.state != .poisoned) self.state = .idle;
        self.broadcast();
    }

    fn finishCompactBeforeCoreCallLocked(self: *Session) CompactTerminalResult {
        std.debug.assert(!self.core_call_in_progress);
        self.compact_started = false;
        self.compact_done = true;
        if (self.state != .closing and self.state != .poisoned) self.state = .idle;
        const terminal = self.takeCompactTerminalResultLocked(
            null,
            null,
            .aborted,
            null,
            null,
        );
        self.broadcast();
        return terminal;
    }

    fn abortCompact(self: *Session, operation_id: u64) void {
        var diagnostic = emptyOwnedBytes();
        const status_code = self.agent_runtime.api.sessionControl().abortCompact()(
            self.raw,
            operation_id,
            &diagnostic,
        );
        releaseOwned(self.agent_runtime.api, &diagnostic);
        self.lock();
        std.debug.assert(self.abort_calls_in_progress != 0);
        if (self.active_compact_id == operation_id) {
            self.raw_compact_abort_status_code = status_code;
            self.compact_abort_status = sdk.Status.fromCode(status_code) catch null;
            if (self.compact_abort_status == null or
                !isCompactAbortStatus(self.compact_abort_status.?))
                self.dependency_contract_failure = true;
        }
        self.abort_calls_in_progress -= 1;
        self.broadcast();
        self.unlock();
    }

    fn copyCompactDiagnostic(self: *Session, diagnostic: wire.OwnedBytesV1) bool {
        const bytes = sdk.borrowedBytes(.{
            .ptr = diagnostic.ptr,
            .len = diagnostic.len,
        }) catch return false;
        const kept = session_wire.copyAsUtf8(self.compact_terminal_diagnostic orelse unreachable, bytes);
        self.compact_terminal_diagnostic_len = kept.len;
        self.compact_terminal_diagnostic_truncated = kept.truncated;
        return true;
    }

    fn takeCompactTerminalResultLocked(
        self: *Session,
        abi_status: ?sdk.Status,
        raw_status_code: ?u32,
        outcome: ?CompactOutcome,
        result: ?*const wire.CompactResultV1,
        failure: ?TerminalFailure,
    ) CompactTerminalResult {
        const storage = self.compact_terminal_diagnostic orelse unreachable;
        self.compact_terminal_diagnostic = null;
        return .{
            .allocator = self.agent_runtime.allocator,
            .diagnostic_storage = storage,
            .diagnostic_len = self.compact_terminal_diagnostic_len,
            .diagnostic_truncated = self.compact_terminal_diagnostic_truncated,
            .abi_status = abi_status,
            .raw_status_code = raw_status_code,
            .abort_status = self.compact_abort_status,
            .raw_abort_status_code = self.raw_compact_abort_status_code,
            .outcome = outcome,
            .before_context_tokens = if (result) |value| value.before_context_tokens else 0,
            .after_context_tokens = if (result) |value| value.after_context_tokens else 0,
            .input_tokens = if (result) |value| value.input_tokens else 0,
            .output_tokens = if (result) |value| value.output_tokens else 0,
            .cache_read_input_tokens = if (result) |value| value.cache_read_input_tokens else 0,
            .cache_creation_input_tokens = if (result) |value| value.cache_creation_input_tokens else 0,
            .interruption = self.compact_interruption,
            .failure = if (self.dependency_contract_failure)
                .dependency_contract
            else
                failure,
            .session_disposition_at_completion = self.dispositionLocked(),
        };
    }

    fn copyTerminalDiagnostic(self: *Session, diagnostic: wire.OwnedBytesV1) bool {
        const bytes = sdk.borrowedBytes(.{ .ptr = diagnostic.ptr, .len = diagnostic.len }) catch
            return false;
        const kept = session_wire.copyAsUtf8(self.terminal_diagnostic orelse unreachable, bytes);
        self.terminal_diagnostic_len = kept.len;
        self.terminal_diagnostic_truncated = kept.truncated;
        return true;
    }

    fn takeTerminalResultLocked(
        self: *Session,
        abi_status: ?sdk.Status,
        raw_status_code: ?u32,
        stop_reason: ?sdk.StopReason,
        raw_stop_reason_code: ?u32,
        failure: ?TerminalFailure,
        durable_budget: ?DurableBudgetObservation,
    ) TerminalResult {
        const storage = self.terminal_diagnostic orelse unreachable;
        self.terminal_diagnostic = null;
        const final_failure: ?TerminalFailure = if (self.dependency_contract_failure) .dependency_contract else failure;
        const observed_model_error = self.model_error;
        self.model_error = null;
        const observed_environment_fault = self.environment_fault;
        self.environment_fault = null;
        self.terminal_phase = null;
        self.callback_fatal_observed = false;
        return .{
            .allocator = self.agent_runtime.allocator,
            .diagnostic_storage = storage,
            .diagnostic_len = self.terminal_diagnostic_len,
            .diagnostic_truncated = self.terminal_diagnostic_truncated,
            .abi_status = abi_status,
            .raw_status_code = raw_status_code,
            .stop_reason = stop_reason,
            .raw_stop_reason_code = raw_stop_reason_code,
            .abort_status = self.abort_status,
            .raw_abort_status_code = self.raw_abort_status_code,
            .termination_signal = self.termination_signal,
            .first_callback_rejection = self.first_callback_rejection,
            .first_host_failure = self.first_host_failure,
            .controlled_callback_close = self.controlled_callback_close,
            .file_changes_lost = self.file_changes_lost.load(.acquire),
            .event_delivery_lost = self.event_delivery_lost.load(.acquire),
            .receipts = self.takeTerminalReceiptsLocked(),
            .failure = final_failure,
            .model_error = if (final_failure == .dependency_contract) null else observed_model_error,
            .environment_fault = if (final_failure == .dependency_contract) null else observed_environment_fault,
            .session_disposition_at_completion = self.dispositionLocked(),
            .durable_budget = durable_budget,
            .input_counts = if (self.dependency_contract_failure) null else self.input_counts,
        };
    }

    /// Only admitted + failed + statically reusable errors need confirmation.
    /// Background jobs can make describe BUSY; retain the static disposition.
    // Deliberate read-only exception to unlocked Core effects: describe does
    // not invoke Host callbacks. The Run still owns its operation slot; keeping
    // the mutex here excludes credential mutation and close through confirmation.
    fn confirmRunDispositionLocked(self: *Session) void {
        var encoded = emptyOwnedBytes();
        defer releaseOwned(self.agent_runtime.api, &encoded);
        var diagnostic = emptyOwnedBytes();
        defer releaseOwned(self.agent_runtime.api, &diagnostic);
        const code = self.agent_runtime.api.sessionControl().describe()(self.raw, &encoded, &diagnostic);
        if (code == wire.STATUS_BUSY and encoded.ptr == null and encoded.len == 0) return;
        if (code != wire.STATUS_OK) {
            self.state = .poisoned;
            return;
        }
        const bytes = sdk.borrowedBytes(.{ .ptr = encoded.ptr, .len = encoded.len }) catch {
            self.state = .poisoned;
            return;
        };
        var parsed = sdk.decodeSessionDescription(self.agent_runtime.allocator, bytes) catch {
            self.state = .poisoned;
            return;
        };
        defer parsed.deinit();
        const value = parsed.value;
        const matches = switch (self.core_session_identity) {
            .bound => |identity| std.mem.eql(u8, identity.bytes[0..identity.len], value.session_id),
            .unbound, .failed => false,
        };
        if (!value.registered or !matches or value.lifecycle != .idle) self.state = .poisoned;
    }

    /// Whether Core refused a `continue_history` Run before admitting it.
    /// Core answers INVALID_STATE both for a Conversation with nothing to
    /// continue, which leaves the Session as it was, and for a poisoned
    /// Session, and neither reports an event. Only a Session that describes
    /// itself idle with this Run's id unused was refused before admission;
    /// anything less certain is not, and the status decides as always.
    // Deliberate read-only exception to unlocked Core effects, as in
    // `confirmRunDispositionLocked`.
    fn continueRefusedBeforeAdmissionLocked(self: *Session, status: sdk.Status, run_id: u64) bool {
        if (self.input_window_started or self.terminal_phase != null) return false;
        switch (status) {
            // Core's own refusals of a Run it has not admitted.
            .busy, .stale_run => return true,
            .invalid_state => {},
            else => return false,
        }
        var encoded = emptyOwnedBytes();
        defer releaseOwned(self.agent_runtime.api, &encoded);
        var diagnostic = emptyOwnedBytes();
        defer releaseOwned(self.agent_runtime.api, &diagnostic);
        if (self.agent_runtime.api.sessionControl().describe()(self.raw, &encoded, &diagnostic) != wire.STATUS_OK) return false;
        const bytes = sdk.borrowedBytes(.{ .ptr = encoded.ptr, .len = encoded.len }) catch return false;
        var parsed = sdk.decodeSessionDescription(self.agent_runtime.allocator, bytes) catch return false;
        defer parsed.deinit();
        const value = parsed.value;
        return value.lifecycle == .idle and value.registered and value.last_run_id < run_id and
            self.bindDescribedIdentityLocked(value.session_id);
    }

    fn dispositionLocked(self: *const Session) SessionDisposition {
        return switch (self.state) {
            .poisoned => .poisoned,
            .closing, .closed => .closing,
            .idle, .queued, .running, .waiting_ui, .compact_queued, .compacting, .checkpointing => .reusable,
        };
    }

    pub fn deinit(self: *Session) void {
        std.debug.assert(self.state == .closed);
        std.debug.assert(self.active_refs == 0);
        std.debug.assert(self.active_callback_refs == 0);
        std.debug.assert(self.compact_done);
        std.debug.assert(self.skill_restore_inputs == null);
        std.debug.assert(self.run_image == null);
        if (self.image_fixture_binding) |*binding| binding.deinit(self.agent_runtime.allocator);
        self.pending_outputs.deinit(self.agent_runtime.allocator);
        self.pending_receipts.deinit(self.agent_runtime.allocator);
        self.shown_outputs.deinit(self.agent_runtime.allocator);
        self.presented_paths.deinit(self.agent_runtime.allocator);
        self.mcp_tools.deinit();
        self.control_block.deinit();
        self.agent_runtime.allocator.destroy(self.control_block);
        if (self.run_input) |*input|
            input.deinit(self.agent_runtime.allocator);
        if (self.terminal_diagnostic) |buffer| self.agent_runtime.allocator.free(buffer);
        if (self.compact_terminal_diagnostic) |buffer|
            self.agent_runtime.allocator.free(buffer);
        if (self.ui_request_json) |json| self.agent_runtime.allocator.free(json);
        self.ui_request_facts.deinit(self.agent_runtime.allocator);
        if (self.ui_response_json) |json| self.agent_runtime.allocator.free(json);
        self.agent_runtime.allocator.free(self.provider_id);
        self.agent_runtime.allocator.free(self.workspace_root);
        self.agent_runtime.allocator.free(self.workspace_home);
        self.agent_runtime.allocator.free(self.workspace_epoch);
    }

    pub fn configureImageGenerationForTesting(self: *Session, input: ?ImageGenerationTestBinding) !void {
        if (self.agent_runtime.image_test == null) return error.InvalidLimits;
        var owned: ?image_generation.OwnedBinding = if (input) |binding|
            try image_generation.OwnedBinding.initForTesting(self.agent_runtime.allocator, binding)
        else
            null;
        errdefer if (owned) |*binding| binding.deinit(self.agent_runtime.allocator);
        self.lock();
        defer self.unlock();
        if (self.state != .idle) return error.SessionNotIdle;
        if (self.image_fixture_binding) |*binding| binding.deinit(self.agent_runtime.allocator);
        self.image_fixture_binding = owned;
    }

    fn clearRunToolsLocked(self: *Session) void {
        std.debug.assert(self.image_calls.first == null and self.vision_calls.first == null and self.knowledge_calls.first == null);
        std.debug.assert(self.video_jobs.calls.first == null and self.audio_jobs.calls.first == null);
        for (self.delivery_calls) |call| std.debug.assert(call == null);
        if (self.run_image) |*image| image.deinit(self.agent_runtime.allocator);
        self.run_image = null;
        self.run_office = null;
        self.run_vision = null;
        self.run_knowledge = null;
        self.run_delivery = null;
        self.run_mcp_manage = null;
        self.run_scheduled_tasks = null;
        self.run_memory = null;
        if (self.run_constraints_json) |json| self.agent_runtime.allocator.free(json);
        self.run_constraints_json = null;
        self.video_jobs.input = null;
        self.audio_jobs.input = null;
    }

    fn imageLimits(self: *const Session) image_generation.Limits {
        return if (self.agent_runtime.image_test) |options| options.limits else image_generation.production_limits;
    }

    fn retainHostCallback(runtime: *Runtime, raw_run: ?*const wire.RunContextV1) ?*Session {
        const identity = sdk.validateRunContext(raw_run) catch return null;
        runtime.sessions_mutex.lockUncancelable(runtime.io);
        var retained: ?*Session = null;
        for (runtime.sessions) |entry| {
            const candidate = entry orelse continue;
            candidate.lock();
            const matches = candidate.raw != null and candidate.raw.? == identity.session;
            candidate.unlock();
            if (matches) {
                if (candidate.retainCoreCallback(raw_run, true) != null) retained = candidate;
                break;
            }
        }
        runtime.sessions_mutex.unlock(runtime.io);
        return retained;
    }

    fn rejectClosingHostCallback(self: *Session) bool {
        self.lock();
        defer self.unlock();
        if (self.state != .closing) return false;
        self.callback_fatal_observed = true;
        self.controlled_callback_close = self.close_interruption;
        return true;
    }

    fn failHostCallback(self: *Session) u32 {
        self.lock();
        defer self.unlock();
        self.callback_fatal_observed = true;
        self.recordCallbackRejectionLocked(.{ .boundary = .host_tool, .reason = .invalid_response });
        setTerminationSignalLocked(self, .{ .callback_failure = .event });
        return wire.HOST_FATAL;
    }

    /// raw_run has passed retainHostCallback; its Run ID is the one Product
    /// submitted. Never take tool arguments, receipts or diagnostics as fields.
    fn toolFailed(self: *Session, run_id: u64, reason: anytype) u32 {
        const log = @import("metawork_log_contract");
        const sink = self.agent_runtime.log_sink orelse return wire.HOST_FAILED;
        const T = @TypeOf(reason);
        const completion_failure = @FieldType(view_image.Outcome, "completion_failed");
        const tool = comptime switch (T) {
            image_generation.Failure, image_generation.Reason, image_generation.OutputFailure.Code => generate_image.name,
            view_image.Failure, completion_failure => view_image.name,
            read_office.Failure => read_office.name,
            search_knowledge.Failure => search_knowledge.name,
            load_python_runtime.Failure => load_python_runtime.name,
            present_files.Failure => present_files.name,
            McpManageFailure => mcp_manage.name,
            ScheduledTasksFailure => scheduled_tasks.name,
            SeparateTaskFailure => separate_task.name,
            MemoryFailure => manage_memory.name,
            else => @compileError("unclassified host tool failure"),
        };
        const origin: log.Origin = switch (T) {
            search_knowledge.Failure => switch (reason) {
                .invalid_arguments, .unknown_space, .cancelled => .user,
                .unavailable => .unknown,
            },
            read_office.Failure => switch (reason) {
                .invalid_arguments, .path_denied, .missing, .unsupported_format, .encrypted, .invalid_document, .size_limit, .not_found, .invalid_cursor, .cancelled => .user,
                .source_changed, .read_failed, .out_of_memory => .environment,
                .unavailable => .unknown,
                .capacity => .internal,
            },
            image_generation.Failure => switch (reason) {
                .invalid_arguments, .cancelled => .user,
                .capacity => .internal,
                .provider_rejected, .invalid_response, .unsupported_output => .external_service,
                .unavailable, .not_sent, .outcome_unknown, .download_failed => .unknown,
            },
            image_generation.Reason => if (reason == .shared_sessions_unlocated) .environment else .user,
            image_generation.OutputFailure.Code => switch (reason) {
                .cancelled => .user,
                .write_failed, .cleanup_incomplete => .environment,
                .unavailable => .unknown,
            },
            load_python_runtime.Failure => .user,
            view_image.Failure => reason.origin(),
            completion_failure => switch (reason) {
                .cancelled => .user,
                .invalid_config, .invalid_request, .resource_limit, .out_of_memory => .internal,
                .transport_failed => .unknown,
                .provider_rejected => |r| switch (r.category) {
                    .invalid_request, .not_found => .internal,
                    .unauthorized, .forbidden, .rate_limited, .provider_failure => .external_service,
                    .other => .unknown,
                },
                .malformed_response, .unsupported_response => .external_service,
            },
            present_files.Failure => switch (reason) {
                .invalid_arguments, .restricted, .too_large, .cancelled => .user,
                .capacity => .internal,
                .missing, .changed, .read_failed => .environment,
                .unavailable => .unknown,
            },
            McpManageFailure => switch (reason) {
                .invalid_arguments, .exists, .ambiguous, .not_found, .cancelled => .user,
                .busy => .internal,
                .unavailable => .unknown,
            },
            ScheduledTasksFailure, SeparateTaskFailure => switch (reason) {
                .invalid_arguments, .refused, .not_available, .cancelled => .user,
                .busy => .internal,
                .unavailable => .unknown,
            },
            MemoryFailure => switch (reason) {
                .invalid_arguments, .refused, .not_available, .cancelled => .user,
                .busy => .internal,
                .unavailable => .unknown,
            },
            else => unreachable,
        };
        const failure_tag = if (@typeInfo(T) == .@"union") std.meta.activeTag(reason) else reason;
        if (T == completion_failure) {
            // What the provider answered, or where the request failed.
            sink.record(if (reason == .cancelled) .info else .@"error", .@"host_tool.failed", .{
                .task_id = self.task_id,
                .run_id = run_id,
                .tool = log.literal(tool),
                .reason = failure_tag,
                .origin = origin,
                .http_status = switch (reason) {
                    .provider_rejected => |rejection| @as(?u16, rejection.status),
                    else => null,
                },
                .category = switch (reason) {
                    .provider_rejected => |rejection| @as(?@TypeOf(rejection.category), rejection.category),
                    else => null,
                },
                .transport_error = switch (reason) {
                    .transport_failed => |transport| @as(?@TypeOf(transport), transport),
                    else => null,
                },
            });
            return wire.HOST_FAILED;
        }
        sink.record(if (T != image_generation.Reason and reason == .cancelled) .info else .@"error", .@"host_tool.failed", .{
            .task_id = self.task_id,
            .run_id = run_id,
            .tool = log.literal(tool),
            .reason = failure_tag,
            .origin = origin,
        });
        return wire.HOST_FAILED;
    }

    /// GenerateImage's failure with what its last request was answered, or
    /// where that failed, when the call got that far: how the answer carried
    /// the picture, and how often it was downloaded, tell which request it was.
    fn imageToolFailed(self: *Session, run_id: u64, reason: image_generation.Failure, evidence: ImageEvidence) u32 {
        // What was wrong with a picture the call named, as ViewImage records it.
        if (evidence.facts.image != null) return self.toolFailed(run_id, evidence.facts.reason.?);
        if (evidence.http_status == null and evidence.transport_error == null and evidence.answered_with == null) return self.toolFailed(run_id, reason);
        const log = @import("metawork_log_contract");
        const sink = self.agent_runtime.log_sink orelse return wire.HOST_FAILED;
        sink.record(if (reason == .cancelled) .info else .@"error", .@"host_tool.failed", .{
            .task_id = self.task_id,
            .run_id = run_id,
            .tool = log.literal(generate_image.name),
            .reason = reason,
            .origin = switch (reason) {
                .invalid_arguments, .cancelled => log.Origin.user,
                .capacity => .internal,
                .provider_rejected, .invalid_response, .unsupported_output => .external_service,
                .download_failed => if (evidence.http_status != null) log.Origin.external_service else .unknown,
                .unavailable, .not_sent, .outcome_unknown => .unknown,
            },
            .http_status = evidence.http_status,
            .transport_error = evidence.transport_error,
            .answered_with = evidence.answered_with,
            .attempts = evidence.downloads,
        });
        return wire.HOST_FAILED;
    }

    /// How a saved picture arrived. Nothing else says whether it was
    /// downloaded, or how often that took.
    fn imageSaved(self: *Session, run_id: u64, evidence: ImageEvidence) u32 {
        if (self.agent_runtime.log_sink) |sink| sink.record(.info, .@"host_tool.image_saved", .{
            .task_id = self.task_id,
            .run_id = run_id,
            .answered_with = evidence.answered_with,
            .attempts = evidence.downloads,
        });
        return wire.HOST_OK;
    }

    const ImageEvidence = struct {
        http_status: ?u16 = null,
        transport_error: ?image_generation.TransportError = null,
        answered_with: ?image_generation.AnsweredWith = null,
        downloads: u8 = 0,
        facts: generate_image.Facts = .{},
    };

    pub fn executeImage(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, arguments: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return wire.HOST_FATAL));
        if (out) |result_out| result_out.* = emptyOwnedBytes();
        const self = retainHostCallback(runtime, raw_run) orelse return wire.HOST_FATAL;
        defer self.releaseCoreCallback();
        const result_out = out orelse return self.failHostCallback();
        if (self.rejectClosingHostCallback()) return wire.HOST_FATAL;
        const run_id = raw_run.?.run_id;
        // Working memory and the result are one reservation, kept through
        // publication. The owned result is allocated before anything is
        // sent or committed.
        var reservation: ImageReservation = .{};
        defer {
            if (reservation.result) |allocation| runtime.allocator.free(allocation);
            if (reservation.bytes != 0) runtime.image_budget.release(runtime.io, reservation.bytes);
        }
        var evidence: ImageEvidence = .{};
        const outcome = self.performImage(arguments, &reservation, &evidence);
        // A call that ended before it had memory answers with fixed text.
        const allocation = reservation.result orelse return self.staticImageFailure(run_id, result_out, outcome.failed);
        // The Host's own result buffer could not hold the answer: the model
        // hears the outcome is unknown, and the record says it was MetaWork's.
        const encoded = generate_image.result(allocation[@sizeOf(ImageResultHeader)..], outcome, evidence.facts) catch
            return self.staticImageFailureRecorded(run_id, result_out, .outcome_unknown, .capacity);
        if (outcome == .saved) self.holdSavedOutput(generate_image.name, outcome.saved.pathView(), encoded);
        reservation.bytes -= allocation.len;
        reservation.result = null;
        std.mem.bytesAsValue(ImageResultHeader, allocation[0..@sizeOf(ImageResultHeader)]).* = .{ .allocation_len = allocation.len };
        result_out.* = .{ .ptr = @constCast(encoded.ptr), .len = encoded.len };
        _ = runtime.image_results_created.fetchAdd(1, .monotonic);
        return switch (outcome) {
            .saved => self.imageSaved(run_id, evidence),
            .failed => |reason| self.imageToolFailed(run_id, reason, evidence),
            .output_failure => |failure| self.toolFailed(run_id, failure.code),
        };
    }

    const ImageResultHeader = image_generation.ResultHeader;

    /// What a GenerateImage call holds until its result is published.
    const ImageReservation = struct {
        /// Of the Runtime's image memory budget.
        bytes: usize = 0,
        /// The owned result, its header first.
        result: ?[]u8 = null,
    };

    /// Answers of a generation that ended before it had memory, and of a
    /// result the Host could not encode. Never freed.
    const static_failures = [_][]const u8{
        "{\"status\":\"capacity\"}",
        "{\"status\":\"cancelled\"}",
        "{\"status\":\"unavailable\"}",
        "{\"status\":\"invalid_arguments\"}",
        "{\"status\":\"outcome_unknown\"}",
    };

    fn staticFailure(status: []const u8) []const u8 {
        for (static_failures) |text| if (std.mem.eql(u8, text["{\"status\":\"".len .. text.len - "\"}".len], status)) return text;
        unreachable;
    }

    fn isStaticFailure(ptr: [*]const u8) bool {
        for (static_failures) |text| if (text.ptr == ptr) return true;
        return false;
    }

    fn staticImageFailure(self: *Session, run_id: u64, output: *wire.OwnedBytesV1, reason: image_generation.Failure) u32 {
        return self.staticImageFailureRecorded(run_id, output, reason, reason);
    }

    /// The model hears `shown`; the record names `recorded`.
    fn staticImageFailureRecorded(self: *Session, run_id: u64, output: *wire.OwnedBytesV1, shown: image_generation.Failure, recorded: image_generation.Failure) u32 {
        const bytes = staticFailure(@tagName(shown));
        output.* = .{ .ptr = @constCast(bytes.ptr), .len = bytes.len };
        _ = self.agent_runtime.image_results_created.fetchAdd(1, .monotonic);
        return self.toolFailed(run_id, recorded);
    }

    pub fn releaseImageResult(context: ?*anyopaque, out: ?*wire.OwnedBytesV1) callconv(.c) void {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return));
        const result_out = out orelse return;
        const ptr = result_out.ptr orelse return;
        if (isStaticFailure(ptr)) {
            _ = runtime.image_results_released.fetchAdd(1, .monotonic);
            result_out.* = emptyOwnedBytes();
            return;
        }
        const allocation_ptr = ptr - @sizeOf(ImageResultHeader);
        const header = std.mem.bytesAsValue(ImageResultHeader, allocation_ptr[0..@sizeOf(ImageResultHeader)]).*;
        runtime.allocator.free(allocation_ptr[0..header.allocation_len]);
        runtime.image_budget.release(runtime.io, header.allocation_len);
        _ = runtime.image_results_released.fetchAdd(1, .monotonic);
        result_out.* = emptyOwnedBytes();
    }

    /// Whether this Run's generations must stop: it was stopped, or the
    /// Session or the Runtime is closing.
    fn generationsEndedLocked(self: *const Session) bool {
        return self.termination_signal != null or self.state == .closing or self.state == .closed or
            self.agent_runtime.shutting_down.load(.acquire);
    }

    /// A call waits for its memory, first come first served across the
    /// Runtime's Sessions, before it reads or sends anything, and then for
    /// ViewImage's memory while it reads each picture it names. A ViewImage
    /// call never waits for this tool's memory, so the two waits cannot hold
    /// each other up. Neither they nor the reads count against its deadline;
    /// Stop or close ends them. A call that ends before it has memory leaves
    /// `reservation.result` null.
    fn performImage(self: *Session, arguments: wire.BytesViewV1, reservation: *ImageReservation, evidence: *ImageEvidence) image_generation.Outcome {
        const runtime = self.agent_runtime;
        const limits = self.imageLimits();
        if (arguments.len > generate_image.maxArgumentsBytes(limits.prompt_bytes)) return .{ .failed = .invalid_arguments };
        const bytes = sdk.borrowedBytes(arguments) catch return .{ .failed = .invalid_arguments };
        self.lock();
        if (self.generationsEndedLocked()) {
            self.unlock();
            return .{ .failed = .cancelled };
        }
        // Kept for the Run while the call is in `image_calls`.
        const image = if (self.run_image) |*value| value else {
            self.unlock();
            return .{ .failed = .unavailable };
        };
        if (self.generated >= contract.max_generated_outputs_per_run) {
            self.unlock();
            return .{ .failed = .capacity };
        }
        var call: image_generation.Call = .{
            .cancellation = image_http.Cancellation.init(image.transport),
            .deadline_ns = 0,
            .io = runtime.io,
        };
        var refused_image: ?usize = null;
        defer evidence.* = .{
            .http_status = call.http_status,
            .transport_error = call.transport_error,
            .answered_with = call.answered_with,
            .downloads = call.downloads,
            // The Run keeps its image binding until this callback returns.
            .facts = .{ .reason = call.reason, .image = refused_image, .model = image.binding.model, .size = call.size },
        };
        self.image_calls.append(&call.node);
        self.generated += 1;
        self.unlock();
        var saved = false;
        defer {
            self.lock();
            self.image_calls.remove(&call.node);
            if (!saved) self.generated -= 1;
            self.unlock();
        }
        var arena = std.heap.ArenaAllocator.init(runtime.allocator);
        defer arena.deinit();
        const request = generate_image.request(arena.allocator(), bytes, limits.prompt_bytes) catch |err|
            return .{ .failed = if (err == error.OutOfMemory) .capacity else .invalid_arguments };
        const working = limits.workingBytes() + image_generation.Limits.inputBytes(request.images.len);
        runtime.image_budget.acquire(runtime.io, working, &call.cancellation) catch |err| return .{ .failed = switch (err) {
            error.Cancelled => .cancelled,
            error.TooLarge => .capacity,
        } };
        reservation.bytes = working;
        reservation.result = runtime.allocator.alloc(u8, @sizeOf(ImageResultHeader) + limits.result_bytes) catch
            return .{ .failed = .capacity };
        var input_images: [image_generation.max_input_images]image_generation.InputImage = undefined;
        var read: usize = 0;
        defer for (input_images[0..read]) |input| runtime.allocator.free(input.bytes);
        for (request.images, 1..) |path, number| switch (readInputImage(runtime, image.images, path, &call.cancellation)) {
            .image => |input| {
                input_images[read] = input;
                read += 1;
            },
            .refused => |reason| {
                call.reason = reason;
                refused_image = number;
                return .{ .failed = .not_sent };
            },
            .failed => |failure| return .{ .failed = failure },
        };
        call.deadline_ns = std.Io.Timestamp.now(runtime.io, .awake).nanoseconds + @as(i96, limits.timeout_ms) * std.time.ns_per_ms;
        const watchdog = std.Thread.spawn(.{}, image_generation.Call.watchdog, .{&call}) catch return .{ .failed = .capacity };
        defer {
            call.finished.store(true, .release);
            watchdog.join();
        }
        const outcome = image_generation.perform(runtime.allocator, image.transport, &image.binding, .{
            .prompt = request.prompt,
            .size = request.size,
            .images = input_images[0..read],
        }, limits, &call);
        saved = outcome == .saved;
        return outcome;
    }

    /// One picture a GenerateImage call names, read within ViewImage's
    /// memory; the caller frees its bytes. `refused` says what is wrong with
    /// the picture itself.
    fn readInputImage(runtime: *Runtime, reader: ?view_image.Reader, path: []const u8, cancellation: *const image_http.Cancellation) union(enum) {
        image: image_generation.InputImage,
        refused: image_generation.Reason,
        failed: image_generation.Failure,
    } {
        const images = reader orelse return .{ .failed = .unavailable };
        runtime.vision_budget.acquire(runtime.io, view_image.read_bytes, cancellation) catch |err| return .{ .failed = switch (err) {
            error.Cancelled => .cancelled,
            error.TooLarge => .capacity,
        } };
        defer runtime.vision_budget.release(runtime.io, view_image.read_bytes);
        return switch (images.read_fn(images.context, runtime.allocator, path, cancellation)) {
            .image => |read| .{ .image = .{
                .format = std.meta.stringToEnum(image_generation.Format, @tagName(read.format)).?,
                .bytes = read.bytes,
            } },
            .failed => |failure| switch (failure) {
                .path_denied => .{ .refused = .path_denied },
                .shared_sessions_unlocated => .{ .refused = .shared_sessions_unlocated },
                .unsupported_format => .{ .refused = .unsupported_format },
                .size_limit => |source| if (source == .input) .{ .refused = .size_limit } else .{ .failed = .capacity },
                .cancelled => .{ .failed = .cancelled },
                else => .{ .failed = .unavailable },
            },
        };
    }

    const MediaJobResultBuffer = [media_job.result_bytes]u8;

    pub fn executeVideo(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, arguments: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        return executeMediaJob(generate_video.tool, "video_jobs", context, raw_run, arguments, out);
    }

    pub fn executeAudio(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, arguments: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        return executeMediaJob(generate_audio.tool, "audio_jobs", context, raw_run, arguments, out);
    }

    fn executeMediaJob(comptime tool: media_job.Tool, comptime jobs: []const u8, context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, arguments: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) u32 {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return wire.HOST_FATAL));
        if (out) |result_out| result_out.* = emptyOwnedBytes();
        const self = retainHostCallback(runtime, raw_run) orelse return wire.HOST_FATAL;
        defer self.releaseCoreCallback();
        const result_out = out orelse return self.failHostCallback();
        if (self.rejectClosingHostCallback()) return wire.HOST_FATAL;
        const run_id = raw_run.?.run_id;
        // The owned result, allocated before anything is submitted.
        const allocation = runtime.allocator.create(MediaJobResultBuffer) catch {
            const bytes = staticFailure("capacity");
            result_out.* = .{ .ptr = @constCast(bytes.ptr), .len = bytes.len };
            return self.mediaJobFailed(tool, run_id, .capacity, .{});
        };
        _ = runtime.media_job_results_outstanding.fetchAdd(1, .acq_rel);
        var transferred = false;
        defer if (!transferred) {
            runtime.allocator.destroy(allocation);
            _ = runtime.media_job_results_outstanding.fetchSub(1, .acq_rel);
        };
        var evidence: media_job.Evidence = .{};
        var facts: media_job.Facts = .{};
        const outcome = self.performMediaJob(tool, &@field(self, jobs), arguments, &evidence, &facts);
        const encoded = media_job.result(tool, allocation, outcome, facts) catch return self.failHostCallback();
        if (outcome == .saved) self.holdSavedOutput(tool.name, outcome.saved.pathView(), encoded);
        result_out.* = .{ .ptr = @constCast(encoded.ptr), .len = encoded.len };
        transferred = true;
        return if (outcome == .saved) wire.HOST_OK else self.mediaJobFailed(tool, run_id, outcome.failed, evidence);
    }

    /// Records why a call ended without its file: which of the job's requests
    /// was the last, and its HTTP status or its transport error class, never
    /// its URL. A job left to the Host is no failure of the tool.
    fn mediaJobFailed(self: *Session, comptime job: media_job.Tool, run_id: u64, reason: media_job.Failure, evidence: media_job.Evidence) u32 {
        const log = @import("metawork_log_contract");
        const tool = job.name;
        const origin = reason.origin();
        if (self.agent_runtime.log_sink) |sink| sink.record(switch (reason) {
            .cancelled => .info,
            .submitted => .warn,
            else => .@"error",
        }, .@"host_tool.failed", .{
            .task_id = self.task_id,
            .run_id = run_id,
            .tool = log.literal(tool),
            .reason = std.meta.activeTag(reason),
            .origin = if (origin == .unknown and evidence.http_status != null) log.Origin.external_service else origin,
            .stage = evidence.stage,
            .http_status = evidence.http_status,
            .transport_error = evidence.transport_error,
        });
        return if (reason == .submitted) wire.HOST_OK else wire.HOST_FAILED;
    }

    pub fn releaseMediaJobResult(context: ?*anyopaque, out: ?*wire.OwnedBytesV1) callconv(.c) void {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return));
        const result_out = out orelse return;
        const ptr = result_out.ptr orelse return;
        if (!isStaticFailure(ptr)) {
            runtime.allocator.destroy(@as(*MediaJobResultBuffer, @ptrCast(ptr)));
            const previous = runtime.media_job_results_outstanding.fetchSub(1, .acq_rel);
            std.debug.assert(previous > 0);
        }
        result_out.* = emptyOwnedBytes();
    }

    /// A job's calls run side by side: each holds no more than its JSON
    /// buffer and streams to its file, and the gateway bounds an account's
    /// jobs. Once a call of the Run submitted a job whose file it did not
    /// get, later calls of the tool are not sent rather than submit another
    /// that may be charged again.
    fn performMediaJob(self: *Session, comptime tool: media_job.Tool, jobs: *MediaJobs, arguments: wire.BytesViewV1, evidence: *media_job.Evidence, facts: *media_job.Facts) MediaJobOutcome {
        if (arguments.len > tool.maxArgumentsBytes()) return .{ .failed = .invalid_arguments };
        const bytes = sdk.borrowedBytes(arguments) catch return .{ .failed = .invalid_arguments };
        const runtime = self.agent_runtime;
        const allocator = runtime.allocator;
        var asked = media_job.parse(tool, allocator, bytes) catch |err|
            return .{ .failed = if (err == error.OutOfMemory) .capacity else .invalid_arguments };
        defer allocator.free(asked.prompt);
        self.lock();
        if (self.generationsEndedLocked()) {
            self.unlock();
            return .{ .failed = .cancelled };
        }
        const input = jobs.input orelse {
            self.unlock();
            return .{ .failed = .unavailable };
        };
        if (jobs.uncertain) {
            self.unlock();
            facts.reason = .previous_outcome_unknown;
            return .{ .failed = .not_sent };
        }
        // Before the call takes a place among the Run's files.
        if (tool.shaped) asked.seconds = media_job.chooseLength(&input.lengths, asked.seconds) catch |err| {
            self.unlock();
            if (err == error.InvalidArguments) return .{ .failed = .invalid_arguments };
            facts.* = .{ .reason = .duration_unsupported, .lengths = input.lengths };
            return .{ .failed = .not_sent };
        };
        if (self.generated >= contract.max_generated_outputs_per_run) {
            self.unlock();
            return .{ .failed = .capacity };
        }
        var call: image_generation.Call = .{
            .cancellation = image_http.Cancellation.init(input.transport),
            .deadline_ns = std.Io.Timestamp.now(runtime.io, .awake).nanoseconds + media_job.timeout_ns,
            .io = runtime.io,
        };
        defer facts.* = .{ .reason = call.reason, .seconds = call.seconds, .ratio = call.ratio };
        jobs.calls.append(&call.node);
        self.generated += 1;
        self.unlock();
        var settled: enum { saved, submitted, refused, other } = .other;
        defer {
            self.lock();
            jobs.calls.remove(&call.node);
            // The Host may still save the file of a job it goes on fetching.
            if (settled != .saved and settled != .submitted) self.generated -= 1;
            // A refused job made nothing; any other one may be charged.
            if (call.sent and (settled == .other or settled == .submitted)) jobs.uncertain = true;
            self.unlock();
        }
        const watchdog = std.Thread.spawn(.{}, image_generation.Call.watchdog, .{&call}) catch return .{ .failed = .capacity };
        defer {
            call.finished.store(true, .release);
            watchdog.join();
        }
        const outcome = media_job.perform(tool, allocator, input, asked, &call, evidence);
        settled = switch (outcome) {
            .saved => .saved,
            .failed => |failure| switch (failure) {
                .provider_rejected => .refused,
                .submitted => .submitted,
                else => .other,
            },
        };
        return outcome;
    }

    const McpResultHeader = struct { allocation_len: usize };
    const mcp_busy_result = "{\"status\":\"busy\"}";
    /// Why a ManageMcp call ended without the Host taking it on, for the log.
    pub const McpManageFailure = enum { invalid_arguments, busy, exists, ambiguous, not_found, unavailable, cancelled };
    pub fn executeMcpManage(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, arguments: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return wire.HOST_FATAL));
        if (out) |result_out| result_out.* = emptyOwnedBytes();
        const self = retainHostCallback(runtime, raw_run) orelse return wire.HOST_FATAL;
        defer self.releaseCoreCallback();
        const result_out = out orelse return self.failHostCallback();
        if (self.rejectClosingHostCallback()) return wire.HOST_FATAL;
        const previous = runtime.mcp_results_outstanding.fetchAdd(1, .acq_rel);
        if (previous >= runtime.sessions.len * 8) {
            _ = runtime.mcp_results_outstanding.fetchSub(1, .acq_rel);
            result_out.* = .{ .ptr = @constCast(mcp_busy_result.ptr), .len = mcp_busy_result.len };
            return self.toolFailed(raw_run.?.run_id, McpManageFailure.busy);
        }
        var transferred = false;
        defer if (!transferred) {
            _ = runtime.mcp_results_outstanding.fetchSub(1, .acq_rel);
        };
        var performed = self.performMcpManage(arguments);
        defer performed.deinit(runtime.allocator);
        const body_capacity = switch (performed.outcome) {
            .listed => |bytes| bytes.len,
            else => mcp_manage.result_bytes,
        };
        const allocation = runtime.allocator.alloc(u8, @sizeOf(McpResultHeader) + body_capacity) catch {
            result_out.* = .{ .ptr = @constCast(mcp_busy_result.ptr), .len = mcp_busy_result.len };
            return self.toolFailed(raw_run.?.run_id, McpManageFailure.busy);
        };
        defer if (!transferred) runtime.allocator.free(allocation);
        var writer = std.Io.Writer.fixed(allocation[@sizeOf(McpResultHeader)..]);
        mcp_manage.writeResult(&writer, performed.action, performed.server, performed.outcome) catch return self.failHostCallback();
        const encoded = writer.buffered();
        std.mem.bytesAsValue(McpResultHeader, allocation[0..@sizeOf(McpResultHeader)]).* = .{ .allocation_len = allocation.len };
        result_out.* = .{ .ptr = @constCast(encoded.ptr), .len = encoded.len };
        transferred = true;
        return switch (performed.outcome) {
            .in_progress, .removing, .listed => wire.HOST_OK,
            .invalid => self.toolFailed(raw_run.?.run_id, McpManageFailure.invalid_arguments),
            .refused => |refusal| self.toolFailed(raw_run.?.run_id, switch (refusal) {
                inline else => |tag| @field(McpManageFailure, @tagName(tag)),
            }),
        };
    }
    pub fn releaseMcpManageResult(context: ?*anyopaque, out: ?*wire.OwnedBytesV1) callconv(.c) void {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return));
        const result_out = out orelse return;
        const ptr = result_out.ptr orelse return;
        if (ptr != mcp_busy_result.ptr) {
            const base = ptr - @sizeOf(McpResultHeader);
            const header = std.mem.bytesAsValue(McpResultHeader, base[0..@sizeOf(McpResultHeader)]).*;
            runtime.allocator.free(base[0..header.allocation_len]);
            std.debug.assert(runtime.mcp_results_outstanding.fetchSub(1, .acq_rel) > 0);
        }
        result_out.* = emptyOwnedBytes();
    }

    pub const ScheduledTasksFailure = enum { invalid_arguments, refused, not_available, busy, cancelled, unavailable };
    /// The same of a SeparateTask call, which waits for the Host the same way.
    pub const SeparateTaskFailure = enum { invalid_arguments, refused, not_available, busy, cancelled, unavailable };
    pub const ScheduledTasksWait = struct {
        run_id: u64,
        request_id: u64,
        answer: ?ScheduledTasksAnswer = null,
    };
    /// The Host's result text, owned in the Runtime's allocator.
    pub const ScheduledTasksAnswer = struct { bytes: []u8, succeeded: bool };
    const ScheduledTasksResultHeader = struct { allocation_len: usize };
    const scheduled_tasks_unavailable_result = "{\"status\":\"refused\",\"reason\":\"unavailable\",\"message\":\"MetaWork cannot manage scheduled tasks right now\"}";
    const separate_task_unavailable_result = separate_task.Refusal.unavailable.result();

    pub fn executeScheduledTasks(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, arguments: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        return executeAnsweredByHost(ScheduledTasksFailure, context, raw_run, arguments, out);
    }

    pub fn executeSeparateTask(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, arguments: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        return executeAnsweredByHost(SeparateTaskFailure, context, raw_run, arguments, out);
    }

    /// `Failure` says which of the two tools the model called.
    fn executeAnsweredByHost(comptime Failure: type, context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, arguments: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) u32 {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return wire.HOST_FATAL));
        if (out) |result_out| result_out.* = emptyOwnedBytes();
        const self = retainHostCallback(runtime, raw_run) orelse return wire.HOST_FATAL;
        defer self.releaseCoreCallback();
        const result_out = out orelse return self.failHostCallback();
        if (self.rejectClosingHostCallback()) return wire.HOST_FATAL;
        const run_id = raw_run.?.run_id;
        const performed = self.performScheduledTasks(Failure, arguments);
        defer switch (performed) {
            .answered => |answer| {
                std.crypto.secureZero(u8, answer.bytes);
                runtime.allocator.free(answer.bytes);
            },
            .local => {},
        };
        const capacity = switch (performed) {
            .answered => |answer| answer.bytes.len,
            .local => local_scheduled_tasks_result_bytes,
        };
        const allocation = runtime.allocator.alloc(u8, @sizeOf(ScheduledTasksResultHeader) + capacity) catch {
            const text = if (Failure == SeparateTaskFailure) separate_task_unavailable_result else scheduled_tasks_unavailable_result;
            result_out.* = .{ .ptr = @constCast(text.ptr), .len = text.len };
            return self.toolFailed(run_id, Failure.unavailable);
        };
        std.mem.bytesAsValue(ScheduledTasksResultHeader, allocation[0..@sizeOf(ScheduledTasksResultHeader)]).* = .{ .allocation_len = allocation.len };
        const body = allocation[@sizeOf(ScheduledTasksResultHeader)..];
        const written: []const u8 = switch (performed) {
            .answered => |answer| copied: {
                @memcpy(body, answer.bytes);
                break :copied body;
            },
            .local => |local| local: {
                var writer = std.Io.Writer.fixed(body);
                local.outcome.write(&writer) catch unreachable;
                break :local writer.buffered();
            },
        };
        result_out.* = .{ .ptr = @constCast(written.ptr), .len = written.len };
        return switch (performed) {
            .answered => |answer| if (answer.succeeded) wire.HOST_OK else self.toolFailed(run_id, Failure.refused),
            .local => |local| self.toolFailed(run_id, switch (local.failure) {
                inline else => |reason| @field(Failure, @tagName(reason)),
            }),
        };
    }

    pub fn releaseScheduledTasksResult(context: ?*anyopaque, out: ?*wire.OwnedBytesV1) callconv(.c) void {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return));
        const result_out = out orelse return;
        const ptr = result_out.ptr orelse return;
        if (ptr != scheduled_tasks_unavailable_result.ptr and ptr != separate_task_unavailable_result.ptr) {
            const base = ptr - @sizeOf(ScheduledTasksResultHeader);
            const header = std.mem.bytesAsValue(ScheduledTasksResultHeader, base[0..@sizeOf(ScheduledTasksResultHeader)]).*;
            std.crypto.secureZero(u8, base[0..header.allocation_len]);
            runtime.allocator.free(base[0..header.allocation_len]);
        }
        result_out.* = emptyOwnedBytes();
    }

    /// Room for the longest result this Session writes without the Host.
    const local_scheduled_tasks_result_bytes = 512;

    /// The Host's answer, or an invalid or refused result this Session
    /// writes itself without asking the Host.
    const ScheduledTasksPerformed = union(enum) {
        answered: ScheduledTasksAnswer,
        local: struct { outcome: LocalOutcome, failure: ScheduledTasksFailure },

        const LocalOutcome = union(enum) {
            scheduled: scheduled_tasks.Outcome,
            separate: separate_task.Refusal,

            fn write(self: LocalOutcome, writer: *std.Io.Writer) std.Io.Writer.Error!void {
                switch (self) {
                    .scheduled => |outcome| try scheduled_tasks.writeResult(writer, outcome),
                    .separate => |reason| try writer.writeAll(reason.result()),
                }
            }
        };
    };

    fn refusedLocally(comptime Failure: type, comptime reason: ScheduledTasksFailure) ScheduledTasksPerformed {
        return .{ .local = .{ .outcome = if (Failure == SeparateTaskFailure)
            .{ .separate = @field(separate_task.Refusal, @tagName(reason)) }
        else
            .{ .scheduled = .{ .refused = .{ .reason = @field(scheduled_tasks.Refusal, @tagName(reason)) } } }, .failure = reason } };
    }

    /// Why this tool takes no such arguments; null when it takes them. The
    /// Host decodes its own copy again, and reads from it which tool it was.
    fn refusedArguments(comptime Failure: type, allocator: std.mem.Allocator, bytes: []const u8) ?ScheduledTasksPerformed {
        if (Failure == SeparateTaskFailure) {
            var reason: separate_task.Refusal = .unavailable;
            var parsed = separate_task.parse(allocator, bytes, &reason) catch |err| return switch (err) {
                error.OutOfMemory => refusedLocally(Failure, .unavailable),
                error.Invalid => .{ .local = .{ .outcome = .{ .separate = reason }, .failure = .invalid_arguments } },
            };
            parsed.deinit();
            return null;
        }
        var problem: scheduled_tasks.Problem = .malformed;
        var parsed = scheduled_tasks.parse(allocator, bytes, &problem) catch |err| return switch (err) {
            error.OutOfMemory => refusedLocally(Failure, .unavailable),
            error.Invalid => .{ .local = .{ .outcome = .{ .scheduled = .{ .invalid = problem } }, .failure = .invalid_arguments } },
        };
        parsed.deinit();
        return null;
    }

    fn scheduledTasksEndedLocked(self: *const Session) bool {
        return self.termination_signal != null or self.state == .closing or self.state == .closed or
            self.agent_runtime.shutting_down.load(.acquire);
    }

    fn performScheduledTasks(self: *Session, comptime Failure: type, arguments: wire.BytesViewV1) ScheduledTasksPerformed {
        const cancelled = refusedLocally(Failure, .cancelled);
        const unavailable = refusedLocally(Failure, .unavailable);
        // Checked here so arguments that can do nothing never reach the Host.
        const bytes = sdk.borrowedBytes(arguments) catch "";
        if (refusedArguments(Failure, self.agent_runtime.allocator, bytes)) |refused| return refused;
        self.lock();
        const input = self.run_scheduled_tasks;
        const run_id = self.active_run_id;
        const generation = self.active_run_generation;
        if (self.scheduledTasksEndedLocked()) {
            self.unlock();
            return cancelled;
        }
        const capability = input orelse {
            self.unlock();
            return refusedLocally(Failure, .not_available);
        };
        while (self.scheduled_tasks_wait != null and !self.scheduledTasksEndedLocked()) self.wait();
        if (self.scheduledTasksEndedLocked() or self.active_run_id != run_id or self.active_run_generation != generation) {
            self.unlock();
            return cancelled;
        }
        self.scheduled_tasks_next_request += 1;
        const request_id = self.scheduled_tasks_next_request;
        self.scheduled_tasks_wait = .{ .run_id = run_id, .request_id = request_id };
        self.unlock();

        const submitted: scheduled_tasks.Submitted = submitted: {
            const copy = capability.allocator.dupe(u8, bytes) catch break :submitted .unavailable;
            var submission: scheduled_tasks.Submission = .{ .request_id = request_id, .arguments = .{ .allocator = capability.allocator, .bytes = copy } };
            const answer = capability.submit_fn(capability.context, .{ .task_id = capability.task_id, .run_id = run_id, .generation = generation }, submission);
            if (answer != .queued) submission.arguments.deinit();
            break :submitted answer;
        };
        self.lock();
        defer {
            self.scheduled_tasks_wait = null;
            self.broadcast();
            self.unlock();
        }
        switch (submitted) {
            .queued => {},
            .busy => return refusedLocally(Failure, .busy),
            .unavailable => return unavailable,
            .cancelled => return cancelled,
        }
        // The Host answers every call it queued; only the Run's end, the
        // Session's close or the Runtime's shutdown stop waiting without it.
        while (self.scheduled_tasks_wait.?.answer == null and !self.scheduledTasksEndedLocked()) self.wait();
        if (self.scheduled_tasks_wait.?.answer) |answer| return .{ .answered = answer };
        return cancelled;
    }

    /// The Host's answer to the ManageScheduledTasks call `request_id` of
    /// Run `run_id`. An answer nobody waits for any more is dropped.
    pub fn answerScheduledTasks(self: *Session, run_id: u64, request_id: u64, succeeded: bool, bytes: []const u8) std.mem.Allocator.Error!void {
        if (bytes.len > scheduled_tasks.max_result_bytes) return;
        const copy = try self.agent_runtime.allocator.dupe(u8, bytes);
        self.lock();
        defer self.unlock();
        if (self.scheduled_tasks_wait) |*waiting| {
            if (waiting.run_id == run_id and waiting.request_id == request_id and waiting.answer == null) {
                waiting.answer = .{ .bytes = copy, .succeeded = succeeded };
                self.broadcast();
                return;
            }
        }
        std.crypto.secureZero(u8, copy);
        self.agent_runtime.allocator.free(copy);
    }

    pub const MemoryFailure = enum { invalid_arguments, refused, not_available, busy, cancelled, unavailable };
    pub const MemoryWait = struct {
        run_id: u64,
        request_id: u64,
        answer: ?MemoryAnswer = null,
    };
    /// The Host's result text, owned in the Runtime's allocator.
    pub const MemoryAnswer = struct { bytes: []u8, succeeded: bool };
    const MemoryResultHeader = struct { allocation_len: usize };
    const memory_unavailable_result = "{\"status\":\"refused\",\"reason\":\"unavailable\"}";
    /// Room for the longest result this Session writes without the Host.
    const local_memory_result_bytes = 1024;

    pub fn executeMemory(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, arguments: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return wire.HOST_FATAL));
        if (out) |result_out| result_out.* = emptyOwnedBytes();
        const self = retainHostCallback(runtime, raw_run) orelse return wire.HOST_FATAL;
        defer self.releaseCoreCallback();
        const result_out = out orelse return self.failHostCallback();
        if (self.rejectClosingHostCallback()) return wire.HOST_FATAL;
        const run_id = raw_run.?.run_id;
        const performed = self.performMemory(arguments);
        defer switch (performed) {
            .answered => |answer| {
                std.crypto.secureZero(u8, answer.bytes);
                runtime.allocator.free(answer.bytes);
            },
            .local => {},
        };
        const capacity = switch (performed) {
            .answered => |answer| answer.bytes.len,
            .local => local_memory_result_bytes,
        };
        const allocation = runtime.allocator.alloc(u8, @sizeOf(MemoryResultHeader) + capacity) catch {
            result_out.* = .{ .ptr = @constCast(memory_unavailable_result.ptr), .len = memory_unavailable_result.len };
            return self.toolFailed(run_id, MemoryFailure.unavailable);
        };
        std.mem.bytesAsValue(MemoryResultHeader, allocation[0..@sizeOf(MemoryResultHeader)]).* = .{ .allocation_len = allocation.len };
        const body = allocation[@sizeOf(MemoryResultHeader)..];
        const written: []const u8 = switch (performed) {
            .answered => |answer| copied: {
                @memcpy(body, answer.bytes);
                break :copied body;
            },
            .local => |local| local: {
                var writer = std.Io.Writer.fixed(body);
                manage_memory.writeResult(&writer, local.outcome) catch unreachable;
                break :local writer.buffered();
            },
        };
        result_out.* = .{ .ptr = @constCast(written.ptr), .len = written.len };
        return switch (performed) {
            .answered => |answer| if (answer.succeeded) wire.HOST_OK else self.toolFailed(run_id, MemoryFailure.refused),
            .local => |local| self.toolFailed(run_id, local.failure),
        };
    }

    pub fn releaseMemoryResult(context: ?*anyopaque, out: ?*wire.OwnedBytesV1) callconv(.c) void {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return));
        const result_out = out orelse return;
        const ptr = result_out.ptr orelse return;
        if (ptr != memory_unavailable_result.ptr) {
            const base = ptr - @sizeOf(MemoryResultHeader);
            const header = std.mem.bytesAsValue(MemoryResultHeader, base[0..@sizeOf(MemoryResultHeader)]).*;
            std.crypto.secureZero(u8, base[0..header.allocation_len]);
            runtime.allocator.free(base[0..header.allocation_len]);
        }
        result_out.* = emptyOwnedBytes();
    }

    /// The Host's answer, or an invalid or refused result this Session
    /// writes itself without asking the Host.
    const MemoryPerformed = union(enum) {
        answered: MemoryAnswer,
        local: struct { outcome: manage_memory.Outcome, failure: MemoryFailure },
    };

    fn refusedMemory(reason: manage_memory.Refusal, failure: MemoryFailure) MemoryPerformed {
        return .{ .local = .{ .outcome = .{ .refused = reason }, .failure = failure } };
    }

    fn performMemory(self: *Session, arguments: wire.BytesViewV1) MemoryPerformed {
        const cancelled = refusedMemory(.cancelled, .cancelled);
        const unavailable = refusedMemory(.unavailable, .unavailable);
        const bytes = sdk.borrowedBytes(arguments) catch return .{ .local = .{ .outcome = .{ .invalid = .malformed }, .failure = .invalid_arguments } };
        // Checked here so arguments that can do nothing never reach the
        // Host; the Host decodes its own copy again.
        var problem: manage_memory.Problem = .malformed;
        var parsed = manage_memory.parse(self.agent_runtime.allocator, bytes, &problem) catch |err| return switch (err) {
            error.OutOfMemory => unavailable,
            error.Invalid => .{ .local = .{ .outcome = .{ .invalid = problem }, .failure = .invalid_arguments } },
        };
        parsed.deinit();
        self.lock();
        const input = self.run_memory;
        const run_id = self.active_run_id;
        const generation = self.active_run_generation;
        if (self.scheduledTasksEndedLocked()) {
            self.unlock();
            return cancelled;
        }
        // A Run without memory: its run constraints leave the tool out, and
        // this refuses whatever reaches it anyway.
        const capability = input orelse {
            self.unlock();
            return refusedMemory(.not_available, .not_available);
        };
        while (self.memory_wait != null and !self.scheduledTasksEndedLocked()) self.wait();
        if (self.scheduledTasksEndedLocked() or self.active_run_id != run_id or self.active_run_generation != generation) {
            self.unlock();
            return cancelled;
        }
        self.memory_next_request += 1;
        const request_id = self.memory_next_request;
        self.memory_wait = .{ .run_id = run_id, .request_id = request_id };
        self.unlock();

        const submitted: manage_memory.Submitted = submitted: {
            const copy = capability.allocator.dupe(u8, bytes) catch break :submitted .unavailable;
            var submission: manage_memory.Submission = .{ .request_id = request_id, .arguments = .{ .allocator = capability.allocator, .bytes = copy } };
            const answer = capability.submit_fn(capability.context, .{ .task_id = capability.task_id, .run_id = run_id, .generation = generation }, submission);
            if (answer != .queued) submission.arguments.deinit();
            break :submitted answer;
        };
        self.lock();
        defer {
            self.memory_wait = null;
            self.broadcast();
            self.unlock();
        }
        switch (submitted) {
            .queued => {},
            .busy => return refusedMemory(.busy, .busy),
            .unavailable => return unavailable,
            .cancelled => return cancelled,
        }
        // The Host answers every call it queued; only the Run's end, the
        // Session's close or the Runtime's shutdown stop waiting without it.
        while (self.memory_wait.?.answer == null and !self.scheduledTasksEndedLocked()) self.wait();
        if (self.memory_wait.?.answer) |answer| return .{ .answered = answer };
        return cancelled;
    }

    /// The Host's answer to the ManageMemory call `request_id` of Run
    /// `run_id`. An answer nobody waits for any more is dropped.
    pub fn answerMemory(self: *Session, run_id: u64, request_id: u64, succeeded: bool, bytes: []const u8) std.mem.Allocator.Error!void {
        if (bytes.len > manage_memory.max_result_bytes) return;
        const copy = try self.agent_runtime.allocator.dupe(u8, bytes);
        self.lock();
        defer self.unlock();
        if (self.memory_wait) |*waiting| {
            if (waiting.run_id == run_id and waiting.request_id == request_id and waiting.answer == null) {
                waiting.answer = .{ .bytes = copy, .succeeded = succeeded };
                self.broadcast();
                return;
            }
        }
        std.crypto.secureZero(u8, copy);
        self.agent_runtime.allocator.free(copy);
    }

    /// The run constraints of a Run that lacks some tools: every tool the
    /// Session offers but those (`capabilities.writeWithout`), with the
    /// MCP tools the Session's describe reports. Null when describe fails:
    /// the Run then keeps the tool listed, and its executor refuses every
    /// call.
    fn runConstraintsLocked(self: *Session, left_out: capabilities.LeftOut) ?[]u8 {
        const allocator = self.agent_runtime.allocator;
        var encoded = emptyOwnedBytes();
        defer releaseOwned(self.agent_runtime.api, &encoded);
        var diagnostic = emptyOwnedBytes();
        defer releaseOwned(self.agent_runtime.api, &diagnostic);
        const code = self.agent_runtime.api.sessionControl().describe()(self.raw, &encoded, &diagnostic);
        const status = sdk.Status.fromCode(code) catch return null;
        if (status != .ok) return null;
        const bytes = sdk.borrowedBytes(.{ .ptr = encoded.ptr, .len = encoded.len }) catch return null;
        var parsed = sdk.decodeSessionDescription(allocator, bytes) catch return null;
        defer parsed.deinit();
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        capabilities.writeWithout(&out.writer, left_out, &Runtime.host_tool_names, parsed.value.mcp.tools) catch return null;
        return out.toOwnedSlice() catch null;
    }

    /// One ManageMcp call's outcome, with the server it named, for its result.
    const McpManagePerformed = struct {
        action: ?mcp_manage.Action = null,
        /// The name the arguments gave, copied out before they are released.
        server: ?[]u8 = null,
        outcome: mcp_manage.Outcome,
        /// The Host's list, owned until the result is written.
        list: ?[]u8 = null,

        fn deinit(self: *McpManagePerformed, allocator: std.mem.Allocator) void {
            if (self.server) |value| allocator.free(value);
            if (self.list) |value| allocator.free(value);
            self.* = undefined;
        }
    };

    fn performMcpManage(self: *Session, arguments: wire.BytesViewV1) McpManagePerformed {
        const allocator = self.agent_runtime.allocator;
        const bytes = sdk.borrowedBytes(arguments) catch return .{ .outcome = .{ .invalid = .malformed } };
        var problem: mcp_manage.Problem = .malformed;
        var parsed = mcp_manage.parse(allocator, bytes, &problem) catch |err| return switch (err) {
            error.OutOfMemory => .{ .outcome = .{ .refused = .unavailable } },
            error.Invalid => .{ .outcome = .{ .invalid = problem } },
        };
        defer parsed.deinit();
        const action = std.meta.activeTag(parsed.request);
        var performed: McpManagePerformed = .{ .action = action, .outcome = .{ .refused = .unavailable } };
        const named: ?[]const u8 = switch (parsed.request) {
            .add => |add| add.name,
            .remove => |server| server,
            .list => null,
        };
        if (named) |value| performed.server = allocator.dupe(u8, value) catch null;
        self.lock();
        const input = self.run_mcp_manage;
        const run_id = self.active_run_id;
        const generation = self.active_run_generation;
        const cancelled = self.state == .closing or self.state == .closed or self.termination_signal != null;
        self.unlock();
        if (cancelled) {
            performed.outcome = .{ .refused = .cancelled };
            return performed;
        }
        const capability = input orelse return performed;
        if (parsed.request == .list) {
            // A copy of what the Host has published; it never waits for the
            // Host's main thread.
            const list = capability.list_fn(capability.context, allocator) orelse return performed;
            performed.list = list;
            performed.outcome = .{ .listed = list };
            return performed;
        }
        const submitted_bytes = if (parsed.request == .add) bytes else parsed.request.remove;
        const copy = capability.allocator.dupe(u8, submitted_bytes) catch return performed;
        const owned: mcp_manage.OwnedBytes = .{ .allocator = capability.allocator, .bytes = copy };
        var submission: mcp_manage.Submission = if (parsed.request == .add) .{ .add = owned } else .{ .remove = owned };
        var moved = false;
        defer if (!moved) submission.deinit();
        self.lock();
        if (self.active_run_id != run_id or self.active_run_generation != generation or self.termination_signal != null or self.state == .closing or self.state == .closed) {
            self.unlock();
            performed.outcome = .{ .refused = .cancelled };
            return performed;
        }
        const answer = capability.submit_fn(capability.context, .{ .task_id = capability.task_id, .run_id = run_id, .generation = generation }, submission);
        self.unlock();
        switch (answer) {
            .accepted => {
                moved = true;
                capability.wake_fn(capability.context);
                performed.outcome = if (parsed.request == .add) .in_progress else .removing;
            },
            .refused => |refusal| performed.outcome = .{ .refused = refusal },
        }
        return performed;
    }

    pub fn executeOffice(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, arguments: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return wire.HOST_FATAL));
        const result = out orelse return wire.HOST_FATAL;
        result.* = emptyOwnedBytes();
        const self = retainHostCallback(runtime, raw_run) orelse return wire.HOST_FATAL;
        defer self.releaseCoreCallback();
        const outcome = self.performOffice(sdk.borrowedBytes(arguments) catch return wire.HOST_FATAL);
        const bytes = switch (outcome) {
            .page => |page| page,
            .failed => |reason| read_office.failureJson(runtime.allocator, reason) catch return wire.HOST_FATAL,
        };
        result.* = .{ .ptr = @constCast(bytes.ptr), .len = bytes.len };
        return if (outcome == .failed) self.toolFailed(raw_run.?.run_id, outcome.failed) else wire.HOST_OK;
    }

    fn performOffice(self: *Session, raw: []const u8) read_office.Outcome {
        if (raw.len > 32 * 1024) return .{ .failed = .invalid_arguments };
        const allocator = self.agent_runtime.allocator;
        const args = std.json.parseFromSlice(read_office.Arguments, allocator, raw, .{}) catch |err| return .{ .failed = if (err == error.OutOfMemory) .out_of_memory else .invalid_arguments };
        defer args.deinit();
        if (!args.value.valid()) return .{ .failed = .invalid_arguments };
        self.lock();
        defer self.unlock();
        if (self.state == .closed or self.state == .closing or self.termination_signal != null) return .{ .failed = .cancelled };
        const input = self.run_office orelse return .{ .failed = .unavailable };
        const slot = for (&self.office_calls) |*call| {
            if (call.* == null) break call;
        } else return .{ .failed = .capacity };
        var cancel: std.atomic.Value(bool) = .init(false);
        slot.* = &cancel;
        self.unlock();
        const result = input.read_fn(input.context, allocator, args.value, &cancel);
        self.lock();
        slot.* = null;
        if (cancel.load(.acquire)) {
            if (result == .page) allocator.free(result.page);
            return .{ .failed = .cancelled };
        }
        return result;
    }

    pub fn executeKnowledge(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, arguments: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return wire.HOST_FATAL));
        const result = out orelse return wire.HOST_FATAL;
        result.* = emptyOwnedBytes();
        const self = retainHostCallback(runtime, raw_run) orelse return wire.HOST_FATAL;
        defer self.releaseCoreCallback();
        const outcome = self.performKnowledge(sdk.borrowedBytes(arguments) catch return wire.HOST_FATAL);
        const bytes = switch (outcome) {
            .found => |answer| answer,
            .failed => |reason| search_knowledge.failureJson(runtime.allocator, reason) catch return wire.HOST_FATAL,
        };
        result.* = .{ .ptr = @constCast(bytes.ptr), .len = bytes.len };
        return if (outcome == .failed) self.toolFailed(raw_run.?.run_id, outcome.failed) else wire.HOST_OK;
    }

    fn performKnowledge(self: *Session, raw: []const u8) search_knowledge.Outcome {
        const allocator = self.agent_runtime.allocator;
        const args = std.json.parseFromSlice(search_knowledge.Arguments, allocator, raw, .{}) catch |err|
            return .{ .failed = if (err == error.OutOfMemory) .unavailable else .invalid_arguments };
        defer args.deinit();
        if (!args.value.valid()) return .{ .failed = .invalid_arguments };
        var cancel: contract.CompletionCancellation = .{};
        var call: HttpCall = .{ .cancellation = &cancel };
        self.lock();
        defer self.unlock();
        if (self.state == .closed or self.state == .closing or self.termination_signal != null) return .{ .failed = .cancelled };
        // A Run without a space to search: its run constraints leave the tool
        // out, and this refuses whatever reaches it anyway.
        const input = self.run_knowledge orelse return .{ .failed = .unavailable };
        self.knowledge_calls.append(&call.node);
        self.unlock();
        const outcome = input.search_fn(input.context, allocator, args.value, &cancel);
        self.lock();
        self.knowledge_calls.remove(&call.node);
        if (!cancel.isRequested()) return outcome;
        if (outcome == .found) allocator.free(outcome.found);
        return .{ .failed = .cancelled };
    }

    const PythonWait = struct {
        call: load_python_runtime.Waiting,
        /// The result the model reads, owned in the Runtime's allocator.
        answer: ?[]u8 = null,
    };

    /// LoadPythonRuntime takes no argument. It waits, without a limit of its
    /// own, until the Host answers or the Run ends.
    pub fn executePythonRuntime(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return wire.HOST_FATAL));
        const result = out orelse return wire.HOST_FATAL;
        result.* = emptyOwnedBytes();
        const self = retainHostCallback(runtime, raw_run) orelse return wire.HOST_FATAL;
        defer self.releaseCoreCallback();
        const bytes = self.performPythonRuntime() catch |err| return switch (err) {
            error.Cancelled => self.toolFailed(raw_run.?.run_id, load_python_runtime.Failure.cancelled),
            error.OutOfMemory => wire.HOST_FATAL,
        };
        result.* = .{ .ptr = bytes.ptr, .len = bytes.len };
        return wire.HOST_OK;
    }

    fn performPythonRuntime(self: *Session) error{ Cancelled, OutOfMemory }![]u8 {
        const allocator = self.agent_runtime.allocator;
        self.lock();
        defer self.unlock();
        // One call asks at a time. The next then asks for itself: what the
        // first was told may no longer hold.
        while (self.python_wait != null and !self.pythonWaitEndedLocked()) self.wait();
        if (self.pythonWaitEndedLocked()) return error.Cancelled;
        // Without a Host behind the Run nobody would ever answer.
        if (self.run_office == null) return (load_python_runtime.Outcome{ .status = .unavailable }).json(allocator);
        self.python_next_request += 1;
        self.python_wait = .{ .call = .{
            .run_id = self.active_run_id,
            .request_id = self.python_next_request,
            .input_adopted_count = self.submitted_inputs.adopted,
        } };
        self.unlock();
        const announced = self.agent_runtime.notifyEventConsumer() != .unavailable;
        self.lock();
        while (announced and self.python_wait.?.answer == null and !self.pythonWaitEndedLocked()) self.wait();
        const answer = self.python_wait.?.answer;
        self.python_wait = null;
        self.broadcast();
        // The Run's end goes before an answer that came with it.
        if (!self.pythonWaitEndedLocked())
            return answer orelse (load_python_runtime.Outcome{ .status = .unavailable }).json(allocator);
        if (answer) |bytes| allocator.free(bytes);
        return error.Cancelled;
    }

    fn pythonWaitEndedLocked(self: *const Session) bool {
        return self.scheduledTasksEndedLocked() or !self.coreIdentityHealthyLocked();
    }

    /// The Host's answer to the LoadPythonRuntime call `request_id` of Run
    /// `run_id`; dropped when that call no longer waits. After a failure it
    /// still does, and the Host's next look finds it again.
    pub fn answerPythonRuntime(self: *Session, run_id: u64, request_id: u64, outcome: load_python_runtime.Outcome) std.mem.Allocator.Error!void {
        const bytes = try outcome.json(self.agent_runtime.allocator);
        self.lock();
        defer self.unlock();
        if (self.python_wait) |*waiting| if (waiting.call.run_id == run_id and waiting.call.request_id == request_id and waiting.answer == null) {
            waiting.answer = bytes;
            self.broadcast();
            return;
        };
        self.agent_runtime.allocator.free(bytes);
    }

    pub fn executeVision(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, arguments: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return wire.HOST_FATAL));
        const result = out orelse return wire.HOST_FATAL;
        result.* = emptyOwnedBytes();
        const self = retainHostCallback(runtime, raw_run) orelse return wire.HOST_FATAL;
        defer self.releaseCoreCallback();
        const raw = sdk.borrowedBytes(arguments) catch return wire.HOST_FATAL;
        var arena = std.heap.ArenaAllocator.init(runtime.allocator);
        defer arena.deinit();
        const outcome = self.performVision(arena.allocator(), raw);
        const value = std.json.Stringify.valueAlloc(runtime.allocator, outcome, .{}) catch return wire.HOST_FATAL;
        result.* = .{ .ptr = value.ptr, .len = value.len };
        return switch (outcome) {
            .described => wire.HOST_OK,
            .failed => |reason| self.toolFailed(raw_run.?.run_id, reason),
            .completion_failed => |reason| self.toolFailed(raw_run.?.run_id, reason),
        };
    }

    fn performVision(self: *Session, arena: std.mem.Allocator, raw: []const u8) view_image.Outcome {
        self.lock();
        if (self.termination_signal != null or self.state == .closing or self.state == .closed) {
            self.unlock();
            return .{ .failed = .cancelled };
        }
        const input = self.run_vision orelse {
            self.unlock();
            return .{ .failed = .vision_unavailable };
        };
        var cancel = contract.CompletionCancellation.init(input.transport);
        // Tracked to stop it; the Runtime's memory budget alone bounds how
        // many run at once.
        var call: HttpCall = .{ .cancellation = &cancel };
        self.vision_calls.append(&call.node);
        self.unlock();
        var usage: view_image.Usage = .{};
        const runtime = self.agent_runtime;
        const outcome = view_image.inspect(arena, input, raw, &cancel, &usage, .{ .budget = &runtime.vision_budget, .io = runtime.io });
        self.lock();
        defer self.unlock();
        self.vision_calls.remove(&call.node);
        var sum: view_image.Usage = undefined;
        inline for (@typeInfo(view_image.Usage).@"struct".fields) |field| {
            @field(sum, field.name) = std.math.add(u64, @field(self.vision_usage, field.name), @field(usage, field.name)) catch return .{ .completion_failed = .resource_limit };
        }
        self.vision_usage = sum;
        return if (cancel.isRequested()) .{ .failed = .cancelled } else outcome;
    }

    pub fn releaseReadResult(context: ?*anyopaque, out: ?*wire.OwnedBytesV1) callconv(.c) void {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return));
        const result = out orelse return;
        if (result.ptr) |ptr| runtime.allocator.free(ptr[0..result.len]);
        result.* = emptyOwnedBytes();
    }

    pub fn executePresentation(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, arguments: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return wire.HOST_FATAL));
        if (out) |result_out| result_out.* = emptyOwnedBytes();
        const self = retainHostCallback(runtime, raw_run) orelse return wire.HOST_FATAL;
        defer self.releaseCoreCallback();
        const result_out = out orelse return self.failHostCallback();
        if (self.rejectClosingHostCallback()) return wire.HOST_FATAL;
        const run_id = raw_run.?.run_id;
        const previous = runtime.delivery_results_outstanding.fetchAdd(1, .acq_rel);
        if (previous >= runtime.sessions.len * present_files.max_held_results) {
            _ = runtime.delivery_results_outstanding.fetchSub(1, .acq_rel);
            return self.presentationBusy(run_id, result_out);
        }
        var transferred = false;
        defer if (!transferred) {
            _ = runtime.delivery_results_outstanding.fetchSub(1, .acq_rel);
        };
        var presentation: Presentation = .{};
        defer presentation.deinit(runtime.allocator);
        self.performPresentation(arguments, &presentation);
        const encoded = encodePresentation(runtime.allocator, &presentation) catch {
            self.releasePresentation(&presentation);
            return self.presentationBusy(run_id, result_out);
        };
        if (presentation.shown != 0) {
            // The receipts wait for Core's record of this exact result. A
            // call that cannot hold them shows nothing.
            self.lock();
            const held = self.holdPresentationLocked(&presentation, encoded);
            self.unlock();
            held catch {
                runtime.allocator.free(presentationAllocation(encoded));
                self.releasePresentation(&presentation);
                return self.presentationBusy(run_id, result_out);
            };
        } else self.releasePresentation(&presentation);
        result_out.* = .{ .ptr = encoded.ptr, .len = encoded.len };
        transferred = true;
        return if (presentation.shown != 0) wire.HOST_OK else self.toolFailed(run_id, presentation.failure());
    }

    pub fn releasePresentationResult(context: ?*anyopaque, out: ?*wire.OwnedBytesV1) callconv(.c) void {
        const runtime: *Runtime = @ptrCast(@alignCast(context orelse return));
        const result_out = out orelse return;
        const ptr = result_out.ptr orelse return;
        if (ptr != presentation_busy_result.ptr) {
            runtime.allocator.free(presentationAllocation(ptr[0..result_out.len]));
            std.debug.assert(runtime.delivery_results_outstanding.fetchSub(1, .acq_rel) > 0);
        }
        result_out.* = emptyOwnedBytes();
    }

    fn presentationBusy(self: *Session, run_id: u64, result_out: *wire.OwnedBytesV1) u32 {
        result_out.* = .{ .ptr = @constCast(presentation_busy_result.ptr), .len = presentation_busy_result.len };
        return self.toolFailed(run_id, present_files.CallFailure.busy.failure());
    }

    /// One PresentFiles call as its paths were checked.
    const Presentation = struct {
        /// Set when the call as a whole showed nothing.
        call_failure: ?present_files.CallFailure = null,
        paths: ?present_files.Paths = null,
        results: [present_files.max_paths_per_call]present_files.PathResult = undefined,
        /// Whether each path took room in the Run's count of shown files.
        reserved: [present_files.max_paths_per_call]bool = @splat(false),
        /// The receipt of each path shown, in the paths' order.
        receipts: std.ArrayList(OutputReceipt) = .empty,
        shown: usize = 0,

        fn deinit(self: *Presentation, allocator: std.mem.Allocator) void {
            if (self.paths) |*paths| paths.deinit();
            self.receipts.deinit(allocator);
            self.* = undefined;
        }

        fn pathResults(self: *const Presentation) []const present_files.PathResult {
            const paths = self.paths orelse return &.{};
            return self.results[0..paths.items.len];
        }

        /// What the Host's log records for a call that showed nothing.
        fn failure(self: *const Presentation) present_files.Failure {
            if (self.call_failure) |value| return value.failure();
            for (self.pathResults()) |entry| if (entry.failure) |value| return value;
            unreachable;
        }

        fn write(self: *const Presentation, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            if (self.call_failure) |value| return present_files.callError(writer, value);
            return present_files.result(writer, self.pathResults());
        }

        fn fail(self: *Presentation, value: present_files.CallFailure) void {
            self.call_failure = value;
            self.shown = 0;
            self.receipts.clearRetainingCapacity();
        }
    };

    const PresentationHeader = struct { allocation_len: usize };
    const presentation_busy_result = std.fmt.comptimePrint("{{\"error\":\"{s}\"}}", .{present_files.CallFailure.busy.text()});

    /// The result bytes, after a header that says how much to free.
    fn encodePresentation(allocator: std.mem.Allocator, presentation: *const Presentation) error{OutOfMemory}![]u8 {
        var counting: std.Io.Writer.Discarding = .init(&.{});
        presentation.write(&counting.writer) catch unreachable;
        const len: usize = @intCast(counting.fullCount());
        const allocation = try allocator.alloc(u8, @sizeOf(PresentationHeader) + len);
        std.mem.bytesAsValue(PresentationHeader, allocation[0..@sizeOf(PresentationHeader)]).* = .{ .allocation_len = allocation.len };
        var writer = std.Io.Writer.fixed(allocation[@sizeOf(PresentationHeader)..]);
        presentation.write(&writer) catch unreachable;
        return allocation[@sizeOf(PresentationHeader)..];
    }

    fn presentationAllocation(bytes: []u8) []u8 {
        const base = bytes.ptr - @sizeOf(PresentationHeader);
        const header = std.mem.bytesAsValue(PresentationHeader, base[0..@sizeOf(PresentationHeader)]).*;
        return base[0..header.allocation_len];
    }

    fn pathKey(path: []const u8) [32]u8 {
        var key: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(path, &key, .{});
        return key;
    }

    fn presentedLocked(self: *const Session, key: *const [32]u8) bool {
        for (self.presented_paths.items) |*presented| if (std.mem.eql(u8, presented, key)) return true;
        return false;
    }

    /// Checks each path of one call in turn. A path already shown in this
    /// Run takes no new room; a new one takes room in the Run's count while
    /// it is checked, and keeps it only if the call's receipts are held.
    fn performPresentation(self: *Session, arguments: wire.BytesViewV1, presentation: *Presentation) void {
        const runtime = self.agent_runtime;
        const bytes = sdk.borrowedBytes(arguments) catch return presentation.fail(.invalid_arguments);
        presentation.paths = present_files.pathsArgument(runtime.allocator, bytes) catch |err|
            return presentation.fail(if (err == error.OutOfMemory) .busy else .invalid_arguments);
        const paths = presentation.paths.?.items;
        presentation.receipts.ensureTotalCapacity(runtime.allocator, paths.len) catch return presentation.fail(.busy);
        self.lock();
        if (self.state == .closing or self.state == .closed or self.termination_signal != null) {
            self.unlock();
            return presentation.fail(.cancelled);
        }
        if (self.run_delivery == null) {
            self.unlock();
            return presentation.fail(.unavailable);
        }
        var cancelled = std.atomic.Value(bool).init(false);
        const slot = for (self.delivery_calls, 0..) |call, index| {
            if (call == null) break index;
        } else {
            self.unlock();
            return presentation.fail(.busy);
        };
        for (paths, 0..) |path, index| {
            presentation.results[index] = .{ .path = path, .failure = null };
            present_files.validatePath(path) catch {
                presentation.results[index].failure = .invalid_arguments;
                continue;
            };
            if (self.presentedLocked(&pathKey(path))) continue;
            if (self.presented_paths.items.len + self.presenting >= present_files.max_shown_per_run) {
                presentation.results[index].failure = .capacity;
                continue;
            }
            self.presenting += 1;
            presentation.reserved[index] = true;
        }
        self.delivery_calls[slot] = &cancelled;
        self.unlock();
        defer {
            self.lock();
            self.delivery_calls[slot] = null;
            self.unlock();
        }
        for (paths, 0..) |path, index| {
            if (presentation.results[index].failure != null) continue;
            const checked = switch (self.checkOutput(path, &cancelled)) {
                .verified => |receipt| receipt,
                .failed => |value| {
                    presentation.results[index].failure = value;
                    continue;
                },
            };
            presentation.receipts.appendAssumeCapacity(checked);
            presentation.shown += 1;
        }
        self.lock();
        defer self.unlock();
        if (cancelled.load(.acquire) or self.termination_signal != null) presentation.fail(.cancelled);
    }

    /// Gives back the room a call took in the Run's count of shown files.
    fn releasePresentation(self: *Session, presentation: *Presentation) void {
        self.lock();
        defer self.unlock();
        for (&presentation.reserved) |*reserved| if (reserved.*) {
            self.presenting -= 1;
            reserved.* = false;
        };
    }

    /// Holds a call's receipts until Core records its result, and counts
    /// its new paths as shown in this Run.
    fn holdPresentationLocked(self: *Session, presentation: *Presentation, result: []const u8) std.mem.Allocator.Error!void {
        // Never more than the Run may show, so this allocates once a Run.
        try self.presented_paths.ensureTotalCapacity(self.agent_runtime.allocator, present_files.max_shown_per_run);
        try self.holdOutputsLocked(present_files.name, result, presentation.receipts.items);
        const paths = presentation.paths.?.items;
        for (paths, 0..) |path, index| {
            if (!presentation.reserved[index]) continue;
            presentation.reserved[index] = false;
            self.presenting -= 1;
            if (presentation.results[index].failure != null) continue;
            const key = pathKey(path);
            if (!self.presentedLocked(&key)) self.presented_paths.appendAssumeCapacity(key);
        }
    }

    /// A generation tool saved a file: the same check a presentation makes
    /// turns it into an output of the Run. Stopping the Run does not cancel
    /// it: the file is saved and paid for, and the check is one bounded read.
    /// A check that fails, or no room to hold its receipt, leaves the file
    /// saved and the model's result as it is, with no output.
    fn holdSavedOutput(self: *Session, tool: []const u8, path: []const u8, result: []const u8) void {
        const never: std.atomic.Value(bool) = .init(false);
        const receipt = switch (self.checkOutput(path, &never)) {
            .verified => |value| value,
            .failed => return,
        };
        self.lock();
        defer self.unlock();
        self.holdOutputsLocked(tool, result, &.{receipt}) catch {};
    }

    /// One check of a file through the Run's frozen Workspace capability,
    /// under a fresh output identity.
    fn checkOutput(self: *Session, path: []const u8, cancelled: *const std.atomic.Value(bool)) present_files.Outcome {
        self.lock();
        const input = self.run_delivery orelse {
            self.unlock();
            return .{ .failed = .unavailable };
        };
        self.unlock();
        var id: [16]u8 = undefined;
        std.Io.randomSecure(self.agent_runtime.io, &id) catch return .{ .failed = .read_failed };
        if (std.mem.allEqual(u8, &id, 0)) return .{ .failed = .read_failed };
        return switch (input.inspect_fn(input.context, path, cancelled)) {
            .failed => |failure| .{ .failed = failure },
            .verified => |facts| .{ .verified = OutputReceipt.init(id, path, facts) catch return .{ .failed = .invalid_arguments } },
        };
    }

    const PendingOutputs = struct {
        serial: u64,
        /// The tool whose result carries them; a static name.
        tool: []const u8,
        /// Digest of the exact result bytes the model got.
        result: [32]u8,
        count: usize,
        matched: bool = false,
    };

    /// Holds what one call made outputs until Core records its result. Room
    /// for all of it is taken first, so a call either holds every receipt or
    /// none.
    fn holdOutputsLocked(self: *Session, tool: []const u8, result: []const u8, receipts: []const OutputReceipt) std.mem.Allocator.Error!void {
        const allocator = self.agent_runtime.allocator;
        try self.pending_outputs.ensureUnusedCapacity(allocator, 1);
        try self.pending_receipts.ensureUnusedCapacity(allocator, receipts.len);
        try self.shown_outputs.ensureUnusedCapacity(allocator, receipts.len);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(result, &digest, .{});
        self.next_pending_outputs += 1;
        self.pending_outputs.appendAssumeCapacity(.{ .serial = self.next_pending_outputs, .tool = tool, .result = digest, .count = receipts.len });
        self.pending_receipts.appendSliceAssumeCapacity(receipts);
        for (receipts) |receipt| {
            for (self.shown_outputs.items) |*shown| {
                if (std.mem.eql(u8, shown.pathView(), receipt.pathView())) {
                    shown.* = receipt;
                    break;
                }
            } else self.shown_outputs.appendAssumeCapacity(receipt);
        }
    }

    const MatchedOutputs = struct { serial: u64, receipts: []OutputReceipt };

    /// The receipts of the one held call whose result this successful
    /// tool_result is, copied for the event that carries them. Core's own
    /// JSON never makes a receipt.
    fn matchOutputs(self: *Session, event: sdk.DecodedCoreEvent) std.mem.Allocator.Error!?MatchedOutputs {
        const result = switch (event) {
            .known => |value| switch (value) {
                .tool_result => |value_result| value_result,
                else => return null,
            },
            .unknown => return null,
        };
        if (result.is_error) return null;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(result.content, &digest, .{});
        self.lock();
        defer self.unlock();
        var offset: usize = 0;
        for (self.pending_outputs.items) |*entry| {
            const start = offset;
            offset += entry.count;
            if (entry.matched or !std.mem.eql(u8, entry.tool, result.name) or !std.mem.eql(u8, &entry.result, &digest)) continue;
            const receipts = try self.agent_runtime.allocator.dupe(OutputReceipt, self.pending_receipts.items[start..][0..entry.count]);
            entry.matched = true;
            return .{ .serial = entry.serial, .receipts = receipts };
        }
        return null;
    }

    /// The event carrying a call's receipts reached the queue.
    fn acknowledgeOutputs(self: *Session, serial: u64) void {
        self.lock();
        defer self.unlock();
        var offset: usize = 0;
        for (self.pending_outputs.items, 0..) |entry, index| {
            if (entry.serial != serial) {
                offset += entry.count;
                continue;
            }
            std.debug.assert(entry.matched);
            self.pending_receipts.replaceRangeAssumeCapacity(offset, entry.count, &.{});
            _ = self.pending_outputs.orderedRemove(index);
            return;
        }
        unreachable;
    }

    /// Hands over, without allocating, the receipts whose result Core
    /// recorded but whose event never reached the queue, and every path the
    /// Run made an output. Receipts of a call Core never recorded are dropped.
    fn takeTerminalReceiptsLocked(self: *Session) TerminalReceipts {
        var receipts: TerminalReceipts = .{};
        if (!std.meta.eql(self.vision_usage, view_image.Usage{})) receipts.vision_usage = self.vision_usage;
        self.vision_usage = .{};
        var kept: usize = 0;
        var offset: usize = 0;
        for (self.pending_outputs.items) |entry| {
            if (entry.matched) {
                std.mem.copyForwards(OutputReceipt, self.pending_receipts.items[kept..], self.pending_receipts.items[offset..][0..entry.count]);
                kept += entry.count;
            }
            offset += entry.count;
        }
        self.pending_receipts.shrinkRetainingCapacity(kept);
        self.pending_outputs.clearRetainingCapacity();
        receipts.unsent = self.pending_receipts;
        self.pending_receipts = .empty;
        receipts.shown = self.shown_outputs;
        self.shown_outputs = .empty;
        return receipts;
    }

    pub fn onEvent(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, event_json: wire.BytesViewV1) callconv(.c) u32 {
        const self: *Session = @ptrCast(@alignCast(context orelse return wire.EVENT_FATAL));
        // An opened observation with no Run, such as `config_changed` during
        // an idle mode change. Core calls this while that facade call runs,
        // which may hold this Session's lock, so nothing here takes it.
        if (raw_run == null and self.acceptsIdleObservation(event_json)) return wire.EVENT_CONTINUE;
        const run_id = self.retainCoreCallback(raw_run, true) orelse {
            recordFatalReply(context);
            return wire.EVENT_FATAL;
        };
        defer self.releaseCoreCallback();
        const reply = self.handleEvent(run_id, event_json);
        if (reply == wire.EVENT_FATAL) recordFatalReply(context);
        return reply;
    }

    pub fn onUiRequest(context: ?*anyopaque, raw_run: ?*const wire.RunContextV1, request_json: wire.BytesViewV1, out_response: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        if (out_response) |out| out.* = emptyOwnedBytes();
        const self: *Session = @ptrCast(@alignCast(context orelse return wire.UI_FATAL));
        const run_id = self.retainCoreCallback(raw_run, true) orelse {
            recordFatalReply(context);
            return wire.UI_FATAL;
        };
        defer self.releaseCoreCallback();
        const reply = self.handleUiRequest(run_id, request_json, out_response);
        if (reply == wire.UI_FATAL) recordFatalReply(context);
        return reply;
    }

    fn acceptsIdleObservation(self: *Session, event_json: wire.BytesViewV1) bool {
        const encoded = sdk.borrowedBytes(event_json) catch return false;
        if (encoded.len > self.agent_runtime.max_event_bytes) return false;
        var parsed = decodeCoreEvent(self.agent_runtime.allocator, encoded) catch return false;
        defer parsed.deinit();
        // A kind a newer AgentCore sends is no reason to give the Session up.
        if (parsed.value == .unknown) {
            self.noteDropped(parsed.value.unknown.tag, false);
            return true;
        }
        const observation = session_wire.extendedObservation(parsed.value) orelse return false;
        if (parsed.value.known == .notification) self.noteDropped("notification", true);
        return observation == .dropped;
    }

    /// Logs, once in a Session, that a kind of observation arrives and nobody
    /// reads it. Only the kind: what it says may hold the Conversation's text
    /// or paths.
    fn noteDropped(self: *Session, tag: []const u8, recognized: bool) void {
        const sink = self.agent_runtime.log_sink orelse return;
        const hash = std.hash.Wyhash.hash(0, tag);
        for (self.dropped_kinds[0..self.dropped_kind_count]) |known| if (known == hash) return;
        if (self.dropped_kind_count == self.dropped_kinds.len) return;
        self.dropped_kinds[self.dropped_kind_count] = hash;
        self.dropped_kind_count += 1;
        const kind = @import("metawork_log_contract").ObservationKind.init(tag);
        sink.record(.info, .@"agent.observation_dropped", .{ .origin = .external_service, .kind = kind, .recognized = recognized });
    }

    fn recordFatalReply(context: ?*anyopaque) void {
        const self: *Session = @ptrCast(@alignCast(context orelse return));
        self.lock();
        defer self.unlock();
        if (!self.run_done) self.callback_fatal_observed = true;
    }

    fn handleEvent(self: *Session, run_id: u64, event_json: wire.BytesViewV1) u32 {
        const encoded = sdk.borrowedBytes(event_json) catch {
            self.recordCallbackRejection(.{ .boundary = .event_decode, .reason = .invalid_bytes });
            self.recordTerminationSignal(.{ .event_pump_failure = .invalid_event });
            return wire.EVENT_FATAL;
        };
        if (encoded.len > self.agent_runtime.max_event_bytes) {
            if (session_wire.classifyDegradableCoreEvent(encoded) == .file_changes) {
                self.file_changes_lost.store(true, .release);
                return wire.EVENT_CONTINUE;
            }
            self.recordTerminationSignal(.{ .event_pump_failure = .event_too_large });
            self.recordCallbackRejection(.{ .boundary = .event_decode, .reason = .oversized, .encoded_bytes = encoded.len });
            return wire.EVENT_FATAL;
        }
        var parsed = decodeCoreEvent(self.agent_runtime.allocator, encoded) catch |err| {
            if (err == error.OutOfMemory and
                session_wire.classifyDegradableCoreEvent(encoded) == .file_changes)
            {
                self.file_changes_lost.store(true, .release);
                return wire.EVENT_CONTINUE;
            }
            self.recordTerminationSignal(.{ .event_pump_failure = .invalid_event });
            self.recordCallbackRejection(.{ .boundary = .event_decode, .reason = .decode_failed, .failure = err, .encoded_bytes = encoded.len });
            return wire.EVENT_FATAL;
        };
        switch (parsed.value) {
            .known => {},
            .unknown => |unknown| {
                self.noteDropped(unknown.tag, false);
                parsed.deinit();
                return wire.EVENT_CONTINUE;
            },
        }
        if (parsed.value.known == .notification) self.noteDropped("notification", true);
        if (session_wire.extendedObservation(parsed.value)) |observation| {
            // Never queued: Product reads the breaker from the terminal result.
            if (observation == .environment_fault) {
                const fault = parsed.value.known.environment_fault;
                if (session_control.EnvironmentFault.observed(fault.tool, fault.code, fault.count, fault.limit)) |next| {
                    self.lock();
                    self.environment_fault = session_control.EnvironmentFault.keepLatest(self.environment_fault, next);
                    self.unlock();
                }
            }
            parsed.deinit();
            return wire.EVENT_CONTINUE;
        }
        if (parsed.value.known == .model_error) {
            self.lock();
            const accepted = self.captureModelErrorLocked(parsed.value.known.model_error, run_id, encoded.len);
            self.unlock();
            parsed.deinit();
            return if (accepted) wire.EVENT_CONTINUE else wire.EVENT_FATAL;
        }
        self.lock();
        var input_event_valid = true;
        var abort_after_start = false;
        var abort_signal: ?TerminationSignal = null;
        switch (parsed.value.known) {
            .run_state => |state| {
                if (state.run_id != run_id) {
                    input_event_valid = false;
                } else switch (state.phase) {
                    .starting => {
                        if (self.input_window_started or state.transition_seq != 1) {
                            input_event_valid = false;
                        } else {
                            self.input_window_started = true;
                            self.input_ready = self.run_input != null and self.run_input.? != .skill;
                            abort_after_start = self.registerRunAbortLocked(true);
                            abort_signal = self.termination_signal;
                        }
                    },
                    .finalizing => self.input_ready = false,
                    .completed, .failed, .aborted, .poisoned => {
                        self.input_ready = false;
                        if (self.terminal_phase != null) {
                            input_event_valid = false;
                        } else self.terminal_phase = state.phase;
                    },
                    else => {},
                }
            },
            .output_segment_begin => |segment| {
                if (self.output_segment != null or (self.last_output_index != null and segment.index <= self.last_output_index.?)) {
                    input_event_valid = false;
                } else {
                    self.output_segment = .{ .index = segment.index, .turn = segment.turn, .group = segment.group };
                    self.last_output_index = segment.index;
                }
            },
            .text_chunk => |text| if (self.output_segment) |*open| {
                open.bytes = std.math.add(u64, open.bytes, text.len) catch overflow: {
                    input_event_valid = false;
                    break :overflow open.bytes;
                };
            },
            .output_segment_end => |segment| {
                if (self.output_segment) |open| {
                    input_event_valid = open.index == segment.index and open.turn == segment.turn and open.group == segment.group and open.bytes == segment.bytes;
                    if (input_event_valid) self.output_segment = null;
                } else input_event_valid = false;
            },
            .input_adopted => |input| input_event_valid = self.submitted_inputs.adopt(input.input_id, input.sequence, input.turn),
            else => {},
        }
        if (!input_event_valid) {
            const output_event = switch (parsed.value.known) {
                .output_segment_begin, .output_segment_end, .text_chunk => true,
                else => false,
            };
            self.recordCallbackRejectionLocked(.{ .boundary = if (output_event) .output_event else .input_event, .reason = if (output_event) .invalid_output_segment else .invalid_input_transition, .event = std.meta.activeTag(parsed.value.known), .encoded_bytes = encoded.len, .input_adoption = switch (parsed.value.known) {
                .input_adopted => |value| .{ .id = value.input_id, .sequence = value.sequence, .turn = value.turn },
                else => null,
            }, .observed_run_id = switch (parsed.value.known) {
                .run_state => |value| value.run_id,
                else => null,
            } });
            self.failCoreIdentityLocked();
        }
        self.unlock();
        if (!input_event_valid) {
            parsed.deinit();
            return wire.EVENT_FATAL;
        }
        // Close can stop the queue before starting arrives. Deliver cancellation
        // before enqueueWaiting can return ConsumerStopped.
        if (abort_after_start) self.abortRun(run_id, abort_signal.?);
        const is_file_changes = switch (parsed.value) {
            .unknown => false,
            .known => |known| std.meta.activeTag(known) == .file_changes,
        };
        const owned_json = self.agent_runtime.allocator.dupe(u8, encoded) catch {
            const kind = std.meta.activeTag(parsed.value.known);
            parsed.deinit();
            if (is_file_changes) {
                self.file_changes_lost.store(true, .release);
                return wire.EVENT_CONTINUE;
            }
            self.recordTerminationSignal(.{ .event_pump_failure = .allocation });
            self.recordCallbackRejection(.{ .boundary = .event_copy, .reason = .allocation, .event = kind, .encoded_bytes = encoded.len });
            return wire.EVENT_FATAL;
        };
        const matched = self.matchOutputs(parsed.value) catch {
            self.recordCallbackRejection(.{ .boundary = .event_copy, .reason = .allocation, .event = .tool_result, .encoded_bytes = encoded.len });
            self.agent_runtime.allocator.free(owned_json);
            parsed.deinit();
            self.recordTerminationSignal(.{ .event_pump_failure = .allocation });
            return wire.EVENT_FATAL;
        };
        var envelope = OwnedCoreEvent{
            .output_receipts = if (matched) |value| value.receipts else &.{},
            .session_id = self.id,
            .run_id = run_id,
            .encoded_bytes = encoded.len,
            .json = owned_json,
            .event = parsed,
            .allocator = self.agent_runtime.allocator,
        };
        const event_kind = std.meta.activeTag(parsed.value.known);
        const admission: event_pump.Error!void = self.agent_runtime.events.enqueueWaiting(envelope, &self.event_delivery_stopped, &self.last_event_sequence);
        admission catch |err| {
            envelope.deinit();
            if (err == error.ConsumerStopped) {
                self.event_delivery_lost.store(true, .release);
                if (is_file_changes) self.file_changes_lost.store(true, .release);
                return wire.EVENT_CONTINUE;
            }
            if (is_file_changes and err == error.EventTooLarge) {
                self.file_changes_lost.store(true, .release);
                return wire.EVENT_CONTINUE;
            }
            self.recordTerminationSignal(.{ .event_pump_failure = switch (err) {
                error.EventTooLarge => .event_too_large,
                error.InvalidIdentity,
                error.DisabledEvent,
                error.InvalidLimits,
                => .invalid_event,
                error.GlobalCapacity,
                error.SessionCapacity,
                error.SessionSlotCapacity,
                error.SequenceExhausted,
                => .capacity,
                error.ConsumerStopped => unreachable,
            } });
            self.recordCallbackRejection(.{ .boundary = .event_pump, .reason = .queue_rejected, .event = event_kind, .failure = err, .encoded_bytes = encoded.len });
            return wire.EVENT_FATAL;
        };
        // The consumer may already have released the envelope. Only captured
        // slot identities are used after successful ownership transfer.
        if (matched) |value| self.acknowledgeOutputs(value.serial);
        const notification_failed = self.agent_runtime.notifyEventConsumer() == .unavailable;
        if (notification_failed) {
            self.stopEventDelivery();
            // Matching abort is explicitly allowed from a Core callback.
            // A close already in progress owns its own abort and join.
            self.requestTermination(run_id, .{ .interrupted = .session_close }) catch {};
        }
        return wire.EVENT_CONTINUE;
    }

    fn permissionFacts(self: *Session, request: sdk.UiRequest) surface.PermissionFacts {
        const permission = switch (request) {
            .permission => |value| value,
            .ask_question => return .{},
        };
        const namespace: surface.permission_facts.Namespace = switch (permission.tool.namespace) {
            .builtin => .builtin,
            .host => .host,
            .mcp => return self.mcpPermissionFacts(permission.tool.binding, permission.tool.name) catch .{},
        };
        return surface.permission_facts.establish(self.agent_runtime.allocator, namespace, permission.tool.name, permission.arguments_json, .{
            .workspace_root = self.workspace_root,
            .home = self.workspace_home,
        }) catch .{};
    }

    /// What the server last listed of the MCP tool a request asks for, by
    /// the binding AgentCore names it with. A tool this Session did not
    /// select, or one no complete listing described, is not observed.
    fn mcpPermissionFacts(self: *Session, binding: []const u8, name: []const u8) std.mem.Allocator.Error!surface.PermissionFacts {
        const allocator = self.agent_runtime.allocator;
        self.lock();
        defer self.unlock();
        const found = self.mcp_tools.find(binding, name) orelse return .{ .target = .{ .mcp = .{} } };
        const server = try allocator.dupe(u8, found.server_id);
        errdefer allocator.free(server);
        const definition = found.definition orelse
            return .{ .target = .{ .mcp = .{ .server = server, .digest = try allocator.dupe(u8, "") } } };
        const hex = definition.digestHex();
        return .{ .target = .{ .mcp = .{
            .server = server,
            .observed = true,
            .read_only = mcpHint(definition.read_only),
            .destructive = mcpHint(definition.destructive),
            .digest = try allocator.dupe(u8, &hex),
        } } };
    }

    fn mcpHint(hint: mcp_runtime.tool_observation.Hint) surface.permission_facts.McpHint {
        return switch (hint) {
            .absent => .absent,
            .yes => .yes,
            .no => .no,
            .invalid => .invalid,
        };
    }

    /// Takes `tools` in place of the Session's own. The Runtime calls it
    /// while the Session is idle and locked.
    pub fn adoptMcpToolsLocked(self: *Session, tools: mcp_runtime.tool_observation.SessionTools) void {
        self.mcp_tools.deinit();
        self.mcp_tools = tools;
    }

    fn handleUiRequest(self: *Session, callback_run_id: u64, request_json: wire.BytesViewV1, out_response: ?*wire.OwnedBytesV1) u32 {
        const output = out_response orelse {
            self.recordCallbackRejection(.{ .boundary = .ui_response, .reason = .invalid_response });
            self.recordTerminationSignal(.{ .callback_failure = .ui });
            return wire.UI_FATAL;
        };
        const encoded_request = sdk.borrowedBytes(request_json) catch {
            self.recordCallbackRejection(.{ .boundary = .ui_decode, .reason = .invalid_bytes });
            self.recordTerminationSignal(.{ .callback_failure = .ui });
            return wire.UI_FATAL;
        };
        if (encoded_request.len > self.agent_runtime.max_ui_request_bytes) {
            self.recordCallbackRejection(.{ .boundary = .ui_decode, .reason = .oversized, .encoded_bytes = encoded_request.len });
            self.recordTerminationSignal(.{ .event_pump_failure = .event_too_large });
            return wire.UI_FATAL;
        }
        var parsed = decodeUiRequest(self.agent_runtime.allocator, encoded_request) catch |err| {
            self.recordCallbackRejection(.{ .boundary = .ui_decode, .reason = .decode_failed, .failure = err, .encoded_bytes = encoded_request.len });
            self.recordTerminationSignal(.{ .callback_failure = .ui });
            return wire.UI_FATAL;
        };
        defer parsed.deinit();
        if (!capabilities.allowsUiRequest(parsed.value)) {
            self.recordCallbackRejection(.{ .boundary = .ui_admission, .reason = .unsupported_request, .encoded_bytes = encoded_request.len });
            self.recordTerminationSignal(.{ .callback_failure = .ui });
            return wire.UI_FATAL;
        }
        const owned_request = self.agent_runtime.allocator.dupe(u8, encoded_request) catch {
            self.recordCallbackRejection(.{ .boundary = .ui_admission, .reason = .allocation, .encoded_bytes = encoded_request.len });
            self.recordTerminationSignal(.{ .event_pump_failure = .allocation });
            return wire.UI_FATAL;
        };
        // Established before the lock: resolving a path may touch the disk.
        // A request whose facts cannot be established carries none, and
        // Product then leaves a read or a fetch to a person.
        var facts: surface.PermissionFacts = self.permissionFacts(parsed.value);
        var facts_owned = true;
        defer if (facts_owned) facts.deinit(self.agent_runtime.allocator);
        const raised_boot_ms = bootMilliseconds(self.agent_runtime.io);

        self.lock();
        if (!self.coreIdentityHealthyLocked() or
            !self.uiRequestIdentityMatchesLocked(parsed.value, callback_run_id))
        {
            self.recordCallbackRejectionLocked(.{ .boundary = .ui_admission, .reason = .identity_mismatch, .encoded_bytes = encoded_request.len });
            self.failCoreIdentityLocked();
            self.unlock();
            self.agent_runtime.allocator.free(owned_request);
            return wire.UI_FATAL;
        }
        if (self.state == .closing) {
            self.controlled_callback_close = self.close_interruption;
            self.unlock();
            self.agent_runtime.allocator.free(owned_request);
            return wire.UI_FATAL;
        }
        if (self.termination_signal != null) {
            // The Run was already asked to end, and Core still asks about
            // the rest of its batch. That request woke whatever waited then;
            // nothing would wake this one. The signal, not `cancel_requested`:
            // a Host failure recorded in a callback sets only the signal.
            self.unlock();
            self.agent_runtime.allocator.free(owned_request);
            return wire.UI_CANCELLED;
        }
        if (self.state != .running or self.ui_active) {
            self.recordCallbackRejectionLocked(.{ .boundary = .ui_admission, .reason = .invalid_state, .encoded_bytes = encoded_request.len });
            setTerminationSignalLocked(self, .{ .callback_failure = .ui });
            self.unlock();
            self.agent_runtime.allocator.free(owned_request);
            return wire.UI_FATAL;
        }
        if (self.ui_request_id == std.math.maxInt(u64)) {
            self.recordCallbackRejectionLocked(.{ .boundary = .ui_admission, .reason = .counter_exhausted, .encoded_bytes = encoded_request.len });
            self.dependency_contract_failure = true;
            self.unlock();
            self.agent_runtime.allocator.free(owned_request);
            return wire.UI_FATAL;
        }
        self.ui_request_id += 1;
        self.ui_preceding_event_sequence = self.last_event_sequence.load(.acquire);
        self.ui_input_adopted_count = self.submitted_inputs.adopted;
        self.ui_active = true;
        self.ui_answered = false;
        self.ui_request_cancelled = false;
        std.debug.assert(self.ui_request_json == null);
        std.debug.assert(self.ui_request_value == null);
        std.debug.assert(self.ui_response_json == null);
        self.ui_request_json = owned_request;
        self.ui_request_facts = facts;
        facts_owned = false;
        self.ui_raised_boot_ms = raised_boot_ms;
        self.ui_request_value = &parsed.value;
        self.state = .waiting_ui;
        self.broadcast();
        self.unlock();

        const notification_failed = self.agent_runtime.notifyEventConsumer() == .unavailable;
        if (notification_failed) {
            self.lock();
            self.recordCallbackRejectionLocked(.{ .boundary = .notifier, .reason = .consumer_unavailable, .encoded_bytes = encoded_request.len });
            setTerminationSignalLocked(self, .{
                .event_consumer_notification_failure = .unavailable,
            });
            self.ui_active = false;
            if (self.state == .waiting_ui) self.state = .running;
            self.broadcast();
            self.unlock();
        }

        // The wait has no timeout here: a UI request ends only through an
        // answer, an unanswered release, a cancellation, close, or Runtime
        // shutdown — every one of those paths wakes this loop (wakeUiLocked /
        // respond paths). The Agent never expires a human decision on its
        // own; only Product, which knows whether anyone is there, releases
        // one unanswered (`releaseUiUnanswered`).
        //
        // What ended the wait decides the status:
        // - an answer (`respondPermission`): `UI_ANSWERED`;
        // - `releaseUiUnanswered`, Product's judgement that nobody will
        //   answer: `UI_UNAVAILABLE`, AgentCore's "no way to ask" denial;
        // - `cancelUiRequest`, Product's decision that this step should not
        //   be asked about any more while the Run goes on: `UI_CANCELLED`;
        // - a termination of this Run (`requestTermination`,
        //   `requestControlledTermination`) or a close (`close`, which
        //   Runtime shutdown also reaches): `UI_CANCELLED`. The Run's
        //   termination or the close cut the wait short: the request got
        //   no answer, but that is neither a refusal nor a lack of anyone
        //   to ask, so the "no way to ask" denial does not fit. AgentCore's
        //   interrupt-or-close text says just that; it does not say that
        //   anyone saw the request, which an automatic review may not have
        //   shown yet. A termination for a Host failure cuts the wait short
        //   the same way, and the terminal result carries that failure. An
        //   answer racing the abort is dropped, as before;
        // - a broken Core identity (`failCoreIdentityLocked`,
        //   `failUiRequestIdentityContract`) or a failed notification of
        //   the request: `UI_FATAL`, whatever else happened.
        // Only permission requests wait here (`capabilities.allowsUiRequest`).
        // A question would map the same way: AgentCore ends a cancelled one
        // as `InputAborted` and an unavailable one as `NotATty`.
        self.lock();
        while (self.ui_active and self.state == .waiting_ui)
            self.wait();
        if (self.state == .waiting_ui) self.state = .running;
        const identity_healthy = self.coreIdentityHealthyLocked();
        const cancelled = self.termination_signal != null or self.state == .closing or self.ui_request_cancelled;
        const answered = self.ui_answered and identity_healthy and !cancelled;
        const response = self.ui_response_json;
        self.ui_response_json = null;
        const request_copy = self.ui_request_json.?;
        self.ui_request_json = null;
        var facts_copy = self.ui_request_facts;
        self.ui_request_facts = .{};
        self.ui_raised_boot_ms = 0;
        self.ui_request_value = null;
        self.broadcast();
        self.unlock();

        self.agent_runtime.allocator.free(request_copy);
        facts_copy.deinit(self.agent_runtime.allocator);
        _ = self.agent_runtime.notifyEventConsumer();

        if (answered) {
            const bytes = response orelse {
                self.recordCallbackRejection(.{ .boundary = .ui_response, .reason = .invalid_response });
                self.recordTerminationSignal(.{ .callback_failure = .ui });
                return wire.UI_FATAL;
            };
            output.* = .{ .ptr = bytes.ptr, .len = bytes.len };
            return wire.UI_ANSWERED;
        }
        if (response) |bytes| self.agent_runtime.allocator.free(bytes);
        if (notification_failed or !identity_healthy) return wire.UI_FATAL;
        return if (cancelled) wire.UI_CANCELLED else wire.UI_UNAVAILABLE;
    }

    pub fn releaseUiResponse(context: ?*anyopaque, out: ?*wire.OwnedBytesV1) callconv(.c) void {
        const self: *Session = @ptrCast(@alignCast(context orelse return));
        const value = out orelse return;
        const len = std.math.cast(usize, value.len) orelse return;
        const ptr = value.ptr orelse {
            value.* = emptyOwnedBytes();
            return;
        };
        self.agent_runtime.allocator.free(ptr[0..len]);
        value.* = emptyOwnedBytes();
    }

    fn captureModelErrorLocked(self: *Session, value: ModelError.View, run_id: u64, encoded_bytes: usize) bool {
        const rejection: CallbackRejection.Reason = if (value.run_id != run_id)
            .identity_mismatch
        else if (self.terminal_phase != null)
            .model_error_after_terminal
        else if (self.model_error != null)
            .duplicate_model_error
        else capture: {
            self.model_error = ModelError.init(value) catch break :capture .invalid_model_error;
            return true;
        };
        self.recordCallbackRejectionLocked(.{
            .boundary = .model_error,
            .reason = rejection,
            .event = .model_error,
            .observed_run_id = value.run_id,
            .encoded_bytes = encoded_bytes,
        });
        self.failCoreIdentityLocked();
        return false;
    }

    fn retainCoreCallback(
        self: *Session,
        raw_run: ?*const wire.RunContextV1,
        allow_closing: bool,
    ) ?u64 {
        const run = sdk.validateRunContext(raw_run) catch {
            self.recordCallbackRejection(.{ .boundary = .admission, .reason = .invalid_context });
            self.rejectInvalidCoreIdentity();
            return null;
        };
        self.lock();
        defer self.unlock();
        if (self.state == .closed or (self.state == .closing and !allow_closing)) return null;
        if (self.raw == null or run.session != self.raw.? or
            !self.run_started or !self.core_call_in_progress or
            run.run_id != self.active_run_id)
        {
            self.recordCallbackRejectionLocked(.{ .boundary = .admission, .reason = .identity_mismatch, .observed_run_id = run.run_id, .session_handle_matches = self.raw != null and run.session == self.raw.? });
            self.failCoreIdentityLocked();
            return null;
        }
        switch (self.core_session_identity) {
            .unbound => {
                var binding = CoreSessionIdentity{ .bound = .{
                    .len = run.session_id.len,
                    .bytes = [_]u8{0} ** max_core_session_id_bytes,
                } };
                @memcpy(
                    binding.bound.bytes[0..run.session_id.len],
                    run.session_id,
                );
                self.core_session_identity = binding;
            },
            .bound => |binding| {
                if (!std.mem.eql(
                    u8,
                    binding.bytes[0..binding.len],
                    run.session_id,
                )) {
                    self.recordCallbackRejectionLocked(.{ .boundary = .admission, .reason = .identity_mismatch, .observed_run_id = run.run_id, .session_handle_matches = true, .session_identity_matches = false });
                    self.failCoreIdentityLocked();
                    return null;
                }
            },
            .failed => return null,
        }
        self.active_refs += 1;
        self.active_callback_refs += 1;
        return run.run_id;
    }

    fn recordCallbackRejection(self: *Session, rejection: CallbackRejection) void {
        self.lock();
        defer self.unlock();
        self.recordCallbackRejectionLocked(rejection);
    }

    fn recordCallbackRejectionLocked(self: *Session, rejection: CallbackRejection) void {
        if (!self.run_done and self.first_callback_rejection == null) {
            var observation = rejection;
            observation.host_run_id = self.active_run_id;
            observation.state = self.state;
            self.first_callback_rejection = observation;
        }
    }

    /// Every callback of a Run goes back to Core through here, and only once
    /// Core has each abort under way: a stop or a close wakes the callback
    /// before it sends its abort, and Core, not knowing of it yet, would ask
    /// the model again with the failed tool or the cancelled request. Core's
    /// abort takes no lock that is held during a callback, and whoever owes
    /// one sends it without waiting for callbacks, so this wait always ends.
    fn releaseCoreCallback(self: *Session) void {
        self.lock();
        defer self.unlock();
        while (self.abort_calls_in_progress != 0) self.wait();
        std.debug.assert(self.active_refs > 0);
        std.debug.assert(self.active_callback_refs > 0);
        self.active_refs -= 1;
        self.active_callback_refs -= 1;
        if (self.active_refs == 0 or self.active_callback_refs == 0) self.broadcast();
    }

    fn coreIdentityHealthyLocked(self: *const Session) bool {
        if (self.dependency_contract_failure) return false;
        return switch (self.core_session_identity) {
            .bound => true,
            .unbound, .failed => false,
        };
    }

    fn uiRequestIdentityMatchesLocked(
        self: *const Session,
        request: sdk.UiRequest,
        run_id: u64,
    ) bool {
        return switch (request) {
            .ask_question => false,
            .permission => |permission| permission.run_id == run_id and
                switch (self.core_session_identity) {
                    .bound => |binding| std.mem.eql(
                        u8,
                        binding.bytes[0..binding.len],
                        permission.session_id,
                    ),
                    .unbound, .failed => false,
                },
        };
    }

    fn rejectInvalidCoreIdentity(self: *Session) void {
        self.lock();
        defer self.unlock();
        if (self.state == .closing or self.state == .closed) return;
        self.failCoreIdentityLocked();
    }

    fn failCoreIdentityLocked(self: *Session) void {
        self.core_session_identity = .failed;
        self.dependency_contract_failure = true;
        if (!self.run_started) {
            switch (self.state) {
                .idle => self.state = .poisoned,
                .queued => {
                    self.state = .poisoned;
                    self.finishPreparedRunLocked();
                },
                .compact_queued => {
                    self.state = .poisoned;
                    self.finishPreparedCompactLocked();
                },
                .poisoned, .closing, .closed => {},
                .checkpointing => self.state = .poisoned,
                .running, .waiting_ui, .compacting => unreachable,
            }
        }
        if (self.ui_active) {
            self.ui_active = false;
            if (self.state == .waiting_ui) self.state = .running;
        }
        self.broadcast();
    }
};

fn recordHostFailureLocked(self: *Session, signal: TerminationSignal) void {
    if (self.first_host_failure == null)
        self.first_host_failure = HostFailure.fromSignal(signal);
}

fn setTerminationSignalLocked(self: *Session, signal: TerminationSignal) void {
    recordHostFailureLocked(self, signal);
    if (self.termination_signal == null) self.termination_signal = signal;
    const runtime = self.agent_runtime;
    // A call waiting for memory stops waiting. Calls that share a budget are
    // stopped with it held: one that sees its stop gives its room back at
    // once, and that room must not go to a call still waiting before its own
    // stop is requested. A GenerateImage call may wait for either budget. The
    // budgets' locks come after the Session's, ViewImage's last.
    if (self.image_calls.first != null or self.vision_calls.first != null) {
        runtime.image_budget.beginStop(runtime.io);
        runtime.vision_budget.beginStop(runtime.io);
        var image_calls = calls(image_generation.Call, &self.image_calls);
        while (image_calls.next()) |active| active.cancellation.request();
        var vision_calls = calls(HttpCall, &self.vision_calls);
        while (vision_calls.next()) |active| active.cancellation.request();
        runtime.vision_budget.endStop(runtime.io);
        runtime.image_budget.endStop(runtime.io);
    }
    for (self.office_calls) |call| if (call) |active| active.store(true, .release);
    var knowledge_calls = calls(HttpCall, &self.knowledge_calls);
    while (knowledge_calls.next()) |active| active.cancellation.request();
    for (self.delivery_calls) |call| if (call) |active| active.store(true, .release);
    for ([_]*MediaJobs{ &self.video_jobs, &self.audio_jobs }) |jobs| {
        var job_calls = calls(image_generation.Call, &jobs.calls);
        while (job_calls.next()) |active| active.cancellation.request();
    }
    // A ManageScheduledTasks, ManageMemory or LoadPythonRuntime call stops
    // waiting for the Host's answer.
    if (self.scheduled_tasks_wait != null or self.memory_wait != null or self.python_wait != null) self.broadcast();
}

fn isRunProgressState(state: SessionState) bool {
    return state == .queued or state == .running or state == .waiting_ui;
}

fn compactOutcome(code: u32) error{UnknownCompactOutcome}!CompactOutcome {
    return switch (code) {
        wire.COMPACT_COMPACTED => .compacted,
        wire.COMPACT_NO_CHANGE => .no_change,
        wire.COMPACT_DEGRADED => .degraded,
        wire.COMPACT_ABORTED => .aborted,
        else => error.UnknownCompactOutcome,
    };
}

pub const SessionStatusDisposition = enum {
    reusable,
    poisoned,
};

fn compactStatusDisposition(status: sdk.Status) ?SessionStatusDisposition {
    return switch (status) {
        .out_of_memory, .invalid_state, .core_error, .internal_error => .poisoned,
        .ok,
        .invalid_argument,
        .busy,
        .resource_limit,
        .stale_compact,
        .checkpoint_budget_required,
        .session_handoff_in_progress,
        => .reusable,
        .stale_run,
        .too_late,
        .callback_failed,
        .skill_catalog_invalid,
        .stale_catalog,
        .skill_not_found,
        .invalid_skill_arguments,
        .skill_policy_violation,
        .skill_unavailable,
        .checkpoint_corrupt,
        .checkpoint_unsupported,
        .checkpoint_incompatible,
        .checkpoint_io,
        .logical_session_conflict,
        .mcp_not_refreshed,
        .invalid_mcp_selection,
        .skill_catalog_incomplete,
        .image_input_unsupported,
        .image_input_capability_unknown,
        .goal_conflict,
        .config_conflict,
        .message_position_out_of_range,
        .not_user_message,
        .message_position_compacted,
        .checkpoint_superseded,
        .transcript_format_unsupported,
        => null,
    };
}

fn isCompactAbortStatus(status: sdk.Status) bool {
    return switch (status) {
        .ok, .invalid_argument, .too_late, .invalid_state, .stale_compact => true,
        .out_of_memory,
        .busy,
        .stale_run,
        .core_error,
        .callback_failed,
        .internal_error,
        .resource_limit,
        .skill_catalog_invalid,
        .stale_catalog,
        .skill_not_found,
        .invalid_skill_arguments,
        .skill_policy_violation,
        .skill_unavailable,
        .checkpoint_budget_required,
        .checkpoint_corrupt,
        .checkpoint_unsupported,
        .checkpoint_incompatible,
        .checkpoint_io,
        .logical_session_conflict,
        .mcp_not_refreshed,
        .invalid_mcp_selection,
        .skill_catalog_incomplete,
        .image_input_unsupported,
        .image_input_capability_unknown,
        .goal_conflict,
        .config_conflict,
        .message_position_out_of_range,
        .not_user_message,
        .message_position_compacted,
        .checkpoint_superseded,
        .transcript_format_unsupported,
        .session_handoff_in_progress,
        => false,
    };
}

fn skillUpdateStatusDisposition(status: sdk.Status) ?SessionStatusDisposition {
    return switch (status) {
        .ok,
        .invalid_argument,
        .out_of_memory,
        .busy,
        .core_error,
        .resource_limit,
        .skill_unavailable,
        .checkpoint_budget_required,
        .session_handoff_in_progress,
        => .reusable,
        .invalid_state => .poisoned,
        .stale_run,
        .too_late,
        .callback_failed,
        .internal_error,
        .skill_catalog_invalid,
        .stale_catalog,
        .skill_not_found,
        .invalid_skill_arguments,
        .skill_policy_violation,
        .stale_compact,
        .checkpoint_corrupt,
        .checkpoint_unsupported,
        .checkpoint_incompatible,
        .checkpoint_io,
        .logical_session_conflict,
        .mcp_not_refreshed,
        .invalid_mcp_selection,
        .skill_catalog_incomplete,
        .image_input_unsupported,
        .image_input_capability_unknown,
        .goal_conflict,
        .config_conflict,
        .message_position_out_of_range,
        .not_user_message,
        .message_position_compacted,
        .checkpoint_superseded,
        .transcript_format_unsupported,
        => null,
    };
}

fn runStatusDisposition(status: sdk.Status, has_images: bool) ?SessionStatusDisposition {
    if (status == .image_input_unsupported or status == .image_input_capability_unknown)
        return if (has_images) .reusable else null;
    return switch (status) {
        .out_of_memory,
        .invalid_state,
        .core_error,
        .callback_failed,
        .internal_error,
        => .poisoned,
        .ok,
        .invalid_argument,
        .busy,
        .stale_run,
        .resource_limit,
        .stale_catalog,
        .skill_not_found,
        .invalid_skill_arguments,
        .skill_policy_violation,
        .skill_unavailable,
        .checkpoint_budget_required,
        .session_handoff_in_progress,
        => .reusable,
        .too_late,
        .skill_catalog_invalid,
        .stale_compact,
        .checkpoint_corrupt,
        .checkpoint_unsupported,
        .checkpoint_incompatible,
        .checkpoint_io,
        .logical_session_conflict,
        .mcp_not_refreshed,
        .invalid_mcp_selection,
        .skill_catalog_incomplete,
        .image_input_unsupported,
        .image_input_capability_unknown,
        .goal_conflict,
        .config_conflict,
        .message_position_out_of_range,
        .not_user_message,
        .message_position_compacted,
        .checkpoint_superseded,
        .transcript_format_unsupported,
        => null,
    };
}

fn runCheckpointFieldsValid(result: wire.RunResultV1) bool {
    if (result.result_flags & ~wire.RUN_RESULT_COMPACTION_RECOMMENDED != 0)
        return false;
    return switch (result.checkpoint_outcome_code) {
        wire.RUN_CHECKPOINT_NONE,
        wire.RUN_CHECKPOINT_BUDGET_REQUIRED,
        wire.RUN_CHECKPOINT_BUDGET_EXHAUSTED,
        wire.RUN_CHECKPOINT_RESOURCE_LIMIT,
        => true,
        else => false,
    };
}

fn runStopReasonValid(outcome: u32, stop_reason: sdk.StopReason) bool {
    return switch (stop_reason) {
        // MetaWork has no run budget and never requests background execution.
        .budget, .backgrounded => false,
        .checkpoint_budget_exhausted => outcome == wire.RUN_CHECKPOINT_BUDGET_EXHAUSTED,
        .checkpoint_resource_limit => outcome == wire.RUN_CHECKPOINT_RESOURCE_LIMIT,
        else => outcome == wire.RUN_CHECKPOINT_NONE,
    };
}

fn isAbortStatus(status: sdk.Status) bool {
    return switch (status) {
        .ok,
        .invalid_argument,
        .out_of_memory,
        .busy,
        .stale_run,
        .too_late,
        .invalid_state,
        .core_error,
        .internal_error,
        .resource_limit,
        .skill_unavailable,
        => true,
        .callback_failed,
        .skill_catalog_invalid,
        .stale_catalog,
        .skill_not_found,
        .invalid_skill_arguments,
        .skill_policy_violation,
        .stale_compact,
        .checkpoint_budget_required,
        .checkpoint_corrupt,
        .checkpoint_unsupported,
        .checkpoint_incompatible,
        .checkpoint_io,
        .logical_session_conflict,
        .mcp_not_refreshed,
        .invalid_mcp_selection,
        .skill_catalog_incomplete,
        .image_input_unsupported,
        .image_input_capability_unknown,
        .goal_conflict,
        .config_conflict,
        .message_position_out_of_range,
        .not_user_message,
        .message_position_compacted,
        .checkpoint_superseded,
        .transcript_format_unsupported,
        .session_handoff_in_progress,
        => false,
    };
}

fn isSessionDestroyStatus(status: sdk.Status) bool {
    return switch (status) {
        .ok,
        .invalid_argument,
        .out_of_memory,
        .busy,
        .invalid_state,
        .core_error,
        .resource_limit,
        .skill_unavailable,
        => true,
        .stale_run,
        .too_late,
        .callback_failed,
        .internal_error,
        .skill_catalog_invalid,
        .stale_catalog,
        .skill_not_found,
        .invalid_skill_arguments,
        .skill_policy_violation,
        .stale_compact,
        .checkpoint_budget_required,
        .checkpoint_corrupt,
        .checkpoint_unsupported,
        .checkpoint_incompatible,
        .checkpoint_io,
        .logical_session_conflict,
        .mcp_not_refreshed,
        .invalid_mcp_selection,
        .skill_catalog_incomplete,
        .image_input_unsupported,
        .image_input_capability_unknown,
        .goal_conflict,
        .config_conflict,
        .message_position_out_of_range,
        .not_user_message,
        .message_position_compacted,
        .checkpoint_superseded,
        .transcript_format_unsupported,
        .session_handoff_in_progress,
        => false,
    };
}

pub fn mcpUpdateStatusDisposition(status: sdk.Status) ?SessionStatusDisposition {
    return switch (status) {
        .ok,
        .out_of_memory,
        .busy,
        .core_error,
        .resource_limit,
        .mcp_not_refreshed,
        .invalid_mcp_selection,
        .checkpoint_budget_required,
        .session_handoff_in_progress,
        => .reusable,
        .invalid_state => .poisoned,
        .invalid_argument,
        .stale_catalog,
        .stale_run,
        .too_late,
        .callback_failed,
        .internal_error,
        .skill_catalog_invalid,
        .skill_not_found,
        .invalid_skill_arguments,
        .skill_policy_violation,
        .skill_unavailable,
        .stale_compact,
        .checkpoint_corrupt,
        .checkpoint_unsupported,
        .checkpoint_incompatible,
        .checkpoint_io,
        .logical_session_conflict,
        .skill_catalog_incomplete,
        .image_input_unsupported,
        .image_input_capability_unknown,
        .goal_conflict,
        .config_conflict,
        .message_position_out_of_range,
        .not_user_message,
        .message_position_compacted,
        .checkpoint_superseded,
        .transcript_format_unsupported,
        => null,
    };
}

fn allZero(values: []const u64) bool {
    for (values) |value| if (value != 0) return false;
    return true;
}

fn abortReason(signal: TerminationSignal) u32 {
    return switch (signal) {
        .interrupted => |interruption| if (interruption == .timeout)
            wire.ABORT_TIMEOUT
        else
            wire.ABORT_USER_REQUEST,
        .callback_failure,
        .event_pump_failure,
        .event_consumer_notification_failure,
        .credential_update_failure,
        => wire.ABORT_USER_REQUEST,
    };
}

fn wakeUiLocked(self: *Session) void {
    if (self.ui_active) {
        self.ui_active = false;
        self.broadcast();
    }
}

/// Milliseconds on the boot clock, which Product's log clock also reads.
fn bootMilliseconds(io: std.Io) u64 {
    const nanoseconds = std.Io.Timestamp.now(io, .boot).nanoseconds;
    return std.math.cast(u64, @divFloor(nanoseconds, std.time.ns_per_ms)) orelse 0;
}

fn secureZero(bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
}

fn emptyOwnedBytes() wire.OwnedBytesV1 {
    return .{ .ptr = null, .len = 0 };
}

fn releaseOwned(api: sdk.Api, buffer: *wire.OwnedBytesV1) void {
    if (buffer.ptr != null or buffer.len != 0) api.bufferRelease()(buffer);
}

test {
    _ = session_surface;
    _ = session_shared_access;
    _ = image_generation;
    _ = generate_image;
    _ = multimodal;
    _ = session_wire;
    _ = session_control;
    _ = session_permission_facts;
    _ = session_model_error;
    _ = session_environment_fault;
    _ = session_saved_session;
    _ = session_handoff;
    _ = session_saved_change;
    _ = session_binding;
    _ = session_runtime;
    _ = session_prompt;
    _ = session_guidance;
}

test "a Core diagnostic is kept as whole characters within the Host capacity" {
    const Case = struct { capacity: usize, text: []const u8, kept: []const u8, truncated: bool };
    for ([_]Case{
        .{ .capacity = 8, .text = "", .kept = "", .truncated = false },
        .{ .capacity = 8, .text = "12345678", .kept = "12345678", .truncated = false },
        .{ .capacity = 8, .text = "123456789", .kept = "12345678", .truncated = true },
        .{ .capacity = 9, .text = "诊断字", .kept = "诊断字", .truncated = false },
        // The capacity ends inside the third character, then inside the first.
        .{ .capacity = 8, .text = "诊断字", .kept = "诊断", .truncated = true },
        .{ .capacity = 2, .text = "诊", .kept = "", .truncated = true },
        // Not UTF-8, a continuation byte alone, a character Core cut itself.
        .{ .capacity = 16, .text = "a\xA5b\x80", .kept = "a\u{FFFD}b\u{FFFD}", .truncated = false },
        .{ .capacity = 16, .text = "a\xE8\xAFb", .kept = "a\u{FFFD}\u{FFFD}b", .truncated = false },
        .{ .capacity = 16, .text = "a\xE8\xAF", .kept = "a\u{FFFD}\u{FFFD}", .truncated = false },
        // A surrogate is not a character either.
        .{ .capacity = 16, .text = "\xED\xA0\x80", .kept = "\u{FFFD}\u{FFFD}\u{FFFD}", .truncated = false },
        .{ .capacity = 4, .text = "ab\xA5", .kept = "ab", .truncated = true },
    }) |case| {
        var storage: [16]u8 = undefined;
        const kept = session_wire.copyAsUtf8(storage[0..case.capacity], case.text);
        try std.testing.expectEqualStrings(case.kept, storage[0..kept.len]);
        try std.testing.expectEqual(case.truncated, kept.truncated);
    }
}

test "an output receipt crosses only with the exact successful result of the call that held it" {
    // Exercise the matching boundary with only its allocator, mutex and lists.
    var runtime: Runtime = undefined;
    runtime.io = std.testing.io;
    runtime.allocator = std.testing.allocator;
    var session: Session = undefined;
    session.agent_runtime = &runtime;
    session.mutex = .init;
    session.vision_usage = .{};
    session.pending_outputs = .empty;
    session.pending_receipts = .empty;
    session.shown_outputs = .empty;
    session.next_pending_outputs = 0;
    const facts: output_receipt.Facts = .{ .size_bytes = 123, .sha256 = @splat(2), .kind = .image, .modified_ns = 7 };
    const image = try OutputReceipt.init(@splat(1), "generated-images/real.jpg", facts);
    const delivered = try OutputReceipt.init(@splat(3), "outputs/final.docx", .{ .size_bytes = 9, .sha256 = @splat(4), .kind = .file, .modified_ns = 8 });
    var buffer: [4096]u8 = undefined;
    const content = try generate_image.result(&buffer, .{ .saved = try image_generation.Receipt.init(image.pathView(), 123, .jpeg) }, .{});
    var event: sdk.DecodedCoreEvent = .{ .known = .{ .tool_result = .{ .id = "call", .name = generate_image.name, .input = "{}", .content = content, .is_error = false } } };
    try std.testing.expect((try session.matchOutputs(event)) == null);
    try session.holdOutputsLocked(generate_image.name, content, &.{image});
    // Another tool, an error or forged text never claims it.
    event.known.tool_result.name = "Read";
    try std.testing.expect((try session.matchOutputs(event)) == null);
    event.known.tool_result.name = generate_image.name;
    event.known.tool_result.is_error = true;
    try std.testing.expect((try session.matchOutputs(event)) == null);
    event.known.tool_result.is_error = false;
    event.known.tool_result.content = "{\"status\":\"saved\",\"path\":\"generated-images/forged.jpg\"}";
    try std.testing.expect((try session.matchOutputs(event)) == null);
    event.known.tool_result.content = content;
    const matched = (try session.matchOutputs(event)).?;
    defer std.testing.allocator.free(matched.receipts);
    try std.testing.expectEqual(@as(usize, 1), matched.receipts.len);
    try std.testing.expectEqualDeep(image, matched.receipts[0]);
    // Once matched, the same result claims nothing more.
    try std.testing.expect((try session.matchOutputs(event)) == null);

    // A second call on the same path: the latest receipt is what the Run shows.
    const again = try OutputReceipt.init(@splat(5), image.pathView(), .{ .size_bytes = 124, .sha256 = @splat(6), .kind = .image, .modified_ns = 9 });
    try session.holdOutputsLocked(present_files.name, "{\"later\":true}", &.{ again, delivered });
    try std.testing.expectEqual(@as(usize, 2), session.shown_outputs.items.len);
    try std.testing.expectEqualDeep(again, session.shown_outputs.items[0]);

    // The matched call whose event never reached the queue is the tail; the
    // call Core never recorded is not.
    var tail = session.takeTerminalReceiptsLocked();
    defer tail.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), tail.unsent.items.len);
    try std.testing.expectEqualDeep(image, tail.unsent.items[0]);
    try std.testing.expectEqual(@as(usize, 2), tail.shown.items.len);
    var empty = session.takeTerminalReceiptsLocked();
    try std.testing.expect(empty.isEmpty());
    try std.testing.expectEqual(@as(usize, 0), empty.shown.items.len);
    empty.deinit(std.testing.allocator);
    session.pending_outputs.deinit(std.testing.allocator);
    session.pending_receipts.deinit(std.testing.allocator);
    session.shown_outputs.deinit(std.testing.allocator);
}

test "an acknowledged call's receipts leave the tail" {
    var runtime: Runtime = undefined;
    runtime.io = std.testing.io;
    runtime.allocator = std.testing.allocator;
    var session: Session = undefined;
    session.agent_runtime = &runtime;
    session.mutex = .init;
    session.vision_usage = .{};
    session.pending_outputs = .empty;
    session.pending_receipts = .empty;
    session.shown_outputs = .empty;
    session.next_pending_outputs = 0;
    const first = try OutputReceipt.init(@splat(1), "a.docx", .{ .size_bytes = 1, .sha256 = @splat(1), .kind = .file, .modified_ns = 1 });
    const second = try OutputReceipt.init(@splat(2), "b.docx", .{ .size_bytes = 2, .sha256 = @splat(2), .kind = .file, .modified_ns = 2 });
    try session.holdOutputsLocked(present_files.name, "one", &.{first});
    try session.holdOutputsLocked(present_files.name, "two", &.{second});
    for ([_][]const u8{ "one", "two" }) |content| {
        const event: sdk.DecodedCoreEvent = .{ .known = .{ .tool_result = .{ .id = content, .name = present_files.name, .input = "{}", .content = content, .is_error = false } } };
        const matched = (try session.matchOutputs(event)).?;
        std.testing.allocator.free(matched.receipts);
        if (std.mem.eql(u8, content, "one")) session.acknowledgeOutputs(matched.serial);
    }
    var tail = session.takeTerminalReceiptsLocked();
    defer tail.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), tail.unsent.items.len);
    try std.testing.expectEqualDeep(second, tail.unsent.items[0]);
    session.pending_outputs.deinit(std.testing.allocator);
    session.pending_receipts.deinit(std.testing.allocator);
    session.shown_outputs.deinit(std.testing.allocator);
}
