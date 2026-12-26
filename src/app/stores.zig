const std = @import("std");
const builtin = @import("builtin");
const log = @import("metawork_log_contract");
const product_control = @import("metawork_product_control");
const schedule_persistence = @import("product_schedule_persistence");
const mcp_configuration = @import("metawork_product_mcp").contract;
const config_file = @import("config_file");
const ConfigFiles = @import("config_files.zig").ConfigFiles;
const fs = @import("metawork_fs_contract");
const fs_engine = @import("metawork_fs_engine");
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
    history_relocation: history_store.Store.RelocationOutcome = .none,

    pub fn init(
        self: *Stores,
        io: std.Io,
        allocator: std.mem.Allocator,
        paths: *const app_paths.Paths,
        sink: ?log.Sink,
        configs: *const ConfigFiles,
    ) void {
        self.initRelocating(io, allocator, paths, sink, configs, null);
    }

    /// `relocation` is a move of the whole data root that the paths history
    /// recorded have not followed yet; history applies it while it loads.
    /// `history_relocation` says how that went.
    pub fn initRelocating(
        self: *Stores,
        io: std.Io,
        allocator: std.mem.Allocator,
        paths: *const app_paths.Paths,
        sink: ?log.Sink,
        configs: *const ConfigFiles,
        relocation: ?product_control.HistoryRelocation,
    ) void {
        self.* = .{ .allocator = allocator };

        if (openedOrNull(sink, .workbench_config, configs.file(.automatic_workspaces))) |file|
            self.automatic_workspace_configuration = .{ .file = file };
        if (openedOrNull(sink, .mcp_configuration, configs.file(.connectors))) |registry|
            if (openedOrNull(sink, .mcp_configuration, configs.file(.connector_change))) |transaction| {
                self.mcp_configuration = .{ .registry = registry, .transaction = transaction };
            };

        // Lock order: Task history, checkpoints, attachments, then file changes.
        self.task = openedOrNull(sink, .history, history_store.Store.init(io, allocator, paths.workbenchDir()));
        self.task_restore_failed = self.task == null;
        if (self.task) |*store| store.relocation = relocation;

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

        // Transition T9. Unless the file cannot be read: then nothing says
        // what was chosen, and the next start fills instead.
        var efforts_arena: std.heap.ArenaAllocator = .init(allocator);
        defer efforts_arena.deinit();
        const earlier_efforts = readEarlierEfforts(efforts_arena.allocator(), configs) catch null;
        if (self.task) |*store| store.earlier_efforts = earlier_efforts;
        defer if (self.task) |*store| {
            store.earlier_efforts = null;
        };

        // The blob stores are open before history is read: a history first
        // published here owns no directory they already hold.
        self.task_restored_history = if (self.task) |*store|
            store.load(allocator, self.newHistoryFloor()) catch |err| failed: {
                self.task_restore_failed = true;
                log.storageOpenFailed(sink, .history, err);
                break :failed null;
            }
        else
            null;
        if (self.task) |*store| if (store.efforts_failure) |err| log.storageUpgradeFailed(sink, .history, err);
        // A history that could not be read did not move its paths either.
        self.history_relocation = if (relocation == null)
            .none
        else if (self.task) |*store|
            (if (store.relocation_outcome == .relocated) .relocated else .failed)
        else
            .failed;

        self.scheduled_task_restore_error = null;
        if (configs.file(.scheduled_tasks)) |file| {
            self.scheduled_task = .{ .file = file };
        } else |err| {
            self.scheduled_task_restore_error = err;
            log.storageOpenFailed(sink, .schedules, err);
        }
        self.scheduled_task_restored_bytes = if (self.scheduled_task) |*store|
            store.loadAllocWithCause(allocator) catch |err| failed: {
                self.scheduled_task_restore_error = err;
                log.storageOpenFailed(sink, .schedules, err);
                break :failed null;
            }
        else
            null;
        if (earlier_efforts) |efforts| self.fillPlanEfforts(efforts) catch |err|
            log.storageUpgradeFailed(sink, .schedules, err);

        if (openedOrNull(sink, .skills, configs.file(.skill_installations))) |file| self.skill_management = .{ .file = file };
        self.skill_management_restore_failed = self.skill_management == null;
        self.skill_management_restored_bytes = if (self.skill_management) |*store|
            store.loadAllocWithCause(allocator) catch |err| failed: {
                self.skill_management_restore_failed = true;
                log.storageOpenFailed(sink, .skills, err);
                break :failed null;
            }
        else
            null;

        if (openedOrNull(sink, .skills, configs.file(.skill_enablement))) |file| self.skill_enablement = .{ .file = file };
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
        if (self.skill_management_restored_bytes) |bytes| self.allocator.free(bytes);
        if (self.scheduled_task_restored_bytes) |bytes| self.allocator.free(bytes);
        if (self.task_restored_history) |*restored| restored.deinit();
        if (self.file_change) |*store| store.deinit();
        if (self.attachments) |*store| store.deinit();
        if (self.checkpoint) |*store| store.deinit();
        if (self.task) |*store| store.deinit();
        self.* = .{ .allocator = allocator };
    }

    /// Written once; plans it cannot write are handed over as they are.
    fn fillPlanEfforts(self: *Stores, efforts: product_control.EarlierReasoningEfforts) !void {
        const bytes = self.scheduled_task_restored_bytes orelse return;
        const filled = try efforts.fillPlans(self.allocator, bytes) orelse return;
        errdefer self.allocator.free(filled);
        try self.scheduled_task.?.commitWithCause(filled);
        self.allocator.free(bytes);
        self.scheduled_task_restored_bytes = filled;
    }

    fn newHistoryFloor(self: *Stores) u64 {
        var reservation: product_task.history.TaskNumberReservation = .{};
        reservation.claim(if (self.checkpoint) |*store| store.highestTaskNumber() catch null else null);
        reservation.claim(if (self.attachments) |*store| store.highestTaskNumber() catch null else null);
        reservation.claim(if (self.file_change) |*store| store.highestTaskNumber() catch null else null);
        return reservation.newHistoryFloor();
    }

    pub fn releaseTaskRestore(self: *Stores) void {
        if (self.task_restored_history) |*restored| restored.deinit();
        self.task_restored_history = null;
    }
};

