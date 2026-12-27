//! Looking at saved Sessions that this process does not hold: who has one,
//! what is in it, and asking its holder to let go. Each call is the Runtime's,
//! needs no Session, and blocks for as long as AgentCore does, so never on the
//! window's main thread.
//!
//! What crosses to Product is plain data, already cut to what is shown. No
//! image, thought or text the host put in goes with it, and no application's
//! own name for itself: one this build does not know is `other`.

const std = @import("std");
const sdk = @import("metask_agentcore");
const wire = sdk.types;
const saved_session = @import("saved_session.zig");

const Allocator = std.mem.Allocator;

/// The most Sessions one look may name.
pub const max_looked = 200;
/// The newest transcript format this AgentCore can write.
const format_version = 1;

pub const max_page_messages = 200;
/// The most a page carries across the link, one message excepted.
pub const max_page_bytes = 1024 * 1024;
pub const max_message_text_bytes = 64 * 1024;
pub const max_tool_result_bytes = 8 * 1024;
pub const max_tool_input_bytes = 2 * 1024;
const max_tool_name_bytes = 256;
/// Parts of one message; what follows is left out and said to be.
const max_parts = 256;

pub const RequestId = [16]u8;

/// An application writes its own name into the shared folder, so the name is
/// only ever compared, never shown.
pub const Product = enum {
    metacodes,
    metawork,
    other,

    pub fn of(name: ?[]const u8) Product {
        const names = std.StaticStringMap(Product).initComptime(.{
            .{ "metacodes", .metacodes },
            .{ "metacodes-agentcore", .metacodes },
            .{ "metawork", .metawork },
        });
        return names.get(name orelse return .other) orelse .other;
    }
};

pub const LookRequest = struct {
    workspace: []const u8,
    session_ids: []const []const u8,
};

pub const Phase = enum { syncing, idle, run, compact, awaiting_user, background_job, migrating, yielding, unknown };

pub const Holder = struct {
    /// A Session of this Runtime has it.
    self: bool,
    product: Product,
    pid: ?u32,
    phase: Phase,
    /// Unix time.
    phase_since_ms: ?i64,
    wakeups: u32,
    can_hand_over: bool,
};

pub const Refusal = enum {
    run,
    compact,
    awaiting_user,
    background_job,
    migrating,
    syncing,
    host_queue,
    host_busy,
    share_copy_unsaved,
    unsupported,
    request_pending,
    newer_format,
    /// Not there, not readable, or an answer this build does not know.
    failed,
};

pub const Present = struct {
    holder: ?Holder,
    request: ?struct { id: RequestId, product: Product, mine: bool },
    reply: ?struct { id: RequestId, reason: Refusal },
    messages: u64,
    modified_ns: i64,
    bytes: u64,
    compact_boundary: u64,
    format_supported: bool,
    archived: bool,
    /// Null for one AgentCore guessed from the first message: nobody chose it.
    title: ?[]const u8,
    /// Whether a person gave it, or MetaWork did. The model gave the others.
    title_by_user: bool,
    /// Who wrote it last. Null when AgentCore does not say.
    writer: ?Product,
};

pub const Looked = union(enum) {
    /// `deleted`: AgentCore knows that somebody deleted it. Without that a
    /// missing session may as well be a folder that is broken.
    absent: struct { deleted: bool },
    present: Present,
};

/// In the request's order. Null: AgentCore did not answer.
pub const LookAnswer = ?[]const Looked;

pub fn look(arena: Allocator, api: sdk.Api, runtime: *wire.RuntimeHandle, request: LookRequest) Allocator.Error!LookAnswer {
    const text = try encode(arena, .{ .cwd = request.workspace, .session_ids = request.session_ids });
    const reply = try saved_session.call(arena, api, api.transcript().sessionOccupancy(), @as(?*wire.RuntimeHandle, runtime), text);
    if (reply != .ok) return null;
    return decodeLook(arena, reply.ok, request.session_ids);
}

