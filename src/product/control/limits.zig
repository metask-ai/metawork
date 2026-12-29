//! Product Control's limits: what each collection may hold, the durable
//! budgets a Session opens with, what restore admits, and the internal
//! snapshot's byte budget built from them
//! (docs/product-architecture.md §1.2). Moved out of runtime.zig unchanged.

const std = @import("std");
const builtin = @import("builtin");
const lifecycle = @import("metawork_agent_contract");
const account_contract = @import("metawork_account_contract");
const models_contract = @import("metawork_product_models_contract");
const product_attachment = @import("metawork_product_attachment");
const product_mcp = @import("metawork_product_mcp");
const mcp_configuration = product_mcp.contract;
const product_task = @import("metawork_product_task");
const task_persistence = product_task.history;
const task_test_state = if (builtin.is_test) product_task.testing.state_module else struct {};
const skill_runtime = @import("metawork_product_skill").runtime;
const catalog_snapshot = @import("metawork_product_skill").catalog;
const view_cache = @import("view_cache.zig");

pub const default_attachment_file_bytes: usize = 100_000_000;

// ViewImage reads a whole attachment-sized file, decodes it into one pixel
// buffer and scales and encodes the model image from that: the Agent's
// per-read reservation must hold all three.
comptime {
    std.debug.assert(default_attachment_file_bytes + 2 * 4 * product_attachment.max_image_preview_pixels +
        product_attachment.max_image_preview_bytes <= lifecycle.view_image.read_bytes);
    // GenerateImage reads a picture within the same reservation.
    std.debug.assert(product_attachment.max_generation_file_bytes + 4 * product_attachment.max_generation_image_pixels <= lifecycle.view_image.read_bytes);
    std.debug.assert(product_attachment.max_generation_image_bytes <= lifecycle.image_generation.max_input_image_bytes);
}
pub const default_attachment_count: usize = product_attachment.max_files_per_message;

pub fn persistenceLimits(limits: Limits, workspace_slots: usize) task_persistence.Limits {
    return .{
        .max_workspaces = @max(workspace_slots, std.math.maxInt(u32)),
        .max_tasks = std.math.maxInt(u32),
        .max_runs_per_task = std.math.maxInt(u32),
        .max_pending_inputs_per_task = limits.max_pending_inputs_per_task,
        .max_compacts_per_task = std.math.maxInt(u32),
        .max_commentary_segments_per_run = limits.max_commentary_segments_per_run,
        .max_file_refs_per_tool = limits.max_file_refs_per_tool,
        .max_file_changes_per_run = limits.max_file_changes_per_run,
        .max_ui_history_per_task = std.math.maxInt(u32),
        .max_workspace_bytes = limits.max_workspace_bytes,
        .max_task_title_bytes = limits.max_task_title_bytes,
        .max_user_message_bytes = limits.max_user_message_bytes,
        .max_attachments_per_run = limits.max_attachments_per_draft,
        .max_assistant_message_bytes = limits.max_assistant_message_bytes,
        .max_tool_field_bytes = limits.max_tool_field_bytes,
        .max_file_ref_field_bytes = limits.max_file_ref_field_bytes,
        .max_file_change_field_bytes = limits.max_file_change_field_bytes,
        .max_file_change_diff_bytes = limits.max_file_change_diff_bytes,
        .max_execution_model_bytes = models_contract.Limits.model_id_bytes,
        .max_terminal_diagnostic_bytes = limits.max_terminal_diagnostic_bytes,
    };
}

