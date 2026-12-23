//! The identity migration end to end, in temporary directories and an
//! in-memory credential store under test service names: never a real data
//! root and never the system credential store.
const std = @import("std");
const builtin = @import("builtin");
const log = @import("metawork_log_contract");
const fs_engine = @import("metawork_fs_engine");
const models_providers = @import("product_models_providers");
const models_ports = @import("product_models_ports");
const models_metask = @import("product_models_metask");
const mcp_configuration = @import("metawork_product_mcp").contract;
const product_control = @import("metawork_product_control");
const app_identity = @import("metawork_app_identity");
const fs_clients = @import("../fs_clients.zig");
const startup = @import("../startup_migration.zig");
const root = @import("root.zig");
const legacy = @import("legacy.zig");
const record_api = @import("record.zig");
const data_root = @import("data_root.zig");
const credentials = @import("credentials.zig");
const legacy_import = @import("legacy_import.zig");
const faults_api = @import("faults.zig");
const app_settings = @import("../settings.zig");
const data_directories = @import("../data_directories.zig");
const ConfigFiles = @import("../config_files.zig").ConfigFiles;
const config_file = @import("config_file");

const testing = std.testing;
const io = testing.io;
const settings_directory = data_directories.Directory.settings.name();

const test_services: root.Services = .{
    .account = .{ .old = "metawork-rm-test.old.account", .new = "metawork-rm-test.new.account" },
    .models = .{ .old = "metawork-rm-test.old.models", .new = "metawork-rm-test.new.models" },
    .mcp = .{ .old = "metawork-rm-test.old.mcp", .new = "metawork-rm-test.new.mcp" },
};

const token_account = "metask-refresh-token";
const marker_account = "metask-refresh-in-flight";
const live_slot = models_ports.credential_slot_prefix ++ "0123456789abcdef0123456789abcdef";
const queued_slot = models_ports.credential_slot_prefix ++ "fedcba9876543210fedcba9876543210";
const mcp_locator = "v1/0123456789abcdef0123456789abcdef";
const mcp_registry =
    \\{"schema_version":1,"generation":4,"servers":[{"id":"remote","namespace":"remote","display_name":"Remote","enabled":true,"negotiation":"automatic","timeout_ms":1000,"transport":{"kind":"streamable_http","url":"https://mcp.example.test/rpc","headers":[{"name":"Authorization","value":{"credential_ref":"v1/0123456789abcdef0123456789abcdef"}}]},"tools":[]}]}
;

/// An in-memory credential store, keyed by service and account.
const FakeStore = struct {
    entries: std.StringHashMapUnmanaged([]u8) = .empty,
    /// The next write of this account reads back something else, once.
    corrupt_readback_of: ?[]const u8 = null,
    corrupted: ?[]const u8 = null,
    /// Deletes under this service fail, as macOS refuses a program not at
    /// the path that created the entry.
    undeletable_service: ?[]const u8 = null,
    /// What those deletes say.
    undeletable_error: credentials.StoreError = error.StoreFailed,
    reads: usize = 0,
    /// Reads of a value under an old service; on macOS each asks the user.
    old_reads: usize = 0,

    fn deinit(self: *FakeStore) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            testing.allocator.free(entry.key_ptr.*);
            testing.allocator.free(entry.value_ptr.*);
        }
        self.entries.deinit(testing.allocator);
    }

    fn keyOf(service: []const u8, account: []const u8) ![]u8 {
        return std.mem.concat(testing.allocator, u8, &.{ service, "\x00", account });
    }

    fn put(self: *FakeStore, service: []const u8, account: []const u8, secret: []const u8) !void {
        const key = try keyOf(service, account);
        const result = try self.entries.getOrPut(testing.allocator, key);
        if (result.found_existing) {
            testing.allocator.free(key);
            testing.allocator.free(result.value_ptr.*);
        }
        result.value_ptr.* = try testing.allocator.dupe(u8, secret);
    }

    fn value(self: *FakeStore, service: []const u8, account: []const u8) ?[]const u8 {
        const key = keyOf(service, account) catch unreachable;
        defer testing.allocator.free(key);
        return self.entries.get(key);
    }

    fn remove(self: *FakeStore, service: []const u8, account: []const u8) bool {
        const key = keyOf(service, account) catch unreachable;
        defer testing.allocator.free(key);
        const removed = self.entries.fetchRemove(key) orelse return false;
        testing.allocator.free(removed.key);
        testing.allocator.free(removed.value);
        return true;
    }

    fn store(self: *FakeStore) credentials.Store {
        return .{ .context = self, .get_fn = get, .set_fn = set, .delete_fn = delete };
    }

    fn reader(self: *FakeStore) credentials.LegacyReader {
        return .{ .context = self, .read_fn = read };
    }

    fn presence(self: *FakeStore) credentials.Presence {
        return .{ .context = self, .present_fn = present };
    }

    /// Whether an entry exists, without reading its value.
    fn present(context: *anyopaque, key: credentials.Key) credentials.StoreError!bool {
        const self: *FakeStore = @ptrCast(@alignCast(context));
        return self.value(key.service, key.account) != null;
    }

    fn get(context: *anyopaque, key: credentials.Key, buffer: []u8) credentials.StoreError!?[]const u8 {
        const self: *FakeStore = @ptrCast(@alignCast(context));
        self.reads += 1;
        if (std.mem.startsWith(u8, key.service, "metawork-rm-test.old.")) self.old_reads += 1;
        const stored = self.value(key.service, key.account) orelse return null;
        if (self.corrupted) |account| if (std.mem.eql(u8, account, key.account)) {
            self.corrupted = null;
            @memcpy(buffer[0..3], "bad");
            return buffer[0..3];
        };
        @memcpy(buffer[0..stored.len], stored);
        return buffer[0..stored.len];
    }

    fn set(context: *anyopaque, key: credentials.Key, secret: []const u8) credentials.StoreError!void {
        const self: *FakeStore = @ptrCast(@alignCast(context));
        self.put(key.service, key.account, secret) catch return error.StoreFailed;
        if (self.corrupt_readback_of) |account| if (std.mem.eql(u8, account, key.account)) {
            self.corrupt_readback_of = null;
            self.corrupted = key.account;
        };
    }

    fn delete(context: *anyopaque, key: credentials.Key) credentials.StoreError!bool {
        const self: *FakeStore = @ptrCast(@alignCast(context));
        if (self.undeletable_service) |service| if (std.mem.eql(u8, service, key.service)) return self.undeletable_error;
        return self.remove(key.service, key.account);
    }

    fn read(context: *anyopaque, key: credentials.Key, buffer: []u8) credentials.ReadError!?[]const u8 {
        return get(context, key, buffer) catch error.StoreFailed;
    }
};

/// Stands in for the old root's data-root lease: renaming a directory with
/// open handles inside fails on Windows, where these tests also run.
const FakeLeases = struct {
    /// Another process holds the old root.
    foreign: bool = false,
    /// It lets the old root go after refusing this many times.
    refusals: usize = 0,
    held: bool = false,
    /// What that process does while this one is refused.
    meanwhile: ?*Env = null,
    /// The old root vanishes under the lease: that process moved it.
    vanish: bool = false,

    fn leases(self: *FakeLeases) data_root.Leases {
        return .{ .context = self, .acquire_fn = acquire, .release_fn = release };
    }

    fn acquire(context: *anyopaque, _: std.Io, _: []const u8) anyerror!bool {
        const self: *FakeLeases = @ptrCast(@alignCast(context));
        if (self.foreign or self.vanish) {
            if (self.meanwhile) |other| {
                self.meanwhile = null;
                // The other instance of this version moves the root.
                var free: FakeLeases = .{};
                var unexamined: ?anyerror = null;
                _ = try data_root.prepareSteps(testing.allocator, io, other.files(), other.layout(), free.leases(), .{ .attempts = 0 }, &unexamined, null);
            }
            if (self.vanish) return error.FileNotFound;
            return false;
        }
        if (self.refusals != 0) {
            self.refusals -= 1;
            return false;
        }
        try testing.expect(!self.held);
        self.held = true;
        return true;
    }

    fn release(context: *anyopaque) void {
        const self: *FakeLeases = @ptrCast(@alignCast(context));
        self.held = false;
    }
};

