//! Every directory directly inside MetaWork's data directory
//! (docs/data-storage.md, "放哪里"). The composition alone knows where the
//! data directory is; it hands each module the path of its own directory,
//! which only a registered one has.
//!
//! Registering a directory protects it. What the Agent may not write and
//! what a Task may not read without a person are both derived from this
//! table; there is no second list to keep in step.

const std = @import("std");
const fs = @import("metawork_fs_contract");

/// A tag is the directory's name on disk.
pub const Directory = enum {
    /// Configuration files that have not moved to `settings` yet
    /// (earlier_places.zig).
    account,
    agentcore,
    /// The Office Skills earlier releases published; deleted at start.
    @"builtin-office",
    /// What MetaWork can fetch again: the message cache.
    cache,
    components,
    /// The Native SDK's single-instance lock (macOS and Linux).
    data,
    drafts,
    faults,
    /// Where the Native SDK puts logs when all application data is kept in
    /// one directory; MetaWork's own are beside the data directory.
    logs,
    /// As `account`.
    mcp,
    memory,
    /// The copies of delivered files 0.3.11 kept; deleted at start
    /// (earlier_output_copies.zig).
    outputs,
    /// The images, video and audio the interface is showing, each copied for as
    /// long as it is (preview_resource.zig); what a crash left is deleted at
    /// start.
    previews,
    /// Every user configuration file (config_files.zig).
    settings,
    /// The installers Windows releases 0.3.3 to 0.3.8 downloaded; deleted at
    /// start (docs/transition-compatibility.md, "旧版本留下的程序目录").
    updates,
    workbench,
    workspaces,

    pub fn name(self: Directory) []const u8 {
        return @tagName(self);
    }
};

/// The one directory Tasks work in: the automatic Workspace system root.
pub const automatic_workspaces: Directory = .workspaces;

/// The directories closed to the Agent: every other one.
pub const protected = blk: {
    var list: []const Directory = &.{};
    for (std.enums.values(Directory)) |directory| {
        if (directory != automatic_workspaces) list = list ++ [_]Directory{directory};
    }
    break :blk list;
};

/// `directory`'s absolute path in the data directory `root`.
pub fn path(allocator: std.mem.Allocator, root: []const u8, directory: Directory) std.mem.Allocator.Error![]u8 {
    return std.fs.path.join(allocator, &.{ root, directory.name() });
}

/// The absolute path of every registered directory.
pub const Paths = std.EnumArray(Directory, []const u8);

/// The registered directories of the data directory `root`, each path owned
/// by the caller (`freePaths`).
pub fn paths(allocator: std.mem.Allocator, root: []const u8) std.mem.Allocator.Error!Paths {
    var result: Paths = .initFill("");
    errdefer freePaths(allocator, &result);
    for (std.enums.values(Directory)) |directory| result.set(directory, try path(allocator, root, directory));
    return result;
}

pub fn freePaths(allocator: std.mem.Allocator, owned: *Paths) void {
    for (owned.values) |value| allocator.free(value);
    owned.* = .initFill("");
}

/// Opens a registered directory, given its own absolute path, making it in
/// the existing data directory when missing. Follows no link. The caller
/// owns the handle.
pub fn open(io: std.Io, files: fs.Files, directory: []const u8, options: fs.OpenDirOptions) !std.Io.Dir {
    const name = std.fs.path.basename(directory);
    if (std.meta.stringToEnum(Directory, name) == null) return error.UnregisteredDirectory;
    const root = std.fs.path.dirname(directory) orelse return error.UnregisteredDirectory;
    const parent = try std.Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    defer parent.close(io);
    const created = try files.ensureDir(io, parent, name, null);
    created.close(io);
    return files.openDir(io, parent, name, options, null);
}

/// Files directly in the data directory, and each protected directory.
pub const deny_pattern_count = protected.len + 1;

/// The Agent's deny patterns for the data directory `root`: every file
/// directly in it, and everything inside each protected directory. Owned by
/// the caller, one allocation per pattern.
pub fn agentDenyPatterns(allocator: std.mem.Allocator, root: []const u8) std.mem.Allocator.Error![][]u8 {
    const patterns = try allocator.alloc([]u8, deny_pattern_count);
    var made: usize = 0;
    errdefer {
        for (patterns[0..made]) |pattern| allocator.free(pattern);
        allocator.free(patterns);
    }
    const base = std.mem.trimEnd(u8, root, "/\\");
    patterns[0] = try std.fmt.allocPrint(allocator, "{s}/*", .{base});
    made = 1;
    for (protected) |directory| {
        patterns[made] = try std.fmt.allocPrint(allocator, "{s}/{s}/**", .{ base, directory.name() });
        made += 1;
    }
    return patterns;
}

pub fn freePatterns(allocator: std.mem.Allocator, patterns: [][]u8) void {
    for (patterns) |pattern| allocator.free(pattern);
    allocator.free(patterns);
}

test "every registered directory is closed to the Agent but the automatic Workspaces" {
    const allocator = std.testing.allocator;
    const patterns = try agentDenyPatterns(allocator, "C:\\Data\\");
    defer freePatterns(allocator, patterns);
    try std.testing.expectEqualStrings("C:\\Data/*", patterns[0]);
    for (std.enums.values(Directory)) |directory| {
        const expected = try std.fmt.allocPrint(allocator, "C:\\Data/{s}/**", .{directory.name()});
        defer allocator.free(expected);
        var found = false;
        for (patterns) |pattern| found = found or std.mem.eql(u8, pattern, expected);
        try std.testing.expectEqual(directory != .workspaces, found);
    }
    try std.testing.expectEqual(std.enums.values(Directory).len, patterns.len);
}

test "only a registered directory opens, made in the data directory when missing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var engine: @import("metawork_fs_engine").Engine = undefined;
    engine.init(io);
    defer engine.deinit();
    const drafts = try path(std.testing.allocator, root, .drafts);
    defer std.testing.allocator.free(drafts);
    const opened = try open(io, engine.files(0), drafts, .{});
    opened.close(io);
    try std.testing.expectEqual(.directory, (try tmp.dir.statFile(io, "drafts", .{})).kind);
    const unknown = try std.fs.path.join(std.testing.allocator, &.{ root, "unregistered" });
    defer std.testing.allocator.free(unknown);
    try std.testing.expectError(error.UnregisteredDirectory, open(io, engine.files(0), unknown, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "unregistered", .{}));
}
