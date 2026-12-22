//! Every directory directly inside MetaWork's data directory
//! (docs/data-storage.md, "放哪里").
//!
//! Registering a directory protects it. What the Agent may not write and
//! what a Task may not read without a person are both derived from this
//! table; there is no second list to keep in step.

const std = @import("std");

/// A tag is the directory's name on disk.
pub const Directory = enum {
    account,
    agentcore,
    /// The Office Skills earlier releases published; left on disk.
    @"builtin-office",
    components,
    /// The Native SDK's single-instance lock (macOS and Linux).
    data,
    drafts,
    faults,
    /// Where the Native SDK puts logs when all application data is kept in
    /// one directory; MetaWork's own are beside the data directory.
    logs,
    mcp,
    memory,
    settings,
    /// The installers Windows releases 0.3.3 to 0.3.8 downloaded; left on
    /// disk (docs/transition-compatibility.md, "旧更新器的下载目录").
    updates,
    @"web-sites",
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
