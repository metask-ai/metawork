//! Bounded, streamed Responses text Completion. No server-side state or tools.
const std = @import("std");
const codec = @import("codec.zig");
const types = @import("types.zig");

pub fn encode(
    allocator: std.mem.Allocator,
    config: types.CodecConfig,
    request: types.Request,
) codec.Error!codec.EncodedRequest {
    const Input = struct { role: []const u8, content: codec.Content(.responses) };
    const input = allocator.alloc(Input, request.messages.len) catch return error.OutOfMemory;
    defer allocator.free(input);
    for (request.messages, input) |message, *item| item.* = .{
        .role = switch (message.role) {
            .user => "user",
            .assistant => "assistant",
        },
        .content = .{ .text = message.text, .parts = message.parts },
    };
    const Reasoning = struct { effort: []const u8 = "none" };
    const body = std.json.Stringify.valueAlloc(allocator, .{
        .model = config.model,
        .instructions = if (request.system.len != 0) request.system else @as(?[]const u8, null),
        .input = input,
        .max_output_tokens = request.max_output_tokens,
        .reasoning = if (request.disable_reasoning) @as(?Reasoning, .{}) else null,
        .stream = true,
        .store = false,
    }, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    var encoded = try codec.EncodedRequest.init(allocator, config.base_url, body);
    errdefer encoded.deinit();
    try encoded.addHeader("content-type", "application/json", false);
    const authorization = std.fmt.allocPrint(allocator, "Bearer {s}", .{config.credential}) catch return error.OutOfMemory;
    defer {
        std.crypto.secureZero(u8, authorization);
        allocator.free(authorization);
    }
    try encoded.addHeader("authorization", authorization, true);
    return encoded;
}

/// The event that ends the stream says how the response ended and what it
/// used, and lists its items. Some providers list none there: the items each
/// sent whole as it was done then stand for them. Neither is put together from
/// deltas. `storage` is `codec.Events`'.
pub fn decode(allocator: std.mem.Allocator, body: []const u8, storage: []u8) codec.Error!types.Result {
    var events: codec.Events = undefined;
    events.init(allocator, body, storage);
    defer events.deinit();
    var result: ?types.Result = null;
    errdefer if (result) |*value| value.deinit();
    var done: Items = .{};
    defer done.text.deinit(allocator);
    // Counts only when the end lists no items.
    var done_reading: codec.Error!void = {};
    while (try events.next()) |event| {
        const kind = try codec.string(codec.present(event, "type") orelse continue);
        const prefix = "response.";
        if (!std.mem.startsWith(u8, kind, prefix)) continue;
        // Nothing of the response follows its end.
        if (result != null) return error.MalformedResponse;
        const status = kind[prefix.len..];
        if (std.mem.eql(u8, status, "output_item.done")) {
            if (done_reading) |_| done_reading = done.read(allocator, event.get("item") orelse .null) else |_| {}
            continue;
        }
        if (std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "cancelled")) return error.MalformedResponse;
        if (!std.mem.eql(u8, status, "completed") and !std.mem.eql(u8, status, "incomplete")) continue;
        const response = try codec.object(event.get("response") orelse return error.MalformedResponse);
        if (!std.mem.eql(u8, status, try codec.string(response.get("status") orelse return error.MalformedResponse)))
            return error.MalformedResponse;
        var listed: Items = .{};
        defer listed.text.deinit(allocator);
        const output = try codec.array(response.get("output") orelse return error.MalformedResponse);
        for (output.items) |item| try listed.read(allocator, item);
        if (output.items.len == 0) try done_reading;
        result = try finish(allocator, response, if (output.items.len != 0) &listed else &done);
    }
    return result orelse error.MalformedResponse;
}

/// The text of a response's items, in order.
const Items = struct {
    text: std.ArrayList(u8) = .empty,
    /// A message broke off, which only a response that did may hold.
    broke_off: bool = false,

    fn read(self: *Items, allocator: std.mem.Allocator, value: std.json.Value) codec.Error!void {
        const item = try codec.object(value);
        const kind = try codec.string(item.get("type") orelse return error.MalformedResponse);
        // A one-shot caller does not continue the response. Never project private
        // reasoning, summaries or encrypted reasoning into title/probe text.
        if (std.mem.eql(u8, kind, "reasoning")) return;
        if (!std.mem.eql(u8, kind, "message")) return error.UnsupportedResponse;
        const role = try codec.string(item.get("role") orelse return error.MalformedResponse);
        if (!std.mem.eql(u8, role, "assistant")) return error.UnsupportedResponse;
        const status = try codec.string(item.get("status") orelse return error.MalformedResponse);
        if (std.mem.eql(u8, status, "incomplete")) {
            self.broke_off = true;
        } else if (!std.mem.eql(u8, status, "completed")) return error.UnsupportedResponse;
        const content = try codec.array(item.get("content") orelse return error.MalformedResponse);
        for (content.items) |part_value| {
            const part = try codec.object(part_value);
            const part_kind = try codec.string(part.get("type") orelse return error.MalformedResponse);
            if (!std.mem.eql(u8, part_kind, "output_text")) return error.UnsupportedResponse;
            try codec.appendText(allocator, &self.text, try codec.string(part.get("text") orelse return error.MalformedResponse));
        }
    }
};

