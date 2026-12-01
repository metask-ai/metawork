const std = @import("std");
const completion = @import("agent_completion");
const binding = @import("agent_model_binding");
const media = @import("image_generation.zig");

pub const name = "ViewImage";
pub const description = "Use only when you cannot view the image directly. Inspect an original attachment of this task or an image in its workspace. Another model describes the image and its description may be incomplete. When truncated is true, the description contains only the text that fit the output limit.";
pub const schema =
    \\{"type":"object","properties":{"path":{"type":"string"},"question":{"type":["string","null"]}},"required":["path"],"additionalProperties":false}
;
pub const Target = binding.ModelTarget;
pub const Usage = completion.Usage;
pub const Failure = enum { vision_unavailable, unsupported_format, size_limit, path_denied, service_failed, cancelled, invalid_arguments };
pub const Read = union(enum) { image: completion.Image, failed: Failure };
pub const Input = struct {
    target: Target,
    transport: completion.Transport,
    credential: media.CredentialReader,
    context: *anyopaque,
    /// On success bytes belong to the supplied allocator.
    read_fn: *const fn (*anyopaque, std.mem.Allocator, []const u8, *const completion.Cancellation) Read,
};

pub const Outcome = union(enum) {
    described: struct { model: []const u8, description: []const u8, truncated: bool },
    failed: Failure,
};

const Arguments = struct { path: []const u8, question: []const u8 };

fn parseArguments(arena: std.mem.Allocator, raw: []const u8) error{ InvalidArguments, SizeLimit }!Arguments {
    if (raw.len > 32 * 1024) return error.SizeLimit;
    const args = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err|
        return if (err == error.OutOfMemory) error.SizeLimit else error.InvalidArguments;
    if (args != .object) return error.InvalidArguments;
    const path = args.object.get("path") orelse return error.InvalidArguments;
    const question = args.object.get("question");
    if (path != .string or path.string.len == 0 or
        std.mem.indexOfScalar(u8, path.string, 0) != null or args.object.count() != 1 + @as(usize, @intFromBool(question != null)))
        return error.InvalidArguments;
    const prompt = switch (question orelse .null) {
        .null => "",
        .string => |value| value,
        else => return error.InvalidArguments,
    };
    if (path.string.len > 4096 or prompt.len > 4096) return error.SizeLimit;
    return .{ .path = path.string, .question = prompt };
}

pub fn inspect(arena: std.mem.Allocator, input: Input, raw: []const u8, cancellation: *const completion.Cancellation, usage: *Usage) Outcome {
    const args = parseArguments(arena, raw) catch |err| return .{ .failed = switch (err) {
        error.InvalidArguments => .invalid_arguments,
        error.SizeLimit => .size_limit,
    } };
    if (cancellation.isRequested()) return .{ .failed = .cancelled };
    const image = switch (input.read_fn(input.context, arena, args.path, cancellation)) {
        .failed => |failure| return .{ .failed = failure },
        .image => |image| image,
    };
    var secret: [binding.max_credential_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    const len = input.credential.read_fn(input.credential.context, &secret) orelse return .{ .failed = .vision_unavailable };
    if (len == 0 or len > secret.len) return .{ .failed = .vision_unavailable };
    const client = completion.Completion.init(arena, input.transport, .{ .target = input.target, .credential = secret[0..len] }) catch return .{ .failed = .vision_unavailable };
    defer client.deinit();
    const parts = [_]completion.Part{ .{ .image = image }, .{ .text = if (args.question.len != 0) args.question else "Describe the image." } };
    const result = switch (client.complete(.{
        .system = "Answer the question about the image. Transcribe visible text verbatim. Say when a detail is uncertain.",
        .messages = &.{.{ .role = .user, .parts = &parts }},
        .max_output_tokens = 1024,
        .connect_timeout_ms = 10_000,
    }, cancellation)) {
        .failure => |failure| return .{ .failed = if (failure == .cancelled) .cancelled else .service_failed },
        .result => |r| r,
    };
    usage.* = result.usage;
    if (result.text.len == 0) return .{ .failed = .service_failed };
    var end = @min(result.text.len, 32 * 1024);
    while (end < result.text.len and result.text[end] & 0xc0 == 0x80) end -= 1;
    return .{ .described = .{
        .description = result.text[0..end],
        .model = input.target.model,
        .truncated = result.stop_reason == .max_tokens or end < result.text.len,
    } };
}

test "ViewImage distinguishes invalid arguments from input size limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "{", "[]", "{}", "{\"path\":3}", "{\"path\":\"\"}", "{\"path\":\"a\",\"other\":0}", "{\"path\":\"a\",\"path\":\"b\"}", "{\"path\":\"a\",\"question\":false}" }) |raw|
        try std.testing.expectError(error.InvalidArguments, parseArguments(a, raw));
    try std.testing.expectError(error.SizeLimit, parseArguments(a, "{\"path\":\"" ++ "a" ** 4097 ++ "\"}"));
    try std.testing.expectError(error.SizeLimit, parseArguments(a, "{\"path\":\"a\",\"question\":\"" ++ "x" ** 4097 ++ "\"}"));
    for ([_][]const u8{ "{\"path\":\"a\"}", "{\"path\":\"a\",\"question\":null}" }) |raw| {
        const args = try parseArguments(a, raw);
        try std.testing.expectEqualStrings("a", args.path);
        try std.testing.expectEqualStrings("", args.question);
    }
}