fn readEarlierEfforts(arena: std.mem.Allocator, configs: *const ConfigFiles) !product_control.EarlierReasoningEfforts {
    const file = try configs.file(.reasoning_efforts);
    const bytes = file.read(arena, product_control.EarlierReasoningEfforts.max_file_bytes) catch |err|
        return if (config_file.isDamage(err)) .{} else err;
    return .init(arena, bytes orelse return .{});
}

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

pub fn setAsideScheduledTaskStore(context: ?*anyopaque, reason: anyerror) anyerror!void {
    const store: *schedule_persistence.FileStore = @ptrCast(@alignCast(context.?));
    return store.setAside(reason);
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

/// One engine for the tests here: it takes no lock and holds nothing to release.
var test_engine: fs_engine.Engine = undefined;
var test_engine_ready = false;

fn testFiles() fs.Files {
    if (!test_engine_ready) test_engine.init(std.testing.io);
    test_engine_ready = true;
    return test_engine.files(0);
}

/// Where `paths` keeps the configuration files.
fn testConfigs(paths: *const app_paths.Paths) ConfigFiles {
    return .init(std.testing.io, testFiles(), null, &paths.directories);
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
        const configs = testConfigs(&paths);
        stores.init(io, a, &paths, records.sink(), &configs);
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
        try std.testing.expectEqualStrings("read_failed", capabilities.get("taskHistoryPersistenceHealth").?.string);
        try std.testing.expect(!capabilities.get("taskHistoryRecoveryAvailable").?.bool);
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
        const configs = testConfigs(&paths);
        stores.init(std.testing.io, a, &paths, opened.sink(), &configs);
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
        try std.testing.expectEqual(.write_failed, control.history_writer.health);
        try changes.expect(0, .@"storage.health_changed", .@"error", .{ .store = "history", .from = "ready", .to = "write_failed", .origin = "environment" });
        _ = try control.openWorkspace(.{ .workspace_root = root, .trust = .explicitly_trusted });
        try changes.expect(1, .@"storage.health_changed", .info, .{ .store = "history", .from = "write_failed", .to = "ready", .origin = "unknown" });
        try std.testing.expectEqual(2, changes.count);
    }
}

test "SQLite history refuses a Product candidate holding a known credential as MetaWork's own fault" {
    const Account = struct {
        fn visit(_: *anyopaque, context: *anyopaque, callback: *const fn (*anyopaque, []const u8) std.mem.Allocator.Error!void) std.mem.Allocator.Error!void {
            try callback(context, "unredacted-history-key");
        }
    };
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    var paths: app_paths.Paths = undefined;
    try initTestPaths(&paths, root);
    defer paths.deinit();
    var stores: Stores = undefined;
    const configs = testConfigs(&paths);
    stores.init(std.testing.io, a, &paths, null, &configs);
    defer stores.deinit();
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
    // A Workspace's own path is never redacted, so once Account reports the
    // credential, only the store's check keeps it out of the database.
    try temporary.dir.createDir(std.testing.io, "unredacted-history-key", .default_dir);
    const leaky = try temporary.dir.realPathFileAlloc(std.testing.io, "unredacted-history-key", a);
    defer a.free(leaky);
    _ = try control.openWorkspace(.{ .workspace_root = leaky, .trust = .explicitly_trusted });
    try std.testing.expectEqual(.ready, control.history_writer.health);
    var owner: u8 = 0;
    control.setAccountProjectionCredentials(.{ .context = &owner, .visit_fn = Account.visit });
    defer control.clearAccountProjectionCredentials();
    for (0..8) |_| try std.testing.expectError(error.TaskPersistenceFailed, product_control.TestSupport.commitTaskHistory(control));
    try std.testing.expectEqual(.write_failed, control.history_writer.health);
    try std.testing.expectEqual(1, changes.count);
    try changes.expect(0, .@"storage.health_changed", .@"error", .{ .store = "history", .from = "ready", .to = "write_failed", .origin = "internal" });
}

