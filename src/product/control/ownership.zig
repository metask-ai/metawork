//! Product ownership guards that are types (G1, G6, G7). The rules they keep
//! are in docs/product-architecture.md §1.1. The guards that read
//! syntax trees are build_support/product_ownership.zig, run by
//! scripts/product-ownership.test.mjs.
//!
//! Each check is a comptime function that returns its violations instead of
//! failing compilation, so the synthetic violations below can assert it bites
//! without a harness that expects a compile error.

const std = @import("std");
const Runtime = @import("runtime.zig").Runtime;
const task_driver = @import("task_driver.zig");
const product_task = @import("metawork_product_task");
const task_records_module = product_task.testing.state_module;

/// What a Control field is (G6, G8).
pub const Category = enum {
    /// A component Control owns, or a port Application hands it.
    component,
    /// An aggregate's handle.
    facade,
    /// An execution lane: an executor, its in-flight work, its shutdown flag.
    lane,
    /// A fact Control keeps because it spans aggregates (PA §1.3).
    cross_aggregate,
    /// What Control publishes: revision, views, snapshot, subscriptions.
    publication,
    /// An aggregate's own state held in Control. Goes to 0.
    aggregate_state,
    /// An aggregate's own policy held in Control. Goes to 0.
    aggregate_policy,
    /// A component's state spread over Control's fields instead of the
    /// component. Goes to 0.
    loose_component_state,

    fn misplaced(self: Category) bool {
        return switch (self) {
            .aggregate_state, .aggregate_policy, .loose_component_state => true,
            .component, .facade, .lane, .cross_aggregate, .publication => false,
        };
    }
};

pub const Field = struct {
    name: []const u8,
    /// `@typeName` of the field. A trailing `#` stands for the number Zig
    /// gives an anonymous struct.
    type_name: []const u8,
    category: Category,
};