pub const Limits = struct {
    worker_count: usize = 4,
    queue_capacity: usize = 16,
    max_events_per_drain: usize = 64,
    max_event_drain_ns: u64 = 8 * std.time.ns_per_ms,
    max_tasks: usize = 50,
    max_workspace_list_bytes: usize = view_cache.blockByteLimit(.workspaces),
    max_scheduled_tasks: usize = 16,
    max_skill_assets: usize = 256,
    max_runs_per_task: usize = 16,
    max_pending_inputs_per_task: usize = 64,
    /// Transitions the Task driver takes for one Task in one pass before it
    /// moves on and asks for another wake (an admission under way always
    /// finishes first). The queue's own bound before the protocol.
    max_task_steps_per_pass: usize = 65,
    max_compacts_per_task: usize = 16,
    max_commentary_segments_per_run: usize = 256,
    // Must contain the maximum structural projection (every Task/Run/Compact
    // at capacity, including their eager terminal diagnostics) plus one full
    // assistant message; the budget test binds this floor exactly.
    max_projection_bytes: usize = 1536 * 1024,
    max_history_bytes: ?usize = null,
    max_workspace_bytes: usize = 16 * 1024,
    max_catalog_projection_bytes: usize = 64 * 1024,
    max_scheduled_task_projection_bytes: usize = 256 * 1024,
    max_catalog_skills: usize = 128,
    max_catalog_issues: usize = 128,
    max_skill_arguments: usize = 64,
    max_task_title_bytes: usize = 512,
    max_user_message_bytes: usize = 256 * 1024,
    max_attachments_per_draft: usize = default_attachment_count,
    max_attachment_display_name_bytes: usize = 512,
    max_attachment_file_bytes: usize = default_attachment_file_bytes,
    max_staged_attachment_bytes: usize = default_attachment_count * default_attachment_file_bytes,
    max_assistant_message_bytes: usize = 256 * 1024,
    max_tool_field_bytes: usize = 256 * 1024,
    max_file_refs_per_tool: usize = 32,
    max_file_ref_field_bytes: usize = 8192,
    max_file_changes_per_run: usize = 256,
    max_file_change_field_bytes: usize = 4096,
    max_file_change_diff_bytes: usize = 256 * 1024,
    max_file_preview_bytes: usize = 256 * 1024,
    max_file_preview_line_bytes: usize = 8192,
    max_file_preview_lines: usize = 5000,
    max_pending_ui_json_bytes: usize = 256 * 1024,
    max_pending_ui_requests: usize = 4,
    max_ui_history_per_task: usize = 8,
    max_terminal_diagnostic_bytes: usize = 512,
    // Full internal projection includes catalogs for all registered directories.
    // Scoped Bridge views retain their independently enforced transport bounds.
    max_snapshot_bytes: usize = 74 * 1024 * 1024,
};

// Single Runtime-owned production source. Agent validates these product
// limits against the official ABI ceilings at the dependency boundary.
pub const durable_budget: lifecycle.SessionOpenOptions.DurableBudget = .{
    .hard_bytes = 64 * 1024 * 1024,
    .soft_bytes = 36 * 1024 * 1024,
    .input_cap_bytes = 8 * 1024 * 1024,
    .provider_request_cap_bytes = 18 * 1024 * 1024,
    .provider_result_cap_bytes = 4 * 1024 * 1024,
    .tool_result_cap_bytes = 2 * 1024 * 1024,
    .mcp_result_cap_bytes = 2 * 1024 * 1024,
    .audit_reserve_bytes = 4096,
    .terminal_reserve_bytes = 1024,
};

pub const checkpoint_export_limits: lifecycle.CheckpointLimits = .{
    .hard_bytes = durable_budget.hard_bytes,
    .max_section_bytes = durable_budget.hard_bytes,
    // Core Read stores the complete image JSON as one checkpoint string.
    .max_string_bytes = std.base64.standard.Encoder.calcSize(lifecycle.multimodal_input_limits.max_image_raw_bytes) + 64 * 1024,
    .max_messages = 4096,
    .max_blocks_per_message = 256,
    .chunk_bytes = 256 * 1024,
};

test "the durable budget, checkpoint envelope and transient provider ceiling agree" {
    try std.testing.expectEqual(18 * 1024 * 1024, durable_budget.provider_request_cap_bytes);
    try std.testing.expectEqual(durable_budget.hard_bytes, checkpoint_export_limits.hard_bytes);
    try std.testing.expectEqual(durable_budget.hard_bytes, checkpoint_export_limits.max_section_bytes);
    try std.testing.expect(durable_budget.soft_bytes < durable_budget.hard_bytes - durable_budget.provider_request_cap_bytes - durable_budget.provider_result_cap_bytes);
    try std.testing.expect(16 * 1024 * 1024 < durable_budget.provider_request_cap_bytes);
    try std.testing.expect(durable_budget.provider_request_cap_bytes < 20_000_000);
}

pub const json_string_expansion: usize = 6;
// A pending request's raw JSON already contains the escaped arguments string.
// The snapshot retains arguments. Its bounded readable presentation shares the
// fixed overhead allowance; oversized summaries use the visible-args fallback.
pub const root_snapshot_overhead: usize = 1024 + 128 + product_task.max_shared_path_bytes;
pub const account_snapshot_text_bytes: usize =
    account_contract.Limits.account_id_bytes +
    account_contract.Limits.display_name_bytes +
    4 * account_contract.Limits.safe_diagnostic_bytes +
    12 * account_contract.Limits.decimal_bytes +
    (2 + account_contract.Limits.usage_history_days) *
        account_contract.Limits.calendar_date_bytes +
    account_contract.Limits.usage_history_days * 6 *
        account_contract.Limits.decimal_bytes;
