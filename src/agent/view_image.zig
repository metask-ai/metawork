const std = @import("std");
const completion = @import("agent_completion");
const binding = @import("agent_model_binding");
const media = @import("image_generation.zig");

pub const name = "ViewImage";
pub const description = "Use only when you cannot view the image directly. Inspect an original attachment of this task or an image in its workspace. Another model describes the image and its description may be incomplete.";
pub const schema =
    \\{"type":"object","properties":{"path":{"type":"string"},"question":{"type":"string"}},"required":["path"],"additionalProperties":false}
;
pub const Target = binding.ModelTarget;
pub const Usage = completion.Usage;
pub const Failure = enum { vision_unavailable, unsupported_format, size_limit, path_denied, service_failed, cancelled };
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
    described: struct { model: []const u8, description: []const u8 },
    failed: Failure,
};

pub fn inspect(arena: std.mem.Allocator, input: Input, raw: []const u8, cancellation: *const completion.Cancellation, usage: *Usage) Outcome {
    if (raw.len > 32 * 1024) return .{ .failed = .size_limit };
    const args = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch return .{ .failed = .path_denied };
    if (args != .object) return .{ .failed = .path_denied };
    const path = args.object.get("path") orelse return .{ .failed = .path_denied };
    const question = args.object.get("question");
    if (path != .string or path.string.len == 0 or path.string.len > 4096 or
        std.mem.indexOfScalar(u8, path.string, 0) != null or args.object.count() != 1 + @as(usize, @intFromBool(question != null)))
        return .{ .failed = .path_denied };
    if (question) |q| if (q != .string or q.string.len > 4096) return .{ .failed = .size_limit };
    if (cancellation.isRequested()) return .{ .failed = .cancelled };
    const image = switch (input.read_fn(input.context, arena, path.string, cancellation)) {
        .failed => |failure| return .{ .failed = failure },
        .image => |image| image,
    };
    var secret: [binding.max_credential_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    const len = input.credential.read_fn(input.credential.context, &secret) orelse return .{ .failed = .vision_unavailable };
    if (len == 0 or len > secret.len) return .{ .failed = .vision_unavailable };
    const client = completion.Completion.init(arena, input.transport, .{ .target = input.target, .credential = secret[0..len] }) catch return .{ .failed = .vision_unavailable };
    defer client.deinit();
    const prompt = if (question) |q| q.string else "";
    const parts = [_]completion.Part{ .{ .image = image }, .{ .text = if (prompt.len != 0) prompt else "Describe the image." } };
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
    if (result.text.len == 0 or result.text.len > 32 * 1024 or result.stop_reason == .max_tokens) return .{ .failed = .service_failed };
    return .{ .described = .{ .description = result.text, .model = input.target.model } };
}