pub fn decodeLook(arena: Allocator, bytes: []const u8, asked: []const []const u8) Allocator.Error!LookAnswer {
    const Wire = struct {
        const Occupancy = struct {
            state: []const u8,
            self: bool = false,
            product: ?[]const u8 = null,
            pid: ?u32 = null,
            phase: []const u8 = "unknown",
            busy_reason: ?[]const u8 = null,
            phase_since_ms: i64 = 0,
            wakeups: u32 = 0,
            handoff: []const u8 = "unsupported",
        };
        const Session = struct {
            session_id: []const u8,
            exists: bool,
            /// Absent from an AgentCore that does not say yet.
            deleted: bool = false,
            occupancy: ?Occupancy = null,
            handoff_request: ?struct { request_id: []const u8, requester_product: ?[]const u8 = null, mine: bool = false } = null,
            handoff_reply: ?struct { request_id: []const u8, reason: []const u8 } = null,
            message_count: u64 = 0,
            last_modified_ns: i128 = 0,
            transcript_bytes: u64 = 0,
            compact_boundary: u64 = 0,
            title: ?[]const u8 = null,
            title_source: ?[]const u8 = null,
            archived: bool = false,
            format_version: u64 = 1,
            /// Absent from an AgentCore that does not say yet.
            writer_product: ?[]const u8 = null,
        };
        sessions: []const Session,
    };
    const told = try parse(Wire, arena, bytes) orelse return null;
    if (told.sessions.len != asked.len) return null;
    const looked = try arena.alloc(Looked, asked.len);
    for (looked, told.sessions, asked) |*target, session, id| {
        if (!std.mem.eql(u8, session.session_id, id)) return null;
        if (!session.exists) {
            target.* = .{ .absent = .{ .deleted = session.deleted } };
            continue;
        }
        const occupancy = session.occupancy orelse return null;
        const giver: ?TitleGiver = if (session.title_source) |source| std.meta.stringToEnum(TitleGiver, source) else null;
        target.* = .{ .present = .{
            .holder = if (std.mem.eql(u8, occupancy.state, "free")) null else .{
                .self = occupancy.self,
                .product = .of(occupancy.product),
                .pid = occupancy.pid,
                .phase = phaseOf(occupancy.phase, occupancy.busy_reason),
                .phase_since_ms = if (occupancy.phase_since_ms > 0) occupancy.phase_since_ms else null,
                .wakeups = occupancy.wakeups,
                .can_hand_over = std.mem.eql(u8, occupancy.handoff, "supported"),
            },
            .request = if (session.handoff_request) |request| (if (requestId(request.request_id)) |known| .{
                .id = known,
                .product = .of(request.requester_product),
                .mine = request.mine,
            } else return null) else null,
            .reply = if (session.handoff_reply) |answer| (if (requestId(answer.request_id)) |known| .{
                .id = known,
                .reason = std.meta.stringToEnum(Refusal, answer.reason) orelse .failed,
            } else return null) else null,
            .messages = session.message_count,
            .modified_ns = std.math.cast(i64, session.last_modified_ns) orelse 0,
            .bytes = session.transcript_bytes,
            .compact_boundary = session.compact_boundary,
            .format_supported = session.format_version <= format_version,
            .archived = session.archived,
            .title = if (giver != null) (if (session.title) |title| cut(title, max_title_bytes) else null) else null,
            .title_by_user = if (giver) |by| by == .user else false,
            .writer = if (session.writer_product) |name| .of(name) else null,
        } };
    }
    return looked;
}

/// The longest title a look tells, a little more than AgentCore keeps.
pub const max_title_bytes = 512;

/// Who gave a title, by AgentCore's names. One of another source, a guess
/// among them, was given by nobody: it must not rename a Task.
const TitleGiver = enum { user, auto };

fn phaseOf(phase: []const u8, busy_reason: ?[]const u8) Phase {
    if (!std.mem.eql(u8, phase, "busy")) return switch (std.meta.stringToEnum(Phase, phase) orelse return .unknown) {
        .syncing, .idle, .yielding => |known| known,
        else => .unknown,
    };
    return switch (std.meta.stringToEnum(Phase, busy_reason orelse "") orelse return .unknown) {
        .run, .compact, .awaiting_user, .background_job, .migrating => |known| known,
        else => .unknown,
    };
}

pub const ReadRequest = struct {
    workspace: []const u8,
    session_id: []const u8,
    offset: u64,
    limit: u32,
};

pub const Part = union(enum) {
    text: []const u8,
    tool_use: struct { id: []const u8, name: []const u8, input: []const u8 },
    tool_result: struct { id: []const u8, content: []const u8, failed: bool },
    image,
    /// A kind of block this build does not know.
    unknown,
};

/// What AgentCore writes for a Skill the user ran: a record of that, whose
/// `parts` say it as the user would, and right behind it, for one that runs in
/// the conversation itself, the whole text of the Skill. AgentCore marks
/// neither as its own.
pub const SkillRecord = enum {
    none,
    invoked,
    /// Reads like such a text. Only right behind `invoked` it is one.
    body,
};