fn finish(allocator: std.mem.Allocator, root: std.json.ObjectMap, items: *Items) codec.Error!types.Result {
    if (root.get("error")) |value| if (value != .null) return error.MalformedResponse;
    const status = try codec.string(root.get("status") orelse return error.MalformedResponse);
    const reason: types.StopReason = if (std.mem.eql(u8, status, "completed")) completed: {
        if (root.get("incomplete_details")) |value| if (value != .null) return error.MalformedResponse;
        break :completed .end_turn;
    } else if (std.mem.eql(u8, status, "incomplete")) incomplete: {
        const details = try codec.object(root.get("incomplete_details") orelse return error.MalformedResponse);
        const value = try codec.string(details.get("reason") orelse return error.MalformedResponse);
        if (std.mem.eql(u8, value, "max_output_tokens")) break :incomplete .max_tokens;
        if (std.mem.eql(u8, value, "content_filter")) break :incomplete .content_filter;
        return error.UnsupportedResponse;
    } else return error.UnsupportedResponse;

    if (items.broke_off and reason == .end_turn) return error.UnsupportedResponse;
    var usage: types.Usage = .{};
    if (codec.present(root, "usage")) |value| {
        const fields = try codec.object(value);
        try codec.updateCount(&usage.input_tokens, fields, "input_tokens");
        try codec.updateCount(&usage.output_tokens, fields, "output_tokens");
        if (codec.present(fields, "input_tokens_details")) |details| {
            try codec.updateCount(&usage.cache_read_input_tokens, try codec.object(details), "cached_tokens");
            if (usage.cache_read_input_tokens > usage.input_tokens) return error.MalformedResponse;
        }
    }
    return codec.finishResult(allocator, &items.text, usage, reason);
}

test "Responses Completion owns an explicit streamed stateless request" {
    var encoded = try encode(std.testing.allocator, .{
        .credential = "fixture-secret",
        .base_url = "https://example.test/custom-endpoint",
        .model = "fixture-model",
    }, .{
        .system = "title only",
        .messages = &.{.{ .role = .user, .text = "hello\nworld" }},
        .max_output_tokens = 1234,
        .connect_timeout_ms = 1_000,
        .idle_timeout_ms = 1_000,
    });
    defer encoded.deinit();
    try std.testing.expectEqualStrings("https://example.test/custom-endpoint", encoded.view("fixture-source", 1, 1).url);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded.body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(true, root.get("stream").?.bool);
    try std.testing.expectEqual(false, root.get("store").?.bool);
    try std.testing.expectEqual(@as(i64, 1234), root.get("max_output_tokens").?.integer);
    try std.testing.expect(root.get("messages") == null and root.get("tools") == null);
    try std.testing.expectEqualStrings("title only", root.get("instructions").?.string);
    const input = root.get("input").?.array.items[0].object;
    try std.testing.expectEqualStrings("user", input.get("role").?.string);
    try std.testing.expectEqualStrings("hello\nworld", input.get("content").?.string);
    try std.testing.expect(encoded.view("fixture-source", 1, 1).headers[1].sensitive);
    try std.testing.expectEqualStrings("Bearer fixture-secret", encoded.view("fixture-source", 1, 1).headers[1].value);
}

test "Responses request releases partial allocations on failure" {
    const Fixture = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var encoded = try encode(allocator, .{
                .credential = "fixture-secret",
                .base_url = "https://example.test/endpoint",
                .model = "fixture-model",
            }, .{
                .messages = &.{.{ .role = .user, .text = "hello" }},
                .max_output_tokens = 1234,
                .connect_timeout_ms = 1_000,
                .idle_timeout_ms = 1_000,
            });
            defer encoded.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Fixture.run, .{});
}

const text_item =
    \\{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"title"}]}
;

