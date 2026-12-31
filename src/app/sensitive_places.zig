//! Resolves Product's sensitive places (`permission/sensitive.zig`) against
//! this user's own directories, once at startup, for Product Control.
//!
//! Every place is named up to three ways: as spelled under its base, under
//! the OS's final name for its base (so a home that is itself a junction
//! still names a place created after startup), and by the OS's final name
//! for the place when it exists (so a place that is a junction or a symbolic
//! link is recognised by where it leads). A place that becomes a link only
//! after startup is known by the other names until the next start.
//!
//! On Windows the roaming and local application data directories are taken
//! from the environment, as the data directory itself is, and also from their
//! default places under the home; both are listed when they differ.

const std = @import("std");
const builtin = @import("builtin");
const product_control = @import("metawork_product_control");
const agent = @import("metawork_agent");
const data_directories = @import("data_directories.zig");

const table = product_control.sensitive_places;
pub const Place = product_control.SensitivePlace;

pub const Bases = struct {
    home: ?[]const u8,
    /// MetaWork's own data directory.
    data: ?[]const u8,
    /// Windows `%APPDATA%` and `%LOCALAPPDATA%` as the environment names them.
    roaming_app_data: ?[]const u8 = null,
    local_app_data: ?[]const u8 = null,
};

pub const Resolved = struct {
    places: []Place = &.{},
    paths: [][]u8 = &.{},

    pub fn deinit(self: *Resolved, allocator: std.mem.Allocator) void {
        for (self.paths) |path| allocator.free(path);
        allocator.free(self.paths);
        allocator.free(self.places);
        self.* = .{};
    }
};

const Builder = struct {
    allocator: std.mem.Allocator,
    places: std.ArrayList(Place) = .empty,
    paths: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Builder) void {
        for (self.paths.items) |path| self.allocator.free(path);
        self.paths.deinit(self.allocator);
        self.places.deinit(self.allocator);
    }

    fn add(self: *Builder, id: table.Id, path: []u8) std.mem.Allocator.Error!void {
        errdefer self.allocator.free(path);
        try self.paths.ensureUnusedCapacity(self.allocator, 1);
        try self.places.ensureUnusedCapacity(self.allocator, 1);
        self.paths.appendAssumeCapacity(path);
        self.places.appendAssumeCapacity(.{ .id = id, .path = path });
    }

    /// The place as spelled, under its base's final name, and by its own
    /// final name, each once.
    fn place(self: *Builder, id: table.Id, base: []const u8, relative: []const u8) std.mem.Allocator.Error!void {
        const spelled = try std.mem.concat(self.allocator, u8, &.{ std.mem.trimEnd(u8, base, "/\\"), "/", relative });
        const final = agent.permission_facts.finalName(self.allocator, spelled) catch |err| {
            self.allocator.free(spelled);
            return err;
        };
        try self.add(id, spelled);
        if (final) |name| try self.addDistinct(id, name);
        if (try agent.permission_facts.finalName(self.allocator, base)) |base_final| {
            defer self.allocator.free(base_final);
            try self.addDistinct(id, try std.mem.concat(self.allocator, u8, &.{ std.mem.trimEnd(u8, base_final, "/\\"), "/", relative }));
        }
    }

    /// Takes `path`, unless the place already has that name.
    fn addDistinct(self: *Builder, id: table.Id, path: []u8) std.mem.Allocator.Error!void {
        for (self.places.items) |known| {
            if (known.id == id and samePath(known.path, path)) {
                self.allocator.free(path);
                return;
            }
        }
        try self.add(id, path);
    }
};

pub fn resolve(allocator: std.mem.Allocator, bases: Bases) std.mem.Allocator.Error!Resolved {
    var builder: Builder = .{ .allocator = allocator };
    defer builder.deinit();
    if (table.currentPlatform()) |platform| {
        var roaming_storage: [2][]const u8 = undefined;
        var local_storage: [2][]const u8 = undefined;
        var library_storage: [1][]const u8 = undefined;
        var defaults: [3]?[]u8 = .{ null, null, null };
        defer for (defaults) |value| if (value) |path| allocator.free(path);
        var roaming: []const []const u8 = &.{};
        var local: []const []const u8 = &.{};
        var library: []const []const u8 = &.{};
        if (bases.home) |home| {
            defaults[0] = try std.mem.concat(allocator, u8, &.{ home, "/AppData/Roaming" });
            defaults[1] = try std.mem.concat(allocator, u8, &.{ home, "/AppData/Local" });
            defaults[2] = try std.mem.concat(allocator, u8, &.{ home, "/Library" });
        }
        if (platform == .windows) {
            roaming = distinct(&roaming_storage, bases.roaming_app_data, defaults[0]);
            local = distinct(&local_storage, bases.local_app_data, defaults[1]);
        } else if (defaults[2]) |value| {
            library_storage[0] = value;
            library = &library_storage;
        }
        for (table.locations) |location| {
            if (!location.on(platform)) continue;
            const directories: []const []const u8 = switch (location.base) {
                .home => if (bases.home) |home| &.{home} else &.{},
                .roaming_app_data => roaming,
                .local_app_data => local,
                .library => library,
            };
            for (directories) |directory| try builder.place(location.id, directory, location.relative);
        }
    }
    if (bases.data) |data| {
        // Every protected one. A Task's own attachments, kept under
        // `workbench`, stay readable to it (Product).
        for (data_directories.protected) |directory| try builder.place(.metawork_data, data, directory.name());
    }
    const places = try builder.places.toOwnedSlice(allocator);
    errdefer allocator.free(places);
    const paths = try builder.paths.toOwnedSlice(allocator);
    return .{ .places = places, .paths = paths };
}

