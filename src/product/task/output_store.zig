//! What each Run left in the files it delivered: `<data>/outputs/<task>/<sha256>`,
//! one file per content and Task (docs/product-architecture.md, 成果版本).
//!
//! History says which content a Run left; this store only holds the bytes. A
//! content with no copy here is an ordinary outcome that `find` explains, so
//! nothing in this store can stop a Task from opening.

const std = @import("std");
const fs = @import("metawork_fs_contract");
const log = @import("metawork_log_contract");

const prefix = fs.Prefix.init("outputs");
/// Beside where a copy was: it was kept, and removed to stay in the limit.
const cleared_suffix = ".cleared";
const digest_name_bytes = 2 * 32;

/// A larger file is delivered as ever, and has no copy.
pub const max_copy_bytes: u64 = 100 * 1024 * 1024;
/// What one Task's copies may hold together.
pub const max_task_bytes: u64 = 1024 * 1024 * 1024;

pub const Content = struct { size_bytes: u64, sha256: [32]u8 };

pub const Reference = struct { task_id: u64, sha256: [32]u8 };
pub const References = std.AutoHashMapUnmanaged(Reference, void);

/// Writes the file at `path` into a new empty file, and says what it wrote.
/// The store makes it durable.
pub const Source = struct {
    context: *anyopaque,
    path: []const u8,
    copy_fn: *const fn (*anyopaque, []const u8, *const std.atomic.Value(bool), std.Io.File) anyerror!Content,
};

/// Whether a content can be shown, and why not.
pub const Found = enum { kept, too_large, cleared, not_kept };

pub const max_relative_path_bytes = 20 + 1 + digest_name_bytes;

/// A copy's path in the store directory, with `/`.
pub fn relativePath(buffer: *[max_relative_path_bytes]u8, task_id: u64, content: Content) []const u8 {
    return std.fmt.bufPrint(buffer, "{d}/{s}", .{ task_id, std.fmt.bytesToHex(content.sha256, .lower) }) catch unreachable;
}

