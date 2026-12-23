//! Workspace-owned Automatic Workspace root configuration and file store.

const log = @import("metawork_log_contract");
const std = @import("std");
const config_file = @import("config_file");
const builtin = @import("builtin");
const automatic_root = @import("product_workspace_automatic_root");

pub const schema_version: u8 = 1;
pub const file_name = "automatic-workspace-root.store";
pub const max_root_bytes: usize = std.Io.Dir.max_path_bytes - automatic_root.key_hex_bytes - 1;
// A legal POSIX path may require six JSON bytes for one source byte.
pub const max_store_bytes: usize = max_root_bytes * 6 + 256;

pub const Mode = enum {
    system_default,
    custom,
};

pub const Health = enum {
    ready,
    path_unavailable,
    persistence_unavailable,
    read_failed,
    corrupt,
    write_failed,
    outcome_unknown,
};

pub const Error = std.mem.Allocator.Error || error{
    StoreEmpty,
    StoreTooLarge,
    StoreCorrupt,
    StoreEncodeFailed,
};

pub const PersistenceError = FileStoreError;
pub const Persistence = struct {
    log_sink: ?log.Sink = null,
    context: *anyopaque,
    load_fn: *const fn (*anyopaque, std.mem.Allocator) anyerror!?[]u8,
    commit_fn: *const fn (*anyopaque, []const u8) PersistenceError!void,
    /// Sets a file aside whose bytes could not be decoded.
    set_aside_fn: *const fn (*anyopaque, anyerror) anyerror!void,

    fn loadAlloc(self: Persistence, allocator: std.mem.Allocator) anyerror!?[]u8 {
        return self.load_fn(self.context, allocator);
    }

    pub fn commit(self: Persistence, bytes: []const u8) PersistenceError!void {
        return self.commit_fn(self.context, bytes);
    }

    pub fn setAside(self: Persistence, reason: anyerror) anyerror!void {
        return self.set_aside_fn(self.context, reason);
    }
};

pub const Configuration = struct {
    allocator: std.mem.Allocator,
    mode: Mode,
    custom_root: ?[]u8,

    pub fn systemDefault(allocator: std.mem.Allocator) Configuration {
        return .{
            .allocator = allocator,
            .mode = .system_default,
            .custom_root = null,
        };
    }

    pub fn custom(
        allocator: std.mem.Allocator,
        canonical_root: []const u8,
    ) Error!Configuration {
        if (!validCustomRoot(canonical_root)) return error.StoreCorrupt;
        return .{
            .allocator = allocator,
            .mode = .custom,
            .custom_root = try allocator.dupe(u8, canonical_root),
        };
    }

    pub fn clone(self: *const Configuration) Error!Configuration {
        return switch (self.mode) {
            .system_default => .systemDefault(self.allocator),
            .custom => try .custom(self.allocator, self.custom_root.?),
        };
    }

    pub fn root(
        self: *const Configuration,
        system_default: ?[]const u8,
    ) ?[]const u8 {
        return switch (self.mode) {
            .system_default => system_default,
            .custom => self.custom_root.?,
        };
    }

    pub fn deinit(self: *Configuration) void {
        if (self.custom_root) |custom_root| self.allocator.free(custom_root);
        self.* = undefined;
    }
};

