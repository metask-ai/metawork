const std = @import("std");
const log = @import("metawork_log_contract");
const product_control = @import("metawork_product_control");
const schedule_persistence = @import("product_schedule_persistence");
const mcp_configuration = @import("metawork_product_mcp").contract;
const mcp_platform = @import("metawork_mcp_platform");
const skill_enablement = @import("metawork_product_skill").enablement;
const skill_management = @import("metawork_product_skill").management;
const product_task = @import("metawork_product_task");
const history_store = @import("history_store.zig");
const app_paths = @import("paths.zig");

fn openFailureOrigin(err: anyerror) log.Origin {
    return switch (err) {
        error.StorageFull,
        error.NoSpaceLeft,
        error.DiskQuota,
        error.Busy,
        error.WriterAlreadyActive,
        error.DirectoryUnavailable,
        error.PathUnavailable,
        error.OpenFailed,
        error.AccessDenied,
        error.PermissionDenied,
        error.ReadOnlyFileSystem,
        error.DeviceBusy,
        error.FileNotFound,
        error.NotDir,
        => .environment,
        error.VersionUnknown => .user,
        error.InvalidMigrations, error.MigrationFailed, error.InvalidTarget, error.OutOfMemory => .internal,
        error.Corrupt, error.MigrationMismatch, error.MigrationOutcomeUnknown, error.ProfileMismatch => .unknown,
        else => .unknown,
    };
}

fn recordOpenFailure(sink: ?log.Sink, store: log.Store, err: anyerror) void {
    if (sink) |observer| observer.record(.@"error", .@"storage.open_failed", .{
        .store = store,
        .@"error" = err,
        .origin = openFailureOrigin(err),
    });
}

fn openedOrNull(sink: ?log.Sink, store: log.Store, result: anytype) ?@typeInfo(@TypeOf(result)).error_union.payload {
    return result catch |err| {
        recordOpenFailure(sink, store, err);
        return null;
    };
}

