//! A separate process for the fs family's cross-process tests. Its engine is
//! the build's only one with fault points outside a test binary, so a crash
//! can be cut at any step boundary. The role comes from the environment:
//!
//! - hold: lock, print `locked`, unlock and print `unlocked` when stdin ends;
//! - try: lock once, print `locked` or the error name, unlock;
//! - wait: print `ready`, exit when stdin ends;
//! - crash: run METAWORK_FS_FIXTURE_OP and stop for good at
//!   METAWORK_FS_FIXTURE_STEP after printing `stopped`, for the parent to kill.

const std = @import("std");
const fs = @import("metawork_fs_contract");
const engine = @import("metawork_fs_engine");

pub const prefix = fs.Prefix.init("fixture");

var process_io: std.Io = undefined;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    process_io = io;
    const environment = init.environ_map;
    const role = environment.get("METAWORK_FS_FIXTURE_ROLE") orelse return error.MissingRole;
    if (std.mem.eql(u8, role, "wait")) {
        try say(io, "ready");
        awaitStdinEnd(io);
        return;
    }
    const path = environment.get("METAWORK_FS_FIXTURE_DIR") orelse return error.MissingDirectory;
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var instance: engine.Engine = undefined;
    instance.init(io);
    const files = instance.files(0);

    if (std.mem.eql(u8, role, "hold") or std.mem.eql(u8, role, "try")) {
        const held = files.lock(io, dir, prefix, null) catch |err| return say(io, @errorName(err));
        try say(io, "locked");
        if (std.mem.eql(u8, role, "hold")) awaitStdinEnd(io);
        files.unlock(io, held);
        return say(io, "unlocked");
    }
    if (!std.mem.eql(u8, role, "crash")) return error.UnknownRole;
    const step_name = environment.get("METAWORK_FS_FIXTURE_STEP") orelse return error.MissingStep;
    const step = std.meta.stringToEnum(fs.Step, step_name) orelse return error.UnknownStep;
    const op = environment.get("METAWORK_FS_FIXTURE_OP") orelse return error.MissingOp;
    engine.testing.arm(.{ .step = step, .action = .{ .observe = stop } });
    try run(io, files, dir, op);
    // The step was never reached.
    try say(io, "finished");
}

fn run(io: std.Io, files: fs.Files, dir: std.Io.Dir, op: []const u8) !void {
    if (std.mem.eql(u8, op, "replace")) return files.replace(io, dir, "target", prefix, "NEW", null);
    if (std.mem.eql(u8, op, "create")) return files.create(io, dir, "fresh", prefix, "NEW", null);
    if (std.mem.eql(u8, op, "commit")) {
        var staged = try files.stage(io, dir, prefix, null);
        try staged.file.writeStreamingAll(io, "STAGED");
        return files.commit(io, &staged, "target", .replace, null);
    }
    if (std.mem.eql(u8, op, "move")) return files.move(io, dir, "source", dir, "moved", .exclusive, null);
    if (std.mem.eql(u8, op, "remove")) return files.remove(io, dir, "victim", null);
    if (std.mem.eql(u8, op, "ensure_dir")) {
        const made = try files.ensureDir(io, dir, "made", null);
        made.close(io);
        return;
    }
    return error.UnknownOp;
}

/// Reports the boundary, then never returns: the parent kills this process
/// here, which is the crash under test.
fn stop(_: ?*anyopaque) void {
    say(process_io, "stopped") catch {};
    while (true) process_io.sleep(.fromSeconds(60), .awake) catch {};
}

fn say(io: std.Io, line: []const u8) !void {
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(io, line);
    try stdout.writeStreamingAll(io, "\n");
}

fn awaitStdinEnd(io: std.Io) void {
    var buffer: [64]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &buffer);
    while (true) _ = reader.interface.takeByte() catch return;
}