const Env = struct {
    tmp: testing.TmpDir,
    engine: fs_engine.Engine,
    store: FakeStore = .{},
    leases: FakeLeases = .{},
    base: [:0]u8,
    parent: []u8,
    /// Where the 0.3.x data lives: the old root on macOS, the data root on
    /// Windows.
    seeded: []u8,
    relocations: usize = 0,
    /// macOS: old entries are left for the user, never read.
    leave: bool = false,
    retire: credentials.Retire = .delete,

    fn init(self: *Env, layout_kind: enum { macos, windows }) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}), .engine = undefined, .base = undefined, .parent = undefined, .seeded = undefined };
        self.engine.init(io);
        try self.tmp.dir.createDirPath(io, "Application Support");
        self.base = try self.tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        self.parent = try std.fs.path.join(testing.allocator, &.{ self.base, "Application Support" });
        self.seeded = switch (layout_kind) {
            .macos => try std.fs.path.join(testing.allocator, &.{ self.parent, legacy.macos_data_directory_name }),
            .windows => try std.fs.path.join(testing.allocator, &.{ self.parent, "MetaWork", "Data" }),
        };
        try seedData(self.seeded);
        try self.store.put(test_services.account.old, token_account, "token-one");
        try self.store.put(test_services.account.old, marker_account, "v1:marker");
        try self.store.put(test_services.models.old, live_slot, "live-key");
        try self.store.put(test_services.models.old, queued_slot, "queued-key");
        try self.store.put(test_services.mcp.old, mcp_locator, "mcp-secret");
    }

    fn deinit(self: *Env) void {
        self.store.deinit();
        self.engine.deinit();
        testing.allocator.free(self.base);
        testing.allocator.free(self.parent);
        testing.allocator.free(self.seeded);
        self.tmp.cleanup();
    }

    fn files(self: *Env) @import("metawork_fs_contract").Files {
        return self.engine.files(@intFromEnum(fs_clients.Client.identity_migration));
    }

    fn layout(self: *Env) data_root.Layout {
        return root.macosLayout(self.parent);
    }

    fn dataDir(self: *Env) ![]u8 {
        return std.fs.path.join(testing.allocator, &.{ self.parent, "MetaWork", "Data" });
    }

    /// One launch: the four steps at the points startup calls them, with
    /// what Paths and Task history do between them.
    fn launch(self: *Env, platform: enum { macos, windows }, faults: ?*faults_api.Faults) !void {
        if (platform == .macos) {
            var unexamined: ?anyerror = null;
            switch (try data_root.prepareSteps(testing.allocator, io, self.files(), self.layout(), self.leases.leases(), .{ .attempts = 0 }, &unexamined, faults)) {
                .deferred => return error.Deferred,
                else => {},
            }
            try testing.expect(unexamined == null);
        }
        const data_dir = try self.dataDir();
        defer testing.allocator.free(data_dir);
        try std.Io.Dir.cwd().createDirPath(io, data_dir);
        const canonical = try std.Io.Dir.realPathFileAbsoluteAlloc(io, data_dir, testing.allocator);
        defer testing.allocator.free(canonical);
        var legacy_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const legacy_root = if (platform == .macos) root.legacyRootOf(&legacy_buffer, canonical) else null;
        var directories = try data_directories.paths(testing.allocator, canonical);
        defer data_directories.freePaths(testing.allocator, &directories);
        // The configuration files move here, and a crash may come between any
        // two of their steps too.
        const allowed = if (faults) |f| f.countdown orelse std.math.maxInt(usize) else std.math.maxInt(usize);
        var interrupted: config_file.testing.Interrupted = .{ .inner = self.files(), .left = allowed };
        const configs: ConfigFiles = .init(io, interrupted.files(), null, &directories);
        if (faults) |f| {
            f.taken += allowed - interrupted.left;
            if (f.countdown != null) f.countdown = interrupted.left;
        }
        if (interrupted.stopped) return error.InjectedCrash;
        interrupted.left = std.math.maxInt(usize);
        if (try root.afterLeaseSteps(.{ .io = io, .allocator = testing.allocator, .files = self.files(), .data_dir = canonical, .configs = &configs, .sink = null }, legacy_root, faults)) |relocation| {
            try testing.expectEqualStrings(canonical, relocation.new_root);
            try testing.expect(std.mem.endsWith(u8, relocation.old_root, legacy.macos_data_directory_name));
            // History's own load, relocation and commit (history_store.zig).
            try faults_api.step(faults);
            self.relocations += 1;
            try root.afterHistorySteps(.{ .io = io, .allocator = testing.allocator, .files = self.files(), .data_dir = canonical, .sink = null, .relocation = .relocated }, faults);
        }
        try root.beforeCredentialsSteps(.{
            .io = io,
            .allocator = testing.allocator,
            .files = self.files(),
            .data_dir = canonical,
            .configs = &configs,
            .runtime = undefined,
            .sink = null,
        }, test_services, self.store.store(), if (self.leave) .{ .leave = self.store.presence() } else .{ .move = .{ .reader = self.store.reader(), .retire = self.retire } }, faults);
    }

    fn record(self: *Env, arena: std.mem.Allocator) !?record_api.Record {
        const data_dir = try self.dataDir();
        defer testing.allocator.free(data_dir);
        var dir = try std.Io.Dir.cwd().openDir(io, data_dir, .{});
        defer dir.close(io);
        return record_api.read(arena, io, self.files(), dir);
    }

    fn settingsPath(self: *Env, allocator: std.mem.Allocator) ![]u8 {
        const data_dir = try self.dataDir();
        defer testing.allocator.free(data_dir);
        return std.fs.path.join(allocator, &.{ data_dir, settings_directory, config_file.Config.settings.fileName() });
    }

    fn hasSettingsFile(self: *Env) !bool {
        const path = try self.settingsPath(testing.allocator);
        defer testing.allocator.free(path);
        return exists(path);
    }

    /// What the settings owner reads at this launch.
    fn settings(self: *Env) !app_settings.Values {
        const path = try self.settingsPath(testing.allocator);
        defer testing.allocator.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, testing.allocator, .limited(app_settings.max_file_bytes));
        defer testing.allocator.free(bytes);
        return app_settings.decode(testing.allocator, bytes);
    }

    fn exists(path: []const u8) bool {
        std.Io.Dir.cwd().access(io, path, .{}) catch return false;
        return true;
    }

    fn expectCompleted(self: *Env) !void {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try testing.expect((try self.record(arena.allocator())).?.completed);
    }

    fn expectOldAccountGone(self: *Env) !void {
        try testing.expect(self.store.value(test_services.account.old, token_account) == null);
        try testing.expect(self.store.value(test_services.account.old, marker_account) == null);
    }

    fn expectMigrated(self: *Env, moved_root: bool) !void {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const progress = (try self.record(arena.allocator())).?;
        try testing.expect(progress.completed);
        try testing.expectEqual(if (moved_root) record_api.Paths.done else record_api.Paths.not_needed, progress.paths);
        // The seeded 0.3.x root never ran a release that keeps the settings
        // in the Host.
        try testing.expectEqual(if (moved_root) record_api.Settings.done else record_api.Settings.not_needed, progress.settings);
        if (moved_root) {
            const filled = try self.settings();
            try testing.expectEqual(true, filled.model_setup_introduced.?);
            // Left undecided: automatic reports take their default, on, and
            // the language follows the system.
            try testing.expect(filled.automatic_error_reports == null);
            try testing.expect(filled.display_language == null);
        } else try testing.expect(!try self.hasSettingsFile());
        try testing.expectEqual(record_api.Credentials.done, progress.account);
        try testing.expectEqual(record_api.Credentials.done, progress.models);
        try testing.expectEqual(record_api.Credentials.done, progress.mcp);
        if (moved_root) {
            try testing.expect(!exists(self.seeded));
            try testing.expect(self.relocations >= 1);
        }
        const data_dir = try self.dataDir();
        defer testing.allocator.free(data_dir);
        for ([_][2][]const u8{ .{ "account/models.json", "settings/models.json" }, .{ "mcp/registry.json", "settings/connectors.json" }, .{ "memory/settings.json", "settings/memory.json" } }) |file| {
            try testing.expect(!exists(try std.fs.path.join(arena.allocator(), &.{ data_dir, file[0] })));
            try testing.expect(exists(try std.fs.path.join(arena.allocator(), &.{ data_dir, file[1] })));
        }
        try expectMoved(&self.store);
    }
};

