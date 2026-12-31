//! What opening a shared Conversation rests on in canonical Core. The crash
//! points of `sharing/crash_points.zig` run against a stand-in for these
//! answers; here Core gives them itself. Two products save to one directory,
//! MetaWork from this process and the other from its own, and a local provider
//! answers.
const f = @import("lifecycle_fixture");
const std = f.std;
const sdk = f.sdk;
const wire = f.wire;
const options = @import("shared_restore_options");
const shared_peer = @import("shared_sessions");
const Folder = shared_peer.Folder;
const Peer = shared_peer.Peer;
const saved_session = f.lifecycle.saved_session;

const allocator = std.testing.allocator;
const io = std.testing.io;
const session_id = "0123456789abcdef01234567";

const Blob = struct {
    bytes: std.ArrayList(u8) = .empty,
    offset: usize = 0,

    fn write(context: ?*anyopaque, chunk: wire.BytesViewV1) callconv(.c) u32 {
        const self: *Blob = @ptrCast(@alignCast(context.?));
        self.bytes.appendSlice(allocator, sdk.borrowedBytes(chunk) catch return wire.CHECKPOINT_IO_FATAL) catch return wire.CHECKPOINT_IO_FATAL;
        return wire.CHECKPOINT_IO_OK;
    }

    fn read(context: ?*anyopaque, destination: ?[*]u8, capacity: u64, out_len: ?*u64) callconv(.c) u32 {
        const self: *Blob = @ptrCast(@alignCast(context.?));
        const count = @min(capacity, self.bytes.items.len - self.offset);
        if (count != 0) @memcpy(destination.?[0..count], self.bytes.items[self.offset..][0..count]);
        self.offset += count;
        out_len.?.* = count;
        return wire.CHECKPOINT_IO_OK;
    }
};

fn onEvent(context: ?*anyopaque, run: ?*const wire.RunContextV1, event: wire.BytesViewV1) callconv(.c) u32 {
    if (context) |goals| @as(*GoalEvents, @ptrCast(@alignCast(goals))).take(run.?.run_id, sdk.borrowedBytes(event) catch return wire.EVENT_CONTINUE);
    return wire.EVENT_CONTINUE;
}

/// What each Run said of the Session's goal, and whether it had ended by then.
const GoalEvents = struct {
    before_end: [4]usize = @splat(0),
    after_end: [4]usize = @splat(0),
    ended: [4]bool = @splat(false),

    fn take(self: *GoalEvents, run_id: u64, event: []const u8) void {
        if (std.mem.startsWith(u8, event, "{\"goal_updated\":")) {
            (if (self.ended[run_id]) &self.after_end else &self.before_end)[run_id] += 1;
        } else if (std.mem.startsWith(u8, event, "{\"run_state\":")) {
            for ([_][]const u8{ "\"completed\"", "\"failed\"", "\"aborted\"" }) |end|
                if (std.mem.indexOf(u8, event, end) != null) {
                    self.ended[run_id] = true;
                };
        }
    }
};

const Provider = struct {
    child: std.process.Child,
    endpoint: []u8,

    fn start() !Provider {
        var child = try std.process.spawn(io, .{ .argv = &.{ options.node_path, options.fixture_path }, .stdin = .pipe, .stdout = .pipe, .stderr = .inherit, .create_no_window = true });
        errdefer child.kill(io);
        var storage: [1024]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(io, &storage);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        if (try reader.interface.takeByte() != '\n') return error.InvalidFixtureHandshake;
        const ready = try std.json.parseFromSlice(struct { endpoint: []const u8 }, allocator, line, .{ .ignore_unknown_fields = true });
        defer ready.deinit();
        return .{ .child = child, .endpoint = try allocator.dupe(u8, ready.value.endpoint) };
    }

    /// The turns of the last request the model got.
    fn expectTurns(self: *Provider, expected: []const u8) !void {
        try self.child.stdin.?.writeStreamingAll(io, "turns\n");
        var storage: [1024]u8 = undefined;
        var reader = self.child.stdout.?.readerStreaming(io, &storage);
        const report = try std.json.parseFromSlice(struct { turns: []const u8 }, allocator, try reader.interface.takeDelimiterExclusive('\n'), .{ .ignore_unknown_fields = true });
        defer report.deinit();
        try std.testing.expectEqualStrings(expected, report.value.turns);
    }

    fn deinit(self: *Provider) void {
        self.child.kill(io);
        allocator.free(self.endpoint);
    }
};

