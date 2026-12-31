//! Transition T9 (src/product/control/earlier_reasoning_efforts.zig) as a
//! start runs it, on the history, the plans and the table an earlier version
//! left. Removed with it.

const std = @import("std");
const log = @import("metawork_log_contract");
const product_control = @import("metawork_product_control");
const history = @import("metawork_product_task").history;
const schedule_persistence = @import("product_schedule_persistence");
const models_contract = @import("metawork_product_models_contract");
const config_file = @import("config_file");
const fs_engine = @import("metawork_fs_engine");
const ConfigFiles = @import("config_files.zig").ConfigFiles;
const app_stores = @import("stores.zig");
const history_store = @import("history_store.zig");

const testing = std.testing;
const io = std.testing.io;
const Kept = models_contract.KeptReasoningEffort;

/// A Task or a plan: its model, and the effort it stores.
const Entry = struct { source: []const u8 = "metask", model: ?[]const u8, effort: ?Kept = null };

const custom = "custom-provider-11111111111111111111111111111111";
const entries = [_]Entry{
    .{ .model = "kimi" },
    .{ .model = "glm" },
    .{ .source = custom, .model = "kimi" },
    // What this version stored itself stays, chosen or not.
    .{ .model = "kimi", .effort = .high },
    .{ .model = "kimi", .effort = .unset },
};
/// A Task from before Tasks stored a model.
const tasks = entries ++ [_]Entry{.{ .model = null }};

const table =
    \\{"schema":1,"entries":[{"source_id":"metask","model_id":"kimi","effort":"low"},{"source_id":"metask","model_id":"deepseek","effort":"max"}]}
;
const unfilled = [_]?Kept{ null, null, null, .high, .unset };
const chosen = [_]?Kept{ .low, .unset, .unset, .high, .unset };
const nobody_chose = [_]?Kept{ .unset, .unset, .unset, .high, .unset };

