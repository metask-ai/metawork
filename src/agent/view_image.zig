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
// Only the tag is model-facing. The execution link also carries the source
// when different failures at the Host boundary have the same tool status.
pub const Failure = union(enum) {
    vision_unavailable,
    unsupported_format,
    size_limit: enum { input, resource },
    path_denied,
    service_failed: enum { callback_unavailable, link_closed },
    cancelled,
    invalid_arguments,
    output_limit,

    pub fn origin(self: Failure) @import("metawork_log_contract").Origin {
        return switch (self) {
            .invalid_arguments, .unsupported_format, .path_denied, .cancelled => .user,
            .size_limit => |source| switch (source) {
                .input => .user,
                .resource => .internal,
            },
            .service_failed => |source| switch (source) {
                .callback_unavailable => .internal,
                .link_closed => .unknown,
            },
            .output_limit => .internal,
            .vision_unavailable => .unknown,
        };
    }
};
pub const Read = union(enum) { image: completion.Image, failed: Failure };
pub const Input = struct {
    target: Target,
    can_disable_reasoning: bool = false,
    transport: completion.Transport,
    credential: media.CredentialReader,
    context: *anyopaque,
    /// On success bytes belong to the supplied allocator.
    read_fn: *const fn (*anyopaque, std.mem.Allocator, []const u8, *const completion.Cancellation) Read,
};

pub const Outcome = union(enum) {
    described: struct { model: []const u8, description: []const u8, truncated: bool },
    failed: Failure,
    completion_failed: completion.Failure,

    pub fn jsonStringify(self: Outcome, json: *std.json.Stringify) std.json.Stringify.Error!void {
        switch (self) {
            .described => |description_result| try json.write(description_result),
            .failed => |failure| if (failure == .invalid_arguments)
                try json.write(.{ .status = std.meta.activeTag(failure), .hint = "Provide a nonempty string path and an optional string or null question, with no other fields." })
            else
                try json.write(.{ .status = std.meta.activeTag(failure) }),
            .completion_failed => |failure| switch (failure) {
                .provider_rejected => |rejection| try json.write(.{ .status = @tagName(failure), .http_status = rejection.status, .category = rejection.category }),
                .transport_failed => |stage| try json.write(.{ .status = @tagName(failure), .stage = stage }),
                else => try json.write(.{ .status = @tagName(failure) }),
            },
        }
    }
};

const Arguments = struct { path: []const u8, question: []const u8 };

fn parseArguments(arena: std.mem.Allocator, raw: []const u8) error{ InvalidArguments, SizeLimit, OutOfMemory }!Arguments {
    if (raw.len > 32 * 1024) return error.SizeLimit;
    const args = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidArguments;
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

pub fn inspect(arena: std.mem.Allocator, input: Input, raw: []const u8, cancellation: *completion.Cancellation, usage: *Usage) Outcome {
    const args = parseArguments(arena, raw) catch |err| return .{ .failed = switch (err) {
        error.InvalidArguments => .invalid_arguments,
        error.SizeLimit => .{ .size_limit = .input },
        error.OutOfMemory => .{ .size_limit = .resource },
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
    const client = completion.Completion.init(arena, input.transport, .{ .target = input.target, .credential = secret[0..len] }) catch |err| return .{ .completion_failed = switch (err) {
        error.InvalidConfig => .invalid_config,
        error.OutOfMemory => .out_of_memory,
    } };
    defer client.deinit();
    const parts = [_]completion.Part{ .{ .image = image }, .{ .text = if (args.question.len != 0) args.question else "Describe the image." } };
    // No deadline: the Run's own cancellation bounds the call, with the idle
    // timeout for a stalled connection.
    var outcome = completion.auxiliary.call(.{ .completion = client, .can_disable_reasoning = input.can_disable_reasoning }, .{
        .system = "Answer the question about the image. Transcribe visible text verbatim. Say when a detail is uncertain.",
        .messages = &.{.{ .role = .user, .parts = &parts }},
        .max_output_tokens = 8192,
        .connect_timeout_ms = 10_000,
        .idle_timeout_ms = 30 * std.time.ms_per_min,
    }, cancellation, null);
    if (outcome.usage()) |used| usage.* = used;
    const reply = switch (outcome) {
        .failure => |failure| return switch (failure) {
            .completion => |reason| .{ .completion_failed = reason },
            .cancelled, .timeout, .watchdog_unavailable => .{ .failed = .cancelled },
        },
        .reply => |*value| value,
    };
    const text = reply.text();
    if (reply.ending() == .output_limit and text.len == 0) return .{ .failed = .output_limit };
    var end = @min(text.len, 32 * 1024);
    while (end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    return .{ .described = .{
        .description = text[0..end],
        .model = input.target.model,
        .truncated = reply.ending() == .output_limit or end < text.len,
    } };
}