/// Process-local configuration state. `generation` is intentionally not
/// durable: every Renderer connection receives a fresh snapshot boundary.
pub const Runtime = struct {
    allocator: std.mem.Allocator,
    configuration: ?Configuration,
    generation: u64 = 1,
    health: Health,

    pub fn bootstrap(
        allocator: std.mem.Allocator,
        store: ?Persistence,
    ) std.mem.Allocator.Error!Runtime {
        const persistence = store orelse return .{
            .allocator = allocator,
            .configuration = null,
            .health = .persistence_unavailable,
        };
        errdefer |err| log.storageOpenFailed(persistence.log_sink, .workbench_config, err);
        const loaded = persistence.loadAlloc(allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.storageOpenFailed(persistence.log_sink, .workbench_config, err);
                return .{
                    .allocator = allocator,
                    .configuration = null,
                    .health = .read_failed,
                };
            },
        };
        if (loaded) |bytes| {
            defer allocator.free(bytes);
            if (decode(allocator, bytes)) |configuration| {
                log.storageOpened(persistence.log_sink, .workbench_config, schema_version, 0);
                return .{
                    .allocator = allocator,
                    .configuration = configuration,
                    .health = .ready,
                };
            } else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                // New Workspaces go to the system default, with the old file
                // kept. While it cannot be set aside it is never written over.
                persistence.setAside(err) catch |failure| {
                    log.storageOpenFailed(persistence.log_sink, .workbench_config, failure);
                    return .{
                        .allocator = allocator,
                        .configuration = null,
                        .health = .corrupt,
                    };
                };
            }
        }

        var configuration = Configuration.systemDefault(allocator);
        var storage: [max_store_bytes]u8 = undefined;
        const encoded = encode(&storage, &configuration) catch unreachable;
        persistence.commit(encoded) catch |err| {
            log.storageOpenFailed(persistence.log_sink, .workbench_config, err);
            configuration.deinit();
            return .{
                .allocator = allocator,
                .configuration = null,
                .health = switch (err) {
                    error.PersistenceOutcomeUnknown => .outcome_unknown,
                    else => .write_failed,
                },
            };
        };
        log.storageOpened(persistence.log_sink, .workbench_config, schema_version, 0);
        return .{
            .allocator = allocator,
            .configuration = configuration,
            .health = .ready,
        };
    }

    pub fn deinit(self: *Runtime) void {
        if (self.configuration) |*configuration| configuration.deinit();
        self.* = undefined;
    }

    pub fn effectiveRoot(
        self: *const Runtime,
        system_default: ?[]const u8,
    ) ?[]const u8 {
        return switch (self.health) {
            .ready, .write_failed => self.committedRoot(system_default),
            .path_unavailable,
            .persistence_unavailable,
            .read_failed,
            .corrupt,
            .outcome_unknown,
            => null,
        };
    }

    pub fn committedRoot(
        self: *const Runtime,
        system_default: ?[]const u8,
    ) ?[]const u8 {
        return if (self.configuration) |*configuration|
            configuration.root(system_default)
        else
            null;
    }

    pub fn advanceGeneration(self: *Runtime) void {
        self.generation +%= 1;
        if (self.generation == 0) self.generation = 1;
    }
};

const Wire = struct {
    schema_version: u8,
    mode: []const u8,
    custom_root: ?[]const u8,
};

pub fn encode(output: []u8, configuration: *const Configuration) Error![]const u8 {
    if (output.len == 0) return error.StoreEncodeFailed;
    var writer = std.Io.Writer.fixed(output);
    writer.print(
        "{{\"schema_version\":{d},\"mode\":",
        .{schema_version},
    ) catch return error.StoreEncodeFailed;
    std.json.Stringify.value(@tagName(configuration.mode), .{}, &writer) catch
        return error.StoreEncodeFailed;
    writer.writeAll(",\"custom_root\":") catch
        return error.StoreEncodeFailed;
    switch (configuration.mode) {
        .system_default => {
            if (configuration.custom_root != null)
                return error.StoreEncodeFailed;
            writer.writeAll("null") catch return error.StoreEncodeFailed;
        },
        .custom => {
            const root = configuration.custom_root orelse
                return error.StoreEncodeFailed;
            if (!validCustomRoot(root)) return error.StoreEncodeFailed;
            std.json.Stringify.value(root, .{}, &writer) catch
                return error.StoreEncodeFailed;
        },
    }
    writer.writeByte('}') catch return error.StoreEncodeFailed;
    const encoded = writer.buffered();
    if (encoded.len > max_store_bytes) return error.StoreTooLarge;
    return encoded;
}

