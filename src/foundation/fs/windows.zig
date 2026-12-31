//! Windows primitives of the fs engine. Every handle opens relative to a
//! caller directory handle, synchronous, non-inheritable and on the entry
//! itself (`FILE_OPEN_REPARSE_POINT`), so no name surrogate is followed and
//! File.flags always match the handle. Durability of a rename is a
//! write-through request on the renamed handle plus a flush of that handle
//! and of the parent directories (docs/filesystem.md).

const std = @import("std");
const builtin = @import("builtin");
const fs = @import("metawork_fs_contract");
const w = std.os.windows;
const Io = std.Io;

const WideName = struct {
    buffer: [fs.max_name_bytes]u16 = undefined,
    len: usize = 0,

    fn span(self: *const WideName) []const u16 {
        return self.buffer[0..self.len];
    }
};

fn wide(name: []const u8) fs.Error!WideName {
    var result: WideName = .{};
    result.len = std.unicode.wtf8ToWtf16Le(&result.buffer, name) catch return error.InvalidName;
    return result;
}

const Opened = union(enum) { handle: w.HANDLE, status: w.NTSTATUS };

fn open(root: w.HANDLE, name: []const u16, access: w.ACCESS_MASK, creation: w.FILE.CREATE_DISPOSITION, options: w.FILE.MODE) Opened {
    var handle: w.HANDLE = undefined;
    var iosb: w.IO_STATUS_BLOCK = undefined;
    const attributes: w.OBJECT.ATTRIBUTES = .{
        .RootDirectory = root,
        .Attributes = .{ .INHERIT = false },
        .ObjectName = @constCast(&w.UNICODE_STRING.init(name)),
    };
    const status = w.ntdll.NtCreateFile(&handle, access, &attributes, &iosb, null, .{ .NORMAL = true }, .VALID_FLAGS, creation, options, null, 0);
    return if (status == .SUCCESS) .{ .handle = handle } else .{ .status = status };
}

/// Statuses that prove the request changed nothing. Anything else after a
/// mutating request leaves the outcome unknown.
fn definite(status: w.NTSTATUS) ?fs.Error {
    return switch (status) {
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND, .NO_SUCH_FILE => error.NotFound,
        .OBJECT_NAME_COLLISION => error.AlreadyExists,
        .OBJECT_NAME_INVALID => error.InvalidName,
        .FILE_IS_A_DIRECTORY, .NOT_A_DIRECTORY => error.WrongKind,
        .DIRECTORY_NOT_EMPTY => error.NotEmpty,
        .SHARING_VIOLATION, .DELETE_PENDING, .FILE_LOCK_CONFLICT => error.InUse,
        .ACCESS_DENIED, .CANNOT_DELETE, .MEDIA_WRITE_PROTECTED, .PRIVILEGE_NOT_HELD => error.AccessDenied,
        .DISK_FULL => error.NoSpace,
        .NOT_SAME_DEVICE => error.CrossDevice,
        .CANCELLED => error.Cancelled,
        .NOT_SUPPORTED, .INVALID_DEVICE_REQUEST => error.Unsupported,
        else => null,
    };
}

fn failure(status: w.NTSTATUS) fs.Error {
    return definite(status) orelse error.Failed;
}

const rename_source_access: w.ACCESS_MASK = .{
    .GENERIC = .{ .WRITE = true },
    .STANDARD = .{ .RIGHTS = .{ .DELETE = true }, .SYNCHRONIZE = true },
};

/// The handle a rename runs on: write-through, so NTFS flushes the rename's
/// metadata change, and writable, so the handle itself can be flushed.
fn openRenameSource(from_dir: Io.Dir, from: []const u16) Opened {
    return open(from_dir.handle, from, rename_source_access, .OPEN, .{
        .IO = .SYNCHRONOUS_NONALERT,
        .OPEN_REPARSE_POINT = true,
        .WRITE_THROUGH = true,
    });
}

