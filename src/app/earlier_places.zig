//! Transition T7, registered as 小配置与消息缓存的新位置 in
//! docs/transition-compatibility.md: releases 0.1.0 to 0.3.10 kept the user
//! configuration files in four directories, and the message cache in the
//! data directory itself. The files are all in `settings` now
//! (config_files.zig), and the cache is in `cache`.
//!
//! Each launch, holding the data directory's lease and before any owner
//! opens its file, `resolve` renames every file that is still in its earlier
//! place. It reads none and replaces none, so a file in use, a full disk or
//! a crash at any point leaves each file whole in one of the two places.
//! What is there afterwards decides where a file is used in this launch,
//! never what a rename said:
//!
//! - it is in the new place: there. Only an earlier release run again leaves
//!   one in both, and what it wrote then is not used;
//! - it is surely not in the new place, and it is in the earlier one or that
//!   cannot be looked at: the earlier place, until a later launch;
//! - it is in neither: the new place, where its owner starts from nothing;
//! - the new place cannot be looked at: nowhere, in this launch. Taking the
//!   file for missing would write an empty one, which would hide the real
//!   one from every later launch.
//!
//! Set-aside copies move first, under their own names, which say whether the
//! user was told, and a file whose copies could not all move waits for them.
//! While a connector change is not finished, the connectors stay where they
//! are with it, also when it was to add the first one and there is no
//! connector file yet: MCP startup finishes it there, and the next launch
//! moves them. Anything else in the earlier directories stays: 0.3.10's
//! `mcp/.quarantine/`, which still counts as a copy (`hasQuarantine`), and
//! what an interrupted 0.3.10 recovery left.
//!
//! Remove when: with 正式版身份迁移 (identity_migration/), in the same
//! change: retiring old credentials looks at the earlier places too.
//! Upgrading from 0.3.10 or before after removal: install the last release
//! before the removal and open it until the files have moved: once, or twice
//! where a connector change was not finished.
//! Remove together: this file; its uses in config_files.zig and src/app.zig;
//! the directories `account` and `mcp` in data_directories.zig; its guard in
//! scripts/architecture-boundaries.test.mjs; its tests
//! (tests/product/config_upgrade_test.zig and "earlier places" in
//! identity_migration/tests.zig).
//! Left on users' machines after removal: whatever never moved, unread.

const std = @import("std");
const config_file = @import("config_file");
const fs = @import("metawork_fs_contract");
const data_directories = @import("data_directories.zig");

const Config = config_file.Config;
const File = config_file.File;
const Files = std.EnumArray(Config, anyerror!File);

const Earlier = struct { data_directories.Directory, []const u8 };

fn earlier(config: Config) ?Earlier {
    return switch (config) {
        .custom_models => .{ .account, "models.json" },
        .reasoning_efforts => .{ .account, "reasoning-efforts.json" },
        .connectors => .{ .mcp, "registry.json" },
        .connector_change => .{ .mcp, "transaction.json" },
        .scheduled_tasks => .{ .workbench, "scheduled-tasks.json" },
        .skill_enablement => .{ .workbench, "skill-enablement.json" },
        .skill_installations => .{ .workbench, "skill-management.json" },
        .automatic_workspaces => .{ .workbench, "automatic-workspace-root.store" },
        .memory => .{ .memory, "settings.json" },
        // Always in `settings`; and in no release before this one.
        .settings, .web_sites => null,
    };
}

/// Where `config`'s file was, for its set-aside copies that are still there.
pub fn directoryOf(directories: *const data_directories.Paths, config: Config) ?[]const u8 {
    return directories.get((earlier(config) orelse return null)[0]);
}

/// 0.3.10 set damaged connector files aside in a directory of their own, and
/// a start it did not finish left them half way there. Any of it means that
/// the connectors in use are not all the user had.
pub fn hasQuarantine(io: std.Io, directories: *const data_directories.Paths) !bool {
    return config_file.entryExists(io, directories.get(.mcp), ".quarantine");
}

/// Moves what can move and says in `places`, which holds every file in its
/// new place, where each one is used in this launch.
pub fn resolve(directories: *const data_directories.Paths, places: *Files) void {
    var waiting: std.EnumSet(Config) = .empty;
    for (std.enums.values(Config)) |config| {
        const old = earlierFile(directories, places, config) orelse continue;
        old.sweep();
        if (config == .memory) sweepSwitch(old);
        moveCopies(old, places.get(config) catch unreachable) catch waiting.insert(config);
    }
    const change = earlierFile(directories, places, .connector_change).?;
    const unfinished = change.exists() catch true;
    if (unfinished or waiting.contains(.connector_change)) waiting.insert(.connectors);
    for (std.enums.values(Config)) |config| {
        const old = earlierFile(directories, places, config) orelse continue;
        if (config != .connector_change) places.set(config, settle(old, places.get(config) catch unreachable, waiting.contains(config), unfinished and config == .connectors));
    }
    // The change in progress is always beside the connectors it changes.
    if (places.get(.connectors)) |connectors| {
        if (std.mem.eql(u8, connectors.directory, change.directory)) places.set(.connector_change, change);
    } else |err| places.set(.connector_change, err);
    // The data directory's lease does what this lock did.
    var lock = change;
    lock.name = ".registry.lock";
    lock.remove() catch {};
}

/// The message cache 0.3.10 kept in the data directory `root` itself, with
/// what SQLite and a damaged one left beside it. It is not moved: the new
/// one fills from MetaTeam again.
pub fn removeMessageCache(io: std.Io, files: fs.Files, root: []const u8) void {
    var dir = std.Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false }) catch return;
    defer dir.close(io);
    inline for (.{ "", ".quarantine" }) |state| inline for (.{ "-wal", "-shm", "" }) |part|
        files.remove(io, dir, "message.sqlite" ++ state ++ part, null) catch {};
}

fn earlierFile(directories: *const data_directories.Paths, places: *const Files, config: Config) ?File {
    const place = earlier(config) orelse return null;
    var file = places.get(config) catch unreachable;
    file.directory = directories.get(place[0]);
    file.name = place[1];
    return file;
}

/// `held`: the earlier place is in use even without `old` itself.
fn settle(old: File, new: File, waiting: bool, held: bool) anyerror!File {
    const here = old.exists() catch true;
    if (here and !waiting) move(old, old.name, new, new.name) catch {};
    if (try new.exists()) return new;
    return if (held or old.exists() catch true) old else new;
}

/// Releases wrote the memory switch under the memory store's own prefix.
fn sweepSwitch(old: File) void {
    var dir = std.Io.Dir.openDirAbsolute(old.io, old.directory, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dir.close(old.io);
    _ = old.files.sweep(old.io, dir, fs.Prefix.init("memory"));
}

fn moveCopies(old: File, new: File) !void {
    var storage: config_file.CopyName = undefined;
    while (try config_file.findCopy(old.io, old.directory, old.config, .any, &storage)) |name| try move(old, name, new, name);
}

fn move(old: File, from: []const u8, new: File, to: []const u8) !void {
    var source = try std.Io.Dir.openDirAbsolute(old.io, old.directory, .{ .follow_symlinks = false });
    defer source.close(old.io);
    var target = try std.Io.Dir.openDirAbsolute(old.io, new.directory, .{ .follow_symlinks = false });
    defer target.close(old.io);
    try old.files.move(old.io, source, from, target, to, .exclusive, null);
}
