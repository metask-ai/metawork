//! The Agent's contract surface: declarations, limits and codecs that cross
//! the Product boundary, with no path to the AgentCore ABI entry point.
//!
//! Everything reachable from here is pure data or a pure codec. None of it
//! calls `metask_agentcore_get_api`, so no compilation that stops at this
//! module needs the AgentCore static archive on its link line. The Session and
//! Runtime implementations that do reach the entry point live in
//! `agent_session` and import this module; a value decoded here therefore
//! keeps one type across both sides of that split.
//!
//! The file namespaces below exist so the implementation can keep naming these
//! declarations exactly as it did when they were its own files. Product-facing
//! flat re-exports stay in `src/agent.zig`.

const std = @import("std");
pub const control = @import("session/control.zig");
pub const surface = @import("session/surface.zig");
pub const port = @import("session/port.zig");
pub const wire = @import("session/wire.zig");
pub const multimodal = @import("session/multimodal.zig");
pub const model_error = @import("session/model_error.zig");
pub const environment_fault = @import("session/environment_fault.zig");
pub const saved_session = @import("session/saved_session.zig");
pub const saved_change = @import("session/saved_change.zig");
pub const handoff = @import("session/handoff.zig");
pub const shared_access = @import("session/shared_access.zig");
pub const capabilities = @import("capabilities.zig");
pub const image_generation = @import("image_generation.zig");
pub const generate_image = @import("generate_image.zig");
pub const read_office = @import("read_office.zig");
pub const load_python_runtime = @import("load_python_runtime.zig");
pub const view_image = @import("view_image.zig");
pub const media_job = @import("media_job.zig");
pub const generate_video = @import("generate_video.zig");
pub const generate_audio = @import("generate_audio.zig");
pub const mcp_manage = @import("mcp_manage.zig");
pub const scheduled_tasks = @import("scheduled_tasks.zig");
pub const separate_task = @import("separate_task.zig");
pub const manage_memory = @import("manage_memory.zig");
pub const search_knowledge = @import("search_knowledge.zig");

// Namespaces the implementation keeps naming as its own files.
const catalog = @import("agent_catalog");
const mcp_catalog = @import("agent_mcp_catalog");
const mcp_runtime = @import("agent_mcp_runtime");
const checkpoint = @import("agent_checkpoint");
const checkpoint_restore = @import("agent_checkpoint_restore");
const delivery = @import("agent_present_files");
const outputs = @import("agent_output_receipt");
const event_pump = @import("event_pump");
const model_binding = @import("agent_model_binding");
const image_http = @import("agent_http_transport");
const sdk = @import("metask_agentcore");
const core_identity = @import("agentcore_identity");
const agent_protocol = @import("agent_protocol");
const completion = @import("agent_completion");
const mcp_connector = @import("agent_mcp_connector");
const mcp_stdio = @import("agent_mcp_stdio");
const mcp_http = @import("agent_mcp_http");
const provider_probe = @import("agent_provider_probe");

// The ports. Everything that retains a live Runtime or Session crosses as one
// of these; `port.zig` states why.
pub const RuntimePort = port.RuntimePort;
pub const SessionPort = port.SessionPort;
pub const RunPort = port.RunPort;
pub const RunControl = port.RunControl;
pub const PermissionVerification = control.PermissionVerification;
pub const RunControlLease = port.RunControlLease;
pub const SessionRoute = port.SessionRoute;
pub const SessionRestoreRoute = port.SessionRestoreRoute;
pub const BeginRunOutcome = port.BeginRunOutcome;
pub const SessionRestoreInputs = port.SessionRestoreInputs;
pub const SkillRestoreInputs = port.SkillRestoreInputs;
pub const SkillRestoreBorrow = port.SkillRestoreBorrow;