pub fn flushFile(io: Io, file: Io.File) fs.Error!void {
    file.sync(io) catch |err| return switch (err) {
        error.AccessDenied => error.AccessDenied,
        error.NoSpaceLeft, error.DiskQuota => error.NoSpace,
        error.Canceled => error.Cancelled,
        else => error.Failed,
    };
}

/// Windows has nothing to check before a change: durability rides on the
/// write-through request itself.
pub fn preflight(io: Io, dir: Io.Dir) fs.Error!void {
    _ = io;
    _ = dir;
}

pub const Renamed = struct {
    handle: w.HANDLE,
    /// FileRenameInformationEx was refused and the plain class was used.
    fallback: bool,
};

const RenameBuffer = extern struct {
    Flags: w.FILE.RENAME_INFORMATION.FLAGS,
    RootDirectory: ?w.HANDLE,
    FileNameLength: w.ULONG,
    FileName: [fs.max_name_bytes]w.WCHAR,
};

pub fn rename(io: Io, from_dir: Io.Dir, from: []const u8, to_dir: Io.Dir, to: []const u8, mode: fs.Mode) fs.Error!Renamed {
    _ = io;
    const from_w = try wide(from);
    const to_w = try wide(to);
    const handle = switch (openRenameSource(from_dir, from_w.span())) {
        .handle => |handle| handle,
        .status => |status| return failure(status),
    };
    var buffer: RenameBuffer = .{
        .Flags = .{
            .REPLACE_IF_EXISTS = mode == .replace,
            .POSIX_SEMANTICS = true,
            .IGNORE_READONLY_ATTRIBUTE = true,
        },
        // A rename that stays in its directory names no root, as
        // FILE_RENAME_INFORMATION documents. With a root the system first
        // opens that directory to add an entry, sharing read and write only,
        // so any other handle on it that may delete it, or that refuses
        // writers, fails the rename with SHARING_VIOLATION.
        .RootDirectory = if (from_dir.handle == to_dir.handle) null else to_dir.handle,
        .FileNameLength = @intCast(to_w.len * @sizeOf(w.WCHAR)),
        .FileName = undefined,
    };
    @memcpy(buffer.FileName[0..to_w.len], to_w.span());
    // Never shorter than the C structure with its one-character array,
    // which NTFS rejects as INFO_LENGTH_MISMATCH.
    const header = @offsetOf(RenameBuffer, "FileName");
    const minimum = std.mem.alignForward(usize, header + @sizeOf(w.WCHAR), @alignOf(RenameBuffer));
    const length: w.ULONG = @intCast(@max(minimum, header + to_w.len * @sizeOf(w.WCHAR)));
    var iosb: w.IO_STATUS_BLOCK = undefined;
    var fallback = false;
    var status = w.ntdll.NtSetInformationFile(handle, &iosb, &buffer, length, .RenameEx);
    switch (status) {
        // The class, the file system or a flag is unsupported: the plain
        // class keeps atomicity, exclusivity and write-through.
        .INVALID_PARAMETER, .INVALID_INFO_CLASS, .NOT_SUPPORTED => {
            fallback = true;
            buffer.Flags = .{ .REPLACE_IF_EXISTS = mode == .replace };
            status = w.ntdll.NtSetInformationFile(handle, &iosb, &buffer, length, .Rename);
        },
        else => {},
    }
    if (status == .SUCCESS) return .{ .handle = handle, .fallback = fallback };
    w.CloseHandle(handle);
    // A directory renamed over an existing directory may report
    // ACCESS_DENIED instead of a collision.
    if (status == .ACCESS_DENIED and mode == .exclusive and exists(to_dir, to_w.span())) return error.AlreadyExists;
    return definite(status) orelse error.OutcomeUnknown;
}