/// One directory of saved sessions, and the workspace they belong to.
const Place = struct {
    dir: std.Io.Dir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    workspace: []const u8,
    provider: Provider,

    fn init() !*Place {
        const self = try allocator.create(Place);
        errdefer allocator.destroy(self);
        self.* = .{ .dir = try Folder.take(), .arena = .init(allocator), .root = "", .workspace = "", .provider = undefined };
        errdefer {
            Folder.give();
            self.arena.deinit();
        }
        for ([_][]const u8{ "home", "workspace", "shared", "metawork", "metacodes" }) |name| try self.dir.createDirPath(io, name);
        self.root = try self.dir.realPathFileAlloc(io, ".", self.arena.allocator());
        self.workspace = try self.path("workspace");
        self.provider = try .start();
        return self;
    }

    fn deinit(self: *Place) void {
        self.provider.deinit();
        Folder.give();
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn path(self: *Place, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, name });
    }

    /// `transcript.jsonl` or `meta.json` of the one session, wherever Core put it.
    fn file(self: *Place, name: []const u8) ![]const u8 {
        var walker = try self.dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.eql(u8, entry.basename, name)) continue;
            if (std.mem.indexOf(u8, entry.path, session_id) == null or !std.mem.startsWith(u8, entry.path, "shared")) continue;
            return self.arena.allocator().dupe(u8, entry.path);
        }
        return error.FileNotFound;
    }

    fn read(self: *Place, name: []const u8) ![]const u8 {
        return self.dir.readFileAlloc(io, try self.file(name), self.arena.allocator(), .limited(1 << 20));
    }
};

const Opened = union(enum) { session: *wire.SessionHandle, refused: u32 };

