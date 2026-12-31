//! Transition T9, registered as 旧任务和旧计划的推理强度 in
//! docs/transition-compatibility.md: up to 0.3.11 every Task and plan on a
//! model ran at the effort last chosen for that model, and stored none of its
//! own. The first start of a version that stores one gives each of them that
//! effort, or `unset` when nobody chose one, so the upgrade changes no
//! effort. After it nothing is left without one, and later starts find
//! nothing to do.
//!
//! What cannot be written stays as it was, counts as `unset` meanwhile, and
//! is tried again at the next start.
//!
//! Remove when: 90 days have passed since the first release that stores an
//! effort, and two more releases are out after it (a suggestion; the user
//! decides).
//! Upgrading from 0.3.7–0.3.11 after removal: Tasks and plans count as never
//! chosen, and run at the model's default.
//! Remove together: this file; its export in src/product/control.zig and
//! `decodeReasoningEfforts` in src/product/models.zig, with their imports in
//! build.zig; its use in src/app/stores.zig and src/app/history_store.zig;
//! its tests in src/app/earlier_reasoning_efforts_test.zig, imported in
//! src/app.zig; the event `storage.upgrade_failed`; its guard in
//! scripts/architecture-boundaries.test.mjs.

const std = @import("std");
const sql = @import("product_control_history_schema").sql;
const models = @import("metawork_product_models");
const models_contract = @import("metawork_product_models_contract");
const schedule = @import("product_schedule_persistence");
const Limits = @import("product_control_runtime").Limits;

/// What was last chosen for each model when this process started. The
/// default is nothing: there is no file, or it is damaged and Models sets it
/// aside.
pub const EarlierReasoningEfforts = struct {
    /// `reasoning-efforts.json` as it is on disk, and what it lists.
    file: []const u8 = "{\"entries\":[]}",
    entries: []const models_contract.RememberedReasoningEffort = &.{},

    /// Models takes no larger file.
    pub const max_file_bytes = 64 * 1024;

    /// Borrows `file`, and leaves its own memory to `arena`.
    pub fn init(arena: std.mem.Allocator, file: []const u8) std.mem.Allocator.Error!EarlierReasoningEfforts {
        const entries = models.decodeReasoningEfforts(arena, file) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else .{};
        return .{ .file = file, .entries = entries.items };
    }

    /// One statement, one transaction, before the history is loaded. `cause`
    /// is why it failed, where the database knows.
    pub fn fillTasks(self: EarlierReasoningEfforts, database: sql.Database, cause: *?anyerror) sql.MutationOutcome {
        return database.mutateChunksReporting(&.{&.{.{ .statement = .{
            .sql =
            \\UPDATE tasks SET reasoning_effort=COALESCE((
            \\  SELECT json_extract(entry.value,'$.effort') FROM json_each(?1,'$.entries') entry
            \\  WHERE json_extract(entry.value,'$.source_id')=json_extract(model_intent_json,'$.source_id')
            \\    AND json_extract(entry.value,'$.model_id')=json_extract(model_intent_json,'$.model_id')
            \\),'unset') WHERE reasoning_effort IS NULL
            ,
            .params = &.{.{ .text = self.file }},
        } }}}, cause);
    }

    /// The plan file `bytes` with every plan's effort in it, owned by the
    /// caller. Null when each has one already, or when the file is damaged
    /// and Schedule sets it aside.
    pub fn fillPlans(self: EarlierReasoningEfforts, allocator: std.mem.Allocator, bytes: []const u8) !?[]u8 {
        const limits: Limits = .{};
        var store = schedule.decode(allocator, bytes, .{
            .max_items = limits.max_scheduled_tasks,
            .max_projection_bytes = limits.max_scheduled_task_projection_bytes,
        }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        defer store.deinit();
        var filled = false;
        for (store.items) |*slot| {
            const binding = if (slot.*) |*item| &item.binding else continue;
            if (binding.reasoning_effort != null) continue;
            const metask = std.mem.eql(u8, binding.source_id, models_contract.metask_source_id);
            binding.reasoning_effort = .of(if (metask) models_contract.rememberedReasoningEffort(self.entries, binding.model_id) else null);
            filled = true;
        }
        if (!filled) return null;
        const buffer = try allocator.alloc(u8, schedule.max_store_bytes);
        defer allocator.free(buffer);
        return try allocator.dupe(u8, try schedule.encode(buffer, &store));
    }
};
