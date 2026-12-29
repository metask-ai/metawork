//! Opening a user instruction file so that what is checked is what is read.
//!
//! The file is opened first and every fact about it comes from the handle:
//! its kind, size and modification time, and, where a caller needs it, the
//! path it resolves to. A path can be swapped for another file between a stat
//! and an open; a handle cannot.
//!
//! On POSIX the open does not wait. A FIFO or a device at the path would
//! otherwise hold the opener until a writer appeared; with `O_NONBLOCK` it
//! opens at once, the handle reports what it is, and anything but a regular
//! file is closed unread. A regular file then has the flag cleared, so reads
//! behave as ordinary blocking reads.
const std = @import("std");
const builtin = @import("builtin");

pub const OpenError = error{
    FileNotFound,
    AccessDenied,
    NotRegularFile,
    Disconnected,
    InputOutput,
};

pub const Opened = struct {
    file: std.Io.File,
    stat: std.Io.File.Stat,
};

/// A regular file at `path`, followed through links, with its handle's
/// stat. Anything else is closed before this returns.
pub fn openRegular(io: std.Io, path: []const u8) OpenError!Opened {
    const file = try openWithoutWaiting(io, path);
    errdefer file.close(io);
    const stat = file.stat(io) catch |err| return switch (err) {
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        else => if (disconnectedError(err)) error.Disconnected else error.InputOutput,
    };
    if (stat.kind != .file) return error.NotRegularFile;
    return .{ .file = try blocking(file), .stat = stat };
}

fn openWithoutWaiting(io: std.Io, path: []const u8) OpenError!std.Io.File {
    if (builtin.os.tag == .windows) {
        // Opening a path on Windows never waits for a writer, and the open
        // itself refuses a directory.
        return std.Io.Dir.openFileAbsolute(io, path, .{ .allow_directory = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => error.FileNotFound,
            error.AccessDenied, error.PermissionDenied => error.AccessDenied,
            error.IsDir => error.NotRegularFile,
            else => if (disconnectedError(err)) error.Disconnected else error.InputOutput,
        };
    }
    const posix = std.posix;
    var flags: posix.O = .{ .ACCMODE = .RDONLY };
    if (@hasField(posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(posix.O, "NOCTTY")) flags.NOCTTY = true;
    if (@hasField(posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    flags.NONBLOCK = true;
    const path_z = posix.toPosixPath(path) catch return error.InputOutput;
    const fd: posix.fd_t = while (true) {
        const rc = posix.system.openat(posix.AT.FDCWD, &path_z, flags, @as(std.c.mode_t, 0));
        switch (posix.errno(rc)) {
            .SUCCESS => break @intCast(rc),
            .INTR => continue,
            // Match std.posix.openatZ: macOS may report SRCH for a vanished
            // file, which the standard wrapper also calls FileNotFound.
            .NOENT, .NOTDIR, .SRCH => return error.FileNotFound,
            .ACCES, .PERM => return error.AccessDenied,
            .ISDIR => return error.NotRegularFile,
            // A device or FIFO can refuse open without a reader; neither is
            // evidence that an established Workspace volume disconnected.
            .NODEV, .NXIO, .AGAIN, .BUSY => return error.NotRegularFile,
            .NOTCONN, .NETDOWN, .NETUNREACH, .HOSTDOWN, .HOSTUNREACH, .TIMEDOUT => return error.Disconnected,
            else => return error.InputOutput,
        }
    };
    return .{ .handle = fd, .flags = .{ .nonblocking = true } };
}

/// std.Io maps Windows BAD_NETWORK_PATH/BAD_NETWORK_NAME to NetworkNotFound.
/// Other NTSTATUS values currently arrive as Unexpected and are ambiguous;
/// they remain ordinary I/O failures unless the ten-second deadline fires.
pub fn disconnectedError(err: anyerror) bool {
    const name = @errorName(err);
    inline for ([_][]const u8{
        "NetworkNotFound",  "NetworkDown",       "NetworkUnreachable",     "HostDown",
        "HostUnreachable",  "SocketUnconnected", "ConnectionDisconnected", "DeviceNotConnected",
        "VolumeDismounted", "TimedOut",
    }) |known| if (std.mem.eql(u8, name, known)) return true;
    return false;
}

/// Clears `O_NONBLOCK` from a regular file's handle. Windows handles were
/// opened synchronous and need nothing.
fn blocking(file: std.Io.File) OpenError!std.Io.File {
    if (builtin.os.tag == .windows) return file;
    const posix = std.posix;
    const current: usize = while (true) {
        const rc = posix.system.fcntl(file.handle, posix.F.GETFL, @as(usize, 0));
        switch (posix.errno(rc)) {
            .SUCCESS => break @intCast(rc),
            .INTR => continue,
            else => return error.InputOutput,
        }
    };
    const cleared = current & ~@as(usize, 1 << @bitOffsetOf(posix.O, "NONBLOCK"));
    while (true) switch (posix.errno(posix.system.fcntl(file.handle, posix.F.SETFL, cleared))) {
        .SUCCESS => break,
        .INTR => continue,
        else => return error.InputOutput,
    };
    return .{ .handle = file.handle, .flags = .{ .nonblocking = false } };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "only explicit disconnected errors interrupt a project instruction read" {
    try testing.expect(disconnectedError(error.NetworkNotFound));
    try testing.expect(disconnectedError(error.NetworkDown));
    try testing.expect(disconnectedError(error.VolumeDismounted));
    try testing.expect(!disconnectedError(error.InputOutput));
    try testing.expect(!disconnectedError(error.Unexpected));
    try testing.expect(!disconnectedError(error.NoDevice));
}

fn tmpPath(dir: std.testing.TmpDir, name: []const u8) ![]u8 {
    const root = try dir.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    return std.fs.path.join(testing.allocator, &.{ root, name });
}

test "only a regular file opens, and its handle reports what it is" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "AGENTS.md", .data = "Use tabs." });
    try tmp.dir.createDirPath(testing.io, "directory");
    const file_path = try tmpPath(tmp, "AGENTS.md");
    defer testing.allocator.free(file_path);
    const opened = try openRegular(testing.io, file_path);
    defer opened.file.close(testing.io);
    try testing.expect(!opened.file.flags.nonblocking);
    try testing.expectEqual(@as(u64, "Use tabs.".len), opened.stat.size);
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("Use tabs.", buffer[0..try opened.file.readPositionalAll(testing.io, &buffer, 0)]);

    const directory = try tmpPath(tmp, "directory");
    defer testing.allocator.free(directory);
    try testing.expectError(error.NotRegularFile, openRegular(testing.io, directory));
    const missing = try tmpPath(tmp, "missing.md");
    defer testing.allocator.free(missing);
    try testing.expectError(error.FileNotFound, openRegular(testing.io, missing));
}

test "a FIFO is closed unread instead of holding the opener" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(tmp, "AGENTS.md");
    defer testing.allocator.free(path);
    const path_z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(path_z);
    if (!makeFifo(path_z)) return error.SkipZigTest;
    // No writer exists: a blocking open would never return.
    try testing.expectError(error.NotRegularFile, openRegular(testing.io, path));
}

fn makeFifo(path: [:0]const u8) bool {
    if (builtin.os.tag == .linux) {
        const posix = std.posix;
        return posix.errno(std.os.linux.mknodat(posix.AT.FDCWD, path, posix.S.IFIFO | 0o600, 0)) == .SUCCESS;
    }
    if (!builtin.link_libc) return false;
    return mkfifo(path, 0o600) == 0;
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