pub fn decode(allocator: std.mem.Allocator, input: []const u8) Error!Configuration {
    if (input.len == 0) return error.StoreEmpty;
    if (input.len > max_store_bytes) return error.StoreTooLarge;
    var parsed = std.json.parseFromSlice(
        Wire,
        allocator,
        input,
        .{ .ignore_unknown_fields = false },
    ) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.StoreCorrupt;
    defer parsed.deinit();
    if (parsed.value.schema_version != schema_version)
        return error.StoreCorrupt;
    const mode = std.meta.stringToEnum(Mode, parsed.value.mode) orelse
        return error.StoreCorrupt;
    return switch (mode) {
        .system_default => if (parsed.value.custom_root == null)
            .systemDefault(allocator)
        else
            error.StoreCorrupt,
        .custom => if (parsed.value.custom_root) |root|
            Configuration.custom(allocator, root)
        else
            error.StoreCorrupt,
    };
}

fn validCustomRoot(root: []const u8) bool {
    return root.len > 0 and
        root.len <= max_root_bytes and
        std.fs.path.isAbsolute(root) and
        std.unicode.utf8ValidateSlice(root) and
        std.mem.indexOfScalar(u8, root, 0) == null;
}

pub const FileStoreError = std.mem.Allocator.Error || error{
    DirectoryUnavailable,
    ReadFailed,
    WriteFailed,
    PersistenceOutcomeUnknown,
};

pub const CommitFault = enum {
    none,
    write_failed,
    outcome_unknown_after_install,
};

pub const FileStore = struct {
    io: std.Io,
    dir: std.Io.Dir,
    commit_fault: CommitFault = .none,
    recovery: ?config_file.Recovery = null,

    pub fn persistence(self: *FileStore) Persistence {
        return .{ .context = self, .load_fn = loadEffect, .commit_fn = commitEffect, .set_aside_fn = setAsideEffect };
    }

    fn loadEffect(context: *anyopaque, allocator: std.mem.Allocator) anyerror!?[]u8 {
        const self: *FileStore = @ptrCast(@alignCast(context));
        return self.loadAllocWithCause(allocator);
    }

    fn commitEffect(context: *anyopaque, bytes: []const u8) PersistenceError!void {
        const self: *FileStore = @ptrCast(@alignCast(context));
        return self.commit(bytes);
    }

    fn setAsideEffect(context: *anyopaque, reason: anyerror) anyerror!void {
        const self: *FileStore = @ptrCast(@alignCast(context));
        return self.setAside(reason);
    }

    pub fn init(
        io: std.Io,
        absolute_directory: []const u8,
    ) FileStoreError!FileStore {
        if (!std.fs.path.isAbsolute(absolute_directory))
            return error.DirectoryUnavailable;
        const dir = std.Io.Dir.cwd().createDirPathOpen(
            io,
            absolute_directory,
            .{
                .open_options = .{ .follow_symlinks = false },
                .permissions = directoryPermissions(),
            },
        ) catch return error.DirectoryUnavailable;
        return .{ .io = io, .dir = dir };
    }

    pub fn deinit(self: *FileStore) void {
        self.dir.close(self.io);
        self.* = undefined;
    }

    pub fn loadAlloc(
        self: *FileStore,
        allocator: std.mem.Allocator,
    ) FileStoreError!?[]u8 {
        return self.loadAllocWithCause(allocator) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.ReadFailed,
        };
    }

    pub fn loadAllocWithCause(self: *FileStore, allocator: std.mem.Allocator) anyerror!?[]u8 {
        return self.configFile().load(allocator);
    }

    /// Sets the file aside when its bytes could not be decoded.
    pub fn setAside(self: *FileStore, reason: anyerror) !void {
        return self.configFile().setAside(reason);
    }

    /// Before the first read: how to set the file aside, and nothing left of
    /// a write that was interrupted.
    pub fn adopt(self: *FileStore, recovery: config_file.Recovery) void {
        self.recovery = recovery;
        self.configFile().sweep();
    }

    fn configFile(self: *FileStore) config_file.File {
        return .{ .config = .automatic_workspaces, .io = self.io, .dir = self.dir, .name = file_name, .max_bytes = max_store_bytes, .recovery = self.recovery };
    }

    pub fn commit(self: *FileStore, bytes: []const u8) FileStoreError!void {
        if (bytes.len == 0 or bytes.len > max_store_bytes)
            return error.WriteFailed;
        if (self.commit_fault == .write_failed) return error.WriteFailed;
        var random: [8]u8 = undefined;
        std.Io.randomSecure(self.io, &random) catch return error.WriteFailed;
        const random_hex = std.fmt.bytesToHex(random, .lower);
        var temp_name_storage: [72]u8 = undefined;
        var name_writer = std.Io.Writer.fixed(&temp_name_storage);
        name_writer.print(".{s}.{s}.tmp", .{ self.configFile().config.stem(), random_hex }) catch return error.WriteFailed;
        const temp_name = name_writer.buffered();
        const file = self.dir.createFile(
            self.io,
            temp_name,
            .{
                .exclusive = true,
                .permissions = privateFilePermissions(),
                .resolve_beneath = true,
            },
        ) catch return error.WriteFailed;
        var file_open = true;
        var temp_exists = true;
        defer {
            if (file_open) file.close(self.io);
            if (temp_exists) self.dir.deleteFile(self.io, temp_name) catch {};
        }
        file.writeStreamingAll(self.io, bytes) catch return error.WriteFailed;
        file.sync(self.io) catch return error.WriteFailed;
        file.close(self.io);
        file_open = false;
        self.dir.rename(temp_name, self.dir, file_name, self.io) catch
            return error.WriteFailed;
        temp_exists = false;
        if (self.commit_fault == .outcome_unknown_after_install)
            return error.PersistenceOutcomeUnknown;
        if (!self.syncPath(file_name)) return error.PersistenceOutcomeUnknown;
    }

    fn syncPath(self: *FileStore, name: []const u8) bool {
        if (builtin.os.tag == .windows) {
            const file = self.dir.openFile(
                self.io,
                name,
                .{
                    .mode = .read_write,
                    .allow_directory = false,
                    .follow_symlinks = false,
                    .resolve_beneath = true,
                },
            ) catch return false;
            defer file.close(self.io);
            file.sync(self.io) catch return false;
            return true;
        }
        return self.syncDirectory();
    }

    fn syncDirectory(self: *FileStore) bool {
        if (builtin.os.tag == .windows) return true;
        const directory_file: std.Io.File = .{
            .handle = self.dir.handle,
            .flags = .{ .nonblocking = false },
        };
        directory_file.sync(self.io) catch return false;
        return true;
    }
};