// The declarations the Product names, each from the file that owns it.
pub const BeginRunFailure = surface.BeginRunFailure;
pub const CatalogAcquisition = catalog.Acquisition;
pub const CatalogHealth = catalog.Health;
pub const CatalogIssue = catalog.Issue;
pub const CatalogIssueCode = catalog.IssueCode;
pub const CatalogIssueKind = catalog.IssueKind;
pub const CatalogLease = catalog.Lease;
pub const CatalogProjection = catalog.Projection;
pub const CatalogQuery = catalog.Query;
pub const CatalogQueryTarget = catalog.QueryTarget;
pub const CatalogResourceReason = catalog.ResourceReason;
pub const CatalogSkill = catalog.Skill;
pub const CatalogSource = catalog.Source;
pub const CatalogSourceLifetime = catalog.SourceLifetime;
pub const CatalogSourceScope = catalog.SourceScope;
pub const CheckpointFailure = checkpoint.Failure;
pub const CheckpointLimits = checkpoint.Limits;
pub const CheckpointOutcome = checkpoint.Outcome;
pub const CheckpointRestoreReport = checkpoint_restore.Report;
pub const CheckpointSink = checkpoint.Sink;
pub const CheckpointSinkWriteResult = checkpoint.SinkWriteResult;
pub const CheckpointSourceReadResult = checkpoint_restore.SourceReadResult;
pub const CheckpointSuccess = checkpoint.Success;
pub const CloseOutcome = surface.CloseOutcome;
pub const CompactTerminalResult = control.CompactTerminalResult;
pub const Completion = completion.Completion;
pub const large_copy_bytes = checkpoint.large_copy_bytes;
/// One auxiliary call on top of Completion, shared by its consumers.
pub const auxiliary = completion.auxiliary;
pub const CompletionCancellation = completion.Cancellation;
pub const CompletionMessage = completion.Message;
pub const CompletionTransport = completion.Transport;
pub const CompletionHttpRequest = completion.HttpRequest;
pub const CompletionTransportError = completion.TransportError;
pub const CompletionTransportResponse = completion.TransportResponse;
pub const ContextUsage = checkpoint.ContextUsage;
pub const ConversationBounds = surface.ConversationBounds;
pub const CoreEventKind = control.CoreEventKind;
pub const Error = surface.Error;
pub const ExternalInterruption = control.ExternalInterruption;
pub const FileDeliveryInput = delivery.Input;
pub const FileDeliveryInspection = delivery.Inspection;
pub const FileDeliveryFailure = delivery.Failure;
pub const OutputReceipt = outputs.OutputReceipt;
pub const OutputKind = outputs.Kind;
pub const validateOutputPath = outputs.validatePath;
pub const ImageGenerationCredentialReader = image_generation.CredentialReader;
pub const ImageGenerationOutput = image_generation.Output;
pub const ImageGenerationReceipt = image_generation.Receipt;
pub const ImageGenerationRunInput = surface.ImageGenerationRunInput;
pub const InputCounts = control.InputCounts;
pub const InputPart = multimodal.InputPart;
pub const InstructionDocument = surface.InstructionDocument;
pub const Instructions = surface.Instructions;
pub const InstructionsApplied = surface.InstructionsApplied;
pub const ReasoningEffort = surface.ReasoningEffort;
pub const max_instruction_path_bytes = surface.max_instruction_path_bytes;
pub const max_instruction_text_bytes = surface.max_instruction_text_bytes;
pub const validateInstructions = surface.validateInstructions;
pub const validInstructionPath = surface.validInstructionPath;
/// The MCP owners the execution link stands in for across a process
/// boundary, named here so the link, which imports only this module, reaches
/// them without the AgentCore archive.
pub const mcp = struct {
    pub const catalog = mcp_catalog;
    pub const runtime = mcp_runtime;
    pub const connector = mcp_connector;
};
/// The HTTP transport a media tool performs its requests through.
pub const http_transport = image_http;
pub const McpActivation = mcp_catalog.Activation;
pub const McpActivationOutcome = surface.McpActivationOutcome;
pub const McpActivationTool = mcp_catalog.ActivationTool;
pub const McpActivationUnavailableReason = surface.McpActivationUnavailableReason;
pub const McpCatalogServer = mcp_catalog.Server;
pub const McpConfigurationApplyOutcome = surface.McpConfigurationApplyOutcome;
pub const McpManageInput = mcp_manage.Input;
pub const McpManageSubmission = mcp_manage.Submission;
pub const McpManageAnswer = mcp_manage.Answer;
pub const McpManageRunIdentity = mcp_manage.RunIdentity;
pub const ScheduledTasksInput = scheduled_tasks.Input;
pub const ManageMemoryInput = manage_memory.Input;
pub const McpRuntimeInput = mcp_runtime.Input;
pub const McpSelection = mcp_catalog.Selection;
pub const McpServerAllowlist = mcp_catalog.ServerAllowlist;
/// The generations the gateway runs as jobs: GenerateVideo's and
/// GenerateAudio's.
pub const MediaJobInput = media_job.Input;
pub const MediaJobOutput = media_job.Output;
pub const MediaJobOutcome = media_job.Outcome;
pub const MediaJobReceipt = media_job.Receipt;
pub const MediaJobKind = media_job.Kind;
pub const MediaJobId = media_job.Id;
pub const MediaJobFailure = media_job.Failure;
pub const MediaJobLook = media_job.Look;
pub const MediaJobLeft = media_job.Left;
pub const mediaJobLeftToHost = media_job.leftToHost;
pub const MediaJobEvidence = media_job.Evidence;
pub const submittedMediaJob = media_job.submitted;
pub const fetchMediaJob = media_job.fetch;
pub const max_media_job_file_bytes = media_job.max_file_bytes;
pub const ModelBinding = model_binding.ModelBinding;
pub const ModelDeclaration = model_binding.ModelDeclaration;
pub const ModelError = control.ModelError;
pub const EnvironmentFault = control.EnvironmentFault;
pub const OwnedCoreEvent = event_pump.OwnedCoreEvent;
pub const PendingUiRequest = surface.PendingUiRequest;
pub const PermissionFacts = surface.PermissionFacts;
pub const permission_facts = surface.permission_facts;
pub const PermissionCallbackOutcome = sdk.protocol.PermissionCallbackOutcome;
pub const PermissionChoice = sdk.protocol.PermissionChoice;
pub const PermissionDecision = sdk.protocol.PermissionDecision;
pub const PermissionDecisionSource = sdk.protocol.PermissionDecisionSource;
pub const PermissionMode = control.PermissionMode;
pub const PermissionModeUpdate = surface.PermissionModeUpdate;
pub const PermissionProvenance = sdk.protocol.PermissionProvenance;
pub const PermissionRequest = sdk.PermissionRequest;
pub const PermissionToolNamespace = sdk.protocol.PermissionToolNamespace;
pub const Protocol = agent_protocol.Protocol;
pub const RewindOutcome = surface.RewindOutcome;
pub const RewindSaved = surface.RewindSaved;
pub const RewindRefusal = surface.RewindRefusal;
pub const RunInput = surface.RunInput;
pub const RecoveryInput = surface.RecoveryInput;
pub const recovery_note_label = surface.recovery_note_label;
pub const max_recovery_note_bytes = surface.max_recovery_note_bytes;
pub const validateRecoveryNote = surface.validateRecoveryNote;
pub const containsReservedTag = surface.containsReservedTag;
pub const reservedTagLen = surface.reservedTagLen;
pub const SelectedSkill = surface.SelectedSkill;
pub const RunStatePhase = sdk.protocol.RunStatePhase;
pub const SessionDisposition = control.SessionDisposition;
pub const SessionOpenOptions = surface.SessionOpenOptions;
pub const SavedSession = surface.SavedSession;
pub const SyncConfirmation = surface.SyncConfirmation;
pub const SavedTurns = surface.SavedTurns;
pub const SessionRestoreOptions = surface.SessionRestoreOptions;
pub const SessionState = control.SessionState;
pub const ShellPolicy = control.ShellPolicy;
pub const SkillPolicyInput = surface.SkillPolicyInput;
pub const Status = sdk.Status;
pub const StopReason = sdk.StopReason;
pub const TerminalReceipts = control.TerminalReceipts;
pub const TerminalResult = control.TerminalResult;
pub const BackgroundCommands = control.BackgroundCommands;
pub const TerminationSignal = control.TerminationSignal;
pub const TerminationRequestResult = control.TerminationRequestResult;
pub const core_manifest_sha256 = core_identity.manifest_sha256;
pub const decodeCoreEvent = wire.decodeCoreEvent;
pub const decodePermissionRequest = wire.decodePermissionRequest;
pub const image_generation_limits = image_generation.production_limits;
/// The most outputs one Run can have: the distinct files presented or added
/// by the user, and what the generation tools save besides.
pub const max_outputs_per_run = outputs.max_shown_per_run + outputs.max_generated_per_run;
pub const max_shown_outputs_per_run = outputs.max_shown_per_run;
pub const max_generated_outputs_per_run = outputs.max_generated_per_run;