pub const Message = struct {
    index: u64,
    role: enum { user, assistant, other },
    /// `saved_session.messageDigest`.
    digest: [32]u8,
    /// A person wrote it, or an application for one: a turn begins here. That
    /// is where there is an `input`.
    starts_turn: bool,
    /// `saved_session.inputDigest`: what such a turn was asked. Null for any
    /// other message.
    input: ?[32]u8 = null,
    /// `saved_session.inputUnclear`.
    input_unclear: bool = false,
    skill: SkillRecord = .none,
    parts: []const Part,
    /// Something of it was left out for its length.
    truncated: bool,
};

pub const Page = struct {
    /// Names the whole version that was read, whatever part of it this is.
    content_id: []const u8,
    total: u64,
    /// Where the next page starts. Null at the end.
    next_offset: ?u64,
    compact_boundary: u64,
    messages: []const Message,
};

pub const ReadAnswer = union(enum) {
    page: Page,
    /// There is no such conversation.
    missing,
    unreadable,
};

pub fn read(arena: Allocator, api: sdk.Api, runtime: *wire.RuntimeHandle, request: ReadRequest) Allocator.Error!ReadAnswer {
    const text = try encode(arena, .{
        .cwd = request.workspace,
        .session_id = request.session_id,
        .offset = request.offset,
        .limit = std.math.clamp(request.limit, 1, max_page_messages),
        .include_image_data = false,
    });
    const reply = try saved_session.call(arena, api, api.transcript().readMessages(), @as(?*wire.RuntimeHandle, runtime), text);
    switch (reply) {
        .ok => |bytes| return decodePage(arena, bytes),
        .refused => |refused| {
            const kind = try refused.kind(arena) orelse return .unreadable;
            return if (std.mem.eql(u8, kind, "session_not_found")) .missing else .unreadable;
        },
        .contract_violation => return .unreadable,
    }
}

pub fn decodePage(arena: Allocator, bytes: []const u8) Allocator.Error!ReadAnswer {
    const Wire = struct {
        content_id: []const u8,
        total: u64,
        offset: u64,
        next_offset: ?u64,
        compact_boundary: u64 = 0,
        messages: []const std.json.Value,
    };
    const told = try parse(Wire, arena, bytes) orelse return .unreadable;
    var messages: std.ArrayList(Message) = .empty;
    try messages.ensureTotalCapacityPrecise(arena, told.messages.len);
    var used: usize = 0;
    var next = told.next_offset;
    for (told.messages, told.offset..) |value, index| {
        const message = try decodeMessage(arena, value, index) orelse return .unreadable;
        var size: usize = 64;
        for (message.parts) |part| size += 16 + switch (part) {
            .text => |text| text.len,
            .tool_use => |use| use.id.len + use.name.len + use.input.len,
            .tool_result => |result| result.id.len + result.content.len,
            .image, .unknown => 0,
        };
        // The rest comes with the next page.
        if (messages.items.len > 0 and used + size > max_page_bytes) {
            next = index;
            break;
        }
        used += size;
        messages.appendAssumeCapacity(message);
    }
    return .{ .page = .{
        .content_id = told.content_id,
        .total = told.total,
        .next_offset = next,
        .compact_boundary = told.compact_boundary,
        .messages = messages.items,
    } };
}

