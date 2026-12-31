const std = @import("std");
const codec = @import("codec.zig");
const types = @import("types.zig");

const WireMessage = struct {
    role: []const u8,
    content: codec.Content(.anthropic),
};

pub fn encode(
    allocator: std.mem.Allocator,
    config: types.CodecConfig,
    request: types.Request,
) codec.Error!codec.EncodedRequest {
    const messages = allocator.alloc(WireMessage, request.messages.len) catch
        return error.OutOfMemory;
    defer allocator.free(messages);
    for (request.messages, 0..) |message, index| {
        messages[index] = .{
            .role = switch (message.role) {
                .user => "user",
                .assistant => "assistant",
            },
            .content = .{ .text = message.text, .parts = message.parts },
        };
    }
    const Thinking = struct { type: []const u8 = "disabled" };
    const body = std.json.Stringify.valueAlloc(allocator, .{
        .model = config.model,
        .system = if (request.system.len != 0) request.system else @as(?[]const u8, null),
        .messages = messages,
        .max_tokens = request.max_output_tokens,
        .thinking = if (request.disable_reasoning) @as(?Thinking, .{}) else null,
        .stream = true,
    }, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    var encoded = try codec.EncodedRequest.init(allocator, config.base_url, body);
    errdefer encoded.deinit();
    try encoded.addHeader("content-type", "application/json", false);
    try encoded.addHeader("anthropic-version", "2023-06-01", false);
    try encoded.addHeader("x-api-key", config.credential, true);
    return encoded;
}

/// `storage` is `codec.Events`'.
pub fn decode(
    allocator: std.mem.Allocator,
    body: []const u8,
    storage: []u8,
) codec.Error!types.Result {
    var events: codec.Events = undefined;
    events.init(allocator, body, storage);
    defer events.deinit();
    var answer: codec.Answer = .{};
    defer answer.deinit(allocator);
    var started = false;
    var thinking = false;
    while (try events.next()) |event| {
        const kind = try codec.string(codec.present(event, "type") orelse continue);
        if (std.mem.eql(u8, kind, "message_start")) {
            // Another message: what was read so far is not the start of it.
            if (started) return error.MalformedResponse;
            started = true;
            try updateUsage(&answer.usage, try codec.object(event.get("message") orelse
                return error.MalformedResponse));
        } else if (std.mem.eql(u8, kind, "content_block_start")) {
            const block = try codec.object(event.get("content_block") orelse
                return error.MalformedResponse);
            const block_type = try codec.string(block.get("type") orelse
                return error.MalformedResponse);
            thinking = std.mem.eql(u8, block_type, "thinking") or std.mem.eql(u8, block_type, "redacted_thinking");
            if (thinking) continue;
            if (!std.mem.eql(u8, block_type, "text")) return error.UnsupportedResponse;
            if (codec.present(block, "text")) |text| try answer.append(allocator, try codec.string(text));
        } else if (std.mem.eql(u8, kind, "content_block_delta")) {
            const delta = try codec.object(event.get("delta") orelse
                return error.MalformedResponse);
            const delta_type = try codec.string(delta.get("type") orelse
                return error.MalformedResponse);
            // Thinking, signatures and citations are not the answer's text.
            if (!std.mem.eql(u8, delta_type, "text_delta")) continue;
            if (thinking) return error.MalformedResponse;
            try answer.append(allocator, try codec.string(delta.get("text") orelse
                return error.MalformedResponse));
        } else if (std.mem.eql(u8, kind, "message_delta")) {
            try updateUsage(&answer.usage, event);
            const delta = try codec.object(codec.present(event, "delta") orelse continue);
            const reason = try codec.string(codec.present(delta, "stop_reason") orelse continue);
            if (reason.len != 0) try answer.stop(try stopReason(reason));
        }
    }
    return answer.finish(allocator);
}

fn updateUsage(usage: *types.Usage, reporter: std.json.ObjectMap) codec.Error!void {
    const value = try codec.object(codec.present(reporter, "usage") orelse return);
    inline for (@typeInfo(types.Usage).@"struct".fields) |field|
        try codec.updateCount(&@field(usage, field.name), value, field.name);
}

fn stopReason(value: []const u8) codec.Error!types.StopReason {
    if (std.mem.eql(u8, value, "end_turn")) return .end_turn;
    if (std.mem.eql(u8, value, "max_tokens")) return .max_tokens;
    if (std.mem.eql(u8, value, "stop_sequence")) return .stop_sequence;
    if (std.mem.eql(u8, value, "refusal")) return .refusal;
    if (std.mem.eql(u8, value, "tool_use")) return error.UnsupportedResponse;
    return error.UnsupportedResponse;
}

test "Anthropic codec uses the caller's explicit output budget" {
    var encoded = try encode(std.testing.allocator, .{
        .credential = "fixture-secret",
        .base_url = "https://example.test/v1/messages",
        .model = "fixture-model",
    }, .{
        .messages = &.{.{ .role = .user, .text = "hello" }},
        .max_output_tokens = 1234,
        .connect_timeout_ms = 1_000,
        .idle_timeout_ms = 1_000,
    });
    defer encoded.deinit();
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded.body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1234), root.get("max_tokens").?.integer);
    try std.testing.expect(root.get("stream").?.bool);
}

test "Anthropic codec rejects tool use" {
    for ([_][]const u8{
        codec.testStream(&.{"{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\"}}"}),
        codec.testStream(&.{"{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}"}),
    }) |body| try std.testing.expectError(error.UnsupportedResponse, codec.testDecode(decode, body));
}

test "Anthropic codec takes no text from a thinking block and no second message" {
    const thinking = "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}";
    const text = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"hidden\"}}";
    const start = "{\"type\":\"message_start\",\"message\":{}}";
    const stop = "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}";
    for ([_][]const u8{
        codec.testStream(&.{ start, thinking, text, stop }),
        codec.testStream(&.{ start, text, start, stop }),
    }) |body| try std.testing.expectError(error.MalformedResponse, codec.testDecode(decode, body));
}

test "Anthropic thinking-only budget exhaustion preserves stop reason and usage" {
    const thinking = [_][]const u8{
        "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}",
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"synthetic private reasoning\"}}",
    };
    var result = try codec.testDecode(decode, codec.testStream(&(thinking ++ .{"{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"},\"usage\":{\"output_tokens\":2048}}"})));
    defer result.deinit();
    try std.testing.expectEqual(types.StopReason.max_tokens, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 0), result.text.len);
    try std.testing.expectEqual(@as(u64, 7), result.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 2048), result.usage.output_tokens);
    try std.testing.expectError(error.MalformedResponse, codec.testDecode(decode, codec.testStream(&(thinking ++ .{"{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}"}))));
}