fn directoryPermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows)
        .default_dir
    else
        .fromMode(0o700);
}

fn privateFilePermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows)
        .default_file
    else
        .fromMode(0o600);
}

pub const testing = if (builtin.is_test) struct {
    pub fn setCommitFault(store: *FileStore, fault: CommitFault) void {
        store.commit_fault = fault;
    }
} else struct {};

test "automatic root configuration strictly round trips current schema" {
    var system_default = Configuration.systemDefault(std.testing.allocator);
    defer system_default.deinit();
    var storage: [max_store_bytes]u8 = undefined;
    const default_bytes = try encode(&storage, &system_default);
    try std.testing.expectEqualStrings(
        "{\"schema_version\":1,\"mode\":\"system_default\",\"custom_root\":null}",
        default_bytes,
    );
    var decoded_default = try decode(std.testing.allocator, default_bytes);
    defer decoded_default.deinit();
    try std.testing.expectEqual(Mode.system_default, decoded_default.mode);

    const root = if (builtin.os.tag == .windows) "C:\\MetaWork" else "/tmp/metawork";
    var custom = try Configuration.custom(std.testing.allocator, root);
    defer custom.deinit();
    const custom_bytes = try encode(&storage, &custom);
    var decoded_custom = try decode(std.testing.allocator, custom_bytes);
    defer decoded_custom.deinit();
    try std.testing.expectEqual(Mode.custom, decoded_custom.mode);
    try std.testing.expectEqualStrings(root, decoded_custom.custom_root.?);
}