/// A data directory launched the way App launches it: real stores, real
/// history, a Product Control that recovers and cleans up.
const RecoveryFixture = struct {
    const AttachmentFile = @typeInfo(@typeInfo(@TypeOf(product_control.AttachmentFileStore.put)).@"fn".return_type.?).error_union.payload;
    const SignedOut = struct {
        fn visit(_: *anyopaque, _: *anyopaque, _: *const fn (*anyopaque, []const u8) std.mem.Allocator.Error!void) std.mem.Allocator.Error!void {}
    };

    /// One blob of each kind under one Task number.
    const Blobs = struct {
        checkpoint: product_task.checkpoint_store.Identity,
        file_change: product_task.file_change_store.Identity,
        attachment: AttachmentFile,
    };

    paths: app_paths.Paths = undefined,
    root: [:0]u8,

    pub fn init(fixture: *RecoveryFixture, temporary: *std.testing.TmpDir) !void {
        const a = std.testing.allocator;
        fixture.* = .{ .root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", a) };
        errdefer a.free(fixture.root);
        try initTestPaths(&fixture.paths, fixture.root);
    }

    pub fn deinit(fixture: *RecoveryFixture) void {
        fixture.paths.deinit();
        std.testing.allocator.free(fixture.root);
    }

    fn workbench(fixture: *RecoveryFixture) !std.Io.Dir {
        return std.Io.Dir.cwd().createDirPathOpen(std.testing.io, fixture.paths.workbenchDir(), .{ .open_options = .{ .iterate = true } });
    }

    fn historyBytes(fixture: *RecoveryFixture) ![]u8 {
        var dir = try fixture.workbench();
        defer dir.close(std.testing.io);
        return dir.readFileAlloc(std.testing.io, history_store.file_name, std.testing.allocator, .limited(16 * 1024 * 1024));
    }

    fn writeHistoryBytes(fixture: *RecoveryFixture, bytes: []const u8) !void {
        var dir = try fixture.workbench();
        defer dir.close(std.testing.io);
        try dir.writeFile(std.testing.io, .{ .sub_path = history_store.file_name, .data = bytes });
    }

    /// A file that is no database.
    pub fn writeDamagedHistory(fixture: *RecoveryFixture) !void {
        try fixture.writeHistoryBytes("not a database " ** 512);
    }

    /// A history with Task 1, closed again.
    fn writeHistory(fixture: *RecoveryFixture) !void {
        const a = std.testing.allocator;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var dir = try fixture.workbench();
        dir.close(std.testing.io);
        var store = try history_store.Store.init(std.testing.io, a, fixture.paths.workbenchDir());
        defer store.deinit();
        var published = (try store.load(a, 1)).?;
        published.deinit();
        var candidate: product_task.history.Candidate = .{ .value = try history_store.testHistory(arena.allocator(), 1, 1, "kept words") };
        try std.testing.expectEqual(product_task.history.Commit.committed, store.commit(&candidate, true));
    }

    /// Runs one statement on the history as nobody but a disk fault would.
    fn alterHistory(fixture: *RecoveryFixture, statement: []const u8) !void {
        const sqlite = @import("metawork_storage_sqlite");
        const a = std.testing.allocator;
        const path = try std.fs.path.join(a, &.{ fixture.paths.workbenchDir(), history_store.file_name });
        defer a.free(path);
        const db = try sqlite.Database.create(std.testing.io, a, .{ .file = path }, product_control.history_migrations);
        defer db.destroy() catch unreachable;
        try std.testing.expectEqual(.committed, db.capability().mutate(&.{.{ .statement = .{ .sql = statement } }}));
    }

    /// How many histories were set aside.
    fn setAside(fixture: *RecoveryFixture) !usize {
        var dir = try fixture.workbench();
        defer dir.close(std.testing.io);
        var entries = dir.iterate();
        var count: usize = 0;
        while (try entries.next(std.testing.io)) |entry| {
            if (std.mem.endsWith(u8, entry.name, history_store.file_name ++ ".bak")) count += 1;
        }
        return count;
    }

    /// Written while nothing holds the stores, as an earlier launch would.
    pub fn writeBlobs(fixture: *RecoveryFixture, task_id: u64) !Blobs {
        const a = std.testing.allocator;
        const io = std.testing.io;
        var checkpoints = try product_task.checkpoint_store.FileStore.init(io, fixture.paths.checkpointsDir());
        defer checkpoints.deinit();
        var writer = try checkpoints.begin(task_id, 64);
        defer writer.deinit();
        const bytes = "earlier checkpoint";
        try writer.write(bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const checkpoint = try writer.commit(1, digest, bytes.len);

        var changes = try product_task.file_change_store.FileStore.init(io, fixture.paths.fileChangeBlobsDir());
        defer changes.deinit();
        const file_change = try changes.put(task_id, 1, 1, "@@ -1 +1 @@\n-old\n+new\n", 1024);

        var attachments = try product_control.AttachmentFileStore.init(io, a, fixture.paths.attachmentsDir());
        defer attachments.deinit();
        var attachment = try attachments.put("earlier attachment");
        try attachments.move(&attachment, task_id);
        return .{ .checkpoint = checkpoint, .file_change = file_change, .attachment = attachment };
    }

    fn persistence(stores: *Stores) @FieldType(product_control.Configuration, "task_persistence") {
        return .{
            .enabled = stores.task != null,
            .context = stores,
            .restore_fn = takeTaskRestore,
            .restore_failed = stores.task_restore_failed,
            .restore_damaged = if (stores.task) |store| store.damaged else false,
            .restore_unread_before = if (stores.task) |store| store.unread_before else false,
            .restore_incompatible = if (stores.task) |store| store.incompatible else false,
            .credentials_fn = taskStoreCredentials,
            .generation_commit_fn = commitTaskStoreGeneration,
            .resolve_commit_fn = resolveTaskStoreCommit,
            .instance_fn = taskStoreInstance,
            .recover_fn = recoverTaskStore,
        };
    }

    fn launch(fixture: *RecoveryFixture, stores: *Stores, control: *product_control.Runtime) !void {
        const configs = testConfigs(&fixture.paths);
        stores.init(std.testing.io, std.testing.allocator, &fixture.paths, null, &configs);
        errdefer stores.deinit();
        try product_control.TestSupport.initHistoryFixture(std.testing.allocator, control, .{}, .{
            .directories = .{
                .automatic_workspace_system_root = fixture.paths.automaticWorkspaceSystemRoot(),
                .automatic_workspace_configuration_store = if (stores.automatic_workspace_configuration) |*store| store else null,
            },
            .task_persistence = persistence(stores),
            .checkpoint_store = .{
                .file_store = if (stores.checkpoint) |*store| store else null,
                .open_failed = stores.checkpoint_open_failed,
            },
            .attachment_store = if (stores.attachments) |*store| store else null,
            .file_change_store = .{ .file_store = if (stores.file_change) |*store| store else null },
        });
        control.setAccountProjectionCredentials(.{ .context = stores, .visit_fn = SignedOut.visit });
    }

    /// Whether each blob is still whole where it was written: checkpoint,
    /// file change, attachment.
    fn kept(stores: *Stores, blobs: Blobs) ![3]bool {
        const checkpoint = if (stores.checkpoint.?.verify(blobs.checkpoint)) |_| true else |_| false;
        const file_change = if (stores.file_change.?.verify(blobs.file_change, 1024)) |_| true else |_| false;
        const attachment = if (stores.attachments.?.readAlloc(std.testing.allocator, blobs.attachment)) |bytes| whole: {
            defer std.testing.allocator.free(bytes);
            break :whole std.mem.eql(u8, bytes, "earlier attachment");
        } else |_| false;
        return .{ checkpoint, file_change, attachment };
    }
};

test "SQLite history keeps which call an answered request asked about, learned after the answer was saved" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var fixture: RecoveryFixture = undefined;
    try fixture.init(&temporary);
    defer fixture.deinit();
    const check = "{\"command\":\"check\"}";
    // The order the database keeps with each request, in the order asked.
    const Saved = struct {
        fn expect(stores: *Stores, expected: []const ?u64) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const loaded = try product_control.loadHistory(arena.allocator(), std.testing.allocator, stores.task.?.database.?.capability(), stores.task.?.limits);
            const records = loaded.value.tasks[0].ui_history;
            try std.testing.expectEqual(expected.len, records.len);
            for (expected, records) |order, record| try std.testing.expectEqual(order, record.tool_order);
        }
    };
    {
        var stores: Stores = undefined;
        const configs = testConfigs(&fixture.paths);
        stores.init(std.testing.io, a, &fixture.paths, null, &configs);
        defer stores.deinit();
        const control = try a.create(product_control.Runtime);
        defer a.destroy(control);
        control.* = try product_control.TestSupport.workingFixture(.{ .task_persistence = RecoveryFixture.persistence(&stores) });
        defer control.deinit();
        // The same command is asked about twice; the first is refused.
        _ = product_control.TestSupport.recordAnswerFixture(control, 21, .denied, "one", "Bash", check);
        _ = product_control.TestSupport.recordAnswerFixture(control, 22, .allowed_once, "two", "Bash", check);
        try product_control.TestSupport.commitTaskHistory(control);
        try Saved.expect(&stores, &.{ null, null });
        // Each call is reported once both were answered. Nothing else saves.
        const start = "{{\"tool_start\":{{\"id\":\"{s}\",\"name\":\"Bash\",\"input\":\"{{\\\"command\\\":\\\"check\\\"}}\"}}}}";
        const result = "{{\"tool_result\":{{\"id\":\"{s}\",\"name\":\"Bash\",\"input\":\"{{\\\"command\\\":\\\"check\\\"}}\",\"content\":\"\",\"is_error\":{}}}}}";
        try product_control.TestSupport.applyWorkingEvent(control, std.fmt.comptimePrint(start, .{"one"}));
        try Saved.expect(&stores, &.{ 3, null });
        try product_control.TestSupport.applyWorkingEvent(control, std.fmt.comptimePrint(start, .{"two"}));
        try Saved.expect(&stores, &.{ 3, 4 });
        try product_control.TestSupport.applyWorkingEvent(control, std.fmt.comptimePrint(result, .{ "one", true }));
        try product_control.TestSupport.applyWorkingEvent(control, std.fmt.comptimePrint(result, .{ "two", false }));
    }
    var stores: Stores = undefined;
    const control = try a.create(product_control.Runtime);
    defer a.destroy(control);
    try fixture.launch(&stores, control);
    defer stores.deinit();
    defer control.deinit();
    const output = try a.alloc(u8, 256 * 1024);
    defer a.free(output);
    const page = try control.writeProcessPage(output, 3, 7, 0, null);
    const parsed = try std.json.parseFromSlice([]const struct { order: []const u8, approvalRequestId: ?[]const u8 }, a, page.json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(2, parsed.value.len);
    try std.testing.expectEqualStrings("21", parsed.value[0].approvalRequestId.?);
    try std.testing.expectEqualStrings("22", parsed.value[1].approvalRequestId.?);
    // The refused call is still no part of the work.
    const view = try product_control.TestSupport.writeViewFixture(control, output, .{ .task_id = 3 });
    try std.testing.expect(std.mem.indexOf(u8, view, "\"firstOrder\":\"4\",\"lastOrder\":\"4\",\"tools\":{\"bash\":1},\"completed\":{\"bash\":1}") != null);
}

test "SQLite history recovery leaves the set-aside history's blobs through the next launch" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var fixture: RecoveryFixture = undefined;
    try fixture.init(&temporary);
    defer fixture.deinit();
    try fixture.writeDamagedHistory();
    const set_aside = try fixture.writeBlobs(1);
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
    try std.testing.expectEqual(.ready, control.history_writer.health);
    // The recovered history owns from 2 up; 1 stays with the history set aside.
    try std.testing.expectEqual(@as(u64, 2), control.task_runtime.owned_task_floor);
    try std.testing.expectEqual([3]bool{ true, true, true }, try RecoveryFixture.kept(&stores, set_aside));
}

