//! Deletes from the data directory what nothing uses any more
//! (docs/data-storage.md, "删"), on a thread of its own: what AgentCore kept
//! for a deleted Task's Session, a deleted Task's automatic Workspace
//! directory while it is empty, and what earlier releases left behind.
//!
//! All of it is best effort. A failure is logged and nothing else waits or
//! fails with it; what quitting or a failure leaves, `start` finds again by
//! comparing the directories with the history. Links are deleted, never
//! followed.

const std = @import("std");
const log = @import("metawork_log_contract");
const product_control = @import("metawork_product_control");
const product_task = @import("metawork_product_task");
const product_workspace = @import("metawork_product_workspace");
const thread_start = @import("metawork_thread");

const CleanupKeeps = product_control.CleanupKeeps;

/// Where AgentCore keeps one directory per Session, named by the Session's
/// id, under the state root it is given (doc/AGENTCORE_BINARY_ABI.md). The
/// state root's other files, `models.toml` among them, are beside it.
const sessions_directory = [_][]const u8{ "agentcore", "sessions" };

/// Opening a directory takes about half a megabyte of stack on Windows.
const stack_bytes: usize = 2 * 1024 * 1024;

/// What a failure is logged as.
const Leftover = enum { session, workspace, retired };

const Job = struct { leftover: Leftover, path: []u8 };

/// Absolute paths, borrowed until `shutdown`.
pub const Places = struct {
    /// AgentCore's state root.
    agentcore: []const u8,
    /// The default automatic Workspace location. One a person chose is never
    /// gone through.
    workspaces: ?[]const u8,
    /// Directories only earlier releases used.
    retired: []const []const u8,
};