test "automatic root configuration rejects legacy ambiguous and oversized values" {
    inline for (.{
        "{\"schema_version\":2,\"mode\":\"system_default\",\"custom_root\":null}",
        "{\"schema_version\":1,\"mode\":\"system_default\",\"custom_root\":\"/tmp\"}",
        "{\"schema_version\":1,\"mode\":\"custom\",\"custom_root\":null}",
        "{\"schema_version\":1,\"mode\":\"default\",\"custom_root\":null}",
        "{\"schema_version\":1,\"mode\":\"system_default\",\"custom_root\":null,\"revision\":1}",
    }) |input| try std.testing.expectError(
        error.StoreCorrupt,
        decode(std.testing.allocator, input),
    );
    const relative = "{\"schema_version\":1,\"mode\":\"custom\",\"custom_root\":\"relative\"}";
    try std.testing.expectError(
        error.StoreCorrupt,
        decode(std.testing.allocator, relative),
    );
    const oversized = try std.testing.allocator.alloc(u8, max_store_bytes + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 'x');
    try std.testing.expectError(
        error.StoreTooLarge,
        decode(std.testing.allocator, oversized),
    );

    const invalid_internal: Configuration = .{
        .allocator = std.testing.allocator,
        .mode = .custom,
        .custom_root = null,
    };
    var storage: [max_store_bytes]u8 = undefined;
    try std.testing.expectError(
        error.StoreEncodeFailed,
        encode(&storage, &invalid_internal),
    );
}

test "automatic root bootstrap initializes only a missing canonical store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store: FileStore = .{ .io = std.testing.io, .dir = tmp.dir };
    var runtime = try Runtime.bootstrap(std.testing.allocator, store.persistence());
    defer runtime.deinit();
    try std.testing.expectEqual(Health.ready, runtime.health);
    try std.testing.expectEqual(@as(u64, 1), runtime.generation);
    try std.testing.expectEqual(Mode.system_default, runtime.configuration.?.mode);
    const restored = (try store.loadAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings(
        "{\"schema_version\":1,\"mode\":\"system_default\",\"custom_root\":null}",
        restored,
    );
}

test "automatic root bootstrap fails closed for unavailable and uncertain stores" {
    var unavailable = try Runtime.bootstrap(std.testing.allocator, null);
    defer unavailable.deinit();
    try std.testing.expectEqual(Health.persistence_unavailable, unavailable.health);
    try std.testing.expect(unavailable.effectiveRoot("/default") == null);

    var uncertain_tmp = std.testing.tmpDir(.{});
    defer uncertain_tmp.cleanup();
    var uncertain_store: FileStore = .{ .io = std.testing.io, .dir = uncertain_tmp.dir };
    testing.setCommitFault(&uncertain_store, .outcome_unknown_after_install);
    var uncertain = try Runtime.bootstrap(std.testing.allocator, uncertain_store.persistence());
    defer uncertain.deinit();
    try std.testing.expectEqual(Health.outcome_unknown, uncertain.health);
    try std.testing.expect(uncertain.configuration == null);
}

test "a damaged automatic root setting is set aside for the system default" {
    for ([_][]const u8{ "{", "{\"schema_version\":7}" }) |damaged| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var store: FileStore = .{ .io = std.testing.io, .dir = tmp.dir };
        try store.commit(damaged);

        // While it cannot be set aside, it stays and nothing is chosen.
        var records: log.testing.Records = .{};
        var capability = store.persistence();
        capability.log_sink = records.sink();
        var blocked = try Runtime.bootstrap(std.testing.allocator, capability);
        defer blocked.deinit();
        try records.expect(0, .@"storage.open_failed", .@"error", .{ .store = "workbench_config", .@"error" = "Unsupported", .origin = "unknown" });
        try std.testing.expectEqual(1, records.count);
        try std.testing.expectEqual(Health.corrupt, blocked.health);
        try std.testing.expect(blocked.configuration == null);
        const kept = (try store.loadAlloc(std.testing.allocator)).?;
        defer std.testing.allocator.free(kept);
        try std.testing.expectEqualStrings(damaged, kept);

        store.recovery = config_file.testing.recovery(null);
        var runtime = try Runtime.bootstrap(std.testing.allocator, store.persistence());
        defer runtime.deinit();
        try std.testing.expectEqual(Health.ready, runtime.health);
        try std.testing.expectEqual(Mode.system_default, runtime.configuration.?.mode);
        const restored = (try store.loadAlloc(std.testing.allocator)).?;
        defer std.testing.allocator.free(restored);
        try std.testing.expectEqualStrings("{\"schema_version\":1,\"mode\":\"system_default\",\"custom_root\":null}", restored);
    }
}

