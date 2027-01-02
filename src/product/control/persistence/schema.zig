//! Product Control's ordered history migrations. No runtime or I/O ownership.
const std = @import("std");
pub const sql = @import("metawork_storage_sql");

pub const migrations: []const sql.Migration = &.{
    .{ .version = 1, .name = "product_history", .sql = @embedFile("migrations/0001_task_history.sql") },
    .{ .version = 2, .name = "run_model_error", .sql = @embedFile("migrations/0002_run_model_error.sql") },
    .{ .version = 3, .name = "workspace_project_removal", .sql = @embedFile("migrations/0003_workspace_project_removal.sql") },
    .{ .version = 4, .name = "generated_video_references", .sql = @embedFile("migrations/0004_generated_video_references.sql") },
    .{ .version = 5, .name = "input_submission_failure", .sql = @embedFile("migrations/0005_input_submission_failure.sql") },
    .{ .version = 6, .name = "input_admission_failure_categories", .sql = @embedFile("migrations/0006_input_admission_failure_categories.sql") },
    .{ .version = 7, .name = "input_failure_history_domain", .sql = @embedFile("migrations/0007_input_failure_history_domain.sql") },
    .{ .version = 8, .name = "run_cause_approval_mode_change", .sql = @embedFile("migrations/0008_run_cause_approval_mode_change.sql") },
    .{ .version = 9, .name = "attachment_media_identity", .sql = @embedFile("migrations/0009_attachment_media_identity.sql") },
    .{ .version = 10, .name = "conversation_position", .sql = @embedFile("migrations/0010_conversation_position.sql") },
    .{ .version = 11, .name = "run_output_updates", .sql = @embedFile("migrations/0011_run_output_updates.sql") },
    .{ .version = 12, .name = "task_project_membership", .sql = @embedFile("migrations/0012_task_project_membership.sql") },
    .{ .version = 13, .name = "multimodal_skill_selection", .sql = @embedFile("migrations/0013_multimodal_skill_selection.sql") },
    .{ .version = 14, .name = "unbounded_run_tools", .sql = @embedFile("migrations/0014_unbounded_run_tools.sql") },
    .{ .version = 15, .name = "task_handoff", .sql = @embedFile("migrations/0015_task_handoff.sql") },
    .{ .version = 16, .name = "run_cause_account_logout", .sql = @embedFile("migrations/0016_run_cause_account_logout.sql") },
    .{ .version = 17, .name = "attachment_original_identity", .sql = @embedFile("migrations/0017_attachment_original_identity.sql") },
    .{ .version = 18, .name = "run_process", .sql = @embedFile("migrations/0018_run_process.sql") },
    .{ .version = 19, .name = "live_profile_run", .sql = @embedFile("migrations/0019_live_profile_run.sql") },
    .{ .version = 20, .name = "run_budget_causes", .sql = @embedFile("migrations/0020_run_budget_causes.sql") },
    .{ .version = 21, .name = "task_project_pinning", .sql = @embedFile("migrations/0021_task_project_pinning.sql") },
    .{ .version = 22, .name = "run_environment_fault", .sql = @embedFile("migrations/0022_run_environment_fault.sql") },
    .{ .version = 23, .name = "owned_task_floor", .sql = @embedFile("migrations/0023_owned_task_floor.sql") },
    .{ .version = 24, .name = "task_permission_grants", .sql = @embedFile("migrations/0024_task_permission_grants.sql") },
    .{ .version = 25, .name = "permission_reads_and_fetches", .sql = @embedFile("migrations/0025_permission_reads_and_fetches.sql") },
    .{ .version = 26, .name = "data_root_relocations", .sql = @embedFile("migrations/0026_data_root_relocations.sql") },
    .{ .version = 27, .name = "unattended_approval", .sql = @embedFile("migrations/0027_unattended_approval.sql") },
    .{ .version = 28, .name = "permission_review_audit", .sql = @embedFile("migrations/0028_permission_review_audit.sql") },
    .{ .version = 29, .name = "default_approval_mode_reset", .sql = @embedFile("migrations/0029_default_approval_mode_reset.sql") },
    .{ .version = 30, .name = "output_kinds_and_places", .sql = @embedFile("migrations/0030_output_kinds_and_places.sql") },
    .{ .version = 31, .name = "run_recovery", .sql = @embedFile("migrations/0031_run_recovery.sql") },
    .{ .version = 32, .name = "checkpoint_message_count", .sql = @embedFile("migrations/0032_checkpoint_message_count.sql") },
    .{ .version = 33, .name = "checkpoint_context", .sql = @embedFile("migrations/0033_checkpoint_context.sql") },
    .{ .version = 34, .name = "run_tool_mcp_name", .sql = @embedFile("migrations/0034_run_tool_mcp_name.sql") },
    .{ .version = 35, .name = "run_updated_output_contents", .sql = @embedFile("migrations/0035_run_updated_output_contents.sql") },
    .{ .version = 36, .name = "audio_outputs", .sql = @embedFile("migrations/0036_audio_outputs.sql") },
    .{ .version = 37, .name = "message_quotes", .sql = @embedFile("migrations/0037_message_quotes.sql") },
    .{ .version = 38, .name = "run_context_compacted", .sql = @embedFile("migrations/0038_run_context_compacted.sql") },
    .{ .version = 39, .name = "task_reasoning_effort", .sql = @embedFile("migrations/0039_task_reasoning_effort.sql") },
    .{ .version = 40, .name = "requested_calls", .sql = @embedFile("migrations/0040_requested_calls.sql") },
    .{ .version = 41, .name = "skipped_requests", .sql = @embedFile("migrations/0041_skipped_requests.sql") },
    .{ .version = 42, .name = "task_shared_session", .sql = @embedFile("migrations/0042_task_shared_session.sql") },
    .{ .version = 43, .name = "run_media_jobs", .sql = @embedFile("migrations/0043_run_media_jobs.sql") },
    .{ .version = 44, .name = "task_title_by_user", .sql = @embedFile("migrations/0044_task_title_by_user.sql") },
    .{ .version = 45, .name = "output_names", .sql = @embedFile("migrations/0045_output_names.sql") },
    .{ .version = 46, .name = "task_started_by", .sql = @embedFile("migrations/0046_task_started_by.sql") },
};

pub const codec = @import("codec.zig");
pub const repository = @import("repository.zig");

comptime {
    @setEvalBranchQuota(4_000_000);
    if (!sql.validMigrations(migrations)) @compileError("Invalid Product history migration list");
    for (migrations) |migration| {
        if (std.mem.indexOfScalar(u8, migration.sql, '\r') != null or
            std.mem.startsWith(u8, migration.sql, "\xef\xbb\xbf") or
            !std.unicode.utf8ValidateSlice(migration.sql))
            @compileError("History migrations must be UTF-8 without BOM, with LF line endings");
    }
}
