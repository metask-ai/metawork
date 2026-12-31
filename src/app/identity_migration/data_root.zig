//! The macOS data root's move from the retired identity's directory to the
//! release one: `Application Support/MetaWork Dev` becomes
//! `Application Support/MetaWork/Data`, beside the Office dependencies, by
//! one rename on the same volume. It runs before anything creates the new
//! root, under the old root's lease, so no MetaWork uses either root while
//! it moves. Nothing is ever copied: a rename that fails is tried again at
//! the next launch. Windows keeps its data root and never runs this.
//!
//! Only an old root that exists can stop a launch. Without one, or when the
//! directories cannot even be examined, the step steps aside and startup
//! resolves the data root as it always does.
const std = @import("std");
const fs = @import("metawork_fs_contract");
const instance_lease = @import("../instance_lease.zig");
const record_api = @import("record.zig");
const faults_api = @import("faults.zig");
const settings_directory_name = @import("../data_directories.zig").Directory.settings.name();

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

pub const Deferral = struct {
    reason: enum {
        /// Another process kept the old root: an older MetaWork is running.
        legacy_running,
        /// The old root could not be leased, recorded or renamed.
        failed,
    },
    detail: ?anyerror = null,
};

/// What the step found and what it could not examine, for the log once it
/// is installed.
pub const Report = struct {
    outcome: Outcome,
    /// Why the directories could not be examined; the step then stepped
    /// aside.
    unexamined: ?anyerror = null,
};

/// How long to keep trying while another process holds the old root: an
/// older MetaWork that is quitting lets it go, and a second instance of this
/// version that started at the same time moves it.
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
    held: ?instance_lease.Lease = null,

    pub fn leases(self: *SystemLeases) Leases {
        return .{ .context = self, .acquire_fn = acquire, .release_fn = release };
    }

    fn acquire(context: *anyopaque, io: std.Io, root: []const u8) anyerror!bool {
        const self: *SystemLeases = @ptrCast(@alignCast(context));
        self.held = (try instance_lease.tryAcquire(io, root)) orelse return false;
        return true;
    }

    fn release(context: *anyopaque) void {
        const self: *SystemLeases = @ptrCast(@alignCast(context));
        if (self.held) |*lease| lease.deinit();
        self.held = null;
    }
};

pub fn prepare(allocator: std.mem.Allocator, io: std.Io, files: fs.Files, layout: Layout, wait: Wait) Report {
    var system: SystemLeases = .{};
    return prepareWith(allocator, io, files, layout, system.leases(), wait);
}

/// Any failure with an old root defers: the old root stays where it is,
/// whole, and nothing is created at the new location beyond its empty parent.
pub fn prepareWith(allocator: std.mem.Allocator, io: std.Io, files: fs.Files, layout: Layout, leases: Leases, wait: Wait) Report {
    var report: Report = .{ .outcome = .fresh };
    report.outcome = prepareSteps(allocator, io, files, layout, leases, wait, &report.unexamined, null) catch |err|
        .{ .deferred = .{ .reason = .failed, .detail = err } };
    return report;
}

const Roots = enum { neither, legacy_only, release_only, both };

pub fn prepareSteps(
    allocator: std.mem.Allocator,
    io: std.Io,
    files: fs.Files,
    layout: Layout,
    leases: Leases,
    wait: Wait,
    unexamined: *?anyerror,
    faults: ?*faults_api.Faults,
) !Outcome {
    var parent = std.Io.Dir.cwd().openDir(io, layout.parent, .{ .follow_symlinks = false }) catch |err| {
        if (err != error.FileNotFound) unexamined.* = err;
        return .fresh;
    };
    defer parent.close(io);
    const legacy_path = try std.fs.path.join(allocator, &.{ layout.parent, layout.legacy_name });
    defer allocator.free(legacy_path);

    var attempt: usize = 0;
    var failure: ?anyerror = null;
    while (true) : (attempt += 1) {
        switch (roots(io, parent, layout, unexamined)) {
            .neither => return .fresh,
            .release_only => return if (attempt == 0) .ready else .moved_by_another,
            .both => return .ready_beside_legacy,
            .legacy_only => {},
        }
        const acquired = leases.acquire_fn(leases.context, io, legacy_path) catch |err| blk: {
            // Gone or replaced between the look and the lease: look again.
            failure = err;
            break :blk false;
        };
        if (acquired) {
            defer leases.release_fn(leases.context);
            return moveHeld(allocator, io, files, parent, layout, legacy_path, unexamined, faults);
        }
        if (attempt >= wait.attempts) break;
        std.Io.sleep(io, .fromMilliseconds(wait.interval_ms), .awake) catch {};
    }
    // A last look: an instance of this version may just have finished.
    if (roots(io, parent, layout, unexamined) == .release_only) return .moved_by_another;
    if (failure) |err| return err;
    return .{ .deferred = .{ .reason = .legacy_running } };
}

fn roots(io: std.Io, parent: std.Io.Dir, layout: Layout, unexamined: *?anyerror) Roots {
    const legacy = isDirectory(io, parent, layout.legacy_name) catch |err| no: {
        unexamined.* = err;
        break :no false;
    };
    const release = releaseRootExists(io, parent, layout) catch |err| no: {
        unexamined.* = err;
        break :no false;
    };
    if (legacy) return if (release) .both else .legacy_only;
    return if (release) .release_only else .neither;
}

fn moveHeld(
    allocator: std.mem.Allocator,
    io: std.Io,
    files: fs.Files,
    parent: std.Io.Dir,
    layout: Layout,
    legacy_path: []const u8,
    unexamined: *?anyerror,
    faults: ?*faults_api.Faults,
) !Outcome {
    // The instance that held the lease may have moved the root just before
    // this one took the lease.
    switch (roots(io, parent, layout, unexamined)) {
        .legacy_only => {},
        .release_only => return .moved_by_another,
        .both => return .ready_beside_legacy,
        .neither => return .fresh,
    }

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
            // Every release that keeps the user settings in the Host makes
            // this directory at launch; only here is the root still as the
            // old release left it. A directory that cannot be examined does
            // not hold up the move: only what the user has not decided gets
            // filled in.
            const kept = isDirectory(io, legacy_dir, settings_directory_name) catch false;
            record.settings = if (kept) .not_needed else .pending;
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

fn releaseRootExists(io: std.Io, parent: std.Io.Dir, layout: Layout) !bool {
    // A file or a link in place of the release directory holds no root.
    if (!try isDirectory(io, parent, layout.release_name)) return false;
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
