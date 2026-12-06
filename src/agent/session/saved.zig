//! AgentCore saved sessions through the `transcript` table.
//!
//! The table answers in JSON the SDK leaves untyped, so the fields MetaWork
//! reads from it are declared here, once.

const std = @import("std");
const sdk = @import("metask_agentcore");
const surface = @import("agent_contract").surface;

const wire = sdk.types;

pub const ReadError = error{ OutOfMemory, SavedSessionUnreadable };

const Page = struct {
    total: u64,
    compact_boundary: u64,
};

/// How far a saved session reaches.
pub const Extent = struct {
    message_count: u64 = 0,
    compact_boundary: u64 = 0,
};

const Refusal = struct {
    @"error": []const u8,
};

/// The extent of the saved session `id` of the Workspace at `cwd`.
///
/// Nothing when AgentCore has not written the session yet: it creates the
/// record with the first Run, not with the Session.
pub fn extent(
    allocator: std.mem.Allocator,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    cwd: []const u8,
    id: surface.SavedSessionId,
) ReadError!Extent {
    var answer = try ask(allocator, api.transcript().readMessages(), runtime, .{
        .cwd = cwd,
        .session_id = id.slice(),
        .offset = 0,
        .limit = 1,
    });
    defer answer.deinit(api);
    switch (answer.status orelse return error.SavedSessionUnreadable) {
        .ok => {
            const page = try decode(Page, allocator, answer.bytes);
            defer page.deinit();
            return .{ .message_count = page.value.total, .compact_boundary = page.value.compact_boundary };
        },
        .invalid_argument => {
            if (try answer.refusedAs(allocator, &.{"session_not_found"})) return .{};
            return error.SavedSessionUnreadable;
        },
        .out_of_memory => return error.OutOfMemory,
        else => return error.SavedSessionUnreadable,
    }
}

pub const CallError = error{
    OutOfMemory,
    SavedSessionNotFound,
    SavedSessionStoreUnavailable,
    SavedSessionSourceRejected,
    SavedSessionSourceUnreadable,
    SavedSessionCallFailed,
};

const Listed = struct {
    sessions: []const Entry,

    const Entry = struct {
        session_id: []const u8,
        title: []const u8 = "",
        last_modified_ns: i128 = 0,
        message_count: u64 = 0,
    };
};

/// The saved sessions of the Workspace at `cwd`, newest first, in `arena`.
///
/// AgentCore lists whatever is saved for the directory, so the list holds the
/// MetaCodes CLI's sessions and imported ones beside MetaWork's own.
pub fn list(
    arena: std.mem.Allocator,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    cwd: []const u8,
) CallError!surface.SavedSessionList {
    var answer = try ask(arena, api.transcript().listSessions(), runtime, .{ .cwd = cwd });
    defer answer.deinit(api);
    switch (answer.status orelse return error.SavedSessionCallFailed) {
        .ok => {},
        .invalid_state => return error.SavedSessionStoreUnavailable,
        .out_of_memory => return error.OutOfMemory,
        else => return error.SavedSessionCallFailed,
    }
    const listed = decode(Listed, arena, answer.bytes) catch |err| return callFailure(err);
    defer listed.deinit();
    const kept = @min(listed.value.sessions.len, surface.max_saved_session_entries);
    const sessions = try arena.alloc(surface.SavedSessionEntry, kept);
    var count: usize = 0;
    for (listed.value.sessions[0..kept]) |entry| {
        // An entry whose id is not one names nothing a Session can open.
        sessions[count] = try ownEntry(arena, entry) orelse continue;
        count += 1;
    }
    return .{
        .sessions = sessions[0..count],
        .truncated = listed.value.sessions.len > kept,
    };
}