/// The data directory an earlier version left, one start at a time.
const Site = struct {
    temporary: std.testing.TmpDir,
    fixture: app_stores.testing.Fixture,
    engine: fs_engine.Engine,
    records: log.testing.Records,

    fn init(self: *Site) !void {
        self.temporary = std.testing.tmpDir(.{});
        errdefer self.temporary.cleanup();
        try self.fixture.init(&self.temporary);
        errdefer self.fixture.deinit();
        self.engine.init(io);
        self.records = .{ .only = .@"storage.upgrade_failed" };
        try self.writeTasks();
        try self.writePlans();
    }

    fn deinit(self: *Site) void {
        self.fixture.deinit();
        self.temporary.cleanup();
    }

    fn writeTasks(self: *Site) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try std.Io.Dir.cwd().createDirPath(io, self.fixture.paths.workbenchDir());
        var store = try self.openHistory();
        defer store.deinit();
        var published = (try store.load(testing.allocator, 1)).?;
        published.deinit();
        const state = try history_store.testHistory(arena.allocator(), tasks.len, 1, "words");
        for (state.tasks, tasks) |*task, entry| {
            task.model_intent = if (entry.model) |model| .{ .source_id = entry.source, .model_id = model, .revision = 1 } else null;
            task.reasoning_effort = if (entry.effort) |effort| @tagName(effort) else null;
        }
        var candidate: history.Candidate = .{ .value = state };
        try testing.expectEqual(history.Commit.committed, store.commit(&candidate, true));
    }

    /// As 0.3.11 writes them, and one of this version among them.
    fn writePlans(self: *Site) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var items: std.ArrayList(u8) = .empty;
        for (entries, 1..) |entry, id| try items.print(a,
            \\{s}{{"id":{d},"epoch":1,"title":"Plan","binding":{{"model_ref":{{"source_id":"{s}","model_id":"{s}"}},"source_generation":1,"protocol":"anthropic_messages"{s}}},"permission_profile":"approval_required","input":{{"kind":"text","text":"Inspect"}},"recurrence":{{"kind":"once","at_unix_seconds":2000}},"enabled":true,"health":"ready","failure_reason":null,"next_run_at_unix_seconds":2000,"occurrences":[]}}
        , .{
            if (id == 1) "" else ",",
            id,
            entry.source,
            entry.model.?,
            if (entry.effort) |effort| try std.fmt.allocPrint(a, ",\"reasoning_effort\":\"{t}\"", .{effort}) else "",
        });
        try self.write(.scheduled_tasks, try std.fmt.allocPrint(a, "{{\"schema_version\":1,\"next_id\":{d},\"items\":[{s}]}}", .{ entries.len + 1, items.items }));
    }

    fn settings(self: *Site) !std.Io.Dir {
        return std.Io.Dir.openDirAbsolute(io, (try self.configs().file(.scheduled_tasks)).directory, .{});
    }

    fn write(self: *Site, config: config_file.Config, bytes: []const u8) !void {
        const dir = try self.settings();
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = config.fileName(), .data = bytes });
    }

    fn read(self: *Site, config: config_file.Config) ![]u8 {
        const dir = try self.settings();
        defer dir.close(io);
        return dir.readFileAlloc(io, config.fileName(), testing.allocator, .limited(64 * 1024));
    }

    fn configs(self: *Site) ConfigFiles {
        return .init(io, self.engine.files(0), null, &self.fixture.paths.directories);
    }

    fn openHistory(self: *Site) !history_store.Store {
        return .init(io, testing.allocator, self.fixture.paths.workbenchDir());
    }

    /// One start, and what it hands over: `task_efforts` and `plan_efforts`
    /// for the entries, in their order.
    fn start(self: *Site, files: *const ConfigFiles, task_efforts: []const ?Kept, plan_efforts: []const ?Kept) !void {
        var stores: app_stores.Stores = undefined;
        stores.init(io, testing.allocator, &self.fixture.paths, self.records.sink(), files);
        defer stores.deinit();
        try testing.expect(!stores.task_restore_failed);
        try expectTasks(stores.task_restored_history.?, task_efforts);
        try testing.expectEqual(null, stores.scheduled_task_restore_error);
        try expectPlans(stores.scheduled_task_restored_bytes.?, plan_efforts);
    }

    /// What the disk holds, which no start needs to have handed over.
    fn expectDisk(self: *Site, task_efforts: []const ?Kept, plan_efforts: []const ?Kept) !void {
        {
            var store = try self.openHistory();
            defer store.deinit();
            var restored = (try store.load(testing.allocator, 1)).?;
            defer restored.deinit();
            try expectTasks(restored, task_efforts);
        }
        const bytes = try self.read(.scheduled_tasks);
        defer testing.allocator.free(bytes);
        try expectPlans(bytes, plan_efforts);
    }
};

fn expectTasks(restored: history.RecoveredState, efforts: []const ?Kept) !void {
    try testing.expectEqual(tasks.len, restored.value.tasks.len);
    for (restored.value.tasks[0..efforts.len], efforts, 1..) |task, effort, id| {
        try testing.expectEqual(id, task.id);
        try testing.expectEqual(effort, stored(task));
    }
    // Nobody can have chosen one for a model no Task names.
    try testing.expectEqual(if (efforts[0] == null) @as(?Kept, null) else .unset, stored(restored.value.tasks[tasks.len - 1]));
}

fn stored(task: history.TaskWire) ?Kept {
    return std.meta.stringToEnum(Kept, task.reasoning_effort orelse return null).?;
}

fn expectPlans(bytes: []const u8, efforts: []const ?Kept) !void {
    var plans = try schedule_persistence.decode(testing.allocator, bytes, .{ .max_items = entries.len, .max_projection_bytes = 16 * 1024 });
    defer plans.deinit();
    for (efforts, 1..) |effort, id| try testing.expectEqual(effort, plans.find(id).?.binding.reasoning_effort);
}

