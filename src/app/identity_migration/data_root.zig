//! The macOS data root's move from the retired identity's directory to the
//! release one: `Application Support/MetaWork Dev` becomes
//! `Application Support/MetaWork/Data`, beside the Office dependencies, by
//! one rename on the same volume. It runs before anything creates the new
//! root, under the old root's lease, so no MetaWork uses either root while
//! it moves. Nothing is ever copied: a rename that fails is tried again at
//! the next launch. Windows keeps its data root and never runs this.
const std = @import("std");
const fs = @import("metawork_fs_contract");
const single_instance = @import("../single_instance_coordinator.zig");
const record_api = @import("record.zig");
const faults_api = @import("faults.zig");

pub const Layout = struct {
    /// The absolute directory both roots live in:
    /// `~/Library/Application Support`.
    parent: []const u8,
    legacy_name: []const u8,
    /// The release directory, which also holds the Office dependencies.
    release_name: []const u8,
    release_subdirectory: []const u8,
};

pub const Outcome = union(enum) {
    /// Neither root exists: a first launch; startup creates the new root.
    fresh,
    /// The new root already is the data root.
    ready,
    /// Both exist. The new root is the data root; the old one is left as it
    /// is and never read.
    ready_beside_legacy,
    /// Renamed now, under the old root's lease.
    moved,
    /// Another instance held the old root and the new root appeared
    /// meanwhile: an instance of this version moved it.
    moved_by_another,
    /// Not now. Nothing was created at the new location.
    deferred: Deferral,
};

pub const Deferral = enum {
    /// Another process kept the old root: an older MetaWork is running.
    legacy_running,
    /// The old root could not be leased, recorded or renamed.
    failed,
};

/// How long to watch for the new root while another process holds the old
/// one, so a second instance of this version follows the first instead of
/// reporting an older version.
pub const Wait = struct {
    attempts: usize = 30,
    interval_ms: i64 = 100,
};

/// The old root's lease. Production holds the real data-root lease
/// (`SystemLeases`); a test on a platform whose renames refuse a directory
/// with open handles inside stands in for it.
pub const Leases = struct {
    context: *anyopaque,
    /// False when another process holds it.
    acquire_fn: *const fn (*anyopaque, std.Io, []const u8) anyerror!bool,
    release_fn: *const fn (*anyopaque) void,
};

pub const SystemLeases = struct {
    held: ?single_instance.DirectoryLease = null,

    pub fn leases(self: *SystemLeases) Leases {
        return .{ .context = self, .acquire_fn = acquire, .release_fn = release };
    }

    fn acquire(context: *anyopaque, io: std.Io, root: []const u8) anyerror!bool {
        const self: *SystemLeases = @ptrCast(@alignCast(context));
        self.held = (try single_instance.tryLeaseDirectory(io, root)) orelse return false;
        return true;
    }

    fn release(context: *anyopaque) void {
        const self: *SystemLeases = @ptrCast(@alignCast(context));
        if (self.held) |*lease| lease.release();
        self.held = null;
    }
};

pub fn prepare(allocator: std.mem.Allocator, io: std.Io, files: fs.Files, layout: Layout, wait: Wait) Outcome {
    var system: SystemLeases = .{};
    return prepareWith(allocator, io, files, layout, system.leases(), wait);
}

/// Any failure defers: the old root stays where it is, whole, and nothing
/// is created at the new location beyond its empty parent.
pub fn prepareWith(allocator: std.mem.Allocator, io: std.Io, files: fs.Files, layout: Layout, leases: Leases, wait: Wait) Outcome {
    return prepareSteps(allocator, io, files, layout, leases, wait, null) catch .{ .deferred = .failed };
}

pub fn prepareSteps(
    allocator: std.mem.Allocator,
    io: std.Io,
    files: fs.Files,
    layout: Layout,
    leases: Leases,
    wait: Wait,
    faults: ?*faults_api.Faults,
) !Outcome {
    var parent = std.Io.Dir.cwd().openDir(io, layout.parent, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .fresh,
        else => return err,
    };
    defer parent.close(io);
    const legacy_exists = try isDirectory(io, parent, layout.legacy_name);
    if (try releaseRootExists(io, parent, layout))
        return if (legacy_exists) .ready_beside_legacy else .ready;
    if (!legacy_exists) return .fresh;

    const legacy_path = try std.fs.path.join(allocator, &.{ layout.parent, layout.legacy_name });
    defer allocator.free(legacy_path);
    if (!try leases.acquire_fn(leases.context, io, legacy_path)) return awaitMove(io, parent, layout, wait);
    defer leases.release_fn(leases.context);
    // The instance that held the lease may have moved the root just before
    // this one took the lease of a directory it then found gone.
    if (try releaseRootExists(io, parent, layout)) return .moved_by_another;

    // The record goes first: once the root has moved, only it knows where
    // the root was.
    {
        var legacy_dir = try files.openDir(io, parent, layout.legacy_name, .{}, null);
        defer legacy_dir.close(io);
        const canonical_legacy = try std.Io.Dir.realPathFileAbsoluteAlloc(io, legacy_path, allocator);
        defer allocator.free(canonical_legacy);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        record_api.sweep(io, files, legacy_dir);
        var record = (record_api.read(arena.allocator(), io, files, legacy_dir) catch |err| switch (err) {
            error.Unreadable => blk: {
                try record_api.setAside(io, files, legacy_dir, faults);
                break :blk null;
            },
            else => return err,
        }) orelse record_api.Record{};
        if (record.old_root == null) {
            record.old_root = canonical_legacy;
            record.paths = .pending;
            record.completed = false;
            try record_api.write(allocator, io, files, legacy_dir, record, faults);
        }
    }

    try faults_api.step(faults);
    var release_dir = try files.ensureDir(io, parent, layout.release_name, null);
    defer release_dir.close(io);
    try faults_api.step(faults);
    try files.move(io, parent, layout.legacy_name, release_dir, layout.release_subdirectory, .exclusive, null);
    return .moved;
}

fn awaitMove(io: std.Io, parent: std.Io.Dir, layout: Layout, wait: Wait) !Outcome {
    for (0..wait.attempts) |_| {
        if (try releaseRootExists(io, parent, layout)) return .moved_by_another;
        std.Io.sleep(io, .fromMilliseconds(wait.interval_ms), .awake) catch {};
    }
    if (try releaseRootExists(io, parent, layout)) return .moved_by_another;
    return .{ .deferred = .legacy_running };
}

fn releaseRootExists(io: std.Io, parent: std.Io.Dir, layout: Layout) !bool {
    var release_dir = parent.openDir(io, layout.release_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer release_dir.close(io);
    return isDirectory(io, release_dir, layout.release_subdirectory);
}

/// A symbolic link or a file in place of a root is no root: it is never
/// followed, renamed or replaced.
fn isDirectory(io: std.Io, dir: std.Io.Dir, name: []const u8) !bool {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return stat.kind == .directory;
}