/// Whether a successful result of this Host tool may carry output receipts:
/// the tool shows files or saves new ones.
pub fn outputTool(name: []const u8) bool {
    return generationTool(name) or std.mem.eql(u8, name, delivery.name);
}

/// Whether this Host tool saves a new file: its file reference names what it
/// saved.
pub fn generationTool(name: []const u8) bool {
    return std.mem.eql(u8, name, generate_image.name) or std.mem.eql(u8, name, generate_video.name) or
        std.mem.eql(u8, name, generate_audio.name);
}
pub const max_submitted_input_bytes = surface.max_submitted_input_bytes;
pub const max_submitted_inputs = surface.max_submitted_inputs;
pub const multimodal_input_limits = multimodal.input_limits;
pub const parseMcpManage = mcp_manage.parse;
pub const toolRouteDigest = control.toolRouteDigest;
pub const tool_route_digest_bytes = control.tool_route_digest_bytes;
pub const hostToolPermissionContext = capabilities.hostToolPermissionContext;

test {
    _ = control;
    _ = surface;
    _ = port;
    _ = wire;
    _ = multimodal;
    _ = model_error;
    _ = saved_session;
    _ = handoff;
    _ = shared_access;
    _ = capabilities;
    _ = image_generation;
    _ = generate_image;
    _ = media_job;
    _ = generate_video;
    _ = generate_audio;
    _ = mcp_manage;
    _ = scheduled_tasks;
    _ = separate_task;
    _ = manage_memory;
    _ = read_office;
    _ = load_python_runtime;
    _ = search_knowledge;
}