pub const custom_provider_snapshot_text_bytes: usize =
    models_contract.Limits.custom_provider_entries *
    (models_contract.Limits.instance_id_bytes +
        models_contract.Limits.display_name_bytes +
        models_contract.Limits.base_url_bytes +
        models_contract.Limits.model_id_bytes +
        models_contract.Limits.custom_provider_model_entries *
            (models_contract.Limits.model_id_bytes +
                models_contract.Limits.model_display_name_bytes));
pub const account_snapshot_overhead: usize = 1024 +
    account_contract.Limits.usage_history_days * 192;
pub const model_metadata_snapshot_bytes: usize = 1024;
pub const custom_provider_snapshot_overhead: usize = 1024 +
    models_contract.Limits.custom_provider_entries * 256;
pub const task_snapshot_overhead: usize = 1024;
/// What a Task tells of the conversation it shares: fixed facts in its row and
/// its page, the shared folder's path when that is the trouble, and where in
/// the Task's history others wrote.
pub const shared_snapshot_overhead: usize = 1024 + product_task.max_shared_path_bytes + product_task.sharing.shown.max_segments * 128;
pub const scheduled_task_snapshot_overhead: usize = 1024;
pub const skill_snapshot_structure = skill_runtime.Runtime.snapshotStructureBounds();
// One output's entry in its Run: identity, flags, kind, place, decimal size
// and content version, at most 280 bytes of JSON beside its path. The path is
// projected text and belongs to the globally bounded projection. So does the
// name a renamed one had, and the key that name needs fits in what the two
// leave of it: a valid path has nothing JSON escapes.
pub const output_snapshot_overhead: usize = 288;
pub const run_snapshot_overhead: usize = 1024 + output_snapshot_overhead * lifecycle.max_outputs_per_run;
pub const commentary_segment_snapshot_overhead: usize = 3;
pub const compact_snapshot_overhead: usize = 512;
pub const catalog_snapshot_overhead: usize = 256;
pub const catalog_skill_snapshot_overhead = skill_snapshot_structure.catalog_skill;
pub const catalog_argument_snapshot_overhead = skill_snapshot_structure.argument;
pub const catalog_issue_snapshot_overhead: usize = 128;
/// Keys, decimal count and revision of a Run's Tool summary.
pub const tool_log_snapshot_overhead: usize = 128;
/// Non-text JSON of one Tool page entry: keys, flags, order and elapsed time.
pub const tool_snapshot_overhead: usize = 512;
// writeFileChanges emits at most this much non-projected JSON per collection
// and record. The global projection allowance below already pays six bytes for
// every retained text byte, so the record allowance only adds structure after
// removing that deliberate overestimate for the canonical ASCII product id.
pub const file_change_collection_snapshot_overhead: usize = 64;
pub const file_change_record_snapshot_overhead: usize = 251;
pub const file_change_min_display_path_bytes: usize = 1;
pub const file_change_id_min_bytes: usize = "change-1-1-1".len;
pub const file_change_id_next_bytes: usize = file_change_id_min_bytes + 1;
pub const file_change_id_remaining_bytes: usize = file_change_id_next_bytes + 1;
pub const one_digit_positive_values: usize = 9;
pub const two_digit_positive_values: usize = 90;
pub const file_change_min_id_capacity: usize =
    one_digit_positive_values * one_digit_positive_values * one_digit_positive_values;
pub const file_change_next_id_capacity: usize =
    3 * two_digit_positive_values * one_digit_positive_values * one_digit_positive_values;
pub const pending_ui_snapshot_overhead: usize = 8 * 1024;
comptime {
    if (product_task.max_permission_presentation_bytes > pending_ui_snapshot_overhead / 2)
        @compileError("readable permission presentation exceeds its snapshot allowance");
}
pub const ui_record_detail_capacity = if (builtin.is_test) task_test_state.ui_record_detail_capacity else 0;
pub const ui_record_snapshot_overhead: usize = 1024;