fn prepare(env: *Env, leases: data_root.Leases) !data_root.Outcome {
    var unexamined: ?anyerror = null;
    defer testing.expect(unexamined == null) catch @panic("the directories could not be examined");
    return data_root.prepareSteps(testing.allocator, io, env.files(), env.layout(), leases, .{ .attempts = 0 }, &unexamined, null);
}

fn expectMoved(store: *FakeStore) !void {
    try testing.expectEqualStrings("token-one", store.value(test_services.account.new, token_account).?);
    try testing.expectEqualStrings("v1:marker", store.value(test_services.account.new, marker_account).?);
    try testing.expectEqualStrings("live-key", store.value(test_services.models.new, live_slot).?);
    try testing.expectEqualStrings("mcp-secret", store.value(test_services.mcp.new, mcp_locator).?);
    for ([_][2][]const u8{
        .{ test_services.account.old, token_account },
        .{ test_services.account.old, marker_account },
        .{ test_services.models.old, live_slot },
        .{ test_services.models.old, queued_slot },
        .{ test_services.models.new, queued_slot },
        .{ test_services.mcp.old, mcp_locator },
    }) |key| try testing.expect(store.value(key[0], key[1]) == null);
}

fn seedData(data_root_path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, data_root_path);
    var data = try std.Io.Dir.cwd().openDir(io, data_root_path, .{});
    defer data.close(io);
    try data.createDirPath(io, "account");
    try data.createDirPath(io, "mcp");
    try data.createDirPath(io, "workbench");
    try data.createDirPath(io, "memory");
    try data.writeFile(io, .{ .sub_path = "memory/settings.json", .data = "{\"schema\":1,\"enabled\":false}" });
    var registry = models_providers.Registry.init(testing.allocator);
    defer registry.deinit();
    try registry.create(.{
        .provider_id = live_slot,
        .spec = .{ .display_name = "Provider", .protocol = .openai_responses, .normalized_base_url = "https://example.test/v1/responses" },
        .credential_slot = .{ .id = live_slot },
    }, 1, 2, 3);
    try registry.reserveCredentialDeletion(queued_slot);
    const bytes = try models_providers.encodeAlloc(testing.allocator, &registry);
    defer testing.allocator.free(bytes);
    try data.writeFile(io, .{ .sub_path = "account/models.json", .data = bytes });
    try data.writeFile(io, .{ .sub_path = "mcp/registry.json", .data = mcp_registry });
    try data.writeFile(io, .{ .sub_path = "workbench/history-stand-in", .data = "kept" });
}

test "identity migration moves a 0.3.x macOS data root and every credential" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    try env.launch(.macos, null);
    try env.expectMigrated(true);
    try testing.expectEqual(@as(usize, 1), env.relocations);
    // Data moved, not copied.
    const data_dir = try env.dataDir();
    defer testing.allocator.free(data_dir);
    const kept = try std.fs.path.join(testing.allocator, &.{ data_dir, "workbench", "history-stand-in" });
    defer testing.allocator.free(kept);
    try testing.expect(Env.exists(kept));
}

test "identity migration finishes after a crash between any two of its steps" {
    var total: usize = 0;
    {
        var env: Env = undefined;
        try env.init(.macos);
        defer env.deinit();
        var counting: faults_api.Faults = .{};
        try env.launch(.macos, &counting);
        try env.expectMigrated(true);
        total = counting.taken;
    }
    // Record, rename, the configuration files, history, record, and a dozen
    // credential operations.
    try testing.expect(total >= 25);
    for (0..total) |crash_at| {
        var env: Env = undefined;
        try env.init(.macos);
        defer env.deinit();
        var faults = faults_api.Faults.crashAt(crash_at);
        try testing.expectError(error.InjectedCrash, env.launch(.macos, &faults));
        try testing.expect(!env.leases.held);
        try env.launch(.macos, null);
        try env.expectMigrated(true);
        // Another launch changes nothing.
        const reads = env.store.reads;
        try env.launch(.macos, null);
        try env.expectMigrated(true);
        try testing.expectEqual(reads, env.store.reads);
    }
}

test "identity migration on Windows keeps the data root and moves every credential" {
    var env: Env = undefined;
    try env.init(.windows);
    defer env.deinit();
    try env.launch(.windows, null);
    try env.expectMigrated(false);
    try testing.expectEqual(@as(usize, 0), env.relocations);
}

test "identity migration waits for an older MetaWork holding the old root and creates nothing" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    env.leases.foreign = true;
    try testing.expectError(error.Deferred, env.launch(.macos, null));
    const release = try std.fs.path.join(testing.allocator, &.{ env.parent, "MetaWork" });
    defer testing.allocator.free(release);
    try testing.expect(!Env.exists(release));
    const record = try std.fs.path.join(testing.allocator, &.{ env.seeded, record_api.file_name });
    defer testing.allocator.free(record);
    try testing.expect(!Env.exists(record));
    // Once it quit, the next launch migrates.
    env.leases.foreign = false;
    try env.launch(.macos, null);
    try env.expectMigrated(true);
}

test "identity migration follows another instance of this version that moved the root meanwhile" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    env.leases.foreign = true;
    env.leases.meanwhile = &env;
    try testing.expectEqual(data_root.Outcome.moved_by_another, try prepare(&env, env.leases.leases()));
    env.leases.foreign = false;
    try env.launch(.macos, null);
    try env.expectMigrated(true);
}

test "identity migration leaves the old root alone when the new root already is the data root" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    const data_dir = try env.dataDir();
    defer testing.allocator.free(data_dir);
    try std.Io.Dir.cwd().createDirPath(io, data_dir);
    try testing.expectEqual(data_root.Outcome.ready_beside_legacy, try prepare(&env, env.leases.leases()));
    try env.launch(.macos, null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const record = (try env.record(arena.allocator())).?;
    try testing.expect(record.completed);
    try testing.expectEqual(record_api.Paths.not_needed, record.paths);
    try testing.expect(Env.exists(env.seeded));
    try testing.expectEqual(@as(usize, 0), env.relocations);
    // The new root names no Models or MCP credential; Account's move anyway.
    try testing.expectEqualStrings("token-one", env.store.value(test_services.account.new, token_account).?);
    try testing.expectEqualStrings("live-key", env.store.value(test_services.models.old, live_slot).?);
}

test "identity migration removes the old credential whether the new one equals it or holds the owner's own" {
    var env: Env = undefined;
    try env.init(.windows);
    defer env.deinit();
    try env.store.put(test_services.models.new, live_slot, "live-key-newer");
    try env.store.put(test_services.mcp.new, mcp_locator, "mcp-secret");
    try env.launch(.windows, null);
    try env.expectCompleted();
    try testing.expectEqualStrings("live-key-newer", env.store.value(test_services.models.new, live_slot).?);
    try testing.expectEqualStrings("mcp-secret", env.store.value(test_services.mcp.new, mcp_locator).?);
    try testing.expect(env.store.value(test_services.models.old, live_slot) == null);
    try testing.expect(env.store.value(test_services.mcp.old, mcp_locator) == null);
}

test "identity migration keeps Account's new pair and removes the old one when the token conflicts" {
    var env: Env = undefined;
    try env.init(.windows);
    defer env.deinit();
    // The marker already moved; the token under the new service is newer.
    try env.store.put(test_services.account.new, marker_account, "v1:marker");
    try env.store.put(test_services.account.new, token_account, "token-newer");
    try env.launch(.windows, null);
    try env.expectCompleted();
    try testing.expectEqualStrings("token-newer", env.store.value(test_services.account.new, token_account).?);
    try testing.expectEqualStrings("v1:marker", env.store.value(test_services.account.new, marker_account).?);
    try env.expectOldAccountGone();
}

test "identity migration keeps Account's new pair and removes the old one when the marker conflicts" {
    var env: Env = undefined;
    try env.init(.windows);
    defer env.deinit();
    // The token already moved; the marker under the new service is another.
    try env.store.put(test_services.account.new, token_account, "token-one");
    try env.store.put(test_services.account.new, marker_account, "v1:other");
    try env.launch(.windows, null);
    try env.expectCompleted();
    try testing.expectEqualStrings("token-one", env.store.value(test_services.account.new, token_account).?);
    try testing.expectEqualStrings("v1:other", env.store.value(test_services.account.new, marker_account).?);
    try env.expectOldAccountGone();
}

