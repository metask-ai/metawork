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

fn openedOrNull(sink: ?log.Sink, store: log.Store, result: anytype) ?@typeInfo(@TypeOf(result)).error_union.payload {
    return result catch |err| {
        log.storageOpenFailed(sink, store, err);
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
    scheduled_task_restore_error: ?anyerror = error.StoreUnavailable,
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
                log.storageOpenFailed(sink, .history, err);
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

        self.scheduled_task_restore_error = null;
        self.scheduled_task = schedule_persistence.FileStore.init(io, paths.workbenchDir()) catch |err| failed: {
            self.scheduled_task_restore_error = err;
            log.storageOpenFailed(sink, .schedules, err);
            break :failed null;
        };
        self.scheduled_task_restored_bytes = if (self.scheduled_task) |*store|
            store.loadAllocWithCause(allocator) catch |err| failed: {
                self.scheduled_task_restore_error = err;
                log.storageOpenFailed(sink, .schedules, err);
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
            store.loadAllocWithCause(allocator) catch |err| failed: {
                self.skill_management_restore_failed = true;
                log.storageOpenFailed(sink, .skills, err);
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
            store.loadAllocWithCause(allocator) catch |err| failed: {
                self.skill_enablement_restore_failed = true;
                log.storageOpenFailed(sink, .skills, err);
                break :failed null;
            }
        else
            null;

        if (!self.task_restore_failed) {
            const history = &self.task.?;
            log.storageOpened(sink, .history, history.database.?.schemaVersion(), history.initial_migrations_applied);
        }
        if (self.checkpoint != null) log.storageOpened(sink, .checkpoints, null, 0);
        if (self.attachments != null) log.storageOpened(sink, .attachments, null, 0);
        if (self.file_change != null) log.storageOpened(sink, .file_changes, null, 0);
        if (!self.skill_management_restore_failed and !self.skill_enablement_restore_failed)
            log.storageOpened(sink, .skills, skill_management.schema_version, 0);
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
    store.commitWithCause(bytes) catch |err| return switch (err) {
        error.PersistenceOutcomeUnknown => .outcome_unknown,
        else => if (log.storageFailureOrigin(err) == .environment) .environment_failed else .failed,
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
    store.recoverWithCause(bytes) catch |err| return switch (err) {
        error.PersistenceOutcomeUnknown => .outcome_unknown,
        else => if (log.storageFailureOrigin(err) == .environment) .environment_failed else .failed,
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
    const store = if (stores.task) |*value| value else return .{ .epoch = 0, .ready = false, .restore_failed = stores.task_restore_failed };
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

fn initTestPaths(paths: *app_paths.Paths, root: []const u8) !void {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    for ([_][]const u8{ "HOME", "LOCALAPPDATA", "APPDATA", "XDG_DATA_HOME" }) |key| try env.put(key, root);
    try paths.init(std.testing.io, std.testing.allocator, &env, root);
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
        var paths: app_paths.Paths = undefined;
        try initTestPaths(&paths, root);
        defer paths.deinit();

        try std.Io.Dir.cwd().createDirPath(io, paths.workbenchDir());
        const path = try std.fs.path.join(a, &.{ paths.workbenchDir(), history_store.file_name });
        defer a.free(path);
        const db = try sqlite.Database.create(io, a, .{ .file = path }, case.migrations);
        try db.destroy();

        var records: product_control.TestSupport.RunLog = .{ .only = .@"storage.open_failed" };
        var stores: Stores = undefined;
        stores.init(io, a, &paths, records.sink());
        defer stores.deinit();
        try std.testing.expect(stores.task_restore_failed);
        try std.testing.expectEqual(case.err == error.VersionUnknown, stores.task.?.incompatible);
        const control = try a.create(product_control.Runtime);
        defer a.destroy(control);
        var health: product_control.TestSupport.RunLog = .{ .only = .@"storage.health_changed" };
        try product_control.TestSupport.initHistoryFixture(a, control, .{}, .{
            .log_sink = health.sink(),
            .task_persistence = .{
                .enabled = stores.task != null,
                .context = &stores,
                .restore_fn = takeTaskRestore,
                .credentials_fn = taskStoreCredentials,
                .restore_failed = stores.task_restore_failed,
                .restore_incompatible = stores.task.?.incompatible,
            },
        });
        defer control.deinit();
        const SignedOut = struct {
            fn visit(_: *anyopaque, _: *anyopaque, _: *const fn (*anyopaque, []const u8) std.mem.Allocator.Error!void) std.mem.Allocator.Error!void {}
        };
        control.setAccountProjectionCredentials(.{ .context = &stores, .visit_fn = SignedOut.visit });
        var buffer: [64 * 1024]u8 = undefined;
        const view = try control.writeViewFixture(&buffer, .{});
        const snapshot = try std.json.parseFromSlice(std.json.Value, a, view, .{});
        defer snapshot.deinit();
        const capabilities = snapshot.value.object.get("context").?.object.get("capabilities").?.object;
        try std.testing.expect(!capabilities.get("taskHistoryPersistence").?.bool);
        try std.testing.expectEqualStrings("write_failed", capabilities.get("taskHistoryPersistenceHealth").?.string);
        try std.testing.expectEqual(@as(usize, 0), health.count);
        try std.testing.expectEqual(@as(usize, 1), records.count);
        try records.expect(0, .@"storage.open_failed", .@"error", .{ .store = "history", .@"error" = @errorName(case.err), .origin = @tagName(case.origin) });
    }
}

test "SQLite history records applied migrations and attributes a failed commit to the disk" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    var paths: app_paths.Paths = undefined;
    try initTestPaths(&paths, root);
    defer paths.deinit();
    const version = product_control.history_migrations.len;
    for ([_]usize{ version, 0 }) |applied| {
        var opened: log.testing.Records = .{ .only = .@"storage.opened" };
        var stores: Stores = undefined;
        stores.init(std.testing.io, a, &paths, opened.sink());
        defer stores.deinit();
        var history_count: usize = 0;
        for (opened.entries[0..opened.count], 0..) |entry, i| {
            if (std.mem.indexOf(u8, entry.fields.json(), "\"history\"") != null) {
                try opened.expect(i, .@"storage.opened", .info, .{ .store = "history", .schema_version = version, .migrations_applied = applied });
                history_count += 1;
            }
        }
        try std.testing.expectEqual(1, history_count);
        if (applied != 0) continue;

        var changes: log.testing.Records = .{ .only = .@"storage.health_changed" };
        const control = try a.create(product_control.Runtime);
        defer a.destroy(control);
        try product_control.TestSupport.initHistoryFixture(a, control, .{}, .{
            .log_sink = changes.sink(),
            .task_persistence = .{
                .enabled = true,
                .context = &stores,
                .restore_fn = takeTaskRestore,
                .generation_commit_fn = commitTaskStoreGeneration,
                .credentials_fn = taskStoreCredentials,
            },
        });
        defer control.deinit();
        stores.task.?.database.?.test_hooks.commit_failure = error.StorageFull;
        _ = try control.openWorkspace(.{ .workspace_root = root, .trust = .explicitly_trusted });
        try std.testing.expectEqual(.write_failed, control.task_persistence_health);
        try changes.expect(0, .@"storage.health_changed", .@"error", .{ .store = "history", .from = "ready", .to = "write_failed", .origin = "environment" });
        _ = try control.openWorkspace(.{ .workspace_root = root, .trust = .explicitly_trusted });
        try changes.expect(1, .@"storage.health_changed", .info, .{ .store = "history", .from = "write_failed", .to = "ready", .origin = "unknown" });
        try std.testing.expectEqual(2, changes.count);
    }
}

/// A data directory whose history this build cannot open, beside the blobs
/// that history's Task 1 wrote, launched the way App launches it.
const RecoveryFixture = struct {
    const AttachmentFile = @typeInfo(@typeInfo(@TypeOf(product_control.AttachmentFileStore.put)).@"fn".return_type.?).error_union.payload;
    const SignedOut = struct {
        fn visit(_: *anyopaque, _: *anyopaque, _: *const fn (*anyopaque, []const u8) std.mem.Allocator.Error!void) std.mem.Allocator.Error!void {}
    };

    paths: app_paths.Paths = undefined,
    root: []u8,
    checkpoint: product_task.checkpoint_store.Identity = undefined,
    file_change: product_task.file_change_store.Identity = undefined,
    attachment: AttachmentFile = undefined,

    fn init(fixture: *RecoveryFixture, temporary: *std.testing.TmpDir) !void {
        const sqlite = @import("metawork_storage_sqlite");
        const a = std.testing.allocator;
        const io = std.testing.io;
        fixture.* = .{ .root = try temporary.dir.realPathFileAlloc(io, ".", a) };
        errdefer a.free(fixture.root);
        try initTestPaths(&fixture.paths, fixture.root);
        errdefer fixture.paths.deinit();
        try std.Io.Dir.cwd().createDirPath(io, fixture.paths.workbenchDir());
        const path = try std.fs.path.join(a, &.{ fixture.paths.workbenchDir(), history_store.file_name });
        defer a.free(path);
        // A migration of this build applied under another name.
        var changed = product_control.history_migrations[0];
        changed.name = "different_first_migration";
        const db = try sqlite.Database.create(io, a, .{ .file = path }, &.{changed});
        try db.destroy();

        var checkpoints = try product_task.checkpoint_store.FileStore.init(io, fixture.paths.checkpointsDir());
        defer checkpoints.deinit();
        var writer = try checkpoints.begin(1, 64);
        defer writer.deinit();
        const bytes = "set-aside checkpoint";
        try writer.write(bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        fixture.checkpoint = try writer.commit(1, digest, bytes.len);

        var changes = try product_task.file_change_store.FileStore.init(io, fixture.paths.fileChangeBlobsDir());
        defer changes.deinit();
        fixture.file_change = try changes.put(1, 1, 1, "@@ -1 +1 @@\n-old\n+new\n", 1024);

        var attachments = try product_control.AttachmentFileStore.init(io, a, fixture.paths.attachmentsDir());
        defer attachments.deinit();
        fixture.attachment = try attachments.put("set-aside attachment");
        try attachments.move(&fixture.attachment, 1);
    }

    fn deinit(fixture: *RecoveryFixture) void {
        fixture.paths.deinit();
        std.testing.allocator.free(fixture.root);
    }

    fn launch(fixture: *RecoveryFixture, stores: *Stores, control: *product_control.Runtime) !void {
        stores.init(std.testing.io, std.testing.allocator, &fixture.paths, null);
        errdefer stores.deinit();
        try product_control.TestSupport.initHistoryFixture(std.testing.allocator, control, .{}, .{
            .task_persistence = .{
                .enabled = stores.task != null,
                .context = stores,
                .restore_fn = takeTaskRestore,
                .restore_failed = stores.task_restore_failed,
                .restore_incompatible = if (stores.task) |store| store.incompatible else false,
                .credentials_fn = taskStoreCredentials,
                .generation_commit_fn = commitTaskStoreGeneration,
                .resolve_commit_fn = resolveTaskStoreCommit,
                .instance_fn = taskStoreInstance,
                .recover_fn = recoverTaskStore,
            },
            .checkpoint_store = .{
                .file_store = if (stores.checkpoint) |*store| store else null,
                .open_failed = stores.checkpoint_open_failed,
            },
            .attachment_store = if (stores.attachments) |*store| store else null,
            .file_change_store = .{ .file_store = if (stores.file_change) |*store| store else null },
        });
        control.setAccountProjectionCredentials(.{ .context = stores, .visit_fn = SignedOut.visit });
    }

    /// The set-aside history's blobs, each still whole where it wrote them.
    fn expectSetAsideBlobs(fixture: *RecoveryFixture, stores: *Stores) !void {
        const checkpoint = if (stores.checkpoint.?.verify(fixture.checkpoint)) |_| true else |_| false;
        const file_change = if (stores.file_change.?.verify(fixture.file_change, 1024)) |_| true else |_| false;
        const attachment = if (stores.attachments.?.readAlloc(std.testing.allocator, fixture.attachment)) |bytes| kept: {
            defer std.testing.allocator.free(bytes);
            break :kept std.mem.eql(u8, bytes, "set-aside attachment");
        } else |_| false;
        try std.testing.expectEqual(
            [3]bool{ true, true, true },
            [3]bool{ checkpoint, file_change, attachment },
        );
    }
};

test "SQLite history recovery leaves the set-aside history's blobs through the next launch" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var fixture: RecoveryFixture = undefined;
    try fixture.init(&temporary);
    defer fixture.deinit();
    {
        var stores: Stores = undefined;
        const control = try a.create(product_control.Runtime);
        defer a.destroy(control);
        try fixture.launch(&stores, control);
        defer stores.deinit();
        defer control.deinit();
        try std.testing.expect(stores.task_restore_failed);
        try std.testing.expectEqual(.recovered, control.recoverTaskHistory(control.currentRevision()));
    }
    var stores: Stores = undefined;
    const control = try a.create(product_control.Runtime);
    defer a.destroy(control);
    try fixture.launch(&stores, control);
    defer stores.deinit();
    defer control.deinit();
    try std.testing.expect(!stores.task_restore_failed);
    try std.testing.expectEqual(.ready, control.task_persistence_health);
    try fixture.expectSetAsideBlobs(&stores);
}