pub fn catalogSnapshotLimits(limits: Limits) catalog_snapshot.Limits {
    return .{
        .max_catalog_skills = limits.max_catalog_skills,
        .max_catalog_issues = limits.max_catalog_issues,
        .max_skill_arguments = limits.max_skill_arguments,
        .max_catalog_projection_bytes = limits.max_catalog_projection_bytes,
    };
}

pub fn accountFileChangeSnapshotTier(
    total: *usize,
    remaining_slots: *usize,
    remaining_projection: *usize,
    tier_capacity: usize,
    id_bytes: usize,
) bool {
    const projected_bytes = std.math.add(
        usize,
        id_bytes,
        file_change_min_display_path_bytes,
    ) catch return false;
    const count = @min(
        remaining_slots.*,
        @min(tier_capacity, remaining_projection.* / projected_bytes),
    );
    const id_escape_overestimate = std.math.mul(
        usize,
        id_bytes,
        json_string_expansion - 1,
    ) catch return false;
    if (id_escape_overestimate > file_change_record_snapshot_overhead)
        return false;
    total.* = std.math.add(
        usize,
        total.*,
        std.math.mul(
            usize,
            count,
            file_change_record_snapshot_overhead - id_escape_overestimate,
        ) catch return false,
    ) catch return false;
    remaining_slots.* -= count;
    remaining_projection.* -= count * projected_bytes;
    return true;
}

pub fn fileChangeSnapshotAdditionalBytes(limits: Limits) ?usize {
    const runs = std.math.mul(
        usize,
        limits.max_tasks,
        limits.max_runs_per_task,
    ) catch return null;
    var remaining_slots = std.math.mul(
        usize,
        runs,
        limits.max_file_changes_per_run,
    ) catch return null;
    // Tool records no longer enter any snapshot, so no Tool text is set aside
    // here; every projected byte may belong to a File Change instead.
    var remaining_projection = limits.max_projection_bytes;
    var total = std.math.mul(
        usize,
        runs,
        file_change_collection_snapshot_overhead,
    ) catch return null;

    // File change ids are exactly change-{task}-{generation}-{order}. Across
    // all live records only 9^3 ids can use three one-digit components, and
    // only 3*90*9^2 more can have exactly one two-digit component. All other
    // ids are at least two bytes longer than the absolute minimum. Restore
    // validates the same canonical identity before admitting persisted state.
    if (!accountFileChangeSnapshotTier(
        &total,
        &remaining_slots,
        &remaining_projection,
        file_change_min_id_capacity,
        file_change_id_min_bytes,
    )) return null;
    if (!accountFileChangeSnapshotTier(
        &total,
        &remaining_slots,
        &remaining_projection,
        file_change_next_id_capacity,
        file_change_id_next_bytes,
    )) return null;
    if (!accountFileChangeSnapshotTier(
        &total,
        &remaining_slots,
        &remaining_projection,
        remaining_slots,
        file_change_id_remaining_bytes,
    )) return null;
    return total;
}

pub fn pendingUiSnapshotBytes(limits: Limits) ?usize {
    return std.math.add(usize, limits.max_pending_ui_json_bytes, pending_ui_snapshot_overhead) catch null;
}