pub const Cleaner = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    log_sink: ?log.Sink,
    places: Places,
    thread: ?std.Thread = null,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    /// Under `mutex`.
    pending: std.ArrayList(Job) = .empty,
    quit: bool = false,

    /// Lists what the last start or a deleted Task left, before any Session
    /// opens, and deletes it in the background. `keeps` is null when the
    /// history does not say everything that is in use: then only what earlier
    /// releases left goes.
    pub fn start(self: *Cleaner, keeps: ?CleanupKeeps) void {
        std.debug.assert(self.thread == null);
        for (self.places.retired) |path| self.add(.retired, &.{path});
        if (keeps) |known| {
            self.listSessions(known.session_ids) catch |err| self.failed(.session, err);
            if (known.workspace_keys) |keys| self.listWorkspaces(keys) catch |err| self.failed(.workspace, err);
        }
        self.thread = thread_start.spawn(.{ .stack_size = stack_bytes }, run, .{self}) catch |err| {
            self.failed(.retired, err);
            return self.clear();
        };
    }

    /// Lets the deletion underway finish and leaves the rest to the next start.
    pub fn shutdown(self: *Cleaner) void {
        if (self.thread) |thread| {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.quit = true;
                self.condition.signal(self.io);
            }
            thread.join();
            self.thread = null;
        }
        self.clear();
    }

    pub fn port(self: *Cleaner) product_control.CleanupPort {
        return .{ .context = self, .remove_session_fn = removeSession, .remove_workspace_fn = removeWorkspace };
    }

    fn removeSession(context: *anyopaque, id: product_task.SessionId) void {
        const self: *Cleaner = @ptrCast(@alignCast(context));
        if (self.thread != null) self.addSession(id);
    }

    fn removeWorkspace(context: *anyopaque, path: []const u8) void {
        const self: *Cleaner = @ptrCast(@alignCast(context));
        if (self.thread != null) self.add(.workspace, &.{path});
    }

    fn addSession(self: *Cleaner, id: product_task.SessionId) void {
        self.add(.session, &.{ self.places.agentcore, sessions_directory[0], sessions_directory[1], &id });
    }

    fn listSessions(self: *Cleaner, keep: []const product_task.SessionId) !void {
        const path = try std.fs.path.join(self.allocator, &.{ self.places.agentcore, sessions_directory[0], sessions_directory[1] });
        defer self.allocator.free(path);
        const directory = try self.openListed(path) orelse return;
        defer directory.close(self.io);
        var entries = directory.iterate();
        while (try entries.next(self.io)) |entry| {
            const id = product_task.parseSessionId(entry.name) orelse continue;
            if (entry.kind == .directory and !contains(keep, id)) self.addSession(id);
        }
    }

    fn listWorkspaces(self: *Cleaner, keep: []const product_workspace.AutomaticKey) !void {
        const path = self.places.workspaces orelse return;
        const directory = try self.openListed(path) orelse return;
        defer directory.close(self.io);
        var entries = directory.iterate();
        while (try entries.next(self.io)) |entry| {
            const key = product_workspace.parseAutomaticKey(entry.name) orelse continue;
            if (entry.kind == .directory and !contains(keep, key)) self.add(.workspace, &.{ path, &key });
        }
    }

    fn openListed(self: *Cleaner, path: []const u8) !?std.Io.Dir {
        return std.Io.Dir.openDirAbsolute(self.io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }

    fn contains(keep: anytype, name: std.meta.Elem(@TypeOf(keep))) bool {
        for (keep) |kept| if (std.mem.eql(u8, &kept, &name)) return true;
        return false;
    }

    fn add(self: *Cleaner, leftover: Leftover, parts: []const []const u8) void {
        const path = std.fs.path.join(self.allocator, parts) catch |err| return self.failed(leftover, err);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.pending.append(self.allocator, .{ .leftover = leftover, .path = path }) catch |err| {
            self.allocator.free(path);
            return self.failed(leftover, err);
        };
        self.condition.signal(self.io);
    }

    fn clear(self: *Cleaner) void {
        for (self.pending.items) |job| self.allocator.free(job.path);
        self.pending.deinit(self.allocator);
        self.pending = .empty;
    }

    fn run(self: *Cleaner) void {
        while (self.next()) |job| {
            defer self.allocator.free(job.path);
            self.delete(job) catch |err| self.failed(job.leftover, err);
        }
    }

    fn next(self: *Cleaner) ?Job {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.pending.items.len == 0 and !self.quit) self.condition.waitUncancelable(self.io, &self.mutex);
        return if (self.quit) null else self.pending.pop();
    }

    fn delete(self: *Cleaner, job: Job) !void {
        switch (job.leftover) {
            .session, .retired => try std.Io.Dir.cwd().deleteTree(self.io, job.path),
            // The system refuses while there is anything in it, a hidden
            // file included. Nothing is looked at first.
            .workspace => std.Io.Dir.deleteDirAbsolute(self.io, job.path) catch |err| switch (err) {
                error.DirNotEmpty, error.FileNotFound => {},
                else => return err,
            },
        }
    }

    /// Stops the cleaner once it has taken everything it was asked to delete.
    pub fn finishForTest(self: *Cleaner) !void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            const left = self.pending.items.len;
            self.mutex.unlock(self.io);
            if (left == 0) break;
            try self.io.sleep(.fromMilliseconds(1), .awake);
        }
        self.shutdown();
    }

    fn failed(self: *Cleaner, leftover: Leftover, err: anyerror) void {
        if (self.log_sink) |sink| sink.record(.warn, .@"storage.cleanup_failed", .{
            .leftover = leftover,
            .@"error" = err,
            .origin = log.storageFailureOrigin(err),
        });
    }
};

// ---------------------------------------------------------------- tests

const builtin = @import("builtin");
const history_store = @import("history_store.zig");
const Fixture = @import("stores.zig").testing.Fixture;
const Start = @import("stores.zig").testing.Start;
const shared_sessions = @import("shared_sessions.zig");
const testing = std.testing;
const io = std.testing.io;