/// The environment's directory and the default one, once each.
fn distinct(storage: *[2][]const u8, configured: ?[]const u8, default: ?[]const u8) []const []const u8 {
    var count: usize = 0;
    if (configured) |value| if (std.mem.trimEnd(u8, value, "/\\").len != 0) {
        storage[0] = value;
        count = 1;
    };
    if (default) |value| if (count == 0 or !samePath(storage[0], value)) {
        storage[count] = value;
        count += 1;
    };
    return storage[0..count];
}

fn samePath(a: []const u8, b: []const u8) bool {
    const left = std.mem.trimEnd(u8, a, "/\\");
    const right = std.mem.trimEnd(u8, b, "/\\");
    if (left.len != right.len) return false;
    for (left, right) |x, y| {
        const sx = if (x == '\\') '/' else std.ascii.toLower(x);
        const sy = if (y == '\\') '/' else std.ascii.toLower(y);
        if (sx != sy) return false;
    }
    return true;
}

test "places resolve under each base on this platform, and every protected data directory is one" {
    const allocator = std.testing.allocator;
    var resolved = try resolve(allocator, .{ .home = "/nonexistent-home", .data = "/nonexistent-data", .roaming_app_data = "/nonexistent-roaming" });
    defer resolved.deinit(allocator);
    var ssh = false;
    var closed: std.EnumSet(data_directories.Directory) = .initEmpty();
    for (resolved.places) |place| {
        if (place.id == .ssh and std.mem.eql(u8, place.path, "/nonexistent-home/.ssh")) ssh = true;
        if (place.id == .metawork_data and std.mem.startsWith(u8, place.path, "/nonexistent-data/"))
            closed.insert(std.meta.stringToEnum(data_directories.Directory, place.path["/nonexistent-data/".len..]).?);
    }
    if (table.currentPlatform() != null) try std.testing.expect(ssh);
    for (std.enums.values(data_directories.Directory)) |directory|
        try std.testing.expectEqual(directory != .workspaces, closed.contains(directory));
    // The message cache, which holds other people's words, and the user's
    // configuration among them.
    for ([_][]const u8{ "/nonexistent-data/cache/message.sqlite", "/nonexistent-data/settings/connectors.json" }) |path| {
        const asked = for (resolved.places) |place| {
            if (place.id == .metawork_data and std.mem.startsWith(u8, path, place.path) and path[place.path.len] == '/') break true;
        } else false;
        try std.testing.expect(asked);
    }
    if (builtin.os.tag == .windows) {
        var roaming = false;
        var default_roaming = false;
        for (resolved.places) |place| {
            if (std.mem.eql(u8, place.path, "/nonexistent-roaming/Microsoft/Credentials")) roaming = true;
            if (std.mem.eql(u8, place.path, "/nonexistent-home/AppData/Roaming/Microsoft/Credentials")) default_roaming = true;
        }
        try std.testing.expect(roaming and default_roaming);
    }
}

test "a place created after startup is named under its base's final name" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "real-home", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    // The home is a junction to another directory; its `.ssh` does not exist yet.
    const result = try std.process.run(allocator, std.testing.io, .{
        .argv = &.{ "cmd.exe", "/d", "/c", "mklink", "/J", "home-link", "real-home" },
        .cwd = .{ .path = root },
        .create_no_window = true,
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expect(result.term == .exited and result.term.exited == 0);
    // Removed before the directory itself: cleanup never walks through the link.
    defer tmp.dir.deleteDir(std.testing.io, "home-link") catch {};
    const home = try std.fs.path.join(allocator, &.{ root, "home-link" });
    defer allocator.free(home);
    var resolved = try resolve(allocator, .{ .home = home, .data = null });
    defer resolved.deinit(allocator);
    var spelled = false;
    var through_final = false;
    for (resolved.places) |place| {
        if (place.id != .ssh) continue;
        if (std.mem.endsWith(u8, place.path, "home-link/.ssh")) spelled = true;
        if (std.mem.endsWith(u8, place.path, "real-home/.ssh")) through_final = true;
    }
    try std.testing.expect(spelled and through_final);
}

test "a place that exists is also named by where it leads" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".ssh");
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const home = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    var resolved = try resolve(allocator, .{ .home = home, .data = null });
    defer resolved.deinit(allocator);
    var found = false;
    for (resolved.places) |place| {
        if (place.id == .ssh and std.mem.endsWith(u8, place.path, ".ssh")) found = true;
    }
    try std.testing.expect(found);
}