fn decodeMessage(arena: Allocator, value: std.json.Value, index: u64) Allocator.Error!?Message {
    const digest = saved_session.messageDigest(arena, value) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidMessage => null,
    };
    const role = value.object.get("role").?.string;
    const blocks = value.object.get("blocks").?.array.items;
    var message: Message = .{
        .index = index,
        .role = std.meta.stringToEnum(@FieldType(Message, "role"), role) orelse .other,
        .digest = digest,
        .starts_turn = false,
        .input = saved_session.inputDigest(value),
        .input_unclear = saved_session.inputUnclear(value),
        .parts = &.{},
        .truncated = false,
    };
    message.starts_turn = message.input != null;
    const typed = if (message.role == .user) saved_session.typedBlocks(blocks) else blocks;
    // What is beside the answers of tools is nobody's words.
    const wordless = message.role == .user and saved_session.answersTools(blocks);
    // Told from the whole text, which may be cut below.
    const alone = if (message.starts_turn and typed.len == 1) field(typed[0], "text") else null;
    const invocation = if (alone) |text| try skillInvocation(arena, text) else null;
    if (invocation != null) message.skill = .invoked else if (alone) |text| if (isSkillBody(text)) {
        message.skill = .body;
    };
    var parts: std.ArrayList(Part) = .empty;
    var text_left: usize = max_message_text_bytes;
    var results_left: usize = max_page_bytes / 2;
    for (typed) |block| {
        if (parts.items.len == max_parts) {
            message.truncated = true;
            break;
        }
        const Kind = enum { text, tool_use, tool_result, thinking, reasoning_item, image };
        const part: Part = switch (std.meta.stringToEnum(Kind, field(block, "type") orelse "") orelse {
            try parts.append(arena, .unknown);
            continue;
        }) {
            .thinking, .reasoning_item => continue,
            .image => .image,
            .text => text: {
                if (block.object.get("host_injected")) |injected| if (injected == .bool and injected.bool) continue;
                if (wordless) continue;
                const whole = invocation orelse field(block, "text") orelse "";
                const shown = cut(whole, text_left);
                text_left -= shown.len;
                if (shown.len < whole.len) message.truncated = true;
                if (shown.len == 0) continue;
                break :text .{ .text = shown };
            },
            .tool_use => use: {
                const input = field(block, "input") orelse "";
                if (input.len > max_tool_input_bytes) message.truncated = true;
                break :use .{ .tool_use = .{
                    .id = cut(field(block, "id") orelse "", max_tool_name_bytes),
                    .name = cut(field(block, "name") orelse "", max_tool_name_bytes),
                    .input = cut(input, max_tool_input_bytes),
                } };
            },
            .tool_result => result: {
                const content = field(block, "content") orelse "";
                // What AgentCore leaves of a result that was an image.
                const image = std.mem.startsWith(u8, content, "{\"type\":\"image\"");
                const shown = if (image) "" else cut(content, @min(max_tool_result_bytes, results_left));
                results_left -= shown.len;
                if (!image and shown.len < content.len) message.truncated = true;
                const failed = block.object.get("is_error") orelse std.json.Value{ .bool = false };
                try parts.append(arena, .{ .tool_result = .{
                    .id = cut(field(block, "tool_use_id") orelse "", max_tool_name_bytes),
                    .content = shown,
                    .failed = failed == .bool and failed.bool,
                } });
                if (!image) continue;
                break :result .image;
            },
        };
        try parts.append(arena, part);
    }
    message.parts = parts.items;
    return message;
}

const invocation_start = "{\"type\":\"metask.skill-invocation/v1\",";

/// `/name arguments` for AgentCore's record of a Skill the user ran, an
/// argument with spaces or quotes in it quoted. Null for any other text.
fn skillInvocation(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    if (!std.mem.startsWith(u8, text, invocation_start)) return null;
    const record = try parse(struct {
        catalog_revision: []const u8,
        skill_id: []const u8,
        invocation_name: []const u8,
        arguments: struct { values: []const []const u8 },
    }, arena, text) orelse return null;
    if (record.invocation_name.len == 0) return null;
    var line: std.Io.Writer.Allocating = .init(arena);
    line.writer.print("/{s}", .{record.invocation_name}) catch return error.OutOfMemory;
    for (record.arguments.values) |value| {
        line.writer.writeByte(' ') catch return error.OutOfMemory;
        const plain = value.len > 0 and std.mem.indexOfAny(u8, value, " \t\r\n\"'\\") == null;
        (if (plain) line.writer.writeAll(value) else std.json.Stringify.encodeJsonString(value, .{}, &line.writer)) catch return error.OutOfMemory;
    }
    return line.written();
}

/// The text of a Skill as AgentCore puts it behind the record: its name, and
/// where its files are.
fn isSkillBody(text: []const u8) bool {
    const heading = "# Skill: ";
    if (!std.mem.startsWith(u8, text, heading)) return false;
    const end = std.mem.indexOfScalarPos(u8, text, heading.len, '\n') orelse return false;
    return end > heading.len and std.mem.startsWith(u8, text[end..], "\n\nBase directory for this skill: ");
}

pub const HandoffRequest = struct {
    workspace: []const u8,
    session_id: []const u8,
    /// Null asks; otherwise the request to take back.
    withdraw: ?RequestId = null,
};

pub const HandoffAnswer = union(enum) {
    free,
    requested: RequestId,
    withdrawn,
    refused: Refusal,
};

pub fn requestHandoff(arena: Allocator, api: sdk.Api, runtime: *wire.RuntimeHandle, request: HandoffRequest) Allocator.Error!HandoffAnswer {
    const text = if (request.withdraw) |id|
        try encode(arena, .{ .cwd = request.workspace, .session_id = request.session_id, .action = "cancel", .request_id = @as([]const u8, &id) })
    else
        try encode(arena, .{ .cwd = request.workspace, .session_id = request.session_id, .action = "request" });
    return decodeHandoff(arena, try saved_session.call(arena, api, api.transcript().requestHandoff(), @as(?*wire.RuntimeHandle, runtime), text));
}

