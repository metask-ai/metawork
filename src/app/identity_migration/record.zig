//! The identity migration's own record, `<data>/.metawork-identity.json`
//! (schema 1): where the data root came from and how far each step got.
//! Written whole and atomically through the Foundation fs port; only release
//! builds read or write it. Every step can also tell from the disk and the
//! credential store whether it is done, so the record mostly saves repeated
//! checks; the old root's path is the one fact only it keeps, because the
//! old root no longer exists once it moved. It is written into the old root
//! before the move and travels with it.
const std = @import("std");
const fs = @import("metawork_fs_contract");
const legacy = @import("legacy.zig");
const faults_api = @import("faults.zig");

pub const file_name = ".metawork-identity.json";
/// Where an unreadable record is set aside, so it is kept but never read.
pub const unreadable_name = ".metawork-identity.unreadable";
pub const schema: u32 = 1;
/// Room for every entry a full Models and MCP configuration can wait on.
pub const max_file_bytes = 64 * 1024;
/// The most entries one owner can leave for the user.
pub const max_waiting = 512;
const max_account_bytes = 256;
const prefix = fs.Prefix.init("identity");

pub const Paths = enum {
    /// The data root never moved: nothing to rewrite.
    not_needed,
    /// The root moved; history has not followed yet.
    pending,
    done,
};

/// The user settings a moved root may lack. Releases before the Host kept
/// them (0.3.7 and earlier) left them in the Renderer's storage, which the
/// release identity cannot read on macOS.
pub const Settings = enum {
    /// The root did not move, or it moved with a settings directory: some
    /// release that keeps them in the Host ran on it.
    not_needed,
    /// The root moved without one: the settings whose choice is lost are
    /// still to be filled in (root.zig, `fillLostSettings`).
    pending,
    done,
};

pub const Credentials = enum {
    pending,
    done,
    /// macOS: old entries wait for the user (`Record.waiting`); reading
    /// them asks the user, so startup does not. They stay under the old
    /// service until imported, replaced or no longer used.
    user_action,
};

/// The old entries each owner left for the user. Each existed under the old
/// service, unread, when it was noted; an entry leaves the list once it is
/// imported, the new service holds a value, its owner no longer refers to
/// it, or it is gone. An entry the migration retired is never listed, so its
/// placeholder is never offered for import.
pub const Waiting = struct {
    account: []const []const u8 = &.{},
    models: []const []const u8 = &.{},
    mcp: []const []const u8 = &.{},
};

pub const Record = struct {
    schema: u32 = schema,
    /// The identity the data and credentials came from.
    source: []const u8 = legacy.bundle_id,
    /// The canonical path the data root had before it moved; null where the
    /// data root did not move.
    old_root: ?[]const u8 = null,
    paths: Paths = .not_needed,
    settings: Settings = .not_needed,
    account: Credentials = .pending,
    models: Credentials = .pending,
    mcp: Credentials = .pending,
    /// Listed exactly for the owners in `user_action`.
    waiting: Waiting = .{},
    /// Nothing is migrated again once set, whatever appears later.
    completed: bool = false,
    /// The user asked to import, at the next launch, the values left for
    /// them; the main program then reads each one, which asks the user once
    /// per entry (legacy_import.zig).
    import_requested: bool = false,
    /// The user answered the one-time notice about those values.
    import_notice_answered: bool = false,

    pub fn credentialsSettled(self: Record) bool {
        return self.account != .pending and self.models != .pending and self.mcp != .pending;
    }

    /// Complete once every step reached its end.
    pub fn settle(self: *Record) void {
        if (self.paths != .pending and self.settings != .pending and self.credentialsSettled()) self.completed = true;
    }
};

pub const ReadError = error{ OutOfMemory, Unreadable } || fs.Error;

/// The record in `dir`, null when there is none. Allocated in `arena`.
pub fn read(arena: std.mem.Allocator, io: std.Io, files: fs.Files, dir: std.Io.Dir) ReadError!?Record {
    const file = files.openFile(io, dir, file_name, .{}, null) catch |err| switch (err) {
        error.NotFound => return null,
        else => return err,
    };
    var buffer: [max_file_bytes + 1]u8 = undefined;
    const count = blk: {
        defer file.close(io);
        break :blk file.readPositionalAll(io, &buffer, 0) catch return error.Failed;
    };
    if (count > max_file_bytes) return error.Unreadable;
    return decode(arena, buffer[0..count]) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unreadable,
    };
}

/// Sets an unreadable record aside; the migration then starts afresh.
pub fn setAside(io: std.Io, files: fs.Files, dir: std.Io.Dir, faults: ?*faults_api.Faults) !void {
    try faults_api.step(faults);
    try files.move(io, dir, file_name, dir, unreadable_name, .replace, null);
}

