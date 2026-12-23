//! What happens to a user configuration file that cannot be used
//! (docs/data-storage.md, "读不了怎么办"). Every such file is read here, so
//! each owner keeps only its format:
//!
//! - no file: nothing was chosen yet;
//! - a file that cannot be read (in use, no permission, a disk error) is not
//!   damaged. The error goes to the owner, which leaves the file alone until
//!   the next start;
//! - a damaged file (empty, too large, or not decodable by its owner) is
//!   renamed out of the way and the owner starts from nothing.
//!
//! Setting aside is one rename, so it is never half done: until then the
//! damaged file is still in place, and after it there is no file, which is
//! where the owner starts from anyway. The new name also says that nobody
//! told the user yet; `acknowledge` takes that part off.

const std = @import("std");
const builtin = @import("builtin");
const fs = @import("metawork_fs_contract");
const log = @import("metawork_log_contract");
const no_follow_file = @import("no_follow_file");

/// Set-aside copies kept of each file.
pub const kept_copies = 3;

/// Every user configuration file. The tag is its name in the log and on the
/// Bridge.
pub const Config = enum {
    scheduled_tasks,
    custom_models,
    reasoning_efforts,
    connectors,
    /// The connector change in progress. It holds nothing the user chose.
    connector_change,
    skill_enablement,
    skill_installations,
    settings,
    automatic_workspaces,
    web_sites,
    memory,

    /// The part of a set-aside copy's name, and of a temporary file's, that
    /// says which file it was.
    pub fn stem(self: Config) []const u8 {
        return switch (self) {
            .scheduled_tasks => "scheduled-tasks",
            .custom_models => "models",
            .reasoning_efforts => "reasoning-efforts",
            .connectors => "registry",
            .connector_change => "transaction",
            .skill_enablement => "skill-enablement",
            .skill_installations => "skill-management",
            .settings => "settings",
            .automatic_workspaces => "automatic-workspace-root",
            .web_sites => "web-sites",
            .memory => "memory-settings",
        };
    }

    fn store(self: Config) log.Store {
        return switch (self) {
            .scheduled_tasks => .schedules,
            .custom_models, .reasoning_efforts => .models,
            .connectors, .connector_change => .mcp_configuration,
            .skill_enablement, .skill_installations => .skills,
            .settings => .settings,
            .automatic_workspaces => .workbench_config,
            .web_sites => .web_sites,
            .memory => .memory,
        };
    }

    /// Whether losing the file changes anything the user would miss.
    fn matters(self: Config) bool {
        return self != .connector_change;
    }
};

/// What Application gives a store so it can set its file aside.
pub const Recovery = struct {
    files: fs.Files,
    log_sink: ?log.Sink = null,
};

