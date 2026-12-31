//! Workspace output effect for the file a gateway job made, streamed as it
//! is downloaded: GenerateVideo's and GenerateAudio's.
const std = @import("std");
const builtin = @import("builtin");
const agent = @import("metawork_agent");
const workspace = @import("metawork_product_workspace");
const output_file = @import("app_output_file");

/// Where a tool's files go in the Workspace, and what they are called.
pub const Place = struct {
    directory: []const u8,
    prefix: []const u8,
    extension: []const u8,
    name: enum {
        /// Random, so no two are the same.
        random,
        /// When it was saved, by the clock on the wall:
        /// `audio-20261224-115230.mp3`. Those of one second are told apart by
        /// `-2`, `-3` and so on after it.
        saved_at,
    },

    fn fileName(self: Place, buffer: *[64]u8, random: [16]u8, saved: Clock.Reading, copy: u32) []const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        // The buffer holds the longest name of either kind.
        self.writeName(&writer, random, saved, copy) catch unreachable;
        return writer.buffered();
    }

    fn writeName(self: Place, writer: *std.Io.Writer, random: [16]u8, saved: Clock.Reading, copy: u32) std.Io.Writer.Error!void {
        switch (self.name) {
            .random => try writer.print("{s}-{x}", .{ self.prefix, random }),
            .saved_at => {
                const wall: std.time.epoch.EpochSeconds = .{ .secs = saved.wallSeconds() };
                const year_day = wall.getEpochDay().calculateYearDay();
                const month_day = year_day.calculateMonthDay();
                const time = wall.getDaySeconds();
                try writer.print("{s}-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{
                    self.prefix,            year_day.year,             month_day.month.numeric(),   month_day.day_index + 1,
                    time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
                });
                if (copy > 1) try writer.print("-{d}", .{copy});
            },
        }
        try writer.writeAll(self.extension);
    }
};
pub const videos: Place = .{ .directory = agent.MediaJobKind.video.tool().directory, .prefix = "video", .extension = ".mp4", .name = .random };
pub const audio: Place = .{ .directory = agent.MediaJobKind.audio.tool().directory, .prefix = "audio", .extension = ".mp3", .name = .saved_at };

/// Far more files than one second saves. Past it something else is wrong with
/// the directory, and the save fails rather than try for ever.
const max_same_second = 1_000;

/// The clock a file is named by. It is read on the worker that saves.
pub const Clock = struct {
    context: ?*anyopaque = null,
    read_fn: *const fn (?*anyopaque, std.Io) Reading = utc,

    pub const Reading = struct {
        unix_seconds: u64,
        /// How far the computer's own time is ahead of UTC at that moment.
        /// Null when the system does not say, and UTC is used.
        utc_offset_seconds: ?i32 = null,

        /// What the clock on the wall shows, counted as if it were UTC.
        fn wallSeconds(self: Reading) u64 {
            const last_of_9999 = 253_402_300_799;
            return @intCast(std.math.clamp(@as(i64, @intCast(@min(self.unix_seconds, last_of_9999))) + (self.utc_offset_seconds orelse 0), 0, last_of_9999));
        }
    };

    pub fn unixSeconds(io: std.Io) u64 {
        return @intCast(std.math.clamp(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s), 0, std.math.maxInt(i64)));
    }

    fn utc(_: ?*anyopaque, io: std.Io) Reading {
        return .{ .unix_seconds = unixSeconds(io) };
    }
};

