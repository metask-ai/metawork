//! Another application that shares saved sessions, as a process of its own: it
//! links the same AgentCore and names itself in what it writes. AgentCore's
//! settings belong to a process, so two products need two of them.
//!
//! Arguments: state directory, shared sessions directory, workspace, home,
//! the local provider's endpoint, product name. Each line on stdin asks for one
//! step; its line on stdout comes when the step is done. It ends with stdin.
const f = @import("lifecycle_fixture");
const std = f.std;
const sdk = f.sdk;
const wire = f.wire;
const saved_session = f.lifecycle.saved_session;

const Request = struct {
    do: enum { open, confirm, run, rewind, close, delete, rename, archive, compact, look, ask, withdraw, poll, decline, yield },
    id: []const u8 = "",
    how: enum { fresh, transcript } = .transcript,
    /// Behind the sync gate: nothing runs before `confirm`.
    gate: bool = false,
    /// The model is asked for a title once a turn has ended, as the terminal
    /// application asks AgentCore to, where the session has none yet.
    titles: bool = false,
    content_id: []const u8 = "",
    run_id: u64 = 0,
    text: []const u8 = "",
    position: u64 = 0,
    request_id: ?[]const u8 = null,
    wakeups: u32 = 0,
};

const Reply = struct {
    status: u32,
    synced: bool = false,
    wrote: ?[]const u8 = null,
    content_id: []const u8 = "",
    /// What AgentCore answered to `look` and the hand-over's calls, or refused
    /// them with.
    answer: []const u8 = "",
};

const model = "claude-sonnet-4-20250514";

const Peer = struct {
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    workspace: []const u8,
    home: []const u8,
    endpoint: []const u8,
    session: ?*wire.SessionHandle = null,

    fn answer(self: *Peer, arena: std.mem.Allocator, request: Request) !Reply {
        const runtime: ?*wire.RuntimeHandle = self.runtime;
        switch (request.do) {
            .open => {
                var refusal: []const u8 = "";
                const status = try self.open(arena, request, &refusal);
                return .{ .status = status, .answer = refusal };
            },
            .rename => return self.call(arena, self.api.transcript().renameSession(), runtime, .{ .cwd = self.workspace, .session_id = request.id, .custom_title = request.text }),
            .archive => return self.call(arena, self.api.transcript().setArchived(), runtime, .{ .cwd = self.workspace, .session_id = request.id, .archived = true }),
            .look => return self.call(arena, self.api.transcript().sessionOccupancy(), runtime, .{ .cwd = self.workspace, .session_ids = &[_][]const u8{request.id} }),
            .ask => return self.call(arena, self.api.transcript().requestHandoff(), runtime, .{ .cwd = self.workspace, .session_id = request.id, .action = "request" }),
            .withdraw => return self.call(arena, self.api.transcript().requestHandoff(), runtime, .{ .cwd = self.workspace, .session_id = request.id, .action = "cancel", .request_id = request.request_id.? }),
            else => {},
        }
        if (request.do == .delete) {
            // With a version, only while it is still that one.
            const body = if (request.content_id.len == 0)
                try std.json.Stringify.valueAlloc(arena, .{ .cwd = self.workspace, .session_id = request.id }, .{})
            else
                try std.json.Stringify.valueAlloc(arena, .{ .cwd = self.workspace, .session_id = request.id, .expected_content_id = request.content_id }, .{});
            const reply = try saved_session.call(arena, self.api, self.api.transcript().deleteSession(), @as(?*wire.RuntimeHandle, self.runtime), body);
            return .{ .status = switch (reply) {
                .ok => wire.STATUS_OK,
                .refused => |refused| refused.status_code,
                .contract_violation => return error.DeleteUnanswered,
            } };
        }
        const session = self.session orelse return error.NoSessionOpen;
        const handoff = self.api.sessionControl().handoff().?;
        const held: ?*wire.SessionHandle = session;
        switch (request.do) {
            .open, .delete, .rename, .archive, .look, .ask, .withdraw => unreachable,
            .poll => return self.call(arena, handoff, held, .{ .action = "poll", .host_wakeups = request.wakeups }),
            .decline => return self.call(arena, handoff, held, .{ .action = "decline", .request_id = request.request_id.?, .reason = "host_busy" }),
            .yield => return self.call(arena, handoff, held, .{ .action = "prepare_yield", .request_id = request.request_id }),
            .confirm => {
                const body = try std.json.Stringify.valueAlloc(arena, .{ .action = "confirm_synced", .content_id = request.content_id }, .{});
                const reply = try saved_session.call(arena, self.api, self.api.sessionControl().handoff().?, @as(?*wire.SessionHandle, session), body);
                if (reply != .ok) return error.ConfirmRefused;
                const Told = struct { synced: bool, wrote: ?[]const u8 = null, content_id: []const u8 };
                const told = try std.json.parseFromSliceLeaky(Told, arena, reply.ok, .{ .ignore_unknown_fields = true });
                return .{ .status = wire.STATUS_OK, .synced = told.synced, .wrote = told.wrote, .content_id = told.content_id };
            },
            .run => {
                var options = std.mem.zeroes(wire.RunOptionsV1);
                options.struct_size = @sizeOf(wire.RunOptionsV1);
                options.max_turns = 1;
                var result = std.mem.zeroes(wire.RunResultV1);
                return .{ .status = self.api.session().runText(session, request.run_id, sdk.bytesView(request.text), &options, &result, null) };
            },
            .rewind => return .{ .status = self.api.sessionControl().rewindToUserMessage()(session, request.position, null) },
            .compact => {
                var result = std.mem.zeroes(wire.CompactResultV1);
                result.struct_size = @sizeOf(wire.CompactResultV1);
                return .{ .status = self.api.sessionControl().compact()(session, 1, &result, null) };
            },
            .close => {
                const status = self.api.session().destroy()(session, null);
                if (status == wire.STATUS_OK) self.session = null;
                return .{ .status = status };
            },
        }
    }

    fn call(self: *Peer, arena: std.mem.Allocator, function: anytype, handle: anytype, request: anytype) !Reply {
        return switch (try saved_session.call(arena, self.api, function, handle, try std.json.Stringify.valueAlloc(arena, request, .{}))) {
            .ok => |bytes| .{ .status = wire.STATUS_OK, .answer = bytes },
            .refused => |refused| .{ .status = refused.status_code, .answer = refused.body },
            .contract_violation => error.Unanswered,
        };
    }

    /// `refusal` is AgentCore's own account of why it did not open.
    fn open(self: *Peer, arena: std.mem.Allocator, request: Request, refusal: *[]const u8) !u32 {
        if (self.session != null) return error.SessionStillOpen;
        var host = std.mem.zeroes(wire.SessionHostConfigV1);
        host.struct_size = @sizeOf(wire.SessionHostConfigV1);
        host.provider_kind_code = wire.PROVIDER_ANTHROPIC;
        host.permission_mode_code = wire.PERMISSION_DEFAULT;
        host.shell_policy_code = wire.SHELL_DISABLED;
        host.api_key = sdk.bytesView("shared-session-peer-synthetic-key");
        host.base_url = sdk.bytesView(self.endpoint);
        host.workspace_root = sdk.bytesView(self.workspace);
        host.workspace_home = sdk.bytesView(self.home);
        host.run_journal_mode_code = wire.RUN_JOURNAL_EPHEMERAL;
        var config = std.mem.zeroes(wire.SessionCreateConfigV1);
        config.struct_size = @sizeOf(wire.SessionCreateConfigV1);
        config.host = &host;
        config.model = sdk.bytesView(model);
        config.auto_title_code = if (request.titles) wire.AUTO_TITLE_ON else wire.AUTO_TITLE_OFF;
        config.persist_transcript = 1;
        config.sync_gate_code = if (request.gate) wire.SYNC_GATE_ON else wire.SYNC_GATE_OFF;
        switch (request.how) {
            .fresh => config.new_session_id = sdk.bytesView(request.id),
            .transcript => config.saved_session_id = sdk.bytesView(request.id),
        }
        var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
        callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
        callbacks.on_event = ignoreEvent;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer if (diagnostic.ptr != null) self.api.bufferRelease()(&diagnostic);
        const status = self.api.session().create()(self.runtime, &config, &callbacks, &self.session, &diagnostic);
        if (status != wire.STATUS_OK) if (diagnostic.ptr) |text| {
            refusal.* = try arena.dupe(u8, text[0..@intCast(@min(diagnostic.len, 1024))]);
        };
        // AgentCore asks for a title only where it knows which cheap request
        // the provider takes. A local endpoint alone does not say so.
        if (status == wire.STATUS_OK and request.titles) {
            const routed = try self.call(arena, self.api.sessionControl().setRoute(), @as(?*wire.SessionHandle, self.session), .{
                .provider_kind_code = wire.PROVIDER_ANTHROPIC,
                .base_url = self.endpoint,
                .api_key = "shared-session-peer-synthetic-key",
                .model = @as([]const u8, model),
                .dialect = .{ .route = "metask" },
            });
            if (routed.status != wire.STATUS_OK) {
                std.debug.print("the route was refused: {s}\n", .{routed.answer});
                return error.RouteRefused;
            }
        }
        return status;
    }
};

