//! The Office Python component: its locked inputs and its state. Callers
//! request actions on a revision, never supply a package location or an
//! interpreter.
const std = @import("std");
const builtin = @import("builtin");

pub const target = switch (builtin.os.tag) {
    .macos => "macos-",
    .windows => "windows-",
    else => "unsupported-",
} ++ @tagName(builtin.cpu.arch);

pub const Input = struct {
    name: []const u8,
    bytes: u64,
    sha256: []const u8,
    mirror: []const u8,
    upstream: []const u8,
};

const File = struct { bytes: u64, sha256: []const u8, url: []const u8 };
const Platform = struct { runtime: []const u8, wheels: []const []const u8, installedBytes: u64, indexSha256: []const u8 };
const Lock = struct {
    schema: u8,
    python: []const u8,
    upstreamRelease: []const u8,
    inputs: std.json.ArrayHashMap(File),
    targets: std.json.ArrayHashMap(Platform),
};

/// The download site keeps each upstream original under its own name, in
/// paths that name neither the application nor the component.
pub const mirror_runtime_prefix = "https://downloads.metask-ai.com/python/cpython/";
pub const mirror_wheel_prefix = "https://downloads.metask-ai.com/python/wheels/";
pub const runtime_prefix = "https://github.com/astral-sh/python-build-standalone/releases/download/";
pub const wheel_prefix = "https://files.pythonhosted.org/packages/";

pub const Spec = struct {
    version: []const u8,
    python: []const u8,
    bytes: u64,
    installedBytes: u64,
    sha256: []const u8,
    indexSha256: []const u8,
    executable: []const u8,
    site: []const u8,
    inputs: []const Input,

    pub fn selected(a: std.mem.Allocator, raw: []const u8) !Spec {
        const lock = try std.json.parseFromSliceLeaky(Lock, a, raw, .{});
        if (lock.schema != 2) return error.InvalidManifest;
        const platform = lock.targets.map.get(target) orelse return error.UnsupportedTarget;
        if (platform.wheels.len == 0 or platform.wheels.len > 32 or platform.installedBytes == 0 or platform.installedBytes > 512 * 1024 * 1024) return error.InvalidManifest;
        var digest: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&digest, platform.indexSha256);
        if (platform.indexSha256.len != 64) return error.InvalidManifest;
        const files = try a.alloc(Input, 1 + platform.wheels.len);
        var sum: u64 = 0;
        var identity = std.crypto.hash.sha2.Sha256.init(.{});
        identity.update("office-runtime/2/");
        identity.update(target);
        for (files, 0..) |*input, i| {
            const name = if (i == 0) platform.runtime else platform.wheels[i - 1];
            if (name.len == 0 or name.len > 200) return error.InvalidManifest;
            for (name) |c| if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-+_.", c) != null)) return error.InvalidManifest;
            const file = lock.inputs.map.get(name) orelse return error.InvalidManifest;
            if (file.bytes == 0 or file.bytes > 128 * 1024 * 1024 or file.sha256.len != 64 or
                !std.mem.startsWith(u8, file.url, if (i == 0) runtime_prefix else wheel_prefix) or
                !std.mem.endsWith(u8, name, if (i == 0) "-install_only_stripped.tar.gz" else ".whl")) return error.InvalidManifest;
            _ = try std.fmt.hexToBytes(&digest, file.sha256);
            identity.update(&.{0});
            identity.update(name);
            identity.update(&digest);
            input.* = .{ .name = name, .bytes = file.bytes, .sha256 = file.sha256, .upstream = file.url, .mirror = try mirrorUrl(a, if (i == 0) mirror_runtime_prefix else mirror_wheel_prefix, name) };
            sum += file.bytes;
        }
        const patch = std.mem.lastIndexOfScalar(u8, lock.python, '.') orelse return error.InvalidManifest;
        const series = lock.python[0..patch];
        const windows = builtin.os.tag == .windows;
        return .{
            .version = try std.fmt.allocPrint(a, "{s}+{s}", .{ lock.python, lock.upstreamRelease }),
            .python = lock.python,
            .bytes = sum,
            .inputs = files,
            .installedBytes = platform.installedBytes,
            .indexSha256 = platform.indexSha256,
            .sha256 = try a.dupe(u8, &std.fmt.bytesToHex(identity.finalResult(), .lower)),
            .executable = if (windows) "python/python.exe" else try std.mem.concat(a, u8, &.{ "python/bin/python", series }),
            .site = if (windows) "python/Lib/site-packages" else try std.mem.concat(a, u8, &.{ "python/lib/python", series, "/site-packages" }),
        };
    }
};

/// The site path of a locked file name, percent-encoded as upstream writes
/// it: `+` becomes `%2B`. Names hold only letters, digits and `-+_.`.
fn mirrorUrl(a: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, prefix);
    for (name) |c| if (c == '+') try out.appendSlice(a, "%2B") else try out.append(a, c);
    return out.toOwnedSlice(a);
}

pub fn isMirror(url: []const u8) bool {
    return std.mem.startsWith(u8, url, mirror_runtime_prefix) or std.mem.startsWith(u8, url, mirror_wheel_prefix);
}

pub const Phase = enum { not_installed, downloading, verifying, installing, ready, cancelled, failed, repair_required };
/// Why an installation stopped. `timeout` is a local step that ran past its
/// limit; `blocked` is the system refusing to run the interpreter.
pub const Failure = enum { network, checksum, archive, no_space, storage, imports, blocked, timeout };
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