pub fn decodeHandoff(arena: Allocator, reply: saved_session.Reply) Allocator.Error!HandoffAnswer {
    switch (reply) {
        .ok => |bytes| {
            const told = try parse(struct { outcome: []const u8, request_id: ?[]const u8 = null }, arena, bytes) orelse return .{ .refused = .failed };
            const outcome = std.meta.stringToEnum(enum { free, requested, cancelled }, told.outcome) orelse return .{ .refused = .failed };
            return switch (outcome) {
                .free => .free,
                .cancelled => .withdrawn,
                .requested => .{ .requested = requestId(told.request_id orelse "") orelse return .{ .refused = .failed } },
            };
        },
        .refused => |refused| {
            if (refused.refusal == .newer_format) return .{ .refused = .newer_format };
            const Kind = enum { holder_busy, handoff_unsupported, request_pending };
            const kind = std.meta.stringToEnum(Kind, try refused.kind(arena) orelse "") orelse return .{ .refused = .failed };
            return .{ .refused = switch (kind) {
                .handoff_unsupported => .unsupported,
                .request_pending => .request_pending,
                .holder_busy => busy: {
                    const told = try parse(struct { phase: []const u8 = "", busy_reason: ?[]const u8 = null }, arena, refused.body) orelse break :busy .host_busy;
                    break :busy switch (phaseOf(told.phase, told.busy_reason)) {
                        .run => .run,
                        .compact => .compact,
                        .awaiting_user => .awaiting_user,
                        .background_job => .background_job,
                        .migrating => .migrating,
                        .syncing => .syncing,
                        .idle, .yielding, .unknown => .host_busy,
                    };
                },
            } };
        },
        .contract_violation => return .{ .refused = .failed },
    }
}

fn encode(arena: Allocator, value: anytype) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{}) catch return error.OutOfMemory;
}

/// Null when the bytes are not what AgentCore's contract says.
fn parse(comptime T: type, arena: Allocator, bytes: []const u8) Allocator.Error!?T {
    return std.json.parseFromSliceLeaky(T, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn field(block: std.json.Value, name: []const u8) ?[]const u8 {
    if (block != .object) return null;
    const value = block.object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

fn requestId(text: []const u8) ?RequestId {
    if (text.len != @sizeOf(RequestId)) return null;
    for (text) |c| if (!std.ascii.isHex(c)) return null;
    return text[0..@sizeOf(RequestId)].*;
}

/// The longest start of `text` within `limit` that ends between characters.
fn cut(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var end = limit;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

const testing = std.testing;
const test_id = "0123456789abcdef01234567";

fn lookedAt(arena: Allocator, session: []const u8) !Present {
    const bytes = try std.mem.concat(arena, u8, &.{ "{\"sessions\":[{\"session_id\":\"" ++ test_id ++ "\",\"exists\":true,", session, "}]}" });
    return ((try decodeLook(arena, bytes, &.{test_id})) orelse return error.TestUnexpectedResult)[0].present;
}

test "who has a session, as AgentCore tells it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const held = try lookedAt(arena,
        \\"occupancy":{"state":"held","self":false,"product":"metacodes","pid":4821,"phase":"busy","busy_reason":"run","phase_since_ms":1766400000000,"wakeups":2,"handoff":"supported"},
        \\"handoff_request":{"request_id":"0123456789abcdef","requester_product":"metawork","requested_at_ms":1,"mine":true},
        \\"handoff_reply":{"request_id":"0123456789abcdef","reason":"host_queue"},
        \\"message_count":4,"last_modified_ns":9,"transcript_bytes":400,"compact_boundary":1,"title":"t","title_source":"guess","archived":false,"format_version":1
    );
    try testing.expectEqualDeep(Holder{ .self = false, .product = .metacodes, .pid = 4821, .phase = .run, .phase_since_ms = 1766400000000, .wakeups = 2, .can_hand_over = true }, held.holder.?);
    try testing.expect(held.request.?.mine and held.request.?.product == .metawork);
    try testing.expectEqual(Refusal.host_queue, held.reply.?.reason);
    try testing.expectEqual(@as(?Product, null), held.writer);
    // An application too old to say, and one that says what is not known.
    const old = try lookedAt(arena,
        \\"occupancy":{"state":"held","self":false,"product":null,"pid":7,"phase":"unknown","busy_reason":null,"phase_since_ms":0,"wakeups":0,"handoff":"unsupported"},"handoff_request":null,"handoff_reply":null,"format_version":2,"writer_product":"metacodes-agentcore"
    );
    try testing.expectEqualDeep(Holder{ .self = false, .product = .other, .pid = 7, .phase = .unknown, .phase_since_ms = null, .wakeups = 0, .can_hand_over = false }, old.holder.?);
    try testing.expect(!old.format_supported and old.writer.? == .metacodes);
    try testing.expectEqual(null, (try lookedAt(arena, "\"occupancy\":{\"state\":\"free\"}")).holder);
    // A state this build does not know is somebody having it.
    try testing.expect((try lookedAt(arena, "\"occupancy\":{\"state\":\"later\"}")).holder != null);
    for ([_]struct { []const u8, bool }{ .{ "", false }, .{ ",\"deleted\":false", false }, .{ ",\"deleted\":true", true } }) |case| {
        const bytes = try std.mem.concat(arena, u8, &.{ "{\"sessions\":[{\"session_id\":\"" ++ test_id ++ "\",\"exists\":false", case[0], "}]}" });
        try testing.expectEqualDeep(Looked{ .absent = .{ .deleted = case[1] } }, (try decodeLook(arena, bytes, &.{test_id})).?[0]);
    }
    for ([_][]const u8{ "", "{\"sessions\":[]}", "{\"sessions\":[{\"session_id\":\"x\",\"exists\":false}]}", "{\"sessions\":[{\"session_id\":\"" ++ test_id ++ "\",\"exists\":true}]}" }) |bytes|
        try testing.expectEqual(null, try decodeLook(arena, bytes, &.{test_id}));
}

test "a title AgentCore guessed is no title" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, ?[]const u8, bool }{
        .{ "\"user\"", "named", true },
        .{ "\"auto\"", "named", false },
        .{ "\"guess\"", null, false },
        .{ "\"later\"", null, false },
        .{ "null", null, false },
    }) |case| {
        const present = try lookedAt(arena, try std.mem.concat(arena, u8, &.{ "\"occupancy\":{\"state\":\"free\"},\"title\":\"named\",\"title_source\":", case[0] }));
        try testing.expectEqualDeep(case[1], present.title);
        try testing.expectEqual(case[2], present.title_by_user);
    }
}