pub const Stores = struct {
    allocator: std.mem.Allocator = undefined,
    automatic_workspace_configuration: ?product_control.AutomaticWorkspaceRootConfigurationFileStore = null,
    mcp_configuration: ?mcp_configuration.FileStore = null,
    task: ?history_store.Store = null,
    task_restore_failed: bool = true,
    task_restored_history: ?product_task.history.RecoveredState = null,
    checkpoint: ?product_task.checkpoint_store.FileStore = null,
    checkpoint_open_failed: bool = true,
    attachments: ?product_control.AttachmentFileStore = null,
    file_change: ?product_task.file_change_store.FileStore = null,
    scheduled_task: ?schedule_persistence.FileStore = null,
    scheduled_task_restore_failed: bool = true,
    scheduled_task_restored_bytes: ?[]u8 = null,
    skill_management: ?skill_management.FileStore = null,
    skill_management_restore_failed: bool = true,
    skill_management_restored_bytes: ?[]u8 = null,
    skill_enablement: ?skill_enablement.FileStore = null,
    skill_enablement_restore_failed: bool = true,
    skill_enablement_restored_bytes: ?[]u8 = null,

    pub fn init(
        self: *Stores,
        io: std.Io,
        allocator: std.mem.Allocator,
        paths: *const app_paths.Paths,
        sink: ?log.Sink,
    ) void {
        self.* = .{ .allocator = allocator };

        self.automatic_workspace_configuration =
            openedOrNull(sink, .workbench_config, product_control.AutomaticWorkspaceRootConfigurationFileStore.init(
                io,
                paths.workbenchDir(),
            ));
        self.mcp_configuration = openedOrNull(sink, .mcp_configuration, mcp_configuration.FileStore.init(
            io,
            paths.mcpDir(),
        ));
        if (self.mcp_configuration) |*store| store.quarantine_move = mcp_platform.quarantineMove();

        self.task = openedOrNull(sink, .history, history_store.Store.init(io, allocator, paths.workbenchDir()));
        self.task_restore_failed = self.task == null;
        self.task_restored_history = if (self.task) |*store|
            store.load(allocator) catch |err| failed: {
                self.task_restore_failed = true;
                recordOpenFailure(sink, .history, err);
                break :failed null;
            }
        else
            null;

        // Lock order: Task history, checkpoints, attachments, then file changes.
        self.checkpoint = openedOrNull(sink, .checkpoints, product_task.checkpoint_store.FileStore.init(
            io,
            paths.checkpointsDir(),
        ));
        self.checkpoint_open_failed = self.checkpoint == null;

        self.attachments = openedOrNull(sink, .attachments, product_control.AttachmentFileStore.init(io, allocator, paths.attachmentsDir()));

        self.file_change = openedOrNull(sink, .file_changes, product_task.file_change_store.FileStore.init(
            io,
            paths.fileChangeBlobsDir(),
        ));

        self.scheduled_task = openedOrNull(sink, .schedules, schedule_persistence.FileStore.init(
            io,
            paths.workbenchDir(),
        ));
        self.scheduled_task_restore_failed = self.scheduled_task == null;
        self.scheduled_task_restored_bytes = if (self.scheduled_task) |*store|
            store.loadAlloc(allocator) catch |err| failed: {
                self.scheduled_task_restore_failed = true;
                recordOpenFailure(sink, .schedules, err);
                break :failed null;
            }
        else
            null;

        self.skill_management = openedOrNull(sink, .skills, skill_management.FileStore.init(
            io,
            paths.workbenchDir(),
        ));
        self.skill_management_restore_failed = self.skill_management == null;
        self.skill_management_restored_bytes = if (self.skill_management) |*store|
            store.loadAlloc(allocator) catch |err| failed: {
                self.skill_management_restore_failed = true;
                recordOpenFailure(sink, .skills, err);
                break :failed null;
            }
        else
            null;

        self.skill_enablement = openedOrNull(sink, .skills, skill_enablement.FileStore.init(
            io,
            paths.workbenchDir(),
        ));
        self.skill_enablement_restore_failed = self.skill_enablement == null;
        self.skill_enablement_restored_bytes = if (self.skill_enablement) |*store|
            store.loadAlloc(allocator) catch |err| failed: {
                self.skill_enablement_restore_failed = true;
                recordOpenFailure(sink, .skills, err);
                break :failed null;
            }
        else
            null;
    }

    pub fn deinit(self: *Stores) void {
        const allocator = self.allocator;
        if (self.skill_enablement_restored_bytes) |bytes| self.allocator.free(bytes);
        if (self.skill_enablement) |*store| store.deinit();
        if (self.skill_management_restored_bytes) |bytes| self.allocator.free(bytes);
        if (self.skill_management) |*store| store.deinit();
        if (self.scheduled_task_restored_bytes) |bytes| self.allocator.free(bytes);
        if (self.scheduled_task) |*store| store.deinit();
        if (self.task_restored_history) |*restored| restored.deinit();
        if (self.file_change) |*store| store.deinit();
        if (self.attachments) |*store| store.deinit();
        if (self.checkpoint) |*store| store.deinit();
        if (self.task) |*store| store.deinit();
        if (self.mcp_configuration) |*store| store.deinit();
        if (self.automatic_workspace_configuration) |*store| store.deinit();
        self.* = .{ .allocator = allocator };
    }

    pub fn releaseTaskRestore(self: *Stores) void {
        if (self.task_restored_history) |*restored| restored.deinit();
        self.task_restored_history = null;
    }
};

pub fn commitScheduledTaskStore(
    context: ?*anyopaque,
    bytes: []const u8,
) product_control.SchedulePersistenceCommit {
    const store: *schedule_persistence.FileStore = @ptrCast(
        @alignCast(context orelse return .failed),
    );
    store.commit(bytes) catch |err| return switch (err) {
        error.PersistenceOutcomeUnknown => .outcome_unknown,
        else => .failed,
    };
    return .committed;
}

pub fn recoverScheduledTaskStore(
    context: ?*anyopaque,
    bytes: []const u8,
) product_control.SchedulePersistenceCommit {
    const store: *schedule_persistence.FileStore = @ptrCast(
        @alignCast(context orelse return .failed),
    );
    store.recover(bytes) catch |err| return switch (err) {
        error.PersistenceOutcomeUnknown => .outcome_unknown,
        else => .failed,
    };
    return .committed;
}

pub fn takeTaskRestore(context: ?*anyopaque) anyerror!?product_task.history.RecoveredState {
    const stores: *Stores = @ptrCast(@alignCast(context.?));
    const restored = stores.task_restored_history;
    stores.task_restored_history = null;
    return restored;
}

