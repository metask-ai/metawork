const std = @import("std");
const codec = @import("codec.zig");
const types = @import("types.zig");

const WirePart = struct {
    text: []const u8,
};

const WireContent = struct {
    role: []const u8,
    parts: codec.Content(.gemini),
};

const WireSystemInstruction = struct {
    parts: []const WirePart,
};

const WireGenerationConfig = struct {
    maxOutputTokens: u64,
    thinkingConfig: ?struct { thinkingBudget: u32 = 0 } = null,
};

pub fn encode(
    allocator: std.mem.Allocator,
    config: types.CodecConfig,
    request: types.Request,
) codec.Error!codec.EncodedRequest {
    const contents = allocator.alloc(WireContent, request.messages.len) catch
        return error.OutOfMemory;
    defer allocator.free(contents);
    for (request.messages, 0..) |message, index| {
        contents[index] = .{
            .role = switch (message.role) {
                .user => "user",
                .assistant => "model",
            },
            .parts = .{ .text = message.text, .parts = message.parts },
        };
    }
    const system_parts = [_]WirePart{.{ .text = request.system }};
    const body = std.json.Stringify.valueAlloc(allocator, .{
        .systemInstruction = if (request.system.len != 0) @as(?WireSystemInstruction, .{ .parts = &system_parts }) else null,
        .contents = contents,
        .generationConfig = WireGenerationConfig{
            .maxOutputTokens = request.max_output_tokens,
            .thinkingConfig = if (request.disable_reasoning) .{} else null,
        },
    }, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    const encoded_model = try encodePathSegment(allocator, config.model);
    defer allocator.free(encoded_model);
    const separator: []const u8 = if (std.mem.endsWith(u8, config.base_url, "/")) "" else "/";
    const url = std.fmt.allocPrint(
        allocator,
        "{s}{s}v1beta/models/{s}:streamGenerateContent?alt=sse",
        .{ config.base_url, separator, encoded_model },
    ) catch return error.OutOfMemory;
    defer allocator.free(url);
    var encoded = try codec.EncodedRequest.init(allocator, url, body);
    errdefer encoded.deinit();
    try encoded.addHeader("content-type", "application/json", false);
    try encoded.addHeader("x-goog-api-key", config.credential, true);
    return encoded;
}

/// Each event is a whole response holding the parts written since the one
/// before it. `storage` is `codec.Events`'.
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
    var candidate_tokens: u64 = 0;
    var thought_tokens: u64 = 0;
    while (try events.next()) |chunk| {
        if (codec.present(chunk, "usageMetadata")) |value| {
            const usage = try codec.object(value);
            try codec.updateCount(&answer.usage.input_tokens, usage, "promptTokenCount");
            try codec.updateCount(&answer.usage.cache_read_input_tokens, usage, "cachedContentTokenCount");
            try codec.updateCount(&candidate_tokens, usage, "candidatesTokenCount");
            try codec.updateCount(&thought_tokens, usage, "thoughtsTokenCount");
        }
        const candidate = try codec.onlyChoice(chunk, "candidates") orelse continue;
        if (codec.present(candidate, "content")) |content|
            if (codec.present(try codec.object(content), "parts")) |parts|
                for ((try codec.array(parts)).items) |part| try appendPart(allocator, &answer, try codec.object(part));
        const reason = try codec.string(codec.present(candidate, "finishReason") orelse continue);
        // Both say the model has not stopped yet.
        if (reason.len == 0 or std.mem.eql(u8, reason, "FINISH_REASON_UNSPECIFIED")) continue;
        try answer.stop(try stopReason(reason));
    }
    answer.usage.output_tokens = std.math.add(u64, candidate_tokens, thought_tokens) catch return error.MalformedResponse;
    return answer.finish(allocator);
}

fn appendPart(allocator: std.mem.Allocator, answer: *codec.Answer, part: std.json.ObjectMap) codec.Error!void {
    inline for (.{
        "functionCall",
        "functionResponse",
        "inlineData",
        "executableCode",
        "codeExecutionResult",
    }) |field| if (codec.present(part, field) != null) return error.UnsupportedResponse;
    const text = try codec.string(part.get("text") orelse return error.UnsupportedResponse);
    const thought = if (part.get("thought")) |value| try codec.boolean(value) else false;
    if (!thought) try answer.append(allocator, text);
}

