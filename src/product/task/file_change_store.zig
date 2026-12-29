//! Product Task immutable, credential-redacted unified-diff store.
//!
//! Application owns the store lifetime and writer lock. Product history owns
//! only logical identities; physical paths never cross the Product boundary.

const std = @import("std");
const no_follow_file = @import("no_follow_file");
const builtin = @import("builtin");

pub const digest_bytes = std.crypto.hash.sha2.Sha256.digest_length;
const lock_file_name = ".file-change-store.lock";

pub const Error = error{
    DirectoryUnavailable,
    WriterAlreadyActive,
    InvalidIdentity,
    ResourceLimit,
    WriteFailed,
    PersistenceOutcomeUnknown,
    BlobMissing,
    BlobMismatch,
    UnsupportedContent,
} || std.mem.Allocator.Error;

pub const Identity = struct {
    task_id: u64,
    run_generation: u64,
    change_order: u64,
    digest: [digest_bytes]u8,
    byte_size: u64,
};

pub const FileStore = struct {
    io: std.Io,
    root: std.Io.Dir,
    lock_file: std.Io.File,

    pub fn init(io: std.Io, absolute_directory: []const u8) Error!FileStore {
        if (!std.fs.path.isAbsolute(absolute_directory))
            return error.DirectoryUnavailable;
        const root = std.Io.Dir.cwd().createDirPathOpen(
            io,
            absolute_directory,
            .{
                .open_options = .{ .follow_symlinks = false },
                .permissions = directoryPermissions(),
            },
        ) catch return error.DirectoryUnavailable;
        errdefer root.close(io);
        const lock_file = openOrCreateLock(io, root) catch |err| switch (err) {
            error.WouldBlock => return error.WriterAlreadyActive,
            else => return error.DirectoryUnavailable,
        };
        return .{ .io = io, .root = root, .lock_file = lock_file };
    }

    pub fn deinit(self: *FileStore) void {
        self.lock_file.close(self.io);
        self.root.close(self.io);
        self.* = undefined;
    }

    pub fn put(
        self: *FileStore,
        task_id: u64,
        run_generation: u64,
        change_order: u64,
        content: []const u8,
        max_bytes: usize,
    ) Error!Identity {
        if (task_id == 0 or run_generation == 0 or change_order == 0 or
            content.len == 0 or content.len > max_bytes or
            !std.unicode.utf8ValidateSlice(content))
            return error.InvalidIdentity;
        var digest: [digest_bytes]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
        const identity: Identity = .{
            .task_id = task_id,
            .run_generation = run_generation,
            .change_order = change_order,
            .digest = digest,
            .byte_size = content.len,
        };
        var task_name_storage: [32]u8 = undefined;
        const task_name = try taskDirectoryName(task_id, &task_name_storage);
        var task_dir = self.root.createDirPathOpen(
            self.io,
            task_name,
            .{
                .open_options = .{ .follow_symlinks = false },
                .permissions = directoryPermissions(),
            },
        ) catch return error.DirectoryUnavailable;
        defer task_dir.close(self.io);
        if (!syncDirectory(self.io, self.root, null))
            return error.PersistenceOutcomeUnknown;
        var blob_name_storage: [160]u8 = undefined;
        const blob_name = try blobName(identity, &blob_name_storage);
        if (task_dir.openFile(self.io, blob_name, .{
            .follow_symlinks = false,
            .resolve_beneath = true,
        })) |existing| {
            existing.close(self.io);
            try self.verify(identity, max_bytes);
            return identity;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return error.WriteFailed,
        }
        var random: [8]u8 = undefined;
        std.Io.randomSecure(self.io, &random) catch return error.WriteFailed;
        const random_hex = std.fmt.bytesToHex(random, .lower);
        var temp_name_storage: [64]u8 = undefined;
        const temp_name = std.fmt.bufPrint(
            &temp_name_storage,
            ".file-change.{s}.tmp",
            .{random_hex},
        ) catch return error.WriteFailed;
        const file = task_dir.createFile(self.io, temp_name, .{
            .exclusive = true,
            .permissions = privateFilePermissions(),
            .resolve_beneath = true,
        }) catch return error.WriteFailed;
        var open = true;
        var temporary = true;
        defer {
            if (open) file.close(self.io);
            if (temporary) task_dir.deleteFile(self.io, temp_name) catch {};
        }
        file.writeStreamingAll(self.io, content) catch return error.WriteFailed;
        file.sync(self.io) catch return error.WriteFailed;
        file.close(self.io);
        open = false;
        task_dir.rename(temp_name, task_dir, blob_name, self.io) catch
            return error.WriteFailed;
        temporary = false;
        if (!syncDirectory(self.io, task_dir, blob_name))
            return error.PersistenceOutcomeUnknown;
        return identity;
    }

    pub fn readAlloc(
        self: *FileStore,
        allocator: std.mem.Allocator,
        identity: Identity,
        max_bytes: usize,
    ) Error![]u8 {
        try validateIdentity(identity, max_bytes);
        var task_name_storage: [32]u8 = undefined;
        const task_name = try taskDirectoryName(identity.task_id, &task_name_storage);
        var task_dir = self.root.openDir(self.io, task_name, .{
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.BlobMissing,
            else => return error.DirectoryUnavailable,
        };
        defer task_dir.close(self.io);
        var name_storage: [160]u8 = undefined;
        const name = try blobName(identity, &name_storage);
        const file = no_follow_file.open(task_dir, self.io, name, .{
            .follow_symlinks = false,
            .resolve_beneath = true,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.BlobMissing,
            else => return error.WriteFailed,
        };
        defer file.close(self.io);
        const length = file.length(self.io) catch return error.WriteFailed;
        if (length != identity.byte_size) return error.BlobMismatch;
        const bytes = try allocator.alloc(u8, @intCast(length));
        errdefer allocator.free(bytes);
        if ((file.readPositionalAll(self.io, bytes, 0) catch return error.WriteFailed) != length)
            return error.WriteFailed;
        var digest: [digest_bytes]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        if (!std.mem.eql(u8, &digest, &identity.digest)) return error.BlobMismatch;
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.UnsupportedContent;
        return bytes;
    }

    pub fn verify(self: *FileStore, identity: Identity, max_bytes: usize) Error!void {
        const bytes = try self.readAlloc(std.heap.page_allocator, identity, max_bytes);
        defer std.heap.page_allocator.free(bytes);
    }

    pub fn delete(self: *FileStore, identity: Identity, max_bytes: usize) void {
        validateIdentity(identity, max_bytes) catch return;
        var task_storage: [32]u8 = undefined;
        const task_name = taskDirectoryName(identity.task_id, &task_storage) catch return;
        var task_dir = self.root.openDir(self.io, task_name, .{
            .follow_symlinks = false,
        }) catch return;
        defer task_dir.close(self.io);
        var name_storage: [160]u8 = undefined;
        const name = blobName(identity, &name_storage) catch return;
        task_dir.deleteFile(self.io, name) catch return;
        _ = syncDirectory(self.io, task_dir, null);
    }

    pub fn deleteTask(self: *FileStore, task_id: u64) void {
        var storage: [32]u8 = undefined;
        const name = taskDirectoryName(task_id, &storage) catch return;
        self.root.deleteTree(self.io, name) catch return;
        _ = syncDirectory(self.io, self.root, null);
    }

    /// The highest Task number that names an entry of this store, or 0.
    /// Any entry counts, whatever it is: a later Task with that number would
    /// share its path.
    pub fn highestTaskNumber(self: *FileStore) Error!u64 {
        var root_iterable = self.root.openDir(self.io, ".", .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch return error.DirectoryUnavailable;
        defer root_iterable.close(self.io);
        var iterator = root_iterable.iterate();
        var highest: u64 = 0;
        while (iterator.next(self.io) catch return error.DirectoryUnavailable) |entry| {
            const task_id = parseTaskDirectory(entry.name) orelse continue;
            highest = @max(highest, task_id);
        }
        return highest;
    }

    /// Deletes what no reference names, only in directories numbered from
    /// `owned_floor` up: lower ones belong to an earlier history. The
    /// directories of `held_tasks` are referenced whole: their history
    /// holds those Tasks without knowing which blobs they use. It goes by
    /// names and opens no blob, because the window waits for it and there may
    /// be thousands. A directory it cannot clean stays for the next start
    /// without holding up the others.
    pub fn cleanupOrphans(
        self: *FileStore,
        allocator: std.mem.Allocator,
        referenced: []const Identity,
        owned_floor: u64,
        held_tasks: []const u64,
    ) Error!void {
        var kept: Kept = .empty;
        defer kept.deinit(allocator);
        try kept.ensureTotalCapacity(allocator, std.math.cast(u32, referenced.len) orelse return error.ResourceLimit);
        for (referenced) |identity| kept.putAssumeCapacity(.of(identity), {});
        var task_ids: std.ArrayList(u64) = .empty;
        defer task_ids.deinit(allocator);
        {
            var root_iterable = self.root.openDir(self.io, ".", .{
                .iterate = true,
                .follow_symlinks = false,
            }) catch return error.DirectoryUnavailable;
            defer root_iterable.close(self.io);
            var iterator = root_iterable.iterate();
            while (iterator.next(self.io) catch return error.DirectoryUnavailable) |entry| {
                if (entry.kind != .directory) continue;
                const task_id = parseTaskDirectory(entry.name) orelse continue;
                if (task_id < owned_floor or std.mem.indexOfScalar(u64, held_tasks, task_id) != null) continue;
                try task_ids.append(allocator, task_id);
            }
        }
        for (task_ids.items) |task_id| {
            self.cleanupTaskOrphans(allocator, task_id, &kept) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                continue;
            };
            self.deleteTaskDirectoryIfEmpty(task_id) catch {};
        }
    }

    fn cleanupTaskOrphans(self: *FileStore, allocator: std.mem.Allocator, task_id: u64, kept: *const Kept) Error!void {
        var task_name_storage: [32]u8 = undefined;
        const task_name = try taskDirectoryName(task_id, &task_name_storage);
        // Listed before anything is deleted: an iterator may not see the rest
        // of a directory that changes under it.
        var orphans: std.ArrayList(BlobName) = .empty;
        defer orphans.deinit(allocator);
        {
            var listed = self.root.openDir(self.io, task_name, .{ .iterate = true, .follow_symlinks = false }) catch return error.DirectoryUnavailable;
            defer listed.close(self.io);
            var iterator = listed.iterate();
            while (iterator.next(self.io) catch return error.DirectoryUnavailable) |entry| {
                if (entry.kind != .file) continue;
                const name = BlobName.parse(task_id, entry.name) orelse continue;
                if (name.blob) |blob| if (kept.contains(blob)) continue;
                try orphans.append(allocator, name);
            }
        }
        if (orphans.items.len == 0) return;
        var task_dir = self.root.openDir(self.io, task_name, .{ .follow_symlinks = false }) catch return error.DirectoryUnavailable;
        defer task_dir.close(self.io);
        for (orphans.items) |*orphan| task_dir.deleteFile(self.io, orphan.slice()) catch return error.WriteFailed;
        _ = syncDirectory(self.io, task_dir, null);
    }

    fn deleteTaskDirectoryIfEmpty(self: *FileStore, task_id: u64) Error!void {
        var task_name_storage: [32]u8 = undefined;
        const task_name = try taskDirectoryName(task_id, &task_name_storage);
        var task_dir = self.root.openDir(self.io, task_name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch return error.DirectoryUnavailable;
        var iterator = task_dir.iterate();
        const empty = (iterator.next(self.io) catch {
            task_dir.close(self.io);
            return error.DirectoryUnavailable;
        }) == null;
        task_dir.close(self.io);
        if (!empty) return;
        self.root.deleteDir(self.io, task_name) catch return error.WriteFailed;
        if (!syncDirectory(self.io, self.root, null))
            return error.PersistenceOutcomeUnknown;
    }
};

/// What a blob's place says of it, without its size: one whose content or
/// size is wrong still belongs to the change that names it.
const BlobKey = struct {
    task_id: u64,
    run_generation: u64,
    change_order: u64,
    digest: [digest_bytes]u8,

    fn of(identity: Identity) BlobKey {
        return .{
            .task_id = identity.task_id,
            .run_generation = identity.run_generation,
            .change_order = identity.change_order,
            .digest = identity.digest,
        };
    }
};

const Kept = std.AutoHashMapUnmanaged(BlobKey, void);

/// The name of a file this store wrote: a blob, or a write that was
/// interrupted.
const BlobName = struct {
    bytes: [160]u8 = undefined,
    len: usize,
    /// Null for an interrupted write, which nothing references.
    blob: ?BlobKey,

    fn slice(self: *const BlobName) []const u8 {
        return self.bytes[0..self.len];
    }

    /// Null for a name this store does not give.
    fn parse(task_id: u64, name: []const u8) ?BlobName {
        if (name.len > 160) return null;
        var parsed: BlobName = .{ .len = name.len, .blob = null };
        @memcpy(parsed.bytes[0..name.len], name);
        const temporary = ".file-change.";
        if (std.mem.startsWith(u8, name, temporary) and std.mem.endsWith(u8, name, ".tmp") and
            name.len == temporary.len + 16 + ".tmp".len and
            isLowerHex(name[temporary.len .. name.len - ".tmp".len])) return parsed;
        if (!std.mem.endsWith(u8, name, ".diff")) return null;
        var parts = std.mem.splitScalar(u8, name[0 .. name.len - ".diff".len], '-');
        const run_generation = std.fmt.parseInt(u64, parts.next() orelse return null, 10) catch return null;
        const change_order = std.fmt.parseInt(u64, parts.next() orelse return null, 10) catch return null;
        const hex = parts.next() orelse return null;
        if (parts.next() != null or hex.len != digest_bytes * 2 or run_generation == 0 or change_order == 0) return null;
        var digest: [digest_bytes]u8 = undefined;
        _ = std.fmt.hexToBytes(&digest, hex) catch return null;
        const blob: BlobKey = .{ .task_id = task_id, .run_generation = run_generation, .change_order = change_order, .digest = digest };
        var canonical_storage: [160]u8 = undefined;
        const canonical = blobName(blob, &canonical_storage) catch return null;
        if (!std.mem.eql(u8, canonical, name)) return null;
        parsed.blob = blob;
        return parsed;
    }
};

fn validateIdentity(identity: Identity, max_bytes: usize) Error!void {
    if (identity.task_id == 0 or identity.run_generation == 0 or
        identity.change_order == 0 or identity.byte_size == 0 or
        identity.byte_size > max_bytes)
        return error.InvalidIdentity;
}

fn taskDirectoryName(task_id: u64, storage: []u8) Error![]const u8 {
    if (task_id == 0) return error.InvalidIdentity;
    return std.fmt.bufPrint(storage, "{d}", .{task_id}) catch
        error.InvalidIdentity;
}

fn parseTaskDirectory(name: []const u8) ?u64 {
    const task_id = std.fmt.parseInt(u64, name, 10) catch return null;
    if (task_id == 0) return null;
    var canonical_storage: [32]u8 = undefined;
    const canonical = taskDirectoryName(task_id, &canonical_storage) catch return null;
    return if (std.mem.eql(u8, canonical, name)) task_id else null;
}

/// `identity` is an `Identity` or a `BlobKey`.
fn blobName(identity: anytype, storage: []u8) Error![]const u8 {
    const digest = std.fmt.bytesToHex(identity.digest, .lower);
    return std.fmt.bufPrint(storage, "{d}-{d}-{s}.diff", .{
        identity.run_generation,
        identity.change_order,
        digest,
    }) catch error.InvalidIdentity;
}

fn isLowerHex(value: []const u8) bool {
    for (value) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f'))
        return false;
    return true;
}

fn openOrCreateLock(io: std.Io, dir: std.Io.Dir) !std.Io.File {
    const existing = dir.openFile(io, lock_file_name, .{
        .mode = .read_write,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (existing) |file| return file;
    return dir.createFile(io, lock_file_name, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = privateFilePermissions(),
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.PathAlreadyExists => return dir.openFile(io, lock_file_name, .{
            .mode = .read_write,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .follow_symlinks = false,
            .resolve_beneath = true,
        }),
        else => return err,
    };
}

fn syncDirectory(io: std.Io, dir: std.Io.Dir, target_name: ?[]const u8) bool {
    if (builtin.os.tag == .windows) {
        const name = target_name orelse return true;
        const file = dir.openFile(io, name, .{
            .mode = .read_write,
            .allow_directory = false,
            .follow_symlinks = false,
            .resolve_beneath = true,
        }) catch return false;
        defer file.close(io);
        file.sync(io) catch return false;
        return true;
    }
    const directory_file: std.Io.File = .{
        .handle = dir.handle,
        .flags = .{ .nonblocking = false },
    };
    directory_file.sync(io) catch return false;
    return true;
}

fn directoryPermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
}

fn privateFilePermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
}

test "file change store writes immutable verified diffs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var store = try FileStore.init(std.testing.io, root_storage[0..root_len]);
    defer store.deinit();
    try std.testing.expectError(
        error.WriterAlreadyActive,
        FileStore.init(std.testing.io, root_storage[0..root_len]),
    );
    const identity = try store.put(7, 2, 3, "@@ -1 +1 @@\n-old\n+new\n", 1024);
    const restored = try store.readAlloc(std.testing.allocator, identity, 1024);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings("@@ -1 +1 @@\n-old\n+new\n", restored);
    store.delete(identity, 1024);
    try std.testing.expectError(
        error.BlobMissing,
        store.readAlloc(std.testing.allocator, identity, 1024),
    );
}

test "file change store cleans only unreferenced blobs and empty task directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    var store = try FileStore.init(std.testing.io, root_storage[0..root_len]);
    defer store.deinit();

    const retained = try store.put(7, 2, 3, "retained", 1024);
    const orphan = try store.put(7, 2, 4, "orphan", 1024);
    const other_task = try store.put(8, 1, 1, "other", 1024);
    try store.root.writeFile(std.testing.io, .{
        .sub_path = "foreign-root.txt",
        .data = "leave me",
    });
    var foreign_dir = try store.root.createDirPathOpen(
        std.testing.io,
        "foreign-directory",
        .{},
    );
    foreign_dir.close(std.testing.io);
    var task_dir = try store.root.openDir(std.testing.io, "7", .{});
    try task_dir.writeFile(std.testing.io, .{
        .sub_path = "foreign-artifact.txt",
        .data = "leave me too",
    });
    // Names decide, not sizes: a damaged blob that is referenced stays, and an
    // unreferenced one goes however large it is.
    const damaged = try store.put(7, 3, 1, "damaged", 1024);
    var name_storage: [2][160]u8 = undefined;
    const damaged_name = try blobName(damaged, &name_storage[0]);
    var empty = damaged;
    empty.change_order = 2;
    const empty_name = try blobName(empty, &name_storage[1]);
    try task_dir.writeFile(std.testing.io, .{ .sub_path = damaged_name, .data = "cut" });
    try task_dir.writeFile(std.testing.io, .{ .sub_path = empty_name, .data = "" });
    const interrupted = ".file-change.0123456789abcdef.tmp";
    try task_dir.writeFile(std.testing.io, .{ .sub_path = interrupted, .data = "half" });
    task_dir.close(std.testing.io);
    try store.cleanupOrphans(std.testing.allocator, &.{ retained, damaged }, 1, &.{});
    try std.testing.expectError(error.BlobMismatch, store.verify(damaged, 1024));
    try std.testing.expectError(error.BlobMissing, store.verify(empty, 1024));

    const restored = try store.readAlloc(std.testing.allocator, retained, 1024);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings("retained", restored);
    try std.testing.expectError(
        error.BlobMissing,
        store.readAlloc(std.testing.allocator, orphan, 1024),
    );
    try std.testing.expectError(
        error.BlobMissing,
        store.readAlloc(std.testing.allocator, other_task, 1024),
    );
    var foreign_root = try store.root.openFile(
        std.testing.io,
        "foreign-root.txt",
        .{ .follow_symlinks = false },
    );
    foreign_root.close(std.testing.io);
    var foreign_artifact_dir = try store.root.openDir(std.testing.io, "7", .{});
    var foreign_artifact = try foreign_artifact_dir.openFile(
        std.testing.io,
        "foreign-artifact.txt",
        .{ .follow_symlinks = false },
    );
    foreign_artifact.close(std.testing.io);
    try std.testing.expectError(error.FileNotFound, foreign_artifact_dir.statFile(std.testing.io, interrupted, .{}));
    foreign_artifact_dir.close(std.testing.io);
}

test "file change store reports the highest Task number and cleans only owned, unheld directories" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_storage);
    var store = try FileStore.init(io, root_storage[0..root_len]);
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 0), try store.highestTaskNumber());

    const below = try store.put(3, 1, 1, "below the floor", 1024);
    const owned = try store.put(8, 1, 1, "owned orphan", 1024);
    const held = try store.put(10, 1, 1, "held by the history", 1024);
    for ([_][]const u8{ "007", "abc", "+9", "18446744073709551616" }) |name|
        (try store.root.createDirPathOpen(io, name, .{})).close(io);
    try store.root.writeFile(io, .{ .sub_path = "12", .data = "not a directory" });
    try std.testing.expectEqual(@as(u64, 12), try store.highestTaskNumber());

    try store.cleanupOrphans(std.testing.allocator, &.{}, 5, &.{10});
    try store.verify(below, 1024);
    try std.testing.expectError(error.BlobMissing, store.verify(owned, 1024));
    try store.verify(held, 1024);
}