/// Makes a completed rename durable, then closes its handle.
pub fn settleRename(io: Io, renamed: *Renamed, from_dir: Io.Dir, to_dir: Io.Dir) fs.Error!void {
    defer releaseRename(renamed);
    var iosb: w.IO_STATUS_BLOCK = undefined;
    const status = w.ntdll.NtFlushBuffersFile(renamed.handle, &iosb);
    if (status != .SUCCESS) return failure(status);
    try syncParent(io, to_dir);
    if (from_dir.handle != to_dir.handle) try syncParent(io, from_dir);
}

pub fn releaseRename(renamed: *Renamed) void {
    w.CloseHandle(renamed.handle);
}

fn exists(dir: Io.Dir, name: []const u16) bool {
    return switch (open(dir.handle, name, .{ .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } }, .STANDARD = .{ .SYNCHRONIZE = true } }, .OPEN, .{
        .IO = .SYNCHRONOUS_NONALERT,
        .OPEN_REPARSE_POINT = true,
    })) {
        .handle => |handle| {
            w.CloseHandle(handle);
            return true;
        },
        .status => |status| status != .OBJECT_NAME_NOT_FOUND and status != .OBJECT_PATH_NOT_FOUND,
    };
}

/// Flushes a directory handle reopened with write access. That NTFS
/// persists the directory's entries this way is inferred from
/// NtFlushBuffersFileEx, which accepts directory handles; docs/filesystem.md
/// does not promise it.
pub fn syncParent(io: Io, dir: Io.Dir) fs.Error!void {
    _ = io;
    // An empty name relative to a handle opens that same directory.
    const same: [0]u16 = .{};
    const handle = switch (open(dir.handle, &same, .{
        .SPECIFIC = .{ .FILE_DIRECTORY = .{ .ADD_FILE = true, .ADD_SUBDIRECTORY = true } },
        .STANDARD = .{ .SYNCHRONIZE = true },
    }, .OPEN, .{ .DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT })) {
        .handle => |handle| handle,
        .status => |status| return failure(status),
    };
    defer w.CloseHandle(handle);
    var iosb: w.IO_STATUS_BLOCK = undefined;
    const status = w.ntdll.NtFlushBuffersFile(handle, &iosb);
    if (status != .SUCCESS) return failure(status);
}

pub fn createDir(io: Io, parent: Io.Dir, name: []const u8) fs.Error!void {
    _ = io;
    const name_w = try wide(name);
    switch (open(parent.handle, name_w.span(), .{ .GENERIC = .{ .READ = true }, .STANDARD = .{ .SYNCHRONIZE = true } }, .CREATE, .{
        .DIRECTORY_FILE = true,
        .IO = .SYNCHRONOUS_NONALERT,
        .OPEN_REPARSE_POINT = true,
        .WRITE_THROUGH = true,
    })) {
        .handle => |handle| w.CloseHandle(handle),
        .status => |status| return definite(status) orelse error.OutcomeUnknown,
    }
}

pub fn deleteEntry(io: Io, dir: Io.Dir, name: []const u8) fs.Error!void {
    _ = io;
    const name_w = try wide(name);
    const handle = switch (open(dir.handle, name_w.span(), .{ .STANDARD = .{ .RIGHTS = .{ .DELETE = true }, .SYNCHRONIZE = true } }, .OPEN, .{
        .IO = .SYNCHRONOUS_NONALERT,
        .OPEN_REPARSE_POINT = true,
        .WRITE_THROUGH = true,
    })) {
        .handle => |handle| handle,
        .status => |status| return failure(status),
    };
    // With POSIX semantics the name leaves the namespace when this handle
    // closes; the plain class falls back to delete-pending semantics.
    defer w.CloseHandle(handle);
    var iosb: w.IO_STATUS_BLOCK = undefined;
    var info: w.FILE.DISPOSITION.INFORMATION.EX = .{ .Flags = .{ .DELETE = true, .POSIX_SEMANTICS = true, .IGNORE_READONLY_ATTRIBUTE = true } };
    var status = w.ntdll.NtSetInformationFile(handle, &iosb, &info, @sizeOf(w.FILE.DISPOSITION.INFORMATION.EX), .DispositionEx);
    switch (status) {
        .INVALID_PARAMETER, .INVALID_INFO_CLASS, .NOT_SUPPORTED => {
            var plain: w.FILE.DISPOSITION.INFORMATION = .{ .DeleteFile = .TRUE };
            status = w.ntdll.NtSetInformationFile(handle, &iosb, &plain, @sizeOf(w.FILE.DISPOSITION.INFORMATION), .Disposition);
        },
        else => {},
    }
    if (status != .SUCCESS) return definite(status) orelse error.OutcomeUnknown;
}

