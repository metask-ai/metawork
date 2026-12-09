//! Real Host acceptance of saved sessions. Driven by
//! run-agent-saved-session-test.mjs, which owns the provider and checks what
//! each request carried.
const std = @import("std");
const agent = @import("metawork_agent");

const Mode = enum { create, open, delete };

fn runText(runtime: *agent.Runtime, session: *agent.Session, text: []const u8) !void {
    const id = try session.prepareRun(.{ .text = text });
    var run = try session.beginRun(id);
    defer run.deinit();
    var result = run.execute();
    defer result.deinit();
    while (runtime.takeEvent()) |event| {
        var owned = event;
        owned.deinit();
    }
    if (result.failure != null or result.abi_status != .ok or result.stop_reason != .end_turn or result.model_error != null) {
        std.debug.print("saved session Run failed: status={any}, stop={any}, failure={any}\n", .{ result.abi_status, result.stop_reason, result.failure });
        return error.HostRunFailed;
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var args = try init.minimal.args.iterateAllocator(allocator);
    defer args.deinit();
    _ = args.skip();
    const mode = std.meta.stringToEnum(Mode, args.next() orelse return error.MissingMode) orelse return error.UnknownMode;
    const state_dir = args.next() orelse return error.MissingStateDir;
    const endpoint = args.next() orelse return error.MissingEndpoint;
    const workspace = args.next() orelse return error.MissingWorkspace;
    const prompt = args.next() orelse return error.MissingPrompt;
    const result_path = args.next() orelse return error.MissingResultPath;
    const saved_id = args.next();
    if (args.next() != null) return error.UnexpectedArgument;
    if ((mode != .create) != (saved_id != null)) return error.SavedSessionIdMismatch;

    const runtime = try agent.Runtime.init(init.io, allocator, .{
        .max_sessions = 2,
        .state_dir = state_dir,
    });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    if (mode == .delete) {
        const target = agent.SavedSessionId.parse(saved_id.?) orelse return error.InvalidSavedSessionId;
        try runtime.deleteSavedSession(workspace, target);
        try runtime.deleteSavedSession(workspace, target);
        const reopen = agent.SessionOpenOptions{
            .task_id = 1,
            .binding_epoch = 1,
            .model_binding = .{
                .target = .{
                    .provider_id = "local-saved-session-acceptance",
                    .protocol = .openai_chat_completions,
                    .model = "gpt-5-mini",
                    .base_url = endpoint,
                },
                .credential = "saved-session-test-key",
            },
            .permission_mode = .default,
            .shell_policy = .unrestricted,
            .workspace = .{ .canonical_root = workspace, .trust = .explicitly_trusted },
            .canonical_user_home = workspace,
            .saved_session = .{ .open = target },
        };
        if (runtime.createSession(reopen)) |_| return error.DeletedSessionReopened else |err| {
            if (err != error.SavedSessionNotFound) return err;
        }
        var result_buffer: [64]u8 = undefined;
        const result = try std.fmt.bufPrint(&result_buffer, "{s} 0\n", .{target.slice()});
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = result_path, .data = result });
        return;
    }
    const options = agent.SessionOpenOptions{
        .task_id = 1,
        .binding_epoch = 1,
        .model_binding = .{
            .target = .{
                .provider_id = "local-saved-session-acceptance",
                .protocol = .openai_chat_completions,
                .model = "gpt-5-mini",
                .base_url = endpoint,
            },
            .credential = "saved-session-test-key",
        },
        .permission_mode = .default,
        .shell_policy = .unrestricted,
        .workspace = .{ .canonical_root = workspace, .trust = .explicitly_trusted },
        .canonical_user_home = workspace,
        .saved_session = switch (mode) {
            .create => .create,
            .open => .{ .open = agent.SavedSessionId.parse(saved_id.?) orelse return error.InvalidSavedSessionId },
            .delete => unreachable,
        },
    };

    if (mode == .open) {
        // A well-formed id that names nothing is refused as exactly that.
        var missing = options;
        missing.saved_session = .{ .open = agent.SavedSessionId.parse("0123456789abcdef01234567").? };
        if (runtime.createSession(missing)) |_| return error.MissingSessionOpened else |err| {
            if (err != error.SavedSessionNotFound) return err;
        }
    }

    const session = try runtime.createSession(options);
    const before = try session.savedSessionState();
    switch (mode) {
        // AgentCore writes a new session with its first Run.
        .create => if (before.message_count != 0 or before.saved_message_count != 0) return error.FreshSessionNotEmpty,
        .open => {
            if (!std.mem.eql(u8, before.session_id.slice(), saved_id.?)) return error.SavedSessionIdChanged;
            if (before.message_count == 0 or before.saved_message_count != before.message_count) return error.SavedHistoryNotLoaded;
            // One process holds a saved session once.
            if (runtime.createSession(options)) |_| return error.SavedSessionOpenedTwice else |err| {
                if (err != error.LogicalSessionConflict) return err;
            }
        },
        .delete => unreachable,
    }

    try runText(runtime, session, prompt);
    const after = try session.savedSessionState();
    if (!after.session_id.eql(before.session_id)) return error.SavedSessionIdChanged;
    if (after.message_count <= before.message_count) return error.ConversationDidNotGrow;
    if (!after.reachesConversation()) return error.SavedSessionBehindConversation;
    try session.close(.session_close);

    var result_buffer: [64]u8 = undefined;
    const result = try std.fmt.bufPrint(&result_buffer, "{s} {d}\n", .{ after.session_id.slice(), after.saved_message_count });
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = result_path, .data = result });
}
