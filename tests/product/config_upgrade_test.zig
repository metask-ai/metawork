//! A data directory 0.3.10 left, opened by this version: every configuration
//! file it wrote reaches `settings` whole, or stays in use where it was,
//! whatever interrupts the move or stands in its way
//! (src/app/earlier_places.zig). The samples are what releases wrote
//! (stored_formats/); each owner reads its own back.
const std = @import("std");
const builtin = @import("builtin");
const config_file = @import("config_file");
const fs = @import("metawork_fs_contract");
const engine = @import("metawork_fs_engine");
const app = @import("app_config_files");
const mcp = @import("product_mcp_configuration");
const models = @import("product_models_registry");
const schedule = @import("product_schedule_persistence");
const enablement = @import("product_skill_enablement");
const management = @import("product_skill_management");
const workspace = @import("product_workspace_configuration");
const memory = @import("metawork_product_memory").format;

const testing = std.testing;
const io = testing.io;
const Config = config_file.Config;

const system = if (builtin.os.tag == .windows) "windows" else "posix";
const change = "{\"schema_version\":1,\"base_generation\":6,\"target_generation\":7,\"candidate_locators\":[\"v1/new\"],\"retired_locators\":[]}";
const copy_id = "0123456789abcdef0123456789abcdef";

const Sample = struct { config: Config, earlier: []const u8, now: []const u8, bytes: []const u8, max_bytes: usize };

fn sample(config: Config, earlier: []const u8, now: []const u8, comptime name: []const u8, max_bytes: usize) Sample {
    return .{ .config = config, .earlier = earlier, .now = now, .bytes = @embedFile("stored_formats/" ++ name), .max_bytes = max_bytes };
}

const samples = [_]Sample{
    sample(.custom_models, "account/models.json", "settings/models.json", "models-3.json", models.max_store_bytes),
    sample(.reasoning_efforts, "account/reasoning-efforts.json", "settings/reasoning-efforts.json", "reasoning-efforts-1.json", models.max_store_bytes),
    sample(.connectors, "mcp/registry.json", "settings/connectors.json", "mcp-registry-4.json", mcp.max_store_bytes),
    sample(.scheduled_tasks, "workbench/scheduled-tasks.json", "settings/scheduled-tasks.json", "scheduled-tasks-1.json", schedule.max_store_bytes),
    sample(.skill_enablement, "workbench/skill-enablement.json", "settings/skill-enablement.json", "skill-enablement-1.json", enablement.max_store_bytes),
    sample(.skill_installations, "workbench/skill-management.json", "settings/skill-management.json", "skill-management-1.json", management.max_store_bytes),
    sample(.automatic_workspaces, "workbench/automatic-workspace-root.store", "settings/workspace-location.json", "automatic-workspace-root-1." ++ system ++ ".json", workspace.max_store_bytes),
    sample(.memory, "memory/settings.json", "settings/memory.json", "memory-settings-1.json", memory.max_settings_file_bytes),
};