test "identity migration keeps what Account wrote after a failed attempt and removes the old pair" {
    var env: Env = undefined;
    try env.init(.windows);
    defer env.deinit();
    // The token's copy does not read back: this run undoes both copies.
    env.store.corrupt_readback_of = token_account;
    try env.launch(.windows, null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(record_api.Credentials.pending, (try env.record(arena.allocator())).?.account);
    try testing.expect(env.store.value(test_services.account.new, token_account) == null);
    try testing.expect(env.store.value(test_services.account.new, marker_account) == null);
    try testing.expectEqualStrings("token-one", env.store.value(test_services.account.old, token_account).?);
    // Account then ran under the new service: the user signed in again.
    try env.store.put(test_services.account.new, token_account, "token-signed-in-again");
    try env.launch(.windows, null);
    try env.expectCompleted();
    try testing.expectEqualStrings("token-signed-in-again", env.store.value(test_services.account.new, token_account).?);
    try testing.expect(env.store.value(test_services.account.new, marker_account) == null);
    try env.expectOldAccountGone();
}

test "identity migration undoes a copy that does not read back and moves it at the next launch" {
    var env: Env = undefined;
    try env.init(.windows);
    defer env.deinit();
    env.store.corrupt_readback_of = marker_account;
    try env.launch(.windows, null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const record = (try env.record(arena.allocator())).?;
    try testing.expect(!record.completed);
    try testing.expectEqual(record_api.Credentials.pending, record.account);
    // The bad copy is gone and the old value kept.
    try testing.expect(env.store.value(test_services.account.new, marker_account) == null);
    try testing.expectEqualStrings("v1:marker", env.store.value(test_services.account.old, marker_account).?);
    try testing.expectEqual(record_api.Credentials.done, record.models);
    try env.launch(.windows, null);
    try env.expectMigrated(false);
}

test "identity migration leaves an owner file it cannot read to that owner and moves it later" {
    var env: Env = undefined;
    try env.init(.windows);
    defer env.deinit();
    const models_file = try std.fs.path.join(testing.allocator, &.{ env.seeded, "account", "models.json" });
    defer testing.allocator.free(models_file);
    const original = try std.Io.Dir.cwd().readFileAlloc(io, models_file, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(original);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = models_file, .data = "{\"schema\":2}" });
    try env.launch(.windows, null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const record = (try env.record(arena.allocator())).?;
    try testing.expect(!record.completed);
    try testing.expectEqual(record_api.Credentials.pending, record.models);
    try testing.expectEqual(record_api.Credentials.done, record.account);
    try testing.expectEqual(record_api.Credentials.done, record.mcp);
    try testing.expectEqualStrings("live-key", env.store.value(test_services.models.old, live_slot).?);
    // The file is untouched; Models' own rules decide about it.
    const moved_file = try std.fs.path.join(testing.allocator, &.{ env.seeded, settings_directory, "models.json" });
    defer testing.allocator.free(moved_file);
    const kept = try std.Io.Dir.cwd().readFileAlloc(io, moved_file, testing.allocator, .limited(64));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("{\"schema\":2}", kept);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = moved_file, .data = original });
    try env.launch(.windows, null);
    try env.expectMigrated(false);
}

test "identity migration skips credentials the old data no longer has" {
    var env: Env = undefined;
    try env.init(.windows);
    defer env.deinit();
    try testing.expect(env.store.remove(test_services.account.old, marker_account));
    try testing.expect(env.store.remove(test_services.models.old, live_slot));
    try env.launch(.windows, null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect((try env.record(arena.allocator())).?.completed);
    try testing.expect(env.store.value(test_services.account.new, marker_account) == null);
    try testing.expect(env.store.value(test_services.models.new, live_slot) == null);
    try testing.expectEqualStrings("token-one", env.store.value(test_services.account.new, token_account).?);
}

test "identity migration defers a root it cannot rename and copies nothing" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    // A file where the release directory belongs.
    const release = try std.fs.path.join(testing.allocator, &.{ env.parent, "MetaWork" });
    defer testing.allocator.free(release);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = release, .data = "" });
    const report = data_root.prepareWith(testing.allocator, io, env.files(), env.layout(), env.leases.leases(), .{ .attempts = 0 });
    switch (report.outcome) {
        .deferred => |deferral| {
            try testing.expect(deferral.reason == .failed);
            try testing.expect(deferral.detail != null);
        },
        else => return error.TestUnexpectedResult,
    }
    // The prompt says the data could not be moved and stayed where it was.
    switch (root.decide(report)) {
        .stop => |stop| try testing.expectEqual(@import("metawork_app_instance").EarlyFailure.data_move_failed, stop.failure),
        .proceed => return error.TestUnexpectedResult,
    }
    try testing.expect(Env.exists(env.seeded));
    try testing.expect(!env.leases.held);
    // Fixed, the next launch moves it.
    try std.Io.Dir.cwd().deleteFile(io, release);
    try env.launch(.macos, null);
    try env.expectMigrated(true);
}

test "identity migration migrates nothing more once complete, whatever appears later" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    try env.launch(.macos, null);
    try env.expectMigrated(true);
    // An old installation that was never retired writes again.
    try seedData(env.seeded);
    try env.store.put(test_services.account.old, token_account, "token-two");
    const reads = env.store.reads;
    try env.launch(.macos, null);
    try testing.expectEqual(reads, env.store.reads);
    try testing.expect(Env.exists(env.seeded));
    try testing.expectEqualStrings("token-two", env.store.value(test_services.account.old, token_account).?);
    try testing.expectEqualStrings("token-one", env.store.value(test_services.account.new, token_account).?);
}

test "identity migration on macOS reads no old value and leaves each old entry for the user" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    env.leave = true;
    try env.launch(.macos, null);
    try testing.expectEqual(@as(usize, 0), env.store.old_reads);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const record = (try env.record(arena.allocator())).?;
    try testing.expect(record.completed);
    try testing.expectEqual(record_api.Paths.done, record.paths);
    try testing.expectEqual(record_api.Credentials.user_action, record.account);
    try testing.expectEqual(record_api.Credentials.user_action, record.models);
    try testing.expectEqual(record_api.Credentials.user_action, record.mcp);
    // By owner and by entry.
    try testing.expectEqual(@as(usize, 2), record.waiting.account.len);
    try testing.expectEqualStrings(token_account, record.waiting.account[0]);
    try testing.expectEqualStrings(marker_account, record.waiting.account[1]);
    try testing.expectEqual(@as(usize, 1), record.waiting.models.len);
    try testing.expectEqualStrings(live_slot, record.waiting.models[0]);
    try testing.expectEqualStrings(mcp_locator, record.waiting.mcp[0]);
    try testing.expectEqualStrings("token-one", env.store.value(test_services.account.old, token_account).?);
    try testing.expect(env.store.value(test_services.account.new, token_account) == null);
    // Queued deletions need no old value: they go even here.
    try testing.expect(env.store.value(test_services.models.old, queued_slot) == null);
    try testing.expectEqualStrings("live-key", env.store.value(test_services.models.old, live_slot).?);
}

test "identity migration on macOS retires unread what the new service already holds, and notes only what exists" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    env.leave = true;
    try env.store.put(test_services.models.new, live_slot, "entered-again");
    // Not at the path that created it: overwritten instead of deleted.
    env.store.undeletable_service = test_services.models.old;
    _ = env.store.remove(test_services.mcp.old, mcp_locator);
    try env.launch(.macos, null);
    try testing.expectEqual(@as(usize, 0), env.store.old_reads);
    try testing.expectEqualStrings(credentials.retired_value, env.store.value(test_services.models.old, live_slot).?);
    try testing.expectEqualStrings("entered-again", env.store.value(test_services.models.new, live_slot).?);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const record = (try env.record(arena.allocator())).?;
    try testing.expectEqual(record_api.Credentials.done, record.models);
    try testing.expectEqual(record_api.Credentials.done, record.mcp);
    try testing.expectEqual(record_api.Credentials.user_action, record.account);
    // The queued slot may not be deleted either: overwritten, never created.
    try testing.expectEqualStrings(credentials.retired_value, env.store.value(test_services.models.old, queued_slot).?);
}