const session_1 = "0123456789abcdef01234567";
const session_2 = "abcdef0123456789abcdef01";
const orphan_session = "00112233445566778899aabb";
const key_1 = "0123456789abcdef";
const key_2 = "fedcba9876543210";
const orphan_key = "00112233aabbccdd";

/// A data directory, its cleaner and one start over it at a time.
pub const Site = struct {
    temporary: std.testing.TmpDir,
    fixture: Fixture,
    retired: [2][]const u8,
    cleaner: Cleaner,
    records: log.testing.Records = .{ .only = .@"storage.cleanup_failed" },

    pub fn init(self: *Site) !void {
        self.temporary = std.testing.tmpDir(.{});
        errdefer self.temporary.cleanup();
        try self.fixture.init(&self.temporary);
        self.records = .{ .only = .@"storage.cleanup_failed" };
        self.retired = .{ self.fixture.paths.directory(.updates), self.fixture.paths.directory(.@"builtin-office") };
    }

    pub fn deinit(self: *Site) void {
        self.fixture.deinit();
        self.temporary.cleanup();
    }

    /// What App does once Product Control has read the history.
    fn startCleaner(self: *Site, control: *product_control.Runtime) !void {
        self.cleaner = .{
            .allocator = testing.allocator,
            .io = io,
            .log_sink = self.records.sink(),
            .places = .{
                .agentcore = self.fixture.paths.directory(.agentcore),
                .workspaces = self.fixture.paths.automaticWorkspaceSystemRoot(),
                .retired = &self.retired,
            },
        };
        const keeps = try control.cleanupKeeps(testing.allocator);
        defer if (keeps) |value| value.deinit(testing.allocator);
        self.cleaner.start(keeps);
        control.setCleanupPort(self.cleaner.port());
    }

    fn stopCleaner(self: *Site, control: *product_control.Runtime) !void {
        control.setCleanupPort(null);
        try self.cleaner.finishForTest();
    }

    /// One start that does nothing but clean up.
    fn cleanOnce(self: *Site) !void {
        var start: Start = undefined;
        try start.start(&self.fixture);
        defer start.stop();
        try self.startCleaner(start.control);
        try self.stopCleaner(start.control);
    }

    pub const Saved = struct {
        session: ?[]const u8 = null,
        key: ?[]const u8 = null,
        /// A directory the user chose, in place of an automatic Workspace.
        chosen: ?[]const u8 = null,
    };

    /// A history whose Tasks, from 1 up, have these checkpoints and
    /// Workspaces, from 2 up. `failed` adds a Task that could not be read.
    pub fn writeHistory(self: *Site, saved: []const Saved, failed: bool) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var state = try history_store.testHistory(a, saved.len, 1, "words");
        const workspaces = try a.alloc(product_task.history.WorkspaceWire, saved.len + 1);
        workspaces[0] = state.workspaces[0];
        for (saved, workspaces[1..], @constCast(state.tasks), 2..) |entry, *workspace, *task, id| {
            workspace.* = if (entry.chosen) |root| .{ .id = id, .epoch = 1, .kind = "manual", .display_name = "Chosen", .visible = true, .recent_order = id, .canonical_root = root } else .{ .id = id, .epoch = 1, .kind = "automatic", .display_name = "Automatic workspace", .visible = false, .recent_order = 0, .canonical_root = if (entry.key) |key|
                try std.fs.path.join(a, &.{ self.fixture.paths.automaticWorkspaceSystemRoot().?, key })
            else
                try std.fmt.allocPrint(a, "{s}-{d}", .{ self.fixture.paths.automaticWorkspaceSystemRoot().?, id }) };
            task.workspace_id = id;
            task.workspace_root = workspace.canonical_root;
            if (entry.session) |session| {
                const blob = (try self.fixture.writeBlobs(task.id)).checkpoint;
                task.checkpoint_anchor = "available";
                task.checkpoint = .{
                    .blob = .{ .generation = blob.generation, .byte_size = blob.byte_size, .digest = try a.dupe(u8, &std.fmt.bytesToHex(blob.digest, .lower)) },
                    .session = .{ .logical_session_id = session, .last_run_id = 1, .last_compact_id = 0, .model = "model" },
                    .anchor = .{ .terminal = .{ .kind = "run", .id = 1 }, .binding_epoch = 1 },
                };
            }
        }
        state.workspaces = workspaces;
        state.next_workspace_id = workspaces.len + 1;
        state.next_workspace_recent_order = workspaces.len + 1;
        var failures = [_]product_task.history.TaskFailureWire{.{ .task_id = 300, .recent_order = 300, .reason = "payload_checksum" }};
        if (failed) {
            state.failures = &failures;
            state.next_task_id = 301;
            state.next_task_recent_order = 301;
        }
        const workbench = self.fixture.paths.workbenchDir();
        try std.Io.Dir.cwd().createDirPath(io, workbench);
        var store = try history_store.Store.init(io, testing.allocator, workbench);
        defer store.deinit();
        var published = (try store.load(testing.allocator, 1)).?;
        published.deinit();
        var candidate: product_task.history.Candidate = .{ .value = state };
        try testing.expectEqual(product_task.history.Commit.committed, store.commit(&candidate, true));
    }

    fn sessions(self: *Site) ![]u8 {
        return std.fs.path.join(testing.allocator, &.{ self.fixture.paths.directory(.agentcore), "agentcore", "sessions" });
    }

    /// What AgentCore leaves for a Session with one long result.
    fn makeSession(self: *Site, id: []const u8) !void {
        const root = try self.sessions();
        defer testing.allocator.free(root);
        try makeFile(root, id, "tool-results/sha256/0011.blob");
    }

    fn hasSession(self: *Site, id: []const u8) !bool {
        const root = try self.sessions();
        defer testing.allocator.free(root);
        return exists(root, id);
    }

    fn makeWorkspace(self: *Site, key: []const u8) !void {
        const path = try std.fs.path.join(testing.allocator, &.{ self.fixture.paths.automaticWorkspaceSystemRoot().?, key });
        defer testing.allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(io, path);
    }

    fn hasWorkspace(self: *Site, key: []const u8) !bool {
        return exists(self.fixture.paths.automaticWorkspaceSystemRoot().?, key);
    }

    pub fn makeFile(root: []const u8, directory: []const u8, name: []const u8) !void {
        const path = try std.fs.path.join(testing.allocator, &.{ root, directory, name });
        defer testing.allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "kept words" });
    }

    fn exists(root: []const u8, name: []const u8) !bool {
        const path = try std.fs.path.join(testing.allocator, &.{ root, name });
        defer testing.allocator.free(path);
        std.Io.Dir.accessAbsolute(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }
};

