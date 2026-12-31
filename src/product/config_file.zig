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
    /// says which file it was. Releases wrote copies under these names while
    /// some files were called otherwise, so the two can differ.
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

    /// The file's own name.
    pub fn fileName(self: Config) []const u8 {
        return switch (self) {
            .scheduled_tasks => "scheduled-tasks.json",
            .custom_models => "models.json",
            .reasoning_efforts => "reasoning-efforts.json",
            .connectors => "connectors.json",
            .connector_change => "connector-change.json",
            .skill_enablement => "skill-enablement.json",
            .skill_installations => "skill-management.json",
            .settings => "settings.json",
            .automatic_workspaces => "workspace-location.json",
            .web_sites => "web-sites.json",
            .memory => "memory.json",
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

/// What came of `File.save`.
pub const Saved = union(enum) {
    /// The file holds the bytes.
    committed,
    /// The file holds what it held.
    not_committed: fs.Error,
    /// Nobody can say which: why the file could not be read back, or
    /// `PersistenceOutcomeUnknown` when it holds something else.
    unresolved: anyerror,

    pub fn failure(self: Saved) ?anyerror {
        return switch (self) {
            .committed => null,
            .not_committed => |err| err,
            .unresolved => |err| err,
        };
    }

    /// For an owner that reports what the write itself answered.
    pub fn check(self: Saved) fs.Error!void {
        return switch (self) {
            .committed => {},
            .not_committed => |err| err,
            .unresolved => error.OutcomeUnknown,
        };
    }
};

/// One configuration file, as Application hands it to its owner. The owner
/// uses the file through what is declared here and never looks at where it
/// is. Borrows the directory's path and the name.
pub const File = struct {
    config: Config,
    io: std.Io,
    /// Opened for each use and closed after it: a directory listed through a
    /// handle its owner keeps would refuse later flushes
    /// (docs/filesystem.md, "落盘").
    directory: []const u8,
    name: []const u8,
    files: fs.Files,
    log_sink: ?log.Sink = null,

    /// The file's bytes, or null when there is nothing to read: no file, or
    /// one that was empty or larger than `max_bytes` and is set aside now. An
    /// error leaves the file as it is, and the owner must not write it.
    pub fn load(self: File, allocator: std.mem.Allocator, max_bytes: usize) !?[]u8 {
        return self.read(allocator, max_bytes) catch |err| {
            if (!isDamage(err)) return err;
            try self.setAside(err);
            return null;
        };
    }

    /// `load` for an owner that has more to do before the file is set aside,
    /// or that must change nothing: `isDamage` says which errors mean that.
    pub fn read(self: File, allocator: std.mem.Allocator, max_bytes: usize) !?[]u8 {
        var dir = open(self.io, self.directory, false) catch |err| return if (err == error.FileNotFound) null else err;
        defer dir.close(self.io);
        const file = no_follow_file.open(dir, self.io, self.name, .{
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
        if (length > max_bytes) return error.FileTooLarge;
        const bytes = try allocator.alloc(u8, @intCast(length));
        errdefer allocator.free(bytes);
        if (try file.readPositionalAll(self.io, bytes, 0) != bytes.len) return error.ReadFailed;
        return bytes;
    }

    /// Replaces the file with `bytes`, whole or not at all, and durably.
    pub fn replace(self: File, bytes: []const u8, diagnostic: ?*fs.Diagnostic) fs.Error!void {
        var dir = open(self.io, self.directory, false) catch |err| {
            const failure: fs.Error = switch (err) {
                error.FileNotFound => error.NotFound,
                error.AccessDenied, error.PermissionDenied => error.AccessDenied,
                else => error.Failed,
            };
            if (diagnostic) |facts| facts.* = .{ .op = .replace, .step = .open, .cause = fs.causeOf(failure), .change = .unchanged };
            return failure;
        };
        defer dir.close(self.io);
        return self.files.replace(self.io, dir, self.name, fs.Prefix.parse(self.config.stem()).?, bytes, diagnostic);
    }

    /// `replace` for an owner that writes the whole file over from what it
    /// holds in memory. A write nobody can confirm is read back, and has
    /// happened when the file holds exactly `bytes`: an owner that kept its
    /// old values would undo it with the next write. Not for an owner whose
    /// next step relies on the write outlasting a power failure.
    pub fn save(self: File, allocator: std.mem.Allocator, bytes: []const u8, diagnostic: ?*fs.Diagnostic) Saved {
        self.replace(bytes, diagnostic) catch |err| {
            if (err != error.OutcomeUnknown) return .{ .not_committed = err };
            const different: Saved = .{ .unresolved = error.PersistenceOutcomeUnknown };
            // A file that is empty or longer than `bytes` holds something else.
            const read_back = self.read(allocator, bytes.len) catch |cause| return if (isDamage(cause)) different else .{ .unresolved = cause };
            const found = read_back orelse return different;
            defer allocator.free(found);
            if (!std.mem.eql(u8, found, bytes)) return different;
        };
        return .committed;
    }

    /// `replace` for an owner that only tells a write nobody can confirm from
    /// one that failed.
    pub fn commit(self: File, bytes: []const u8) !void {
        self.replace(bytes, null) catch |err| return if (err == error.OutcomeUnknown) error.PersistenceOutcomeUnknown else err;
    }

    /// Removes the file, durably. No file is no error.
    pub fn remove(self: File) !void {
        var dir = open(self.io, self.directory, false) catch |err| return if (err == error.FileNotFound) {} else err;
        defer dir.close(self.io);
        self.files.remove(self.io, dir, self.name, null) catch |err| return switch (err) {
            error.NotFound => {},
            error.OutcomeUnknown => error.PersistenceOutcomeUnknown,
            else => err,
        };
    }

    /// Sets the file aside because of `reason`, for an owner that could not
    /// decode what `load` gave it. After an error the file is damaged and
    /// must not be written over; the next start tries again. No file is no
    /// error.
    pub fn setAside(self: File, reason: anyerror) !void {
        var dir = open(self.io, self.directory, false) catch |err| return if (err == error.FileNotFound) {} else err;
        defer dir.close(self.io);
        var storage: CopyName = undefined;
        var random: [16]u8 = undefined;
        try std.Io.randomSecure(self.io, &random);
        const suffix = if (self.config.matters()) unseen_suffix else copy_suffix;
        const name = std.fmt.bufPrint(&storage, ".{s}.{s}{s}", .{ self.config.stem(), std.fmt.bytesToHex(random, .lower), suffix }) catch unreachable;
        self.files.move(self.io, dir, self.name, dir, name, .exclusive, null) catch |err| switch (err) {
            error.NotFound => return,
            else => return err,
        };
        if (self.log_sink) |sink| sink.record(.warn, .@"storage.quarantined", .{
            .store = self.config.store(),
            .kind = self.config,
            .stage = .decode,
            .reason = reason,
            .origin = log.Origin.unknown,
        });
        self.prune(dir, name);
    }

    /// Removes what interrupted writes left, before the first write of a
    /// launch: every write goes through `.<stem>.<16 hex>.tmp`.
    pub fn sweep(self: File) void {
        var dir = open(self.io, self.directory, true) catch return;
        defer dir.close(self.io);
        _ = self.files.sweep(self.io, dir, fs.Prefix.parse(self.config.stem()).?);
    }

    /// An error is no answer: the file may be there.
    pub fn exists(self: File) !bool {
        return entryExists(self.io, self.directory, self.name);
    }

    /// Whether a copy of this file was set aside beside it, told or not.
    pub fn hasCopy(self: File) !bool {
        var storage: CopyName = undefined;
        return try findCopy(self.io, self.directory, self.config, .any, &storage) != null;
    }

    /// Leaves the latest copies: a copy keeps the time its content was
    /// written. `newest` was just made. Best effort: what stays is looked at
    /// again next time.
    fn prune(self: File, dir: std.Io.Dir, newest: []const u8) void {
        const Copy = struct { name: CopyName, len: usize, written: std.Io.Timestamp };
        var listed = open(self.io, self.directory, true) catch return;
        defer listed.close(self.io);
        // Removing while listing could hide entries, so one is removed per
        // listing; there is rarely more than one too many.
        while (true) {
            var kept: [kept_copies - 1]?Copy = @splat(null);
            var excess: ?Copy = null;
            var entries = listed.iterate();
            while (entries.next(self.io) catch return) |entry| {
                if (entry.kind != .file or copyState(self.config, entry.name) == null or std.mem.eql(u8, entry.name, newest)) continue;
                const stat = listed.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch return;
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
            self.files.remove(self.io, dir, copy.name[0..copy.len], null) catch return;
        }
    }
};

/// Whether an error of `File.read` means that the file is damaged.
pub fn isDamage(err: anyerror) bool {
    return err == error.FileEmpty or err == error.FileTooLarge;
}

/// Room for the name of any set-aside copy.
pub const CopyName = [max_copy_name]u8;

/// The name of a set-aside copy of `config`'s file in `directory`, or null:
/// what the current file lists is not all the user had when there is one.
/// `unseen` looks only for one the user has not been told about.
pub fn findCopy(io: std.Io, directory: []const u8, config: Config, which: enum { any, unseen }, storage: *CopyName) !?[]const u8 {
    var dir = open(io, directory, true) catch |err| return if (err == error.FileNotFound) null else err;
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const state = copyState(config, entry.name) orelse continue;
        if (which == .unseen and state != .unseen) continue;
        @memcpy(storage[0..entry.name.len], entry.name);
        return storage[0..entry.name.len];
    }
    return null;
}

/// Whether `directory` holds `name`, whatever it is. An error is no answer.
/// Listed rather than looked up: on Windows std opens a file to look at it,
/// and tries for seconds while another program holds it.
pub fn entryExists(io: std.Io, directory: []const u8, name: []const u8) !bool {
    var dir = open(io, directory, true) catch |err| return if (err == error.FileNotFound) false else err;
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| if (std.mem.eql(u8, entry.name, name)) return true;
    return false;
}

/// The user saw that `config`'s file was set aside in `directory`. A copy
/// that cannot be renamed is shown again.
pub fn acknowledge(files: fs.Files, io: std.Io, directory: []const u8, config: Config) !void {
    var storage: CopyName = undefined;
    // Renaming while listing could show an entry twice, so one is renamed
    // per listing.
    while (try findCopy(io, directory, config, .unseen, &storage)) |name| {
        var target_storage: CopyName = undefined;
        const target = std.fmt.bufPrint(&target_storage, "{s}" ++ copy_suffix, .{name[0 .. name.len - unseen_suffix.len]}) catch unreachable;
        var dir = try open(io, directory, false);
        defer dir.close(io);
        try files.move(io, dir, name, dir, target, .exclusive, null);
    }
}

fn open(io: std.Io, directory: []const u8, iterate: bool) !std.Io.Dir {
    return std.Io.Dir.openDirAbsolute(io, directory, .{ .iterate = iterate, .follow_symlinks = false });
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

test "a write nobody can confirm is saved only when the file holds exactly its bytes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const directory: testing.Directory = try .of(tmp.dir);
    const file = directory.file(.settings);
    var interrupted: testing.Interrupted = .{ .inner = file.files, .left = 1, .unconfirmed = true };
    var unconfirmed = file;
    unconfirmed.files = interrupted.files();
    // Confirmed, written but not confirmed, and not written at all.
    try t.expectEqual(Saved.committed, unconfirmed.save(t.allocator, "first", null));
    try t.expectEqual(Saved.committed, unconfirmed.save(t.allocator, "second", null));
    try t.expectEqual(Saved{ .not_committed = error.Failed }, unconfirmed.save(t.allocator, "third", null));
    // The file holds something else, of any length, or is not there.
    const different: Saved = .{ .unresolved = error.PersistenceOutcomeUnknown };
    for ([_][]const u8{ "secon2", "sec", "second and more" }) |bytes|
        try t.expectEqual(different, testing.unwritten(file).save(t.allocator, bytes, null));
    {
        var unreadable = try testing.Unreadable.hold(tmp.dir, file.name);
        defer unreadable.release();
        const saved = testing.unwritten(file).save(t.allocator, "second", null);
        try t.expect(saved == .unresolved and saved.unresolved != error.PersistenceOutcomeUnknown);
        try t.expectError(error.OutcomeUnknown, saved.check());
    }
    // Reading back changes nothing.
    const kept = (try file.load(t.allocator, 64)).?;
    defer t.allocator.free(kept);
    try t.expectEqualStrings("second", kept);
    try file.remove();
    try t.expectEqual(different, testing.unwritten(file).save(t.allocator, "second", null));
}

/// Configuration files for the tests inside a Product module, which link no
/// engine (docs/filesystem.md, "Owner 与模块边界"): renames, writes and
/// removals as std does them, and no sweep. What the engine promises is
/// tested where it is linked.
pub const testing = if (builtin.is_test) struct {
    /// `config`'s file in the directory at the absolute path `directory`.
    pub fn file(config: Config, directory: []const u8) File {
        return .{
            .config = config,
            .io = std.testing.io,
            .directory = directory,
            .name = config.fileName(),
            .files = .{ .context = @constCast(&unused), .vtable = &vtable },
        };
    }

    /// `from`, unable to set itself aside.
    pub fn stuck(from: File) File {
        var result = from;
        result.files.vtable = &stuck_vtable;
        return result;
    }

    /// `from`, whose writes leave the file as it was and say that nobody can
    /// confirm them.
    pub fn unwritten(from: File) File {
        var result = from;
        result.files.vtable = &unwritten_vtable;
        return result;
    }

    /// The path of a test's open directory, kept here for its files.
    pub const Directory = struct {
        buffer: [std.Io.Dir.max_path_bytes]u8,
        len: usize,

        pub fn of(dir: std.Io.Dir) !Directory {
            var self: Directory = undefined;
            self.len = try dir.realPath(std.testing.io, &self.buffer);
            return self;
        }

        /// A copy of `directory`, for a fixture that outlives it.
        pub fn at(directory: []const u8) Directory {
            var self: Directory = .{ .buffer = undefined, .len = directory.len };
            @memcpy(self.buffer[0..directory.len], directory);
            return self;
        }

        pub fn path(self: *const Directory) []const u8 {
            return self.buffer[0..self.len];
        }

        pub fn file(self: *const Directory, config: Config) File {
            return testing.file(config, self.path());
        }
    };

    /// `inner` as a process that ends after `left` changes leaves the disk:
    /// nothing after them happens. With `unconfirmed`, one more change
    /// happens, and nobody can confirm it.
    pub const Interrupted = struct {
        inner: fs.Files,
        left: usize,
        unconfirmed: bool = false,
        /// Whether something was left undone.
        stopped: bool = false,

        const Turn = enum { done, unconfirmed, never };

        const interrupted_vtable: fs.Files.VTable = vtable: {
            var table: fs.Files.VTable = undefined;
            table.ensure_dir = ensureDir;
            table.open_dir = openDir;
            table.replace = @This().replace;
            table.move = @This().move;
            table.remove = @This().remove;
            table.sweep = @This().sweep;
            break :vtable table;
        };

        pub fn files(self: *Interrupted) fs.Files {
            return .{ .context = self, .vtable = &interrupted_vtable };
        }

        fn turn(self: *Interrupted) Turn {
            if (self.stopped) return .never;
            if (self.left != 0) {
                self.left -= 1;
                return .done;
            }
            self.stopped = true;
            return if (self.unconfirmed) .unconfirmed else .never;
        }

        fn of(context: *anyopaque) *Interrupted {
            return @ptrCast(@alignCast(context));
        }

        fn ensureDir(context: *anyopaque, io: std.Io, parent: std.Io.Dir, name: []const u8, diagnostic: ?*fs.Diagnostic) fs.Error!std.Io.Dir {
            const self = of(context);
            const now = self.turn();
            if (now == .never) return error.Failed;
            const made = try self.inner.ensureDir(io, parent, name, diagnostic);
            if (now == .done) return made;
            made.close(io);
            return error.OutcomeUnknown;
        }

        fn openDir(context: *anyopaque, io: std.Io, parent: std.Io.Dir, name: []const u8, options: fs.OpenDirOptions, diagnostic: ?*fs.Diagnostic) fs.Error!std.Io.Dir {
            return of(context).inner.openDir(io, parent, name, options, diagnostic);
        }

        fn replace(context: *anyopaque, io: std.Io, dir: std.Io.Dir, name: []const u8, prefix: fs.Prefix, bytes: []const u8, diagnostic: ?*fs.Diagnostic) fs.Error!void {
            const self = of(context);
            const now = self.turn();
            if (now == .never) return error.Failed;
            try self.inner.replace(io, dir, name, prefix, bytes, diagnostic);
            if (now == .unconfirmed) return error.OutcomeUnknown;
        }

        fn move(context: *anyopaque, io: std.Io, from_dir: std.Io.Dir, from: []const u8, to_dir: std.Io.Dir, to: []const u8, mode: fs.Mode, diagnostic: ?*fs.Diagnostic) fs.Error!void {
            const self = of(context);
            const now = self.turn();
            if (now == .never) return error.Failed;
            try self.inner.move(io, from_dir, from, to_dir, to, mode, diagnostic);
            if (now == .unconfirmed) return error.OutcomeUnknown;
        }

        fn remove(context: *anyopaque, io: std.Io, dir: std.Io.Dir, name: []const u8, diagnostic: ?*fs.Diagnostic) fs.Error!void {
            const self = of(context);
            const now = self.turn();
            if (now == .never) return error.Failed;
            try self.inner.remove(io, dir, name, diagnostic);
            if (now == .unconfirmed) return error.OutcomeUnknown;
        }

        fn sweep(context: *anyopaque, io: std.Io, dir: std.Io.Dir, prefix: fs.Prefix) fs.Sweep {
            // Not a step of its own: nothing depends on what it removes.
            const self = of(context);
            return if (self.stopped) .{} else self.inner.sweep(io, dir, prefix);
        }
    };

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
        table.replace = replace;
        table.move = move;
        table.remove = remove;
        table.sweep = sweep;
        break :vtable table;
    };
    const stuck_vtable: fs.Files.VTable = vtable: {
        var table = vtable;
        table.move = refuseMove;
        break :vtable table;
    };
    const unwritten_vtable: fs.Files.VTable = vtable: {
        var table = vtable;
        table.replace = leaveUnwritten;
        break :vtable table;
    };

    fn failure(err: anyerror) fs.Error {
        return switch (err) {
            error.FileNotFound => error.NotFound,
            error.AccessDenied, error.PermissionDenied => error.AccessDenied,
            error.NoSpaceLeft => error.NoSpace,
            else => error.Failed,
        };
    }

    fn replace(_: *anyopaque, io: std.Io, dir: std.Io.Dir, name: []const u8, prefix: fs.Prefix, bytes: []const u8, _: ?*fs.Diagnostic) fs.Error!void {
        const temporary = fs.tempName(prefix, @splat(0));
        dir.writeFile(io, .{ .sub_path = temporary.slice(), .data = bytes }) catch |err| return failure(err);
        dir.rename(temporary.slice(), dir, name, io) catch |err| return failure(err);
    }

    fn leaveUnwritten(_: *anyopaque, _: std.Io, _: std.Io.Dir, _: []const u8, _: fs.Prefix, _: []const u8, diagnostic: ?*fs.Diagnostic) fs.Error!void {
        if (diagnostic) |facts| facts.* = .{ .op = .replace, .step = .sync_parent, .cause = .outcome_unknown, .change = .unknown };
        return error.OutcomeUnknown;
    }

    fn move(_: *anyopaque, io: std.Io, from_dir: std.Io.Dir, from: []const u8, to_dir: std.Io.Dir, to: []const u8, _: fs.Mode, _: ?*fs.Diagnostic) fs.Error!void {
        from_dir.rename(from, to_dir, to, io) catch |err| return failure(err);
    }

    fn refuseMove(_: *anyopaque, _: std.Io, _: std.Io.Dir, _: []const u8, _: std.Io.Dir, _: []const u8, _: fs.Mode, _: ?*fs.Diagnostic) fs.Error!void {
        return error.AccessDenied;
    }

    fn sweep(_: *anyopaque, _: std.Io, _: std.Io.Dir, _: fs.Prefix) fs.Sweep {
        return .{};
    }

    fn remove(_: *anyopaque, io: std.Io, dir: std.Io.Dir, name: []const u8, _: ?*fs.Diagnostic) fs.Error!void {
        dir.deleteFile(io, name) catch |err| return failure(err);
    }
} else struct {};