test "the first start after the upgrade gives old Tasks and plans what was last chosen for their model, once" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();
    try site.write(.reasoning_efforts, table);
    try site.expectDisk(&unfilled, &unfilled);
    const files = site.configs();
    try site.start(&files, &chosen, &chosen);
    try site.expectDisk(&chosen, &chosen);
    // What is chosen from now on is for new Tasks.
    try site.write(.reasoning_efforts,
        \\{"schema":1,"entries":[{"source_id":"metask","model_id":"kimi","effort":"max"},{"source_id":"metask","model_id":"glm","effort":"max"}]}
    );
    const before = try site.read(.scheduled_tasks);
    defer testing.allocator.free(before);
    try site.start(&files, &chosen, &chosen);
    const after = try site.read(.scheduled_tasks);
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expectEqual(0, site.records.count);
}

test "old Tasks and plans count as never chosen where no choice is stored, or its file is damaged" {
    for ([_]?[]const u8{ null, "", "{\"schema\":1,", "{\"schema\":2,\"entries\":[]}", table ++ " " ** product_control.EarlierReasoningEfforts.max_file_bytes }) |bytes| {
        var site: Site = undefined;
        try site.init();
        defer site.deinit();
        if (bytes) |damaged| try site.write(.reasoning_efforts, damaged);
        const files = site.configs();
        try site.start(&files, &nobody_chose, &nobody_chose);
        try site.expectDisk(&nobody_chose, &nobody_chose);
        // Models sets a damaged file aside, not this.
        if (bytes) |damaged| {
            const dir = try site.settings();
            defer dir.close(io);
            try testing.expectEqual(damaged.len, (try dir.statFile(io, config_file.Config.reasoning_efforts.fileName(), .{})).size);
        }
    }
}

test "old Tasks and plans wait for a start that can read what was chosen" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();
    try site.write(.reasoning_efforts, table);
    const files = site.configs();
    {
        const dir = try site.settings();
        defer dir.close(io);
        var held: config_file.testing.Unreadable = try .hold(dir, config_file.Config.reasoning_efforts.fileName());
        defer held.release();
        try site.start(&files, &unfilled, &unfilled);
    }
    try site.expectDisk(&unfilled, &unfilled);
    try site.start(&files, &chosen, &chosen);
    try testing.expectEqual(0, site.records.count);
}

test "plans that cannot be written are handed over as they were, and filled at the next start" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();
    try site.write(.reasoning_efforts, table);
    var files = site.configs();
    const writable = try files.file(.scheduled_tasks);
    files.places.set(.scheduled_tasks, config_file.testing.unwritten(writable));
    try site.start(&files, &chosen, &unfilled);
    try testing.expectEqual(1, site.records.count);
    try site.records.expect(0, .@"storage.upgrade_failed", .warn, .{ .store = "schedules", .@"error" = "PersistenceOutcomeUnknown", .origin = "unknown" });
    files.places.set(.scheduled_tasks, writable);
    try site.start(&files, &chosen, &chosen);
    try testing.expectEqual(1, site.records.count);
}

test "a history that cannot be filled is taken as it was, takes writes, and is filled at the next start" {
    for ([_]@FieldType(history_store.Store, "efforts_fault"){ .failed, .unknown }) |fault| {
        var site: Site = undefined;
        try site.init();
        defer site.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const efforts: product_control.EarlierReasoningEfforts = try .init(arena.allocator(), table);
        {
            var store = try site.openHistory();
            defer store.deinit();
            store.earlier_efforts = efforts;
            store.efforts_fault = fault;
            var restored = (try store.load(testing.allocator, 1)).?;
            defer restored.deinit();
            // Without an answer to its commit, the disk says which it was.
            try expectTasks(restored, if (fault == .failed) &unfilled else &chosen);
            try testing.expect(store.efforts_failure != null);
            restored.value.tasks[0].title = "renamed";
            var candidate: history.Candidate = .{ .value = restored.value, .preserved = restored.preserved };
            try testing.expectEqual(history.Commit.committed, store.commit(&candidate, true));
        }
        var store = try site.openHistory();
        defer store.deinit();
        store.earlier_efforts = efforts;
        var restored = (try store.load(testing.allocator, 1)).?;
        defer restored.deinit();
        try expectTasks(restored, &chosen);
        try testing.expectEqualStrings("renamed", restored.value.tasks[0].title);
        try testing.expectEqual(null, store.efforts_failure);
    }
}