pub fn write(allocator: std.mem.Allocator, io: std.Io, files: fs.Files, dir: std.Io.Dir, record: Record, faults: ?*faults_api.Faults) !void {
    const bytes = try std.json.Stringify.valueAlloc(allocator, record, .{});
    defer allocator.free(bytes);
    try faults_api.step(faults);
    try files.replace(io, dir, file_name, prefix, bytes, null);
}

/// Removes staged writes a crash left behind.
pub fn sweep(io: std.Io, files: fs.Files, dir: std.Io.Dir) void {
    _ = files.sweep(io, dir, prefix);
}

fn decode(arena: std.mem.Allocator, bytes: []const u8) !Record {
    const record = try std.json.parseFromSliceLeaky(Record, arena, bytes, .{ .ignore_unknown_fields = false, .allocate = .alloc_always });
    if (record.schema != schema) return error.UnsupportedSchema;
    if (record.old_root) |root| if (root.len == 0 or !std.fs.path.isAbsolute(root)) return error.InvalidRoot;
    if ((record.old_root == null) != (record.paths == .not_needed)) return error.InvalidPaths;
    // Only a root that moved can lack the settings.
    if (record.old_root == null and record.settings != .not_needed) return error.InvalidSettings;
    inline for (.{ "account", "models", "mcp" }) |owner| {
        const waiting = @field(record.waiting, owner);
        if ((@field(record, owner) == .user_action) != (waiting.len != 0)) return error.InvalidWaiting;
        if (waiting.len > max_waiting) return error.InvalidWaiting;
        for (waiting) |account| if (account.len == 0 or account.len > max_account_bytes) return error.InvalidWaiting;
    }
    return record;
}

const testing = std.testing;

test "identity migration record round trips and refuses what it does not know" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const record: Record = .{ .old_root = "/Users/someone/Library/Application Support/MetaWork Dev", .paths = .pending, .account = .done, .mcp = .user_action, .waiting = .{ .mcp = &.{"v1/0123456789abcdef0123456789abcdef"} } };
    const bytes = try std.json.Stringify.valueAlloc(a, record, .{});
    const back = try decode(a, bytes);
    try testing.expectEqualStrings(record.old_root.?, back.old_root.?);
    try testing.expectEqual(Paths.pending, back.paths);
    try testing.expectEqual(Credentials.user_action, back.mcp);
    try testing.expectEqualStrings("v1/0123456789abcdef0123456789abcdef", back.waiting.mcp[0]);
    try testing.expectEqualStrings(legacy.bundle_id, back.source);

    for ([_][]const u8{
        "{\"schema\":2,\"source\":\"x\",\"old_root\":null,\"paths\":\"not_needed\",\"account\":\"done\",\"models\":\"done\",\"mcp\":\"done\",\"completed\":true}",
        "{\"schema\":1,\"source\":\"x\",\"old_root\":null,\"paths\":\"not_needed\",\"account\":\"done\",\"models\":\"done\",\"mcp\":\"done\",\"completed\":true,\"extra\":1}",
        "{\"schema\":1,\"source\":\"x\",\"old_root\":null,\"paths\":\"pending\",\"account\":\"done\",\"models\":\"done\",\"mcp\":\"done\",\"completed\":false}",
        "{\"schema\":1,\"source\":\"x\",\"old_root\":\"relative/root\",\"paths\":\"pending\",\"account\":\"done\",\"models\":\"done\",\"mcp\":\"done\",\"completed\":false}",
        "{\"schema\":1,\"source\":\"x\",\"old_root\":null,\"paths\":\"not_needed\",\"settings\":\"pending\",\"account\":\"done\",\"models\":\"done\",\"mcp\":\"done\",\"completed\":false}",
        // Entries wait exactly for an owner left to the user.
        "{\"schema\":1,\"source\":\"x\",\"old_root\":null,\"paths\":\"not_needed\",\"account\":\"done\",\"models\":\"user_action\",\"mcp\":\"done\",\"completed\":true}",
        "{\"schema\":1,\"source\":\"x\",\"old_root\":null,\"paths\":\"not_needed\",\"account\":\"done\",\"models\":\"done\",\"mcp\":\"done\",\"waiting\":{\"account\":[],\"models\":[\"custom-provider-0\"],\"mcp\":[]},\"completed\":true}",
        "not json",
    }) |text| {
        if (decode(a, text)) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "identity migration record settles only when every step reached its end" {
    var record: Record = .{ .old_root = "/old", .paths = .pending };
    record.account = .done;
    record.models = .user_action;
    record.mcp = .done;
    record.settle();
    try testing.expect(!record.completed);
    record.settings = .pending;
    record.paths = .done;
    record.settle();
    try testing.expect(!record.completed);
    record.settings = .done;
    record.settle();
    try testing.expect(record.completed);
}