test "running out of memory is not damage to the automatic root setting" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var store: FileStore = .{ .io = std.testing.io, .dir = tmp.dir, .recovery = config_file.testing.recovery(null) };
    const saved = "{\"schema_version\":1,\"mode\":\"system_default\",\"custom_root\":null}";
    try store.commit(saved);
    // Every allocation a start makes fails once: reading, then decoding.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        if (Runtime.bootstrap(failing.allocator(), store.persistence())) |started| {
            var runtime = started;
            defer runtime.deinit();
            try std.testing.expect(!failing.has_induced_failure);
            try std.testing.expectEqual(Health.ready, runtime.health);
            break;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        const kept = (try store.loadAlloc(std.testing.allocator)).?;
        defer std.testing.allocator.free(kept);
        try std.testing.expectEqualStrings(saved, kept);
    }
    try std.testing.expect(fail_index > 1);
    var entries = tmp.dir.iterate();
    var count: usize = 0;
    while (try entries.next(std.testing.io)) |_| count += 1;
    try std.testing.expectEqual(1, count);
}

test "automatic root bootstrap reports a definite write failure" {
    var write_tmp = std.testing.tmpDir(.{});
    defer write_tmp.cleanup();
    var write_store: FileStore = .{ .io = std.testing.io, .dir = write_tmp.dir };
    testing.setCommitFault(&write_store, .write_failed);
    var write_failed = try Runtime.bootstrap(std.testing.allocator, write_store.persistence());
    defer write_failed.deinit();
    try std.testing.expectEqual(Health.write_failed, write_failed.health);
    try std.testing.expect(write_failed.configuration == null);
}

test "automatic root bootstrap reports the denied read once" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store: FileStore = .{ .io = std.testing.io, .dir = tmp.dir };
    var initial = try Runtime.bootstrap(std.testing.allocator, store.persistence());
    defer initial.deinit();
    try std.testing.expectEqual(Health.ready, initial.health);
    try tmp.dir.setFilePermissions(std.testing.io, file_name, .fromMode(0), .{});
    defer tmp.dir.setFilePermissions(std.testing.io, file_name, .fromMode(0o600), .{}) catch unreachable;
    if (tmp.dir.openFile(std.testing.io, file_name, .{})) |readable| {
        readable.close(std.testing.io);
        return error.SkipZigTest; // A privileged process can bypass the mode bits.
    } else |err| try std.testing.expectEqual(error.AccessDenied, err);

    var records: log.testing.Records = .{};
    var capability = store.persistence();
    capability.log_sink = records.sink();
    var reopened = try Runtime.bootstrap(std.testing.allocator, capability);
    defer reopened.deinit();
    try std.testing.expectEqual(Health.read_failed, reopened.health);
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"storage.open_failed", .@"error", .{ .store = "workbench_config", .@"error" = "AccessDenied", .origin = "environment" });
}

test "automatic root process generation never publishes zero" {
    var runtime: Runtime = .{
        .allocator = std.testing.allocator,
        .configuration = null,
        .generation = std.math.maxInt(u64),
        .health = .persistence_unavailable,
    };
    runtime.advanceGeneration();
    try std.testing.expectEqual(@as(u64, 1), runtime.generation);
}
