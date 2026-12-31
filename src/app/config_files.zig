//! Where each user configuration file is, decided once per launch and handed
//! to the file's owner as one `config_file.File`: no module puts a path
//! together, and none is told where another's file is
//! (docs/data-storage.md, "放哪里"). Every file is in `settings`, except one
//! that has not moved there yet (earlier_places.zig).

const std = @import("std");
const config_file = @import("config_file");
const fs = @import("metawork_fs_contract");
const log = @import("metawork_log_contract");
pub const data_directories = @import("data_directories.zig");
pub const earlier_places = @import("earlier_places.zig");

const Config = config_file.Config;
pub const Configs = std.EnumSet(Config);

pub const ConfigFiles = struct {
    io: std.Io,
    files: fs.Files,
    /// Borrowed: the path of every data directory.
    directories: *const data_directories.Paths,
    places: std.EnumArray(Config, anyerror!config_file.File),

    /// Holding the data directory's lease, before any owner opens its file.
    pub fn init(io: std.Io, files: fs.Files, log_sink: ?log.Sink, directories: *const data_directories.Paths) ConfigFiles {
        const directory = directories.get(.settings);
        // Why it cannot be made shows when the files in it are looked at.
        if (data_directories.open(io, files, directory, .{})) |opened| opened.close(io) else |_| {}
        var self: ConfigFiles = .{ .io = io, .files = files, .directories = directories, .places = undefined };
        for (std.enums.values(Config)) |config| self.places.set(config, .{
            .config = config,
            .io = io,
            .directory = directory,
            .name = config.fileName(),
            .files = files,
            .log_sink = log_sink,
        });
        earlier_places.resolve(directories, &self.places);
        for (std.enums.values(Config)) |config| (self.file(config) catch continue).sweep();
        return self;
    }

    /// `config`'s file, or why it cannot be used in this launch: its owner
    /// then reads and writes none.
    pub fn file(self: *const ConfigFiles, config: Config) anyerror!config_file.File {
        return self.places.get(config);
    }

    /// Whether an earlier content of `config`'s file was set aside: what the
    /// file lists is then not all the user had.
    pub fn hasCopy(self: *const ConfigFiles, config: Config) !bool {
        var storage: config_file.CopyName = undefined;
        for (self.copyDirectories(config)) |directory|
            if (try config_file.findCopy(self.io, directory orelse continue, config, .any, &storage) != null) return true;
        return config == .connectors and try earlier_places.hasQuarantine(self.io, self.directories);
    }

    /// The damaged files the user was not told about yet. The set-aside
    /// copies themselves say so, so a notice survives a restart and nothing
    /// else records it. A directory that cannot be listed has nothing to
    /// show; the next look reads it again.
    pub fn notices(self: *const ConfigFiles) Configs {
        var result: Configs = .empty;
        var storage: config_file.CopyName = undefined;
        for (std.enums.values(Config)) |config| for (self.copyDirectories(config)) |directory| {
            const found = config_file.findCopy(self.io, directory orelse continue, config, .unseen, &storage) catch null;
            if (found != null) result.insert(config);
        };
        return result;
    }

    /// The user saw the notice of `configs`. One that cannot be recorded
    /// stays pending.
    pub fn acknowledge(self: *const ConfigFiles, configs: Configs) void {
        var entries = configs.iterator();
        while (entries.next()) |config| for (self.copyDirectories(config)) |directory|
            config_file.acknowledge(self.files, self.io, directory orelse continue, config) catch {};
    }

    fn copyDirectories(self: *const ConfigFiles, config: Config) [2]?[]const u8 {
        return .{ self.directories.get(.settings), earlier_places.directoryOf(self.directories, config) };
    }
};
