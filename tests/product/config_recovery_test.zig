//! Every configuration store that keeps its own file, on the real file layer:
//! what a damaged, empty, oversized or unreadable file does to it, and what
//! an interrupted start leaves (docs/data-storage.md, "读不了怎么办").
//! What each owner then starts from is tested beside the owner.
const std = @import("std");
const config_file = @import("config_file");
const fs = @import("metawork_fs_contract");
const engine = @import("metawork_fs_engine");
const mcp = @import("product_mcp_configuration");
const models = @import("product_models_registry");
const schedule = @import("product_schedule_persistence");
const enablement = @import("product_skill_enablement");
const management = @import("product_skill_management");
const workspace = @import("product_workspace_configuration");
const testing = std.testing;
const io = testing.io;

const damaged = "{\"broken\":";
const saved = "{\"saved\":true}";

fn openScheduledTasks(path: []const u8) !schedule.FileStore {
    return schedule.FileStore.init(io, path);
}
fn openModels(path: []const u8) !models.FileStore {
    return models.FileStore.init(io, path);
}
fn openEfforts(path: []const u8) !models.FileStore {
    return models.FileStore.initNamed(io, path, "reasoning-efforts.json", .reasoning_efforts);
}
fn openConnectors(path: []const u8) !mcp.FileStore {
    return mcp.FileStore.init(io, path);
}
fn openEnablement(path: []const u8) !enablement.FileStore {
    return enablement.FileStore.init(io, path);
}
fn openManagement(path: []const u8) !management.FileStore {
    return management.FileStore.init(io, path);
}
fn openWorkspace(path: []const u8) !workspace.FileStore {
    return workspace.FileStore.init(io, path);
}

const owners = .{
    .{ config_file.Config.scheduled_tasks, schedule.file_name, schedule.max_store_bytes, openScheduledTasks },
    .{ config_file.Config.custom_models, models.store_file_name, models.max_store_bytes, openModels },
    .{ config_file.Config.reasoning_efforts, "reasoning-efforts.json", models.max_store_bytes, openEfforts },
    .{ config_file.Config.connectors, mcp.file_name, mcp.max_store_bytes, openConnectors },
    .{ config_file.Config.skill_enablement, enablement.file_name, enablement.max_store_bytes, openEnablement },
    .{ config_file.Config.skill_installations, management.file_name, management.max_store_bytes, openManagement },
    .{ config_file.Config.automatic_workspaces, workspace.file_name, workspace.max_store_bytes, openWorkspace },
};

const Place = struct {
    engine: engine.Engine,
    tmp: testing.TmpDir,
    path: [:0]u8,

    fn init(self: *Place) !void {
        self.engine.init(io);
        self.tmp = testing.tmpDir(.{ .iterate = true });
        self.path = try self.tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    }

    fn deinit(self: *Place) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
        self.engine.deinit();
    }

    fn write(self: *Place, name: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = bytes });
    }

    /// One start of `owner`: what it reads, after setting aside what it could
    /// not use. `save` is then saved when given.
    fn start(self: *Place, comptime owner: anytype, save: ?[]const u8) !?[]u8 {
        var store = try owner[3](self.path);
        defer store.deinit();
        store.adopt(.{ .files = self.engine.files(0) });
        const read: ?[]u8 = store.loadAllocWithCause(testing.allocator) catch |err| read: {
            if (!config_file.isDamage(err)) return err;
            try store.setAside(err);
            break :read null;
        };
        const kept: ?[]u8 = if (read) |bytes| kept: {
            if (!std.mem.eql(u8, bytes, damaged)) break :kept bytes;
            testing.allocator.free(bytes);
            try store.setAside(error.InvalidData);
            break :kept null;
        } else null;
        errdefer if (kept) |bytes| testing.allocator.free(bytes);
        if (save) |bytes| try store.commit(bytes);
        return kept;
    }

    fn expectStart(self: *Place, comptime owner: anytype, expected: ?[]const u8) !void {
        const read = try self.start(owner, null);
        defer if (read) |bytes| testing.allocator.free(bytes);
        if (expected) |bytes| try testing.expectEqualStrings(bytes, read orelse return error.TestExpectedEqual) else try testing.expect(read == null);
    }

    fn expectFile(self: *Place, name: []const u8, expected: ?[]const u8) !void {
        const bytes = self.tmp.dir.readFileAlloc(io, name, testing.allocator, .limited(1 << 20)) catch |err| {
            if (err != error.FileNotFound) return err;
            return testing.expect(expected == null);
        };
        defer testing.allocator.free(bytes);
        try testing.expectEqualStrings(expected orelse return error.TestUnexpectedResult, bytes);
    }

    /// The set-aside copies, and that `content` is among them.
    fn copies(self: *Place, content: ?[]const u8) !usize {
        var count: usize = 0;
        var found = content == null;
        var entries = self.tmp.dir.iterate();
        while (try entries.next(io)) |entry| if (std.mem.endsWith(u8, entry.name, ".quarantine")) {
            count += 1;
            const bytes = try self.tmp.dir.readFileAlloc(io, entry.name, testing.allocator, .limited(1 << 20));
            defer testing.allocator.free(bytes);
            if (content) |expected| found = found or std.mem.eql(u8, expected, bytes);
        };
        try testing.expect(found);
        return count;
    }
};

