//! Product Skill enablement policy and durable user/Workspace overrides.

const std = @import("std");
const no_follow_file = @import("no_follow_file");
const builtin = @import("builtin");

pub const schema_version: u8 = 2;
pub const file_name = "skill-enablement.json";
pub const max_store_bytes: usize = 512 * 1024;

pub const Limits = struct {
    max_policy_key_bytes: usize,
};

pub const Error = std.mem.Allocator.Error || error{
    InvalidLimits,
    InvalidWorkspace,
    InvalidPolicyKey,
    DuplicateWorkspace,
    DuplicatePolicyKey,
    RevisionMismatch,
    RevisionExhausted,
    StoreEmpty,
    StoreTooLarge,
    StoreCorrupt,
    StoreEncodeFailed,
};

pub const FileStoreError = std.mem.Allocator.Error || error{
    DirectoryUnavailable,
    ReadFailed,
    WriteFailed,
    PersistenceOutcomeUnknown,
};

pub const WorkspaceIdentity = struct {
    workspace_id: u64,
    workspace_epoch: u64,

    pub fn eql(left: WorkspaceIdentity, right: WorkspaceIdentity) bool {
        return left.workspace_id == right.workspace_id and
            left.workspace_epoch == right.workspace_epoch;
    }
};

pub const OverrideState = enum {
    inherit,
    enabled,
    disabled,
};

pub const UserMutation = struct {
    skill_policy_key: []const u8,
    enabled: bool,
    expected_revision: u64,
};

pub const WorkspaceMutation = struct {
    identity: WorkspaceIdentity,
    skill_policy_key: []const u8,
    state: OverrideState,
    expected_revision: u64,
};

pub const UserPolicy = struct {
    policy_revision: u64 = 1,
    disabled_skill_policy_keys: std.ArrayList([]u8) = .empty,

    fn deinit(self: *UserPolicy, allocator: std.mem.Allocator) void {
        deinitPolicyKeys(allocator, &self.disabled_skill_policy_keys);
        self.* = undefined;
    }
};

