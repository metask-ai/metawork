//! Where each user configuration file is, decided once per launch and handed
//! to the file's owner as one `config_file.File`: no module puts a path
//! together, and none is told where another's file is
//! (docs/data-storage.md, "放哪里").

const std = @import("std");
const config_file = @import("config_file");
const fs = @import("metawork_fs_contract");
const log = @import("metawork_log_contract");
const data_directories = @import("data_directories.zig");

const Config = config_file.Config;
pub const Configs = std.EnumSet(Config);

pub const ConfigFiles = struct {
    io: std.Io,
    files: fs.Files,
    log_sink: ?log.Sink,
    /// Borrowed: the path of every data directory.
    directories: *const data_directories.Paths,

    /// Holding the data directory's lease, before any owner opens its file.
    pub fn init(io: std.Io, files: fs.Files, log_sink: ?log.Sink, directories: *const data_directories.Paths) ConfigFiles {
        const self: ConfigFiles = .{ .io = io, .files = files, .log_sink = log_sink, .directories = directories };
        for (std.enums.values(Config)) |config| {
            const directory = data_directories.open(io, files, self.directoryOf(config), .{}) catch continue;
            directory.close(io);
            const kept = self.file(config) catch continue;
            kept.sweep();
        }
        return self;
    }

    /// `config`'s file, or why it cannot be used in this launch.
    pub fn file(self: *const ConfigFiles, config: Config) anyerror!config_file.File {
        return .{
            .config = config,
            .io = self.io,
            .directory = self.directoryOf(config),
            .name = config.fileName(),
            .files = self.files,
            .log_sink = self.log_sink,
        };
    }

    /// Whether an earlier content of `config`'s file was set aside: what the
    /// file lists is then not all the user had.
    pub fn hasCopy(self: *const ConfigFiles, config: Config) !bool {
        var storage: config_file.CopyName = undefined;
        return try config_file.findCopy(self.io, self.directoryOf(config), config, .any, &storage) != null;
    }

    /// The damaged files the user was not told about yet. The set-aside
    /// copies themselves say so, so a notice survives a restart and nothing
    /// else records it. A directory that cannot be listed has nothing to
    /// show; the next look reads it again.
    pub fn notices(self: *const ConfigFiles) Configs {
        var result: Configs = .empty;
        var storage: config_file.CopyName = undefined;
        for (std.enums.values(Config)) |config| {
            const found = config_file.findCopy(self.io, self.directoryOf(config), config, .unseen, &storage) catch null;
            if (found != null) result.insert(config);
        }
        return result;
    }

    /// The user saw the notice of `configs`. One that cannot be recorded
    /// stays pending.
    pub fn acknowledge(self: *const ConfigFiles, configs: Configs) void {
        var entries = configs.iterator();
        while (entries.next()) |config|
            config_file.acknowledge(self.files, self.io, self.directoryOf(config), config) catch {};
    }

    fn directoryOf(self: *const ConfigFiles, config: Config) []const u8 {
        return self.directories.get(switch (config) {
            .custom_models, .reasoning_efforts => .account,
            .connectors, .connector_change => .mcp,
            .scheduled_tasks, .skill_enablement, .skill_installations, .automatic_workspaces => .workbench,
            .settings => .settings,
            .web_sites => .@"web-sites",
            .memory => .memory,
        });
    }
};
