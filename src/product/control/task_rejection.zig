//! What a refused Task command answers the user, and whether that refusal
//! is a failure the log keeps. Product Control owns these meanings; the
//! Bridge only encodes the reason, and fails the command with the error
//! when there is none.

const std = @import("std");
const product_log = @import("metawork_log_contract");

pub const CreateReason = enum {
    session_releasing,
    session_close_failed,
    session_capacity,
    execution_unavailable,
    schedule_persistence_unavailable,
    schedule_persistence_failed,
    schedule_persistence_outcome_unknown,
    handoff_changed,
    history_unavailable,
    workspace_unavailable,
    project_unavailable,
    workspace_changed,
    workspace_removing,
    catalog_loading,
    catalog_unavailable,
    model_selection_changed,
    stale_catalog,
    capacity_reached,
    shutting_down,
};

pub fn createReason(err: anyerror) ?CreateReason {
    return switch (err) {
        error.SessionReleasing => .session_releasing,
        error.SessionReleaseFailed => .session_close_failed,
        error.SessionCapacity => .session_capacity,
        error.ExecutionUnavailable, error.ExecutionInUse => .execution_unavailable,
        error.ScheduledTaskPersistenceUnavailable => .schedule_persistence_unavailable,
        error.ScheduledTaskPersistenceFailed => .schedule_persistence_failed,
        error.ScheduledTaskPersistenceOutcomeUnknown => .schedule_persistence_outcome_unknown,
        error.HandoffConflict => .handoff_changed,
        error.TaskPersistenceUnavailable, error.TaskPersistenceFailed => .history_unavailable,
        error.InvalidWorkspace => .workspace_unavailable,
        error.ProjectUnavailable => .project_unavailable,
        error.WorkspaceEpochMismatch => .workspace_changed,
        error.UnknownWorkspace, error.WorkspaceUnavailable, error.WorkspaceIdentityUntrusted => .workspace_unavailable,
        error.WorkspaceRemovalInProgress => .workspace_removing,
        error.CatalogLoading => .catalog_loading,
        error.CatalogUnavailable => .catalog_unavailable,
        error.ModelSelectionChanged => .model_selection_changed,
        error.StaleCatalog => .stale_catalog,
        error.TaskCapacity, error.ProjectionCapacity => .capacity_reached,
        error.ExecutorShuttingDown => .shutting_down,
        else => null,
    };
}

pub const RunReason = enum {
    binding_changed,
    binding_unavailable,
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
    unsupported_attachment,
    mcp_update_failed,
    capacity_reached,
    shutting_down,
};

pub fn runReason(err: anyerror) ?RunReason {
    return switch (err) {
        error.BindingEpochMismatch => .binding_changed,
        error.ExecutionUnavailable, error.ExecutionGenerationMismatch => .binding_unavailable,
        error.UnknownTask, error.TaskClosing => .task_unavailable,
        error.TaskBusy => .task_busy,
        error.UnknownWorkspace, error.WorkspaceUnavailable, error.WorkspaceIdentityUntrusted => .workspace_unavailable,
        error.WorkspaceEpochMismatch => .workspace_changed,
        error.WorkspaceRemovalInProgress => .workspace_removing,
        error.CatalogLoading => .catalog_loading,
        error.CatalogUnavailable => .catalog_unavailable,
        error.StaleCatalog => .stale_catalog,
        error.SkillNotFound => .skill_not_found,
        error.SkillUnavailable => .skill_unavailable,
        error.InvalidSkillArguments => .invalid_skill_arguments,
        error.MissingInstruction => .missing_instruction,
        error.UnsupportedType => .unsupported_attachment,
        error.McpSelectionUpdateFailed => .mcp_update_failed,
        error.RunCapacity, error.QueueFull, error.ProjectionCapacity => .capacity_reached,
        error.ExecutorShuttingDown => .shutting_down,
        else => null,
    };
}

pub const ApprovalModeReason = enum {
    task_not_found,
    stale_binding,
    stale_revision,
    busy,
    task_closed,
    unsupported_interaction,
    unavailable,
    revision_exhausted,
    review_exhausted,
    shutting_down,
};

pub fn approvalModeReason(err: anyerror) ?ApprovalModeReason {
    return switch (err) {
        error.UnknownTask => .task_not_found,
        error.BindingEpochMismatch => .stale_binding,
        error.ApprovalRevisionMismatch => .stale_revision,
        error.TaskBusy => .busy,
        error.TaskClosing => .task_closed,
        error.UnsupportedPermissionProfile => .unsupported_interaction,
        error.ApprovalUnavailable => .unavailable,
        error.ApprovalRevisionExhausted => .revision_exhausted,
        error.ReviewGenerationExhausted => .review_exhausted,
        error.ExecutorShuttingDown => .shutting_down,
        else => null,
    };
}