/// Keyed by Workspace id only. Callers still present the full current
/// identity so command fencing stays with the Workspace epoch, but no epoch
/// is persisted or compared here.
pub const WorkspacePolicy = struct {
    workspace_id: u64,
    policy_revision: u64,
    enabled_override_skill_policy_keys: std.ArrayList([]u8) = .empty,
    disabled_override_skill_policy_keys: std.ArrayList([]u8) = .empty,

    fn deinit(self: *WorkspacePolicy, allocator: std.mem.Allocator) void {
        deinitPolicyKeys(allocator, &self.enabled_override_skill_policy_keys);
        deinitPolicyKeys(allocator, &self.disabled_override_skill_policy_keys);
        self.* = undefined;
    }
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    limits: Limits,
    last_revision: u64 = 1,
    user: UserPolicy = .{},
    policies: std.ArrayList(WorkspacePolicy) = .empty,

    pub fn init(allocator: std.mem.Allocator, limits: Limits) Error!Store {
        if (!validLimits(limits)) return error.InvalidLimits;
        return .{ .allocator = allocator, .limits = limits };
    }

    pub fn deinit(self: *Store) void {
        self.user.deinit(self.allocator);
        for (self.policies.items) |*policy| policy.deinit(self.allocator);
        self.policies.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clone(self: *const Store) Error!Store {
        var result = try Store.init(self.allocator, self.limits);
        errdefer result.deinit();
        result.last_revision = self.last_revision;
        result.user.policy_revision = self.user.policy_revision;
        try clonePolicyKeys(
            self.allocator,
            &result.user.disabled_skill_policy_keys,
            self.user.disabled_skill_policy_keys.items,
        );
        for (self.policies.items) |policy| {
            try result.policies.append(self.allocator, .{
                .workspace_id = policy.workspace_id,
                .policy_revision = policy.policy_revision,
            });
            const copy = &result.policies.items[result.policies.items.len - 1];
            errdefer {
                copy.deinit(self.allocator);
                _ = result.policies.pop();
            }
            try clonePolicyKeys(
                self.allocator,
                &copy.enabled_override_skill_policy_keys,
                policy.enabled_override_skill_policy_keys.items,
            );
            try clonePolicyKeys(
                self.allocator,
                &copy.disabled_override_skill_policy_keys,
                policy.disabled_override_skill_policy_keys.items,
            );
        }
        return result;
    }

    pub fn userRevision(self: *const Store) u64 {
        return self.user.policy_revision;
    }

    pub fn revision(self: *const Store, identity: WorkspaceIdentity) u64 {
        const policy = self.findConst(identity) orelse
            return self.user.policy_revision;
        return policy.policy_revision;
    }

    pub fn isUserEnabled(self: *const Store, skill_policy_key: []const u8) bool {
        return findPolicyKey(self.user.disabled_skill_policy_keys.items, skill_policy_key) == null;
    }

    pub fn workspaceOverride(
        self: *const Store,
        identity: WorkspaceIdentity,
        skill_policy_key: []const u8,
    ) OverrideState {
        const policy = self.findConst(identity) orelse return .inherit;
        if (findPolicyKey(policy.enabled_override_skill_policy_keys.items, skill_policy_key) != null)
            return .enabled;
        if (findPolicyKey(policy.disabled_override_skill_policy_keys.items, skill_policy_key) != null)
            return .disabled;
        return .inherit;
    }

    pub fn isEnabled(
        self: *const Store,
        identity: WorkspaceIdentity,
        skill_policy_key: []const u8,
    ) bool {
        return switch (self.workspaceOverride(identity, skill_policy_key)) {
            .enabled => true,
            .disabled => false,
            .inherit => self.isUserEnabled(skill_policy_key),
        };
    }

    pub fn applyUser(self: *Store, mutation: UserMutation) Error!u64 {
        if (!validPolicyKey(mutation.skill_policy_key, self.limits.max_policy_key_bytes))
            return error.InvalidPolicyKey;
        if (mutation.expected_revision != self.user.policy_revision)
            return error.RevisionMismatch;
        const currently_enabled = self.isUserEnabled(mutation.skill_policy_key);
        if (currently_enabled == mutation.enabled)
            return self.user.policy_revision;
        const next_revision = try self.nextRevision();
        if (mutation.enabled) {
            const index = findPolicyKey(
                self.user.disabled_skill_policy_keys.items,
                mutation.skill_policy_key,
            ) orelse unreachable;
            self.allocator.free(self.user.disabled_skill_policy_keys.items[index]);
            _ = self.user.disabled_skill_policy_keys.orderedRemove(index);
        } else {
            const copy = try self.allocator.dupe(u8, mutation.skill_policy_key);
            errdefer self.allocator.free(copy);
            try self.user.disabled_skill_policy_keys.append(self.allocator, copy);
            sortPolicyKeys(self.user.disabled_skill_policy_keys.items);
        }
        self.last_revision = next_revision;
        self.user.policy_revision = next_revision;
        for (self.policies.items) |*policy|
            policy.policy_revision = next_revision;
        return next_revision;
    }

    pub fn applyWorkspace(
        self: *Store,
        mutation: WorkspaceMutation,
    ) Error!u64 {
        if (!validIdentity(mutation.identity)) return error.InvalidWorkspace;
        if (!validPolicyKey(mutation.skill_policy_key, self.limits.max_policy_key_bytes))
            return error.InvalidPolicyKey;
        const current_revision = self.revision(mutation.identity);
        if (mutation.expected_revision != current_revision)
            return error.RevisionMismatch;
        if (self.workspaceOverride(mutation.identity, mutation.skill_policy_key) == mutation.state)
            return current_revision;
        const next_revision = try self.nextRevision();
        const policy = try self.ensureWorkspace(mutation.identity);
        try setOverride(
            self.allocator,
            policy,
            mutation.skill_policy_key,
            mutation.state,
        );
        self.last_revision = next_revision;
        policy.policy_revision = next_revision;
        return next_revision;
    }

    pub fn ensureWorkspace(
        self: *Store,
        identity: WorkspaceIdentity,
    ) Error!*WorkspacePolicy {
        if (!validIdentity(identity)) return error.InvalidWorkspace;
        if (self.find(identity)) |policy| return policy;
        try self.policies.append(self.allocator, .{
            .workspace_id = identity.workspace_id,
            .policy_revision = self.user.policy_revision,
        });
        return &self.policies.items[self.policies.items.len - 1];
    }

    /// Removes the policy of a Workspace id that has left the registry.
    /// Callers decide when an id is gone; this never consults visibility
    /// or epochs.
    pub fn retire(self: *Store, workspace_id: u64) bool {
        const index = self.findIndex(workspace_id) orelse return false;
        self.policies.items[index].deinit(self.allocator);
        _ = self.policies.orderedRemove(index);
        return true;
    }

    pub fn items(self: *const Store) []const WorkspacePolicy {
        return self.policies.items;
    }

    fn nextRevision(self: *const Store) Error!u64 {
        if (self.last_revision == std.math.maxInt(u64))
            return error.RevisionExhausted;
        return self.last_revision + 1;
    }

    fn find(self: *Store, identity: WorkspaceIdentity) ?*WorkspacePolicy {
        const index = self.findIndex(identity.workspace_id) orelse return null;
        return &self.policies.items[index];
    }

    fn findConst(self: *const Store, identity: WorkspaceIdentity) ?*const WorkspacePolicy {
        const index = self.findIndex(identity.workspace_id) orelse return null;
        return &self.policies.items[index];
    }

    fn findIndex(self: *const Store, workspace_id: u64) ?usize {
        for (self.policies.items, 0..) |policy, index|
            if (policy.workspace_id == workspace_id) return index;
        return null;
    }
};

pub const FileStore = struct {
    io: std.Io,
    dir: std.Io.Dir,

    pub fn init(io: std.Io, absolute_directory: []const u8) FileStoreError!FileStore {
        if (!std.fs.path.isAbsolute(absolute_directory)) return error.DirectoryUnavailable;
        const dir = std.Io.Dir.cwd().createDirPathOpen(io, absolute_directory, .{
            .open_options = .{ .follow_symlinks = false },
            .permissions = directoryPermissions(),
        }) catch return error.DirectoryUnavailable;
        return .{ .io = io, .dir = dir };
    }

    pub fn deinit(self: *FileStore) void {
        self.dir.close(self.io);
        self.* = undefined;
    }

    pub fn loadAlloc(self: *FileStore, allocator: std.mem.Allocator) FileStoreError!?[]u8 {
        return self.loadAllocWithCause(allocator) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.ReadFailed,
        };
    }

    pub fn loadAllocWithCause(self: *FileStore, allocator: std.mem.Allocator) !?[]u8 {
        const file = no_follow_file.open(self.dir, self.io, file_name, .{
            .follow_symlinks = false,
            .resolve_beneath = true,
        }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer file.close(self.io);
        const length = try file.length(self.io);
        if (length == 0 or length > max_store_bytes) return error.ReadFailed;
        const bytes = try allocator.alloc(u8, @intCast(length));
        errdefer allocator.free(bytes);
        const read = try file.readPositionalAll(self.io, bytes, 0);
        if (read != length) return error.ReadFailed;
        return bytes;
    }

    pub fn commit(self: *FileStore, bytes: []const u8) FileStoreError!void {
        self.commitWithCause(bytes) catch |err| return switch (err) {
            error.PersistenceOutcomeUnknown => error.PersistenceOutcomeUnknown,
            else => error.WriteFailed,
        };
    }

    pub fn commitWithCause(self: *FileStore, bytes: []const u8) !void {
        if (bytes.len == 0 or bytes.len > max_store_bytes) return error.WriteFailed;
        var random: [8]u8 = undefined;
        try std.Io.randomSecure(self.io, &random);
        const random_hex = std.fmt.bytesToHex(random, .lower);
        var temp_name_storage: [64]u8 = undefined;
        var writer = std.Io.Writer.fixed(&temp_name_storage);
        try writer.print(".skill-enablement.{s}.tmp", .{random_hex});
        const temp_name = writer.buffered();
        const file = try self.dir.createFile(self.io, temp_name, .{
            .exclusive = true,
            .permissions = privateFilePermissions(),
            .resolve_beneath = true,
        });
        var file_open = true;
        var temp_exists = true;
        defer {
            if (file_open) file.close(self.io);
            if (temp_exists) self.dir.deleteFile(self.io, temp_name) catch {};
        }
        try file.writeStreamingAll(self.io, bytes);
        try file.sync(self.io);
        file.close(self.io);
        file_open = false;
        try self.dir.rename(temp_name, self.dir, file_name, self.io);
        temp_exists = false;
        if (!self.syncCommit()) return error.PersistenceOutcomeUnknown;
    }

    fn syncCommit(self: *FileStore) bool {
        if (builtin.os.tag == .windows) {
            const file = self.dir.openFile(self.io, file_name, .{
                .mode = .read_write,
                .allow_directory = false,
                .follow_symlinks = false,
                .resolve_beneath = true,
            }) catch return false;
            defer file.close(self.io);
            file.sync(self.io) catch return false;
            return true;
        }
        const directory_file: std.Io.File = .{
            .handle = self.dir.handle,
            .flags = .{ .nonblocking = false },
        };
        directory_file.sync(self.io) catch return false;
        return true;
    }
};

const StoreWire = struct {
    schema: u8,
    last_revision: u64,
    user: UserWire,
    workspaces: []WorkspaceWire,
};

const UserWire = struct {
    policy_revision: u64,
    disabled_skill_policy_keys: []const []const u8,
};

const WorkspaceWire = struct {
    workspace_id: u64,
    policy_revision: u64,
    enabled_override_skill_policy_keys: []const []const u8,
    disabled_override_skill_policy_keys: []const []const u8,
};

pub fn encode(output: []u8, store: *const Store) Error![]const u8 {
    const capacity = @min(output.len, max_store_bytes);
    return encodeBounded(output[0..capacity], store) catch |err| {
        if (capacity == max_store_bytes and err == error.StoreEncodeFailed) return error.StoreTooLarge;
        return err;
    };
}

fn encodeBounded(output: []u8, store: *const Store) Error![]const u8 {
    if (output.len == 0) return error.StoreEncodeFailed;
    var writer = std.Io.Writer.fixed(output);
    writer.print(
        "{{\"schema\":{d},\"last_revision\":{d},\"user\":{{\"policy_revision\":{d},\"disabled_skill_policy_keys\":[",
        .{ schema_version, store.last_revision, store.user.policy_revision },
    ) catch
        return error.StoreEncodeFailed;
    for (store.user.disabled_skill_policy_keys.items, 0..) |key, index| {
        if (index != 0) writer.writeByte(',') catch return error.StoreEncodeFailed;
        jsonString(&writer, key) catch return error.StoreEncodeFailed;
    }
    writer.writeAll("]},\"workspaces\":[") catch return error.StoreEncodeFailed;
    for (store.policies.items, 0..) |policy, index| {
        if (index != 0) writer.writeByte(',') catch return error.StoreEncodeFailed;
        writer.print(
            "{{\"workspace_id\":{d},\"policy_revision\":{d},\"enabled_override_skill_policy_keys\":[",
            .{
                policy.workspace_id,
                policy.policy_revision,
            },
        ) catch return error.StoreEncodeFailed;
        for (policy.enabled_override_skill_policy_keys.items, 0..) |key, skill_index| {
            if (skill_index != 0) writer.writeByte(',') catch
                return error.StoreEncodeFailed;
            jsonString(&writer, key) catch return error.StoreEncodeFailed;
        }
        writer.writeAll("],\"disabled_override_skill_policy_keys\":[") catch
            return error.StoreEncodeFailed;
        for (policy.disabled_override_skill_policy_keys.items, 0..) |key, skill_index| {
            if (skill_index != 0) writer.writeByte(',') catch
                return error.StoreEncodeFailed;
            jsonString(&writer, key) catch return error.StoreEncodeFailed;
        }
        writer.writeAll("]}") catch return error.StoreEncodeFailed;
    }
    writer.writeAll("]}") catch return error.StoreEncodeFailed;
    return writer.buffered();
}

pub fn decode(
    allocator: std.mem.Allocator,
    input: []const u8,
    limits: Limits,
) Error!Store {
    if (!validLimits(limits)) return error.InvalidLimits;
    if (input.len == 0) return error.StoreEmpty;
    if (input.len > max_store_bytes) return error.StoreTooLarge;
    var parsed = std.json.parseFromSlice(StoreWire, allocator, input, .{
        .ignore_unknown_fields = false,
    }) catch |err| return if (err == error.OutOfMemory)
        error.OutOfMemory
    else
        error.StoreCorrupt;
    defer parsed.deinit();
    if ((parsed.value.schema != 1 and parsed.value.schema != schema_version) or
        parsed.value.last_revision == 0 or
        parsed.value.user.policy_revision == 0 or
        parsed.value.user.policy_revision > parsed.value.last_revision)
        return error.StoreCorrupt;
    var result = try Store.init(allocator, limits);
    errdefer result.deinit();
    result.last_revision = parsed.value.last_revision;
    result.user.policy_revision = parsed.value.user.policy_revision;
    try decodePolicyKeys(
        allocator,
        &result.user.disabled_skill_policy_keys,
        parsed.value.user.disabled_skill_policy_keys,
        limits,
    );
    for (parsed.value.workspaces) |wire| {
        // One policy per Workspace id; a repeated id is corrupt, never merged.
        if (wire.workspace_id == 0 or wire.policy_revision == 0 or
            wire.policy_revision > parsed.value.last_revision or
            result.findIndex(wire.workspace_id) != null)
            return error.StoreCorrupt;
        try result.policies.append(allocator, .{
            .workspace_id = wire.workspace_id,
            .policy_revision = wire.policy_revision,
        });
        const policy = &result.policies.items[result.policies.items.len - 1];
        try decodePolicyKeys(
            allocator,
            &policy.enabled_override_skill_policy_keys,
            wire.enabled_override_skill_policy_keys,
            limits,
        );
        try decodePolicyKeys(
            allocator,
            &policy.disabled_override_skill_policy_keys,
            wire.disabled_override_skill_policy_keys,
            limits,
        );
        for (policy.enabled_override_skill_policy_keys.items) |key|
            if (findPolicyKey(policy.disabled_override_skill_policy_keys.items, key) != null)
                return error.StoreCorrupt;
    }
    if (parsed.value.schema == 1) {
        _ = try migrateOfficeKeys(allocator, &result.user.disabled_skill_policy_keys, 1);
        for (result.policies.items) |*policy| {
            const disabled = try migrateOfficeKeys(allocator, &policy.disabled_override_skill_policy_keys, 1);
            _ = try migrateOfficeKeys(allocator, &policy.enabled_override_skill_policy_keys, 3);
            if (disabled) removePolicyKey(allocator, &policy.enabled_override_skill_policy_keys, findPolicyKey(policy.enabled_override_skill_policy_keys.items, "office"));
        }
    }
    return result;
}

// One former denial covers the combined Skill. Only an explicit grant for
// every former format can enable all of them in a Workspace.
fn migrateOfficeKeys(a: std.mem.Allocator, keys: *std.ArrayList([]u8), minimum: usize) Error!bool {
    var count: usize = 0;
    for ([_][]const u8{ "docx", "pptx", "xlsx" }) |legacy| {
        if (findPolicyKey(keys.items, legacy)) |i| {
            removePolicyKey(a, keys, i);
            count += 1;
        }
    }
    if (findPolicyKey(keys.items, "office") != null) return true;
    if (count < minimum) return false;
    keys.appendAssumeCapacity(try a.dupe(u8, "office"));
    sortPolicyKeys(keys.items);
    return true;
}

fn setOverride(
    allocator: std.mem.Allocator,
    policy: *WorkspacePolicy,
    skill_policy_key: []const u8,
    state: OverrideState,
) Error!void {
    const enabled_index = findPolicyKey(policy.enabled_override_skill_policy_keys.items, skill_policy_key);
    const disabled_index = findPolicyKey(policy.disabled_override_skill_policy_keys.items, skill_policy_key);
    const target: ?*std.ArrayList([]u8) = switch (state) {
        .inherit => null,
        .enabled => &policy.enabled_override_skill_policy_keys,
        .disabled => &policy.disabled_override_skill_policy_keys,
    };
    if (target) |list| {
        try list.ensureUnusedCapacity(allocator, 1);
        const copy = try allocator.dupe(u8, skill_policy_key);
        errdefer allocator.free(copy);
        removePolicyKey(allocator, &policy.enabled_override_skill_policy_keys, enabled_index);
        removePolicyKey(allocator, &policy.disabled_override_skill_policy_keys, disabled_index);
        list.appendAssumeCapacity(copy);
        sortPolicyKeys(list.items);
    } else {
        removePolicyKey(allocator, &policy.enabled_override_skill_policy_keys, enabled_index);
        removePolicyKey(allocator, &policy.disabled_override_skill_policy_keys, disabled_index);
    }
}

fn removePolicyKey(
    allocator: std.mem.Allocator,
    items: *std.ArrayList([]u8),
    index: ?usize,
) void {
    const found = index orelse return;
    allocator.free(items.items[found]);
    _ = items.orderedRemove(found);
}

fn clonePolicyKeys(
    allocator: std.mem.Allocator,
    target: *std.ArrayList([]u8),
    source: []const []u8,
) std.mem.Allocator.Error!void {
    try target.ensureTotalCapacity(allocator, source.len);
    for (source) |key|
        target.appendAssumeCapacity(try allocator.dupe(u8, key));
}

fn decodePolicyKeys(
    allocator: std.mem.Allocator,
    target: *std.ArrayList([]u8),
    source: []const []const u8,
    limits: Limits,
) Error!void {
    for (source) |key| {
        if (!validPolicyKey(key, limits.max_policy_key_bytes) or
            findPolicyKey(target.items, key) != null)
            return error.StoreCorrupt;
        const copy = try allocator.dupe(u8, key);
        errdefer allocator.free(copy);
        try target.append(allocator, copy);
    }
    sortPolicyKeys(target.items);
}

fn deinitPolicyKeys(
    allocator: std.mem.Allocator,
    items: *std.ArrayList([]u8),
) void {
    for (items.items) |key| allocator.free(key);
    items.deinit(allocator);
}

fn validLimits(limits: Limits) bool {
    return limits.max_policy_key_bytes > 0;
}

fn validIdentity(identity: WorkspaceIdentity) bool {
    return identity.workspace_id != 0 and identity.workspace_epoch != 0;
}

fn validPolicyKey(value: []const u8, max: usize) bool {
    return value.len != 0 and value.len <= max and
        std.unicode.utf8ValidateSlice(value);
}

fn findPolicyKey(items: []const []u8, skill_policy_key: []const u8) ?usize {
    for (items, 0..) |item, index|
        if (std.mem.eql(u8, item, skill_policy_key)) return index;
    return null;
}

fn sortPolicyKeys(items: [][]u8) void {
    std.mem.sort([]u8, items, {}, struct {
        fn lessThan(_: void, left: []u8, right: []u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
}

fn jsonString(writer: *std.Io.Writer, value: []const u8) !void {
    try std.json.Stringify.value(value, .{}, writer);
}

fn directoryPermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
}

fn privateFilePermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
}

test "User defaults stamp every Workspace with one global revision" {
    var store = try Store.init(std.testing.allocator, .{
        .max_policy_key_bytes = 64,
    });
    defer store.deinit();
    const identity: WorkspaceIdentity = .{ .workspace_id = 7, .workspace_epoch = 3 };
    const other_identity: WorkspaceIdentity = .{ .workspace_id = 8, .workspace_epoch = 1 };
    _ = try store.ensureWorkspace(identity);
    _ = try store.ensureWorkspace(other_identity);
    try std.testing.expectEqual(@as(u64, 1), store.revision(identity));
    try std.testing.expectEqual(@as(u64, 2), try store.applyUser(.{
        .skill_policy_key = "review",
        .enabled = false,
        .expected_revision = 1,
    }));
    try std.testing.expectEqual(@as(u64, 2), store.userRevision());
    try std.testing.expectEqual(@as(u64, 2), store.revision(identity));
    try std.testing.expectEqual(@as(u64, 2), store.revision(other_identity));
    try std.testing.expectEqual(@as(u64, 2), store.last_revision);
    try std.testing.expectEqual(@as(u64, 2), try store.applyUser(.{
        .skill_policy_key = "review",
        .enabled = false,
        .expected_revision = 2,
    }));
    try std.testing.expectEqual(@as(u64, 2), store.last_revision);
    try std.testing.expect(!store.isEnabled(identity, "review"));
    try std.testing.expectEqual(@as(u64, 3), try store.applyWorkspace(.{
        .identity = identity,
        .skill_policy_key = "review",
        .state = .enabled,
        .expected_revision = 2,
    }));
    try std.testing.expect(store.isEnabled(identity, "review"));
    try std.testing.expectEqual(OverrideState.enabled, store.workspaceOverride(
        identity,
        "review",
    ));
    try std.testing.expectEqual(@as(u64, 4), try store.applyWorkspace(.{
        .identity = identity,
        .skill_policy_key = "review",
        .state = .inherit,
        .expected_revision = 3,
    }));
    try std.testing.expect(!store.isEnabled(identity, "review"));
    try std.testing.expectEqual(@as(usize, 2), store.items().len);
    try std.testing.expectEqual(@as(usize, 0), store.items()[0].enabled_override_skill_policy_keys.items.len);
    try std.testing.expectEqual(@as(usize, 0), store.items()[0].disabled_override_skill_policy_keys.items.len);
}

test "Skill enablement ownership is keyed by Workspace id and a repeated id is corrupt" {
    const limits: Limits = .{
        .max_policy_key_bytes = 64,
    };
    var store = try Store.init(std.testing.allocator, limits);
    defer store.deinit();
    const created: WorkspaceIdentity = .{ .workspace_id = 7, .workspace_epoch = 3 };
    const later: WorkspaceIdentity = .{ .workspace_id = 7, .workspace_epoch = 5 };
    _ = try store.applyWorkspace(.{
        .identity = created,
        .skill_policy_key = "review",
        .state = .disabled,
        .expected_revision = 1,
    });
    // The Workspace epoch fences commands only; the policy follows the id.
    try std.testing.expect(!store.isEnabled(later, "review"));
    try std.testing.expectEqual(@as(u64, 2), store.revision(later));
    try std.testing.expectEqual(@as(u64, 3), try store.applyWorkspace(.{
        .identity = later,
        .skill_policy_key = "review",
        .state = .enabled,
        .expected_revision = 2,
    }));
    try std.testing.expectEqual(@as(usize, 1), store.items().len);
    try std.testing.expectEqual(@as(u64, 7), store.items()[0].workspace_id);
    var output: [max_store_bytes]u8 = undefined;
    const encoded = try encode(&output, &store);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "workspace_epoch") == null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"schema\":2") != null);
    try std.testing.expect(store.retire(7));
    try std.testing.expect(!store.retire(7));
    try std.testing.expectEqual(@as(usize, 0), store.items().len);
    // Strict decode: a repeated id, an epoch field, or an unknown schema is corrupt.
    const prefix = "{\"schema\":1,\"last_revision\":2,\"user\":{\"policy_revision\":1,\"disabled_skill_policy_keys\":[]},\"workspaces\":[";
    inline for (.{
        prefix ++ "{\"workspace_id\":7,\"policy_revision\":2,\"enabled_override_skill_policy_keys\":[],\"disabled_override_skill_policy_keys\":[]},{\"workspace_id\":7,\"policy_revision\":2,\"enabled_override_skill_policy_keys\":[],\"disabled_override_skill_policy_keys\":[]}]}",
        prefix ++ "{\"workspace_id\":7,\"workspace_epoch\":3,\"policy_revision\":2,\"enabled_override_skill_policy_keys\":[],\"disabled_override_skill_policy_keys\":[]}]}",
        "{\"schema\":3,\"last_revision\":1,\"user\":{\"policy_revision\":1,\"disabled_skill_policy_keys\":[]},\"workspaces\":[]}",
    }) |bytes| try std.testing.expectError(error.StoreCorrupt, decode(std.testing.allocator, bytes, limits));
}