/// Has AgentCore read another agent's saved session file at the absolute
/// `path` and save it as a new session of the Workspace at `cwd`, which
/// `SavedSession.open` then opens. The file is left as it is.
pub fn importFrom(
    arena: std.mem.Allocator,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    cwd: []const u8,
    source: surface.SavedSessionSource,
    path: []const u8,
) CallError!surface.SavedSessionEntry {
    var answer = try ask(arena, api.transcript().importSession(), runtime, .{
        .cwd = cwd,
        .source = source.name(),
        .path = path,
    });
    defer answer.deinit(api);
    switch (answer.status orelse return error.SavedSessionCallFailed) {
        .ok => {},
        .invalid_argument => {
            // What the file holds is not a session AgentCore can keep; no
            // retry with the same file changes that.
            if (answer.refusedAs(arena, &.{
                "not_a_session",
                "empty_session",
                "session_too_large",
                "file_too_large",
            }) catch |err| return callFailure(err)) return error.SavedSessionSourceRejected;
            if (answer.refusedAs(arena, &.{ "file_not_readable", "invalid_path" }) catch |err| return callFailure(err))
                return error.SavedSessionSourceUnreadable;
            return error.SavedSessionCallFailed;
        },
        .invalid_state => return error.SavedSessionStoreUnavailable,
        .out_of_memory => return error.OutOfMemory,
        else => return error.SavedSessionCallFailed,
    }
    const imported = decode(Listed.Entry, arena, answer.bytes) catch |err| return callFailure(err);
    defer imported.deinit();
    return try ownEntry(arena, imported.value) orelse error.SavedSessionCallFailed;
}

const Messages = struct {
    total: u64,
    compact_boundary: u64,
    messages: []const Message,

    const Message = struct {
        index: u64,
        role: []const u8,
        origin: []const u8 = "participant",
        blocks: []const Block,
    };

    /// Every block type's fields in one shape; `type` says which are meant.
    /// An image's `data` is never read.
    const Block = struct {
        type: []const u8,
        text: []const u8 = "",
        host_injected: bool = false,
        name: []const u8 = "",
        input: []const u8 = "",
        content: []const u8 = "",
        is_error: bool = false,
    };
};

/// Up to `limit` messages of the saved session `id` from `offset` on, in
/// `arena`, reduced to what a reader is shown; see `SavedSessionPage`.
///
/// AgentCore reads the whole session for every call, and the session may be
/// open: what is read is what its last Run, compact or rewind saved.
pub fn read(
    arena: std.mem.Allocator,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    cwd: []const u8,
    id: surface.SavedSessionId,
    offset: u64,
    limit: u32,
) CallError!surface.SavedSessionPage {
    if (limit == 0 or limit > surface.max_saved_page_messages) return error.SavedSessionCallFailed;
    var answer = try ask(arena, api.transcript().readMessages(), runtime, .{
        .cwd = cwd,
        .session_id = id.slice(),
        .offset = offset,
        .limit = limit,
    });
    defer answer.deinit(api);
    switch (answer.status orelse return error.SavedSessionCallFailed) {
        .ok => {},
        .invalid_argument => {
            if (answer.refusedAs(arena, &.{"session_not_found"}) catch |err| return callFailure(err))
                return error.SavedSessionNotFound;
            return error.SavedSessionCallFailed;
        },
        .invalid_state => return error.SavedSessionStoreUnavailable,
        .out_of_memory => return error.OutOfMemory,
        else => return error.SavedSessionCallFailed,
    }
    const page = decode(Messages, arena, answer.bytes) catch |err| return callFailure(err);
    defer page.deinit();
    const messages = try arena.alloc(surface.SavedMessage, page.value.messages.len);
    for (page.value.messages, messages, 0..) |message, *target, place| {
        // The page is contiguous from the offset AgentCore was asked for.
        if (message.index != offset + place) return error.SavedSessionCallFailed;
        target.* = try ownMessage(arena, message);
    }
    return .{
        .total = page.value.total,
        .compact_boundary = page.value.compact_boundary,
        .messages = messages,
    };
}

const Exported = struct {
    files: []const File,

    const File = struct {
        name: []const u8,
        bytes: u64,
        masked_lines: u64,
    };
};