test "an application's own name for itself never leaves here" {
    for ([_]struct { ?[]const u8, Product }{
        .{ "metacodes", .metacodes },
        .{ "metacodes-agentcore", .metacodes },
        .{ "metawork", .metawork },
        .{ null, .other },
        .{ "", .other },
        .{ "MetaCodes", .other },
        .{ "metacodes\n\x1b[31mURGENT", .other },
        .{ "x" ** 4096, .other },
    }) |case| try testing.expectEqual(case[1], Product.of(case[0]));
}

test "a page holds what is shown, cut and without images, thoughts or host text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page = (try decodePage(arena,
        \\{"session_id":"s","content_id":"9:a:b","total":5,"offset":2,"next_offset":null,"compact_boundary":1,"compact_summary":null,"messages":[
        \\{"index":2,"role":"user","origin":"human","blocks":[{"type":"text","text":"<env>","host_injected":true},{"type":"text","text":"hi","host_injected":false},{"type":"image","media_type":"image/png","data":"QUJD"}]},
        \\{"index":3,"role":"assistant","origin":"x","blocks":[{"type":"thinking","thinking":"hm"},{"type":"tool_use","id":"t1","name":"Read","input":"{}"},{"type":"later","a":1},7]},
        \\{"index":4,"role":"user","origin":"tool","blocks":[{"type":"tool_result","tool_use_id":"t1","content":"no","is_error":true},{"type":"tool_result","tool_use_id":"t2","content":"{\"type\":\"image\",\"media_type\":\"image/png\"}","is_error":false}]}]}
    )).page;
    try testing.expectEqual(3, page.messages.len);
    try testing.expectEqualDeep(@as([]const Part, &.{ .{ .text = "hi" }, .image }), page.messages[0].parts);
    try testing.expectEqualDeep(@as([]const Part, &.{ .{ .tool_use = .{ .id = "t1", .name = "Read", .input = "{}" } }, .unknown, .unknown }), page.messages[1].parts);
    try testing.expectEqualDeep(@as([]const Part, &.{ .{ .tool_result = .{ .id = "t1", .content = "no", .failed = true } }, .{ .tool_result = .{ .id = "t2", .content = "", .failed = false } }, .image }), page.messages[2].parts);
    try testing.expect(page.messages[0].starts_turn and !page.messages[1].starts_turn and !page.messages[2].starts_turn);
    try testing.expectEqual(4, page.messages[2].index);
    for ([_][]const u8{ "", "[]", "{\"content_id\":\"a\",\"total\":1,\"offset\":0,\"next_offset\":null,\"messages\":[{}]}" }) |bytes|
        try testing.expectEqual(ReadAnswer.unreadable, try decodePage(arena, bytes));
}