pub const ModelSelectionReason = enum {
    persistence_unavailable,
    persistence_failed,
    persistence_outcome_unknown,
    model_selection_changed,
    model_changed,
    task_unavailable,
    task_busy,
    history_busy,
    history_unconfirmed,
    approval_mode_changing,
    shutting_down,
    capacity_reached,
};

pub fn modelSelectionReason(err: anyerror) ?ModelSelectionReason {
    return switch (err) {
        error.TaskPersistenceUnavailable => .persistence_unavailable,
        error.TaskPersistenceFailed => .persistence_failed,
        error.TaskPersistenceOutcomeUnknown => .persistence_outcome_unknown,
        error.InvalidTaskModel, error.ModelSelectionChanged => .model_selection_changed,
        error.TaskModelMismatch => .model_changed,
        error.UnknownTask, error.TaskClosing => .task_unavailable,
        error.TaskBusy, error.SessionNotIdle => .task_busy,
        error.HistoryBusy => .history_busy,
        error.HistoryUnconfirmed => .history_unconfirmed,
        error.ApprovalModeChanging => .approval_mode_changing,
        error.ExecutorShuttingDown => .shutting_down,
        error.ProjectionCapacity, error.OutOfMemory => .capacity_reached,
        else => null,
    };
}

pub const CompactReason = enum {
    binding_changed,
    binding_unavailable,
    task_unavailable,
    task_busy,
    no_history,
    capacity_reached,
    shutting_down,
};

pub fn compactReason(err: anyerror) ?CompactReason {
    return switch (err) {
        error.BindingEpochMismatch => .binding_changed,
        error.ExecutionUnavailable, error.ExecutionGenerationMismatch => .binding_unavailable,
        error.UnknownTask, error.TaskClosing => .task_unavailable,
        error.UnknownWorkspace,
        error.WorkspaceUnavailable,
        error.WorkspaceIdentityUntrusted,
        error.WorkspaceEpochMismatch,
        error.WorkspaceRemovalInProgress,
        => .task_unavailable,
        // Admitting the model for a compaction can defer a credential renewal
        // or start the rebind an installed source change requires.
        error.TaskBusy,
        error.TaskPersistenceOutcomeUnknown,
        error.RestoreBusy,
        error.McpRestoreBusy,
        => .task_busy,
        error.RecoveryUnavailable,
        error.SessionReleasing,
        error.SessionCapacity,
        error.SessionReleaseFailed,
        => .binding_unavailable,
        error.NoSuchRun => .no_history,
        error.CompactCapacity,
        error.CompactIdExhausted,
        error.RestoreAttemptExhausted,
        error.QueueFull,
        error.ProjectionCapacity,
        error.OutOfMemory,
        => .capacity_reached,
        error.ExecutorShuttingDown => .shutting_down,
        else => null,
    };
}

pub const RestoreReason = enum {
    session_releasing,
    session_close_failed,
    session_capacity,
    binding_changed,
    task_unavailable,
    recovery_unavailable,
    capacity_reached,
    shutting_down,
};

pub fn restoreReason(err: anyerror) ?RestoreReason {
    return switch (err) {
        error.SessionReleasing => .session_releasing,
        error.SessionReleaseFailed => .session_close_failed,
        error.SessionCapacity => .session_capacity,
        error.BindingEpochMismatch => .binding_changed,
        error.UnknownTask => .task_unavailable,
        error.RecoveryUnavailable, error.TaskBusy => .recovery_unavailable,
        error.RestoreAttemptExhausted,
        error.QueueFull,
        error.ProjectionCapacity,
        error.OutOfMemory,
        => .capacity_reached,
        error.ExecutorShuttingDown => .shutting_down,
        else => null,
    };
}

/// The Task commands whose refusal reaches the user, as the log names them.
pub const Command = enum { run, set_approval_mode, select_model, compact, restore };