/// Every field of the Control Runtime. A new field, a renamed one or one of
/// another type is not here until review registers it with its category.
const control_fields = [_]Field{
    .{ .name = "office_python", .type_name = "office_component.Runtime", .category = .facade },
    .{ .name = "office_jobs", .type_name = "?office_component.Jobs", .category = .component },
    .{ .name = "scheduled_task_requests", .type_name = "scheduled_task_requests.Mailbox", .category = .lane },
    .{ .name = "memory_requests", .type_name = "memory_requests.Mailbox", .category = .lane },
    .{ .name = "inbox", .type_name = "inbox.Runtime", .category = .facade },
    .{ .name = "knowledge", .type_name = "knowledge.Runtime", .category = .facade },
    .{ .name = "run_clock", .type_name = "runtime.RunClock", .category = .component },
    .{ .name = "run_trace", .type_name = "execution.RunTrace", .category = .component },
    .{ .name = "allocator", .type_name = "mem.Allocator", .category = .component },
    .{ .name = "io", .type_name = "Io", .category = .component },
    .{ .name = "agent_runtime", .type_name = "*session.port.RuntimePort", .category = .component },
    .{ .name = "limits", .type_name = "limits.Limits", .category = .component },
    .{ .name = "workspace", .type_name = "runtime.Runtime", .category = .facade },
    .{ .name = "attachments", .type_name = "attachment.Runtime", .category = .facade },
    .{ .name = "task_runtime", .type_name = "runtime.Runtime", .category = .facade },
    .{ .name = "log_sink", .type_name = "?contract.Sink", .category = .component },
    .{ .name = "task_persistence", .type_name = "persistence.Capability", .category = .component },
    .{ .name = "drafts_port", .type_name = "?runtime.DraftsPort", .category = .component },
    .{ .name = "cleanup_port", .type_name = "?runtime.CleanupPort", .category = .component },
    .{ .name = "sharing_port", .type_name = "?runtime.SharingPort", .category = .component },
    .{ .name = "execution_status", .type_name = "?runtime.ExecutionStatusPort", .category = .component },
    .{ .name = "history_writer", .type_name = "history_writer.Writer", .category = .component },
    // The Task driver's tripwire and its end-of-pass Schedule publication.
    .{ .name = "task_driver", .type_name = "task_driver.Driver", .category = .component },
    .{ .name = "checkpoint_store", .type_name = "?*checkpoint_store.FileStore", .category = .component },
    .{ .name = "checkpoint_store_health", .type_name = "atomic.Value(checkpoint_store.Health)", .category = .component },
    .{ .name = "schedule", .type_name = "runtime.Runtime", .category = .facade },
    .{ .name = "skill", .type_name = "runtime.Runtime", .category = .facade },
    // A bounded, short-lived reader lane; its timer only arms while a turn waits.
    .{ .name = "turn_start_reads", .type_name = "turn_start.Manager", .category = .lane },
    .{ .name = "turn_start_timer", .type_name = "turn_start.Timer", .category = .component },
    .{ .name = "turn_start_armed_at", .type_name = "?u64", .category = .component },
    .{ .name = "turn_start_closed", .type_name = "bool", .category = .component },
    .{ .name = "turn_start_detached", .type_name = "bool", .category = .component },
    .{ .name = "skill_readers", .type_name = "[2]?runtime.Runtime__struct_#", .category = .publication },
    .{ .name = "skill_reader_versions", .type_name = "[2]u64", .category = .publication },
    .{ .name = "change_notifier", .type_name = "runtime.ChangeNotifier", .category = .component },
    .{ .name = "media_probe_notifier", .type_name = "runtime.ChangeNotifier", .category = .component },
    .{ .name = "run_notifier", .type_name = "runtime.RunNotifier", .category = .component },
    .{ .name = "system_time_zone", .type_name = "runtime.SystemTimeZone", .category = .component },
    .{ .name = "shared_holder", .type_name = "shared_holder.Holder", .category = .component },
    .{ .name = "shared_tails", .type_name = "shared_tail.Tails", .category = .component },
    .{ .name = "model_choices", .type_name = "model_choices.Choices", .category = .lane },
    .{ .name = "unattended_wait_timer", .type_name = "runtime.UnattendedWaitTimer", .category = .component },
    .{ .name = "unattended_wait_armed_at", .type_name = "?u64", .category = .loose_component_state },
    .{ .name = "successor_due_tasks", .type_name = "array_list.Aligned(u64,null)", .category = .cross_aggregate },
    .{ .name = "schedule_dues", .type_name = "array_list.Aligned(runtime.Runtime.TaskDue,null)", .category = .cross_aggregate },
    .{ .name = "plan_dues", .type_name = "array_list.Aligned(runtime.PlanDue,null)", .category = .cross_aggregate },
    .{ .name = "executor", .type_name = "*executor.Executor", .category = .lane },
    .{ .name = "approval_executor", .type_name = "*executor.Executor", .category = .lane },
    .{ .name = "mcp_executor", .type_name = "?*executor.Executor", .category = .lane },
    .{ .name = "attachment_executor", .type_name = "*executor.Executor", .category = .lane },
    .{ .name = "attachment_lane", .type_name = "*staging.Lane", .category = .lane },
    .{ .name = "preview_executor", .type_name = "*executor.Executor", .category = .lane },
    .{ .name = "preview_lane", .type_name = "*file_preview.Lane", .category = .lane },
    .{ .name = "preview_media", .type_name = "[7]?runtime.PreviewMediaSlot", .category = .lane },
    .{ .name = "file_change_store", .type_name = "?*file_change_store.FileStore", .category = .component },
    .{ .name = "file_change_executor", .type_name = "?*executor.Executor", .category = .lane },
    .{ .name = "file_change_lane", .type_name = "?*file_change_io.Lane", .category = .lane },
    .{ .name = "shared_watch", .type_name = "shared_watch.Watch", .category = .lane },
    .{ .name = "shutting_down", .type_name = "bool", .category = .cross_aggregate },
    .{ .name = "executor_shutdown", .type_name = "bool", .category = .lane },
    .{ .name = "attachment_executor_shutdown", .type_name = "bool", .category = .lane },
    .{ .name = "preview_executor_shutdown", .type_name = "bool", .category = .lane },
    .{ .name = "file_change_executor_shutdown", .type_name = "bool", .category = .lane },
    .{ .name = "projection_bytes", .type_name = "usize", .category = .publication },
    .{ .name = "catalog_projection_bytes", .type_name = "usize", .category = .publication },
    .{ .name = "revision", .type_name = "u64", .category = .publication },
    .{ .name = "projection_security_epoch", .type_name = "u64", .category = .cross_aggregate },
    .{ .name = "encoded_views", .type_name = "view_cache.Cache", .category = .publication },
    .{ .name = "snapshot", .type_name = "view_read.Read", .category = .publication },
    .{ .name = "assembling_snapshot", .type_name = "bool", .category = .publication },
    .{ .name = "projection_history_epoch", .type_name = "u64", .category = .publication },
    .{ .name = "account_credentials", .type_name = "?contract.AccessTokenProjection", .category = .cross_aggregate },
    .{ .name = "account_projection", .type_name = "account_projection.Projection", .category = .publication },
    .{ .name = "execution_generations", .type_name = "execution_state.Generations", .category = .cross_aggregate },
    .{ .name = "custom_providers", .type_name = "runtime.Runtime", .category = .facade },
    .{ .name = "canonical_user_home", .type_name = "?[]u8", .category = .component },
    .{ .name = "custom_provider_capabilities", .type_name = "runtime.CustomProviderCapabilities", .category = .component },
    .{ .name = "file_readers", .type_name = "?file_readers.Effects", .category = .component },
    .{ .name = "data_root_relocations", .type_name = "file_readers.Relocations", .category = .cross_aggregate },
    .{ .name = "office_cursor_secret", .type_name = "[32]u8", .category = .component },
    .{ .name = "memory_store", .type_name = "?memory.store.Store", .category = .facade },
    .{ .name = "completion_factory", .type_name = "runtime.CompletionFactory", .category = .component },
    .{ .name = "image_run_preparation", .type_name = "?ports.ImageRunPreparation", .category = .component },
    .{ .name = "video_run_preparation", .type_name = "?ports.MediaJobPreparation", .category = .component },
    .{ .name = "audio_run_preparation", .type_name = "?ports.MediaJobPreparation", .category = .component },
    .{ .name = "media_fetch_preparation", .type_name = "?ports.MediaFetchPreparation", .category = .component },
    .{ .name = "media_workspace_probe_preparation", .type_name = "?ports.MediaWorkspaceProbePreparation", .category = .component },
    .{ .name = "account_authorization", .type_name = "?contract.AuthorizationQuery", .category = .component },
    .{ .name = "account_avatar", .type_name = "?contract.AvatarSource", .category = .component },
    .{ .name = "account_unauthorized", .type_name = "?contract.UnauthorizedReport", .category = .component },
    .{ .name = "file_delivery_preparation", .type_name = "?ports.FileDeliveryPreparation", .category = .component },
    .{ .name = "knowledge_search", .type_name = "?ports.KnowledgeSearch", .category = .component },
    .{ .name = "file_actions", .type_name = "file_action.Lane", .category = .lane },
    .{ .name = "file_effects", .type_name = "?ports.FileEffects", .category = .component },
    .{ .name = "file_save", .type_name = "?ports.FileSave", .category = .component },
    .{ .name = "workspace_revocation", .type_name = "?ports.WorkspaceRevocation", .category = .component },
    .{ .name = "pending_file_saves", .type_name = "[2]?runtime.Runtime__struct_#", .category = .lane },
    .{ .name = "permission_jobs", .type_name = "completion.auxiliary.Jobs(permission_job.Work,8)", .category = .lane },
    .{ .name = "automatic_title_jobs", .type_name = "completion.auxiliary.Jobs(title_job.Work,8)", .category = .lane },
    .{ .name = "goal_jobs", .type_name = "completion.auxiliary.Jobs(goal_job.Work,8)", .category = .lane },
    .{ .name = "shared_change_jobs", .type_name = "completion.auxiliary.Jobs(shared_change_job.Work,4)", .category = .lane },
    .{ .name = "media_fetch", .type_name = "media_fetch.Lane", .category = .lane },
    .{ .name = "workspace_checks", .type_name = "workspace_checks.Lane", .category = .lane },
    .{ .name = "mcp", .type_name = "?runtime.Runtime", .category = .facade },
};

/// Control fields in the categories that must reach 0: the one left is
/// `unattended_wait_armed_at`, the unattended wait timer's arming time,
/// which Control still holds loose. It only falls.
const misplaced_control_fields = 1;