fn ignoreEvent(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1) callconv(.c) u32 {
    return wire.EVENT_CONTINUE;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    if (arguments.len != 7) return error.InvalidArguments;
    saved_session.assertTestDirectory(arguments[2]);
    const api = try sdk.Api.discover();
    var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
    settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
    settings.state_dir = sdk.bytesView(arguments[1]);
    settings.sessions_dir = sdk.bytesView(arguments[2]);
    settings.writer_product = sdk.bytesView(arguments[6]);
    var config = std.mem.zeroes(wire.RuntimeConfigV1);
    config.struct_size = @sizeOf(wire.RuntimeConfigV1);
    config.settings = &settings;
    const tools = [_]wire.BytesViewV1{sdk.bytesView("Read")};
    config.builtin_tools = &tools;
    config.builtin_tool_count = tools.len;
    var runtime: ?*wire.RuntimeHandle = null;
    if (api.runtime().create()(&config, null, &runtime, null) != wire.STATUS_OK) return error.RuntimeNotCreated;
    var peer: Peer = .{ .api = api, .runtime = runtime.?, .workspace = arguments[3], .home = arguments[4], .endpoint = arguments[5] };

    var buffer: [64 * 1024]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(io, &buffer);
    try std.Io.File.stdout().writeStreamingAll(io, "ready\n");
    while (try input.interface.takeDelimiter('\n')) |line| {
        var arena: std.heap.ArenaAllocator = .init(init.gpa);
        defer arena.deinit();
        const request = try std.json.parseFromSliceLeaky(Request, arena.allocator(), line, .{});
        const reply = try peer.answer(arena.allocator(), request);
        try std.Io.File.stdout().writeStreamingAll(io, try std.mem.concat(arena.allocator(), u8, &.{ try std.json.Stringify.valueAlloc(arena.allocator(), reply, .{}), "\n" }));
    }
    // A Session left open would keep others out of it only until now, but no
    // test means to leave one.
    if (peer.session != null) return error.SessionStillOpen;
    if (api.runtime().destroy()(peer.runtime, null) != wire.STATUS_OK) return error.RuntimeNotDestroyed;
}