/// One start over the fixture's history.
const Launch = struct {
    stores: Stores,
    control: *product_control.Runtime,

    pub fn start(self: *Launch, fixture: *RecoveryFixture) !void {
        self.control = try std.testing.allocator.create(product_control.Runtime);
        errdefer std.testing.allocator.destroy(self.control);
        try fixture.launch(&self.stores, self.control);
    }

    pub fn stop(self: *Launch) void {
        self.control.deinit();
        self.stores.deinit();
        std.testing.allocator.destroy(self.control);
    }

    pub fn recover(self: *Launch) product_control.PersistenceRecoveryOutcome {
        return self.control.recoverTaskHistory(self.control.currentRevision());
    }

    fn expectHealth(self: *Launch, health: @TypeOf(self.control.history_writer.health), recoverable: bool) !void {
        try std.testing.expectEqual(health, self.control.history_writer.health);
        try std.testing.expectEqual(recoverable, self.control.taskHistoryRecoveryAvailable());
    }
};

/// A data directory with a history, for the tests of what reads it at start.
pub const testing = if (builtin.is_test) struct {
    pub const Fixture = RecoveryFixture;
    pub const Start = Launch;
} else struct {};

/// What keeps a healthy history file from being read, and goes away again.
const Obstacle = union(enum) {
    /// Another program holds the file open for itself (Windows).
    in_use: if (builtin.os.tag == .windows) std.os.windows.HANDLE else void,
    /// Another program locked its content (Windows).
    locked: config_file.testing.Unreadable,
    /// The user may not read it.
    denied,

    const Kind = std.meta.Tag(Obstacle);
    const kinds: []const Kind = if (builtin.os.tag == .windows) &.{ .in_use, .locked, .denied } else &.{.denied};
    const everyone = "*S-1-1-0";

    fn put(kind: Kind, fixture: *RecoveryFixture) !Obstacle {
        const a = std.testing.allocator;
        const path = try std.fs.path.joinZ(a, &.{ fixture.paths.workbenchDir(), history_store.file_name });
        defer a.free(path);
        var dir = try fixture.workbench();
        defer dir.close(std.testing.io);
        switch (kind) {
            .in_use => if (builtin.os.tag == .windows) {
                const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, path);
                defer a.free(wide);
                const handle = windows.CreateFileW(wide.ptr, windows.generic_read, 0, null, windows.open_existing, 0, null);
                if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.TestObstacle;
                return .{ .in_use = handle };
            } else unreachable,
            .locked => return .{ .locked = try .hold(dir, history_store.file_name) },
            .denied => {
                if (builtin.os.tag == .windows)
                    try icacls(path, "/deny", everyone ++ ":(RD)")
                else
                    _ = try config_file.testing.Unreadable.hold(dir, history_store.file_name);
                return .denied;
            },
        }
    }

    fn remove(self: *Obstacle, fixture: *RecoveryFixture) !void {
        const a = std.testing.allocator;
        switch (self.*) {
            .in_use => |handle| if (builtin.os.tag == .windows) std.os.windows.CloseHandle(handle),
            .locked => |*held| held.release(),
            .denied => {
                const path = try std.fs.path.joinZ(a, &.{ fixture.paths.workbenchDir(), history_store.file_name });
                defer a.free(path);
                if (builtin.os.tag == .windows) return icacls(path, "/remove:d", everyone);
                var dir = try fixture.workbench();
                defer dir.close(std.testing.io);
                try dir.setFilePermissions(std.testing.io, history_store.file_name, .fromMode(0o600), .{});
            },
        }
    }

    fn icacls(path: []const u8, option: []const u8, value: []const u8) !void {
        const a = std.testing.allocator;
        const result = try std.process.run(a, std.testing.io, .{ .argv = &.{ "icacls.exe", path, option, value } });
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) return error.TestObstacle;
    }

    const windows = struct {
        const generic_read: u32 = 0x8000_0000;
        const open_existing: u32 = 3;
        extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?std.os.windows.HANDLE) callconv(.winapi) std.os.windows.HANDLE;
    };
};