test "identity migration moves every item on its own, past one that fails" {
    var store: FakeStore = .{};
    defer store.deinit();
    const services = test_services.models;
    try store.put(services.old, "first", "one");
    try store.put(services.old, "second", "two");
    store.corrupt_readback_of = "first";
    const report = try credentials.move(&.{ .{ .move = "first" }, .{ .move = "second" } }, services, store.store(), store.reader(), .delete, null, null);
    try testing.expectEqual(credentials.Result.retry, report.result);
    try testing.expectEqualStrings("one", store.value(services.old, "first").?);
    try testing.expect(store.value(services.new, "first") == null);
    try testing.expectEqualStrings("two", store.value(services.new, "second").?);
    try testing.expect(store.value(services.old, "second") == null);
}

test "identity migration notes why the store refused an item it tries again" {
    for ([_]credentials.StoreError{ error.CredentialStoreLocked, error.CredentialStoreAccessDenied, error.StoreFailed }) |refusal| {
        var store: FakeStore = .{};
        defer store.deinit();
        const services = test_services.models;
        try store.put(services.old, "first", "one");
        try store.put(services.old, "second", "two");
        store.undeletable_service = services.old;
        store.undeletable_error = refusal;
        const report = try credentials.move(&.{ .{ .move = "first" }, .{ .move = "second" } }, services, store.store(), store.reader(), .delete, null, null);
        try testing.expectEqual(credentials.Result.retry, report.result);
        try testing.expectEqual(@as(?credentials.StoreError, refusal), report.store_failure);
        // The copies stand; the old entries wait for the next launch.
        try testing.expectEqualStrings("one", store.value(services.new, "first").?);
        try testing.expectEqualStrings("two", store.value(services.old, "second").?);
    }
}

test "identity migration leaves each item on its own and reads no old value" {
    var store: FakeStore = .{};
    defer store.deinit();
    const services = test_services.models;
    try store.put(services.old, "waiting", "one");
    try store.put(services.old, "replaced", "two");
    try store.put(services.new, "replaced", "mine");
    try store.put(services.old, "queued", "three");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const left = try credentials.leave(arena.allocator(), &.{ .{ .discard = "queued" }, .{ .move = "waiting" }, .{ .move = "replaced" }, .{ .move = "gone" } }, services, store.store(), store.presence(), null);
    try testing.expectEqual(credentials.Result.done, left.result);
    try testing.expectEqual(@as(usize, 1), left.waiting.len);
    try testing.expectEqualStrings("waiting", left.waiting[0]);
    try testing.expectEqual(@as(usize, 0), store.old_reads);
    try testing.expect(store.value(services.old, "queued") == null);
    try testing.expect(store.value(services.old, "replaced") == null);
    try testing.expectEqualStrings("one", store.value(services.old, "waiting").?);
    // Nothing is created where nothing was.
    try testing.expect(store.value(services.old, "gone") == null);
}

test "identity migration overwrites an old entry it may not delete" {
    var env: Env = undefined;
    try env.init(.windows);
    defer env.deinit();
    env.store.undeletable_service = test_services.mcp.old;
    env.retire = .delete_or_overwrite;
    try env.launch(.windows, null);
    try testing.expectEqualStrings("mcp-secret", env.store.value(test_services.mcp.new, mcp_locator).?);
    try testing.expectEqualStrings(credentials.retired_value, env.store.value(test_services.mcp.old, mcp_locator).?);
}

test "identity migration sets an unreadable record aside and starts again" {
    var env: Env = undefined;
    try env.init(.windows);
    defer env.deinit();
    const record_path = try std.fs.path.join(testing.allocator, &.{ env.seeded, record_api.file_name });
    defer testing.allocator.free(record_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = record_path, .data = "not a record" });
    try env.launch(.windows, null);
    try env.expectMigrated(false);
    const aside = try std.fs.path.join(testing.allocator, &.{ env.seeded, record_api.unreadable_name });
    defer testing.allocator.free(aside);
    const kept = try std.Io.Dir.cwd().readFileAlloc(io, aside, testing.allocator, .limited(64));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("not a record", kept);
}

test "identity migration moves from the retired services to the release ones" {
    try testing.expectEqualStrings("com.metask.metawork.dev.account", root.release_services.account.old);
    try testing.expectEqualStrings("com.metask.metawork.account", root.release_services.account.new);
    try testing.expectEqualStrings("com.metask.metawork.dev.account.custom-providers", root.release_services.models.old);
    try testing.expectEqualStrings("com.metask.metawork.models", root.release_services.models.new);
    try testing.expectEqualStrings("com.metask.metawork.dev.mcp", root.release_services.mcp.old);
    try testing.expectEqualStrings("com.metask.metawork.mcp", root.release_services.mcp.new);
    const layout = root.macosLayout("/Users/someone/Library/Application Support");
    try testing.expectEqualStrings("MetaWork Dev", layout.legacy_name);
    try testing.expectEqualStrings("MetaWork", layout.release_name);
    try testing.expectEqualStrings("Data", layout.release_subdirectory);
    // The retired identity equals today's development identity.
    try testing.expectEqualStrings(app_identity.runnerBundleIdFor(.development), legacy.bundle_id);
    try testing.expectEqualStrings(app_identity.accountCredentialServiceFor(.development), legacy.account_credential_service);
    try testing.expectEqualStrings(app_identity.customProviderCredentialServiceFor(.development), legacy.models_credential_service);
    try testing.expectEqualStrings(app_identity.mcpCredentialServiceFor(.development), legacy.mcp_credential_service);
}

test "identity migration holds the real data-root lease of the old root on macOS" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    var older: data_root.SystemLeases = .{};
    try testing.expect(try older.leases().acquire_fn(&older, io, env.seeded));
    var system: data_root.SystemLeases = .{};
    switch (try prepare(&env, system.leases())) {
        .deferred => |deferral| try testing.expect(deferral.reason == .legacy_running),
        else => return error.TestUnexpectedResult,
    }
    older.leases().release_fn(&older);
    try testing.expectEqual(data_root.Outcome.moved, try prepare(&env, system.leases()));
    try testing.expect(system.held == null);
}

test "identity migration keeps trying the old root's lease while an older MetaWork quits" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    env.leases.refusals = 2;
    var unexamined: ?anyerror = null;
    try testing.expectEqual(data_root.Outcome.moved, try data_root.prepareSteps(testing.allocator, io, env.files(), env.layout(), env.leases.leases(), .{ .attempts = 3, .interval_ms = 1 }, &unexamined, null));
    try env.launch(.macos, null);
    try env.expectMigrated(true);
}

test "identity migration follows another instance when the old root vanishes under the lease" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    env.leases.vanish = true;
    env.leases.meanwhile = &env;
    try testing.expectEqual(data_root.Outcome.moved_by_another, try prepare(&env, env.leases.leases()));
    env.leases.vanish = false;
    try env.launch(.macos, null);
    try env.expectMigrated(true);
}

test "identity migration steps aside without an old root, whatever stands where the release directory goes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var engine: fs_engine.Engine = undefined;
    engine.init(io);
    defer engine.deinit();
    const base = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(base);
    try tmp.dir.writeFile(io, .{ .sub_path = "MetaWork", .data = "" });
    var leases: FakeLeases = .{};
    const report = data_root.prepareWith(testing.allocator, io, engine.files(@intFromEnum(fs_clients.Client.identity_migration)), root.macosLayout(base), leases.leases(), .{ .attempts = 0 });
    try testing.expectEqual(data_root.Outcome.fresh, report.outcome);
    try testing.expect(root.decide(report) == .proceed);
    // No parent at all is a first launch too.
    const missing = try std.fs.path.join(testing.allocator, &.{ base, "absent" });
    defer testing.allocator.free(missing);
    try testing.expectEqual(data_root.Outcome.fresh, data_root.prepareWith(testing.allocator, io, engine.files(@intFromEnum(fs_clients.Client.identity_migration)), root.macosLayout(missing), leases.leases(), .{ .attempts = 0 }).outcome);
}

