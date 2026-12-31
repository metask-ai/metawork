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
    thinkingConfig: ?struct { thinkingBudget: ?u32 = null, thinkingLevel: ?[]const u8 = null } = null,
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
            .thinkingConfig = switch (request.reasoning) {
                .unstated => null,
                .off => .{ .thinkingBudget = 0 },
                .effort => |effort| .{ .thinkingLevel = thinkingLevel(effort) },
            },
        },
    }, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    const encoded_model = try encodePathSegment(allocator, config.model);
    defer allocator.free(encoded_model);
    const separator: []const u8 = if (std.mem.endsWith(u8, config.base_url, "/")) "" else "/";
    const url = std.fmt.allocPrint(
        allocator,
        "{s}{s}v1beta/models/{s}:generateContent",
        .{ config.base_url, separator, encoded_model },
    ) catch return error.OutOfMemory;
    defer allocator.free(url);
    var encoded = try codec.EncodedRequest.init(allocator, url, body);
    errdefer encoded.deinit();
    try encoded.addHeader("content-type", "application/json", false);
    try encoded.addHeader("accept", "application/json", false);
    try encoded.addHeader("x-goog-api-key", config.credential, true);
    return encoded;
}

/// Gemini 3 has three levels every model takes; an effort beyond them goes to
/// the nearest, as AgentCore sends it.
fn thinkingLevel(effort: types.Effort) []const u8 {
    return switch (effort) {
        .minimal, .low => "LOW",
        .medium => "MEDIUM",
        .high, .xhigh, .max => "HIGH",
    };
}

pub fn decode(
    allocator: std.mem.Allocator,
    body: []const u8,
) codec.Error!types.Result {
    var parsed = try codec.parseJson(allocator, body);
    defer parsed.deinit();
    const root = try codec.object(parsed.value);
    if (root.get("error")) |value| if (value != .null)
        return error.MalformedResponse;
    const candidates = try codec.array(root.get("candidates") orelse
        return error.MalformedResponse);
    if (candidates.items.len != 1) return error.UnsupportedResponse;
    const candidate = try codec.object(candidates.items[0]);
    const reason = try stopReason(try codec.string(candidate.get("finishReason") orelse
        return error.MalformedResponse));
    const parts: []const std.json.Value = parts: {
        if (candidate.get("content")) |value| {
            const content = try codec.object(value);
            if (content.get("parts")) |items| break :parts (try codec.array(items)).items;
        }
        if (reason == .max_tokens) break :parts &.{};
        return error.MalformedResponse;
    };
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    for (parts) |part_value| {
        const part = try codec.object(part_value);
        inline for (.{
            "functionCall",
            "functionResponse",
            "inlineData",
            "executableCode",
            "codeExecutionResult",
        }) |field| if (part.get(field)) |value| if (value != .null)
            return error.UnsupportedResponse;
        const text = try codec.string(part.get("text") orelse
            return error.UnsupportedResponse);
        const thought = if (part.get("thought")) |value|
            try codec.boolean(value)
        else
            false;
        if (!thought) try codec.appendText(allocator, &output, text);
    }
    const usage = if (root.get("usageMetadata")) |value|
        try decodeUsage(try codec.object(value))
    else
        types.Usage{};
    return codec.finishResult(allocator, &output, usage, reason);
}

fn decodeUsage(value: std.json.ObjectMap) codec.Error!types.Usage {
    const candidates = try codec.usageField(value, "candidatesTokenCount");
    const thoughts = try codec.usageField(value, "thoughtsTokenCount");
    return .{
        .input_tokens = try codec.usageField(value, "promptTokenCount"),
        .output_tokens = std.math.add(u64, candidates, thoughts) catch return error.MalformedResponse,
        .cache_read_input_tokens = try codec.usageField(value, "cachedContentTokenCount"),
    };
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

test "Gemini codec decodes one non-streaming text result" {
    var result = try decode(
        std.testing.allocator,
        "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hidden\",\"thought\":true},{\"text\":\"hello\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":3,\"candidatesTokenCount\":1}}",
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("hello", result.text);
    try std.testing.expectEqual(types.StopReason.end_turn, result.stop_reason);
}

test "Gemini request is non-streaming and keeps the credential out of the URL" {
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
    try std.testing.expect(std.mem.endsWith(u8, encoded.url, ":generateContent"));
    try std.testing.expect(std.mem.indexOf(u8, encoded.url, "SECRET") == null);
    try std.testing.expect(encoded.headers[2].sensitive);
    var parsed = try codec.parseJson(std.testing.allocator, encoded.body);
    defer parsed.deinit();
    const root = try codec.object(parsed.value);
    try std.testing.expectEqual(
        @as(i64, 1234),
        root.get("generationConfig").?.object.get("maxOutputTokens").?.integer,
    );
}

test "Gemini codec rejects function calls" {
    try std.testing.expectError(
        error.UnsupportedResponse,
        decode(
            std.testing.allocator,
            "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{}}]},\"finishReason\":\"STOP\"}]}",
        ),
    );
}

test "Gemini may omit empty parts when thinking exhausted the budget" {
    const usage =
        \\,"usageMetadata":{"promptTokenCount":81,"thoughtsTokenCount":1024}}
    ;
    for ([_][]const u8{
        "{\"candidates\":[{\"finishReason\":\"MAX_TOKENS\"}]" ++ usage,
        "{\"candidates\":[{\"finishReason\":\"MAX_TOKENS\",\"content\":{\"role\":\"model\"}}]" ++ usage,
    }) |body| {
        var result = try decode(std.testing.allocator, body);
        defer result.deinit();
        try std.testing.expectEqual(types.StopReason.max_tokens, result.stop_reason);
        try std.testing.expectEqualStrings("", result.text);
        try std.testing.expectEqual(@as(u64, 1024), result.usage.output_tokens);
    }
    try std.testing.expectError(error.MalformedResponse, decode(std.testing.allocator,
        \\{"candidates":[{"finishReason":"STOP"}]}
    ));
}