test "a damaged file is set aside whole and its owner starts again" {
    inline for (owners) |owner| {
        const oversized: [owner[2] + 1]u8 = @splat(' ');
        for ([_][]const u8{ damaged, "", &oversized }) |bytes| {
            var place: Place = undefined;
            try place.init();
            defer place.deinit();
            try place.write(owner[1], bytes);
            try testing.expect(try place.start(owner, saved) == null);
            try testing.expectEqual(1, try place.copies(bytes));
            try testing.expect(try config_file.unseen(io, place.tmp.dir, owner[0]));
            try place.expectStart(owner, saved);
            try testing.expectEqual(1, try place.copies(bytes));
        }
    }
}

test "a file that cannot be read is left as it is for the next start" {
    inline for (owners) |owner| {
        var place: Place = undefined;
        try place.init();
        defer place.deinit();
        try place.write(owner[1], saved);
        {
            var unreadable = try config_file.testing.Unreadable.hold(place.tmp.dir, owner[1]);
            defer unreadable.release();
            if (place.start(owner, null)) |_| return error.TestUnexpectedResult else |_| {}
        }
        try testing.expectEqual(0, try place.copies(null));
        try place.expectStart(owner, saved);
    }
}

test "a damaged file that cannot be set aside stays, and the next start tries again" {
    inline for (owners) |owner| {
        var place: Place = undefined;
        try place.init();
        defer place.deinit();
        try place.write(owner[1], damaged);
        {
            engine.testing.arm(.{ .step = .rename, .action = .{ .fail = error.AccessDenied } });
            defer engine.testing.disarm();
            try testing.expectError(error.AccessDenied, place.start(owner, null));
        }
        try place.expectFile(owner[1], damaged);
        try testing.expectEqual(0, try place.copies(null));
        try place.expectStart(owner, null);
        try testing.expectEqual(1, try place.copies(damaged));
    }
}

test "a start that ends right after setting a file aside is finished by the next one" {
    inline for (owners) |owner| {
        var place: Place = undefined;
        try place.init();
        defer place.deinit();
        try place.write(owner[1], damaged);
        // The rename took place; nothing after it did.
        {
            engine.testing.arm(.{ .step = .sync_parent, .action = .{ .fail = error.Failed } });
            defer engine.testing.disarm();
            if (place.start(owner, null)) |_| {} else |_| {}
        }
        try place.expectFile(owner[1], null);
        try place.expectStart(owner, null);
        try testing.expectEqual(1, try place.copies(damaged));
        try testing.expect(try config_file.unseen(io, place.tmp.dir, owner[0]));
    }
}

test "a start removes what its own interrupted writes left, and nothing else" {
    inline for (owners) |owner| {
        var place: Place = undefined;
        try place.init();
        defer place.deinit();
        const own = "." ++ comptime owner[0].stem() ++ ".0123456789abcdef.tmp";
        const others = [_][]const u8{
            "." ++ comptime owner[0].stem() ++ ".tmp",
            "." ++ comptime owner[0].stem() ++ ".notes.tmp",
            ".somebody-else.0123456789abcdef.tmp",
            "notes.tmp",
        };
        try place.write(own, "half");
        for (others) |name| try place.write(name, "theirs");
        try place.expectStart(owner, null);
        try place.expectFile(own, null);
        for (others) |name| try place.expectFile(name, "theirs");
    }
}

test "the latest three copies of a file are kept, and seeing them hides none" {
    const owner = owners[0];
    var place: Place = undefined;
    try place.init();
    defer place.deinit();
    // Another file's copy in the same directory is not counted.
    try place.write(".skill-enablement.0123456789abcdef0123456789abcdef.quarantine", "theirs");
    for (0..5) |n| {
        const bytes: [2]u8 = .{ ' ', '0' + @as(u8, @intCast(n)) };
        const oversized = try testing.allocator.alloc(u8, owner[2] + 1);
        defer testing.allocator.free(oversized);
        @memset(oversized, bytes[1]);
        try place.write(owner[1], oversized);
        const file = try place.tmp.dir.openFile(io, owner[1], .{ .mode = .read_write });
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = (1_700_000_000 + @as(i96, @intCast(n))) * std.time.ns_per_s } } });
        file.close(io);
        try place.expectStart(owner, null);
        try testing.expectEqual(@as(usize, 1) + @min(n + 1, config_file.kept_copies), try place.copies(oversized));
        if (n == 2) {
            try config_file.acknowledge(place.engine.files(0), io, place.tmp.dir, owner[0]);
            try testing.expect(!try config_file.unseen(io, place.tmp.dir, owner[0]));
            try testing.expect(try config_file.hasCopy(io, place.tmp.dir, owner[0]));
            try testing.expect(!try config_file.hasCopy(io, place.tmp.dir, .custom_models));
            try testing.expectEqual(4, try place.copies(oversized));
        }
    }
    try testing.expect(try config_file.unseen(io, place.tmp.dir, owner[0]));
    var entries = place.tmp.dir.iterate();
    while (try entries.next(io)) |entry| if (std.mem.startsWith(u8, entry.name, ".scheduled-tasks.")) {
        const file = try place.tmp.dir.openFile(io, entry.name, .{});
        defer file.close(io);
        var first: [1]u8 = undefined;
        _ = try file.readPositionalAll(io, &first, 0);
        try testing.expect(first[0] >= '2');
    };
}
