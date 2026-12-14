//! macOS primitives of the fs engine. Durability is `F_FULLFSYNC`, which
//! does what fsync does and then asks the drive to flush its cache; every
//! namespace change is followed by it on the parent directories. An
//! exclusive rename is `renameatx_np(RENAME_EXCL)`: std's renamePreserve
//! links then unlinks, which is not atomic and cannot move a directory.

const std = @import("std");
const builtin = @import("builtin");
const fs = @import("metawork_fs_contract");
const c = std.c;
const Io = std.Io;

extern "c" fn renameatx_np(c_int, [*:0]const u8, c_int, [*:0]const u8, c_uint) c_int;
const rename_excl: c_uint = 0x00000004;

fn fullSync(fd: c.fd_t) fs.Error!void {
    while (true) switch (c.errno(c.fcntl(fd, c.F.FULLFSYNC))) {
        .SUCCESS => return,
        .INTR => continue,
        // fcntl(2) lists no errno for F_FULLFSYNC; these are the generic
        // answers of a file system without it.
        // ENOTSUP shares its value with EOPNOTSUPP on Darwin.
        .OPNOTSUPP, .INVAL => return error.Unsupported,
        else => return error.Failed,
    };
}

pub fn flushFile(io: Io, file: Io.File) fs.Error!void {
    _ = io;
    return fullSync(file.handle);
}

/// Proves before a change that the directory's file system takes
/// F_FULLFSYNC, so a later sync failure cannot be a missing capability.
pub fn preflight(io: Io, dir: Io.Dir) fs.Error!void {
    _ = io;
    return fullSync(dir.handle);
}

pub const Renamed = struct {
    fallback: bool = false,
};

pub fn rename(io: Io, from_dir: Io.Dir, from: []const u8, to_dir: Io.Dir, to: []const u8, mode: fs.Mode) fs.Error!Renamed {
    switch (mode) {
        .replace => from_dir.rename(from, to_dir, to, io) catch |err| return switch (err) {
            error.FileNotFound => error.NotFound,
            error.IsDir, error.NotDir, error.SymLinkLoop => error.WrongKind,
            error.DirNotEmpty => error.NotEmpty,
            error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.AccessDenied,
            error.FileBusy => error.InUse,
            error.NoSpaceLeft, error.DiskQuota => error.NoSpace,
            error.CrossDevice => error.CrossDevice,
            error.NameTooLong, error.BadPathName => error.InvalidName,
            error.Canceled => error.Cancelled,
            error.HardwareFailure => error.OutcomeUnknown,
            else => error.Failed,
        },
        .exclusive => {
            const from_z = std.posix.toPosixPath(from) catch return error.InvalidName;
            const to_z = std.posix.toPosixPath(to) catch return error.InvalidName;
            while (true) switch (c.errno(renameatx_np(from_dir.handle, &from_z, to_dir.handle, &to_z, rename_excl))) {
                .SUCCESS => break,
                .INTR => continue,
                .EXIST, .NOTEMPTY => return error.AlreadyExists,
                // rename(2) does not order the exclusive check against the
                // type checks.
                .ISDIR, .NOTDIR => return if (exists(io, to_dir, to)) error.AlreadyExists else error.WrongKind,
                .OPNOTSUPP => return error.Unsupported,
                .NOENT => return error.NotFound,
                .ACCES, .PERM, .ROFS => return error.AccessDenied,
                .BUSY, .TXTBSY => return error.InUse,
                .NOSPC, .DQUOT => return error.NoSpace,
                .XDEV => return error.CrossDevice,
                .NAMETOOLONG => return error.InvalidName,
                .LOOP => return error.WrongKind,
                .IO => return error.OutcomeUnknown,
                // EINVAL: a directory moving into itself.
                else => return error.Failed,
            };
        },
    }
    return .{};
}

fn exists(io: Io, dir: Io.Dir, name: []const u8) bool {
    _ = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| return err != error.FileNotFound;
    return true;
}

pub fn settleRename(io: Io, renamed: *Renamed, from_dir: Io.Dir, to_dir: Io.Dir) fs.Error!void {
    _ = renamed;
    try syncParent(io, to_dir);
    if (from_dir.handle != to_dir.handle) try syncParent(io, from_dir);
}

pub fn releaseRename(renamed: *Renamed) void {
    _ = renamed;
}

pub fn syncParent(io: Io, dir: Io.Dir) fs.Error!void {
    _ = io;
    return fullSync(dir.handle);
}

pub fn createDir(io: Io, parent: Io.Dir, name: []const u8) fs.Error!void {
    parent.createDir(io, name, .fromMode(0o700)) catch |err| return switch (err) {
        error.PathAlreadyExists => error.AlreadyExists,
        error.FileNotFound => error.NotFound,
        error.NotDir, error.SymLinkLoop => error.WrongKind,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.AccessDenied,
        error.NoSpaceLeft, error.DiskQuota => error.NoSpace,
        error.NameTooLong, error.BadPathName => error.InvalidName,
        error.Canceled => error.Cancelled,
        else => error.Failed,
    };
}