const Product = struct {
    place: *Place,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    goals: ?*GoalEvents = null,

    fn init(place: *Place) !Product {
        const api = try sdk.Api.discover();
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(try place.path("metawork"));
        settings.sessions_dir = sdk.bytesView(try place.path("shared"));
        settings.writer_product = sdk.bytesView("metawork");
        var config = std.mem.zeroes(wire.RuntimeConfigV1);
        config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        config.settings = &settings;
        const tools = [_]wire.BytesViewV1{sdk.bytesView("Read")};
        config.builtin_tools = &tools;
        config.builtin_tool_count = tools.len;
        var runtime: ?*wire.RuntimeHandle = null;
        try std.testing.expectEqual(wire.STATUS_OK, api.runtime().create()(&config, null, &runtime, null));
        Folder.runtimeCreated();
        return .{ .place = place, .api = api, .runtime = runtime.? };
    }

    fn deinit(self: *Product) void {
        // With a Session still open it stays, and `Folder` says so.
        if (self.api.runtime().destroy()(self.runtime, null) == wire.STATUS_OK) Folder.runtimeDestroyed();
        self.* = undefined;
    }

    fn hostConfig(self: *const Product) !wire.SessionHostConfigV1 {
        var host = std.mem.zeroes(wire.SessionHostConfigV1);
        host.struct_size = @sizeOf(wire.SessionHostConfigV1);
        host.provider_kind_code = wire.PROVIDER_ANTHROPIC;
        host.permission_mode_code = wire.PERMISSION_DEFAULT;
        host.shell_policy_code = wire.SHELL_DISABLED;
        host.api_key = sdk.bytesView("shared-restore-synthetic-key");
        host.base_url = sdk.bytesView(self.place.provider.endpoint);
        host.workspace_root = sdk.bytesView(self.place.workspace);
        host.workspace_home = sdk.bytesView(try self.place.path("home"));
        host.run_journal_mode_code = wire.RUN_JOURNAL_EPHEMERAL;
        return host;
    }

    fn callbacks(self: *const Product) wire.SessionCallbacksV1 {
        var value = std.mem.zeroes(wire.SessionCallbacksV1);
        value.struct_size = @sizeOf(wire.SessionCallbacksV1);
        value.ctx = self.goals;
        value.on_event = onEvent;
        return value;
    }

    /// Creates the session, or opens it from disk, behind the gate.
    fn open(self: *const Product, how: enum { fresh, transcript }) !Opened {
        const host = try self.hostConfig();
        var config = std.mem.zeroes(wire.SessionCreateConfigV1);
        config.struct_size = @sizeOf(wire.SessionCreateConfigV1);
        config.host = &host;
        config.model = sdk.bytesView("claude-sonnet-4-20250514");
        config.prompt_profile = f.lifecycle.base_prompt_profile_for_testing;
        config.auto_title_code = wire.AUTO_TITLE_OFF;
        config.persist_transcript = 1;
        config.sync_gate_code = wire.SYNC_GATE_ON;
        switch (how) {
            .fresh => config.new_session_id = sdk.bytesView(session_id),
            .transcript => config.saved_session_id = sdk.bytesView(session_id),
        }
        const table = self.callbacks();
        var session: ?*wire.SessionHandle = null;
        const status = self.api.session().create()(self.runtime, &config, &table, &session, null);
        return if (status == wire.STATUS_OK) .{ .session = session.? } else .{ .refused = status };
    }

    /// Resumes from a checkpoint, saving to the shared copy, behind the gate.
    fn restore(self: *const Product, blob: *Blob) !Opened {
        blob.offset = 0;
        const host = try self.hostConfig();
        var limits = checkpointLimits();
        var source = std.mem.zeroes(wire.CheckpointSourceV1);
        source.struct_size = @sizeOf(wire.CheckpointSourceV1);
        source.ctx = blob;
        source.read = Blob.read;
        var config = std.mem.zeroes(wire.SessionRestoreConfigV1);
        config.struct_size = @sizeOf(wire.SessionRestoreConfigV1);
        config.host = &host;
        config.source = &source;
        config.limits = &limits;
        var outer = std.mem.zeroes(wire.SessionInitializeConfigV1);
        outer.struct_size = @sizeOf(wire.SessionInitializeConfigV1);
        outer.restore_config = &config;
        outer.restore_transcript = 1;
        outer.sync_gate_code = wire.SYNC_GATE_ON;
        const table = self.callbacks();
        var session: ?*wire.SessionHandle = null;
        var report = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.sessionControl().initialize().?(self.runtime, &outer, &table, &session, &report, null);
        if (report.ptr != null) self.api.bufferRelease()(&report);
        return if (status == wire.STATUS_OK) .{ .session = session.? } else .{ .refused = status };
    }

    fn checkpointLimits() wire.CheckpointLimitsV1 {
        var limits = std.mem.zeroes(wire.CheckpointLimitsV1);
        limits.struct_size = @sizeOf(wire.CheckpointLimitsV1);
        limits.hard_bytes = 64 * 1024 * 1024;
        limits.max_section_bytes = 16 * 1024 * 1024;
        limits.max_string_bytes = 1024 * 1024;
        limits.max_messages = 4096;
        limits.max_blocks_per_message = 256;
        limits.chunk_bytes = 256 * 1024;
        return limits;
    }

    fn exportState(self: *const Product, session: *wire.SessionHandle, blob: *Blob) !void {
        var limits = checkpointLimits();
        var sink = std.mem.zeroes(wire.CheckpointSinkV1);
        sink.struct_size = @sizeOf(wire.CheckpointSinkV1);
        sink.ctx = blob;
        sink.write = Blob.write;
        var config = std.mem.zeroes(wire.CheckpointExportConfigV1);
        config.struct_size = @sizeOf(wire.CheckpointExportConfigV1);
        config.limits = &limits;
        config.sink = &sink;
        var result = std.mem.zeroes(wire.CheckpointExportResultV1);
        try std.testing.expectEqual(wire.STATUS_OK, self.api.sessionControl().exportState().?(session, &config, &result, null));
    }

    fn run(self: *const Product, session: *wire.SessionHandle, run_id: u64, text: []const u8) u32 {
        var run_options = std.mem.zeroes(wire.RunOptionsV1);
        run_options.struct_size = @sizeOf(wire.RunOptionsV1);
        run_options.max_turns = 1;
        var result = std.mem.zeroes(wire.RunResultV1);
        return self.api.session().runText(session, run_id, sdk.bytesView(text), &run_options, &result, null);
    }

    fn close(self: *const Product, session: *wire.SessionHandle) !void {
        try std.testing.expectEqual(wire.STATUS_OK, self.api.session().destroy()(session, null));
    }

    const Confirmed = struct { synced: bool, wrote: ?[]const u8 = null, content_id: []const u8 };

    fn confirm(self: *const Product, session: *wire.SessionHandle, content_id: []const u8) !Confirmed {
        const arena = self.place.arena.allocator();
        const request = try std.json.Stringify.valueAlloc(arena, .{ .action = "confirm_synced", .content_id = content_id }, .{});
        const reply = try saved_session.call(arena, self.api, self.api.sessionControl().handoff().?, @as(?*wire.SessionHandle, session), request);
        if (reply != .ok) return error.CoreRefused;
        return std.json.parseFromSliceLeaky(Confirmed, arena, reply.ok, .{ .ignore_unknown_fields = true });
    }

    /// The version on disk, as anybody can read it.
    fn version(self: *const Product) ![]const u8 {
        const arena = self.place.arena.allocator();
        const request = try std.json.Stringify.valueAlloc(arena, .{ .cwd = self.place.workspace, .session_id = session_id, .include_image_data = false }, .{});
        const reply = try saved_session.call(arena, self.api, self.api.transcript().readMessages(), @as(?*wire.RuntimeHandle, self.runtime), request);
        if (reply != .ok) return error.CoreRefused;
        const page = try std.json.parseFromSliceLeaky(struct { content_id: []const u8 }, arena, reply.ok, .{ .ignore_unknown_fields = true });
        return page.content_id;
    }
};