/// A link to a directory. Windows needs no privilege for a junction.
pub fn linkForTest(target: []const u8, path: []const u8) !void {
    if (builtin.os.tag != .windows) return std.Io.Dir.symLinkAbsolute(io, target, path, .{ .is_directory = true });
    const result = try std.process.run(testing.allocator, io, .{
        .argv = &.{ "cmd.exe", "/d", "/c", "mklink", "/J", path, target },
        .create_no_window = true,
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expect(result.term == .exited and result.term.exited == 0);
}

test "storage cleanup deletes with a Task its long results and its empty Workspace, and nothing of another's" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();
    try site.writeHistory(&.{ .{ .session = session_1, .key = key_1 }, .{ .session = session_2, .key = key_2 } }, false);
    for ([_][]const u8{ session_1, session_2 }) |id| try site.makeSession(id);
    for ([_][]const u8{ key_1, key_2 }) |key| try site.makeWorkspace(key);
    try Site.makeFile(site.fixture.paths.automaticWorkspaceSystemRoot().?, key_2, ".hidden");
    try Site.makeFile(site.fixture.paths.directory(.agentcore), ".", "models.toml");
    var start: Start = undefined;
    try start.start(&site.fixture);
    defer start.stop();
    try site.startCleaner(start.control);
    // What serves from a Workspace is told before its directory goes.
    const Served = struct {
        stopped: std.ArrayList([]const u8) = .empty,
        fn revoke(context: *anyopaque, root: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.stopped.append(testing.allocator, testing.allocator.dupe(u8, std.fs.path.basename(root)) catch unreachable) catch unreachable;
        }
    };
    var served: Served = .{};
    defer {
        for (served.stopped.items) |name| testing.allocator.free(name);
        served.stopped.deinit(testing.allocator);
    }
    start.control.setWorkspaceRevocation(.{ .context = &served, .revoke_fn = Served.revoke });
    // A Session that opens after the start is no one's leftover.
    try site.makeSession(orphan_session);
    try testing.expect(try site.hasSession(session_1) and try site.hasWorkspace(key_1));
    try start.control.deleteTask(1);
    try start.control.deleteTask(2);
    try testing.expect(!start.control.draftsTaskExists(1) and !start.control.draftsTaskExists(2));
    try site.stopCleaner(start.control);
    try testing.expectEqual(@as(usize, 2), served.stopped.items.len);
    for ([_][]const u8{ key_1, key_2 }, served.stopped.items) |key, name| try testing.expectEqualStrings(key, name);
    try testing.expect(!try site.hasSession(session_1) and !try site.hasSession(session_2));
    try testing.expect(!try site.hasWorkspace(key_1));
    // One hidden file is enough to keep a directory.
    try testing.expect(try site.hasWorkspace(key_2 ++ "/.hidden"));
    try testing.expect(try site.hasSession(orphan_session));
    try testing.expect(try Site.exists(site.fixture.paths.directory(.agentcore), "models.toml"));
    try testing.expectEqual(0, site.records.count);
}

test "storage cleanup deletes nothing for a checkpoint whose Session id is not one" {
    // Two of these would name the Session's directory all the same, on
    // Windows and by way of its parent; the last names every Session's.
    for ([_][]const u8{ "0123456789ABCDEF01234567", "x/../" ++ session_1, ".." }) |id| {
        var site: Site = undefined;
        try site.init();
        defer site.deinit();
        try site.writeHistory(&.{.{ .session = id }}, false);
        try site.makeSession(session_1);
        var start: Start = undefined;
        try start.start(&site.fixture);
        defer start.stop();
        // Not `startCleaner`: at start, the directory is nobody's.
        try site.startCleaner(start.control);
        try site.stopCleaner(start.control);
        try testing.expect(!try site.hasSession(session_1));
        try site.makeSession(session_1);
        site.cleaner.quit = false;
        site.cleaner.start(null);
        start.control.setCleanupPort(site.cleaner.port());
        try start.control.deleteTask(1);
        try testing.expect(!start.control.draftsTaskExists(1));
        try site.stopCleaner(start.control);
        try testing.expect(try site.hasSession(session_1));
    }
}

test "storage cleanup finishes at the next start what quitting left, and keeps what the history names" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();
    try site.writeHistory(&.{ .{ .session = session_1, .key = key_1 }, .{ .session = session_2, .key = key_2 } }, false);
    for ([_][]const u8{ session_1, session_2 }) |id| try site.makeSession(id);
    const unrelated = [_][]const u8{ "0123456789abcdef0123456", "0123456789abcdef012345678", "saved" };
    for (unrelated) |name| try site.makeSession(name);
    for ([_][]const u8{ key_1, key_2, orphan_key }) |key| try site.makeWorkspace(key);
    const other_names = [_][]const u8{ "0123456789abcde", "00112233aabbccdd00112233aabbccdd", "notes" };
    for (other_names) |name| try site.makeWorkspace(name);
    {
        // The deletion is committed and the app is gone before its files are.
        var start: Start = undefined;
        try start.start(&site.fixture);
        defer start.stop();
        try start.control.deleteTask(1);
    }
    try testing.expect(try site.hasSession(session_1) and try site.hasWorkspace(key_1));
    try site.cleanOnce();
    try testing.expect(!try site.hasSession(session_1) and try site.hasSession(session_2));
    for (unrelated) |name| try testing.expect(try site.hasSession(name));
    try testing.expect(!try site.hasWorkspace(key_1) and !try site.hasWorkspace(orphan_key));
    // Empty, and still the Workspace of Task 2.
    try testing.expect(try site.hasWorkspace(key_2));
    for (other_names) |name| try testing.expect(try site.hasWorkspace(name));
    try testing.expectEqual(0, site.records.count);
}