/// Whether a refused command failed, rather than answering a request the
/// state, the person or a store already known to be unusable refused.
/// Null when the command answers with no reason: the Bridge then fails the
/// command and records it.
pub fn failure(command: Command, err: anyerror) ?bool {
    return switch (command) {
        .run => switch (runReason(err) orelse return null) {
            .binding_unavailable, .mcp_update_failed, .capacity_reached => true,
            .binding_changed,
            .task_unavailable,
            .task_busy,
            .workspace_unavailable,
            .workspace_changed,
            .workspace_removing,
            .catalog_loading,
            .catalog_unavailable,
            .stale_catalog,
            .skill_not_found,
            .skill_unavailable,
            .invalid_skill_arguments,
            .missing_instruction,
            .unsupported_attachment,
            .shutting_down,
            => false,
        },
        .set_approval_mode => switch (approvalModeReason(err) orelse return null) {
            .unavailable, .revision_exhausted, .review_exhausted => true,
            .task_not_found, .stale_binding, .stale_revision, .busy, .task_closed, .unsupported_interaction, .shutting_down => false,
        },
        .select_model => switch (modelSelectionReason(err) orelse return null) {
            // A store already unusable was recorded when it became so.
            .persistence_failed, .capacity_reached => true,
            .persistence_unavailable, .persistence_outcome_unknown, .model_selection_changed, .model_changed, .task_unavailable, .task_busy, .history_busy, .history_unconfirmed, .approval_mode_changing, .shutting_down => false,
        },
        .compact => switch (compactReason(err) orelse return null) {
            .capacity_reached => true,
            // Another Session still closing, or none free, waits its turn.
            // A Session that failed to close was recorded when it failed
            // (task.session_close_failed), as a store already unusable was
            // when it became so.
            .binding_unavailable => switch (err) {
                error.SessionReleasing, error.SessionCapacity, error.RecoveryUnavailable, error.SessionReleaseFailed => false,
                else => true,
            },
            .binding_changed, .task_unavailable, .task_busy, .no_history, .shutting_down => false,
        },
        .restore => switch (restoreReason(err) orelse return null) {
            .capacity_reached => true,
            // A Session that failed to close was recorded when it failed
            // (task.session_close_failed), as a store already unusable was
            // when it became so.
            .session_close_failed => false,
            .session_releasing, .session_capacity, .binding_changed, .task_unavailable, .recovery_unavailable, .shutting_down => false,
        },
    };
}

/// Who acts on a refused command that failed: MetaWork's own limits and
/// memory, or a cause the error alone does not name.
pub fn failureOrigin(err: anyerror) product_log.Origin {
    return switch (err) {
        error.OutOfMemory,
        error.ProjectionCapacity,
        error.RunCapacity,
        error.QueueFull,
        error.CompactCapacity,
        error.CompactIdExhausted,
        error.RestoreAttemptExhausted,
        error.ApprovalRevisionExhausted,
        error.ReviewGenerationExhausted,
        => .internal,
        else => .unknown,
    };
}

test "a refused Task command answers the reasons the Bridge always answered" {
    try std.testing.expectEqualStrings("history_unavailable", @tagName(createReason(error.TaskPersistenceFailed).?));
    try std.testing.expectEqualStrings("capacity_reached", @tagName(runReason(error.QueueFull).?));
    try std.testing.expectEqualStrings("unavailable", @tagName(approvalModeReason(error.ApprovalUnavailable).?));
    try std.testing.expectEqualStrings("capacity_reached", @tagName(modelSelectionReason(error.OutOfMemory).?));
    try std.testing.expectEqualStrings("binding_unavailable", @tagName(compactReason(error.SessionReleaseFailed).?));
    try std.testing.expectEqualStrings("recovery_unavailable", @tagName(restoreReason(error.TaskBusy).?));
    try std.testing.expectEqual(@as(?RunReason, null), runReason(error.RestoreBusy));
}

test "a refused Task command is a failure only when nothing but a fault refused it" {
    try std.testing.expectEqual(@as(?bool, true), failure(.run, error.McpSelectionUpdateFailed));
    try std.testing.expectEqual(@as(?bool, false), failure(.run, error.TaskBusy));
    try std.testing.expectEqual(@as(?bool, null), failure(.run, error.RestoreBusy));
    try std.testing.expectEqual(@as(?bool, false), failure(.select_model, error.TaskPersistenceUnavailable));
    try std.testing.expectEqual(@as(?bool, true), failure(.select_model, error.TaskPersistenceFailed));
    try std.testing.expectEqual(@as(?bool, false), failure(.compact, error.SessionReleasing));
    try std.testing.expectEqual(@as(?bool, false), failure(.compact, error.SessionReleaseFailed));
    try std.testing.expectEqual(@as(?bool, false), failure(.restore, error.SessionReleaseFailed));
}