pub fn deleteEntry(io: Io, dir: Io.Dir, name: []const u8) fs.Error!void {
    dir.deleteFile(io, name) catch |err| switch (err) {
        error.IsDir => dir.deleteDir(io, name) catch |dir_err| return switch (dir_err) {
            error.DirNotEmpty => error.NotEmpty,
            error.FileNotFound => error.NotFound,
            error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.AccessDenied,
            error.FileBusy => error.InUse,
            error.Canceled => error.Cancelled,
            else => error.Failed,
        },
        error.FileNotFound => return error.NotFound,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => return error.AccessDenied,
        error.FileBusy => return error.InUse,
        error.NameTooLong, error.BadPathName => return error.InvalidName,
        error.Canceled => return error.Cancelled,
        else => return error.Failed,
    };
}

pub fn openFile(io: Io, dir: Io.Dir, name: []const u8, mode: Io.Dir.OpenFileOptions.Mode) fs.Error!Io.File {
    const file = dir.openFile(io, name, .{ .mode = mode, .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound => error.NotFound,
        // O_NOFOLLOW answers ELOOP for a link.
        error.SymLinkLoop, error.IsDir, error.NotDir => error.WrongKind,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.AccessDenied,
        error.FileBusy => error.InUse,
        error.NoSpaceLeft => error.NoSpace,
        error.NameTooLong, error.BadPathName => error.InvalidName,
        error.Canceled => error.Cancelled,
        else => error.Failed,
    };
    const stat = file.stat(io) catch {
        file.close(io);
        return error.Failed;
    };
    if (stat.kind == .file) return file;
    file.close(io);
    return error.WrongKind;
}

pub fn openDir(io: Io, dir: Io.Dir, name: []const u8, iterate: bool) fs.Error!Io.Dir {
    const result = dir.openDir(io, name, .{ .follow_symlinks = false, .iterate = iterate }) catch |err| return switch (err) {
        error.FileNotFound => error.NotFound,
        error.SymLinkLoop, error.NotDir => error.WrongKind,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.NameTooLong, error.BadPathName => error.InvalidName,
        error.Canceled => error.Cancelled,
        else => error.Failed,
    };
    const stat = result.stat(io) catch {
        result.close(io);
        return error.Failed;
    };
    if (stat.kind == .directory) return result;
    result.close(io);
    return error.WrongKind;
}

pub const LockHandle = c.fd_t;
/// st_dev then st_ino.
pub const Identity = [24]u8;
pub const OpenedLock = struct { handle: LockHandle, identity: Identity };

/// Opens or creates the lock file itself (O_NOFOLLOW refuses a link with
/// ELOOP) without O_EXLOCK: an atomic open-and-lock fails before the file's
/// identity is known, so a lock this process holds could not be told from
/// another process's. O_CLOEXEC keeps it out of exec'd children.
pub fn openLock(io: Io, dir: Io.Dir, name: []const u8) fs.Error!OpenedLock {
    _ = io;
    const name_z = std.posix.toPosixPath(name) catch return error.InvalidName;
    const fd: c.fd_t = while (true) {
        const rc = c.openat(dir.handle, &name_z, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c_uint, 0o600));
        switch (c.errno(rc)) {
            .SUCCESS => break rc,
            .INTR => continue,
            .LOOP, .ISDIR => return error.WrongKind,
            .NOENT => return error.NotFound,
            .ACCES, .PERM, .ROFS => return error.AccessDenied,
            .NOSPC, .DQUOT => return error.NoSpace,
            .NAMETOOLONG => return error.InvalidName,
            else => return error.Failed,
        }
    };
    errdefer _ = c.close(fd);
    var st: c.Stat = undefined;
    if (c.errno(c.fstat(fd, &st)) != .SUCCESS) return error.Failed;
    if (!c.S.ISREG(st.mode)) return error.WrongKind;
    var identity: Identity = @splat(0);
    const dev = std.mem.asBytes(&st.dev);
    const ino = std.mem.asBytes(&st.ino);
    @memcpy(identity[0..dev.len], dev);
    @memcpy(identity[8..][0..ino.len], ino);
    return .{ .handle = fd, .identity = identity };
}

/// One attempt, never a wait. flock locks belong to the open file
/// description, so another description in this process conflicts too.
pub fn tryLock(handle: LockHandle) fs.Error!void {
    while (true) switch (c.errno(c.flock(handle, c.LOCK.EX | c.LOCK.NB))) {
        .SUCCESS => return,
        .INTR => continue,
        .AGAIN => return error.Busy,
        .OPNOTSUPP => return error.Unsupported,
        else => return error.Failed,
    };
}

/// LOCK_UN before close: between fork and exec a child still shares the
/// description, and only an explicit unlock releases it for every copy.
pub fn unlockAndClose(handle: LockHandle) void {
    _ = c.flock(handle, c.LOCK.UN);
    _ = c.close(handle);
}

pub fn closeLock(handle: LockHandle) void {
    _ = c.close(handle);
}

pub const testing = if (builtin.is_test) struct {
    /// F_FULLFSYNC on an open file or directory descriptor.
    pub fn fullSyncDescriptor(fd: c.fd_t) fs.Error!void {
        return fullSync(fd);
    }
} else struct {};