test "storage cleanup leaves the shared sessions alone, wherever sharing may put them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var site: Site = undefined;
    try site.init();
    defer site.deinit();
    try site.writeHistory(&.{ .{ .session = session_1, .key = key_1 }, .{ .session = session_2, .key = key_2 } }, false);
    const core = site.fixture.paths.directory(.agentcore);
    const root = site.fixture.root;
    // What the window settles on, for every kind of
    // build and every way to name the directory.
    const Settled = struct {
        fn directory(a: std.mem.Allocator, s: *Site, kind: @FieldType(shared_sessions.Decision.Inputs, "kind"), metask_home: ?[]const u8) !?[]const u8 {
            var environment = std.process.Environ.Map.init(a);
            try environment.put("HOME", try std.fs.path.join(a, &.{ s.fixture.root, "home" }));
            // A development build is asked to follow it.
            if (metask_home) |value| for ([_][]const u8{ "METASK_HOME", "METAWORK_DEV_METASK_HOME" }) |name| try environment.put(name, value);
            const data_root = std.fs.path.dirname(s.fixture.paths.directory(.agentcore)).?;
            const decision = shared_sessions.Decision.begin(testing.allocator, io, .{
                .kind = kind,
                .environment = &environment,
                .describe = shared_sessions.answerFrom(&environment),
                .core_directory = s.fixture.paths.directory(.agentcore),
                .data_root = data_root,
                .sink = null,
                .limit_ms = 60_000,
            }) orelse return error.NothingDecided;
            defer {
                shared_sessions.waitForThread(decision);
                decision.release();
            }
            const shared = shared_sessions.Decision.settleShared(decision) orelse return null;
            return try a.dupe(u8, shared.given);
        }
    };
    try std.Io.Dir.cwd().createDirPath(io, core);
    const elsewhere = try std.fs.path.join(arena, &.{ root, "elsewhere" });
    var shared: std.ArrayList([]const u8) = .empty;
    try shared.append(arena, (try Settled.directory(arena, &site, .development, null)).?);
    try testing.expectEqualStrings(shared.items[0], (try Settled.directory(arena, &site, .automation, null)).?);
    try shared.append(arena, (try Settled.directory(arena, &site, .release, null)).?);
    try shared.append(arena, (try Settled.directory(arena, &site, .release, elsewhere)).?);
    try testing.expectEqualStrings(shared.items[0], try shared_sessions.isolatedDirectory(arena, core));
    try testing.expectEqualStrings(shared.items[1], try std.fs.path.join(arena, &.{ root, "home", ".metask", "sessions" }));
    try testing.expectEqualStrings(shared.items[2], try std.fs.path.join(arena, &.{ elsewhere, "sessions" }));
    // METASK_HOME in the data directory, by its path or through a link, is
    // never shared. The first of these would share the very directory that is
    // cleaned up. An automation build does not follow it at all.
    const linked = try std.fs.path.join(arena, &.{ root, "linked" });
    try linkForTest(core, linked);
    var inside: std.ArrayList([]const u8) = .empty;
    try inside.appendSlice(arena, &.{ try std.fs.path.join(arena, &.{ core, sessions_directory[0] }), std.fs.path.dirname(core).?, linked, try std.fs.path.join(arena, &.{ linked, sessions_directory[0] }) });
    for (site.fixture.paths.directories.values) |path| try inside.append(arena, path);
    for (inside.items) |metask_home| for ([_]@FieldType(shared_sessions.Decision.Inputs, "kind"){ .development, .release, .automation }) |kind| {
        errdefer std.debug.print("METASK_HOME={s}\n", .{metask_home});
        const settled = try Settled.directory(arena, &site, kind, metask_home);
        if (kind == .automation) try testing.expectEqualStrings(shared.items[0], settled.?) else try testing.expectEqual(null, settled);
    };

    // Saved sessions as AgentCore lays them out, and by their id alone: a
    // deleted Task's, one the history names and one it does not.
    const project = "projects/0011223344556677/";
    const ids = [_][]const u8{ session_1, session_2, orphan_session };
    for (shared.items) |directory| for (ids) |id| for ([_][]const u8{ project, "" }) |place| {
        const name = try std.mem.concat(arena, u8, &.{ place, id });
        for ([_][]const u8{ "transcript.jsonl", "tool-results/sha256/0011.blob" }) |file| try Site.makeFile(directory, name, file);
    };
    // The copies 0.3.11 kept of delivered files go whole, and a link among
    // them to the shared sessions leads the cleaner nowhere.
    const copies = site.fixture.paths.directory(.outputs);
    site.retired[0] = copies;
    try Site.makeFile(copies, "1", "01" ** 32);
    for (shared.items, 0..) |directory, index|
        try linkForTest(directory, try std.fmt.allocPrint(arena, "{s}{c}1{c}linked-{d}", .{ copies, std.fs.path.sep, std.fs.path.sep, index }));
    // The long results of Sessions that are not shared go as before: one at
    // this start, one with its Task.
    for ([_][]const u8{ session_1, orphan_session }) |id| try site.makeSession(id);
    var start: Start = undefined;
    try start.start(&site.fixture);
    defer start.stop();
    try site.startCleaner(start.control);
    try start.control.deleteTask(1);
    try site.stopCleaner(start.control);
    for ([_][]const u8{ session_1, orphan_session }) |id| try testing.expect(!try site.hasSession(id));
    try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, copies, .{}));
    for (shared.items) |directory| for (ids) |id| for ([_][]const u8{ project, "" }) |place| {
        for ([_][]const u8{ "transcript.jsonl", "tool-results/sha256/0011.blob" }) |file| {
            const name = try std.fs.path.join(arena, &.{ place, id, file });
            errdefer std.debug.print("deleted: {s}/{s}\n", .{ directory, name });
            try testing.expect(try Site.exists(directory, name));
        }
    };
    try testing.expectEqual(0, site.records.count);
}