/// One configuration file in its owner's directory. Borrows everything.
pub const File = struct {
    config: Config,
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    max_bytes: usize,
    /// Null in a composition that gives none: nothing can be set aside then,
    /// and a damaged file is only unusable.
    recovery: ?Recovery,

    /// The file's bytes, or null when there is nothing to read: no file, or
    /// one that was empty or too large and is set aside now. An error leaves
    /// the file as it is, and the owner must not write it.
    pub fn load(self: File, allocator: std.mem.Allocator) !?[]u8 {
        return self.read(allocator) catch |err| {
            if (!isDamage(err)) return err;
            try self.setAside(err);
            return null;
        };
    }

    /// `load` for an owner that has more to do before the file is set aside:
    /// `isDamage` says which errors mean that.
    pub fn read(self: File, allocator: std.mem.Allocator) !?[]u8 {
        const file = no_follow_file.open(self.dir, self.io, self.name, .{
            .follow_symlinks = false,
            .resolve_beneath = true,
        }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer file.close(self.io);
        const stat = try file.stat(self.io);
        if (stat.kind != .file) return error.ReadFailed;
        const length = stat.size;
        if (length == 0) return error.FileEmpty;
        if (length > self.max_bytes) return error.FileTooLarge;
        const bytes = try allocator.alloc(u8, @intCast(length));
        errdefer allocator.free(bytes);
        if (try file.readPositionalAll(self.io, bytes, 0) != bytes.len) return error.ReadFailed;
        return bytes;
    }

    /// Sets the file aside because of `reason`, for an owner that could not
    /// decode what `load` gave it. After an error the file is damaged and
    /// must not be written over; the next start tries again. No file is no
    /// error.
    pub fn setAside(self: File, reason: anyerror) !void {
        const recovery = self.recovery orelse return error.Unsupported;
        var storage: [max_copy_name]u8 = undefined;
        var random: [16]u8 = undefined;
        try std.Io.randomSecure(self.io, &random);
        const suffix = if (self.config.matters()) unseen_suffix else copy_suffix;
        const name = std.fmt.bufPrint(&storage, ".{s}.{s}{s}", .{ self.config.stem(), std.fmt.bytesToHex(random, .lower), suffix }) catch unreachable;
        recovery.files.move(self.io, self.dir, self.name, self.dir, name, .exclusive, null) catch |err| switch (err) {
            error.NotFound => return,
            else => return err,
        };
        if (recovery.log_sink) |sink| sink.record(.warn, .@"storage.quarantined", .{
            .store = self.config.store(),
            .kind = self.config,
            .stage = .decode,
            .reason = reason,
            .origin = log.Origin.unknown,
        });
        self.prune(recovery.files, name);
    }

    /// Removes what interrupted writes left. For the file's owner, before its
    /// first write: every owner writes through `.<stem>.<16 hex>.tmp`.
    pub fn sweep(self: File) void {
        const recovery = self.recovery orelse return;
        var dir = listing(self.io, self.dir) catch return;
        defer dir.close(self.io);
        _ = recovery.files.sweep(self.io, dir, fs.Prefix.parse(self.config.stem()).?);
    }

    /// Leaves the latest copies: a copy keeps the time its content was
    /// written. `newest` was just made. Best effort: what stays is looked at
    /// again next time.
    fn prune(self: File, files: fs.Files, newest: []const u8) void {
        const Copy = struct { name: [max_copy_name]u8, len: usize, written: std.Io.Timestamp };
        var dir = listing(self.io, self.dir) catch return;
        defer dir.close(self.io);
        // Removing while listing could hide entries, so one is removed per
        // listing; there is rarely more than one too many.
        while (true) {
            var kept: [kept_copies - 1]?Copy = @splat(null);
            var excess: ?Copy = null;
            var entries = dir.iterate();
            while (entries.next(self.io) catch return) |entry| {
                if (entry.kind != .file or copyState(self.config, entry.name) == null or std.mem.eql(u8, entry.name, newest)) continue;
                const stat = dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch return;
                var copy: Copy = .{ .name = undefined, .len = entry.name.len, .written = stat.mtime };
                @memcpy(copy.name[0..copy.len], entry.name);
                for (&kept) |*slot| {
                    const held = slot.* orelse {
                        slot.* = copy;
                        break;
                    };
                    if (copy.written.nanoseconds > held.written.nanoseconds) {
                        slot.* = copy;
                        copy = held;
                    }
                } else excess = copy;
            }
            const copy = excess orelse return;
            files.remove(self.io, self.dir, copy.name[0..copy.len], null) catch return;
        }
    }
};

/// Whether an error of `File.read` means that the file is damaged.
pub fn isDamage(err: anyerror) bool {
    return err == error.FileEmpty or err == error.FileTooLarge;
}

/// Whether a set-aside copy of `config`'s file is in `dir`, told or not: what
/// the current file lists is then not all the user had. `dir` may be one its
/// owner keeps.
pub fn hasCopy(io: std.Io, dir: std.Io.Dir, config: Config) !bool {
    var listed = try listing(io, dir);
    defer listed.close(io);
    var entries = listed.iterate();
    while (try entries.next(io)) |entry|
        if (entry.kind == .file and copyState(config, entry.name) != null) return true;
    return false;
}

/// Whether the user has not been told yet that `config`'s file was set aside.
pub fn unseen(io: std.Io, dir: std.Io.Dir, config: Config) !bool {
    var entries = dir.iterate();
    while (try entries.next(io)) |entry|
        if (entry.kind == .file and copyState(config, entry.name) == .unseen) return true;
    return false;
}

/// The user saw that `config`'s file was set aside. A copy that cannot be
/// renamed is shown again.
pub fn acknowledge(files: fs.Files, io: std.Io, dir: std.Io.Dir, config: Config) !void {
    // Renaming while listing could show an entry twice, so one is renamed
    // per listing.
    while (true) {
        var storage: [max_copy_name]u8 = undefined;
        const name = name: {
            var entries = dir.iterate();
            while (try entries.next(io)) |entry| if (entry.kind == .file and copyState(config, entry.name) == .unseen) {
                @memcpy(storage[0..entry.name.len], entry.name);
                break :name storage[0..entry.name.len];
            };
            return;
        };
        var target_storage: [max_copy_name]u8 = undefined;
        const target = std.fmt.bufPrint(&target_storage, "{s}" ++ copy_suffix, .{name[0 .. name.len - unseen_suffix.len]}) catch unreachable;
        try files.move(io, dir, name, dir, target, .exclusive, null);
    }
}

const CopyState = enum { unseen, seen };

const copy_suffix = ".quarantine";
const unseen_suffix = ".unseen" ++ copy_suffix;
/// The longest stem, 32 hex digits and the longest ending.
const max_copy_name = 1 + 32 + 1 + 32 + unseen_suffix.len;

/// What `name` says about being a copy of `config`'s file, or null when it is
/// none. Releases before this module wrote `.<stem>.<32 hex>.quarantine` and
/// `.<stem>.recovery.<16 hex>.quarantine`, both after telling the user.
fn copyState(config: Config, name: []const u8) ?CopyState {
    if (name.len < 2 or name[0] != '.' or !std.mem.startsWith(u8, name[1..], config.stem())) return null;
    const rest = name[1 + config.stem().len ..];
    if (rest.len == 0 or rest[0] != '.') return null;
    if (between(rest[1..], unseen_suffix)) |id| if (isHex(id, 32)) return .unseen;
    const id = between(rest[1..], copy_suffix) orelse return null;
    if (isHex(id, 32)) return .seen;
    const recovery = "recovery.";
    return if (std.mem.startsWith(u8, id, recovery) and isHex(id[recovery.len..], 16)) .seen else null;
}

fn between(text: []const u8, suffix: []const u8) ?[]const u8 {
    return if (std.mem.endsWith(u8, text, suffix)) text[0 .. text.len - suffix.len] else null;
}

fn isHex(text: []const u8, len: usize) bool {
    if (text.len != len) return false;
    for (text) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// A handle of its own to list `dir`: a directory listed through the handle
/// its owner keeps would refuse later flushes (docs/filesystem.md, "落盘").
fn listing(io: std.Io, dir: std.Io.Dir) !std.Io.Dir {
    return dir.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
}

test "only copies of the same file are recognised" {
    const id = "0123456789abcdef0123456789abcdef";
    const none: ?CopyState = null;
    const t = std.testing;
    try t.expectEqual(CopyState.unseen, copyState(.custom_models, ".models." ++ id ++ ".unseen.quarantine").?);
    try t.expectEqual(CopyState.seen, copyState(.custom_models, ".models." ++ id ++ ".quarantine").?);
    try t.expectEqual(CopyState.seen, copyState(.scheduled_tasks, ".scheduled-tasks.recovery.0123456789abcdef.quarantine").?);
    for ([_][]const u8{
        "models.json",
        ".models.0123456789abcdef.tmp",
        ".models.notes.quarantine",
        ".models." ++ id ++ ".quarantine.txt",
        ".models.0123456789ABCDEF0123456789ABCDEF.quarantine",
        ".models-old." ++ id ++ ".quarantine",
        ".models",
        "",
    }) |name| try t.expectEqual(none, copyState(.custom_models, name));
    for (std.enums.values(Config)) |config| {
        try t.expect(fs.Prefix.parse(config.stem()) != null);
        for (std.enums.values(Config)) |other| if (other != config) {
            var storage: [max_copy_name]u8 = undefined;
            const name = try std.fmt.bufPrint(&storage, ".{s}." ++ id ++ ".quarantine", .{other.stem()});
            try t.expectEqual(none, copyState(config, name));
        };
    }
}

/// Files for the tests inside a Product module, which link no engine
/// (docs/filesystem.md, "Owner 与模块边界"): a rename and a removal as std
/// does them, and no sweep. What the engine promises is tested where it is
/// linked.
pub const testing = if (builtin.is_test) struct {
    pub fn recovery(log_sink: ?log.Sink) Recovery {
        return .{ .files = .{ .context = @constCast(&unused), .vtable = &vtable }, .log_sink = log_sink };
    }

    /// A file nobody else can read while this is held: a lock on Windows,
    /// where reads honour it, and no permission elsewhere.
    pub const Unreadable = struct {
        dir: std.Io.Dir,
        name: []const u8,
        locked: ?std.Io.File,

        pub fn hold(dir: std.Io.Dir, name: []const u8) !Unreadable {
            const io = std.testing.io;
            if (builtin.os.tag == .windows)
                return .{ .dir = dir, .name = name, .locked = try dir.openFile(io, name, .{ .mode = .read_write, .lock = .exclusive }) };
            try dir.setFilePermissions(io, name, .fromMode(0), .{});
            if (dir.openFile(io, name, .{})) |readable| {
                readable.close(io);
                // A privileged process can bypass the mode bits.
                return error.SkipZigTest;
            } else |_| return .{ .dir = dir, .name = name, .locked = null };
        }

        pub fn release(self: *Unreadable) void {
            if (builtin.os.tag == .windows) return self.locked.?.close(std.testing.io);
            // Gone when a test replaced it: that is what it checks.
            self.dir.setFilePermissions(std.testing.io, self.name, .fromMode(0o600), .{}) catch {};
        }
    };

    const unused: u8 = 0;
    const vtable: fs.Files.VTable = vtable: {
        var table: fs.Files.VTable = undefined;
        table.move = move;
        table.remove = remove;
        table.sweep = sweep;
        break :vtable table;
    };

    fn move(_: *anyopaque, io: std.Io, from_dir: std.Io.Dir, from: []const u8, to_dir: std.Io.Dir, to: []const u8, _: fs.Mode, _: ?*fs.Diagnostic) fs.Error!void {
        std.Io.Dir.rename(from_dir, from, to_dir, to, io) catch |err| return switch (err) {
            error.FileNotFound => error.NotFound,
            else => error.Failed,
        };
    }

    fn sweep(_: *anyopaque, _: std.Io, _: std.Io.Dir, _: fs.Prefix) fs.Sweep {
        return .{};
    }

    fn remove(_: *anyopaque, io: std.Io, dir: std.Io.Dir, name: []const u8, _: ?*fs.Diagnostic) fs.Error!void {
        dir.deleteFile(io, name) catch return error.Failed;
    }
} else struct {};