/// What a Task method Control calls is (G1, G8). Control holds Task's
/// `Runtime`; its public methods are the Port. Execution-time mutations of
/// the input units (a Run's start, the queue's advance) are not on it: they
/// are functions of task/run_admission.zig and task/input_queue.zig, which
/// the Task facade does not export and Control's module cannot import.
pub const PortCategory = enum {
    /// A Bridge command Control hands to Task.
    command,
    /// A `*const` question Task answers.
    query,
    /// The protocol: Task's step and settle, and the driver's questions.
    protocol,
    /// The migration remainder: a mutation Control still makes for a unit
    /// not yet on the protocol, each listed by name. Goes to 0.
    other,
};

pub const PortMethod = struct { name: []const u8, category: PortCategory };

/// Every Task method Control production code calls, as the syntax-tree
/// guard resolves the receiver (scripts/product-ownership.test.mjs reads
/// this list and fails on a call it does not name). A new call is added
/// here, with its category, only after review.
pub const task_port = [_]PortMethod{
    // Shutdown asks Task whether its detached file scan still holds the Io backend.
    .{ .name = "renameScanDetached", .category = .query },
    .{ .name = "admissionInFlight", .category = .protocol },
    .{ .name = "authorityQuery", .category = .protocol },
    .{ .name = "hasInputWork", .category = .protocol },
    .{ .name = "requestMcpStep", .category = .protocol },
    .{ .name = "requestCommand", .category = .protocol },
    .{ .name = "settle", .category = .protocol },
    .{ .name = "stepSharing", .category = .command },
    .{ .name = "dismissSharedNote", .category = .command },
    .{ .name = "takeSharingDue", .category = .command },
    .{ .name = "planSharedOpening", .category = .query },
    .{ .name = "sharedFoldersUsed", .category = .query },
    .{ .name = "placeSharedRead", .category = .query },
    .{ .name = "confirmUnconfirmedShared", .category = .command },
    .{ .name = "openSharedAt", .category = .command },
    .{ .name = "startSharedConfirm", .category = .command },
    .{ .name = "startSharedAdoption", .category = .command },
    .{ .name = "finishSharedCommit", .category = .command },
    .{ .name = "returnSharedMessages", .category = .command },
    .{ .name = "dropSharingJobs", .category = .command },
    .{ .name = "onlyOpensShared", .category = .query },
    .{ .name = "recordRunsInProgress", .category = .query },
    .{ .name = "openSharedForCompact", .category = .command },
    .{ .name = "noteSharedFromCopy", .category = .command },
    .{ .name = "noteSharedWriter", .category = .command },
    .{ .name = "setSharedShown", .category = .command },
    .{ .name = "setSharedDirectory", .category = .command },
    .{ .name = "sharedLastTurn", .category = .query },
    .{ .name = "sharedLeast", .category = .query },
    .{ .name = "sharedTarget", .category = .query },
    // Task decides whether a viewer has any pending work before Control sends unviewed.
    .{ .name = "sharedViewerMayClose", .category = .query },
    .{ .name = "nextSharedTask", .category = .query },
    .{ .name = "borrowShared", .category = .command },
    .{ .name = "sharedNews", .category = .command },
    .{ .name = "closeShared", .category = .command },
    .{ .name = "keepSharedVersion", .category = .command },
    .{ .name = "takeWantedSharedTail", .category = .command },
    .{ .name = "passSharedTails", .category = .command },
    .{ .name = "sharedTailGoesFirst", .category = .command },
    .{ .name = "noteSharedTail", .category = .command },
    .{ .name = "markSharedUnsaved", .category = .command },
    .{ .name = "noteSharedWakeupsEnded", .category = .command },
    .{ .name = "appendSharedHeld", .category = .query },
    .{ .name = "step", .category = .protocol },
    .{ .name = "takeCommandResult", .category = .protocol },
    .{ .name = "unitsWithWork", .category = .protocol },
    .{ .name = "addUserOutput", .category = .command },
    .{ .name = "declineOfficeRequest", .category = .command },
    .{ .name = "officeRequestStands", .category = .query },
    .{ .name = "settleOfficeRequests", .category = .command },
    .{ .name = "scheduledTasksRun", .category = .query },
    .{ .name = "markStartedBy", .category = .command },
    .{ .name = "startedTask", .category = .query },
    .{ .name = "finalReplyBefore", .category = .query },
    .{ .name = "scheduledTasksPreviewsWanted", .category = .query },
    .{ .name = "answerScheduledTasks", .category = .command },
    .{ .name = "memoryRun", .category = .query },
    .{ .name = "installedSectionsKey", .category = .query },
    .{ .name = "answerMemory", .category = .command },
    .{ .name = "attachScheduledTasksPreview", .category = .command },
    .{ .name = "beginApprovalChange", .category = .command },
    .{ .name = "beginDeletion", .category = .command },
    .{ .name = "cancelCompact", .category = .command },
    .{ .name = "cancelRun", .category = .command },
    .{ .name = "discardRetrySubmission", .category = .command },
    .{ .name = "discardUserOutput", .category = .command },
    .{ .name = "finishRetrySubmission", .category = .command },
    .{ .name = "installCatalog", .category = .command },
    .{ .name = "markCompletionSeen", .category = .command },
    .{ .name = "noteInputRejected", .category = .command },
    .{ .name = "openTask", .category = .command },
    .{ .name = "planRetry", .category = .command },
    .{ .name = "prepareModelIntent", .category = .command },
    .{ .name = "holdInputsForModel", .category = .command },
    .{ .name = "returnInputsForModel", .category = .command },
    .{ .name = "approvalModeChanging", .category = .query },
    .{ .name = "modelIntentPending", .category = .query },
    .{ .name = "prepareReasoningEffort", .category = .command },
    .{ .name = "reasoningEffortChoice", .category = .query },
    .{ .name = "receiveEditedInput", .category = .command },
    .{ .name = "receiveInputReplacingRetry", .category = .command },
    .{ .name = "rejectInput", .category = .command },
    .{ .name = "renameTask", .category = .command },
    .{ .name = "requestInsert", .category = .command },
    .{ .name = "interruptWithInput", .category = .command },
    .{ .name = "retryFailedSessionClose", .category = .command },
    .{ .name = "setArchived", .category = .command },
    .{ .name = "setCreationReceipt", .category = .command },
    .{ .name = "giveUpSharing", .category = .command },
    .{ .name = "noteNotShared", .category = .command },
    .{ .name = "noteSharedIdRecorded", .category = .command },
    .{ .name = "settleUnmadeSharedSession", .category = .command },
    .{ .name = "setPinned", .category = .command },
    .{ .name = "setProject", .category = .command },
    .{ .name = "settleModelIntent", .category = .command },
    .{ .name = "stopInputs", .category = .command },
    .{ .name = "goalCommand", .category = .command },
    .{ .name = "stopOperation", .category = .command },
    .{ .name = "withdrawInput", .category = .command },
    .{ .name = "stopQueuedInput", .category = .command },
    .{ .name = "deleteStoppedInput", .category = .command },
    .{ .name = "receiveRecovery", .category = .command },
    .{ .name = "failPermissionReviewPreparation", .category = .command },
    .{ .name = "installedInstructions", .category = .query },
    .{ .name = "recoveryFacts", .category = .query },
    .{ .name = "projectHistory", .category = .query },
    .{ .name = "acceptedAttachment", .category = .query },
    .{ .name = "appendTaskIds", .category = .query },
    .{ .name = "approvalChangePending", .category = .query },
    .{ .name = "approvalHistoryBlocked", .category = .query },
    .{ .name = "approvalHistoryUnknown", .category = .query },
    .{ .name = "approvalHistoryWorkerActive", .category = .query },
    .{ .name = "approvalJobCapacityAvailable", .category = .query },
    .{ .name = "awaitingUnattendedApproval", .category = .query },
    .{ .name = "bindingPlan", .category = .query },
    .{ .name = "catalogProjection", .category = .query },
    .{ .name = "catalogRefreshFacts", .category = .query },
    .{ .name = "checkIdleRunTarget", .category = .query },
    .{ .name = "checkInputTarget", .category = .query },
    .{ .name = "checkStopInputs", .category = .query },
    .{ .name = "committedModelRef", .category = .query },
    .{ .name = "defaultApprovalMode", .category = .query },
    .{ .name = "containsExecutionCredential", .category = .query },
    .{ .name = "continuationAvailable", .category = .query },
    .{ .name = "earliestUnattendedExpiry", .category = .query },
    .{ .name = "editablePosition", .category = .query },
    .{ .name = "executionCredentialMayContinue", .category = .query },
    .{ .name = "fileChangeArtifact", .category = .query },
    .{ .name = "fileReference", .category = .query },
    .{ .name = "hasActiveOperation", .category = .query },
    .{ .name = "hasCapacity", .category = .query },
    .{ .name = "hasInputReceipt", .category = .query },
    .{ .name = "historyTaskIds", .category = .query },
    .{ .name = "holdsMetaskCredential", .category = .query },
    .{ .name = "idleReleaseRouteId", .category = .query },
    .{ .name = "initialCatalogNeeded", .category = .query },
    .{ .name = "initialRunTerminalSummary", .category = .query },
    .{ .name = "installedImageInput", .category = .query },
    .{ .name = "linkedTasks", .category = .query },
    .{ .name = "matchedExecutionCredentialPrefix", .category = .query },
    .{ .name = "matchesInitialPersonalCatalog", .category = .query },
    .{ .name = "mcpInstallationSourceAvailable", .category = .query },
    .{ .name = "mediaReadable", .category = .query },
    .{ .name = "messageFile", .category = .query },
    .{ .name = "modelFacts", .category = .query },
    .{ .name = "modelSelectionScope", .category = .query },
    .{ .name = "needsCurrentSkillCatalog", .category = .query },
    .{ .name = "needsDeferredMetaskCredential", .category = .query },
    .{ .name = "nextActiveOperation", .category = .query },
    .{ .name = "nextRetryAttachment", .category = .query },
    .{ .name = "outputFileReference", .category = .query },
    .{ .name = "outputRegistrationReference", .category = .query },
    .{ .name = "ownsFileChangeArtifact", .category = .query },
    .{ .name = "permissionReviewCurrent", .category = .query },
    .{ .name = "automaticTitleCurrent", .category = .query },
    .{ .name = "projectHasTasks", .category = .query },
    .{ .name = "recoveryReleaseRoute", .category = .query },
    .{ .name = "redactWithExecutionCredentialsNoFail", .category = .query },
    .{ .name = "restoreSkillFacts", .category = .query },
    .{ .name = "retainedTaskCount", .category = .query },
    .{ .name = "retainsCredential", .category = .query },
    .{ .name = "runExecutionIdentity", .category = .query },
    .{ .name = "searchRevision", .category = .query },
    .{ .name = "sessionCloseBlockers", .category = .query },
    .{ .name = "sessionIdsInUse", .category = .query },
    .{ .name = "sharesSession", .category = .query },
    .{ .name = "unmadeSharedSessions", .category = .query },
    .{ .name = "taskApprovalMode", .category = .query },
    .{ .name = "taskBindingEpoch", .category = .query },
    .{ .name = "hasInputContinuation", .category = .query },
    .{ .name = "turnStartInputPending", .category = .query },
    .{ .name = "taskCount", .category = .query },
    .{ .name = "taskCountInWorkspace", .category = .query },
    .{ .name = "taskDeletionState", .category = .query },
    .{ .name = "taskExecutionIdentity", .category = .query },
    .{ .name = "taskExists", .category = .query },
    .{ .name = "taskForReceipt", .category = .query },
    .{ .name = "taskHasActiveOperation", .category = .query },
    .{ .name = "taskMcpAuthority", .category = .query },
    .{ .name = "taskPermissionInteraction", .category = .query },
    .{ .name = "taskPermissionProfile", .category = .query },
    .{ .name = "taskPinned", .category = .query },
    .{ .name = "taskProjectId", .category = .query },
    .{ .name = "taskRunInProgress", .category = .query },
    .{ .name = "taskWorkspaceEpoch", .category = .query },
    .{ .name = "taskWorkspaceId", .category = .query },
    .{ .name = "testLateTerminalEventCount", .category = .query },
    .{ .name = "testRestoreCancellationRequested", .category = .query },
    .{ .name = "unattendedRunActive", .category = .query },
    .{ .name = "unattendedWaitingOnUser", .category = .query },
    .{ .name = "userRestoreBlocker", .category = .query },
    .{ .name = "visitExecutionCredentials", .category = .query },
    .{ .name = "waitsForMetask", .category = .query },
    .{ .name = "workspaceFileTaskMatches", .category = .query },
    .{ .name = "workspaceHasTasks", .category = .query },
    .{ .name = "workspaceRemovalState", .category = .query },
    .{ .name = "writeFileChangesPage", .category = .query },
    .{ .name = "writeHistoryPage", .category = .query },
    .{ .name = "writeProcessPage", .category = .query },
    .{ .name = "writeSearchProjection", .category = .query },
    .{ .name = "writeSummaryList", .category = .query },
    // Commands that hand out a prepared transaction holding Task's record
    // (PreparedUiResponse, PreparedCompact): G1 does not admit them as
    // commands until their units move to the protocol.
    .{ .name = "noteCredentialsLearned", .category = .other },
    .{ .name = "respondUi", .category = .other },
    .{ .name = "startCompact", .category = .other },
    .{ .name = "abandonSessionsInRouteRange", .category = .other },
    .{ .name = "adoptBindingCandidate", .category = .other },
    .{ .name = "acceptPermissionReview", .category = .other },
    .{ .name = "acceptAutomaticTitle", .category = .other },
    .{ .name = "abandonAutomaticTitle", .category = .other },
    .{ .name = "prepareNextSharedChange", .category = .other },
    .{ .name = "settleSharedChange", .category = .other },
    .{ .name = "abandonSharedChange", .category = .other },
    .{ .name = "prepareLastSharedTitle", .category = .other },
    .{ .name = "takeSharedTitle", .category = .command },
    .{ .name = "syncMediaJobs", .category = .other },
    .{ .name = "nextMediaJob", .category = .other },
    .{ .name = "markMediaJobLooked", .category = .other },
    .{ .name = "noteMediaJobTrouble", .category = .other },
    .{ .name = "beginMediaJobFetch", .category = .other },
    .{ .name = "mediaInspectionFailed", .category = .other },
    .{ .name = "resolveMediaInspectionFailure", .category = .other },
    .{ .name = "mediaWorkspaceMissing", .category = .other },
    .{ .name = "mediaTaskWaitsForWorkspace", .category = .query },
    .{ .name = "retryMissingMediaWorkspace", .category = .other },
    .{ .name = "settleMediaJob", .category = .other },
    .{ .name = "mediaJobWanted", .category = .query },
    .{ .name = "archiveWaitsForSession", .category = .query },
    .{ .name = "retrySharedDeletion", .category = .command },
    .{ .name = "followShared", .category = .command },
    .{ .name = "keepTaskUnshared", .category = .command },
    .{ .name = "leaveLargeCopy", .category = .command },
    .{ .name = "beginLeavingShared", .category = .command },
    .{ .name = "finishLeavingShared", .category = .command },
    .{ .name = "applyEvent", .category = .other },
    .{ .name = "beginSendInputOperation", .category = .other },
    .{ .name = "beginShutdown", .category = .other },
    .{ .name = "cancelPreparedPermissionReview", .category = .other },
    .{ .name = "cleanupFileChangeStoreNoFail", .category = .other },
    .{ .name = "clearRetained", .category = .other },
    .{ .name = "completeFileChangeArtifact", .category = .other },
    .{ .name = "continuations", .category = .other },
    .{ .name = "deinitStorage", .category = .other },
    .{ .name = "deinitTasks", .category = .other },
    .{ .name = "dropRetryInput", .category = .other },
    .{ .name = "excludePendingConversationTailAfterShutdown", .category = .other },
    .{ .name = "finalizeMarkedTerminalRunsAfterEventDrain", .category = .other },
    .{ .name = "finishPermissionReview", .category = .other },
    .{ .name = "finishSendInputOperation", .category = .other },
    .{ .name = "gateScheduledContinuation", .category = .other },
    .{ .name = "installInitialPersonalCatalog", .category = .other },
    .{ .name = "markTerminalRunsBeforeEventDrain", .category = .other },
    .{ .name = "notePlanDues", .category = .other },
    .{ .name = "noteReviewedUserWaits", .category = .other },
    .{ .name = "notifyRunAttention", .category = .other },
    .{ .name = "advanceGoals", .category = .other },
    .{ .name = "nextGoalQuestion", .category = .other },
    .{ .name = "goalQuestionCurrent", .category = .query },
    .{ .name = "settleGoalQuestion", .category = .other },
    .{ .name = "stopGoalQuestions", .category = .other },
    .{ .name = "takeGoalRecordChange", .category = .other },
    .{ .name = "notifyUserWaits", .category = .other },
    .{ .name = "prepareNextPermissionReview", .category = .other },
    .{ .name = "prepareNextAutomaticTitle", .category = .other },
    .{ .name = "prepareShutdown", .category = .other },
    .{ .name = "queueApprovalProjection", .category = .other },
    .{ .name = "queueTaskHistoryReadback", .category = .other },
    .{ .name = "reapApprovalJobs", .category = .other },
    .{ .name = "reconcileCheckpointStoreNoFail", .category = .other },
    .{ .name = "reconcileLifecycle", .category = .other },
    .{ .name = "recordEventPipelineFailure", .category = .other },
    .{ .name = "recordEventProjectionFailure", .category = .other },
    .{ .name = "recordFailure", .category = .other },
    .{ .name = "recordLoadInterruptions", .category = .other },
    .{ .name = "releaseWorkspaceSessions", .category = .other },
    .{ .name = "relinquishSessionsAfterRuntimeShutdown", .category = .other },
    .{ .name = "renewMetaskExecutions", .category = .other },
    .{ .name = "reserveTaskNumbers", .category = .other },
    .{ .name = "resetIdentity", .category = .other },
    .{ .name = "restoreApprovalDefault", .category = .other },
    .{ .name = "restoreIdentityState", .category = .other },
    .{ .name = "restoreTasks", .category = .other },
    .{ .name = "retainRecord", .category = .other },
    .{ .name = "scrubPublishedTerminalData", .category = .other },
    .{ .name = "settleCheckpointTransactionsForShutdown", .category = .other },
    .{ .name = "settleScheduledContinuation", .category = .other },
    .{ .name = "settleTerminalOutputAfterEventDrain", .category = .other },
    .{ .name = "startOccurrence", .category = .other },
    .{ .name = "startUnattendedWaits", .category = .other },
    .{ .name = "stopEventDelivery", .category = .other },
    .{ .name = "submitInput", .category = .other },
    .{ .name = "timeCloses", .category = .other },
    .{ .name = "takeEventRejectionDiagnostic", .category = .other },
    .{ .name = "takeInputResourceSettlement", .category = .other },
    .{ .name = "takeShutdownRestoreWitness", .category = .other },
    .{ .name = "writeProjectionPage", .category = .other },
};

