//! Transition T8, registered as 0.3.11 留下的成果副本 in
//! docs/transition-compatibility.md: 0.3.11 kept a copy of what each Run left
//! in the files it delivered, in `<data>/outputs/<task>/<sha256>`. A delivered
//! file is only the file in the Workspace now, and nothing reads a copy.
//!
//! `directory` is what the storage cleaner deletes at each start, whole and
//! by its name (storage_cleanup.zig). Everything in it was written by 0.3.11,
//! so nothing in it is looked at first; a link is deleted, never followed.
//! What cannot be deleted is logged and tried again at the next start. Until
//! it is gone the directory stays registered (data_directories.zig), so it
//! stays closed to the Agent.
//!
//! Remove when: two more releases are out after the first one without the
//! copies.
//! Upgrading from 0.3.11 after removal: nothing changes, but `outputs` stays
//! on the machine, unread and no longer closed to the Agent.
//! Remove together: this file; its use in src/app.zig; the directory `outputs`
//! in data_directories.zig; its guard in
//! scripts/architecture-boundaries.test.mjs.

const std = @import("std");
const app_paths = @import("paths.zig");

pub fn directory(paths: *const app_paths.Paths) []const u8 {
    return paths.directory(.outputs);
}

// ---------------------------------------------------------------- tests

const builtin = @import("builtin");
const log = @import("metawork_log_contract");
const storage_cleanup = @import("storage_cleanup.zig");
const Fixture = @import("stores.zig").testing.Fixture;
const testing = std.testing;
const io = std.testing.io;

/// The user's data directory as 0.3.11 left it, a Workspace beside it, and
/// one start's cleaner over it at a time.
const Site = struct {
    temporary: std.testing.TmpDir,
    fixture: Fixture,
    records: log.testing.Records,

    const report = "workspace/report.docx";
    const copy_1 = "01" ** 32;
    const copy_2 = "ab" ** 32;

    fn init(self: *Site) !void {
        self.temporary = std.testing.tmpDir(.{});
        errdefer self.temporary.cleanup();
        try self.fixture.init(&self.temporary);
        self.records = .{ .only = .@"storage.cleanup_failed" };
        try self.write(report, "the user's file");
    }

    fn deinit(self: *Site) void {
        self.fixture.deinit();
        self.temporary.cleanup();
    }

    fn write(self: *Site, path: []const u8, data: []const u8) !void {
        const file = try self.temporary.dir.createDirPathOpen(io, std.fs.path.dirnamePosix(path).?, .{});
        defer file.close(io);
        try file.writeFile(io, .{ .sub_path = std.fs.path.basenamePosix(path), .data = data });
    }

    /// The files 0.3.11 wrote: copies of two Tasks, one cleared since.
    fn writeCopies(self: *Site) !void {
        try std.Io.Dir.cwd().createDirPath(io, directory(&self.fixture.paths));
        const copies = try self.openCopies();
        defer copies.close(io);
        for ([_][]const u8{ "7", "12" }) |task| try copies.createDirPath(io, task);
        try copies.writeFile(io, .{ .sub_path = "7/" ++ copy_1, .data = "first" });
        try copies.writeFile(io, .{ .sub_path = "7/" ++ copy_2 ++ ".cleared", .data = "" });
        try copies.writeFile(io, .{ .sub_path = "12/" ++ copy_2, .data = "second" });
    }

    fn openCopies(self: *Site) !std.Io.Dir {
        return std.Io.Dir.openDirAbsolute(io, directory(&self.fixture.paths), .{});
    }

    /// What a start does with the directory, history or none.
    fn clean(self: *Site) !void {
        const retired = [_][]const u8{directory(&self.fixture.paths)};
        var cleaner: storage_cleanup.Cleaner = .{
            .allocator = testing.allocator,
            .io = io,
            .log_sink = self.records.sink(),
            .places = .{
                .agentcore = self.fixture.paths.directory(.agentcore),
                .workspaces = self.fixture.paths.automaticWorkspaceSystemRoot(),
                .retired = &retired,
            },
        };
        cleaner.start(null);
        try cleaner.finishForTest();
    }

    fn expectCopies(self: *Site, there: bool) !void {
        const found = if (std.Io.Dir.accessAbsolute(io, directory(&self.fixture.paths), .{})) |_| true else |err| switch (err) {
            error.FileNotFound => false,
            else => return err,
        };
        try testing.expectEqual(there, found);
        // Whatever became of them, the user's file is as it was.
        var buffer: [32]u8 = undefined;
        try testing.expectEqualStrings("the user's file", try self.temporary.dir.readFile(io, report, &buffer));
    }
};

