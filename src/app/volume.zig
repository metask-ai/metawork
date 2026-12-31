//! Whether a directory is on this machine's own disk.
//!
//! Asking macOS about a volume whose server is gone can hang: callers do it
//! on a thread they can leave behind. Windows answers from the drive letter
//! alone.

const std = @import("std");
const builtin = @import("builtin");

pub const Kind = enum {
    local,
    /// On another machine, or on a file system that does not say it is local
    /// (a FUSE mount such as sshfs, on macOS).
    network,
    /// The system does not say.
    unknown,
};

/// `path` exists, or on Windows at least starts with its drive.
pub fn kindOf(path: []const u8) Kind {
    return platform.kindOf(path);
}

const platform = switch (builtin.os.tag) {
    .windows => windows_platform,
    .macos => macos_platform,
    else => struct {
        fn kindOf(_: []const u8) Kind {
            return .unknown;
        }
    },
};

const windows_platform = struct {
    extern "kernel32" fn GetDriveTypeW(root: [*:0]const u16) callconv(.winapi) u32;

    fn kindOf(path: []const u8) Kind {
        const slash = "/\\";
        if (path.len >= 2 and std.mem.indexOfScalar(u8, slash, path[0]) != null and std.mem.indexOfScalar(u8, slash, path[1]) != null) return .network;
        if (path.len < 2 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':') return .unknown;
        const root = [_:0]u16{ path[0], ':', '\\' };
        return driveKind(GetDriveTypeW(&root));
    }
};

/// `GetDriveTypeW`'s answers: removable, fixed, CD-ROM and RAM disks are the
/// machine's own.
fn driveKind(answer: u32) Kind {
    return switch (answer) {
        2, 3, 5, 6 => .local,
        4 => .network,
        else => .unknown, // 0, unknown; 1, no such root
    };
}

const macos_platform = struct {
    const mnt_local: u32 = 0x1000;

    /// `struct statfs` with 64-bit inodes, <sys/mount.h>.
    const Statfs = extern struct {
        bsize: u32,
        iosize: i32,
        blocks: u64,
        bfree: u64,
        bavail: u64,
        files: u64,
        ffree: u64,
        fsid: [2]i32,
        owner: u32,
        type: u32,
        flags: u32,
        fssubtype: u32,
        fstypename: [16]u8,
        mntonname: [1024]u8,
        mntfromname: [1024]u8,
        flags_ext: u32,
        reserved: [7]u32,
    };

    comptime {
        std.debug.assert(@sizeOf(Statfs) == 2168 and @offsetOf(Statfs, "flags") == 64);
    }

    const statfs = @extern(*const fn ([*:0]const u8, *Statfs) callconv(.c) c_int, .{
        .name = if (builtin.cpu.arch == .x86_64) "statfs$INODE64" else "statfs",
    });

    fn kindOf(path: []const u8) Kind {
        const path_z = std.posix.toPosixPath(path) catch return .unknown;
        var volume: Statfs = undefined;
        if (statfs(&path_z, &volume) != 0) return .unknown;
        return if (volume.flags & mnt_local != 0) .local else .network;
    }
};

const testing = std.testing;

test "volume: this machine's disk is local, and what is not there is unknown" {
    if (builtin.os.tag != .windows and builtin.os.tag != .macos) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try testing.expectEqual(Kind.local, kindOf(root));
    if (builtin.os.tag == .windows) {
        try testing.expectEqual(Kind.network, kindOf("\\\\server\\share"));
        try testing.expectEqual(Kind.network, kindOf("//server/share"));
        try testing.expectEqual(Kind.unknown, kindOf("\\rooted"));
    } else {
        try testing.expectEqual(Kind.local, kindOf("/"));
        try testing.expectEqual(Kind.unknown, kindOf("/nonexistent-volume/x"));
    }
}

test "volume: a mapped drive is the network, and an unanswered letter is not local" {
    for ([_]struct { u32, Kind }{
        .{ 0, .unknown }, .{ 1, .unknown }, .{ 2, .local }, .{ 3, .local }, .{ 4, .network }, .{ 5, .local }, .{ 6, .local }, .{ 7, .unknown },
    }) |case| try testing.expectEqual(case[1], driveKind(case[0]));
}