/// MetaWork made the session and ran one turn; `blob` is its checkpoint.
fn oneTurn(product: *const Product, blob: *Blob) !void {
    const session = (try product.open(.fresh)).session;
    // A new session is saved once its first Run has ended.
    try std.testing.expectEqualStrings("none", (try product.confirm(session, "none")).wrote.?);
    try std.testing.expectEqual(wire.STATUS_OK, product.run(session, 1, "Turn 01"));
    try product.exportState(session, blob);
    try product.close(session);
}

test "the gate: nothing runs and nothing is written before what is on disk was confirmed" {
    const place = try Place.init();
    defer place.deinit();
    var metawork: Product = try .init(place);
    defer metawork.deinit();
    var metacodes: Peer = try .start(options.peer_path, place.root, place.workspace, place.provider.endpoint);
    defer metacodes.deinit();
    var blob: Blob = .{};
    defer blob.bytes.deinit(allocator);

    const session = (try metawork.open(.fresh)).session;
    try std.testing.expectEqual(wire.STATUS_BUSY, metawork.run(session, 1, "Turn 01"));
    try std.testing.expectError(error.FileNotFound, place.file("transcript.jsonl"));
    // One at a time holds it, whoever asks.
    try std.testing.expectEqual(wire.STATUS_LOGICAL_SESSION_CONFLICT, try metacodes.open(session_id, .fresh, true));
    try metawork.close(session);

    // The directory with only a lock file takes the same id again.
    try oneTurn(&metawork, &blob);
    // An id that has a conversation is not made a second time.
    try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, (try metawork.open(.fresh)).refused);

    const transcript = try place.read("transcript.jsonl");
    const meta = try place.read("meta.json");
    const again = (try metawork.restore(&blob)).session;
    try std.testing.expectEqual(wire.STATUS_BUSY, metawork.run(again, 2, "Turn 02"));
    try metawork.close(again);
    try std.testing.expectEqualStrings(transcript, try place.read("transcript.jsonl"));
    try std.testing.expectEqualStrings(meta, try place.read("meta.json"));
    try metacodes.finish();
}

