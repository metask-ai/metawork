//! Product Task immutable checkpoint blob store.
//!
//! Application owns this value's process lifetime so the exclusive writer
//! lock spans restore through shutdown. AgentCore bytes enter only through a
//! bounded streaming Writer; descriptors never contain physical paths.

const std = @import("std");
const no_follow_file = @import("no_follow_file");
const builtin = @import("builtin");

pub const digest_bytes = 32;
const lock_file_name = ".checkpoint-store.lock";

pub const Health = enum(u8) {
    ready,
    unavailable,
    outcome_unknown,
};

pub const Error = error{
    OutOfMemory,
    DirectoryUnavailable,
    WriterAlreadyActive,
    InvalidIdentity,
    ResourceLimit,
    WriteFailed,
    PersistenceOutcomeUnknown,
    BlobAlreadyExists,
    BlobMissing,
    BlobMismatch,
    Cancelled,
};

pub const Identity = struct {
    task_id: u64,
    generation: u64,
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

    pub fn begin(self: *FileStore, task_id: u64, hard_bytes: u64) Error!Writer {
        if (task_id == 0 or hard_bytes == 0) return error.InvalidIdentity;
        var task_name_storage: [32]u8 = undefined;
        const task_name = std.fmt.bufPrint(&task_name_storage, "{d}", .{task_id}) catch
            return error.InvalidIdentity;
        const task_dir = self.root.createDirPathOpen(
            self.io,
            task_name,
            .{
                .open_options = .{
                    .follow_symlinks = false,
                },
                .permissions = directoryPermissions(),
            },
        ) catch return error.DirectoryUnavailable;
        errdefer task_dir.close(self.io);
        // The task directory is itself durable store state. POSIX can flush
        // the parent directory entry directly; Windows relies on the same
        // best-effort boundary used by the existing single-file stores.
        if (!syncDirectory(self.io, self.root, null))
            return error.PersistenceOutcomeUnknown;
        var random: [8]u8 = undefined;
        std.Io.randomSecure(self.io, &random) catch return error.WriteFailed;
        const random_hex = std.fmt.bytesToHex(random, .lower);
        var temp_name_storage: [64]u8 = undefined;
        const temp_name = std.fmt.bufPrint(
            &temp_name_storage,
            ".checkpoint.{s}.tmp",
            .{random_hex},
        ) catch return error.WriteFailed;
        const file = task_dir.createFile(
            self.io,
            temp_name,
            .{
                .exclusive = true,
                .permissions = privateFilePermissions(),
                .resolve_beneath = true,
            },
        ) catch return error.WriteFailed;
        return .{
            .store = self,
            .task_id = task_id,
            .task_dir = task_dir,
            .file = file,
            .temp_name_storage = temp_name_storage,
            .temp_name_len = temp_name.len,
            .hard_bytes = hard_bytes,
        };
    }

    pub fn verify(self: *FileStore, identity: Identity) Error!void {
        var source = try self.openVerified(identity, null);
        source.deinit();
    }

    pub fn openVerified(
        self: *FileStore,
        identity: Identity,
        cancellation: ?*const std.atomic.Value(bool),
    ) Error!VerifiedSource {
        try validateIdentity(identity);
        var task_name_storage: [32]u8 = undefined;
        const task_name = try taskDirectoryName(identity.task_id, &task_name_storage);
        var task_dir = self.root.openDir(
            self.io,
            task_name,
            .{ .follow_symlinks = false },
        ) catch |err| switch (err) {
            error.FileNotFound => return error.BlobMissing,
            else => return error.DirectoryUnavailable,
        };
        defer task_dir.close(self.io);
        var blob_name_storage: [128]u8 = undefined;
        const blob_name = try blobName(identity.generation, identity.digest, &blob_name_storage);
        const file = no_follow_file.open(
            task_dir,
            self.io,
            blob_name,
            .{ .follow_symlinks = false },
        ) catch |err| switch (err) {
            error.FileNotFound => return error.BlobMissing,
            else => return error.WriteFailed,
        };
        errdefer file.close(self.io);
        const length = file.length(self.io) catch return error.WriteFailed;
        if (length != identity.byte_size) return error.BlobMismatch;
        var digest = std.crypto.hash.sha2.Sha256.init(.{});
        var offset: u64 = 0;
        var buffer: [256 * 1024]u8 = undefined;
        while (offset < length) {
            if (cancellation) |value| if (value.load(.acquire))
                return error.Cancelled;
            const remaining: usize = @intCast(@min(length - offset, buffer.len));
            const read = file.readPositionalAll(
                self.io,
                buffer[0..remaining],
                offset,
            ) catch return error.WriteFailed;
            if (read != remaining) return error.WriteFailed;
            digest.update(buffer[0..remaining]);
            offset += read;
        }
        var actual: [digest_bytes]u8 = undefined;
        digest.final(&actual);
        if (!std.mem.eql(u8, &actual, &identity.digest)) return error.BlobMismatch;
        return .{
            .io = self.io,
            .file = file,
            .byte_size = length,
            .cancellation = cancellation,
        };
    }

    pub fn delete(self: *FileStore, identity: Identity) void {
        validateIdentity(identity) catch return;
        var task_name_storage: [32]u8 = undefined;
        const task_name = taskDirectoryName(identity.task_id, &task_name_storage) catch return;
        var task_dir = self.root.openDir(
            self.io,
            task_name,
            .{ .follow_symlinks = false },
        ) catch return;
        defer task_dir.close(self.io);
        var blob_name_storage: [128]u8 = undefined;
        const name = blobName(identity.generation, identity.digest, &blob_name_storage) catch return;
        task_dir.deleteFile(self.io, name) catch return;
        _ = syncDirectory(self.io, task_dir, null);
    }

    pub fn deleteTask(self: *FileStore, task_id: u64) void {
        var task_name_storage: [32]u8 = undefined;
        const task_name = taskDirectoryName(task_id, &task_name_storage) catch return;
        self.root.deleteTree(self.io, task_name) catch return;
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
    /// names and opens no blob, and a directory it cannot clean stays for
    /// the next start without holding up the others.
    pub fn cleanupOrphans(
        self: *FileStore,
        allocator: std.mem.Allocator,
        referenced: []const Identity,
        owned_floor: u64,
        held_tasks: []const u64,
    ) Error!void {
        var task_ids: std.ArrayList(u64) = .empty;
        defer task_ids.deinit(allocator);
        {
            var root_iterable = self.root.openDir(
                self.io,
                ".",
                .{ .iterate = true, .follow_symlinks = false },
            ) catch return error.DirectoryUnavailable;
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
            self.cleanupTaskOrphans(allocator, task_id, referenced) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                continue;
            };
            self.deleteTaskDirectoryIfEmpty(task_id) catch {};
        }
    }

    fn cleanupTaskOrphans(self: *FileStore, allocator: std.mem.Allocator, task_id: u64, referenced: []const Identity) Error!void {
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
                const name = BlobName.parse(entry.name) orelse continue;
                if (!name.referenced(task_id, referenced)) try orphans.append(allocator, name);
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
        var task_dir = self.root.openDir(
            self.io,
            task_name,
            .{ .iterate = true, .follow_symlinks = false },
        ) catch return error.DirectoryUnavailable;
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

pub const SourceReadResult = union(enum) {
    bytes: usize,
    eof,
    cancelled,
    io_failed,
};

pub const VerifiedSource = struct {
    io: std.Io,
    file: std.Io.File,
    byte_size: u64,
    offset: u64 = 0,
    cancellation: ?*const std.atomic.Value(bool),

    pub fn read(self: *VerifiedSource, destination: []u8) SourceReadResult {
        if (self.cancellation) |value| if (value.load(.acquire))
            return .cancelled;
        if (self.offset == self.byte_size) return .eof;
        if (destination.len == 0 or self.offset > self.byte_size)
            return .io_failed;
        const count: usize = @intCast(@min(
            @min(self.byte_size - self.offset, destination.len),
            256 * 1024,
        ));
        const bytes_read = self.file.readPositionalAll(
            self.io,
            destination[0..count],
            self.offset,
        ) catch return .io_failed;
        if (bytes_read != count) return .io_failed;
        self.offset += bytes_read;
        return .{ .bytes = bytes_read };
    }

    pub fn deinit(self: *VerifiedSource) void {
        self.file.close(self.io);
        self.* = undefined;
    }
};

/// The name of a file this store wrote: a blob, or a write that was
/// interrupted.
const BlobName = struct {
    bytes: [128]u8 = undefined,
    len: usize,
    /// Null for an interrupted write, which nothing references.
    blob: ?struct { generation: u64, digest: [digest_bytes]u8 },

    fn slice(self: *const BlobName) []const u8 {
        return self.bytes[0..self.len];
    }

    /// Null for a name this store does not give.
    fn parse(name: []const u8) ?BlobName {
        if (name.len > 128) return null;
        var parsed: BlobName = .{ .len = name.len, .blob = null };
        @memcpy(parsed.bytes[0..name.len], name);
        const temporary = ".checkpoint.";
        if (std.mem.startsWith(u8, name, temporary) and std.mem.endsWith(u8, name, ".tmp") and
            name.len == temporary.len + 16 + ".tmp".len and
            isLowerHex(name[temporary.len .. name.len - ".tmp".len])) return parsed;
        if (!std.mem.endsWith(u8, name, ".ckpt")) return null;
        const stem = name[0 .. name.len - ".ckpt".len];
        const separator = std.mem.indexOfScalar(u8, stem, '-') orelse return null;
        if (stem.len - separator - 1 != digest_bytes * 2) return null;
        const generation = std.fmt.parseInt(u64, stem[0..separator], 10) catch return null;
        var digest: [digest_bytes]u8 = undefined;
        _ = std.fmt.hexToBytes(&digest, stem[separator + 1 ..]) catch return null;
        var canonical_storage: [128]u8 = undefined;
        const canonical = blobName(generation, digest, &canonical_storage) catch return null;
        if (!std.mem.eql(u8, canonical, name)) return null;
        parsed.blob = .{ .generation = generation, .digest = digest };
        return parsed;
    }

    /// By name alone: a blob whose content or size is wrong still belongs to
    /// the Task that names it.
    fn referenced(self: *const BlobName, task_id: u64, references: []const Identity) bool {
        const blob = self.blob orelse return false;
        for (references) |reference| {
            if (reference.task_id == task_id and reference.generation == blob.generation and
                std.mem.eql(u8, &reference.digest, &blob.digest)) return true;
        }
        return false;
    }
};

pub const Writer = struct {
    store: *FileStore,
    task_id: u64,
    task_dir: std.Io.Dir,
    file: std.Io.File,
    temp_name_storage: [64]u8,
    temp_name_len: usize,
    hard_bytes: u64,
    bytes_written: u64 = 0,
    file_open: bool = true,
    temp_exists: bool = true,

    pub fn deinit(self: *Writer) void {
        if (self.file_open) self.file.close(self.store.io);
        if (self.temp_exists)
            self.task_dir.deleteFile(self.store.io, self.tempName()) catch {};
        self.task_dir.close(self.store.io);
        self.* = undefined;
    }

    pub fn write(self: *Writer, bytes: []const u8) error{ ResourceLimit, WriteFailed }!void {
        const count = std.math.cast(u64, bytes.len) orelse return error.ResourceLimit;
        if (count > self.hard_bytes or self.bytes_written > self.hard_bytes - count)
            return error.ResourceLimit;
        self.file.writeStreamingAll(self.store.io, bytes) catch return error.WriteFailed;
        self.bytes_written += count;
    }

    pub fn commit(
        self: *Writer,
        generation: u64,
        digest: [digest_bytes]u8,
        expected_bytes: u64,
    ) Error!Identity {
        if (!self.file_open or !self.temp_exists or expected_bytes != self.bytes_written)
            return error.InvalidIdentity;
        var name_storage: [128]u8 = undefined;
        const name = try blobName(generation, digest, &name_storage);
        if (self.task_dir.openFile(
            self.store.io,
            name,
            .{ .follow_symlinks = false, .resolve_beneath = true },
        )) |existing| {
            existing.close(self.store.io);
            return error.BlobAlreadyExists;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return error.WriteFailed,
        }
        self.file.sync(self.store.io) catch return error.WriteFailed;
        self.file.close(self.store.io);
        self.file_open = false;
        self.task_dir.rename(
            self.tempName(),
            self.task_dir,
            name,
            self.store.io,
        ) catch return error.WriteFailed;
        self.temp_exists = false;
        if (!syncDirectory(self.store.io, self.task_dir, name))
            return error.PersistenceOutcomeUnknown;
        return .{
            .task_id = self.task_id,
            .generation = generation,
            .digest = digest,
            .byte_size = expected_bytes,
        };
    }

    fn tempName(self: *const Writer) []const u8 {
        return self.temp_name_storage[0..self.temp_name_len];
    }
};

fn validateIdentity(identity: Identity) Error!void {
    if (identity.task_id == 0) return error.InvalidIdentity;
}

fn taskDirectoryName(task_id: u64, storage: []u8) Error![]const u8 {
    if (task_id == 0) return error.InvalidIdentity;
    return std.fmt.bufPrint(storage, "{d}", .{task_id}) catch error.InvalidIdentity;
}

fn blobName(generation: u64, digest: [digest_bytes]u8, storage: []u8) Error![]const u8 {
    const digest_hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.bufPrint(storage, "{d}-{s}.ckpt", .{ generation, digest_hex }) catch
        error.InvalidIdentity;
}

fn parseTaskDirectory(name: []const u8) ?u64 {
    const task_id = std.fmt.parseInt(u64, name, 10) catch return null;
    if (task_id == 0) return null;
    var canonical_storage: [32]u8 = undefined;
    const canonical = taskDirectoryName(task_id, &canonical_storage) catch return null;
    return if (std.mem.eql(u8, canonical, name)) task_id else null;
}

fn isLowerHex(value: []const u8) bool {
    for (value) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f'))
        return false;
    return true;
}

fn openOrCreateLock(io: std.Io, dir: std.Io.Dir) !std.Io.File {
    const existing = dir.openFile(
        io,
        lock_file_name,
        .{
            .mode = .read_write,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .follow_symlinks = false,
            .resolve_beneath = true,
        },
    ) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (existing) |file| return file;
    return dir.createFile(
        io,
        lock_file_name,
        .{
            .read = true,
            .truncate = false,
            .exclusive = true,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = privateFilePermissions(),
            .resolve_beneath = true,
        },
    ) catch |err| switch (err) {
        error.PathAlreadyExists => return dir.openFile(
            io,
            lock_file_name,
            .{
                .mode = .read_write,
                .lock = .exclusive,
                .lock_nonblocking = true,
                .follow_symlinks = false,
                .resolve_beneath = true,
            },
        ),
        else => return err,
    };
}

fn syncDirectory(io: std.Io, dir: std.Io.Dir, target_name: ?[]const u8) bool {
    if (builtin.os.tag == .windows) {
        const name = target_name orelse return true;
        const file = dir.openFile(
            io,
            name,
            .{
                .mode = .read_write,
                .allow_directory = false,
                .follow_symlinks = false,
                .resolve_beneath = true,
            },
        ) catch return false;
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

test "checkpoint store is immutable, exclusive, and cleans only unreferenced blobs" {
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

    var first_digest: [digest_bytes]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("first", &first_digest, .{});
    var first_writer = try store.begin(7, 1024);
    defer first_writer.deinit();
    try first_writer.write("first");
    const first = try first_writer.commit(0, first_digest, 5);
    try store.verify(first);
    var source = try store.openVerified(first, null);
    defer source.deinit();
    var restored: [5]u8 = undefined;
    switch (source.read(restored[0..2])) {
        .bytes => |count| try std.testing.expectEqual(@as(usize, 2), count),
        else => return error.TestUnexpectedResult,
    }
    switch (source.read(restored[2..])) {
        .bytes => |count| try std.testing.expectEqual(@as(usize, 3), count),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqualStrings("first", &restored);
    try std.testing.expectEqual(SourceReadResult.eof, source.read(&restored));

    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, store.openVerified(first, &cancelled));

    var duplicate_writer = try store.begin(7, 1024);
    defer duplicate_writer.deinit();
    try duplicate_writer.write("first");
    try std.testing.expectError(
        error.BlobAlreadyExists,
        duplicate_writer.commit(0, first_digest, 5),
    );

    var orphan_digest: [digest_bytes]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("orphan", &orphan_digest, .{});
    var orphan_writer = try store.begin(7, 1024);
    defer orphan_writer.deinit();
    try orphan_writer.write("orphan");
    const orphan = try orphan_writer.commit(1, orphan_digest, 6);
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
    task_dir.close(std.testing.io);
    try store.cleanupOrphans(std.testing.allocator, &.{first}, 1, &.{});
    try store.verify(first);
    try std.testing.expectError(error.BlobMissing, store.verify(orphan));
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
    foreign_artifact_dir.close(std.testing.io);
}

test "a directory with too much in it does not keep the others from being cleaned" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_storage);
    var store = try FileStore.init(io, root_storage[0..root_len]);
    defer store.deinit();
    for ([_]u64{ 5, 6 }, [_]usize{ 70, 1 }) |task_id, count| {
        var task_name_storage: [32]u8 = undefined;
        var dir = try store.root.createDirPathOpen(io, try taskDirectoryName(task_id, &task_name_storage), .{});
        defer dir.close(io);
        for (0..count) |generation| {
            var name_storage: [128]u8 = undefined;
            try dir.writeFile(io, .{ .sub_path = try blobName(generation, @splat(3), &name_storage), .data = "" });
        }
    }
    try store.cleanupOrphans(std.testing.allocator, &.{}, 1, &.{});
    try std.testing.expectError(error.FileNotFound, store.root.statFile(io, "5", .{}));
    try std.testing.expectError(error.FileNotFound, store.root.statFile(io, "6", .{}));
}

test "committing a writer nothing was written into is refused, which is the net under Placement" {
    // `expected_bytes` comes from the export's own report and
    // `bytes_written` from this writer, so an export whose bytes did not all
    // reach this writer leaves them unequal and the commit refuses, rather
    // than leaving a record pointing at a blob this store does not have.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_storage);

    var store = try FileStore.init(io, root_storage[0..root_len]);
    defer store.deinit();

    var writer = try store.begin(7, 1024);
    defer writer.deinit();

    // Nothing written, and the export says it wrote sixteen bytes.
    try std.testing.expectError(
        error.InvalidIdentity,
        writer.commit(3, @splat(0xAB), 16),
    );

    // And the same writer still refuses once something *is* written, when
    // the count disagrees: the check is on the bytes, not on emptiness.
    try writer.write("0123456789abcdef");
    try std.testing.expectError(
        error.InvalidIdentity,
        writer.commit(3, @splat(0xAB), 15),
    );
}

test "checkpoint store reports the highest Task number and cleans only owned, unheld directories" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_storage);
    var store = try FileStore.init(io, root_storage[0..root_len]);
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 0), try store.highestTaskNumber());

    var blobs: [3]Identity = undefined;
    for ([_]u64{ 3, 8, 10 }, &blobs) |task_id, *blob| {
        var digest: [digest_bytes]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash("unreferenced", &digest, .{});
        var writer = try store.begin(task_id, 1024);
        defer writer.deinit();
        try writer.write("unreferenced");
        blob.* = try writer.commit(1, digest, 12);
    }
    // Only a canonical decimal name is a Task number. Any entry with one
    // counts; names past the u64 range or with a sign or leading zero do not.
    for ([_][]const u8{ "007", "abc", "+9", "18446744073709551616" }) |name|
        (try store.root.createDirPathOpen(io, name, .{})).close(io);
    try store.root.writeFile(io, .{ .sub_path = "12", .data = "not a directory" });
    try std.testing.expectEqual(@as(u64, 12), try store.highestTaskNumber());

    // 3 is below the floor, 10 is held by the history, 8 is neither.
    try store.cleanupOrphans(std.testing.allocator, &.{}, 5, &.{10});
    try store.verify(blobs[0]);
    try std.testing.expectError(error.BlobMissing, store.verify(blobs[1]));
    try store.verify(blobs[2]);

    (try store.root.createDirPathOpen(io, "18446744073709551614", .{})).close(io);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64) - 1), try store.highestTaskNumber());
}