/// The data directory, and what starts a launch on it.
const Data = struct {
    engine: engine.Engine,
    tmp: testing.TmpDir,
    root: [:0]u8,
    directories: app.data_directories.Paths,

    fn init(self: *Data) !void {
        self.engine.init(io);
        self.tmp = testing.tmpDir(.{ .iterate = true });
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        self.directories = try app.data_directories.paths(testing.allocator, self.root);
        for ([_][]const u8{ "account", "mcp", "workbench", "memory" }) |name| try self.tmp.dir.createDirPath(io, name);
    }

    /// As 0.3.10 left it.
    fn seed(self: *Data) !void {
        try self.init();
        for (samples) |one| try self.write(one.earlier, one.bytes);
    }

    fn deinit(self: *Data) void {
        app.data_directories.freePaths(testing.allocator, &self.directories);
        testing.allocator.free(self.root);
        self.tmp.cleanup();
        self.engine.deinit();
    }

    fn launch(self: *Data) app.ConfigFiles {
        return self.launchWith(self.engine.files(0));
    }

    fn launchWith(self: *Data, files: fs.Files) app.ConfigFiles {
        return .init(io, files, null, &self.directories);
    }

    fn write(self: *Data, path: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
    }

    fn expect(self: *Data, path: []const u8, expected: ?[]const u8) !void {
        errdefer std.debug.print("at {s}\n", .{path});
        const bytes = self.tmp.dir.readFileAlloc(io, path, testing.allocator, .limited(1 << 20)) catch |err| {
            if (err != error.FileNotFound) return err;
            return testing.expect(expected == null);
        };
        defer testing.allocator.free(bytes);
        try testing.expectEqualStrings(expected orelse return error.TestUnexpectedResult, bytes);
    }

    fn expectMoved(self: *Data, one: Sample) !void {
        try self.expect(one.earlier, null);
        try self.expect(one.now, one.bytes);
    }

    /// Exactly these entries, in any order.
    fn expectEntries(self: *Data, path: []const u8, names: []const []const u8) !void {
        var dir = try self.tmp.dir.openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var entries = dir.iterate();
        var count: usize = 0;
        while (try entries.next(io)) |entry| : (count += 1) {
            for (names) |name| {
                if (std.mem.eql(u8, name, entry.name)) break;
            } else {
                std.debug.print("unexpected {s}/{s}\n", .{ path, entry.name });
                return error.TestUnexpectedResult;
            }
        }
        try testing.expectEqual(names.len, count);
    }
};

