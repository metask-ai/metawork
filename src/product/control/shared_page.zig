//! One page of what was written elsewhere into a shared conversation, for the
//! Renderer: from what the watch has read, sanitized with the credentials
//! known now. Nothing of it is kept, and nothing is read from disk here.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const access = agent.shared_access;

pub const State = enum {
    ready,
    /// That version is not held any more: the view names another one.
    stale,
};

pub const Page = struct {
    state: State,
    /// The messages, as a JSON array.
    json: []const u8 = "[]",
    /// The first message held at all: what is before it was let go.
    first: u64 = 0,
    /// Where the next page starts; null at the end.
    next: ?u64 = null,
};

/// The shortest start of a credential worth hiding at the end of a cut text.
const min_credential_start = 4;

/// Writes messages from `from` on, as many as fit. `pieces` follow one
/// another. `text` hides whole credentials; one that a cut left the start of
/// is found here, and taken off the end.
pub fn write(output: []u8, text: anytype, credentials: []const []const u8, pieces: anytype, from: u64) !Page {
    var writer = std.Io.Writer.fixed(output);
    writer.writeByte('[') catch return error.SnapshotTooLarge;
    var page: Page = .{ .state = .ready };
    var any = false;
    var count: usize = 0;
    var before_it: ?*const access.Message = null;
    outer: for (pieces) |piece| for (piece.messages) |*message| {
        if (!any) page.first = message.index;
        any = true;
        // The two may be on two pages, or have been read at two times.
        const unsaid = isSkillText(before_it, message);
        before_it = message;
        if (message.index < from) continue;
        const before = writer.end;
        const fits = fits: {
            if (count > 0) writer.writeByte(',') catch break :fits false;
            (if (unsaid) writeUnsaid(&writer, message) else writeMessage(&writer, text, credentials, message, true)) catch |err| switch (@as(anyerror, err)) {
                error.WriteFailed, error.SnapshotTooLarge => break :fits false,
                else => |failure| return failure,
            };
            // Room for the end of the array.
            break :fits writer.end < output.len;
        };
        if (!fits) {
            writer.end = before;
            if (count > 0) {
                page.next = message.index;
                break :outer;
            }
            // Alone too large once escaped: it is said to be there.
            writeMessage(&writer, text, credentials, message, false) catch return error.SnapshotTooLarge;
        }
        count += 1;
    };
    writer.writeByte(']') catch return error.SnapshotTooLarge;
    page.json = writer.buffered();
    return page;
}

/// The text of the Skill the message before says the user ran. Without that one
/// here it is shown as it is: somebody may have typed just that.
fn isSkillText(before: ?*const access.Message, message: *const access.Message) bool {
    const invoked = before orelse return false;
    return message.skill == .body and invoked.skill == .invoked and invoked.index + 1 == message.index;
}

/// It keeps its place, and there is nothing to show.
fn writeUnsaid(writer: *std.Io.Writer, message: *const access.Message) !void {
    try writer.print("{{\"index\":{d},\"role\":\"{s}\",\"truncated\":false,\"parts\":[]}}", .{ message.index, @tagName(message.role) });
}

fn writeMessage(writer: *std.Io.Writer, text: anytype, credentials: []const []const u8, message: *const access.Message, whole: bool) !void {
    try writer.print("{{\"index\":{d},\"role\":\"{s}\",\"truncated\":{},\"parts\":[", .{ message.index, @tagName(message.role), message.truncated or !whole });
    if (whole) for (message.parts, 0..) |part, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.print("{{\"kind\":\"{s}\"", .{@tagName(part)});
        switch (part) {
            .text => |value| try writeField(writer, text, credentials, "text", value, message.truncated),
            .tool_use => |use| {
                try writeField(writer, text, credentials, "id", use.id, message.truncated);
                try writeField(writer, text, credentials, "name", use.name, message.truncated);
                try writeField(writer, text, credentials, "input", use.input, message.truncated);
            },
            .tool_result => |result| {
                try writeField(writer, text, credentials, "id", result.id, message.truncated);
                try writeField(writer, text, credentials, "content", result.content, message.truncated);
                try writer.print(",\"failed\":{}", .{result.failed});
            },
            .image, .unknown => {},
        }
        try writer.writeByte('}');
    };
    try writer.writeAll("]}");
}

fn writeField(writer: *std.Io.Writer, text: anytype, credentials: []const []const u8, comptime name: []const u8, value: []const u8, truncated: bool) !void {
    try writer.writeAll(",\"" ++ name ++ "\":");
    try text.writeJson(writer, if (truncated) withoutCutCredential(credentials, value) else value);
}

fn withoutCutCredential(credentials: []const []const u8, value: []const u8) []const u8 {
    var end = value.len;
    for (credentials) |known| {
        var len = @min(known.len -| 1, value.len);
        while (len >= min_credential_start) : (len -= 1) {
            if (!std.mem.endsWith(u8, value, known[0..len])) continue;
            end = @min(end, value.len - len);
            break;
        }
    }
    return value[0..end];
}

const testing = std.testing;

const PlainText = struct {
    hidden: []const u8 = "",

    pub fn writeJson(self: PlainText, writer: *std.Io.Writer, value: []const u8) !void {
        const shown = try std.mem.replaceOwned(u8, testing.allocator, value, if (self.hidden.len > 0) self.hidden else "\x00", "***");
        defer testing.allocator.free(shown);
        try std.json.Stringify.value(shown, .{}, writer);
    }
};