pub fn taskStoreCredentials(context: ?*anyopaque, values: []const []const u8, complete: bool, scrub: product_task.history.CredentialScrub) product_task.history.CredentialStatus {
    const stores: *Stores = @ptrCast(@alignCast(context orelse return .{ .epoch = 0, .ready = false }));
    const store = if (stores.task) |*value| value else return .{ .epoch = 0, .ready = false };
    return store.syncCredentials(values, complete, scrub);
}

pub fn commitTaskStoreGeneration(context: ?*anyopaque, candidate: *product_task.history.Candidate, epoch: u64, confirmed: bool) product_task.history.Commit {
    const stores: *Stores = @ptrCast(@alignCast(context orelse return .failed));
    const store = if (stores.task) |*value| value else return .failed;
    return store.commitGeneration(candidate, epoch, confirmed);
}

pub fn taskStoreInstance(context: ?*anyopaque) ?[32]u8 {
    const stores: *Stores = @ptrCast(@alignCast(context orelse return null));
    const store = if (stores.task) |*value| value else return null;
    return store.instance();
}

pub fn resolveTaskStoreCommit(context: ?*anyopaque, token: product_task.history.CommitToken) product_task.history.Commit {
    const stores: *Stores = @ptrCast(@alignCast(context orelse return .outcome_unknown));
    const store = if (stores.task) |*value| value else return .outcome_unknown;
    return store.resolve(token);
}

pub fn recoverTaskStore(
    context: ?*anyopaque,
    candidate: *product_task.history.Candidate,
) product_task.history.Commit {
    const stores: *Stores = @ptrCast(@alignCast(context orelse return .failed));
    const store = if (stores.task) |*value| value else return .failed;
    return store.recover(candidate);
}

test "SQLite history startup reports incompatible migrations and preserves failed restore health" {
    const sqlite = @import("metawork_storage_sqlite");
    const sql = @import("metawork_storage_sql");
    const a = std.testing.allocator;
    const io = std.testing.io;
    const known = product_control.history_migrations;
    var changed = known[0];
    changed.name = "different_first_migration";
    const future = known[0..known.len].* ++ [_]sql.Migration{.{ .version = known.len + 1, .name = "future_history", .sql = "SELECT 1;" }};
    for ([_]struct { migrations: []const sql.Migration, err: anyerror, origin: log.Origin }{
        .{ .migrations = &.{changed}, .err = error.MigrationMismatch, .origin = .unknown },
        .{ .migrations = &future, .err = error.VersionUnknown, .origin = .user },
    }) |case| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        const root = try temporary.dir.realPathFileAlloc(io, ".", a);
        defer a.free(root);
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        for ([_][]const u8{ "HOME", "LOCALAPPDATA", "APPDATA", "XDG_DATA_HOME" }) |key| try env.put(key, root);
        var paths: app_paths.Paths = undefined;
        try paths.init(io, a, &env, root);
        defer paths.deinit();

        try std.Io.Dir.cwd().createDirPath(io, paths.workbenchDir());
        const path = try std.fs.path.join(a, &.{ paths.workbenchDir(), history_store.file_name });
        defer a.free(path);
        const db = try sqlite.Database.create(io, a, .{ .file = path }, case.migrations);
        try db.destroy();

        var records: product_control.TestSupport.RunLog = .{};
        var stores: Stores = undefined;
        stores.init(io, a, &paths, records.sink());
        defer stores.deinit();
        try std.testing.expect(stores.task_restore_failed);
        try std.testing.expectEqual(case.err == error.VersionUnknown, stores.task.?.incompatible);
        const control = try a.create(product_control.Runtime);
        defer a.destroy(control);
        try product_control.TestSupport.initHistoryFixture(a, control, .{}, .{
            .log_sink = records.sink(),
            .task_persistence = .{
                .enabled = stores.task != null,
                .context = &stores,
                .restore_fn = takeTaskRestore,
                .restore_failed = stores.task_restore_failed,
                .restore_incompatible = stores.task.?.incompatible,
            },
        });
        defer control.deinit();
        try std.testing.expectEqual(.read_failed, control.task_persistence_health);
        try std.testing.expect(!control.task_persistence_health.operational());
        try std.testing.expectEqual(@as(usize, 1), records.count);
        try records.expect(0, .@"storage.open_failed", .@"error", .{ .store = "history", .@"error" = @errorName(case.err), .origin = @tagName(case.origin) });
    }
}