/// What the owner of `one` reads in this launch.
fn expectOwnerReads(configs: *const app.ConfigFiles, one: Sample) !void {
    const bytes = (try (try configs.file(one.config)).load(testing.allocator, one.max_bytes)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(one.bytes, bytes);
}

test "every file 0.3.10 wrote is in `settings` after one launch, and its owner reads it" {
    var data: Data = undefined;
    try data.seed();
    defer data.deinit();
    try data.tmp.dir.createDirPath(io, "settings");
    try data.write("settings/settings.json", "{\"schema\":1,\"automatic_error_reports\":false}");
    for (0..2) |_| {
        const configs = data.launch();
        for (samples) |one| {
            try data.expectMoved(one);
            try expectOwnerReads(&configs, one);
        }
        try data.expect("settings/settings.json", "{\"schema\":1,\"automatic_error_reports\":false}");
        try testing.expect(configs.notices().eql(.empty));
    }
    for ([_][]const u8{ "account", "mcp", "workbench", "memory" }) |name| try data.expectEntries(name, &.{});
    // And each owner's own code opens what is there.
    const configs = data.launch();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect((try models.readCredentialAccounts(arena, try configs.file(.custom_models))).?.live.len != 0);
    try testing.expect((try mcp.readCredentialLocators(arena, try configs.file(.connectors), try configs.file(.connector_change), mcp.testing.limits)).?.len != 0);
}

test "a data directory without earlier files starts in `settings`" {
    var data: Data = undefined;
    try data.init();
    defer data.deinit();
    const configs = data.launch();
    for (std.enums.values(Config)) |config| {
        const file = try configs.file(config);
        try testing.expect(try file.load(testing.allocator, 1024) == null);
        try file.commit("{}");
    }
    try data.expectEntries("settings", &.{
        "models.json",           "reasoning-efforts.json",  "connectors.json", "connector-change.json", "scheduled-tasks.json", "skill-enablement.json",
        "skill-management.json", "workspace-location.json", "memory.json",     "settings.json",         "web-sites.json",
    });
}

test "a launch that ends between any two steps loses nothing, and the next one finishes" {
    const unseen = ".models." ++ copy_id ++ ".unseen.quarantine";
    const seen = ".scheduled-tasks.recovery.0123456789abcdef.quarantine";
    for ([_]bool{ false, true }) |unconfirmed| {
        var left: usize = 0;
        while (true) : (left += 1) {
            var data: Data = undefined;
            try data.seed();
            defer data.deinit();
            try data.write("account/" ++ unseen, "damaged models");
            try data.write("workbench/" ++ seen, "damaged plans");
            try data.write("workbench/.scheduled-tasks.0123456789abcdef.tmp", "half");
            try data.write("mcp/.registry.lock", "");
            var interrupted: config_file.testing.Interrupted = .{ .inner = data.engine.files(0), .left = left, .unconfirmed = unconfirmed };
            _ = data.launchWith(interrupted.files());
            // Whole in one place or the other, never in both or neither.
            for (samples) |one| {
                const moved = if (data.tmp.dir.statFile(io, one.now, .{})) |_| true else |_| false;
                try data.expect(one.earlier, if (moved) null else one.bytes);
                if (moved) try data.expect(one.now, one.bytes);
            }
            const configs = data.launch();
            for (samples) |one| {
                try data.expectMoved(one);
                try expectOwnerReads(&configs, one);
            }
            try data.expect("settings/" ++ unseen, "damaged models");
            try data.expect("settings/" ++ seen, "damaged plans");
            try testing.expect(configs.notices().eql(.initOne(.custom_models)));
            for ([_][]const u8{ "account", "mcp", "workbench", "memory" }) |name| try data.expectEntries(name, &.{});
            if (!interrupted.stopped) break;
        }
        try testing.expect(left > samples.len);
    }
}

test "a file that cannot be renamed is used where it is until it can" {
    {
        var data: Data = undefined;
        try data.seed();
        defer data.deinit();
        var held: [samples.len]InUse = undefined;
        for (samples, &held) |one, *slot| slot.* = try InUse.hold(data.root, one.earlier);
        {
            defer for (held) |one| one.release();
            const configs = data.launch();
            for (samples) |one| {
                try data.expect(one.now, null);
                try testing.expectEqualStrings(std.fs.path.basename(one.earlier), (try configs.file(one.config)).name);
            }
        }
        const configs = data.launch();
        for (samples) |one| {
            try data.expectMoved(one);
            try expectOwnerReads(&configs, one);
        }
    }
    // One such file holds up no other.
    var data: Data = undefined;
    try data.seed();
    defer data.deinit();
    const held = try InUse.hold(data.root, "memory/settings.json");
    defer held.release();
    _ = data.launch();
    for (samples) |one| if (one.config == .memory) try data.expect(one.now, null) else try data.expectMoved(one);
}

test "a file that cannot be read moves as it is, and is there once it can be" {
    var data: Data = undefined;
    try data.seed();
    defer data.deinit();
    var held: [samples.len]config_file.testing.Unreadable = undefined;
    for (samples, &held) |one, *slot| slot.* = try .hold(data.tmp.dir, one.earlier);
    {
        defer for (&held) |*one| one.release();
        const configs = data.launch();
        for (samples) |one| if ((try configs.file(one.config)).load(testing.allocator, one.max_bytes)) |_| return error.TestUnexpectedResult else |_| {};
    }
    if (builtin.os.tag != .windows) for (samples) |one| try data.tmp.dir.setFilePermissions(io, one.now, .fromMode(0o600), .{});
    const configs = data.launch();
    for (samples) |one| {
        try data.expectMoved(one);
        try expectOwnerReads(&configs, one);
    }
}

test "a directory nobody may look into keeps its files, and hides none that moved" {
    // An earlier directory: its files stay in use there, unread.
    for ([_][]const u8{ "account", "mcp", "workbench", "memory" }) |name| {
        var data: Data = undefined;
        try data.seed();
        defer data.deinit();
        try data.write("workbench/.scheduled-tasks." ++ copy_id ++ ".unseen.quarantine", "damaged plans");
        {
            const denied: Denied = try .hold(data.root, name);
            defer denied.release();
            const configs = data.launch();
            for (samples) |one| {
                if (!std.mem.startsWith(u8, one.earlier, name)) {
                    try data.expectMoved(one);
                    continue;
                }
                // Nothing took its place in `settings`.
                try data.expect(one.now, null);
                if ((try configs.file(one.config)).load(testing.allocator, one.max_bytes)) |_| return error.TestUnexpectedResult else |_| {}
                if (one.config == .custom_models or one.config == .connectors) {
                    // What was set aside there cannot be known either.
                    if (configs.hasCopy(one.config)) |_| return error.TestUnexpectedResult else |_| {}
                }
            }
        }
        const configs = data.launch();
        for (samples) |one| {
            try data.expectMoved(one);
            try expectOwnerReads(&configs, one);
        }
    }
    // `settings` itself: no file can be used, whether it had moved or not,
    // and none is made anywhere.
    for ([_]bool{ false, true }) |moved| {
        var data: Data = undefined;
        try data.seed();
        defer data.deinit();
        if (moved) _ = data.launch() else try data.tmp.dir.createDirPath(io, "settings");
        {
            const denied: Denied = try .hold(data.root, "settings");
            defer denied.release();
            const configs = data.launch();
            for (samples) |one| if (configs.file(one.config)) |_| return error.TestUnexpectedResult else |_| {};
            if (configs.file(.connector_change)) |_| return error.TestUnexpectedResult else |_| {}
        }
        for (samples) |one| {
            try data.expect(one.earlier, if (moved) null else one.bytes);
            try data.expect(one.now, if (moved) one.bytes else null);
        }
        const configs = data.launch();
        for (samples) |one| {
            try data.expectMoved(one);
            try expectOwnerReads(&configs, one);
        }
    }
}

test "a file in both places is used from `settings`, and the earlier one stays as it is" {
    var data: Data = undefined;
    try data.seed();
    defer data.deinit();
    _ = data.launch();
    for (samples) |one| try data.write(one.earlier, "an earlier release ran again");
    const configs = data.launch();
    for (samples) |one| {
        try expectOwnerReads(&configs, one);
        try data.expect(one.earlier, "an earlier release ran again");
    }
}

test "set-aside copies move before their file, and stay known until they do" {
    const unseen = ".models." ++ copy_id ++ ".unseen.quarantine";
    const seen = ".registry." ++ copy_id ++ ".quarantine";
    var data: Data = undefined;
    try data.seed();
    defer data.deinit();
    try data.write("account/" ++ unseen, "damaged models");
    try data.write("mcp/" ++ seen, "damaged connectors");
    {
        // No rename works: each file waits with its copies.
        var interrupted: config_file.testing.Interrupted = .{ .inner = data.engine.files(0), .left = 0 };
        const configs = data.launchWith(interrupted.files());
        try testing.expectEqualStrings("models.json", (try configs.file(.custom_models)).name);
        try testing.expect(std.mem.endsWith(u8, (try configs.file(.custom_models)).directory, "account"));
        try testing.expect(try configs.hasCopy(.custom_models) and try configs.hasCopy(.connectors));
        try testing.expect(!try configs.hasCopy(.scheduled_tasks));
        try testing.expect(configs.notices().eql(.initOne(.custom_models)));
    }
    {
        // Only the copies' own renames fail: the file still waits.
        const stuck: OneName = .{ .inner = data.engine.files(0), .name = unseen };
        const configs = data.launchWith(stuck.files());
        try data.expect("account/models.json", samples[0].bytes);
        try data.expect("settings/models.json", null);
        try testing.expect(try configs.hasCopy(.custom_models));
        // Seen where it is, it is not shown again.
        configs.acknowledge(.initOne(.custom_models));
        try testing.expect(configs.notices().eql(.empty));
        try testing.expect(try configs.hasCopy(.custom_models));
    }
    const configs = data.launch();
    try data.expectMoved(samples[0]);
    try data.expect("settings/.models." ++ copy_id ++ ".quarantine", "damaged models");
    try data.expect("settings/" ++ seen, "damaged connectors");
    try testing.expect(try configs.hasCopy(.custom_models) and try configs.hasCopy(.connectors));
    try testing.expect(configs.notices().eql(.empty));
}

test "what 0.3.10 left of setting connectors aside still counts as a copy, and stays" {
    for ([_][]const u8{ "finished-0123456789abcdef", "pending-registry", "pending-journal" }) |name| {
        var data: Data = undefined;
        try data.seed();
        defer data.deinit();
        var path: [80]u8 = undefined;
        const directory = try std.fmt.bufPrint(&path, "mcp/.quarantine/{s}", .{name});
        try data.tmp.dir.createDirPath(io, directory);
        for (0..2) |_| {
            const configs = data.launch();
            try data.expectMoved(samples[2]);
            try testing.expect(try configs.hasCopy(.connectors));
            try testing.expect(configs.notices().eql(.empty));
            _ = try data.tmp.dir.statFile(io, directory, .{});
        }
    }
}

test "connectors with an unfinished change stay with it until it is finished" {
    var data: Data = undefined;
    try data.seed();
    defer data.deinit();
    try data.write("mcp/transaction.json", change);
    for (0..2) |_| {
        const configs = data.launch();
        try data.expect("mcp/registry.json", samples[2].bytes);
        try data.expect("mcp/transaction.json", change);
        try data.expectEntries("settings", &.{ "models.json", "reasoning-efforts.json", "scheduled-tasks.json", "skill-enablement.json", "skill-management.json", "workspace-location.json", "memory.json" });
        for ([_]Config{ .connectors, .connector_change }) |config|
            try testing.expect(std.mem.endsWith(u8, (try configs.file(config)).directory, "mcp"));
    }
    {
        // MCP startup finishes the change where it is.
        const configs = data.launch();
        var store: mcp.FileStore = .{ .registry = try configs.file(.connectors), .transaction = try configs.file(.connector_change) };
        try store.clearTransaction();
    }
    const configs = data.launch();
    try data.expectMoved(samples[2]);
    try expectOwnerReads(&configs, samples[2]);
    try testing.expectEqualStrings("connector-change.json", (try configs.file(.connector_change)).name);
    try data.expectEntries("mcp", &.{});
}

test "the first connector's unfinished change is finished where it is, before there is a connector file" {
    const first = "{\"schema_version\":1,\"base_generation\":0,\"target_generation\":1,\"candidate_locators\":[\"v1/new\"],\"retired_locators\":[]}";
    const Vault = struct {
        deleted: usize = 0,

        fn delete(context: ?*anyopaque, locator: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.deleted += 1;
            return std.mem.eql(u8, locator, "v1/new");
        }
    };
    {
        var data: Data = undefined;
        try data.init();
        defer data.deinit();
        try data.write("mcp/transaction.json", first);
        var vault: Vault = .{};
        for ([_]bool{ true, false }) |unfinished| {
            const configs = data.launch();
            const registry = try configs.file(.connectors);
            const transaction = try configs.file(.connector_change);
            for ([_]config_file.File{ registry, transaction }) |file|
                try testing.expectEqualStrings(if (unfinished) "mcp" else "settings", std.fs.path.basename(file.directory));
            // What MCP startup does with them (src/app/mcp_startup.zig).
            var store: mcp.FileStore = .{ .registry = registry, .transaction = transaction };
            try testing.expect(try store.loadAlloc(testing.allocator) == null);
            const cleanup: mcp.CredentialCleanup = .{ .context = &vault, .available = true, .delete_fn = Vault.delete };
            try testing.expectEqual(unfinished, try store.recoverPendingCredentialTransaction(testing.allocator, null, cleanup, mcp.testing.limits));
            try testing.expectEqual(@as(usize, 1), vault.deleted);
            try data.expectEntries("mcp", &.{});
        }
    }
    // Connectors in `settings` are the ones in use, and while nobody can say
    // whether there are any, none are.
    var data: Data = undefined;
    try data.init();
    defer data.deinit();
    try data.tmp.dir.createDirPath(io, "settings");
    try data.write("mcp/transaction.json", first);
    {
        const denied: Denied = try .hold(data.root, "settings");
        defer denied.release();
        const configs = data.launch();
        for ([_]Config{ .connectors, .connector_change }) |config|
            if (configs.file(config)) |_| return error.TestUnexpectedResult else |_| {};
    }
    try data.write("settings/connectors.json", samples[2].bytes);
    const configs = data.launch();
    try expectOwnerReads(&configs, samples[2]);
    try testing.expectEqualStrings("connector-change.json", (try configs.file(.connector_change)).name);
    try data.expect("mcp/transaction.json", first);
}

test "half-written files and the retired lock go, and what is not known stays" {
    var data: Data = undefined;
    try data.seed();
    defer data.deinit();
    const known = [_][]const u8{
        "account/.models.0123456789abcdef.tmp",             "account/.reasoning-efforts.0123456789abcdef.tmp",          "mcp/.registry.0123456789abcdef.tmp",
        "mcp/.transaction.0123456789abcdef.tmp",            "workbench/.scheduled-tasks.0123456789abcdef.tmp",          "workbench/.skill-enablement.0123456789abcdef.tmp",
        "workbench/.skill-management.0123456789abcdef.tmp", "workbench/.automatic-workspace-root.0123456789abcdef.tmp", "memory/.memory.0123456789abcdef.tmp",
        "mcp/.registry.lock",
    };
    const unknown = [_][]const u8{
        "workbench/.scheduled-tasks.recovery.0123456789abcdef.bak", "workbench/.automatic-workspace-root.recovery.0123456789abcdef.pending",
        "account/notes.txt",                                        "mcp/registry.json.old",
    };
    for (known ++ unknown) |path| try data.write(path, "x");
    _ = data.launch();
    for (known) |path| try data.expect(path, null);
    for (unknown) |path| try data.expect(path, "x");
    for (samples) |one| try data.expectMoved(one);
}

test "the message cache kept in the data directory itself is removed by name" {
    var data: Data = undefined;
    try data.init();
    defer data.deinit();
    const gone = [_][]const u8{ "message.sqlite", "message.sqlite-wal", "message.sqlite-shm", "message.sqlite.quarantine", "message.sqlite.quarantine-wal", "message.sqlite.quarantine-shm" };
    for (gone) |name| try data.write(name, "x");
    try data.write("message.sqlite.mine", "kept");
    try data.tmp.dir.createDirPath(io, "cache");
    try data.write("cache/message.sqlite", "the new one");
    for (0..2) |_| {
        app.earlier_places.removeMessageCache(io, data.engine.files(0), data.root);
        for (gone) |name| try data.expect(name, null);
        try data.expect("message.sqlite.mine", "kept");
        try data.expect("cache/message.sqlite", "the new one");
    }
}

/// Files that refuse to rename one name.
const OneName = struct {
    inner: fs.Files,
    name: []const u8,

    fn files(self: *const OneName) fs.Files {
        return .{ .context = @constCast(self), .vtable = &vtable };
    }

    const vtable: fs.Files.VTable = vtable: {
        var table: fs.Files.VTable = undefined;
        table.ensure_dir = ensureDir;
        table.open_dir = openDir;
        table.move = move;
        table.remove = remove;
        table.sweep = sweep;
        break :vtable table;
    };

    fn of(context: *anyopaque) *const OneName {
        return @ptrCast(@alignCast(context));
    }

    fn ensureDir(context: *anyopaque, on: std.Io, parent: std.Io.Dir, name: []const u8, diagnostic: ?*fs.Diagnostic) fs.Error!std.Io.Dir {
        return of(context).inner.ensureDir(on, parent, name, diagnostic);
    }

    fn openDir(context: *anyopaque, on: std.Io, parent: std.Io.Dir, name: []const u8, options: fs.OpenDirOptions, diagnostic: ?*fs.Diagnostic) fs.Error!std.Io.Dir {
        return of(context).inner.openDir(on, parent, name, options, diagnostic);
    }

    fn move(context: *anyopaque, on: std.Io, from_dir: std.Io.Dir, from: []const u8, to_dir: std.Io.Dir, to: []const u8, mode: fs.Mode, diagnostic: ?*fs.Diagnostic) fs.Error!void {
        const self = of(context);
        // Setting it aside once more, as seen, is another name's business.
        if (std.mem.eql(u8, from, self.name) and std.mem.eql(u8, to, self.name)) return error.InUse;
        return self.inner.move(on, from_dir, from, to_dir, to, mode, diagnostic);
    }

    fn remove(context: *anyopaque, on: std.Io, dir: std.Io.Dir, name: []const u8, diagnostic: ?*fs.Diagnostic) fs.Error!void {
        return of(context).inner.remove(on, dir, name, diagnostic);
    }

    fn sweep(context: *anyopaque, on: std.Io, dir: std.Io.Dir, prefix: fs.Prefix) fs.Sweep {
        return of(context).inner.sweep(on, dir, prefix);
    }
};

/// A directory whose entries nobody may list, open or change.
const Denied = struct {
    root: []const u8,
    name: []const u8,

    const everyone = "*S-1-1-0";

    fn hold(root: []const u8, name: []const u8) !Denied {
        const self: Denied = .{ .root = root, .name = name };
        if (builtin.os.tag == .windows) {
            // Listing, making entries, passing through to one, and reading
            // the entries' own facts.
            try self.icacls("/deny", everyone ++ ":(OI)(CI)(RX,W)");
            return self;
        }
        try self.permit(0);
        if (std.Io.Dir.openDirAbsolute(io, root, .{})) |opened| {
            var parent = opened;
            defer parent.close(io);
            if (parent.openDir(io, name, .{ .iterate = true })) |inside| {
                inside.close(io);
                try self.permit(0o700);
                return error.SkipZigTest; // A privileged process can bypass the mode bits.
            } else |_| {}
        } else |err| return err;
        return self;
    }

    fn release(self: Denied) void {
        if (builtin.os.tag == .windows)
            self.icacls("/remove:d", everyone) catch unreachable
        else
            self.permit(0o700) catch unreachable;
    }

    fn permit(self: Denied, mode: u16) !void {
        if (builtin.os.tag == .windows) unreachable;
        var parent = try std.Io.Dir.openDirAbsolute(io, self.root, .{});
        defer parent.close(io);
        try parent.setFilePermissions(io, self.name, .fromMode(mode), .{});
    }

    fn icacls(self: Denied, option: []const u8, value: []const u8) !void {
        const path = try std.fs.path.join(testing.allocator, &.{ self.root, self.name });
        defer testing.allocator.free(path);
        const result = try std.process.run(testing.allocator, io, .{ .argv = &.{ "icacls.exe", path, option, value }, .create_no_window = true });
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) return error.TestObstacle;
    }
};