test "Skill enablement codec is strict and retirement removes a Workspace id" {
    const limits: Limits = .{
        .max_policy_key_bytes = 64,
    };
    var store = try Store.init(std.testing.allocator, limits);
    defer store.deinit();
    _ = try store.applyUser(.{
        .skill_policy_key = "review",
        .enabled = false,
        .expected_revision = 1,
    });
    _ = try store.applyWorkspace(.{
        .identity = .{ .workspace_id = 7, .workspace_epoch = 3 },
        .skill_policy_key = "review",
        .state = .enabled,
        .expected_revision = 2,
    });
    var output: [max_store_bytes]u8 = undefined;
    const encoded = try encode(&output, &store);
    var restored = try decode(std.testing.allocator, encoded, limits);
    defer restored.deinit();
    try std.testing.expect(!restored.isUserEnabled("review"));
    try std.testing.expect(restored.isEnabled(
        .{ .workspace_id = 7, .workspace_epoch = 3 },
        "review",
    ));
    try std.testing.expect(restored.isEnabled(
        .{ .workspace_id = 7, .workspace_epoch = 4 },
        "review",
    ));
    try std.testing.expect(restored.retire(7));
    try std.testing.expectEqual(@as(usize, 0), restored.items().len);
    try std.testing.expectError(error.StoreCorrupt, decode(
        std.testing.allocator,
        "{\"schema\":1,\"last_revision\":1,\"user\":{\"selection_revision\":1,\"disabled_skill_ids\":[]},\"workspaces\":[],\"extra\":true}",
        limits,
    ));
    try std.testing.expectError(error.StoreCorrupt, decode(
        std.testing.allocator,
        "{\"schema\":1,\"workspaces\":[]}",
        limits,
    ));
}

