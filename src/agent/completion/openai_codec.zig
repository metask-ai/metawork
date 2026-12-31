const std = @import("std");
const codec = @import("codec.zig");
const types = @import("types.zig");

const WireMessage = struct {
    role: []const u8,
    content: codec.Content(.chat),
};

pub fn encode(
    allocator: std.mem.Allocator,
    config: types.CodecConfig,
    request: types.Request,
) codec.Error!codec.EncodedRequest {
    const extra: usize = @intFromBool(request.system.len != 0);
    const messages = allocator.alloc(WireMessage, request.messages.len + extra) catch
        return error.OutOfMemory;
    defer allocator.free(messages);
    var index: usize = 0;
    if (request.system.len != 0) {
        messages[index] = .{ .role = "system", .content = .{ .text = request.system } };
        index += 1;
    }
    for (request.messages) |message| {
        messages[index] = .{
            .role = switch (message.role) {
                .user => "user",
                .assistant => "assistant",
            },
            .content = .{ .text = message.text, .parts = message.parts },
        };
        index += 1;
    }
    const body = std.json.Stringify.valueAlloc(allocator, .{
        .model = config.model,
        .messages = messages,
        .max_completion_tokens = request.max_output_tokens,
        .reasoning_effort = if (request.disable_reasoning) @as(?[]const u8, "none") else null,
        .stream = true,
        // Usage is not streamed unless asked for. AgentCore asks every
        // provider the same way, so one that refuses cannot hold a
        // conversation either.
        .stream_options = .{ .include_usage = true },
    }, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    var encoded = try codec.EncodedRequest.init(allocator, config.base_url, body);
    errdefer encoded.deinit();
    try encoded.addHeader("content-type", "application/json", false);
    const authorization = std.fmt.allocPrint(
        allocator,
        "Bearer {s}",
        .{config.credential},
    ) catch return error.OutOfMemory;
    defer {
        std.crypto.secureZero(u8, authorization);
        allocator.free(authorization);
    }
    try encoded.addHeader("authorization", authorization, true);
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
    while (try events.next()) |chunk| {
        if (codec.present(chunk, "usage")) |value| {
            const usage = try codec.object(value);
            try codec.updateCount(&answer.usage.input_tokens, usage, "prompt_tokens");
            try codec.updateCount(&answer.usage.output_tokens, usage, "completion_tokens");
            if (codec.present(usage, "prompt_tokens_details")) |details|
                try codec.updateCount(&answer.usage.cache_read_input_tokens, try codec.object(details), "cached_tokens");
        }
        const choice = try codec.onlyChoice(chunk, "choices") orelse continue;
        if (codec.present(choice, "delta")) |value| {
            const delta = try codec.object(value);
            if (codec.present(delta, "tool_calls")) |calls|
                if ((try codec.array(calls)).items.len != 0) return error.UnsupportedResponse;
            inline for (.{ "function_call", "refusal" }) |field|
                if (codec.present(delta, field) != null) return error.UnsupportedResponse;
            if (codec.present(delta, "content")) |content|
                try answer.append(allocator, try codec.string(content));
        }
        // Some providers send an empty reason on the events before the last.
        const reason = try codec.string(codec.present(choice, "finish_reason") orelse continue);
        if (reason.len != 0) try answer.stop(try stopReason(reason));
    }
    return answer.finish(allocator);
}

fn stopReason(value: []const u8) codec.Error!types.StopReason {
    if (std.mem.eql(u8, value, "stop")) return .end_turn;
    if (std.mem.eql(u8, value, "length")) return .max_tokens;
    if (std.mem.eql(u8, value, "content_filter")) return .content_filter;
    if (std.mem.eql(u8, value, "tool_calls") or
        std.mem.eql(u8, value, "function_call"))
        return error.UnsupportedResponse;
    return error.UnsupportedResponse;
}

test "OpenAI Chat codec encodes an explicit completion budget" {
    var encoded = try encode(std.testing.allocator, .{
        .credential = "fixture-secret",
        .base_url = "https://example.test/v1/chat/completions",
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
    try std.testing.expectEqual(
        @as(i64, 1234),
        root.get("max_completion_tokens").?.integer,
    );
    try std.testing.expect(root.get("max_tokens") == null);
    try std.testing.expect(root.get("stream").?.bool);
    // Without it a streamed answer reports no usage.
    try std.testing.expect(root.get("stream_options").?.object.get("include_usage").?.bool);
}

test "Chat keeps an answer cut short at its budget and rejects an empty one that claims to be whole" {
    const usage = "{\"choices\":[],\"usage\":{\"prompt_tokens\":81,\"completion_tokens\":1024}}";
    var cut = try codec.testDecode(decode, codec.testStream(&.{
        "{\"choices\":[{\"delta\":{\"content\":null,\"reasoning_content\":\"hidden\"},\"finish_reason\":null}]}",
        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}",
        usage,
    }));
    defer cut.deinit();
    try std.testing.expectEqual(types.StopReason.max_tokens, cut.stop_reason);
    try std.testing.expectEqualStrings("", cut.text);
    try std.testing.expectEqual(@as(u64, 1024), cut.usage.output_tokens);
    try std.testing.expectError(error.MalformedResponse, codec.testDecode(decode, codec.testStream(&.{
        "{\"choices\":[{\"delta\":{\"content\":null},\"finish_reason\":\"stop\"}]}",
        usage,
    })));
}

test "Chat takes an empty stop reason as not stopped, and rejects tool calls, a refusal and other choices" {
    const text = "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hello\"},\"finish_reason\":\"\"}]}";
    try std.testing.expectError(error.MalformedResponse, codec.testDecode(decode, codec.testStream(&.{text})));
    const stop = "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}";
    for ([_][]const u8{
        codec.testStream(&.{"{\"choices\":[{\"delta\":{\"tool_calls\":[{}]},\"finish_reason\":\"tool_calls\"}]}"}),
        codec.testStream(&.{ "{\"choices\":[{\"delta\":{\"refusal\":\"no\"}}]}", stop }),
        // The first choice never stopped: the second one's stop is not its.
        codec.testStream(&.{ text, "{\"choices\":[{\"index\":1,\"delta\":{},\"finish_reason\":\"stop\"}]}" }),
        codec.testStream(&.{"{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\"},{\"index\":1,\"finish_reason\":\"stop\"}]}"}),
    }) |body| try std.testing.expectError(error.UnsupportedResponse, codec.testDecode(decode, body));
}
