//! Which damaged configuration files the user was not told about yet. The
//! set-aside copies themselves say so (src/product/config_file.zig), so a
//! notice survives a restart and nothing else records it.

const std = @import("std");
const config_file = @import("config_file");
const fs = @import("metawork_fs_contract");
const data_directories = @import("data_directories.zig");

const Config = config_file.Config;
pub const Configs = std.EnumSet(Config);

pub const Notices = struct {
    io: std.Io,
    files: fs.Files,
    /// The path of every data directory.
    directories: *const std.EnumArray(data_directories.Directory, []const u8),

    /// A directory that cannot be listed has nothing to show; the next look
    /// reads it again.
    pub fn pending(self: Notices) Configs {
        var result: Configs = .empty;
        for (std.enums.values(Config)) |config| {
            var dir = self.open(config) orelse continue;
            defer dir.close(self.io);
            if (config_file.unseen(self.io, dir, config) catch false) result.insert(config);
        }
        return result;
    }

    /// The user saw the notice of `configs`. One that cannot be recorded
    /// stays pending.
    pub fn acknowledge(self: Notices, configs: Configs) void {
        var entries = configs.iterator();
        while (entries.next()) |config| {
            var dir = self.open(config) orelse continue;
            defer dir.close(self.io);
            config_file.acknowledge(self.files, self.io, dir, config) catch {};
        }
    }

    fn open(self: Notices, config: Config) ?std.Io.Dir {
        const path = self.directories.get(directoryOf(config));
        return std.Io.Dir.openDirAbsolute(self.io, path, .{ .iterate = true, .follow_symlinks = false }) catch null;
    }
};

/// Where the owner of `config` keeps its file.
fn directoryOf(config: Config) data_directories.Directory {
    return switch (config) {
        .custom_models, .reasoning_efforts => .account,
        .connectors, .connector_change => .mcp,
        .scheduled_tasks, .skill_enablement, .skill_installations, .automatic_workspaces => .workbench,
        .settings => .settings,
        .web_sites => .@"web-sites",
        .memory => .memory,
    };
}

test "a set-aside configuration is pending until the user saw it, over restarts" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    var directories: std.EnumArray(data_directories.Directory, []const u8) = .initFill("");
    defer for (directories.values) |value| t.allocator.free(value);
    for (std.enums.values(data_directories.Directory)) |name| directories.set(name, try data_directories.path(t.allocator, root, name));
    const recovery = config_file.testing.recovery(null);
    const notices: Notices = .{ .io = t.io, .files = recovery.files, .directories = &directories };
    try t.expect(notices.pending().eql(.empty));

    for (std.enums.values(Config)) |config| {
        var dir = try std.Io.Dir.cwd().createDirPathOpen(t.io, directories.get(directoryOf(config)), .{});
        defer dir.close(t.io);
        try dir.writeFile(t.io, .{ .sub_path = "damaged", .data = "x" });
        const file: config_file.File = .{ .config = config, .io = t.io, .dir = dir, .name = "damaged", .max_bytes = 1, .recovery = recovery };
        try file.setAside(error.InvalidStore);
    }
    // The connector change in progress holds nothing the user chose.
    var expected: Configs = .full;
    expected.remove(.connector_change);
    try t.expect(notices.pending().eql(expected));

    notices.acknowledge(.initMany(&.{ .settings, .custom_models }));
    expected.remove(.settings);
    expected.remove(.custom_models);
    try t.expect(notices.pending().eql(expected));
    notices.acknowledge(expected);
    try t.expect(notices.pending().eql(.empty));
}