test "Skill enablement clone isolates failed candidates" {
    var store = try Store.init(std.testing.allocator, .{
        .max_policy_key_bytes = 64,
    });
    defer store.deinit();
    var candidate = try store.clone();
    defer candidate.deinit();
    _ = try candidate.applyWorkspace(.{
        .identity = .{ .workspace_id = 1, .workspace_epoch = 1 },
        .skill_policy_key = "review",
        .state = .disabled,
        .expected_revision = 1,
    });
    try std.testing.expect(store.isEnabled(
        .{ .workspace_id = 1, .workspace_epoch = 1 },
        "review",
    ));
    try std.testing.expect(!candidate.isEnabled(
        .{ .workspace_id = 1, .workspace_epoch = 1 },
        "review",
    ));
}

test "enablement capacity counts JSON escaping in the serialized file" {
    const a = std.testing.allocator;
    var store = try Store.init(a, .{ .max_policy_key_bytes = 8192 });
    defer store.deinit();
    const output = try a.alloc(u8, max_store_bytes);
    defer a.free(output);
    var key: [8192]u8 = @splat(0);
    for (0..10) |id| {
        key[0] = @intCast('A' + id);
        _ = try store.applyUser(.{ .skill_policy_key = &key, .enabled = false, .expected_revision = store.userRevision() });
    }
    try std.testing.expect((try encode(output, &store)).len < max_store_bytes);
    key[0] = 'K';
    _ = try store.applyUser(.{ .skill_policy_key = &key, .enabled = false, .expected_revision = store.userRevision() });
    try std.testing.expectError(error.StoreTooLarge, encode(output, &store));
}

