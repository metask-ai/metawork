//! Live Product Task aggregate and its externally required storage leaves.

const builtin = @import("builtin");
const agent_session = @import("product_task_agent_session");
const runtime = @import("product_task_runtime");
const state = @import("product_task_state");
const policy = @import("product_task_policy");
const execution = @import("product_task_execution");
const attachment = @import("product_task_attachment");
const deletion = @import("product_task_deletion");
const view = @import("product_task_view");
const execution_binding = @import("product_task_execution_binding");

pub const Runtime = runtime.Runtime;
pub const SensitivePlace = runtime.Runtime.SensitivePlace;
pub const SharedDirectory = runtime.Runtime.SharedDirectory;
pub const sensitive_places = runtime.sensitive_places;
pub const HistoryInput = runtime.HistoryInput;
pub const SearchCursor = runtime.SearchCursor;
pub const search_query_bytes = runtime.search_query_bytes;
pub const search_result_limit = runtime.search_result_limit;
pub const search_snippet_bytes = runtime.search_snippet_bytes;
pub const writeSearchCursor = runtime.writeSearchCursor;
pub const CreateTaskInput = runtime.CreateTaskInput;
pub const SharedCreate = runtime.SharedCreate;
pub const UnmadeSession = runtime.UnmadeSession;
pub const SharedSessionPresence = runtime.SharedSessionPresence;
pub const newSharedSessionId = runtime.newSharedSessionId;
pub const PreparedCreate = runtime.PreparedCreate;
pub const ApprovalRequest = runtime.ApprovalRequest;
pub const CreateEntry = runtime.CreateEntry;
pub const CreateReport = runtime.CreateReport;
pub const scrubPreservedHistory = runtime.scrubPreservedHistory;
pub const HandoffLink = runtime.HandoffLink;
pub const PreparedModelIntent = runtime.PreparedModelIntent;
pub const ModelIntentError = runtime.ModelIntentError;
pub const PreparedRun = runtime.PreparedRun;
pub const PreparedCompact = runtime.PreparedCompact;
pub const PreparedUiResponse = runtime.PreparedUiResponse;
pub const PreparedPermissionReview = runtime.PreparedPermissionReview;
pub const PreparedAutomaticTitle = runtime.PreparedAutomaticTitle;
pub const GeneratedAutomaticTitle = runtime.GeneratedAutomaticTitle;
pub const generateAutomaticTitle = runtime.generateAutomaticTitle;
pub const PreparedSharedChange = runtime.PreparedSharedChange;
pub const SharedChangeSettled = runtime.SharedChangeSettled;
pub const SharedTold = runtime.SharedTold;
pub const PermissionReviewIdentity = runtime.PermissionReviewIdentity;
pub const PermissionReviewEffects = runtime.PermissionReviewEffects;
pub const PermissionReviewOutcome = runtime.PermissionReviewOutcome;
pub const TerminalSummary = runtime.TerminalSummary;
pub const PlanDue = runtime.PlanDue;
pub const RunInput = runtime.RunInput;
pub const quote = state.quote;
pub const SkillReference = runtime.SkillReference;
pub const selectSkillInput = runtime.selectSkillInput;
pub const selectSkillReference = runtime.selectSkillReference;
pub const compileSkillInput = runtime.compileSkillInput;
pub const Submission = runtime.Submission;
pub const InputSubmission = runtime.InputSubmission;
pub const InputAction = runtime.InputAction;

/// What a Task mutation affects, declared once in Task policy and read by
/// every executor instead of being decided again at each call site.
pub const TaskMutation = policy.TaskMutation;
pub const MutationImpact = policy.MutationImpact;
pub const mutationImpact = policy.mutationImpact;