test "storage cleanup leaves everything while the history does not say what is in use" {
    const Unknown = enum { a_failed_task, damaged, set_aside };
    for (std.enums.values(Unknown)) |unknown| {
        var site: Site = undefined;
        try site.init();
        defer site.deinit();
        switch (unknown) {
            .a_failed_task => try site.writeHistory(&.{.{}}, true),
            .damaged, .set_aside => try site.fixture.writeDamagedHistory(),
        }
        if (unknown == .set_aside) {
            // Task 1's directory still claims its number after the recovery.
            _ = try site.fixture.writeBlobs(1);
            var start: Start = undefined;
            try start.start(&site.fixture);
            defer start.stop();
            try testing.expectEqual(.recovered, start.recover());
        }
        try site.makeSession(orphan_session);
        try site.makeWorkspace(orphan_key);
        var start: Start = undefined;
        try start.start(&site.fixture);
        defer start.stop();
        try testing.expectEqual(unknown != .damaged, start.control.history_writer.health == .ready);
        try site.startCleaner(start.control);
        try site.stopCleaner(start.control);
        try testing.expect(try site.hasSession(orphan_session) and try site.hasWorkspace(orphan_key));
    }
}

test "storage cleanup keeps the automatic location a person chose, and every empty directory while it is unknown" {
    const configuration = product_workspace.automatic_root_configuration;
    const config_file = @import("config_file");
    // The place is read where the start found the file, moved by it or not.
    for ([_]enum { settings, earlier, unreadable }{ .settings, .earlier, .unreadable }) |state| {
        var site: Site = undefined;
        try site.init();
        defer site.deinit();
        try site.writeHistory(&.{.{}}, false);
        for ([_][]const u8{ key_1, orphan_key }) |key| try site.makeWorkspace(key);
        try site.makeSession(orphan_session);
        const chosen = try std.fs.path.join(testing.allocator, &.{ site.fixture.paths.automaticWorkspaceSystemRoot().?, key_1 });
        defer testing.allocator.free(chosen);
        {
            const directory = if (state == .earlier) site.fixture.paths.workbenchDir() else site.fixture.paths.directory(.settings);
            try std.Io.Dir.cwd().createDirPath(io, directory);
            var store: configuration.FileStore = .{ .file = config_file.testing.file(.automatic_workspaces, directory) };
            if (state == .earlier) store.file.name = "automatic-workspace-root.store";
            var custom = try configuration.Configuration.custom(testing.allocator, chosen);
            defer custom.deinit();
            var buffer: [configuration.max_store_bytes]u8 = undefined;
            try store.commit(try configuration.encode(&buffer, &custom));
        }
        var settings: ?std.Io.Dir = if (state == .unreadable) try std.Io.Dir.openDirAbsolute(io, site.fixture.paths.directory(.settings), .{}) else null;
        defer if (settings) |*directory| directory.close(io);
        var held: ?config_file.testing.Unreadable = if (settings) |directory| try .hold(directory, config_file.Config.automatic_workspaces.fileName()) else null;
        defer if (held) |*value| value.release();
        try site.cleanOnce();
        try testing.expect(try site.hasWorkspace(key_1));
        try testing.expectEqual(state == .unreadable, try site.hasWorkspace(orphan_key));
        // The long results do not depend on it.
        try testing.expect(!try site.hasSession(orphan_session));
    }
}