pub const Store = struct {
    io: std.Io,
    files: fs.Files,
    root: std.Io.Dir,
    /// The directory's absolute path, for whoever reads a copy.
    directory: []const u8,
    max_task_bytes: u64 = max_task_bytes,
    log_sink: ?log.Sink = null,
    /// Set once, when the process ends: nobody waits for a copy then.
    stopping: std.atomic.Value(bool) = .init(false),

    /// Takes over `root`, `directory` opened to iterate. The path outlives
    /// the store.
    pub fn init(io: std.Io, files: fs.Files, directory: []const u8, root: std.Io.Dir) Store {
        return .{ .io = io, .files = files, .root = root, .directory = directory };
    }

    pub fn deinit(self: *Store) void {
        self.root.close(self.io);
        self.* = undefined;
    }

    pub fn stop(self: *Store) void {
        self.stopping.store(true, .release);
    }

    /// Copies `content` unless the Task has it already. What the source wrote
    /// must be `content`, or nothing is kept. Worker threads only: it reads
    /// and writes the whole file.
    pub fn keep(self: *Store, task_id: u64, content: Content, source: Source) void {
        self.copy(task_id, content, source) catch |err| {
            if (self.stopping.load(.acquire)) return;
            if (self.log_sink) |sink| sink.record(.warn, .@"output.copy_failed", .{
                .task_id = task_id,
                .@"error" = err,
                .origin = log.storageFailureOrigin(err),
            });
        };
    }

    fn copy(self: *Store, task_id: u64, content: Content, source: Source) !void {
        if (content.size_bytes > max_copy_bytes or self.stopping.load(.acquire)) return;
        var task_name: [20]u8 = undefined;
        const dir = try self.files.ensureDir(self.io, self.root, taskName(&task_name, task_id), null);
        defer dir.close(self.io);
        const name = std.fmt.bytesToHex(content.sha256, .lower);
        if (self.isFile(dir, &name)) return;
        var staged = try self.files.stage(self.io, dir, prefix, null);
        const written = source.copy_fn(source.context, source.path, &self.stopping, staged.file) catch |err| {
            self.files.discard(self.io, &staged);
            return err;
        };
        if (!std.meta.eql(written, content)) {
            self.files.discard(self.io, &staged);
            return error.ContentChanged;
        }
        self.files.commit(self.io, &staged, &name, .exclusive, null) catch |err| switch (err) {
            error.AlreadyExists => {},
            else => return err,
        };
    }

    /// Reads names only.
    pub fn find(self: *Store, task_id: u64, content: ?Content) Found {
        const copies = self.open(task_id);
        defer copies.close();
        return copies.find(content);
    }

    /// One Task's copies, for whoever asks about many of them.
    pub const Copies = struct {
        store: *Store,
        dir: ?std.Io.Dir,

        pub fn close(self: Copies) void {
            if (self.dir) |dir| dir.close(self.store.io);
        }

        pub fn find(self: Copies, content: ?Content) Found {
            const wanted = content orelse return .not_kept;
            if (wanted.size_bytes > max_copy_bytes) return .too_large;
            const dir = self.dir orelse return .not_kept;
            const name = std.fmt.bytesToHex(wanted.sha256, .lower);
            if (self.store.isFile(dir, &name)) return .kept;
            return if (self.store.isFile(dir, &name ++ cleared_suffix)) .cleared else .not_kept;
        }
    };

    pub fn open(self: *Store, task_id: u64) Copies {
        return .{ .store = self, .dir = self.openTask(task_id, false) };
    }

    /// Whether a Task's copies hold more than they may, for `trim`.
    pub fn overLimit(self: *Store, task_id: u64) bool {
        const dir = self.openTask(task_id, true) orelse return false;
        defer dir.close(self.io);
        return self.copiedBytes(dir) > self.max_task_bytes;
    }

    /// Brings a Task's copies back within the limit, removing `oldest` in
    /// order. A content the caller leaves out is never removed.
    pub fn trim(self: *Store, task_id: u64, oldest: []const [32]u8) void {
        const dir = self.openTask(task_id, true) orelse return;
        defer dir.close(self.io);
        var total = self.copiedBytes(dir);
        for (oldest) |sha256| {
            if (total <= self.max_task_bytes) return;
            const name = std.fmt.bytesToHex(sha256, .lower);
            const stat = dir.statFile(self.io, &name, .{ .follow_symlinks = false }) catch continue;
            // The mark first: a copy still there outranks it.
            self.files.create(self.io, dir, &name ++ cleared_suffix, prefix, "", null) catch |err| switch (err) {
                error.AlreadyExists => {},
                else => return,
            };
            self.files.remove(self.io, dir, &name, null) catch return;
            total -|= stat.size;
        }
    }

    pub fn deleteTask(self: *Store, task_id: u64) void {
        var name: [20]u8 = undefined;
        self.root.deleteTree(self.io, taskName(&name, task_id)) catch {};
    }

    /// The highest Task number that names an entry here, or 0: a later Task
    /// with that number would share its directory.
    pub fn highestTaskNumber(self: *Store) !u64 {
        var entries = self.root.iterate();
        var highest: u64 = 0;
        while (try entries.next(self.io)) |entry| highest = @max(highest, parseTask(entry.name) orelse continue);
        return highest;
    }

    /// Deletes what no reference names, in the directories numbered from
    /// `owned_floor` up: lower ones belong to an earlier history. The caller
    /// has read every Task. Names this store does not make stay.
    pub fn cleanupOrphans(self: *Store, allocator: std.mem.Allocator, referenced: *const References, owned_floor: u64) !void {
        var tasks: std.ArrayList(u64) = .empty;
        defer tasks.deinit(allocator);
        var entries = self.root.iterate();
        while (try entries.next(self.io)) |entry| {
            const task_id = parseTask(entry.name) orelse continue;
            if (entry.kind == .directory and task_id >= owned_floor) try tasks.append(allocator, task_id);
        }
        for (tasks.items) |task_id| try self.cleanupTask(allocator, referenced, task_id);
    }

    fn cleanupTask(self: *Store, allocator: std.mem.Allocator, referenced: *const References, task_id: u64) !void {
        var orphans: std.ArrayList(Name) = .empty;
        defer orphans.deinit(allocator);
        var remaining: usize = 0;
        {
            const dir = self.openTask(task_id, true) orelse return;
            defer dir.close(self.io);
            _ = self.files.sweep(self.io, dir, prefix);
            var entries = dir.iterate();
            while (try entries.next(self.io)) |entry| {
                const name = parseName(entry.name);
                if (entry.kind != .file or name == null or referenced.contains(.{ .task_id = task_id, .sha256 = name.?.sha256 })) {
                    remaining += 1;
                } else try orphans.append(allocator, name.?);
            }
            for (orphans.items) |orphan| {
                const name = std.fmt.bytesToHex(orphan.sha256, .lower);
                try self.files.remove(self.io, dir, if (orphan.cleared) &name ++ cleared_suffix else &name, null);
            }
        }
        if (remaining != 0) return;
        var name: [20]u8 = undefined;
        self.root.deleteDir(self.io, taskName(&name, task_id)) catch {};
    }

    fn openTask(self: *Store, task_id: u64, iterate: bool) ?std.Io.Dir {
        var name: [20]u8 = undefined;
        return self.files.openDir(self.io, self.root, taskName(&name, task_id), .{ .iterate = iterate }, null) catch null;
    }

    fn copiedBytes(self: *Store, dir: std.Io.Dir) u64 {
        var total: u64 = 0;
        var entries = dir.iterate();
        while (entries.next(self.io) catch return total) |entry| {
            const name = parseName(entry.name) orelse continue;
            if (entry.kind != .file or name.cleared) continue;
            total +|= (dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch continue).size;
        }
        return total;
    }

    fn isFile(self: *Store, dir: std.Io.Dir, name: []const u8) bool {
        const stat = dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch return false;
        return stat.kind == .file;
    }
};

const Name = struct { sha256: [32]u8, cleared: bool };

fn parseName(name: []const u8) ?Name {
    const cleared = std.mem.endsWith(u8, name, cleared_suffix);
    const hex = if (cleared) name[0 .. name.len - cleared_suffix.len] else name;
    if (hex.len != digest_name_bytes) return null;
    var parsed: Name = .{ .sha256 = undefined, .cleared = cleared };
    _ = std.fmt.hexToBytes(&parsed.sha256, hex) catch return null;
    return if (std.mem.eql(u8, &std.fmt.bytesToHex(parsed.sha256, .lower), hex)) parsed else null;
}

fn taskName(buffer: *[20]u8, task_id: u64) []const u8 {
    std.debug.assert(task_id != 0);
    return std.fmt.bufPrint(buffer, "{d}", .{task_id}) catch unreachable;
}

fn parseTask(name: []const u8) ?u64 {
    const task_id = std.fmt.parseInt(u64, name, 10) catch return null;
    if (task_id == 0) return null;
    var buffer: [20]u8 = undefined;
    return if (std.mem.eql(u8, taskName(&buffer, task_id), name)) task_id else null;
}