test "SQLite history that could not be read is left alone until two starts in a row could not" {
    for (Obstacle.kinds) |kind| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var fixture: RecoveryFixture = undefined;
        try fixture.init(&temporary);
        defer fixture.deinit();
        try fixture.writeHistory();
        const before = try fixture.historyBytes();
        defer std.testing.allocator.free(before);

        var obstacle = try Obstacle.put(kind, &fixture);
        {
            var launch: Launch = undefined;
            try launch.start(&fixture);
            defer launch.stop();
            // Learning a credential asks the store for maintenance.
            launch.stores.task.?.credential("kept words", true);
            launch.control.syncHistoryCredentials(&.{}, null);
            try launch.expectHealth(.read_failed, false);
            try std.testing.expectEqual(.unavailable, launch.recover());
        }
        {
            var launch: Launch = undefined;
            try launch.start(&fixture);
            defer launch.stop();
            try launch.expectHealth(.read_failed, true);
            // What was in the way is gone by the time the user gives up.
            try obstacle.remove(&fixture);
            try std.testing.expectEqual(.readable, launch.recover());
        }
        const after = try fixture.historyBytes();
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualSlices(u8, before, after);
        try std.testing.expectEqual(0, try fixture.setAside());
        for (0..2) |_| {
            var launch: Launch = undefined;
            try launch.start(&fixture);
            defer launch.stop();
            try launch.expectHealth(.ready, false);
            try std.testing.expect(launch.control.draftsTaskExists(1));
        }
        // A start that read it again starts the count over.
        obstacle = try Obstacle.put(kind, &fixture);
        defer obstacle.remove(&fixture) catch {};
        var launch: Launch = undefined;
        try launch.start(&fixture);
        defer launch.stop();
        try launch.expectHealth(.read_failed, false);
    }
}