fn fileAccess(mode: Io.Dir.OpenFileOptions.Mode) w.ACCESS_MASK {
    return .{
        .GENERIC = .{ .READ = mode != .write_only, .WRITE = mode != .read_only },
        .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } },
        .STANDARD = .{ .SYNCHRONIZE = true },
    };
}

pub fn openFile(io: Io, dir: Io.Dir, name: []const u8, mode: Io.Dir.OpenFileOptions.Mode) fs.Error!Io.File {
    const name_w = try wide(name);
    const file: Io.File = switch (open(dir.handle, name_w.span(), fileAccess(mode), .OPEN, .{
        .IO = .SYNCHRONOUS_NONALERT,
        .OPEN_REPARSE_POINT = true,
        .NON_DIRECTORY_FILE = true,
    })) {
        .handle => |handle| .{ .handle = handle, .flags = .{ .nonblocking = false } },
        .status => |status| return failure(status),
    };
    const first = file.stat(io) catch {
        file.close(io);
        return error.Failed;
    };
    switch (first.kind) {
        .file => return file,
        // A reparse point that is not a name surrogate (deduplication, cloud
        // placeholder, app execution alias) redirects nothing: reopen it
        // following the point and accept only the same file.
        .unknown => {
            file.close(io);
            const followed: Io.File = switch (open(dir.handle, name_w.span(), fileAccess(mode), .OPEN, .{
                .IO = .SYNCHRONOUS_NONALERT,
                .NON_DIRECTORY_FILE = true,
            })) {
                .handle => |handle| .{ .handle = handle, .flags = .{ .nonblocking = false } },
                .status => |status| return failure(status),
            };
            const second = followed.stat(io) catch {
                followed.close(io);
                return error.Failed;
            };
            if (second.kind == .file and second.inode == first.inode) return followed;
            followed.close(io);
            return error.WrongKind;
        },
        else => {
            file.close(io);
            return error.WrongKind;
        },
    }
}