test "what is beside the answers of tools is nobody's words, and no turn begins there" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page = (try decodePage(arena,
        \\{"content_id":"9:a:b","total":3,"offset":0,"next_offset":null,"messages":[
        \\{"role":"user","origin":"participant","blocks":[{"type":"tool_result","tool_use_id":"t1","content":"ok","is_error":false},{"type":"text","text":"[PostToolUse hook] formatted","host_injected":false}]},
        \\{"role":"user","origin":"participant","blocks":[{"type":"text","text":"Look here first","host_injected":false},{"type":"tool_result","tool_use_id":"t2","content":"ok","is_error":false}]},
        \\{"role":"user","origin":"participant","blocks":[{"type":"text","text":"[PostToolUse hook] formatted","host_injected":false}]}]}
    )).page;
    try testing.expectEqualDeep(@as([]const Part, &.{.{ .tool_result = .{ .id = "t1", .content = "ok", .failed = false } }}), page.messages[0].parts);
    try testing.expectEqualDeep(@as([]const Part, &.{.{ .tool_result = .{ .id = "t2", .content = "ok", .failed = false } }}), page.messages[1].parts);
    // By itself it was typed.
    try testing.expectEqualDeep(@as([]const Part, &.{.{ .text = "[PostToolUse hook] formatted" }}), page.messages[2].parts);
    for (page.messages, [_]bool{ false, false, true }) |message, turn| {
        try testing.expectEqual(turn, message.starts_turn);
        try testing.expectEqual(turn, message.input != null);
        try testing.expect(!message.input_unclear and !message.truncated);
    }
}

test "a Skill the user ran reads as they would have typed it, and its text is told by how it begins" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const start = "{\"type\":\"metask.skill-invocation/v1\",\"catalog_revision\":\"" ++ "a" ** 64 ++ "\",\"skill_id\":\"" ++ "b" ** 64 ++ "\",\"invocation_name\":\"review\",\"arguments\":{\"values\":[";
    const body = "# Skill: review\n\nBase directory for this skill: /home/me/.agents/skills/review\n\nRead the diff.";
    const Block = struct { type: []const u8 = "text", text: []const u8, host_injected: bool = false };
    const Case = struct { blocks: []const Block, shown: []const u8, skill: SkillRecord = .none, origin: []const u8 = "participant", role: []const u8 = "user" };
    for ([_]Case{
        .{ .blocks = &.{.{ .text = start ++ "]}}" }}, .shown = "/review", .skill = .invoked },
        .{ .blocks = &.{.{ .text = start ++ "\"pr\",\"1728\",\"two words\",\"\",\"a\\\"b\"]}}" }}, .shown = "/review pr 1728 \"two words\" \"\" \"a\\\"b\"", .skill = .invoked },
        // Told from all of it, and cut like any other text.
        .{ .blocks = &.{.{ .text = start ++ "\"" ++ "x" ** (max_message_text_bytes + 8) ++ "\"]}}" }}, .shown = "/review " ++ "x" ** (max_message_text_bytes - "/review ".len), .skill = .invoked },
        .{ .blocks = &.{.{ .text = body }}, .shown = body, .skill = .body },
        // Not whole, not all there, or not from the start.
        .{ .blocks = &.{.{ .text = start ++ "\"pr\"" }}, .shown = start ++ "\"pr\"" },
        .{ .blocks = &.{.{ .text = invocation_start ++ "\"invocation_name\":\"review\"}" }}, .shown = invocation_start ++ "\"invocation_name\":\"review\"}" },
        .{ .blocks = &.{.{ .text = "See " ++ start ++ "]}}" }}, .shown = "See " ++ start ++ "]}}" },
        // Somebody's own words, and what a Skill that ran by itself answered.
        .{ .blocks = &.{.{ .text = "# Skill: review" }}, .shown = "# Skill: review" },
        .{ .blocks = &.{.{ .text = "# Skill: review\n\nWrite one for me." }}, .shown = "# Skill: review\n\nWrite one for me." },
        .{ .blocks = &.{.{ .text = "# Skill: review (forked)\n\nDone" }}, .shown = "# Skill: review (forked)\n\nDone" },
        .{ .role = "assistant", .blocks = &.{.{ .text = body }}, .shown = body },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.shown[0..@min(case.shown.len, 80)]});
        const message = .{ .role = case.role, .origin = case.origin, .blocks = case.blocks };
        const page = (try decodePage(arena, try encode(arena, .{ .content_id = "9:a:b", .total = 1, .offset = 0, .next_offset = null, .messages = .{message} }))).page;
        try testing.expectEqualStrings(case.shown, page.messages[0].parts[0].text);
        try testing.expectEqual(case.skill, page.messages[0].skill);
        // What it is told apart by is what it was.
        if (std.mem.eql(u8, case.role, "user")) try testing.expectEqual(saved_session.textInputDigest(case.blocks[0].text), page.messages[0].input.?);
    }
    // With what the Host gave the Run before it.
    const led = .{ .role = "user", .origin = "participant", .blocks = .{ Block{ .text = saved_session.run_context_head ++ "# currentDate" ++ saved_session.run_context_foot, .host_injected = true }, Block{ .text = start ++ "]}}" } } };
    const page = (try decodePage(arena, try encode(arena, .{ .content_id = "9:a:b", .total = 1, .offset = 0, .next_offset = null, .messages = .{led} }))).page;
    try testing.expectEqual(.invoked, page.messages[0].skill);
    try testing.expectEqualDeep(@as([]const Part, &.{.{ .text = "/review" }}), page.messages[0].parts);
}