// What an edit does first. Should nothing be said after it, the turn it took
// back is out of the shared conversation all the same.
test "a rewind is on disk at once, and the checkpoint from before it no longer opens the conversation" {
    const place = try Place.init();
    defer place.deinit();
    var metawork: Product = try .init(place);
    defer metawork.deinit();
    var first: Blob = .{};
    defer first.bytes.deinit(allocator);
    try oneTurn(&metawork, &first);
    var second: Blob = .{};
    defer second.bytes.deinit(allocator);
    const session = (try metawork.restore(&first)).session;
    try std.testing.expect((try metawork.confirm(session, try metawork.version())).synced);
    try std.testing.expectEqual(wire.STATUS_OK, metawork.run(session, 2, "Turn 02"));
    try metawork.exportState(session, &second);
    const before = try place.read("transcript.jsonl");
    try std.testing.expect(std.mem.indexOf(u8, before, "Turn 02") != null);

    try std.testing.expectEqual(wire.STATUS_OK, metawork.api.sessionControl().rewindToUserMessage()(session, 3, null));
    const rewound = try place.read("transcript.jsonl");
    errdefer std.debug.print("before {d} bytes, after the rewind {d}:\n{s}\n", .{ before.len, rewound.len, rewound });
    try std.testing.expect(!std.mem.eql(u8, before, rewound));
    try metawork.close(session);
    const closed = try place.read("transcript.jsonl");
    try std.testing.expectEqualStrings(rewound, closed);

    // Taken back before MetaWork's own checkpoint, it stays taken back.
    try std.testing.expectEqual(wire.STATUS_CHECKPOINT_SUPERSEDED, (try metawork.restore(&second)).refused);
    try std.testing.expectEqualStrings(closed, try place.read("transcript.jsonl"));
    const again = (try metawork.open(.transcript)).session;
    try std.testing.expect((try metawork.confirm(again, try metawork.version())).synced);
    try std.testing.expectEqual(wire.STATUS_OK, metawork.run(again, 3, "Turn 03"));
    try metawork.close(again);
    try place.provider.expectTurns("Turn 01,Turn 03");
}

test "what another product rewound does not come back with the checkpoint" {
    const place = try Place.init();
    defer place.deinit();
    var metawork: Product = try .init(place);
    defer metawork.deinit();
    var metacodes: Peer = try .start(options.peer_path, place.root, place.workspace, place.provider.endpoint);
    defer metacodes.deinit();
    var first: Blob = .{};
    defer first.bytes.deinit(allocator);
    try oneTurn(&metawork, &first);
    var second: Blob = .{};
    defer second.bytes.deinit(allocator);
    {
        const session = (try metawork.restore(&first)).session;
        try std.testing.expect((try metawork.confirm(session, try metawork.version())).synced);
        try std.testing.expectEqual(wire.STATUS_OK, metawork.run(session, 2, "Turn 02"));
        try metawork.exportState(session, &second);
        try metawork.close(session);
    }
    const shown = try metawork.version();
    {
        try std.testing.expectEqual(wire.STATUS_OK, try metacodes.open(session_id, .transcript, true));
        try std.testing.expect((try metacodes.confirm(place.arena.allocator(), shown)).synced);
        try metacodes.rewind(3);
        try metacodes.close();
        try metacodes.finish();
    }
    const rewound = try place.read("transcript.jsonl");
    try std.testing.expectEqual(wire.STATUS_CHECKPOINT_SUPERSEDED, (try metawork.restore(&second)).refused);
    try std.testing.expectEqualStrings(rewound, try place.read("transcript.jsonl"));

    const session = (try metawork.open(.transcript)).session;
    // What MetaWork had on screen is not what is there now.
    const refused = try metawork.confirm(session, shown);
    try std.testing.expect(!refused.synced);
    try std.testing.expect((try metawork.confirm(session, try metawork.version())).synced);
    try std.testing.expectEqual(wire.STATUS_OK, metawork.run(session, 3, "Turn 03"));
    try metawork.close(session);
    try place.provider.expectTurns("Turn 01,Turn 03");
}