test "identity migration logs what the data root step did once the log is installed" {
    var records: log.testing.Records = .{};
    root.logDataRoot(records.sink(), .{ .outcome = .moved });
    root.logDataRoot(records.sink(), .{ .outcome = .ready_beside_legacy, .unexamined = error.AccessDenied });
    root.logDataRoot(records.sink(), .{ .outcome = .fresh });
    try testing.expectEqual(@as(usize, 3), records.count);
    try records.expect(0, .@"app.identity_migration", .info, .{ .step = "data_root", .outcome = "moved", .origin = "internal" });
    try records.expect(1, .@"app.identity_migration", .info, .{ .step = "data_root", .outcome = "beside_legacy", .origin = "internal" });
    try records.expect(2, .@"app.identity_migration", .warn, .{ .step = "data_root", .outcome = "skipped", .@"error" = "AccessDenied", .origin = "environment" });
}

test "identity migration follows a moved root whose record cannot be read" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    try testing.expectEqual(data_root.Outcome.moved, try prepare(&env, env.leases.leases()));
    const data_dir = try env.dataDir();
    defer testing.allocator.free(data_dir);
    const record_path = try std.fs.path.join(testing.allocator, &.{ data_dir, record_api.file_name });
    defer testing.allocator.free(record_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = record_path, .data = "lost" });
    try env.launch(.macos, null);
    try env.expectMigrated(true);
    try testing.expectEqual(@as(usize, 1), env.relocations);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const progress = (try env.record(arena.allocator())).?;
    try testing.expect(std.mem.endsWith(u8, progress.old_root.?, legacy.macos_data_directory_name));
}

test "identity migration keeps the settings of a root a release keeping them in the Host ran on" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    // That release makes the directory at every launch, with a file only
    // once the user decides something.
    const directory = try std.fs.path.join(testing.allocator, &.{ env.seeded, settings_directory });
    defer testing.allocator.free(directory);
    try std.Io.Dir.cwd().createDirPath(io, directory);
    try env.launch(.macos, null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const progress = (try env.record(arena.allocator())).?;
    try testing.expect(progress.completed);
    try testing.expectEqual(record_api.Paths.done, progress.paths);
    try testing.expectEqual(record_api.Settings.not_needed, progress.settings);
    // Its defaults stand: nothing is written for it.
    try testing.expect(!try env.hasSettingsFile());
}

test "identity migration fills only the settings the user has not decided since the move" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    // The launch that moved the root stopped before the settings were
    // filled; the user then decided the introduction and the reports.
    try testing.expectEqual(data_root.Outcome.moved, try prepare(&env, env.leases.leases()));
    const path = try env.settingsPath(testing.allocator);
    defer testing.allocator.free(path);
    const bytes = try app_settings.encode(testing.allocator, .{ .automatic_error_reports = false, .model_setup_introduced = false });
    defer testing.allocator.free(bytes);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    try env.launch(.macos, null);
    const kept = try env.settings();
    try testing.expectEqual(false, kept.automatic_error_reports.?);
    try testing.expectEqual(false, kept.model_setup_introduced.?);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const progress = (try env.record(arena.allocator())).?;
    try testing.expectEqual(record_api.Settings.done, progress.settings);
    try testing.expect(progress.completed);
}

test "identity migration fills a moved root's settings without holding up history" {
    var env: Env = undefined;
    try env.init(.macos);
    defer env.deinit();
    try testing.expectEqual(data_root.Outcome.moved, try prepare(&env, env.leases.leases()));
    // A file where the settings directory belongs: nothing can be recorded.
    const data_dir = try env.dataDir();
    defer testing.allocator.free(data_dir);
    const blocker = try std.fs.path.join(testing.allocator, &.{ data_dir, settings_directory });
    defer testing.allocator.free(blocker);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = blocker, .data = "" });
    try env.launch(.macos, null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    {
        const progress = (try env.record(arena.allocator())).?;
        try testing.expectEqual(record_api.Paths.done, progress.paths);
        try testing.expectEqual(record_api.Settings.pending, progress.settings);
        try testing.expect(!progress.completed);
    }
    // Once the settings can be recorded, the next launch fills them in.
    try std.Io.Dir.cwd().deleteFile(io, blocker);
    try env.launch(.macos, null);
    try env.expectMigrated(true);
    try testing.expectEqual(@as(usize, 1), env.relocations);
}

test "identity migration derives the old root only from the release layout" {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const sep = std.fs.path.sep_str;
    const derived = root.legacyRootOf(&buffer, "base" ++ sep ++ "MetaWork" ++ sep ++ "Data").?;
    try testing.expectEqualStrings("base" ++ sep ++ "MetaWork Dev", derived);
    try testing.expect(root.legacyRootOf(&buffer, "base" ++ sep ++ "MetaWork Dev") == null);
    try testing.expect(root.legacyRootOf(&buffer, "base" ++ sep ++ "Other" ++ sep ++ "Data") == null);
}

fn credentialsContext(env: *Env, canonical: []const u8, configs: *const ConfigFiles) startup.BeforeCredentials {
    return .{
        .io = io,
        .allocator = testing.allocator,
        .files = env.files(),
        .data_dir = canonical,
        .configs = configs,
        .runtime = undefined,
        .sink = null,
    };
}

/// A launch that left everything for the user (no helper), with the paths
/// the import needs.
const LeftForUser = struct {
    env: Env,
    canonical: [:0]u8,
    directories: data_directories.Paths,
    configs: ConfigFiles,

    fn init(self: *LeftForUser) !void {
        try self.env.init(.macos);
        self.env.leave = true;
        try self.env.launch(.macos, null);
        const data_dir = try self.env.dataDir();
        defer testing.allocator.free(data_dir);
        self.canonical = try std.Io.Dir.realPathFileAbsoluteAlloc(io, data_dir, testing.allocator);
        self.directories = try data_directories.paths(testing.allocator, self.canonical);
        self.configs = .init(io, self.env.files(), null, &self.directories);
    }

    fn deinit(self: *LeftForUser) void {
        testing.allocator.free(self.canonical);
        data_directories.freePaths(testing.allocator, &self.directories);
        self.env.deinit();
    }

    fn context(self: *LeftForUser) startup.BeforeCredentials {
        return credentialsContext(&self.env, self.canonical, &self.configs);
    }

    /// What `config`'s owner finds in its file.
    fn write(self: *LeftForUser, config: config_file.Config, bytes: []const u8) !void {
        const file = try self.configs.file(config);
        var dir = try std.Io.Dir.openDirAbsolute(io, file.directory, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = file.name, .data = bytes });
    }

    fn run(self: *LeftForUser, action: legacy_import.Action) !legacy_import.Description {
        return legacy_import.run(self.context(), test_services, self.env.store.store(), self.env.store.presence(), action);
    }

    /// The next launch's import, reading through the main program.
    fn importAtLaunch(self: *LeftForUser, reader: credentials.LegacyReader) !void {
        return legacy_import.importAtLaunch(self.context(), test_services, self.env.store.store(), reader, self.env.store.presence());
    }

    /// The settling every macOS launch does before importing.
    fn settle(self: *LeftForUser) !void {
        return legacy_import.settle(self.context(), test_services, self.env.store.store(), self.env.store.presence());
    }
};

test "identity migration offers to import what only the user can release, once" {
    var left: LeftForUser = undefined;
    try left.init();
    defer left.deinit();
    // Models' key and MCP's secret wait; Account asks to sign in again.
    const offered = try left.run(.describe);
    try testing.expectEqual(@as(u32, 2), offered.items);
    try testing.expect(offered.notice and offered.sign_in and !offered.requested);
    // Describing changes nothing; dismissing ends the notice, not the offer.
    try testing.expect((try left.run(.describe)).notice);
    const dismissed = try left.run(.dismiss);
    try testing.expect(!dismissed.notice and dismissed.items == 2 and !dismissed.requested);
    const requested = try left.run(.request);
    try testing.expect(requested.requested and !requested.notice);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const record = (try left.env.record(arena.allocator())).?;
    try testing.expect(record.import_requested and record.import_notice_answered);
    // A new sign-in ends the request to sign in.
    try left.env.store.put(test_services.account.new, token_account, "token-two");
    try testing.expect(!(try left.run(.describe)).sign_in);
}

