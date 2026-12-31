//! After a start, looks for the shared sessions whose making a crash may have
//! cut short: the history named them before AgentCore was asked for them. One
//! the shared directory was read not to have is given up; the Task and its
//! draft stay (docs/product-architecture.md, "共享会话").
//!
//! It looks at the disk on a thread of its own and only when there is such a
//! session. A directory that cannot be read says nothing.

const std = @import("std");
const agent = @import("metawork_agent");
const product_control = @import("metawork_product_control");
const shared_sessions = @import("shared_sessions.zig");
const thread_start = @import("metawork_thread");

const Presence = product_control.SharedSessionPresence;

/// Opening a directory takes about half a megabyte of stack on Windows.
const stack_bytes: usize = 2 * 1024 * 1024;

pub const Check = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    decision: *shared_sessions.Decision,
    wake: agent.EventReadyNotifier,
    sessions: []product_control.UnmadeSession,
    found: []Presence,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),

    /// `self` stays null when there is nothing to look for, or no memory to
    /// look with: the next start looks again.
    pub fn start(self: *?Check, allocator: std.mem.Allocator, io: std.Io, decision: *shared_sessions.Decision, control: *const product_control.Runtime, wake: agent.EventReadyNotifier) void {
        const sessions = control.unmadeSharedSessions(allocator) catch return;
        if (sessions.len == 0) return allocator.free(sessions);
        const found = allocator.alloc(Presence, sessions.len) catch return allocator.free(sessions);
        @memset(found, .unknown);
        self.* = .{ .allocator = allocator, .io = io, .decision = decision, .wake = wake, .sessions = sessions, .found = found };
        self.*.?.thread = thread_start.spawn(.{ .stack_size = stack_bytes }, look, .{&self.*.?}) catch {
            self.*.?.free();
            self.* = null;
            return;
        };
    }

    fn look(self: *Check) void {
        const shared = shared_sessions.Decision.settleShared(self.decision);
        const root = shared_sessions.Decision.realRoot(self.decision);
        if (shared != null) if (root) |directory| for (self.sessions, self.found) |*session, *result| {
            // Another directory than the one it was to be made in says nothing.
            const same = agent.saved_change.sameDirectory(self.allocator, self.io, directory, session.root) catch .unsaid;
            if (same == .yes) result.* = presence(self.io, directory, &session.session_id);
        };
        self.done.store(true, .release);
        // One already on its way brings the main thread here as well.
        _ = self.wake.notify_fn(self.wake.context);
    }

    /// Main thread. Takes what was found, once there is anything.
    pub fn finish(self: *?Check, control: *product_control.Runtime) void {
        const check = &(self.* orelse return);
        if (!check.done.load(.acquire)) return;
        for (check.sessions, check.found) |*session, result| control.settleUnmadeSharedSession(session, result);
        stop(self);
    }

    pub fn stop(self: *?Check) void {
        const check = &(self.* orelse return);
        if (check.thread) |thread| thread.join();
        check.free();
        self.* = null;
    }

    fn free(self: *Check) void {
        for (self.sessions) |session| self.allocator.free(session.root);
        self.allocator.free(self.sessions);
        self.allocator.free(self.found);
    }
};

/// Whether the shared directory `root` has a Conversation saved under `id`, in
/// whichever project: AgentCore keeps one at
/// `projects/<project>/<id>/transcript.jsonl`. `absent` only when every place
/// it could be in was read.
pub fn presence(io: std.Io, root: []const u8, id: []const u8) Presence {
    var directory = std.Io.Dir.openDirAbsolute(io, root, .{}) catch return .unknown;
    defer directory.close(io);
    var projects = directory.openDir(io, "projects", .{ .iterate = true }) catch |err| return if (err == error.FileNotFound) .absent else .unknown;
    defer projects.close(io);
    var entries = projects.iterate();
    while (entries.next(io) catch return .unknown) |entry| {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const name = std.fmt.bufPrint(&buffer, "{s}" ++ std.fs.path.sep_str ++ "{s}" ++ std.fs.path.sep_str ++ "transcript.jsonl", .{ entry.name, id }) catch return .unknown;
        projects.access(io, name, .{}) catch |err| switch (err) {
            // Also what a file beside the projects answers.
            error.FileNotFound => continue,
            else => return .unknown,
        };
        return .present;
    }
    return .absent;
}

test "shared sessions: one is absent only from a directory that was read" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const id = "0123456789abcdef01234567";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const missing = try std.fs.path.join(allocator, &.{ root, "missing" });
    defer allocator.free(missing);
    try std.testing.expectEqual(.unknown, presence(io, missing, id));
    // Nothing was ever saved in it.
    try std.testing.expectEqual(.absent, presence(io, root, id));
    // A crash right after the session was made leaves its lock file alone.
    try tmp.dir.createDirPath(io, "projects/one/" ++ id);
    try tmp.dir.writeFile(io, .{ .sub_path = "projects/one/" ++ id ++ "/session.lock", .data = "" });
    try tmp.dir.createDirPath(io, "projects/two/fedcba9876543210fedcba98");
    try tmp.dir.writeFile(io, .{ .sub_path = "projects/two/fedcba9876543210fedcba98/transcript.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "projects/note.txt", .data = "" });
    try std.testing.expectEqual(.absent, presence(io, root, id));
    try tmp.dir.createDirPath(io, "projects/three/" ++ id);
    try tmp.dir.writeFile(io, .{ .sub_path = "projects/three/" ++ id ++ "/transcript.jsonl", .data = "{}\n" });
    try std.testing.expectEqual(.present, presence(io, root, id));
}