/// Task's records: what no command, query or protocol entry may hand out.
const task_records = [_]type{
    task_records_module.Task,
    task_records_module.RunRecord,
    task_records_module.CompactRecord,
    task_records_module.InputSubmission,
    task_records_module.AdditionalInput,
    task_records_module.UiRecord,
};

/// Task's leaf capabilities (G3 checks what they hold). A Port method may
/// take one; G1 does not look inside.
const task_capabilities = [_]type{
    product_task.Leaves,
    product_task.OperationEffects,
    product_task.ReleaseEffects,
    product_task.TextProjection,
    product_task.ProjectionEffects,
    product_task.RedactionEffects,
    product_task.WorkspaceOrderEffect,
    product_task.RunAcceptanceEffect,
    product_task.FileReaderPreparation,
    product_task.RunClock,
    product_task.RunNotifier,
    product_task.EventEffects,
    product_task.CheckpointEffects,
    product_task.LifecycleEffects,
    product_task.PermissionReviewEffects,
    product_task.ApprovalExecutor,
    product_task.ApprovalNotifier,
    // The Agent's port a restore is lent (`Leaves.recovery`): the Agent's,
    // it reaches no Task record.
    @FieldType(@typeInfo(@FieldType(product_task.Leaves, "recovery")).optional.child, "agent_runtime"),
};