test "identity migration imports at the next launch what the user asked for, and leaves the declined" {
    var left: LeftForUser = undefined;
    try left.init();
    defer left.deinit();
    _ = try left.run(.request);
    // The user declines the MCP secret and allows the Models key.
    const Declining = struct {
        store: *FakeStore,
        fn reader(self: *@This()) credentials.LegacyReader {
            return .{ .context = self, .read_fn = read };
        }
        fn read(context: *anyopaque, key: credentials.Key, buffer: []u8) credentials.ReadError!?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, key.service, test_services.mcp.old)) return error.StoreFailed;
            return self.store.reader().read_fn(self.store, key, buffer);
        }
    };
    var declining: Declining = .{ .store = &left.env.store };
    left.env.store.undeletable_service = test_services.models.old;
    try left.importAtLaunch(declining.reader());
    try testing.expectEqualStrings("live-key", left.env.store.value(test_services.models.new, live_slot).?);
    // Not at the path that created it: overwritten instead of deleted.
    try testing.expectEqualStrings(credentials.retired_value, left.env.store.value(test_services.models.old, live_slot).?);
    try testing.expect(left.env.store.value(test_services.mcp.new, mcp_locator) == null);
    try testing.expectEqualStrings("mcp-secret", left.env.store.value(test_services.mcp.old, mcp_locator).?);
    // Account is never imported: signing in again replaces it.
    try testing.expectEqualStrings("token-one", left.env.store.value(test_services.account.old, token_account).?);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const record = (try left.env.record(arena.allocator())).?;
    try testing.expectEqual(record_api.Credentials.done, record.models);
    try testing.expectEqual(record_api.Credentials.user_action, record.mcp);
    try testing.expectEqual(record_api.Credentials.user_action, record.account);
    try testing.expect(!record.import_requested);
    // Asked once: the next launch asks for nothing until the user asks again.
    const reads = left.env.store.reads;
    try left.importAtLaunch(declining.reader());
    try testing.expectEqual(reads, left.env.store.reads);
    const again = try left.run(.describe);
    try testing.expectEqual(@as(u32, 1), again.items);
    try testing.expect(!again.notice and !again.requested);
}

test "identity migration has nothing to import without a record or where nothing was left" {
    var env: Env = undefined;
    try env.init(.windows);
    defer env.deinit();
    const data_dir = try env.dataDir();
    defer testing.allocator.free(data_dir);
    const canonical = try std.Io.Dir.realPathFileAbsoluteAlloc(io, data_dir, testing.allocator);
    defer testing.allocator.free(canonical);
    var directories = try data_directories.paths(testing.allocator, canonical);
    defer data_directories.freePaths(testing.allocator, &directories);
    for (0..2) |launched| {
        if (launched != 0) try env.launch(.windows, null);
        const configs: ConfigFiles = .init(io, env.files(), null, &directories);
        const offered = try legacy_import.run(credentialsContext(&env, canonical, &configs), test_services, env.store.store(), env.store.presence(), .request);
        try testing.expectEqual(legacy_import.Description{}, offered);
    }
}

test "identity migration never moves the placeholder a retired entry holds" {
    var env: Env = undefined;
    try env.init(.windows);
    defer env.deinit();
    // An earlier run overwrote what it could not delete; the owner then
    // signed out, so the new service holds nothing.
    try env.store.put(test_services.account.old, token_account, credentials.retired_value);
    _ = env.store.remove(test_services.account.old, marker_account);
    try env.store.put(test_services.mcp.old, mcp_locator, credentials.retired_value);
    try env.launch(.windows, null);
    try testing.expect(env.store.value(test_services.account.new, token_account) == null);
    try testing.expect(env.store.value(test_services.mcp.new, mcp_locator) == null);
    try testing.expectEqualStrings("live-key", env.store.value(test_services.models.new, live_slot).?);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const record = (try env.record(arena.allocator())).?;
    try testing.expect(record.completed);
}

test "identity migration imports only what has not moved, so the user is asked only for that" {
    var left: LeftForUser = undefined;
    try left.init();
    defer left.deinit();
    // The Models key reached the new service another way meanwhile.
    try left.env.store.put(test_services.models.new, live_slot, "entered-again");
    try testing.expectEqual(@as(u32, 1), (try left.run(.request)).items);
    const Counting = struct {
        store: *FakeStore,
        asked: usize = 0,
        fn reader(self: *@This()) credentials.LegacyReader {
            return .{ .context = self, .read_fn = read };
        }
        fn read(context: *anyopaque, key: credentials.Key, buffer: []u8) credentials.ReadError!?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.asked += 1;
            return self.store.reader().read_fn(self.store, key, buffer);
        }
    };
    var counting: Counting = .{ .store = &left.env.store };
    try left.importAtLaunch(counting.reader());
    // Only MCP's secret was read; the Models key the owner holds stands.
    try testing.expectEqual(@as(usize, 1), counting.asked);
    try testing.expectEqualStrings("entered-again", left.env.store.value(test_services.models.new, live_slot).?);
    // Its old value is retired, not left behind.
    try testing.expect(left.env.store.value(test_services.models.old, live_slot) == null);
    try testing.expectEqualStrings("mcp-secret", left.env.store.value(test_services.mcp.new, mcp_locator).?);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const record = (try left.env.record(arena.allocator())).?;
    try testing.expectEqual(record_api.Credentials.done, record.models);
    try testing.expectEqual(record_api.Credentials.done, record.mcp);
}

test "identity migration settles what no longer waits at every launch, reading nothing" {
    var left: LeftForUser = undefined;
    try left.init();
    defer left.deinit();
    // The user signed in again and entered the MCP secret again.
    try left.env.store.put(test_services.account.new, token_account, "token-two");
    try left.env.store.put(test_services.mcp.new, mcp_locator, "entered-again");
    // The Models file is gone (set aside, say): its old key stays as evidence.
    try (try left.configs.file(.custom_models)).setAside(error.InvalidData);
    const reads = left.env.store.old_reads;
    try left.settle();
    try testing.expectEqual(reads, left.env.store.old_reads);
    try testing.expect(left.env.store.value(test_services.account.old, token_account) == null);
    try testing.expect(left.env.store.value(test_services.account.old, marker_account) == null);
    try testing.expect(left.env.store.value(test_services.mcp.old, mcp_locator) == null);
    try testing.expectEqualStrings("live-key", left.env.store.value(test_services.models.old, live_slot).?);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const record = (try left.env.record(arena.allocator())).?;
    try testing.expectEqual(record_api.Credentials.done, record.account);
    try testing.expectEqual(record_api.Credentials.done, record.mcp);
    try testing.expectEqual(record_api.Credentials.user_action, record.models);
    // An old entry that is gone just leaves the list.
    _ = left.env.store.remove(test_services.models.old, live_slot);
    try left.settle();
    const settled = (try left.env.record(arena.allocator())).?;
    try testing.expectEqual(record_api.Credentials.done, settled.models);
    try testing.expectEqual(@as(usize, 0), settled.waiting.models.len);
}

/// The credentials of a Models start that has no reason to touch any.
const UntouchedVault = struct {
    calls: usize = 0,

    fn port(self: *UntouchedVault) models_ports.CredentialVault {
        return .{ .context = self, .generate_slot_fn = generateSlot, .store_fn = store, .get_fn = get, .delete_fn = delete };
    }

    fn touched(context: *anyopaque) error{Untouched} {
        const self: *UntouchedVault = @ptrCast(@alignCast(context));
        self.calls += 1;
        return error.Untouched;
    }

    fn generateSlot(context: *anyopaque, _: *[models_ports.credential_slot_bytes]u8) anyerror!void {
        return touched(context);
    }

    fn store(context: *anyopaque, _: []const u8, _: []const u8) anyerror!void {
        return touched(context);
    }

    fn get(context: *anyopaque, _: []const u8, _: []u8) anyerror!?[]const u8 {
        return touched(context);
    }

    fn delete(context: *anyopaque, _: []const u8) anyerror!void {
        return touched(context);
    }
};

/// Product Control owns the Models runtime a launch starts.
const ModelsRuntime = @FieldType(product_control.Runtime, "custom_providers");

