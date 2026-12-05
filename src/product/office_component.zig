//! The Office Python component shown in Settings. The Renderer can request
//! actions on a revision, never supply a package location or interpreter.
const std = @import("std");
const builtin = @import("builtin");

pub const target = switch (builtin.os.tag) {
    .macos => "macos-",
    .windows => "windows-",
    else => "unsupported-",
} ++ @tagName(builtin.cpu.arch);

pub const Spec = struct {
    layout: u8,
    version: []const u8,
    python: []const u8,
    target: []const u8,
    bytes: u64,
    installedBytes: u64,
    sha256: []const u8,
    indexSha256: []const u8,
    executable: []const u8,
    url: []const u8,
    notarized: bool,

    pub fn selected(a: std.mem.Allocator, manifest: []const u8, app_version: []const u8) !Spec {
        const entries = try std.json.parseFromSliceLeaky([]const Spec, a, manifest, .{});
        var selected_spec: ?Spec = null;
        for (entries) |entry| {
            if (!std.mem.eql(u8, entry.target, target)) continue;
            if (selected_spec != null or entry.layout != 1 or !std.mem.eql(u8, entry.version, app_version) or
                entry.bytes == 0 or entry.bytes > 128 * 1024 * 1024 or entry.installedBytes == 0 or entry.installedBytes > 512 * 1024 * 1024 or entry.sha256.len != 64 or entry.indexSha256.len != 64)
                return error.InvalidManifest;
            var hash: [32]u8 = undefined;
            _ = try std.fmt.hexToBytes(&hash, entry.sha256);
            _ = try std.fmt.hexToBytes(&hash, entry.indexSha256);
            const url = try std.fmt.allocPrint(a, "https://downloads.metask-ai.com/metawork/v{s}/office-python-{s}-{s}.tar.gz", .{ app_version, app_version, target });
            const executable = if (builtin.os.tag == .windows) "python/python.exe" else "OfficePython.app/Contents/MacOS/python3.13";
            if (!std.mem.eql(u8, entry.url, url) or !std.mem.eql(u8, entry.executable, executable)) return error.InvalidManifest;
            selected_spec = entry;
        }
        return selected_spec orelse error.UnsupportedTarget;
    }
};

pub const Phase = enum { not_installed, downloading, verifying, installing, ready, cancelled, failed, repair_required };
pub const Failure = enum { network, checksum, archive, no_space, storage, imports, signature };
pub const Action = enum { install, repair, reinstall, cancel };
pub const Snapshot = struct {
    phase: Phase = .not_installed,
    reason: ?Failure = null,
    revision: u32 = 1,
    version: []const u8,
    python: []const u8,
    bytes: u64,
    installedBytes: u64,
    received: u64 = 0,

    pub fn busy(self: Snapshot) bool {
        return switch (self.phase) {
            .downloading, .verifying, .installing => true,
            else => false,
        };
    }
    pub fn allows(self: Snapshot, action: Action) bool {
        return switch (action) {
            .cancel => self.busy(),
            .install => self.phase == .not_installed or self.phase == .cancelled or self.phase == .failed,
            .repair => self.phase == .repair_required,
            .reinstall => self.phase == .ready,
        };
    }
};

pub const TaskAction = enum { install, repair, cancel, decline, @"continue" };
pub const Ticket = struct {
    run: u64,
    id: [32]u8,
    decision: enum { waiting, declined, consumed } = .waiting,
};
pub const TaskCard = struct {
    run: u64,
    ticket: [32]u8,
    component: Snapshot,
};

pub const Host = struct {
    context: *anyopaque,
    describe_fn: *const fn (*anyopaque) Snapshot,
    take_changed_fn: *const fn (*anyopaque) bool,
    card_fn: *const fn (*anyopaque, u64) ?TaskCard,
    action_fn: *const fn (*anyopaque, u64, []const u8, u32, TaskAction) bool,
    restore_fn: *const fn (*anyopaque, u64, []const u8) void,
    change_fn: *const fn (*anyopaque, u32, Action) bool,
};