/// G1: registered methods of `Port` that do not exist on it, and those of
/// `categories` whose signature reaches one of `records`.
pub fn portRegistryLeaks(comptime Port: type, comptime registry: []const PortMethod, comptime categories: []const PortCategory, comptime records: []const type, comptime capabilities: []const type) []const []const u8 {
    comptime {
        @setEvalBranchQuota(20_000_000);
        var found: []const []const u8 = &.{};
        for (registry) |entry| {
            if (!@hasDecl(Port, entry.name)) {
                found = found ++ &[_][]const u8{"missing " ++ entry.name};
                continue;
            }
            const checked = for (categories) |category| {
                if (category == entry.category) break true;
            } else false;
            if (!checked) continue;
            const leaks = for (reachableTypes(&.{@TypeOf(@field(Port, entry.name))}, &[_]type{ Port, *Port, *const Port } ++ capabilities)) |T| {
                if (containsType(records, T)) break true;
            } else false;
            if (leaks) found = found ++ &[_][]const u8{entry.name};
        }
        const final = found[0..found.len].*;
        return &final;
    }
}

/// G1: registered methods whose receiver contradicts their category. A
/// query answers through `*const Port`; a command or a migration mutation
/// changes Task through `*Port`. A protocol entry may be either.
pub fn portReceiverMismatches(comptime Port: type, comptime registry: []const PortMethod) []const []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var found: []const []const u8 = &.{};
        for (registry) |entry| {
            if (!@hasDecl(Port, entry.name)) continue;
            const info = @typeInfo(@TypeOf(@field(Port, entry.name)));
            const receiver = if (info == .@"fn" and info.@"fn".params.len != 0) info.@"fn".params[0].type else null;
            const mutable = receiver == *Port;
            const fits = receiver != null and switch (entry.category) {
                .query => !mutable,
                .command, .other => mutable,
                .protocol => true,
            };
            if (!fits) found = found ++ &[_][]const u8{entry.name};
        }
        const final = found[0..found.len].*;
        return &final;
    }
}

