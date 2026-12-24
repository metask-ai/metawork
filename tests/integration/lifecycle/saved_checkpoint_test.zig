//! What sharing a Conversation rests on in canonical Core: a Session that is
//! saved for other products, keeps no Run journal and speaks from MetaWork's
//! own prompt can be exported whole, and the export goes on in the same saved
//! conversation. A local provider answers; what Core sends it and what it saved
//! are both read back.
const f = @import("lifecycle_fixture");
const std = f.std;
const sdk = f.sdk;
const wire = f.wire;
const options = @import("saved_checkpoint_options");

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

fn event(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1) callconv(.c) u32 {
    return wire.EVENT_CONTINUE;
}

const Core = struct {
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,

    fn expectOk(self: Core, status: u32, diagnostic: *wire.OwnedBytesV1) !void {
        defer self.api.bufferRelease()(diagnostic);
        if (status == wire.STATUS_OK) return;
        std.debug.print("AgentCore status {d}: {s}\n", .{ status, sdk.borrowedBytes(.{ .ptr = diagnostic.ptr, .len = diagnostic.len }) catch "" });
        return error.CoreRefused;
    }

    fn run(self: Core, session: *wire.SessionHandle, run_id: u64, text: []const u8) !void {
        var run_options = std.mem.zeroes(wire.RunOptionsV1);
        run_options.struct_size = @sizeOf(wire.RunOptionsV1);
        run_options.max_turns = 1;
        var result = std.mem.zeroes(wire.RunResultV1);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        try self.expectOk(self.api.session().runText(session, run_id, sdk.bytesView(text), &run_options, &result, &diagnostic), &diagnostic);
        try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
        try std.testing.expectEqual(wire.TRANSCRIPT_OUTCOME_WRITTEN, result.transcript_outcome_code);
    }

    fn destroy(self: Core, session: *wire.SessionHandle) !void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        try self.expectOk(self.api.session().destroy()(session, &diagnostic), &diagnostic);
    }

    /// How many messages are saved, and which prompt sections the Session has.
    fn saved(self: Core, workspace: []const u8) !u64 {
        const request = try std.json.Stringify.valueAlloc(allocator, .{ .cwd = workspace, .session_id = session_id }, .{});
        defer allocator.free(request);
        var reply = try f.lifecycle.saved_session.call(allocator, self.api, self.api.transcript().readMessages(), @as(?*wire.RuntimeHandle, self.runtime), request);
        defer reply.deinit(allocator);
        const page = try std.json.parseFromSlice(struct { total: u64 }, allocator, reply.ok, .{ .ignore_unknown_fields = true });
        defer page.deinit();
        return page.value.total;
    }

    fn promptSections(self: Core, session: *wire.SessionHandle) !usize {
        var encoded = std.mem.zeroes(wire.OwnedBytesV1);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        try self.expectOk(self.api.sessionControl().describe()(session, &encoded, &diagnostic), &diagnostic);
        defer self.api.bufferRelease()(&encoded);
        var described = try sdk.decodeSessionDescription(allocator, try sdk.borrowedBytes(.{ .ptr = encoded.ptr, .len = encoded.len }));
        defer described.deinit();
        return described.value.prompt.profile.len;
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

test "a saved Session exported whole goes on in the same saved conversation, with no Run journal and MetaWork's own prompt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "home", "workspace", "state", "shared" }) |name| try tmp.dir.createDirPath(io, name);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const workspace = try std.fs.path.join(arena, &.{ root, "workspace" });
    var provider = try Provider.start();
    defer provider.deinit();

    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    const api = try sdk.Api.discover();
    var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
    settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
    settings.state_dir = sdk.bytesView(try std.fs.path.join(arena, &.{ root, "state" }));
    settings.sessions_dir = sdk.bytesView(try std.fs.path.join(arena, &.{ root, "shared" }));
    settings.writer_product = sdk.bytesView("metawork");
    var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
    runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
    runtime_config.settings = &settings;
    const tools = [_]wire.BytesViewV1{sdk.bytesView("Read")};
    runtime_config.builtin_tools = &tools;
    runtime_config.builtin_tool_count = tools.len;
    var runtime: ?*wire.RuntimeHandle = null;
    try std.testing.expectEqual(wire.STATUS_OK, api.runtime().create()(&runtime_config, null, &runtime, &diagnostic));
    const core: Core = .{ .api = api, .runtime = runtime.? };
    defer _ = api.runtime().destroy()(runtime, null);

    var host = std.mem.zeroes(wire.SessionHostConfigV1);
    host.struct_size = @sizeOf(wire.SessionHostConfigV1);
    host.provider_kind_code = wire.PROVIDER_ANTHROPIC;
    host.permission_mode_code = wire.PERMISSION_DEFAULT;
    host.shell_policy_code = wire.SHELL_DISABLED;
    host.api_key = sdk.bytesView("saved-checkpoint-synthetic-key");
    host.base_url = sdk.bytesView(provider.endpoint);
    host.workspace_root = sdk.bytesView(workspace);
    host.workspace_home = sdk.bytesView(try std.fs.path.join(arena, &.{ root, "home" }));
    host.run_journal_mode_code = wire.RUN_JOURNAL_EPHEMERAL;
    var create = std.mem.zeroes(wire.SessionCreateConfigV1);
    create.struct_size = @sizeOf(wire.SessionCreateConfigV1);
    create.host = &host;
    create.model = sdk.bytesView("claude-sonnet-4-20250514");
    create.prompt_profile = f.lifecycle.base_prompt_profile_for_testing;
    create.auto_title_code = wire.AUTO_TITLE_OFF;
    create.persist_transcript = 1;
    create.new_session_id = sdk.bytesView(session_id);
    var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
    callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
    callbacks.on_event = event;

    var session: ?*wire.SessionHandle = null;
    try core.expectOk(api.session().create()(runtime, &create, &callbacks, &session, &diagnostic), &diagnostic);
    const sections = try core.promptSections(session.?);
    try std.testing.expect(sections != 0);
    try core.run(session.?, 1, "Turn 01");

    var blob: Blob = .{};
    defer blob.bytes.deinit(allocator);
    var limits = std.mem.zeroes(wire.CheckpointLimitsV1);
    limits.struct_size = @sizeOf(wire.CheckpointLimitsV1);
    limits.hard_bytes = 64 * 1024 * 1024;
    limits.max_section_bytes = 16 * 1024 * 1024;
    limits.max_string_bytes = 1024 * 1024;
    limits.max_messages = 4096;
    limits.max_blocks_per_message = 256;
    limits.chunk_bytes = 256 * 1024;
    var sink = std.mem.zeroes(wire.CheckpointSinkV1);
    sink.struct_size = @sizeOf(wire.CheckpointSinkV1);
    sink.ctx = &blob;
    sink.write = Blob.write;
    var export_config = std.mem.zeroes(wire.CheckpointExportConfigV1);
    export_config.struct_size = @sizeOf(wire.CheckpointExportConfigV1);
    export_config.limits = &limits;
    export_config.sink = &sink;
    var exported = std.mem.zeroes(wire.CheckpointExportResultV1);
    try core.expectOk(api.sessionControl().exportState().?(session, &export_config, &exported, &diagnostic), &diagnostic);
    try core.destroy(session.?);

    var source = std.mem.zeroes(wire.CheckpointSourceV1);
    source.struct_size = @sizeOf(wire.CheckpointSourceV1);
    source.ctx = &blob;
    source.read = Blob.read;
    var restore = std.mem.zeroes(wire.SessionRestoreConfigV1);
    restore.struct_size = @sizeOf(wire.SessionRestoreConfigV1);
    restore.host = &host;
    restore.source = &source;
    restore.limits = &limits;
    var initialize = std.mem.zeroes(wire.SessionInitializeConfigV1);
    initialize.struct_size = @sizeOf(wire.SessionInitializeConfigV1);
    initialize.restore_config = &restore;
    initialize.restore_transcript = 1;
    var report = std.mem.zeroes(wire.OwnedBytesV1);
    session = null;
    try core.expectOk(api.sessionControl().initialize().?(runtime, &initialize, &callbacks, &session, &report, &diagnostic), &diagnostic);
    api.bufferRelease()(&report);
    defer core.destroy(session.?) catch @panic("the restored Session would not close");
    try std.testing.expectEqual(sections, try core.promptSections(session.?));
    try std.testing.expectEqual(2, try core.saved(workspace));

    try core.run(session.?, 2, "Turn 02");
    try provider.expectTurns("Turn 01,Turn 02");
    try std.testing.expectEqual(4, try core.saved(workspace));
}