fn ended(comptime event: []const u8, comptime response: []const u8) []const u8 {
    return codec.testStream(&.{
        "{\"type\":\"response.output_text.delta\",\"output_index\":1,\"delta\":\"title\"}",
        "{\"type\":\"" ++ event ++ "\",\"response\":" ++ response ++ "}",
    });
}

test "Responses Completion projects only output text and preserves usage" {
    var result = try codec.testDecode(decode, ended("response.completed",
        \\{"status":"completed","output":[{"type":"reasoning","encrypted_content":"private","summary":[{"text":"not a title"}]},
    ++ text_item ++
        \\],"usage":{"input_tokens":10,"output_tokens":3,"input_tokens_details":{"cached_tokens":4}}}
    ));
    defer result.deinit();
    try std.testing.expectEqualStrings("title", result.text);
    try std.testing.expectEqual(types.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(u64, 10), result.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 3), result.usage.output_tokens);
    try std.testing.expectEqual(@as(u64, 4), result.usage.cache_read_input_tokens);
}

test "Responses Completion rejects tools, refusal and empty output whatever the deltas said" {
    for ([_][]const u8{
        ended("response.completed", "{\"status\":\"completed\",\"output\":[" ++ text_item ++ ",{\"type\":\"function_call\"}]}"),
        ended("response.completed", "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"no\"}]}]}"),
    }) |body| try std.testing.expectError(error.UnsupportedResponse, codec.testDecode(decode, body));
    try std.testing.expectError(error.MalformedResponse, codec.testDecode(decode, ended("response.completed", "{\"status\":\"completed\",\"output\":[]}")));
}

test "a response that failed, was cancelled or ends as something else than its status is no answer" {
    const whole = "{\"status\":\"completed\",\"output\":[" ++ text_item ++ "]}";
    for ([_][]const u8{
        comptime ended("response.failed", whole) ++ ended("response.completed", whole),
        comptime ended("response.cancelled", whole) ++ ended("response.completed", whole),
        ended("response.incomplete", whole),
        ended("response.completed", "{\"status\":\"in_progress\",\"output\":[" ++ text_item ++ "]}"),
    }) |body| try std.testing.expectError(error.MalformedResponse, codec.testDecode(decode, body));
}

test "items sent whole before an end that lists none are the answer, and count for nothing without that end" {
    const reasoning = "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"reasoning\",\"summary\":[{\"text\":\"private\"}]}}";
    const message = "{\"type\":\"response.output_item.done\",\"item\":" ++ text_item ++ "}";
    const tool = "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"status\":\"completed\"}}";
    const refusal = "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"no\"}]}}";
    const broken = "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"incomplete\",\"content\":[{\"type\":\"output_text\",\"text\":\"ti\"}]}}";
    const end = "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":3}}}";
    var result = try codec.testDecode(decode, codec.testStream(&.{ reasoning, message, end }));
    defer result.deinit();
    try std.testing.expectEqualStrings("title", result.text);
    try std.testing.expectEqual(types.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(u64, 3), result.usage.output_tokens);
    for ([_][]const u8{
        codec.testStream(&.{ message, tool, end }),
        codec.testStream(&.{ tool, message, end }),
        codec.testStream(&.{ message, refusal, end }),
        codec.testStream(&.{ broken, end }),
    }) |body| try std.testing.expectError(error.UnsupportedResponse, codec.testDecode(decode, body));
    for ([_][]const u8{
        codec.testStream(&.{message}),
        codec.testStream(&.{ reasoning, end }),
        codec.testStream(&.{ end, message }),
    }) |body| try std.testing.expectError(error.MalformedResponse, codec.testDecode(decode, body));
}

test "an end that lists its items is the answer alone, whatever was sent as done before it" {
    var result = try codec.testDecode(decode, codec.testStream(&.{
        "{\"type\":\"response.output_item.done\",\"item\":" ++ text_item ++ "}",
        "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\"}}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[" ++ text_item ++ "]}}",
    }));
    defer result.deinit();
    try std.testing.expectEqualStrings("title", result.text);
}

test "Responses Completion keeps truncation distinct from success" {
    var result = try codec.testDecode(decode, ended("response.incomplete", "{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"output\":[" ++ text_item ++ "]}"));
    defer result.deinit();
    try std.testing.expectEqual(types.StopReason.max_tokens, result.stop_reason);
    try std.testing.expectError(error.UnsupportedResponse, codec.testDecode(decode, ended("response.incomplete", "{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"unknown\"},\"output\":[" ++ text_item ++ "]}")));
}
