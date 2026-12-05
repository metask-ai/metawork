//! The built-in catalog reads the same installed files in development and distribution.
const std = @import("std");
const builtin = @import("builtin");

pub fn resolve(a: std.mem.Allocator, io: std.Io) ![:0]u8 {
    const exe = try std.process.executableDirPathAlloc(io, a);
    defer a.free(exe);
    const root = try std.fs.path.resolve(a, &.{ exe, "..", if (builtin.os.tag == .macos) "Resources" else "resources", "skills" });
    defer a.free(root);
    const dir = try std.Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    defer dir.close(io);
    inline for (.{ "office/SKILL.md", "office/references/docx.md", "office/references/pptx.md", "office/references/xlsx.md" }) |name| {
        const entry = try dir.openFile(io, name, .{ .follow_symlinks = false });
        defer entry.close(io);
        const stat = try entry.stat(io);
        if (stat.kind != .file or stat.size == 0) return error.InvalidSkillResource;
    }
    return dir.realPathFileAlloc(io, ".", a);
}