pub const OwnedImageExecution = state.OwnedImageExecution;
pub const OwnedMediaJobExecution = state.OwnedMediaJobExecution;
pub const MediaJobNote = state.MediaJobNote;
pub const MediaJobDue = runtime.media_jobs.Due;
pub const MediaJobCursor = runtime.media_jobs.Cursor;
pub const MediaCredentialGeneration = state.MediaCredentialGeneration;
pub const MediaCredentials = state.MediaCredentials;
/// Why Product stops a Run or a compaction.
pub const PendingInterruption = state.PendingInterruption;
pub const OwnedFileReaders = state.OwnedFileReaders;
pub const FileReaderPreparation = runtime.FileReaderPreparation;
pub const OwnedFileDelivery = state.OwnedFileDelivery;
pub const MemoryPreparation = state.MemoryPreparation;
pub const MemoryProject = state.MemoryProject;
pub const MemoryUse = state.MemoryUse;
pub const OutputKind = state.OutputKind;
pub const RunError = runtime.RunError;
pub const EditError = runtime.EditError;
pub const EventRejection = state.EventRejection;
pub const MultimodalAttachment = runtime.MultimodalAttachment;
pub const AttachmentMedia = runtime.AttachmentMedia;
pub const attachment_media_name_bytes = runtime.attachment_media_name_bytes;
pub const attachment_media_max_thumbnail_bytes = runtime.attachment_media_max_thumbnail_bytes;
pub const attachment_media_max_thumbnail_side = runtime.attachment_media_max_thumbnail_side;
pub const PermissionChoice = runtime.PermissionChoice;
pub const UiResponse = runtime.UiResponse;
pub const FailureRecord = runtime.FailureRecord;
pub const FileReference = runtime.FileReference;
pub const OutputFileReference = runtime.OutputFileReference;
pub const OutputRegistrationReference = runtime.OutputRegistrationReference;
pub const FileChangeDiffAdmission = runtime.FileChangeDiffAdmission;
pub const ProjectionAuthorityQuery = runtime.ProjectionAuthorityQuery;
pub const ProjectionAuthority = runtime.ProjectionAuthority;
pub const ProjectionEffects = runtime.ProjectionEffects;
pub const ProcessPage = runtime.ProcessPage;
pub const ProcessPageState = runtime.ProcessPageState;
pub const FileChangeCursor = runtime.FileChangeCursor;
pub const FileChangesPage = runtime.FileChangesPage;
pub const RestoreOrigin = runtime.RestoreOrigin;
pub const RecoveryWorkspaceTrust = runtime.RecoveryWorkspaceTrust;
pub const ProjectedText = runtime.ProjectedText;
pub const TextProjection = runtime.TextProjection;
pub const DurableCommit = runtime.DurableCommit;
pub const CheckpointCommit = runtime.CheckpointCommit;
pub const CheckpointEffects = runtime.CheckpointEffects;
pub const OperationEffects = runtime.OperationEffects;
pub const OfficeAnswer = runtime.OfficeAnswer;
pub const OfficeAnswerResult = runtime.OfficeAnswerResult;
pub const OfficeFacts = runtime.office_request.Facts;
pub const WorkspaceOrderEffect = runtime.WorkspaceOrderEffect;
pub const RunClock = runtime.RunClock;
pub const RunTrace = runtime.RunTrace;
pub const CloseThreads = runtime.CloseThreads;
pub const CloseWork = runtime.CloseWork;
pub const RunNotification = runtime.RunNotification;
pub const RunNotificationKind = runtime.RunNotificationKind;
pub const RunNotifier = runtime.RunNotifier;
pub const EventDrainStatus = runtime.EventDrainStatus;
pub const EventEffects = runtime.EventEffects;
pub const ReleaseEffects = runtime.ReleaseEffects;
pub const RestoreCapabilities = runtime.RestoreCapabilities;
pub const ModelIntentAuthority = runtime.ModelIntentAuthority;
pub const LifecycleEffects = runtime.LifecycleEffects;

/// The Task protocol (docs/product-architecture.md §1.1): the
/// needs Task returns, the facts Control hands back, and the leaf
/// capabilities Task is lent for a `step` or a `settle`.
pub const protocol = runtime.protocol;
pub const Leaves = runtime.Leaves;
pub const CommandResult = runtime.CommandResult;
pub const RedactionEffects = runtime.RedactionEffects;
pub const RunAcceptanceEffect = runtime.RunAcceptanceEffect;

pub const Protocol = state.Protocol;
pub const PermissionProfile = state.PermissionProfile;
pub const ExecutionLoss = state.ExecutionLoss;
pub const ApprovalMode = state.ApprovalMode;
pub const approval_capacity = runtime.approval_job.max_operations;
pub const ApprovalExecutor = runtime.ExecutorPort;
pub const ApprovalNotifier = @FieldType(runtime.WorkerResources, "notifier");
pub const ApprovalFailureReason = state.ApprovalFailureReason;
pub const PermissionInteraction = state.PermissionInteraction;
pub const McpAuthority = attachment.McpAuthority;
pub const RunOutcome = state.RunOutcome;
pub const RunCause = state.RunCause;
pub const FileReferencePosition = state.FileReferencePositionView;
pub const FileReferenceRange = state.FileReferenceRangeView;
pub const ProjectionError = view.Error;
pub const max_permission_presentation_bytes = view.max_permission_presentation_bytes;
pub const max_shared_path_bytes = view.max_shared_path_bytes;
pub const ProjectionText = view.TextProjection;
pub const FileOpenKind = view.FileOpenKind;
pub const FileOpen = view.FileOpen;
pub const RootKind = view.RootKind;
pub const ToolProjection = view.ToolProjection;
pub const writeInput = view.writeInput;
pub const writeSendInputResult = view.writeSendInputResult;
pub const writeInputAcceptance = view.writeInputAcceptance;
pub const ModelSelectionAvailability = view.ModelSelectionAvailability;
/// The states of a shared conversation, its events and its actions: pure
/// values Control sends to `Runtime.stepSharing` and carries out.
pub const sharing = @import("product_task_sharing");
pub const holding = runtime.holding;
pub const history = @import("product_task_persistence");
pub const checkpoint_store = @import("product_task_checkpoint_store");
pub const SessionId = runtime.SessionId;
pub const parseSessionId = runtime.parseSessionId;
pub const file_change_store = @import("product_task_file_change_store");

/// Test-only lifecycle seam. Production consumers cannot obtain Task's
/// Session Binding implementation through the Product root.
pub const testing = if (builtin.is_test) struct {
    pub const findTask = Runtime.testing.findTask;
    pub const findTaskConst = Runtime.testing.findTaskConst;
    pub const slots = Runtime.testing.slots;
    pub const fillUiRecord = Runtime.testing.fillUiRecord;
    pub const SessionBinding = agent_session.Binding;
    pub const SessionBindingState = agent_session.BindingState;
    pub const agent_session_module = agent_session;
    pub const state_module = state;
    pub const policy_module = policy;
    pub const execution_module = execution;
    pub const execution_binding_module = execution_binding;
    pub const attachment_module = attachment;
    pub const deletion_module = deletion;
    pub const view_module = view;
    pub const recovery_runtime_module = runtime.recovery_runtime;
} else struct {};

pub const SendInputResult = runtime.SendInputResult;
pub const InputAcceptance = state.InputAcceptance;