test "SQLite history that stays unreadable can be given up, and is kept" {
    for (Obstacle.kinds) |kind| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var fixture: RecoveryFixture = undefined;
        try fixture.init(&temporary);
        defer fixture.deinit();
        try fixture.writeHistory();
        const before = try fixture.historyBytes();
        defer std.testing.allocator.free(before);
        var obstacle = try Obstacle.put(kind, &fixture);
        {
            var launch: Launch = undefined;
            try launch.start(&fixture);
            launch.stop();
        }
        {
            var launch: Launch = undefined;
            try launch.start(&fixture);
            defer launch.stop();
            // A file another program holds for itself cannot be moved either.
            const outcome: product_control.PersistenceRecoveryOutcome = if (kind == .in_use) .failed else .recovered;
            try std.testing.expectEqual(outcome, launch.recover());
            try launch.expectHealth(if (kind == .in_use) .read_failed else .ready, kind == .in_use);
        }
        if (kind != .in_use) {
            if (kind == .locked) try obstacle.remove(&fixture);
            try std.testing.expectEqual(1, try fixture.setAside());
            continue;
        }
        try obstacle.remove(&fixture);
        try std.testing.expectEqual(0, try fixture.setAside());
        const after = try fixture.historyBytes();
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualSlices(u8, before, after);
    }
}