/// Has AgentCore write the files of the saved session `id` into `dest_dir`,
/// masked for leaving the device.
///
/// AgentCore never replaces a file, so `dest_dir` has to be a directory that
/// holds none of them yet; whatever it wrote before failing it removes.
pub fn exportTo(
    allocator: std.mem.Allocator,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    cwd: []const u8,
    id: surface.SavedSessionId,
    dest_dir: []const u8,
) CallError!surface.SavedSessionExport {
    var answer = try ask(allocator, api.transcript().exportSession(), runtime, .{
        .cwd = cwd,
        .session_id = id.slice(),
        .dest_dir = dest_dir,
    });
    defer answer.deinit(api);
    switch (answer.status orelse return error.SavedSessionCallFailed) {
        .ok => {},
        .invalid_argument => {
            if (answer.refusedAs(allocator, &.{"session_not_found"}) catch |err| return callFailure(err))
                return error.SavedSessionNotFound;
            return error.SavedSessionCallFailed;
        },
        .invalid_state => return error.SavedSessionStoreUnavailable,
        .out_of_memory => return error.OutOfMemory,
        else => return error.SavedSessionCallFailed,
    }
    const exported = decode(Exported, allocator, answer.bytes) catch |err| return callFailure(err);
    defer exported.deinit();
    var result: surface.SavedSessionExport = .{};
    for (exported.value.files) |file| {
        // A name this build does not know is a file it would upload unseen.
        const kind = surface.SavedSessionExport.Kind.named(file.name) orelse return error.SavedSessionCallFailed;
        const slot = result.slot(kind);
        if (slot.* != null) return error.SavedSessionCallFailed;
        slot.* = .{ .bytes = file.bytes, .masked_lines = file.masked_lines };
    }
    if (result.transcript == null) return error.SavedSessionCallFailed;
    return result;
}

const Imported = struct {
    session_id: []const u8,
    message_count: u64,
};

/// Has AgentCore save the reported session at `transcript_path` (a
/// `transcript.jsonl` AgentCore exported, with its `meta.json` beside it when
/// the report has one) as a new saved session of the Workspace at `cwd`.
///
/// The records are copied as they are; the session gets a new id and a title
/// naming `report_id`.
pub fn importReport(
    allocator: std.mem.Allocator,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    cwd: []const u8,
    transcript_path: []const u8,
    report_id: []const u8,
) CallError!surface.SavedSessionImport {
    var answer = try ask(allocator, api.transcript().importSession(), runtime, .{
        .cwd = cwd,
        .source = "metacodes",
        .path = transcript_path,
        .report_id = report_id,
    });
    defer answer.deinit(api);
    switch (answer.status orelse return error.SavedSessionCallFailed) {
        .ok => {},
        .invalid_argument => {
            // What the report holds is not a session AgentCore can keep; no
            // retry with the same files changes that.
            if (answer.refusedAs(allocator, &.{
                "not_a_session",
                "empty_session",
                "session_too_large",
                "file_too_large",
            }) catch |err| return callFailure(err)) return error.SavedSessionSourceRejected;
            if (answer.refusedAs(allocator, &.{ "file_not_readable", "invalid_path" }) catch |err| return callFailure(err))
                return error.SavedSessionSourceUnreadable;
            return error.SavedSessionCallFailed;
        },
        .invalid_state => return error.SavedSessionStoreUnavailable,
        .out_of_memory => return error.OutOfMemory,
        else => return error.SavedSessionCallFailed,
    }
    const imported = decode(Imported, allocator, answer.bytes) catch |err| return callFailure(err);
    defer imported.deinit();
    return .{
        .session_id = surface.SavedSessionId.parse(imported.value.session_id) orelse return error.SavedSessionCallFailed,
        .message_count = imported.value.message_count,
    };
}

fn ownEntry(arena: std.mem.Allocator, entry: Listed.Entry) error{OutOfMemory}!?surface.SavedSessionEntry {
    const id = surface.SavedSessionId.parse(entry.session_id) orelse return null;
    return .{
        .session_id = id,
        .title = try arena.dupe(u8, cutText(entry.title, surface.max_saved_session_title_bytes)),
        .message_count = entry.message_count,
        .modified_unix_ms = if (entry.last_modified_ns <= 0)
            0
        else
            std.math.cast(u64, @divFloor(entry.last_modified_ns, std.time.ns_per_ms)) orelse std.math.maxInt(u64),
    };
}