test "workspace overrides survive reopening a file with hundreds of directories" {
    const a = std.testing.allocator;
    const limits: Limits = .{ .max_policy_key_bytes = 64 };
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const path = try temp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(path);
    {
        var file = try FileStore.init(std.testing.io, path);
        defer file.deinit();
        var store = try Store.init(a, limits);
        defer store.deinit();
        for (1..202) |id| _ = try store.applyWorkspace(.{
            .identity = .{ .workspace_id = id, .workspace_epoch = 1 },
            .skill_policy_key = "review",
            .state = .disabled,
            .expected_revision = 1,
        });
        const output = try a.alloc(u8, max_store_bytes);
        defer a.free(output);
        try file.commit(try encode(output, &store));
    }
    var file = try FileStore.init(std.testing.io, path);
    defer file.deinit();
    const bytes = (try file.loadAlloc(a)).?;
    defer a.free(bytes);
    var restored = try decode(a, bytes, limits);
    defer restored.deinit();
    try std.testing.expectEqual(@as(usize, 201), restored.items().len);
    for (1..202) |id| {
        const identity: WorkspaceIdentity = .{ .workspace_id = id, .workspace_epoch = 1 };
        try std.testing.expectEqual(OverrideState.disabled, restored.workspaceOverride(identity, "review"));
        try std.testing.expectEqual(id + 1, restored.revision(identity));
    }
}

