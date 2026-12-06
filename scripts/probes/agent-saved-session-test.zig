//! Real Host acceptance of saved sessions. Driven by
//! run-agent-saved-session-test.mjs, which owns the provider and checks what
//! each request carried.
const std = @import("std");
const agent = @import("metawork_agent");

const Mode = enum {
    create,
    open,
    /// Imports another agent's session file, reads it back through the
    /// listing and the message reader, then continues it as `open` does.
    import,
    /// Exports the saved session as a feedback report carries it, has
    /// AgentCore save that export as a new session and continues the new one.
    report,
};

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
    const endpoint = args.next() orelse return error.MissingEndpoint;
    const state_root = args.next() orelse return error.MissingStateRoot;
    const workspace = args.next() orelse return error.MissingWorkspace;
    const prompt = args.next() orelse return error.MissingPrompt;
    const result_path = args.next() orelse return error.MissingResultPath;
    // `open` names a saved session; `import` names a source and its file.
    const subject = args.next();
    const import_path = args.next();
    if (args.next() != null) return error.UnexpectedArgument;
    if ((mode == .create) != (subject == null)) return error.SavedSessionIdMismatch;
    if ((mode == .import) != (import_path != null)) return error.ImportPathMismatch;

    const runtime = try agent.Runtime.init(init.io, allocator, .{ .max_sessions = 2, .state_root = state_root });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var transcript: std.Io.Writer.Allocating = .init(allocator);
    defer transcript.deinit();
    const saved_id: ?[]const u8 = switch (mode) {
        .create => null,
        .open, .report => subject.?,
        .import => imported: {
            const source = agent.SavedSessionSource.named(subject.?) orelse return error.UnknownSource;
            // A file that is not there is refused as unreadable, and one that
            // holds no session as rejected; neither saves anything.
            const missing = try std.fmt.allocPrint(arena, "{s}.missing", .{import_path.?});
            if (runtime.importSavedSession(arena, workspace, source, missing)) |_| return error.MissingFileImported else |err| {
                if (err != error.SavedSessionSourceUnreadable) return err;
            }
            try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = result_path, .data = "not a session\n" });
            if (runtime.importSavedSession(arena, workspace, source, result_path)) |_| return error.NonSessionImported else |err| {
                if (err != error.SavedSessionSourceRejected) return err;
            }
            const before_import = (try runtime.listSavedSessions(arena, workspace)).sessions.len;
            const entry = try runtime.importSavedSession(arena, workspace, source, import_path.?);
            const listed = try runtime.listSavedSessions(arena, workspace);
            if (listed.sessions.len != before_import + 1) return error.ImportNotListed;
            // Newest first, and the listing agrees with what the import said.
            if (!listed.sessions[0].session_id.eql(entry.session_id) or
                listed.sessions[0].message_count != entry.message_count) return error.ImportNotListed;
            // The whole session is read back in two pages, by index.
            var offset: u64 = 0;
            while (offset < entry.message_count) {
                const page = try runtime.readSavedSession(arena, workspace, entry.session_id, offset, 2);
                if (page.total != entry.message_count or page.messages.len == 0) return error.ImportNotReadable;
                for (page.messages) |message| {
                    if (message.index != offset) return error.ImportNotReadable;
                    offset += 1;
                    for (message.blocks) |block| try transcript.writer.print("{d} {s} {s} {s}{s}\n", .{
                        message.index,
                        @tagName(message.role),
                        @tagName(block.kind),
                        if (block.kind == .tool_use) block.name else "",
                        if (block.kind == .image) "" else block.text,
                    });
                }
            }
            break :imported try arena.dupe(u8, entry.session_id.slice());
        },
    };
    var masked_lines: u64 = 0;
    var reported: ?agent.SavedSessionId = null;
    if (mode == .report) {
        const source = agent.SavedSessionId.parse(saved_id.?) orelse return error.InvalidSavedSessionId;
        const export_dir = try std.fmt.allocPrint(allocator, "{s}.export", .{result_path});
        defer allocator.free(export_dir);
        try std.Io.Dir.cwd().createDir(init.io, export_dir, .default_dir);
        const port = runtime.runtimePort();
        const exported = try port.exportSavedSession(workspace, source, export_dir);
        const exported_transcript = exported.transcript orelse return error.ExportWithoutTranscript;
        if (exported.meta == null) return error.ExportWithoutMeta;
        const transcript_path = try std.fs.path.join(allocator, &.{ export_dir, agent.SavedSessionExport.Kind.transcript.name() });
        defer allocator.free(transcript_path);
        if ((try std.Io.Dir.cwd().statFile(init.io, transcript_path, .{})).size != exported_transcript.bytes) return error.ExportSizeMismatch;
        masked_lines = exported_transcript.masked_lines;
        // AgentCore never replaces an earlier export.
        if (port.exportSavedSession(workspace, source, export_dir)) |_| return error.ExportReplacedFiles else |err| {
            if (err != error.SavedSessionCallFailed) return err;
        }
        if (port.exportSavedSession(workspace, agent.SavedSessionId.parse("0123456789abcdef01234567").?, export_dir)) |_| return error.MissingSessionExported else |err| {
            if (err != error.SavedSessionNotFound) return err;
        }
        const imported = try port.importReportedSession(workspace, transcript_path, "FB-20261206-ABCDEFGH");
        if (imported.session_id.eql(source)) return error.ReportKeptItsSessionId;
        if (imported.message_count == 0) return error.ReportWithoutMessages;
        if (port.importReportedSession(workspace, export_dir, "FB-20261206-ABCDEFGH")) |_| return error.DirectoryImported else |err| {
            if (err != error.SavedSessionSourceUnreadable and err != error.SavedSessionSourceRejected and err != error.SavedSessionCallFailed) return err;
        }
        reported = imported.session_id;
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
            .open, .import => .{ .open = agent.SavedSessionId.parse(saved_id.?) orelse return error.InvalidSavedSessionId },
            .report => .{ .open = reported.? },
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
        .open, .import => {
            if (!std.mem.eql(u8, before.session_id.slice(), saved_id.?)) return error.SavedSessionIdChanged;
            if (before.message_count == 0 or before.saved_message_count != before.message_count) return error.SavedHistoryNotLoaded;
            // One process holds a saved session once.
            if (runtime.createSession(options)) |_| return error.SavedSessionOpenedTwice else |err| {
                if (err != error.LogicalSessionConflict) return err;
            }
        },
        .report => {
            if (!before.session_id.eql(reported.?)) return error.SavedSessionIdChanged;
            if (before.message_count == 0 or before.saved_message_count != before.message_count) return error.SavedHistoryNotLoaded;
        },
    }

    try runText(runtime, session, prompt);
    const after = try session.savedSessionState();
    if (!after.session_id.eql(before.session_id)) return error.SavedSessionIdChanged;
    if (after.message_count <= before.message_count) return error.ConversationDidNotGrow;
    if (!after.reachesConversation()) return error.SavedSessionBehindConversation;
    try session.close(.session_close);

    // The id, how much is saved and how many lines an export masked, then
    // what the import read back.
    var result: std.Io.Writer.Allocating = .init(allocator);
    defer result.deinit();
    try result.writer.print("{s} {d} {d}\n{s}", .{ after.session_id.slice(), after.saved_message_count, masked_lines, transcript.written() });
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = result_path, .data = result.written() });
}