fn stopReason(value: []const u8) codec.Error!types.StopReason {
    if (std.mem.eql(u8, value, "STOP")) return .end_turn;
    if (std.mem.eql(u8, value, "MAX_TOKENS")) return .max_tokens;
    inline for (.{
        "SAFETY",
        "RECITATION",
        "BLOCKLIST",
        "PROHIBITED_CONTENT",
        "SPII",
    }) |blocked| if (std.mem.eql(u8, value, blocked)) return .content_filter;
    return error.UnsupportedResponse;
}

fn encodePathSegment(
    allocator: std.mem.Allocator,
    value: []const u8,
) codec.Error![]u8 {
    const maximum = std.math.mul(usize, value.len, 3) catch
        return error.ResourceLimit;
    const output = allocator.alloc(u8, maximum) catch return error.OutOfMemory;
    var length: usize = 0;
    const hex = "0123456789ABCDEF";
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or
            byte == '.' or byte == '~')
        {
            output[length] = byte;
            length += 1;
        } else {
            output[length] = '%';
            output[length + 1] = hex[byte >> 4];
            output[length + 2] = hex[byte & 0x0f];
            length += 3;
        }
    }
    return allocator.realloc(output, length) catch {
        allocator.free(output);
        return error.OutOfMemory;
    };
}

test "Gemini request is streamed and keeps the credential out of the URL" {
    var encoded = try encode(std.testing.allocator, .{
        .credential = "SECRET",
        .base_url = "https://generativelanguage.googleapis.com",
        .model = "gemini/test",
    }, .{
        .messages = &.{.{ .role = .user, .text = "hello" }},
        .max_output_tokens = 1234,
        .connect_timeout_ms = 1_000,
        .idle_timeout_ms = 1_000,
    });
    defer encoded.deinit();
    try std.testing.expect(std.mem.endsWith(u8, encoded.url, "/v1beta/models/gemini%2Ftest:streamGenerateContent?alt=sse"));
    try std.testing.expect(std.mem.indexOf(u8, encoded.url, "SECRET") == null);
    try std.testing.expect(encoded.headers[1].sensitive);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded.body, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(
        @as(i64, 1234),
        root.get("generationConfig").?.object.get("maxOutputTokens").?.integer,
    );
}

test "Gemini codec rejects function calls and other candidates, and a reason that means not stopped is no stop" {
    for ([_][]const u8{
        codec.testStream(&.{"{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{}}]},\"finishReason\":\"STOP\"}]}"}),
        codec.testStream(&.{"{\"candidates\":[{\"index\":1,\"content\":{\"parts\":[{\"text\":\"hello\"}]},\"finishReason\":\"STOP\"}]}"}),
    }) |body| try std.testing.expectError(error.UnsupportedResponse, codec.testDecode(decode, body));
    try std.testing.expectError(error.MalformedResponse, codec.testDecode(decode, codec.testStream(&.{
        "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hello\"}]},\"finishReason\":\"FINISH_REASON_UNSPECIFIED\"}]}",
    })));
}

test "Gemini may omit empty parts when thinking exhausted the budget" {
    const usage =
        \\,"usageMetadata":{"promptTokenCount":81,"thoughtsTokenCount":1024}}
    ;
    for ([_][]const u8{
        codec.testStream(&.{"{\"candidates\":[{\"finishReason\":\"MAX_TOKENS\"}]" ++ usage}),
        codec.testStream(&.{"{\"candidates\":[{\"finishReason\":\"MAX_TOKENS\",\"content\":{\"role\":\"model\"}}]" ++ usage}),
    }) |body| {
        var result = try codec.testDecode(decode, body);
        defer result.deinit();
        try std.testing.expectEqual(types.StopReason.max_tokens, result.stop_reason);
        try std.testing.expectEqualStrings("", result.text);
        try std.testing.expectEqual(@as(u64, 1024), result.usage.output_tokens);
    }
    try std.testing.expectError(error.MalformedResponse, codec.testDecode(decode, codec.testStream(&.{"{\"candidates\":[{\"finishReason\":\"STOP\"}]}"})));
}