const Piece = struct { messages: []const access.Message };

fn said(index: u64, text: []const access.Part, truncated: bool) access.Message {
    return .{ .index = index, .role = .user, .digest = @splat(0), .starts_turn = true, .parts = text, .truncated = truncated };
}

test "a page holds what fits and names where the next one starts" {
    const pieces = [_]Piece{
        .{ .messages = &.{ said(3, &.{.{ .text = "one" }}, false), said(4, &.{.image}, false) } },
        .{ .messages = &.{said(5, &.{.{ .tool_result = .{ .id = "t", .content = "no", .failed = true } }}, false)} },
    };
    var output: [512]u8 = undefined;
    const all = try write(&output, PlainText{}, &.{}, &pieces, 0);
    try testing.expectEqualStrings(
        \\[{"index":3,"role":"user","truncated":false,"parts":[{"kind":"text","text":"one"}]},{"index":4,"role":"user","truncated":false,"parts":[{"kind":"image"}]},{"index":5,"role":"user","truncated":false,"parts":[{"kind":"tool_result","id":"t","content":"no","failed":true}]}]
    , all.json);
    try testing.expectEqual(3, all.first);
    try testing.expectEqual(null, all.next);
    var small: [180]u8 = undefined;
    const some = try write(&small, PlainText{}, &.{}, &pieces, 0);
    try testing.expectEqual(5, some.next.?);
    const rest = try write(&small, PlainText{}, &.{}, &pieces, some.next.?);
    try testing.expectEqual(null, rest.next);
    try testing.expect(std.mem.indexOf(u8, rest.json, "\"index\":4") == null);
    // Nothing held at all.
    try testing.expectEqualStrings("[]", (try write(&small, PlainText{}, &.{}, @as([]const Piece, &.{}), 0)).json);
}

test "the text of a Skill is not shown behind the record that the user ran it, and is anywhere else" {
    const ran: access.Message = .{ .index = 3, .role = .user, .digest = @splat(0), .starts_turn = true, .skill = .invoked, .parts = &.{.{ .text = "/review pr" }}, .truncated = false };
    const body: access.Message = .{ .index = 4, .role = .user, .digest = @splat(0), .starts_turn = true, .skill = .body, .parts = &.{.{ .text = "# Skill: review" }}, .truncated = true };
    const answer = said(5, &.{.{ .text = "Looks good" }}, false);
    const unsaid = "{\"index\":4,\"role\":\"user\",\"truncated\":false,\"parts\":[]}";
    var output: [1024]u8 = undefined;
    // Read at once, and at two times.
    const Pieces = []const Piece;
    for ([_]Pieces{ &.{.{ .messages = &.{ ran, body, answer } }}, &.{ .{ .messages = &.{ran} }, .{ .messages = &.{ body, answer } } } }) |pieces| {
        const all = try write(&output, PlainText{}, &.{}, pieces, 0);
        try testing.expect(std.mem.indexOf(u8, all.json, "/review pr") != null and std.mem.indexOf(u8, all.json, "Looks good") != null);
        try testing.expect(std.mem.indexOf(u8, all.json, unsaid) != null);
        // On two pages, wherever the first one ended.
        const rest = try write(&output, PlainText{}, &.{}, pieces, 4);
        try testing.expect(std.mem.startsWith(u8, rest.json, "[" ++ unsaid ++ ","));
        try testing.expectEqual(3, rest.first);
    }
    // Without the record right before it, it may be what somebody typed.
    var apart = body;
    apart.index = 6;
    var another = body;
    another.index = 5;
    for ([_]Pieces{ &.{.{ .messages = &.{body} }}, &.{.{ .messages = &.{ answer, apart } }}, &.{.{ .messages = &.{ ran, apart } }}, &.{.{ .messages = &.{ ran, body, another } }} }) |pieces| {
        const all = try write(&output, PlainText{}, &.{}, pieces, 0);
        try testing.expect(std.mem.indexOf(u8, all.json, "# Skill: review") != null);
    }
}

test "a message too large for a page is there without its text" {
    var output: [128]u8 = undefined;
    const pieces = [_]Piece{.{ .messages = &.{ said(0, &.{.{ .text = "x" ** 400 }}, false), said(1, &.{}, false) } }};
    const page = try write(&output, PlainText{}, &.{}, &pieces, 0);
    try testing.expect(std.mem.startsWith(u8, page.json, "[{\"index\":0,\"role\":\"user\",\"truncated\":true,\"parts\":[]}"));
}

test "a credential is hidden, and so is one a cut left the start of" {
    const secret = "sk-live-0123456789";
    var output: [512]u8 = undefined;
    const whole = [_]Piece{.{ .messages = &.{said(0, &.{.{ .text = "key " ++ secret ++ " end" }}, false)} }};
    const hidden = try write(&output, PlainText{ .hidden = secret }, &.{secret}, &whole, 0);
    try testing.expect(std.mem.indexOf(u8, hidden.json, "sk-live") == null);
    const cut = [_]Piece{.{ .messages = &.{said(0, &.{.{ .text = "key " ++ secret[0..12] }}, true)} }};
    const trimmed = try write(&output, PlainText{ .hidden = secret }, &.{secret}, &cut, 0);
    try testing.expect(std.mem.indexOf(u8, trimmed.json, "sk-l") == null);
    try testing.expect(std.mem.indexOf(u8, trimmed.json, "\"key \"") != null);
}
