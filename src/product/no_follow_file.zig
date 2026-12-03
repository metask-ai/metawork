const std = @import("std");
const builtin = @import("builtin");

/// Zig 0.16's Windows no-follow open returns an asynchronous handle but
/// leaves File.flags at its blocking default. Keep the fix at the open.
pub fn open(dir: std.Io.Dir, io: std.Io, path: []const u8, comptime options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
    if (options.follow_symlinks) @compileError("a no-follow file requires follow_symlinks = false");
    var file = try dir.openFile(io, path, options);
    if (builtin.os.tag == .windows) file.flags.nonblocking = true;
    return file;
}

pub fn openAbsolute(io: std.Io, path: []const u8, comptime options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
    std.debug.assert(std.fs.path.isAbsolute(path));
    return open(.cwd(), io, path, options);
}