/// A signed-in user's catalog lands: Models records its source in models.json.
fn landCatalog(models: *ModelsRuntime) !void {
    const account = "account";
    var session = models_metask.CatalogSession.init(testing.allocator);
    defer session.deinit();
    try models_metask.TestSupport.replaceOwnedCatalog(&session, account, &.{.{ .id = "model", .display_name = "Model" }});
    _ = models.followMetaskPrincipal(account, 1);
    const id = switch (models.beginMetaskCatalogRequest(.user, .{ .ready = .{ .principal_ref = account, .generation = 1 } }, 0).outcome) {
        .started => |value| value,
        else => return error.TestUnexpectedResult,
    };
    var completion = models_metask.OwnedCatalogCompletion.init(&session);
    var port = completion.ownedPort();
    try testing.expect(models.completeMetaskCatalogRequest(id, &port, 0));
}

test "identity migration keeps the old key of a provider whose models.json was damaged" {
    var left: LeftForUser = undefined;
    try left.init();
    defer left.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try left.write(.custom_models, "damaged");
    var vault: UntouchedVault = .{};
    // The first launch sets the file aside, the second writes one that does
    // not list the provider, and the third finds that one.
    for (0..3) |launch| {
        try left.settle();
        try testing.expectEqualStrings("live-key", left.env.store.value(test_services.models.old, live_slot).?);
        var models = ModelsRuntime.init(testing.allocator, io, std.Thread.getCurrentId());
        defer models.deinit();
        try models.start(.{ .custom_models = left.configs.file(.custom_models), .reasoning_efforts = left.configs.file(.reasoning_efforts) }, vault.port());
        defer models.stop();
        try testing.expectEqual(.ready, models.view().persistence_health);
        try testing.expectEqual(0, models.views().len);
        if (launch == 1) try landCatalog(&models);
        const written = try models_providers.readCredentialAccounts(arena.allocator(), try left.configs.file(.custom_models));
        try testing.expectEqual(launch != 0, written != null);
        if (written) |accounts| try testing.expectEqual(0, accounts.live.len);
    }
    try testing.expectEqual(0, vault.calls);
    // It can still be imported, and goes once the new service holds a value.
    try testing.expectEqual(@as(u32, 2), (try left.run(.describe)).items);
    try left.env.store.put(test_services.models.new, live_slot, "entered-again");
    try left.settle();
    try testing.expect(left.env.store.value(test_services.models.old, live_slot) == null);
}

/// The connectors after the one that used `mcp_locator` is gone.
const other_connector =
    \\{"schema_version":1,"generation":5,"servers":[{"id":"other","namespace":"other","display_name":"Other","enabled":true,"negotiation":"automatic","timeout_ms":1000,"transport":{"kind":"streamable_http","url":"https://other.example.test/rpc","headers":[{"name":"Authorization","value":{"credential_ref":"v1/fedcba9876543210fedcba9876543210"}}]},"tools":[]}]}
;

test "identity migration keeps the old secret of a connector while a damaged file is set aside" {
    for ([_]config_file.Config{ .connectors, .connector_change }) |damaged| {
        var left: LeftForUser = undefined;
        try left.init();
        defer left.deinit();
        {
            try left.write(damaged, "damaged");
            var connectors: mcp_configuration.FileStore = .{ .registry = try left.configs.file(.connectors), .transaction = try left.configs.file(.connector_change) };
            if (damaged == .connectors)
                try connectors.setAside(error.StoreCorrupt)
            else
                try connectors.setAsideTransaction(error.TransactionCorrupt);
            // The user adds a connector again.
            try connectors.commit(other_connector);
        }
        try left.settle();
        try testing.expectEqualStrings("mcp-secret", left.env.store.value(test_services.mcp.old, mcp_locator).?);
        try left.env.store.put(test_services.mcp.new, mcp_locator, "entered-again");
        try left.settle();
        try testing.expect(left.env.store.value(test_services.mcp.old, mcp_locator) == null);
    }
}

test "identity migration retires the old entries of what the user removed" {
    var left: LeftForUser = undefined;
    try left.init();
    defer left.deinit();
    {
        var registry = models_providers.Registry.init(testing.allocator);
        defer registry.deinit();
        const bytes = try models_providers.encodeAlloc(testing.allocator, &registry);
        defer testing.allocator.free(bytes);
        try left.write(.custom_models, bytes);
        try left.write(.connectors, other_connector);
    }
    const reads = left.env.store.old_reads;
    try left.settle();
    try testing.expectEqual(reads, left.env.store.old_reads);
    try testing.expect(left.env.store.value(test_services.models.old, live_slot) == null);
    try testing.expect(left.env.store.value(test_services.mcp.old, mcp_locator) == null);
}

test "identity migration counts and imports only old entries that are there" {
    var left: LeftForUser = undefined;
    try left.init();
    defer left.deinit();
    // The MCP secret's old entry went away after it was noted.
    _ = left.env.store.remove(test_services.mcp.old, mcp_locator);
    try testing.expectEqual(@as(u32, 1), (try left.run(.request)).items);
    const reads = left.env.store.old_reads;
    try left.importAtLaunch(left.env.store.reader());
    // Only the Models key was read: nothing is asked for that is not there.
    try testing.expectEqual(reads + 1, left.env.store.old_reads);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const record = (try left.env.record(arena.allocator())).?;
    try testing.expectEqual(record_api.Credentials.done, record.models);
    try testing.expectEqual(record_api.Credentials.done, record.mcp);
}

test "identity migration keeps the old secret of connectors 0.3.10 set aside in earlier places" {
    for ([_][]const u8{ "mcp/.quarantine/finished-0123456789abcdef", "mcp/.quarantine/pending-registry" }) |aside| {
        var left: LeftForUser = undefined;
        try left.init();
        defer left.deinit();
        // The only connector that uses the secret is in the file set aside.
        var data = try std.Io.Dir.openDirAbsolute(io, left.canonical, .{});
        defer data.close(io);
        try data.createDirPath(io, aside);
        try left.write(.connectors, other_connector);
        try left.settle();
        try testing.expectEqualStrings("mcp-secret", left.env.store.value(test_services.mcp.old, mcp_locator).?);
    }
}

test "identity migration reads configuration files that are still in their earlier places" {
    var left: LeftForUser = undefined;
    try left.init();
    defer left.deinit();
    // As if no rename had worked, in this launch and those before it.
    var data = try std.Io.Dir.openDirAbsolute(io, left.canonical, .{});
    defer data.close(io);
    for ([_][2][]const u8{ .{ "settings/models.json", "account/models.json" }, .{ "settings/connectors.json", "mcp/registry.json" } }) |file|
        try data.rename(file[0], data, file[1], io);
    var interrupted: config_file.testing.Interrupted = .{ .inner = left.env.files(), .left = 0 };
    left.configs = .init(io, interrupted.files(), null, &left.directories);
    try testing.expectEqualStrings("registry.json", (try left.configs.file(.connectors)).name);
    // What they refer to is neither retired nor lost from the offer.
    try left.settle();
    try testing.expectEqualStrings("live-key", left.env.store.value(test_services.models.old, live_slot).?);
    try testing.expectEqualStrings("mcp-secret", left.env.store.value(test_services.mcp.old, mcp_locator).?);
    try testing.expectEqual(@as(u32, 2), (try left.run(.request)).items);
    try left.importAtLaunch(left.env.store.reader());
    try testing.expectEqualStrings("live-key", left.env.store.value(test_services.models.new, live_slot).?);
    try testing.expectEqualStrings("mcp-secret", left.env.store.value(test_services.mcp.new, mcp_locator).?);
}

test "identity migration retires nothing while a copy is still in its earlier place" {
    var left: LeftForUser = undefined;
    try left.init();
    defer left.deinit();
    var data = try std.Io.Dir.openDirAbsolute(io, left.canonical, .{});
    defer data.close(io);
    try data.writeFile(io, .{ .sub_path = "account/.models.0123456789abcdef0123456789abcdef.quarantine", .data = "damaged" });
    try left.write(.connectors, other_connector);
    {
        var registry = models_providers.Registry.init(testing.allocator);
        defer registry.deinit();
        const bytes = try models_providers.encodeAlloc(testing.allocator, &registry);
        defer testing.allocator.free(bytes);
        try left.write(.custom_models, bytes);
    }
    try left.settle();
    // The copy may be all that lists the provider; nothing says so of the
    // connector.
    try testing.expectEqualStrings("live-key", left.env.store.value(test_services.models.old, live_slot).?);
    try testing.expect(left.env.store.value(test_services.mcp.old, mcp_locator) == null);
}