fn typeNameMatches(comptime pattern: []const u8, comptime actual: []const u8) bool {
    if (pattern.len > 0 and pattern[pattern.len - 1] == '#') {
        const prefix = pattern[0 .. pattern.len - 1];
        if (!std.mem.startsWith(u8, actual, prefix) or actual.len == prefix.len) return false;
        for (actual[prefix.len..]) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }
    return std.mem.eql(u8, pattern, actual);
}

/// Fields of `T` the registry does not list with that name and type (G6).
pub fn unregisteredFields(comptime T: type, comptime registry: []const Field) []const []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var found: []const []const u8 = &.{};
        for (@typeInfo(T).@"struct".fields) |field| {
            const listed = for (registry) |entry| {
                if (std.mem.eql(u8, entry.name, field.name) and typeNameMatches(entry.type_name, @typeName(field.type))) break true;
            } else false;
            if (!listed) found = found ++ &[_][]const u8{field.name ++ ": " ++ @typeName(field.type)};
        }
        const final = found[0..found.len].*;
        return &final;
    }
}

/// Registry entries `T` no longer has, so the registry cannot keep a field
/// that moved out.
pub fn staleEntries(comptime T: type, comptime registry: []const Field) []const []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var found: []const []const u8 = &.{};
        for (registry) |entry| {
            if (!@hasField(T, entry.name)) found = found ++ &[_][]const u8{entry.name};
        }
        const final = found[0..found.len].*;
        return &final;
    }
}

pub fn misplacedCount(comptime registry: []const Field) usize {
    var count: usize = 0;
    for (registry) |entry| {
        if (entry.category.misplaced()) count += 1;
    }
    return count;
}

fn containsType(comptime list: []const type, comptime T: type) bool {
    for (list) |item| if (item == T) return true;
    return false;
}