test "storage cleanup deletes what earlier releases left, and only the links in it" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();
    // Even a history that cannot be read has nothing to do with these.
    try site.fixture.writeDamagedHistory();
    try Site.makeFile(site.fixture.root, "outside", "kept.txt");
    const outside = try std.fs.path.join(testing.allocator, &.{ site.fixture.root, "outside" });
    defer testing.allocator.free(outside);
    const updates = site.fixture.paths.directory(.updates);
    try Site.makeFile(updates, "0.3.8", "MetaWork-setup.exe");
    const inner = try std.fs.path.join(testing.allocator, &.{ updates, "0.3.8", "linked" });
    defer testing.allocator.free(inner);
    try linkForTest(outside, inner);
    try linkForTest(outside, site.fixture.paths.directory(.@"builtin-office"));
    // Twice: nothing left to delete is no failure.
    for (0..2) |_| {
        try site.cleanOnce();
        for (site.retired) |path| try testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, path, .{}));
        try testing.expect(try Site.exists(outside, "kept.txt"));
        try testing.expectEqual(0, site.records.count);
    }
}

test "storage cleanup logs what it cannot go through and goes on" {
    var site: Site = undefined;
    try site.init();
    defer site.deinit();
    try site.writeHistory(&.{.{}}, false);
    try Site.makeFile(site.fixture.paths.directory(.agentcore), "agentcore", "sessions");
    try site.makeWorkspace(orphan_key);
    try site.cleanOnce();
    try testing.expect(!try site.hasWorkspace(orphan_key));
    try testing.expectEqual(1, site.records.count);
    try site.records.expect(0, .@"storage.cleanup_failed", .warn, .{ .leftover = "session", .@"error" = "NotDir", .origin = "environment" });
}