test "a save of its own that stopped halfway is completed, and a changed record is somebody else's" {
    // The save is made to fail through permissions Windows does not have.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const Case = struct { name: []const u8, records: usize, partial: bool, change: bool, resumed: bool };
    for ([_]Case{
        .{ .name = "nothing written", .records = 0, .partial = false, .change = false, .resumed = true },
        .{ .name = "part of a record", .records = 0, .partial = true, .change = false, .resumed = true },
        .{ .name = "a record and part of the next", .records = 1, .partial = true, .change = false, .resumed = true },
        .{ .name = "another record in its place", .records = 1, .partial = true, .change = true, .resumed = false },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        const place = try Place.init();
        defer place.deinit();
        var metawork: Product = try .init(place);
        defer metawork.deinit();
        var first: Blob = .{};
        defer first.bytes.deinit(allocator);
        try oneTurn(&metawork, &first);
        const before = try place.read("transcript.jsonl");
        const meta = try place.read("meta.json");
        const path = try place.file("transcript.jsonl");
        const meta_path = try place.file("meta.json");

        // A checkpoint one turn ahead of the copy it names: the turn ran
        // while the copy could not be written.
        var ahead: Blob = .{};
        defer ahead.bytes.deinit(allocator);
        const whole = whole: {
            const session = (try metawork.restore(&first)).session;
            try std.testing.expect((try metawork.confirm(session, try metawork.version())).synced);
            try place.dir.setFilePermissions(io, path, .fromMode(0o400), .{});
            const directory = std.fs.path.dirname(path).?;
            try place.dir.setFilePermissions(io, directory, .fromMode(0o500), .{});
            const status = metawork.run(session, 2, "Turn 02");
            try metawork.exportState(session, &ahead);
            try place.dir.setFilePermissions(io, directory, .fromMode(0o700), .{});
            try place.dir.setFilePermissions(io, path, .fromMode(0o600), .{});
            try std.testing.expectEqual(wire.STATUS_OK, status);
            // Closing saves once more, which gives the turn's own records.
            try metawork.close(session);
            break :whole try place.read("transcript.jsonl");
        };
        // AgentCore adds the turn's records behind those that are there, or
        // writes all of them anew: the first are the same ones either way.
        var missing: []const u8 = whole;
        for (0..std.mem.count(u8, before, "\n")) |_| missing = missing[std.mem.indexOfScalar(u8, missing, '\n').? + 1 ..];
        try std.testing.expect(missing.len > 0 and std.mem.indexOf(u8, missing, "Turn 01") == null and std.mem.indexOf(u8, missing, "Turn 02") != null);

        var written: std.ArrayList(u8) = .empty;
        defer written.deinit(allocator);
        try written.appendSlice(allocator, before);
        var rest = missing;
        for (0..case.records) |_| {
            const end = std.mem.indexOfScalar(u8, rest, '\n').? + 1;
            try written.appendSlice(allocator, rest[0..end]);
            rest = rest[end..];
        }
        if (case.partial) try written.appendSlice(allocator, rest[0 .. std.mem.indexOfScalar(u8, rest, '\n').? / 2]);
        if (case.change) {
            const at = std.mem.lastIndexOf(u8, written.items, "Turn 02").?;
            written.items[at + 6] = '9';
        }
        try place.dir.writeFile(io, .{ .sub_path = path, .data = written.items });
        try place.dir.writeFile(io, .{ .sub_path = meta_path, .data = meta });

        const opened = try metawork.restore(&ahead);
        if (!case.resumed) {
            try std.testing.expectEqual(wire.STATUS_CHECKPOINT_SUPERSEDED, opened.refused);
            try std.testing.expectEqualStrings(written.items, try place.read("transcript.jsonl"));
            continue;
        }
        try std.testing.expectEqualStrings(written.items, try place.read("transcript.jsonl"));
        const confirmed = try metawork.confirm(opened.session, try metawork.version());
        try std.testing.expectEqualStrings("appended_own", confirmed.wrote.?);
        try std.testing.expectEqual(wire.STATUS_OK, metawork.run(opened.session, 3, "Turn 03"));
        try metawork.close(opened.session);
        try place.provider.expectTurns("Turn 01,Turn 02,Turn 03");
    }
}

// What `/goal` rests on. Product counts on both: an ordinary Run of a Session
// that has a goal ends as any other, and a Run Core wrote the message of has a
// place of its own, which `adoption` knows for MetaWork's by that place.
test "a Session with a goal reports it before each Run ends, and a goal Run is a turn of its own in the shared copy" {
    const place = try Place.init();
    defer place.deinit();
    var metawork: Product = try .init(place);
    defer metawork.deinit();
    var goals: GoalEvents = .{};
    metawork.goals = &goals;
    const session = (try metawork.open(.fresh)).session;
    try std.testing.expectEqualStrings("none", (try metawork.confirm(session, "none")).wrote.?);
    try std.testing.expectEqual(wire.STATUS_OK, metawork.run(session, 1, "Turn 01"));

    var goal = std.mem.zeroes(wire.GoalSetV1);
    goal.struct_size = @sizeOf(wire.GoalSetV1);
    goal.objective = sdk.bytesView("Turn 01, in every file");
    try std.testing.expectEqual(wire.STATUS_OK, metawork.api.goal().set()(session, &goal, null));
    var input = std.mem.zeroes(wire.RunInputV1);
    input.struct_size = @sizeOf(wire.RunInputV1);
    input.kind_code = wire.RUN_INPUT_GOAL_CONTINUATION;
    var run_options = std.mem.zeroes(wire.RunOptionsV1);
    run_options.struct_size = @sizeOf(wire.RunOptionsV1);
    run_options.max_turns = 1;
    // As MetaWork asks for every Run: the date leads the message.
    run_options.time_context_code = wire.TIME_CONTEXT_SYSTEM;
    var result = std.mem.zeroes(wire.RunResultV1);
    try std.testing.expectEqual(wire.STATUS_OK, metawork.api.session().runInput()(session, 2, &input, &run_options, &result, null));
    try std.testing.expectEqual(wire.STATUS_OK, metawork.run(session, 3, "Turn 03"));
    try metawork.close(session);

    try std.testing.expectEqualDeep(GoalEvents{ .before_end = .{ 0, 0, 1, 1 }, .ended = .{ false, true, true, true } }, goals);
    var turns = (try saved_session.readTurns(allocator, metawork.api, metawork.runtime, place.workspace, session_id, 0)).?;
    defer turns.deinit(allocator);
    try std.testing.expectEqual(6, turns.count);
    try std.testing.expectEqual(3, turns.turns.len);
    for (turns.turns, [_]u64{ 0, 2, 4 }) |turn, at| {
        try std.testing.expectEqual(at, turn.at);
        // Null would be taken for somebody else's (`adoption.turnOf`).
        try std.testing.expect(turn.input != null);
    }
}