test "SQLite history that is damaged can be replaced in the first start, after Tasks ran too" {
    const Damage = enum { garbage, empty_file, broken_record };
    for (std.enums.values(Damage)) |damage| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var fixture: RecoveryFixture = undefined;
        try fixture.init(&temporary);
        defer fixture.deinit();
        switch (damage) {
            .garbage => try fixture.writeDamagedHistory(),
            .empty_file => try fixture.writeHistoryBytes(""),
            // Task 1 is there, and 1 is the next number to give out.
            .broken_record => {
                try fixture.writeHistory();
                try fixture.alterHistory("UPDATE history_state SET next_task_id=X'0000000000000001'");
            },
        }
        {
            var launch: Launch = undefined;
            try launch.start(&fixture);
            defer launch.stop();
            try launch.expectHealth(.corrupt, true);
            // What a Run leaves: a change that waits for a write.
            launch.control.history_writer.noteDurableChange();
            launch.control.syncHistoryCredentials(&.{}, null);
            try launch.expectHealth(.corrupt, true);
            try std.testing.expectEqual(.recovered, launch.recover());
            try launch.expectHealth(.ready, false);
        }
        try std.testing.expectEqual(1, try fixture.setAside());
        var launch: Launch = undefined;
        try launch.start(&fixture);
        defer launch.stop();
        try launch.expectHealth(.ready, false);
    }
}

test "SQLite history the user put back before giving it up is not replaced" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var fixture: RecoveryFixture = undefined;
    try fixture.init(&temporary);
    defer fixture.deinit();
    try fixture.writeHistory();
    const good = try fixture.historyBytes();
    defer std.testing.allocator.free(good);
    try fixture.alterHistory("UPDATE history_state SET next_task_id=X'0000000000000001'");
    {
        var launch: Launch = undefined;
        try launch.start(&fixture);
        defer launch.stop();
        try launch.expectHealth(.corrupt, true);
        try fixture.writeHistoryBytes(good);
        try std.testing.expectEqual(.readable, launch.recover());
    }
    try std.testing.expectEqual(0, try fixture.setAside());
    var launch: Launch = undefined;
    try launch.start(&fixture);
    defer launch.stop();
    try launch.expectHealth(.ready, false);
    try std.testing.expect(launch.control.draftsTaskExists(1));
}

test "SQLite history first published owns no Task number already on disk" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var fixture: RecoveryFixture = undefined;
    try fixture.init(&temporary);
    defer fixture.deinit();
    // The history file is gone, its Task 5's blobs are not. An entry of any
    // kind claims its number.
    const residual = try fixture.writeBlobs(5);
    const stray = try std.fs.path.join(a, &.{ fixture.paths.fileChangeBlobsDir(), "12" });
    defer a.free(stray);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = stray, .data = "stray" });
    // The second launch is the first one stopped before it handed out any
    // number: the floor was published, the numbers are reserved again.
    for (0..2) |_| {
        var stores: Stores = undefined;
        const control = try a.create(product_control.Runtime);
        defer a.destroy(control);
        try fixture.launch(&stores, control);
        defer stores.deinit();
        defer control.deinit();
        try std.testing.expect(!stores.task_restore_failed);
        try std.testing.expectEqual(@as(u64, 13), control.task_runtime.owned_task_floor);
        try std.testing.expectEqual(@as(u64, 13), control.task_runtime.next_task_id);
        try std.testing.expectEqual([3]bool{ true, true, true }, try RecoveryFixture.kept(&stores, residual));
    }
}

test "SQLite history recovered while a blob store is unread owns no Task number" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var fixture: RecoveryFixture = undefined;
    try fixture.init(&temporary);
    defer fixture.deinit();
    try fixture.writeDamagedHistory();
    const set_aside = try fixture.writeBlobs(1);
    {
        // Another holder keeps the file-change store from opening.
        var holder = try product_task.file_change_store.FileStore.init(std.testing.io, fixture.paths.fileChangeBlobsDir());
        defer holder.deinit();
        var stores: Stores = undefined;
        const control = try a.create(product_control.Runtime);
        defer a.destroy(control);
        try fixture.launch(&stores, control);
        defer stores.deinit();
        defer control.deinit();
        try std.testing.expect(stores.file_change == null);
        try std.testing.expectEqual(.recovered, control.recoverTaskHistory(control.currentRevision()));
        try std.testing.expectEqual(product_task.history.no_owned_tasks, control.task_runtime.owned_task_floor);
    }
    var stores: Stores = undefined;
    const control = try a.create(product_control.Runtime);
    defer a.destroy(control);
    try fixture.launch(&stores, control);
    defer stores.deinit();
    defer control.deinit();
    try std.testing.expectEqual(.ready, control.history_writer.health);
    try std.testing.expectEqual(product_task.history.no_owned_tasks, control.task_runtime.owned_task_floor);
    try std.testing.expectEqual([3]bool{ true, true, true }, try RecoveryFixture.kept(&stores, set_aside));
}