fn ownMessage(arena: std.mem.Allocator, message: Messages.Message) error{OutOfMemory}!surface.SavedMessage {
    const role: surface.SavedMessageRole = if (std.mem.eql(u8, message.role, "user"))
        .user
    else if (std.mem.eql(u8, message.role, "assistant"))
        .assistant
    else
        // Not a turn of the conversation a reader follows.
        return .{ .index = message.index, .role = .user, .blocks = &.{} };
    if (!std.mem.eql(u8, message.origin, "participant"))
        return .{ .index = message.index, .role = role, .blocks = &.{} };
    var blocks: std.ArrayList(surface.SavedBlock) = .empty;
    var truncated = false;
    for (message.blocks) |block| {
        const reduced: surface.SavedBlock = if (std.mem.eql(u8, block.type, "text")) text: {
            if (block.host_injected or block.text.len == 0) continue;
            break :text try ownText(arena, .text, block.text, surface.max_saved_text_bytes);
        } else if (std.mem.eql(u8, block.type, "tool_use")) tool: {
            var use = try ownText(arena, .tool_use, block.input, surface.max_saved_tool_bytes);
            use.name = try arena.dupe(u8, cutText(block.name, surface.max_saved_session_title_bytes));
            break :tool use;
        } else if (std.mem.eql(u8, block.type, "tool_result")) result: {
            var result = try ownText(arena, .tool_result, block.content, surface.max_saved_tool_bytes);
            result.is_error = block.is_error;
            break :result result;
        } else if (std.mem.eql(u8, block.type, "image"))
            .{ .kind = .image }
        else
            // Thinking and opaque reasoning are the model's, not the reader's.
            continue;
        if (blocks.items.len == surface.max_saved_message_blocks) {
            truncated = true;
            break;
        }
        try blocks.append(arena, reduced);
    }
    return .{ .index = message.index, .role = role, .blocks = blocks.items, .truncated = truncated };
}

fn ownText(
    arena: std.mem.Allocator,
    kind: surface.SavedBlockKind,
    text: []const u8,
    max_bytes: usize,
) error{OutOfMemory}!surface.SavedBlock {
    const kept = cutText(text, max_bytes);
    return .{ .kind = kind, .text = try arena.dupe(u8, kept), .truncated = kept.len != text.len };
}

/// The longest prefix of `text` within `max_bytes` that ends on a UTF-8
/// boundary.
fn cutText(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

fn callFailure(err: ReadError) CallError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SavedSessionUnreadable => error.SavedSessionCallFailed,
    };
}

/// One answer of the table: its status and the JSON AgentCore owns until
/// `deinit`. A refusal's JSON arrives in the result, like a success's.
const Answer = struct {
    /// Null for a status code this build does not know.
    status: ?sdk.Status,
    bytes: []const u8,
    result: wire.OwnedBytesV1,
    diagnostic: wire.OwnedBytesV1,

    fn deinit(self: *Answer, api: sdk.Api) void {
        release(api, &self.result);
        release(api, &self.diagnostic);
    }

    /// Whether the refusal names one of `kinds`.
    fn refusedAs(self: *const Answer, allocator: std.mem.Allocator, kinds: []const []const u8) ReadError!bool {
        const refusal = try decode(Refusal, allocator, self.bytes);
        defer refusal.deinit();
        for (kinds) |kind| if (std.mem.eql(u8, refusal.value.@"error", kind)) return true;
        return false;
    }
};

fn ask(
    allocator: std.mem.Allocator,
    slot: wire.JsonRequestFnV1,
    runtime: *wire.RuntimeHandle,
    request: anytype,
) error{OutOfMemory}!Answer {
    const json = std.json.Stringify.valueAlloc(allocator, request, .{}) catch return error.OutOfMemory;
    defer allocator.free(json);
    var answer: Answer = .{
        .status = null,
        .bytes = "",
        .result = std.mem.zeroes(wire.OwnedBytesV1),
        .diagnostic = std.mem.zeroes(wire.OwnedBytesV1),
    };
    const code = slot(runtime, sdk.bytesView(json), &answer.result, &answer.diagnostic);
    answer.status = sdk.Status.fromCode(code) catch null;
    // Bytes that cannot be borrowed leave nothing to decode, which every
    // caller already answers as an unreadable result.
    answer.bytes = sdk.borrowedBytes(.{ .ptr = answer.result.ptr, .len = answer.result.len }) catch "";
    return answer;
}

fn decode(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8) ReadError!std.json.Parsed(T) {
    return std.json.parseFromSlice(T, allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.SavedSessionUnreadable,
    };
}

fn release(api: sdk.Api, buffer: *wire.OwnedBytesV1) void {
    if (buffer.ptr != null or buffer.len != 0) api.bufferRelease()(buffer);
}

test "a cut never splits a UTF-8 sequence" {
    try std.testing.expectEqualStrings("ab", cutText("ab", 4));
    try std.testing.expectEqualStrings("a", cutText("a\u{4e2d}", 2));
    try std.testing.expectEqualStrings("a\u{4e2d}", cutText("a\u{4e2d}b", 4));
    try std.testing.expectEqualStrings("", cutText("\u{4e2d}", 1));
}