pub const Output = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    main_thread_id: std.Thread.Id,
    root: []u8,
    place: Place,
    clock: Clock,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, main_thread_id: std.Thread.Id, authority: workspace.TaskAuthority, place: Place, clock: Clock) !Output {
        if (authority.id == 0 or authority.epoch == 0 or authority.canonical_root.len > std.Io.Dir.max_path_bytes or
            !std.fs.path.isAbsolute(authority.canonical_root) or !std.unicode.utf8ValidateSlice(authority.canonical_root)) return error.InvalidAuthority;
        for (authority.canonical_root) |byte| if (std.ascii.isControl(byte)) return error.InvalidAuthority;
        return .{ .allocator = allocator, .io = io, .main_thread_id = main_thread_id, .root = try allocator.dupe(u8, authority.canonical_root), .place = place, .clock = clock };
    }

    pub fn port(self: *Output) agent.MediaJobOutput {
        return .{ .context = self, .commit_fn = commit };
    }

    pub fn deinit(self: *Output) void {
        self.allocator.free(self.root);
        self.* = undefined;
    }

    fn commit(context: *anyopaque, _: *const agent.MediaJobId, file: ?*std.Io.Reader, _: ?u64, cancellation: *const agent.CompletionCancellation) agent.MediaJobOutcome {
        const self: *Output = @ptrCast(@alignCast(context));
        const reader = file orelse return .{ .failed = .unavailable };
        if (std.Thread.getCurrentId() == self.main_thread_id) return .{ .failed = .unavailable };
        const receipt = self.save(reader, cancellation) catch |err| return .{
            .failed = switch (err) {
                error.CleanupIncomplete => .cleanup_incomplete,
                // The root disappeared after the background availability check.
                // The charged job remains pending and can be fetched later.
                error.WorkspaceMissing => .unavailable,
                error.Cancelled, error.Canceled => .cancelled,
                error.DownloadReadFailed => if (cancellation.isRequested()) .cancelled else .download_failed,
                error.InvalidFileSize => .invalid_response,
                error.OutOfMemory => .{ .output_failed = .resource },
                else => .{ .output_failed = .filesystem },
            },
        };
        return .{ .saved = receipt };
    }

    fn save(self: *Output, reader: *std.Io.Reader, cancellation: *const agent.CompletionCancellation) !agent.MediaJobReceipt {
        if (cancellation.isRequested()) return error.Cancelled;
        const directory_name = self.place.directory;
        var root = output_file.openRoot(self.io, self.root) catch |err| return if (err == error.FileNotFound or err == error.NetworkNotFound) error.WorkspaceMissing else err;
        defer root.close(self.io);
        const root_identity = try root.stat(self.io);
        root.createDir(self.io, directory_name, if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700)) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
        var directory = try root.openDir(self.io, directory_name, .{ .access_sub_paths = true, .follow_symlinks = false });
        defer directory.close(self.io);
        const directory_identity = try directory.stat(self.io);
        if (directory_identity.kind != .directory) return error.DirectoryChanged;
        var random: [16]u8 = undefined;
        try std.Io.randomSecure(self.io, &random);
        var temp_storage: [72]u8 = undefined;
        const temp = try std.fmt.bufPrint(&temp_storage, "{s}-{x}{s}.partial", .{ self.place.prefix, random, self.place.extension });

        const file, const created = made: {
            // A stop between the two would leave a file nobody knows for ours.
            const previous = self.io.swapCancelProtection(.blocked);
            defer _ = self.io.swapCancelProtection(previous);
            const file = try directory.createFile(self.io, temp, .{ .read = true, .exclusive = true, .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) });
            const created = file.stat(self.io) catch {
                file.close(self.io);
                return error.CleanupIncomplete;
            };
            break :made .{ file, created };
        };
        const written = self.write(file, reader, cancellation);
        file.close(self.io);
        const size = written catch |err| return self.cleanup(directory, temp, created, err);
        const saved = self.clock.read_fn(self.clock.context, self.io);
        var copy: u32 = 1;
        while (true) : (copy += 1) {
            var name_storage: [64]u8 = undefined;
            const name = self.place.fileName(&name_storage, random, saved, copy);
            var path_storage: [96]u8 = undefined;
            const path = std.fmt.bufPrint(&path_storage, "{s}/{s}", .{ directory_name, name }) catch |err| return self.cleanup(directory, temp, created, err);
            const receipt = agent.MediaJobReceipt.init(path, size) catch |err| return self.cleanup(directory, temp, created, err);
            self.publish(directory, root_identity, directory_identity, temp, name, created, size, cancellation) catch |err| {
                // Publishing never replaces a file, so whoever has the name
                // keeps it, and this one takes the next.
                if (err == error.PathAlreadyExists and self.place.name == .saved_at and copy < max_same_second) continue;
                const failure = if (err == error.FileNotFound) self.classifyMissingPublish() else err;
                return self.cleanup(directory, temp, created, failure);
            };
            return receipt;
        }
    }

    /// A missing temporary file is a failed write, not evidence that the
    /// Workspace root vanished after the first check.
    fn classifyMissingPublish(self: *Output) anyerror {
        var root = output_file.openRoot(self.io, self.root) catch |err| return switch (err) {
            error.FileNotFound, error.NetworkNotFound => error.WorkspaceMissing,
            else => error.FileNotFound,
        };
        root.close(self.io);
        return error.FileNotFound;
    }

    fn write(self: *Output, file: std.Io.File, reader: *std.Io.Reader, cancellation: *const agent.CompletionCancellation) !u64 {
        var buffer: [64 * 1024]u8 = undefined;
        var size: u64 = 0;
        while (!cancellation.isRequested()) {
            const count = reader.readSliceShort(&buffer) catch return error.DownloadReadFailed;
            if (count == 0) break;
            size += count;
            if (size > agent.max_media_job_file_bytes) return error.InvalidFileSize;
            try file.writeStreamingAll(self.io, buffer[0..count]);
        }
        if (cancellation.isRequested()) return error.Cancelled;
        if (size < 16) return error.InvalidFileSize;
        try file.sync(self.io);
        return size;
    }

    fn publish(self: *Output, directory: std.Io.Dir, root_identity: std.Io.File.Stat, directory_identity: std.Io.File.Stat, temp: []const u8, name: []const u8, created: std.Io.File.Stat, size: u64, cancellation: *const agent.CompletionCancellation) !void {
        var current_root = try output_file.openRoot(self.io, self.root);
        defer current_root.close(self.io);
        if ((try current_root.stat(self.io)).inode != root_identity.inode) return error.DirectoryChanged;
        const current_directory = try current_root.statFile(self.io, self.place.directory, .{ .follow_symlinks = false });
        if (current_directory.kind != .directory or current_directory.inode != directory_identity.inode) return error.DirectoryChanged;
        const current_file = try directory.statFile(self.io, temp, .{ .follow_symlinks = false });
        if (current_file.kind != .file or current_file.inode != created.inode or current_file.size != size) return error.FileChanged;
        if (cancellation.isRequested()) return error.Cancelled;
        const previous = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(previous);
        if (cancellation.isRequested()) return error.Cancelled;
        try directory.renamePreserve(temp, directory, name, self.io);
    }

    fn cleanup(self: *Output, directory: std.Io.Dir, temp: []const u8, created: std.Io.File.Stat, failure: anyerror) anyerror {
        const previous = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(previous);
        const current = directory.statFile(self.io, temp, .{ .follow_symlinks = false }) catch return error.CleanupIncomplete;
        if (current.kind != .file or current.inode != created.inode) return error.CleanupIncomplete;
        directory.deleteFile(self.io, temp) catch return error.CleanupIncomplete;
        return failure;
    }
};
