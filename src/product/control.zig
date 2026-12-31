//! Product Control orchestration and durable projection surface.

const runtime_impl = @import("product_control_runtime");
const product_workspace = @import("metawork_product_workspace");
const product_attachment = @import("metawork_product_attachment");

pub const Error = runtime_impl.Error;
pub const Limits = runtime_impl.Limits;
/// The one bound on a checkpoint's size, which the execution link also has to carry.
pub const durable_budget = runtime_impl.durable_budget;
pub const checkpoint_export_limits = runtime_impl.checkpoint_export_limits;
pub const Protocol = runtime_impl.Protocol;
pub const PermissionProfile = runtime_impl.PermissionProfile;
/// Why an execution process that took Runs with it went (#701).
pub const ExecutionLoss = runtime_impl.ExecutionLoss;
pub const ExecutionAvailability = runtime_impl.ExecutionAvailability;
pub const ExecutionStatus = runtime_impl.ExecutionStatus;
pub const ExecutionRestart = runtime_impl.ExecutionRestart;
pub const ExecutionStatusPort = runtime_impl.ExecutionStatusPort;
pub const ApprovalMode = runtime_impl.ApprovalMode;
pub const PermissionInteraction = runtime_impl.PermissionInteraction;
pub const permission_profiles_available = runtime_impl.permission_profiles_available;
pub const TaskPermissionRequest = runtime_impl.TaskPermissionRequest;
pub const ExecutionIdentity = runtime_impl.ExecutionIdentity;
pub const TaskWorkspaceTrust = runtime_impl.TaskWorkspaceTrust;
pub const TaskCreateInput = runtime_impl.TaskCreateInput;
pub const TaskMcpAuthority = runtime_impl.TaskMcpAuthority;
pub const HandoffSource = runtime_impl.HandoffSource;
pub const DraftsPort = runtime_impl.DraftsPort;
pub const DraftsLive = runtime_impl.DraftsLive;
pub const CleanupPort = runtime_impl.CleanupPort;
pub const SharingPort = runtime_impl.SharingPort;
pub const NewTasksNotShared = runtime_impl.NewTasksNotShared;
pub const SharedFolder = runtime_impl.SharedFolder;
pub const UnmadeSession = runtime_impl.UnmadeSession;
pub const SharedSessionPresence = runtime_impl.SharedSessionPresence;
pub const CleanupKeeps = runtime_impl.CleanupKeeps;
pub const HandoffAction = runtime_impl.HandoffAction;
pub const TaskWorkspaceRequest = runtime_impl.TaskWorkspaceRequest;
pub const instructions_file = runtime_impl.instructions_file;
pub const memory = runtime_impl.memory;
pub const TaskRunInput = runtime_impl.TaskRunInput;
pub const quote = runtime_impl.quote;
pub const AttachmentArchiveTool = product_attachment.ArchiveTool;
pub const AttachmentFormat = product_attachment.Format;
pub const AttachmentCandidate = product_attachment.Candidate;
pub const AttachmentDescriptor = product_attachment.Descriptor;
pub const AttachmentReceiveFile = product_attachment.ReceiveFile;
pub const TaskModelSelectionInput = runtime_impl.TaskModelSelectionInput;
pub const ModelChoice = runtime_impl.Runtime.ModelChoice;
pub const NewTaskModelSelectionInput = runtime_impl.NewTaskModelSelectionInput;
pub const NewTaskAdmissionView = runtime_impl.NewTaskAdmissionView;
pub const WorkspaceKind = runtime_impl.WorkspaceKind;
pub const WorkspaceProjection = runtime_impl.WorkspaceProjection;
pub const ScheduledTaskRecurrence = runtime_impl.ScheduledTaskRecurrence;
pub const ScheduledTaskLocalRecurrence = runtime_impl.ScheduledTaskLocalRecurrence;
pub const scheduledTaskCalendarDayMask = runtime_impl.scheduledTaskCalendarDayMask;
pub const ScheduledTaskTimeZone = runtime_impl.ScheduledTaskTimeZone;
pub const ScheduledTaskCalendarFrequency = runtime_impl.ScheduledTaskCalendarFrequency;
pub const ScheduledTaskBindingInput = runtime_impl.ScheduledTaskBindingInput;
pub const ScheduledTaskDefinitionInput = runtime_impl.ScheduledTaskDefinitionInput;
pub const ScheduledTaskEffort = runtime_impl.ScheduledTaskEffort;
pub const AppDirectories = runtime_impl.AppDirectories;
pub const SensitivePlace = runtime_impl.SensitivePlace;
pub const SharedDirectory = runtime_impl.SharedDirectory;
pub const sensitive_places = runtime_impl.sensitive_places;
pub const AutomaticWorkspaceRoot = product_workspace.AutomaticRoot;
pub const AutomaticWorkspaceRootConfigurationFileStore = product_workspace.AutomaticRootConfigurationFileStore;
pub const AutomaticWorkspaceRootConfigurationHealth = product_workspace.AutomaticRootConfigurationHealth;
pub const AutomaticWorkspaceRootConfigurationMode = product_workspace.AutomaticRootConfigurationMode;
pub const AutomaticWorkspaceRootConfigurationView = runtime_impl.AutomaticWorkspaceRootConfigurationView;
pub const CatalogAvailability = runtime_impl.CatalogAvailability;
pub const SkillProjection = runtime_impl.SkillProjection;
pub const CatalogIssueProjection = runtime_impl.CatalogIssueProjection;
pub const CatalogProjection = runtime_impl.CatalogProjection;
pub const SkillImportPreparation = runtime_impl.SkillImportPreparation;
pub const SkillImportTarget = runtime_impl.SkillImportTarget;
pub const SkillImportEffect = runtime_impl.SkillImportEffect;
pub const SkillImportSourceKind = runtime_impl.SkillImportSourceKind;
/// The reason a refused Task command answers on the wire, as Product
/// Control decides it; null when the command fails with the error instead.
pub fn taskCreateRejection(err: anyerror) ?[]const u8 {
    return if (runtime_impl.taskCreateReason(err)) |reason| @tagName(reason) else null;
}
pub fn taskRunRejection(err: anyerror) ?[]const u8 {
    return if (runtime_impl.taskRunReason(err)) |reason| @tagName(reason) else null;
}
pub fn taskApprovalModeRejection(err: anyerror) ?[]const u8 {
    return if (runtime_impl.taskApprovalModeReason(err)) |reason| @tagName(reason) else null;
}
pub fn taskModelSelectionRejection(err: anyerror) ?[]const u8 {
    return if (runtime_impl.taskModelSelectionReason(err)) |reason| @tagName(reason) else null;
}
pub fn taskCompactRejection(err: anyerror) ?[]const u8 {
    return if (runtime_impl.taskCompactReason(err)) |reason| @tagName(reason) else null;
}
pub fn taskRestoreRejection(err: anyerror) ?[]const u8 {
    return if (runtime_impl.taskRestoreReason(err)) |reason| @tagName(reason) else null;
}
pub const skillImportReason = runtime_impl.skillImportReason;
pub const skillMutationReason = runtime_impl.skillMutationReason;
pub const skillDetailReason = runtime_impl.skillDetailReason;
pub const skillMutationMayHaveCommitted = runtime_impl.skillMutationMayHaveCommitted;
pub const PermissionChoice = runtime_impl.PermissionChoice;
pub const UiResponse = runtime_impl.UiResponse;
pub const Configuration = runtime_impl.Configuration;
pub const CloseWork = runtime_impl.CloseWork;
pub const Runtime = runtime_impl.Runtime;
pub const ViewRequest = runtime_impl.ViewRequest;
pub const projection_step_bytes = runtime_impl.projection_step_bytes;
pub const ViewReceiptQuery = runtime_impl.ViewReceiptQuery;
pub const TestSupport = runtime_impl.TestSupport;
pub const ChangeNotifier = runtime_impl.ChangeNotifier;
pub const FileAction = runtime_impl.FileAction;
pub const FileDescription = runtime_impl.FileDescription;
pub const NativeDialog = runtime_impl.NativeDialog;
pub const McpApproval = runtime_impl.McpApproval;
pub const McpHostOutcome = runtime_impl.McpHostOutcome;
pub const FileSavePort = runtime_impl.FileSavePort;
pub const FileSaveInput = runtime_impl.FileSaveInput;
pub const PageBounds = runtime_impl.PageBounds;
pub const FileActionCancel = runtime_impl.FileActionCancel;
pub const FileActionState = runtime_impl.FileActionState;
pub const FileActionResult = runtime_impl.FileActionResult;
pub const FileActionSink = runtime_impl.FileActionSink;
pub const FilePreviewState = runtime_impl.FilePreviewState;
pub const FileTarget = runtime_impl.FileTarget;
pub const max_file_target_path_bytes = runtime_impl.max_file_target_path_bytes;
pub const ProcessPage = runtime_impl.ProcessPage;
pub const ProcessPageState = runtime_impl.ProcessPageState;
pub const FileChangeCursor = runtime_impl.FileChangeCursor;
pub const FileChangesPage = runtime_impl.FileChangesPage;
pub const tool_page_source_bytes = runtime_impl.tool_page_source_bytes;
pub const FilePreviewResult = runtime_impl.FilePreviewResult;
pub const FilePreviewMedia = runtime_impl.FilePreviewMedia;
pub const max_file_preview_media = runtime_impl.max_file_preview_media;
pub const FilePreviewCopies = runtime_impl.FilePreviewCopies;
pub const FilePreviewCopy = runtime_impl.FilePreviewCopy;
pub const DirectoryEntry = runtime_impl.DirectoryEntry;
pub const FilePreviewSink = runtime_impl.FilePreviewSink;
pub const MediaKind = runtime_impl.MediaKind;
pub const MediaTier = runtime_impl.MediaTier;
pub const MediaThumbnail = runtime_impl.MediaThumbnail;
pub const MediaThumbnailResult = runtime_impl.MediaThumbnailResult;
pub const MediaTarget = runtime_impl.MediaTarget;
pub const MessageAttachment = runtime_impl.MessageAttachment;
pub const max_media_index = runtime_impl.max_media_index;
pub const max_attachment_batch_files = product_attachment.max_files_per_message;
pub const attachment_record_capacity = product_attachment.record_capacity;
pub const AttachmentFileStore = runtime_impl.AttachmentFileStore;
pub const AttachmentImagePreparation = runtime_impl.AttachmentImagePreparation;
pub const max_attachment_preview_pixels = runtime_impl.max_attachment_preview_pixels;
pub const max_attachment_preview_bytes = runtime_impl.max_attachment_preview_bytes;
pub const max_attachment_thumbnail_bytes = runtime_impl.max_attachment_thumbnail_bytes;
pub const max_attachment_thumbnail_side = runtime_impl.max_attachment_thumbnail_side;
pub const attachmentThumbnailPixelBudget = runtime_impl.attachmentThumbnailPixelBudget;
pub const AttachmentAcceptance = runtime_impl.AttachmentAcceptance;
pub const AttachmentStagingRejection = runtime_impl.AttachmentStagingRejection;
pub const AttachmentStagingResult = runtime_impl.AttachmentStagingResult;
pub const AttachmentStagingSink = runtime_impl.AttachmentStagingSink;
pub const FileChangeDiffReason = runtime_impl.FileChangeDiffReason;
pub const FileChangeDiffResult = runtime_impl.FileChangeDiffResult;
pub const FileChangeDiffSink = runtime_impl.FileChangeDiffSink;
pub const FileChangeDiffAdmission = runtime_impl.FileChangeDiffAdmission;
pub const ScheduleTimer = runtime_impl.ScheduleTimer;
pub const SystemTimeZone = runtime_impl.SystemTimeZone;
pub const UnattendedWaitTimer = runtime_impl.UnattendedWaitTimer;
pub const SchedulePersistence = runtime_impl.SchedulePersistence;
pub const SchedulePersistenceCommit = runtime_impl.SchedulePersistenceCommit;
pub const SchedulePersistenceObservation = runtime_impl.SchedulePersistenceObservation;
pub const SchedulePersistenceHealth = runtime_impl.SchedulePersistenceHealth;
pub const PersistenceRecoveryOutcome = runtime_impl.PersistenceRecoveryOutcome;
pub const ScheduleNotification = runtime_impl.ScheduleNotification;
pub const ScheduleNotificationKind = runtime_impl.ScheduleNotificationKind;
pub const ScheduleNotifier = runtime_impl.ScheduleNotifier;
pub const RunNotification = runtime_impl.RunNotification;
pub const RunNotificationKind = runtime_impl.RunNotificationKind;
pub const RunNotifier = runtime_impl.RunNotifier;
pub const SkillManagementHealth = runtime_impl.SkillManagementHealth;
pub const SkillEnablementHealth = runtime_impl.SkillEnablementHealth;
pub const SkillEnablementScope = runtime_impl.SkillEnablementScope;
pub const SkillEnablementState = runtime_impl.SkillEnablementState;
pub const SkillEnablementMutation = runtime_impl.SkillEnablementMutation;
pub const SkillMutationResult = runtime_impl.SkillMutationResult;
pub const SkillExportResult = runtime_impl.SkillExportResult;
pub const TransportFailureStage = runtime_impl.TransportFailureStage;
pub const TransportFailureReport = runtime_impl.TransportFailureReport;
pub const TransportFailureDecision = runtime_impl.TransportFailureDecision;
pub const decideTransportFailure = runtime_impl.decideTransportFailure;

pub const SendInputResult = runtime_impl.SendInputResult;
pub const RecoveryRequest = runtime_impl.RecoveryRequest;
pub const InputTarget = runtime_impl.InputTarget;

const history_impl = @import("product_control_history_schema");
pub const HistoryRepository = history_impl.repository.Repository;
pub const PreparedHistoryCommit = history_impl.repository.Prepared;
pub const history_migrations = history_impl.migrations;
pub const loadHistory = history_impl.codec.loadPreserving;
pub const loadHistoryRelocations = history_impl.codec.loadRelocations;
pub const redactHistory = history_impl.repository.redact;
pub const HistoryRelocation = history_impl.codec.wire.relocation.Relocation;
pub const HistoryRelocated = history_impl.codec.wire.relocation.Relocated;
pub const persistenceLimits = runtime_impl.persistenceLimits;

const earlier_efforts_impl = @import("control/earlier_reasoning_efforts.zig");
pub const EarlierReasoningEfforts = earlier_efforts_impl.EarlierReasoningEfforts;
