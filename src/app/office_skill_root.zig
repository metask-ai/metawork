//! The built-in Skill root the application ships beside its executable.
//!
//! The installer places `skills/office/SKILL.md` in the application's
//! resources: `Contents/Resources` on macOS, `resources` next to `bin` on
//! Windows. A development build installs the same file at the same place
//! relative to its executable, so both read one layout. Nothing is written:
//! the files change only with the application.
//!
//! A root that is missing or incomplete is an error for the caller to log;
//! the caller then hands Product no built-in root at all, because a root
//! that does not exist blocks the whole Skill catalog.
const std = @import("std");
const builtin = @import("builtin");

const resources_directory = if (builtin.os.tag == .macos) "Resources" else "resources";
pub const skills_directory = "skills";
/// Every file the root must hold, relative to it.
pub const required_files = [_][]const u8{"office/SKILL.md"};

/// The canonical path of the built-in Skill root for this executable.
pub fn resolve(allocator: std.mem.Allocator, io: std.Io) ![:0]u8 {
    const executable_directory = try std.process.executableDirPathAlloc(io, allocator);
    defer allocator.free(executable_directory);
    return resolveFrom(allocator, io, executable_directory);
}

/// The built-in Skill root beside an executable in `executable_directory`.
pub fn resolveFrom(allocator: std.mem.Allocator, io: std.Io, executable_directory: []const u8) ![:0]u8 {
    const root = try std.fs.path.resolve(allocator, &.{ executable_directory, "..", resources_directory, skills_directory });
    defer allocator.free(root);
    var directory = try std.Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    defer directory.close(io);
    for (required_files) |name| {
        const file = try directory.openFile(io, name, .{ .follow_symlinks = false });
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.size == 0) return error.InvalidSkillResource;
    }
    return directory.realPathFileAlloc(io, ".", allocator);
}

test "built-in Skill root resolves beside the executable and rejects an incomplete layout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app/bin");
    const base = try tmp.dir.realPathFileAlloc(io, "app", allocator);
    defer allocator.free(base);
    const bin = try std.fs.path.join(allocator, &.{ base, "bin" });
    defer allocator.free(bin);

    try std.testing.expectError(error.FileNotFound, resolveFrom(allocator, io, bin));

    const office = resources_directory ++ "/" ++ skills_directory ++ "/office";
    try tmp.dir.createDirPath(io, "app/" ++ office);
    try std.testing.expectError(error.FileNotFound, resolveFrom(allocator, io, bin));

    try tmp.dir.writeFile(io, .{ .sub_path = "app/" ++ office ++ "/SKILL.md", .data = "" });
    try std.testing.expectError(error.InvalidSkillResource, resolveFrom(allocator, io, bin));

    try tmp.dir.writeFile(io, .{ .sub_path = "app/" ++ office ++ "/SKILL.md", .data = "---\nname: office\n---\n" });
    const root = try resolveFrom(allocator, io, bin);
    defer allocator.free(root);
    const expected = try tmp.dir.realPathFileAlloc(io, "app/" ++ resources_directory ++ "/" ++ skills_directory, allocator);
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, root);
}