fn childTypes(comptime T: type) []const type {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            var list: []const type = &.{};
            for (info.fields) |field| list = list ++ &[_]type{field.type};
            break :blk list;
        },
        .@"union" => |info| blk: {
            var list: []const type = &.{};
            for (info.fields) |field| list = list ++ &[_]type{field.type};
            break :blk list;
        },
        .optional => |info| &.{info.child},
        .pointer => |info| &.{info.child},
        .array => |info| &.{info.child},
        .error_union => |info| &.{info.payload},
        .@"fn" => |info| blk: {
            var list: []const type = &.{};
            for (info.params) |param| if (param.type) |P| {
                list = list ++ &[_]type{P};
            };
            if (info.return_type) |R| list = list ++ &[_]type{R};
            break :blk list;
        },
        else => &.{},
    };
}

/// Every type reachable from `roots` through fields, payloads, pointers,
/// optionals, arrays, error unions and function signatures, without
/// descending into `stops`.
pub fn reachableTypes(comptime roots: []const type, comptime stops: []const type) []const type {
    comptime {
        // Quadratic in the types reached. The largest walk is `settle`'s
        // (about 800 types, a restore's confirmed write capture among them),
        // stopped at the capabilities and the Agent's port.
        @setEvalBranchQuota(2_000_000);
        var seen: []const type = &.{};
        var queue: []const type = roots;
        while (queue.len > 0) {
            const T = queue[0];
            queue = queue[1..];
            if (containsType(seen, T) or containsType(stops, T)) continue;
            seen = seen ++ &[_]type{T};
            queue = queue ++ childTypes(T);
        }
        const final = seen[0..seen.len].*;
        return &final;
    }
}

/// The types an owner's namespace declares publicly, nested ones included.
/// An alias of one of them elsewhere is the same type, so origin follows the
/// type, never the name it is written under.
pub fn namespaceTypes(comptime namespace: type) []const type {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var found: []const type = &.{};
        var queue: []const type = &.{namespace};
        while (queue.len > 0) {
            const N = queue[0];
            queue = queue[1..];
            const decls = switch (@typeInfo(N)) {
                inline .@"struct", .@"union", .@"enum", .@"opaque" => |info| info.decls,
                else => continue,
            };
            for (decls) |decl| {
                const value = @field(N, decl.name);
                if (@TypeOf(value) != type) continue;
                if (containsType(found, value)) continue;
                found = found ++ &[_]type{value};
                queue = queue ++ &[_]type{value};
            }
        }
        const final = found[0..found.len].*;
        return &final;
    }
}

/// G7: types reachable from an outcome that a forbidden owner declares —
/// Task's waiting reasons, failures and dispositions. A fact another owner
/// declares under a similar word is allowed: origin, not wording.
pub fn foreignTypes(comptime Root: type, comptime forbidden: []const type) []const []const u8 {
    comptime {
        var declared: []const type = &.{};
        for (forbidden) |namespace| declared = declared ++ namespaceTypes(namespace);
        var found: []const []const u8 = &.{};
        for (reachableTypes(&.{Root}, &.{})) |T| {
            if (containsType(declared, T)) found = found ++ &[_][]const u8{@typeName(T)};
        }
        const final = found[0..found.len].*;
        return &final;
    }
}

/// G1: the methods of a port whose signatures reach a type Task keeps
/// internal. The port itself is not followed: its context is its own.
pub fn portLeaks(comptime Port: type, comptime internal: []const type) []const []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var declared: []const type = &.{};
        for (internal) |namespace| declared = declared ++ namespaceTypes(namespace);
        var found: []const []const u8 = &.{};
        for (@typeInfo(Port).@"struct".decls) |decl| {
            const value = @field(Port, decl.name);
            if (@typeInfo(@TypeOf(value)) != .@"fn") continue;
            const leaks = for (reachableTypes(&.{@TypeOf(value)}, &.{ Port, *Port, *const Port })) |T| {
                if (containsType(declared, T)) break true;
            } else false;
            if (leaks) found = found ++ &[_][]const u8{decl.name};
        }
        const final = found[0..found.len].*;
        return &final;
    }
}

test "Product ownership: every Control field is registered with its category (G6)" {
    const unregistered = comptime unregisteredFields(Runtime, &control_fields);
    for (unregistered) |name| std.debug.print("unregistered Control field {s}\n", .{name});
    try std.testing.expectEqual(@as(usize, 0), unregistered.len);
    const stale = comptime staleEntries(Runtime, &control_fields);
    for (stale) |name| std.debug.print("registered Control field {s} is gone\n", .{name});
    try std.testing.expectEqual(@as(usize, 0), stale.len);
    // It only falls: lower it when a change moves one of these out.
    try std.testing.expectEqual(@as(usize, misplaced_control_fields), comptime misplacedCount(&control_fields));
}

const synthetic = struct {
    const Writer = struct {
        health: u8 = 0,
        approval_history_dirty: bool = false,
    };
    const Renamed = struct {
        health: u8 = 0,
        x_dirty: bool = false,
    };
    const registry = [_]Field{
        .{ .name = "health", .type_name = "u8", .category = .component },
    };

    /// Owners of the G7 example. Their public types are what they declare.
    const task_state = struct {
        pub const InputWaitReason = enum { task_busy, history_blocked };
    };
    const models = struct {
        pub const Lookup = enum { present, missing };
    };
    const account = struct {
        /// An Account fact named like a decision: still a fact.
        pub const Use = enum { authorization_wait, authorization_stop };
    };
    const RestoreRefusal = union(enum) {
        workspace_unavailable,
        model_unavailable: models.Lookup,
        account: account.Use,
    };
    const Outcome = union(enum) { restore: RestoreRefusal };
    const LeakingRefusal = union(enum) {
        workspace_unavailable,
        wait: task_state.InputWaitReason,
    };
    const LeakingOutcome = union(enum) { restore: LeakingRefusal };
    /// The same leak written through an alias in the protocol module.
    const Reason = task_state.InputWaitReason;
    const AliasedOutcome = union(enum) { restore: struct { wait: ?Reason } };

    /// The G4 example: a context that holds Control only as a handle, and
    /// one that reaches it through a slot's back pointer.
    const Control = struct { revision: u64 = 0 };
    const Handle = struct { opaque_control: *anyopaque };
    const Slot = struct { lent: bool = false };
    const ExecContext = struct { control: Handle, slot: *Slot };
    const LeakySlot = struct { lent: bool = false, owner: ?*const Control = null };
    const LeakyExecContext = struct { control: Handle, slot: *LeakySlot };

    /// The G1 receiver example: two answers and two changes.
    const ReceiverPort = struct {
        count: u64 = 0,
        pub fn answer(self: *const ReceiverPort) u64 {
            return self.count;
        }
        pub fn answerAsCommand(self: *const ReceiverPort) u64 {
            return self.count;
        }
        pub fn change(self: *ReceiverPort) void {
            self.count += 1;
        }
        pub fn changeAsQuery(self: *ReceiverPort) void {
            self.count += 1;
        }
    };

    /// Task's internal record and the fact a port is meant to answer with.
    const task_internal = struct {
        pub const InstalledBinding = struct { protocol: u8 };
    };
    const protocol = struct {
        pub const ModelFacts = struct { protocol_matches: bool };
    };
    const Port = struct {
        context: *anyopaque,
        pub fn modelFacts(self: *const Port, id: u64) ?protocol.ModelFacts {
            _ = self;
            _ = id;
            return null;
        }
    };
    const LeakyPort = struct {
        context: *anyopaque,
        pub fn modelFacts(self: *const LeakyPort, id: u64) ?protocol.ModelFacts {
            _ = self;
            _ = id;
            return null;
        }
        pub fn installed(self: *const LeakyPort, id: u64) ?*const task_internal.InstalledBinding {
            _ = self;
            _ = id;
            return null;
        }
    };
};