test "Skill enablement file store atomically restores committed bytes" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const absolute = try temp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(absolute);
    var file_store = try FileStore.init(std.testing.io, absolute);
    defer file_store.deinit();
    const expected =
        "{\"schema\":1,\"last_revision\":2,\"user\":{\"policy_revision\":2,\"disabled_skill_policy_keys\":[\"review\"]},\"workspaces\":[{\"workspace_id\":7,\"policy_revision\":2,\"enabled_override_skill_policy_keys\":[],\"disabled_override_skill_policy_keys\":[]}]}";
    try file_store.commit(expected);
    const restored = (try file_store.loadAlloc(std.testing.allocator)) orelse
        return error.TestExpectedEqual;
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings(expected, restored);
}

test "legacy Office denials survive combined catalog and cold reload" {
    const input =
        \\{"schema":1,"last_revision":1,"user":{"policy_revision":1,"disabled_skill_policy_keys":["docx","review"]},"workspaces":[{"workspace_id":7,"policy_revision":1,"enabled_override_skill_policy_keys":["xlsx"],"disabled_override_skill_policy_keys":["pptx"]},{"workspace_id":8,"policy_revision":1,"enabled_override_skill_policy_keys":["docx","xlsx","pptx"],"disabled_override_skill_policy_keys":[]}]}
    ;
    const limits: Limits = .{ .max_workspaces = 4, .max_policy_keys = 8, .max_policy_key_bytes = 64 };
    var old = try decode(std.testing.allocator, input, limits);
    defer old.deinit();
    var out: [2048]u8 = undefined;
    var cold = try decode(std.testing.allocator, try encode(&out, &old), limits);
    defer cold.deinit();
    try std.testing.expect(!cold.isUserEnabled("office") and !cold.isUserEnabled("review"));
    try std.testing.expectEqual(OverrideState.disabled, cold.workspaceOverride(.{ .workspace_id = 7, .workspace_epoch = 1 }, "office"));
    try std.testing.expectEqual(OverrideState.enabled, cold.workspaceOverride(.{ .workspace_id = 8, .workspace_epoch = 1 }, "office"));
}
