//! Test-only history bindings and observation. Never imported by Product code.
const std = @import("std");
const sql = @import("metawork_storage_sql");
pub const schema = @import("product_control_history_schema");
pub const wire = @import("product_task_persistence");

pub const limits: wire.Limits = .{
    .max_workspaces = 16,
    .max_tasks = 50,
    .max_runs_per_task = 16,
    .max_compacts_per_task = 16,
    .max_commentary_segments_per_run = 256,
    .max_file_refs_per_tool = 32,
    .max_file_changes_per_run = 256,
    .max_ui_history_per_task = 8,
    .max_workspace_bytes = 16 * 1024,
    .max_task_title_bytes = 512,
    .max_user_message_bytes = 64 * 1024,
    .max_assistant_message_bytes = 256 * 1024,
    .max_tool_field_bytes = 256 * 1024,
    .max_file_ref_field_bytes = 8192,
    .max_execution_model_bytes = 512,
    .max_terminal_diagnostic_bytes = 512,
};

pub const digest_key: schema.codec.DigestKey = "history-test-key".*;

pub fn fixture(allocator: std.mem.Allocator) !wire.StateWire {
    const state = try std.json.parseFromSliceLeaky(wire.StateWire, allocator, @embedFile("history_schema_full.json"), .{ .allocate = .alloc_always });
    if (try wire.validateCandidate(allocator, &state, limits) != null) return error.InvalidFixture;
    return state;
}

pub fn parameterBytes(items: []const sql.Mutation) usize {
    var bytes: usize = 0;
    for (items) |mutation| for (mutation.statement.params) |value| {
        bytes += switch (value) {
            .blob, .text => |data| data.len,
            else => 0,
        };
    };
    return bytes;
}

/// Columns a migration added, by the version that added them. Writing
/// today's rows into a store stopped at an earlier version has to leave them
/// out, exactly as the build that wrote that store would have. A migration
/// that only changes a constraint adds nothing here.
const added_columns = [_]struct { column: []const u8, version: usize }{
    .{ .column = "started_by_json", .version = 46 },
    .{ .column = "media_jobs_json", .version = 43 },
    .{ .column = "context_compacted", .version = 38 },
    .{ .column = "title_by_user", .version = 44 },
    .{ .column = "share_state", .version = 42 },
    .{ .column = "shared_session_id", .version = 42 },
    .{ .column = "share_origin", .version = 42 },
    .{ .column = "share_root", .version = 42 },
    .{ .column = "share_published", .version = 42 },
    .{ .column = "share_deleting", .version = 42 },
    .{ .column = "synced_title", .version = 42 },
    .{ .column = "synced_archived", .version = 42 },
    .{ .column = "own_content_id", .version = 42 },
    .{ .column = "own_count", .version = 42 },
    .{ .column = "own_tail_digest", .version = 42 },
    .{ .column = "checkpoint_told_run_id", .version = 42 },
    .{ .column = "checkpoint_told_compact_id", .version = 42 },
    .{ .column = "shared_copy", .version = 42 },
    .{ .column = "reasoning_effort", .version = 39 },
    .{ .column = "updated_output_contents_json", .version = 35 },
    .{ .column = "mcp_tool_name", .version = 34 },
    .{ .column = "checkpoint_context_source_id", .version = 33 },
    .{ .column = "checkpoint_context_used_tokens", .version = 33 },
    .{ .column = "checkpoint_context_window_tokens", .version = 33 },
    .{ .column = "checkpoint_message_count", .version = 32 },
    .{ .column = "recovery_source_run_id", .version = 31 },
    .{ .column = "execution_loss", .version = 31 },
    .{ .column = "core_received_input", .version = 31 },
    .{ .column = "unfinished_tool_names_json", .version = 31 },
    .{ .column = "owned_task_floor", .version = 23 },
    .{ .column = "environment_fault_json", .version = 22 },
    .{ .column = "pinned", .version = 21 },
    .{ .column = "project_pinned", .version = 21 },
    .{ .column = "last_live_profile_run_id", .version = 19 },
    .{ .column = "after_output_count", .version = 18 },
    .{ .column = "model_error_json", .version = 2 },
    .{ .column = "conversation_position", .version = 10 },
    .{ .column = "superseded_by_run_id", .version = 10 },
    .{ .column = "compact_boundary", .version = 10 },
    .{ .column = "updated_output_ids_json", .version = 11 },
    .{ .column = "project_id", .version = 12 },
    .{ .column = "handoff_json", .version = 15 },
    .{ .column = "creation_receipt", .version = 15 },
};

/// Writes today's rows into a store migrated only through `version`, which is
/// what a store written by an older build looks like.
pub fn insertAtVersion(
    a: std.mem.Allocator,
    database: sql.Database,
    state: wire.StateWire,
    version: usize,
) !void {
    const rows = try schema.codec.rowsFor(a, state, .{}, limits, &digest_key);
    var mutations: std.ArrayList(sql.Mutation) = .empty;
    for (rows) |row| {
        var columns: std.ArrayList(u8) = .empty;
        var markers: std.ArrayList(u8) = .empty;
        var params: std.ArrayList(sql.Value) = .empty;
        for (row.columns, row.values) |column, value| {
            const legacy_project_entry = version < 12 and std.mem.eql(u8, column, "project_entry");
            if (legacy_project_entry and version < 3) continue;
            var later = false;
            for (added_columns) |added| {
                if (std.mem.eql(u8, column, added.column) and added.version > version) later = true;
            }
            if (later) continue;
            if (params.items.len != 0) {
                try columns.append(a, ',');
                try markers.append(a, ',');
            }
            try columns.appendSlice(a, if (legacy_project_entry) "project_removed" else column);
            try params.append(a, if (legacy_project_entry) .{ .integer = 1 - value.integer } else value);
            try markers.appendSlice(a, try std.fmt.allocPrint(a, "?{d}", .{params.items.len}));
        }
        try mutations.append(a, .{ .statement = .{
            .sql = try std.fmt.allocPrint(a, "INSERT INTO {s}({s}) VALUES({s})", .{ row.table, columns.items, markers.items }),
            .params = params.items,
        } });
    }
    try std.testing.expectEqual(sql.MutationOutcome.committed, database.mutate(mutations.items));
}