test "Product ownership: Control's Task Port hands out no Task record (G1)" {
    const leaks = comptime portRegistryLeaks(product_task.Runtime, &task_port, &.{ .command, .query, .protocol }, &task_records, &task_capabilities);
    for (leaks) |name| std.debug.print("Task Port method {s} reaches a Task record\n", .{name});
    try std.testing.expectEqual(@as(usize, 0), leaks.len);
    const mismatched = comptime portReceiverMismatches(product_task.Runtime, &task_port);
    for (mismatched) |name| std.debug.print("Task Port method {s} is registered against its receiver\n", .{name});
    try std.testing.expectEqual(@as(usize, 0), mismatched.len);
}

test "Product ownership: G1 rejects a Port category its receiver contradicts" {
    const registry = [_]PortMethod{
        .{ .name = "answer", .category = .query },
        .{ .name = "change", .category = .other },
        .{ .name = "changeAsQuery", .category = .query },
        .{ .name = "answerAsCommand", .category = .command },
    };
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "changeAsQuery", "answerAsCommand" }),
        comptime portReceiverMismatches(synthetic.ReceiverPort, &registry),
    );
}

/// G4: the types of `forbidden` that `Root` reaches through fields,
/// pointers and signatures. An opaque handle reaches nothing.
pub fn reachedTypes(comptime Root: type, comptime forbidden: []const type) []const []const u8 {
    comptime {
        @setEvalBranchQuota(20_000_000);
        var found: []const []const u8 = &.{};
        for (reachableTypes(&.{Root}, &.{})) |T| {
            if (containsType(forbidden, T)) found = found ++ &[_][]const u8{@typeName(T)};
        }
        const final = found[0..found.len].*;
        return &final;
    }
}

test "Product ownership: the execution table holds neither Control nor Task (G4)" {
    // What the table is given is all it can call: Control and Task's Runtime
    // reachable from it would let it run the driver, lifecycle sync, a
    // command or a Task mutation behind `settle`.
    const reached = comptime reachedTypes(task_driver.ExecContext, &.{ Runtime, product_task.Runtime });
    for (reached) |name| std.debug.print("the execution table reaches {s}\n", .{name});
    try std.testing.expectEqual(@as(usize, 0), reached.len);
}

test "Product ownership: G4 rejects an execution context that reaches Control" {
    const forbidden = &[_]type{synthetic.Control};
    try std.testing.expectEqual(@as(usize, 0), (comptime reachedTypes(synthetic.ExecContext, forbidden)).len);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{@typeName(synthetic.Control)}),
        comptime reachedTypes(synthetic.LeakyExecContext, forbidden),
    );
}

/// Task's decision vocabulary: its policy, and the waits, refusals and
/// dispositions its records declare. Not its records' data, which a
/// resource outcome carries to Task (a Run's input, its media leases).
const task_decisions = struct {
    pub const InputWaitReason = task_records_module.InputWaitReason;
    pub const SendInputReason = task_records_module.SendInputReason;
    pub const ApprovalRecoveryWait = task_records_module.ApprovalRecoveryWait;
    pub const TerminalDiagnosticDisposition = task_records_module.TerminalDiagnosticDisposition;
};

test "Product ownership: an execution outcome carries none of Task's decisions (G7)" {
    const forbidden = &[_]type{ product_task.testing.policy_module, task_decisions };
    const found = comptime foreignTypes(product_task.protocol.Outcome, forbidden);
    for (found) |name| std.debug.print("an execution outcome carries Task's {s}\n", .{name});
    try std.testing.expectEqual(@as(usize, 0), found.len);
}

test "Product ownership: G6 rejects a new or renamed unregistered field" {
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{"approval_history_dirty: bool"}),
        comptime unregisteredFields(synthetic.Writer, &synthetic.registry),
    );
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{"x_dirty: bool"}),
        comptime unregisteredFields(synthetic.Renamed, &synthetic.registry),
    );
    try std.testing.expectEqual(@as(usize, 0), (comptime staleEntries(synthetic.Writer, &synthetic.registry)).len);
}

test "Product ownership: G7 rejects Task's decision vocabulary in an outcome, also through an alias" {
    const forbidden = &[_]type{synthetic.task_state};
    try std.testing.expectEqual(@as(usize, 0), (comptime foreignTypes(synthetic.Outcome, forbidden)).len);
    try std.testing.expectEqual(@as(usize, 1), (comptime foreignTypes(synthetic.LeakingOutcome, forbidden)).len);
    try std.testing.expectEqual(@as(usize, 1), (comptime foreignTypes(synthetic.AliasedOutcome, forbidden)).len);
}

test "Product ownership: G1 rejects a port method that hands out a Task record" {
    const internal = &[_]type{synthetic.task_internal};
    try std.testing.expectEqual(@as(usize, 0), (comptime portLeaks(synthetic.Port, internal)).len);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{"installed"}),
        comptime portLeaks(synthetic.LeakyPort, internal),
    );
}