test "SQLite history owning every number cleans up a deleted Task's blobs as before" {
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
        try std.testing.expectEqual(@as(u64, 1), control.task_runtime.owned_task_floor);
    }
    // Task 3 of this history was deleted, its blobs were not.
    const orphan = try fixture.writeBlobs(3);
    var stores: Stores = undefined;
    const control = try a.create(product_control.Runtime);
    defer a.destroy(control);
    try fixture.launch(&stores, control);
    defer stores.deinit();
    defer control.deinit();
    try std.testing.expectEqual([3]bool{ false, false, false }, try RecoveryFixture.kept(&stores, orphan));
}

test "SQLite history first published in a new data directory starts new Tasks in automatic review, across launches" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var fixture: RecoveryFixture = undefined;
    try fixture.init(&temporary);
    defer fixture.deinit();
    const output = try a.alloc(u8, 512 * 1024);
    defer a.free(output);
    for (0..2) |_| {
        var stores: Stores = undefined;
        const control = try a.create(product_control.Runtime);
        defer a.destroy(control);
        try fixture.launch(&stores, control);
        defer stores.deinit();
        defer control.deinit();
        try std.testing.expectEqual(.ready, control.history_writer.health);
        try std.testing.expectEqual(product_control.ApprovalMode.auto_review, control.defaultApprovalMode());
        const snapshot = try control.writeAggregateFixture(output);
        try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"defaultMode\":\"auto_review\"") != null);
    }
}

test "SQLite history version 28 wrote with manual approval, or no mode, starts new Tasks in automatic review after the upgrade" {
    const a = std.testing.allocator;
    const before_reset = 28;
    try std.testing.expectEqualStrings("default_approval_mode_reset", product_control.history_migrations[before_reset].name);
    for ([_]?[]const u8{ "manual", null }) |mode| {
        var temporary = std.testing.tmpDir(.{});
        defer temporary.cleanup();
        var fixture: RecoveryFixture = undefined;
        try fixture.init(&temporary);
        defer fixture.deinit();
        {
            // What the last build before the reset holds.
            try std.Io.Dir.cwd().createDirPath(std.testing.io, fixture.paths.workbenchDir());
            var store = try history_store.Store.init(std.testing.io, a, fixture.paths.workbenchDir());
            defer store.deinit();
            store.migrations = product_control.history_migrations[0..before_reset];
            var published = (try store.load(a, 1)).?;
            published.deinit();
            var candidate: product_task.history.Candidate = .{
                .value = .{ .default_permission_profile = "approval_required", .default_approval_mode = mode, .next_workspace_id = 1, .next_workspace_recent_order = 1, .next_task_id = 1, .next_task_recent_order = 1, .workspaces = &.{}, .tasks = &.{} },
                .preserved = .{},
            };
            try std.testing.expectEqual(product_task.history.Commit.committed, store.commit(&candidate, true));
        }
        var stores: Stores = undefined;
        const control = try a.create(product_control.Runtime);
        defer a.destroy(control);
        try fixture.launch(&stores, control);
        defer stores.deinit();
        defer control.deinit();
        try std.testing.expectEqual(.ready, control.history_writer.health);
        try std.testing.expectEqual(product_control.ApprovalMode.auto_review, control.defaultApprovalMode());
    }
}

test "SQLite history startup keeps the blobs of Tasks it holds but cannot restore" {
    const a = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var fixture: RecoveryFixture = undefined;
    try fixture.init(&temporary);
    defer fixture.deinit();
    {
        // Task 300 is a record this build cannot read, kept as it is; Task
        // 301 is known only by a failure record. Both are this history's.
        try std.Io.Dir.cwd().createDirPath(std.testing.io, fixture.paths.workbenchDir());
        var store = try history_store.Store.init(std.testing.io, a, fixture.paths.workbenchDir());
        defer store.deinit();
        var published = (try store.load(a, 1)).?;
        published.deinit();
        var failures = [_]product_task.history.TaskFailureWire{.{ .task_id = 301, .recent_order = 301, .reason = "payload_checksum" }};
        var candidate: product_task.history.Candidate = .{
            .value = .{ .next_workspace_id = 1, .next_workspace_recent_order = 1, .next_task_id = 302, .next_task_recent_order = 302, .workspaces = &.{}, .tasks = &.{}, .failures = &failures },
            .preserved = .{ .retained = &.{.{ .kind = .task, .id = 300, .order = 300, .payload = "{\"future\":true}" }} },
        };
        try std.testing.expectEqual(product_task.history.Commit.committed, store.commit(&candidate, true));
    }
    const unreadable = try fixture.writeBlobs(300);
    const failed = try fixture.writeBlobs(301);
    var stores: Stores = undefined;
    const control = try a.create(product_control.Runtime);
    defer a.destroy(control);
    try fixture.launch(&stores, control);
    defer stores.deinit();
    defer control.deinit();
    try std.testing.expectEqual(.ready, control.history_writer.health);
    try std.testing.expectEqual([2][3]bool{ .{ true, true, true }, .{ true, true, true } }, [2][3]bool{
        try RecoveryFixture.kept(&stores, unreadable),
        try RecoveryFixture.kept(&stores, failed),
    });
}