test "storage cleanup deletes the copies 0.3.11 left, whatever else is among them" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();
    try site.writeCopies();
    {
        const copies = try site.openCopies();
        defer copies.close(io);
        // A copy that was being written, and names 0.3.11 never gave.
        try copies.writeFile(io, .{ .sub_path = "7/.outputs-0123456789abcdef.tmp", .data = "half" });
        try copies.writeFile(io, .{ .sub_path = "notes.txt", .data = "?" });
        try copies.createDirPath(io, "not a task/更深");
        try copies.writeFile(io, .{ .sub_path = "not a task/更深/年度 报告 (1).docx", .data = "?" });
        const read_only = try copies.openFile(io, "12/" ++ Site.copy_2, .{ .mode = .read_write });
        defer read_only.close(io);
        try read_only.setPermissions(io, if (builtin.os.tag == .windows)
            @enumFromInt(@as(u32, @bitCast(std.os.windows.FILE.ATTRIBUTE{ .READONLY = true })))
        else
            .fromMode(0o400));
    }
    const workspace = try std.fs.path.join(testing.allocator, &.{ site.fixture.root, "workspace" });
    defer testing.allocator.free(workspace);
    const inner = try std.fs.path.join(testing.allocator, &.{ directory(&site.fixture.paths), "7", "linked" });
    defer testing.allocator.free(inner);
    try storage_cleanup.linkForTest(workspace, inner);
    try site.expectCopies(true);
    // Twice: with nothing left there is nothing to do, and nothing fails.
    for (0..2) |_| {
        try site.clean();
        try site.expectCopies(false);
        try testing.expectEqual(0, site.records.count);
    }
}

test "storage cleanup deletes only the link where the copies of 0.3.11 are one" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();
    const workspace = try std.fs.path.join(testing.allocator, &.{ site.fixture.root, "workspace" });
    defer testing.allocator.free(workspace);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(directory(&site.fixture.paths)).?);
    try storage_cleanup.linkForTest(workspace, directory(&site.fixture.paths));
    try site.expectCopies(true);
    try site.clean();
    try site.expectCopies(false);
    try testing.expectEqual(0, site.records.count);
}

test "storage cleanup says so when a copy of 0.3.11 is in use, and deletes it at the next start" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();
    try site.writeCopies();
    {
        const copies = try site.openCopies();
        defer copies.close(io);
        const held: Held = try .hold(copies);
        defer held.release(copies);
        try site.clean();
        try site.expectCopies(true);
    }
    try testing.expectEqual(1, site.records.count);
    try site.records.expect(0, .@"storage.cleanup_failed", .warn, .{
        .leftover = "retired",
        .@"error" = if (builtin.os.tag == .windows) "FileBusy" else "AccessDenied",
        .origin = "environment",
    });
    try site.clean();
    try site.expectCopies(false);
    try testing.expectEqual(1, site.records.count);
}

/// What keeps a copy from being deleted: another program has it open
/// (Windows), or its directory may not be changed.
const Held = if (builtin.os.tag == .windows) struct {
    handle: std.os.windows.HANDLE,

    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?std.os.windows.HANDLE) callconv(.winapi) std.os.windows.HANDLE;

    fn hold(copies: std.Io.Dir) !Held {
        const path = try copies.realPathFileAlloc(io, "7/" ++ Site.copy_1, testing.allocator);
        defer testing.allocator.free(path);
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(testing.allocator, path);
        defer testing.allocator.free(wide);
        // GENERIC_READ, FILE_SHARE_READ, OPEN_EXISTING: it cannot be deleted.
        const handle = CreateFileW(wide.ptr, 0x8000_0000, 1, null, 3, 0, null);
        if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.TestUnexpectedResult;
        return .{ .handle = handle };
    }

    fn release(self: Held, _: std.Io.Dir) void {
        std.os.windows.CloseHandle(self.handle);
    }
} else struct {
    fn hold(copies: std.Io.Dir) !Held {
        try copies.setFilePermissions(io, "7", .fromMode(0o500), .{});
        if (copies.deleteFile(io, "7/" ++ Site.copy_1)) |_| {
            // A privileged process can bypass the mode bits.
            copies.setFilePermissions(io, "7", .fromMode(0o700), .{}) catch {};
            return error.SkipZigTest;
        } else |_| return .{};
    }

    fn release(_: Held, copies: std.Io.Dir) void {
        copies.setFilePermissions(io, "7", .fromMode(0o700), .{}) catch {};
    }
};