// Size the internal reserve for newly admitted collections. Restore preserves
// eligible historical records beyond these admission quotas. The scoped view
// writer checks the actual encoded size of every restored view.
pub fn admittedSnapshotBudgetBytes(limits: Limits) ?usize {
    // The 6x bound also covers raw + readable Bash text: readable fields are
    // emitted only from valid JSON. Its raw re-encoding and selected decoded
    // strings each fit 3x source bytes (including the "***" redaction marker).
    // JSON control escapes already occupy bytes in that source; they cannot
    // independently incur another 6x expansion in the decoded representation.
    var total = std.math.mul(usize, limits.max_projection_bytes, json_string_expansion) catch return null;
    // MCP management and installation cards project the same bounded registry.
    // Count their shared strings in the registry expansion below, rather than
    // reserving another full registry for the secret-free installation subset.
    // The extra allowance is for the installation envelope and notice.
    total = std.math.add(usize, total, 4096) catch return null;
    // The connectors' names go out on every page, beside the management block
    // that has them too. A server's stored record is longer than its entry
    // here, so the registry bounds the list.
    total = std.math.add(
        usize,
        total,
        std.math.mul(
            usize,
            mcp_configuration.max_store_bytes,
            json_string_expansion,
        ) catch return null,
    ) catch return null;
    total = std.math.add(
        usize,
        total,
        std.math.mul(
            usize,
            mcp_configuration.max_store_bytes,
            json_string_expansion,
        ) catch return null,
    ) catch return null;
    total = std.math.add(
        usize,
        total,
        std.math.mul(
            usize,
            limits.max_scheduled_task_projection_bytes,
            json_string_expansion,
        ) catch return null,
    ) catch return null;
    total = std.math.add(usize, total, root_snapshot_overhead) catch return null;
    total = std.math.add(
        usize,
        total,
        std.math.mul(
            usize,
            account_snapshot_text_bytes,
            json_string_expansion,
        ) catch return null,
    ) catch return null;
    total = std.math.add(usize, total, account_snapshot_overhead) catch
        return null;
    total = std.math.add(
        usize,
        total,
        std.math.mul(
            usize,
            custom_provider_snapshot_text_bytes,
            json_string_expansion,
        ) catch return null,
    ) catch return null;
    total = std.math.add(usize, total, custom_provider_snapshot_overhead) catch
        return null;
    total = std.math.add(usize, total, limits.max_workspace_list_bytes) catch return null;
    total = std.math.add(
        usize,
        total,
        std.math.mul(usize, limits.max_tasks, task_snapshot_overhead + shared_snapshot_overhead) catch return null,
    ) catch return null;
    total = std.math.add(
        usize,
        total,
        std.math.mul(
            usize,
            limits.max_scheduled_tasks,
            scheduled_task_snapshot_overhead,
        ) catch return null,
    ) catch return null;
    const catalog_skill_structure = std.math.add(
        usize,
        catalog_skill_snapshot_overhead,
        std.math.mul(
            usize,
            limits.max_skill_arguments,
            catalog_argument_snapshot_overhead,
        ) catch return null,
    ) catch return null;
    const catalog_structure = std.math.add(
        usize,
        catalog_snapshot_overhead,
        std.math.add(
            usize,
            std.math.mul(
                usize,
                limits.max_catalog_skills,
                catalog_skill_structure,
            ) catch return null,
            std.math.mul(
                usize,
                limits.max_catalog_issues,
                catalog_issue_snapshot_overhead,
            ) catch return null,
        ) catch return null,
    ) catch return null;
    total = std.math.add(
        usize,
        total,
        std.math.mul(
            usize,
            limits.max_tasks,
            catalog_structure,
        ) catch return null,
    ) catch return null;
    const runs = std.math.mul(usize, limits.max_tasks, limits.max_runs_per_task) catch return null;
    total = std.math.add(
        usize,
        total,
        std.math.mul(usize, runs, run_snapshot_overhead) catch return null,
    ) catch return null;
    total = std.math.add(
        usize,
        total,
        fileChangeSnapshotAdditionalBytes(limits) orelse return null,
    ) catch return null;
    const commentary_segments = std.math.mul(
        usize,
        runs,
        limits.max_commentary_segments_per_run,
    ) catch return null;
    total = std.math.add(
        usize,
        total,
        std.math.mul(
            usize,
            commentary_segments,
            commentary_segment_snapshot_overhead,
        ) catch return null,
    ) catch return null;
    const compacts = std.math.mul(
        usize,
        limits.max_tasks,
        limits.max_compacts_per_task,
    ) catch return null;
    total = std.math.add(
        usize,
        total,
        std.math.mul(usize, compacts, compact_snapshot_overhead) catch return null,
    ) catch return null;
    // A Run carries only its fixed-size Tool summary; the running Tool name is
    // projected text already paid for above. Range pages add each Run's file
    // reference index, bounded per page by the block limit, never here.
    total = std.math.add(
        usize,
        total,
        std.math.mul(usize, runs, tool_log_snapshot_overhead) catch return null,
    ) catch return null;
    const pending_ui = pendingUiSnapshotBytes(limits) orelse return null;
    total = std.math.add(
        usize,
        total,
        std.math.mul(usize, limits.max_pending_ui_requests, pending_ui) catch return null,
    ) catch return null;
    const ui_record = std.math.add(
        usize,
        std.math.mul(usize, ui_record_detail_capacity, json_string_expansion) catch return null,
        ui_record_snapshot_overhead,
    ) catch return null;
    const ui_records = std.math.mul(
        usize,
        limits.max_tasks,
        limits.max_ui_history_per_task,
    ) catch return null;
    total = std.math.add(
        usize,
        total,
        std.math.mul(usize, ui_records, ui_record) catch return null,
    ) catch return null;
    return total;
}
