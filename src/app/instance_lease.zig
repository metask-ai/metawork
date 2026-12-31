//! The data-root lease: an exclusive lock on `.metawork-instance.lock` in
//! the canonical data root, released by the operating system when the
//! process ends. It is the only authority to write the data root. The Native
//! SDK's single-instance ownership only hands later launches to the primary;
//! the lease still decides alone, so an older MetaWork that knows nothing of
//! the SDK, or an SDK that fell back to running without ownership, never
//! makes two writers.
//!
//! Besides ownership the lease file carries the startup and exit marker
//! (fault.zig), and the macOS identity migration takes it on the retired
//! data root to learn whether an older version still runs there: that is why
//! the file keeps the name every earlier version used.

const builtin = @import("builtin");
const std = @import("std");

pub const lock_file_name = ".metawork-instance.lock";

pub const Lease = struct {
    io: std.Io,
    dir: std.Io.Dir,
    file: std.Io.File,
    /// This call made the file. Every release makes it at its first launch
    /// and none removes it, so before this one no MetaWork used the data root.
    created: bool,

    pub fn deinit(self: *Lease) void {
        self.file.close(self.io);
        self.dir.close(self.io);
        self.* = undefined;
    }
};

/// Null when another process holds the lease on `canonical_root`.
pub fn tryAcquire(io: std.Io, canonical_root: []const u8) !?Lease {
    if (!std.fs.path.isAbsolute(canonical_root)) return error.InvalidDataRoot;
    const dir = std.Io.Dir.openDirAbsolute(io, canonical_root, .{
        .follow_symlinks = false,
    }) catch return error.DataRootUnavailable;
    errdefer dir.close(io);
    var created = false;
    const file = openOrCreateLock(io, dir, &created) catch |err| switch (err) {
        error.WouldBlock => {
            dir.close(io);
            return null;
        },
        else => return error.LeaseUnavailable,
    };
    return .{ .io = io, .dir = dir, .file = file, .created = created };
}

/// How long a new primary waits for the lease. A previous primary may still
/// be closing its files after it gave up the SDK's ownership.
pub const wait_ms = 3000;
const retry_interval_ms = 50;

/// Like `tryAcquire`, but tries again until `timeout_ms` has passed.
pub fn acquireWithin(io: std.Io, canonical_root: []const u8, timeout_ms: u32) !?Lease {
    const end = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(timeout_ms) });
    while (true) {
        if (try tryAcquire(io, canonical_root)) |lease| return lease;
        if (std.Io.Clock.Timestamp.now(io, .awake).compare(.gte, end)) return null;
        try io.sleep(.fromMilliseconds(retry_interval_ms), .awake);
    }
}

fn openOrCreateLock(io: std.Io, dir: std.Io.Dir, created: *bool) !std.Io.File {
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
    const file = dir.createFile(io, lock_file_name, .{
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
    created.* = true;
    return file;
}

fn privateFilePermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
}

test "instance lease rejects a second writer and recovers after close" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var first = (try tryAcquire(std.testing.io, root)) orelse return error.UnexpectedOccupiedLease;
    try std.testing.expect((try tryAcquire(std.testing.io, root)) == null);
    // The first launch on a data root makes the file; no later one does.
    try std.testing.expect(first.created);
    first.deinit();
    var second = (try tryAcquire(std.testing.io, root)) orelse return error.UnexpectedOccupiedLease;
    try std.testing.expect(!second.created);
    second.deinit();
}

test "instance lease refuses a relative root" {
    try std.testing.expectError(error.InvalidDataRoot, tryAcquire(std.testing.io, "relative"));
}

const DelayedRelease = struct {
    io: std.Io,
    lease: *Lease,

    fn run(self: *@This()) void {
        self.io.sleep(.fromMilliseconds(100), .awake) catch return;
        self.lease.deinit();
    }
};

test "instance lease waits for a closing holder, and gives up on one that stays" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var held = (try tryAcquire(io, root)) orelse return error.UnexpectedOccupiedLease;
    try std.testing.expect((try acquireWithin(io, root, 150)) == null);

    var release: DelayedRelease = .{ .io = io, .lease = &held };
    const thread = try std.Thread.spawn(.{}, DelayedRelease.run, .{&release});
    var waited = (try acquireWithin(io, root, wait_ms)) orelse {
        thread.join();
        return error.LeaseNotRecovered;
    };
    thread.join();
    waited.deinit();
}