test "a long message is cut between characters, and a full page leaves the rest to the next" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Block = struct { type: []const u8 = "text", text: []const u8 };
    const Sent = struct { index: u64, role: []const u8 = "user", blocks: []const Block };
    const long = "a" ++ "\u{4f60}" ** (512 * 1024 / 3);
    var sent: [20]Sent = undefined;
    for (&sent, 0..) |*message, index| message.* = .{ .index = index, .blocks = &.{.{ .text = long }} };
    const bytes = try encode(arena, .{ .content_id = "9:a:b", .total = 40, .offset = 0, .next_offset = 20, .messages = &sent });
    const page = (try decodePage(arena, bytes)).page;
    for (page.messages) |message| {
        try testing.expect(message.truncated and message.parts[0].text.len <= max_message_text_bytes);
        try testing.expect(std.unicode.utf8ValidateSlice(message.parts[0].text));
    }
    try testing.expect(page.messages.len > 1 and page.messages.len < sent.len);
    try testing.expectEqual(page.messages.len, page.next_offset.?);
}

test "what asking for a session comes to" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { saved_session.Reply, HandoffAnswer };
    const refused = struct {
        fn with(status: u32, body: []const u8) saved_session.Reply {
            return .{ .refused = .{ .status_code = status, .refusal = saved_session.refusalOf(status), .body = @constCast(body) } };
        }
    }.with;
    for ([_]Case{
        .{ .{ .ok = @constCast("{\"outcome\":\"free\"}") }, .free },
        .{ .{ .ok = @constCast("{\"outcome\":\"cancelled\"}") }, .withdrawn },
        .{ .{ .ok = @constCast("{\"outcome\":\"requested\",\"request_id\":\"0123456789abcdef\",\"holder\":{}}") }, .{ .requested = "0123456789abcdef".* } },
        .{ .{ .ok = @constCast("{\"outcome\":\"requested\"}") }, .{ .refused = .failed } },
        .{ .{ .ok = @constCast("{\"outcome\":\"later\"}") }, .{ .refused = .failed } },
        .{ refused(wire.STATUS_BUSY, "{\"error\":\"holder_busy\",\"phase\":\"busy\",\"busy_reason\":\"awaiting_user\"}"), .{ .refused = .awaiting_user } },
        .{ refused(wire.STATUS_BUSY, "{\"error\":\"holder_busy\",\"phase\":\"syncing\",\"busy_reason\":null}"), .{ .refused = .syncing } },
        .{ refused(wire.STATUS_INVALID_STATE, "{\"error\":\"handoff_unsupported\"}"), .{ .refused = .unsupported } },
        .{ refused(wire.STATUS_SESSION_HANDOFF_IN_PROGRESS, "{\"error\":\"request_pending\"}"), .{ .refused = .request_pending } },
        .{ refused(wire.STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED, ""), .{ .refused = .newer_format } },
        .{ refused(wire.STATUS_CORE_ERROR + 100, ""), .{ .refused = .failed } },
        .{ .contract_violation, .{ .refused = .failed } },
    }) |case| try testing.expectEqualDeep(case[1], try decodeHandoff(arena, case[0]));
}