pub fn openDir(io: Io, dir: Io.Dir, name: []const u8, iterate: bool) fs.Error!Io.Dir {
    // std opens a no-follow directory synchronous already.
    const result = dir.openDir(io, name, .{ .follow_symlinks = false, .iterate = iterate }) catch |err| return switch (err) {
        error.FileNotFound => error.NotFound,
        error.NotDir => error.WrongKind,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.Canceled => error.Cancelled,
        error.BadPathName, error.NameTooLong => error.InvalidName,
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

pub const LockHandle = w.HANDLE;
/// Volume serial number and 128-bit file ID.
pub const Identity = [24]u8;
pub const OpenedLock = struct { handle: LockHandle, identity: Identity };

const IdInformation = extern struct {
    VolumeSerialNumber: u64,
    FileId: [16]u8,
};

/// Opens or creates the lock file itself, never a link, as a synchronous,
/// non-inheritable handle, and reads its identity on that handle.
pub fn openLock(io: Io, dir: Io.Dir, name: []const u8) fs.Error!OpenedLock {
    const name_w = try wide(name);
    const handle = switch (open(dir.handle, name_w.span(), .{
        .GENERIC = .{ .READ = true, .WRITE = true },
        .STANDARD = .{ .SYNCHRONIZE = true },
    }, .OPEN_IF, .{
        .IO = .SYNCHRONOUS_NONALERT,
        .OPEN_REPARSE_POINT = true,
        .NON_DIRECTORY_FILE = true,
    })) {
        .handle => |handle| handle,
        .status => |status| return failure(status),
    };
    errdefer w.CloseHandle(handle);
    const file: Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
    const stat = file.stat(io) catch return error.Failed;
    if (stat.kind != .file) return error.WrongKind;
    var info: IdInformation = undefined;
    var iosb: w.IO_STATUS_BLOCK = undefined;
    if (w.ntdll.NtQueryInformationFile(handle, &iosb, &info, @sizeOf(IdInformation), .Id) != .SUCCESS) return error.Failed;
    var identity: Identity = undefined;
    @memcpy(identity[0..8], std.mem.asBytes(&info.VolumeSerialNumber));
    @memcpy(identity[8..24], &info.FileId);
    return .{ .handle = handle, .identity = identity };
}

// The same byte std locks: offset 0, length 1.
const lock_offset: w.LARGE_INTEGER = 0;
const lock_length: w.LARGE_INTEGER = 1;

/// One attempt, never a wait. Locks belong to the handle, so a second
/// handle in this process conflicts as well (LockFileEx).
pub fn tryLock(handle: LockHandle) fs.Error!void {
    var iosb: w.IO_STATUS_BLOCK = undefined;
    return switch (w.ntdll.NtLockFile(handle, null, null, null, &iosb, &lock_offset, &lock_length, null, .TRUE, .TRUE)) {
        .SUCCESS => {},
        .LOCK_NOT_GRANTED, .FILE_LOCK_CONFLICT => error.Busy,
        else => |status| failure(status),
    };
}

/// LockFileEx asks for an explicit unlock: after a close or an exit, the
/// time until the system unlocks depends on available resources.
pub fn unlockAndClose(handle: LockHandle) void {
    var iosb: w.IO_STATUS_BLOCK = undefined;
    _ = w.ntdll.NtUnlockFile(handle, &iosb, &lock_offset, &lock_length, 0);
    w.CloseHandle(handle);
}

pub fn closeLock(handle: LockHandle) void {
    w.CloseHandle(handle);
}

pub const testing = if (builtin.is_test) struct {
    /// The create options of the handle a rename of `from` would run on.
    pub fn renameSourceMode(dir: Io.Dir, from: []const u8) !w.FILE.MODE {
        const from_w = try wide(from);
        const handle = switch (openRenameSource(dir, from_w.span())) {
            .handle => |handle| handle,
            .status => return error.OpenFailed,
        };
        defer w.CloseHandle(handle);
        var mode: w.FILE.MODE = undefined;
        var iosb: w.IO_STATUS_BLOCK = undefined;
        if (w.ntdll.NtQueryInformationFile(handle, &iosb, &mode, @sizeOf(w.FILE.MODE), .Mode) != .SUCCESS)
            return error.QueryFailed;
        return mode;
    }

    pub const Held = struct {
        handle: w.HANDLE,

        pub fn release(self: Held) void {
            w.CloseHandle(self.handle);
        }
    };

    /// Another handle on `dir` itself that may delete it and shares
    /// everything, as a second owner of the directory could hold.
    pub fn holdForDelete(dir: Io.Dir) !Held {
        const same: [0]u16 = .{};
        return switch (open(dir.handle, &same, .{ .STANDARD = .{ .RIGHTS = .{ .DELETE = true }, .SYNCHRONIZE = true } }, .OPEN, .{
            .DIRECTORY_FILE = true,
            .IO = .SYNCHRONOUS_NONALERT,
        })) {
            .handle => |handle| .{ .handle = handle },
            .status => error.OpenFailed,
        };
    }

    /// Another handle on `dir` itself that lists it and lets others read
    /// and delete it, but not write: any open for adding entries, such as
    /// the flush of a parent, then fails with SHARING_VIOLATION.
    pub fn holdAgainstWriters(dir: Io.Dir) !Held {
        const same: [0]u16 = .{};
        var handle: w.HANDLE = undefined;
        var iosb: w.IO_STATUS_BLOCK = undefined;
        const attributes: w.OBJECT.ATTRIBUTES = .{
            .RootDirectory = dir.handle,
            .Attributes = .{ .INHERIT = false },
            .ObjectName = @constCast(&w.UNICODE_STRING.init(&same)),
        };
        const access: w.ACCESS_MASK = .{ .SPECIFIC = .{ .FILE_DIRECTORY = .{ .LIST = true } }, .STANDARD = .{ .SYNCHRONIZE = true } };
        const status = w.ntdll.NtCreateFile(&handle, access, &attributes, &iosb, null, .{ .NORMAL = true }, .{ .READ = true, .DELETE = true }, .OPEN, .{
            .DIRECTORY_FILE = true,
            .IO = .SYNCHRONOUS_NONALERT,
        }, null, 0);
        if (status != .SUCCESS) return error.OpenFailed;
        return .{ .handle = handle };
    }

    /// A directory junction `name` to the absolute `target`, which needs no
    /// privilege, unlike a symbolic link.
    pub fn junction(io: Io, dir: Io.Dir, name: []const u8, target: []const u8) !void {
        try dir.createDir(io, name, .default_dir);
        const name_w = try wide(name);
        const handle = switch (open(dir.handle, name_w.span(), .{ .GENERIC = .{ .WRITE = true }, .STANDARD = .{ .SYNCHRONIZE = true } }, .OPEN, .{
            .DIRECTORY_FILE = true,
            .IO = .SYNCHRONOUS_NONALERT,
            .OPEN_REPARSE_POINT = true,
        })) {
            .handle => |handle| handle,
            .status => return error.OpenFailed,
        };
        defer w.CloseHandle(handle);
        var substitute: [512]u16 = undefined;
        const prefix = std.unicode.utf8ToUtf16LeStringLiteral("\\??\\");
        @memcpy(substitute[0..prefix.len], prefix);
        const target_len = try std.unicode.wtf8ToWtf16Le(substitute[prefix.len..], target);
        const sub = substitute[0 .. prefix.len + target_len];
        const Header = extern struct {
            ReparseTag: w.IO_REPARSE_TAG,
            ReparseDataLength: w.USHORT,
            Reserved: w.USHORT,
            SubstituteNameOffset: w.USHORT,
            SubstituteNameLength: w.USHORT,
            PrintNameOffset: w.USHORT,
            PrintNameLength: w.USHORT,
        };
        var buffer: [@sizeOf(Header) + 2048]u8 align(4) = undefined;
        // Substitute name, its terminator, then an empty print name.
        const names_len = (sub.len + 1 + 1) * @sizeOf(w.WCHAR);
        const header: Header = .{
            .ReparseTag = .MOUNT_POINT,
            .ReparseDataLength = @intCast(@sizeOf(Header) - 8 + names_len),
            .Reserved = 0,
            .SubstituteNameOffset = 0,
            .SubstituteNameLength = @intCast(sub.len * @sizeOf(w.WCHAR)),
            .PrintNameOffset = @intCast((sub.len + 1) * @sizeOf(w.WCHAR)),
            .PrintNameLength = 0,
        };
        @memcpy(buffer[0..@sizeOf(Header)], std.mem.asBytes(&header));
        const names = buffer[@sizeOf(Header)..][0..names_len];
        @memset(names, 0);
        @memcpy(names[0 .. sub.len * 2], std.mem.sliceAsBytes(sub));
        var iosb: w.IO_STATUS_BLOCK = undefined;
        const status = w.ntdll.NtFsControlFile(handle, null, null, null, &iosb, w.CTL_CODE.SET_REPARSE_POINT, &buffer, @intCast(@sizeOf(Header) + names_len), null, 0);
        if (status != .SUCCESS) return error.JunctionFailed;
    }
} else struct {};