/// Holds a file so that no other program may rename it: opened without
/// sharing on Windows, in a directory that refuses changes elsewhere.
const InUse = struct {
    file: std.Io.File,
    directory: ?std.Io.Dir,

    fn hold(root: []const u8, path: []const u8) !InUse {
        var dir = try std.Io.Dir.openDirAbsolute(io, root, .{});
        defer dir.close(io);
        if (builtin.os.tag == .windows) {
            const full = try std.fs.path.join(testing.allocator, &.{ root, path });
            defer testing.allocator.free(full);
            const wide = try std.unicode.utf8ToUtf16LeAllocZ(testing.allocator, full);
            defer testing.allocator.free(wide);
            const handle = windows.CreateFileW(wide.ptr, windows.generic_read, 0, null, windows.open_existing, 0, null);
            if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.TestObstacle;
            return .{ .file = .{ .handle = handle, .flags = .{ .nonblocking = false } }, .directory = null };
        }
        const directory = try dir.openDir(io, std.fs.path.dirname(path).?, .{});
        errdefer directory.close(io);
        const file = try dir.openFile(io, path, .{});
        try directory.setFilePermissions(io, ".", .fromMode(0o500), .{});
        if (directory.createFile(io, "probe", .{})) |probe| {
            probe.close(io);
            return error.SkipZigTest; // A privileged process can bypass the mode bits.
        } else |_| return .{ .file = file, .directory = directory };
    }

    fn release(self: InUse) void {
        if (builtin.os.tag != .windows) if (self.directory) |directory| {
            directory.setFilePermissions(io, ".", .fromMode(0o700), .{}) catch unreachable;
            directory.close(io);
        };
        self.file.close(io);
    }

    const windows = struct {
        const generic_read: u32 = 0x8000_0000;
        const open_existing: u32 = 3;
        extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?std.os.windows.HANDLE) callconv(.winapi) std.os.windows.HANDLE;
    };
};
