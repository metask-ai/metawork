const std = @import("std");
const completion = @import("agent_completion");
const binding = @import("agent_model_binding");
const media = @import("image_generation.zig");
const http = @import("agent_http_transport");

pub const name = "ViewImage";
pub const description = "Use only when you cannot view the image directly. Inspect an original attachment of this task or an image in its workspace. Another model describes the image and its description may be incomplete. When truncated is true, the description contains only the text that fit the output limit.";
pub const schema =
    \\{"type":"object","properties":{"path":{"type":"string"},"question":{"type":["string","null"]}},"required":["path"],"additionalProperties":false}
;
pub const Target = binding.ModelTarget;
pub const Usage = completion.Usage;

/// What a call holds while the Host reads and prepares its image: the whole
/// file (at most the Host's 100 MB attachment limit), its decoded pixels (at
/// most 2.1 million, 4 bytes each) and the model image scaled and encoded
/// from them. Given back once the prepared image arrives.
pub const read_bytes: usize = 112 * 1024 * 1024;
/// What a call holds until it ends: the prepared image (at most 560 KB) and
/// its copies, the request that carries it, and the 4 MiB response.
pub const call_bytes: usize = 8 * 1024 * 1024;
/// The Runtime's ViewImage memory: two images read at once, or one read
/// beside many being described. A call waits for its share.
pub const memory_bytes: usize = 256 * 1024 * 1024;

const max_output_tokens: u64 = 8192;
/// The longest silence on the connection. Some models send nothing while they
/// think, for as long as it takes to use up the output budget: 100 ms a token,
/// as AgentCore allows a conversation, is 819 s, rounded up.
const idle_timeout_ms: u32 = 15 * std.time.ms_per_min;
/// One request, however much keeps arriving: a provider can keep a connection
/// open for good while its model writes nothing, and a scheduled Run has no
/// one to stop it. Waiting to send again after a refusal does not count.
pub const request_timeout_ms: u32 = 30 * std.time.ms_per_min;

pub const Budget = media.Budget;
/// Where a call's working memory comes from, and the clock it waits on.
pub const Memory = struct { budget: *Budget, io: std.Io };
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
    /// Only for a picture GenerateImage names: it is in a Workspace that may
    /// hold the shared sessions, and the Host does not know where those are.
    shared_sessions_unlocated,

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
            .shared_sessions_unlocated => .environment,
        };
    }
};
pub const Read = union(enum) { image: completion.Image, failed: Failure };
/// Reads the pictures a GenerateImage call names, as the Host prepares them
/// for an image model. A call holds `read_bytes` of the ViewImage memory for
/// each read; the bytes belong to the supplied allocator.
pub const Reader = struct {
    context: *anyopaque,
    read_fn: *const fn (*anyopaque, std.mem.Allocator, []const u8, *const completion.Cancellation) Read,
};
pub const Input = struct {
    target: Target,
    can_disable_reasoning: bool = false,
    transport: completion.Transport,
    credential: media.CredentialReader,
    context: *anyopaque,
    /// On success bytes belong to the supplied allocator.
    read_fn: *const fn (*anyopaque, std.mem.Allocator, []const u8, *const completion.Cancellation) Read,
    /// The first wait before sending again after the gateway refused the
    /// request for concurrency; the waits double up to ten times this.
    retry_delay_ms: u32 = 1_000,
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

/// Waits its turn for `read_bytes` and `call_bytes` of `memory`, gives
/// back `read_bytes` once the image is prepared and the rest when it
/// returns. The wait ends when `cancellation` is requested and the budget
/// woken.
pub fn inspect(arena: std.mem.Allocator, input: Input, raw: []const u8, cancellation: *completion.Cancellation, usage: *Usage, memory: Memory) Outcome {
    const args = parseArguments(arena, raw) catch |err| return .{ .failed = switch (err) {
        error.InvalidArguments => .invalid_arguments,
        error.SizeLimit => .{ .size_limit = .input },
        error.OutOfMemory => .{ .size_limit = .resource },
    } };
    if (cancellation.isRequested()) return .{ .failed = .cancelled };
    memory.budget.acquire(memory.io, read_bytes + call_bytes, cancellation) catch |err| return .{ .failed = switch (err) {
        error.Cancelled => .cancelled,
        error.TooLarge => .{ .size_limit = .resource },
    } };
    var held = read_bytes + call_bytes;
    defer memory.budget.release(memory.io, held);
    const image = switch (input.read_fn(input.context, arena, args.path, cancellation)) {
        .failed => |failure| return .{ .failed = failure },
        .image => |image| image,
    };
    // The file and its pixels are gone; only the prepared image remains.
    memory.budget.release(memory.io, read_bytes);
    held = call_bytes;
    var secret: [binding.max_credential_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    const len = input.credential.read_fn(input.credential.context, &secret) orelse return .{ .failed = .vision_unavailable };
    if (len == 0 or len > secret.len) return .{ .failed = .vision_unavailable };
    var retrying: Retrying = .{ .inner = input.transport, .io = memory.io, .first_delay_ms = input.retry_delay_ms };
    const client = completion.Completion.init(arena, retrying.transport(), .{ .target = input.target, .credential = secret[0..len] }) catch |err| return .{ .completion_failed = switch (err) {
        error.InvalidConfig => .invalid_config,
        error.OutOfMemory => .out_of_memory,
    } };
    defer client.deinit();
    const parts = [_]completion.Part{ .{ .image = image }, .{ .text = if (args.question.len != 0) args.question else "Describe the image." } };
    // No deadline: the Run's own cancellation bounds the call, and each
    // request has its own bounds.
    var outcome = completion.auxiliary.call(.{ .completion = client, .can_disable_reasoning = input.can_disable_reasoning }, .{
        .system = "Answer the question about the image. Transcribe visible text verbatim. Say when a detail is uncertain.",
        .messages = &.{.{ .role = .user, .parts = &parts }},
        .max_output_tokens = max_output_tokens,
        .connect_timeout_ms = 10_000,
        .idle_timeout_ms = idle_timeout_ms,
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
    // A filter, a refusal or a stop sequence breaks a description off as the
    // budget does.
    return .{ .described = .{
        .description = text[0..end],
        .model = input.target.model,
        .truncated = reply.ending() != .finished or end < text.len,
    } };
}

/// The vision transport, bounding each request and sending it again while the
/// gateway refuses it for concurrency, until the call is stopped. Such a
/// refusal reached no provider: nothing was described or charged.
const Retrying = struct {
    inner: completion.Transport,
    io: std.Io,
    first_delay_ms: u32,

    fn transport(self: *Retrying) completion.Transport {
        return .{ .context = self, .perform_fn = perform };
    }

    fn perform(context: ?*anyopaque, request: http.HttpRequest, cancellation: *const completion.Cancellation, buffer: []u8) completion.TransportError!completion.TransportResponse {
        const self: *Retrying = @ptrCast(@alignCast(context.?));
        var bounded = request;
        bounded.total_timeout_ms = request_timeout_ms;
        var refusals: u32 = 0;
        while (true) {
            const response = try self.inner.perform(bounded, cancellation, buffer);
            if (!media.concurrencyLimited(response.status, response.body)) return response;
            const end = std.Io.Timestamp.now(self.io, .awake).nanoseconds + media.concurrencyRetryDelayNs(self.first_delay_ms, refusals);
            while (true) {
                if (cancellation.isRequested()) return error.Cancelled;
                const remaining = end - std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                if (remaining <= 0) break;
                std.Io.Timeout.sleep(.{ .duration = .{ .raw = .fromNanoseconds(@min(remaining, 50 * std.time.ns_per_ms)), .clock = .awake } }, self.io) catch return error.Cancelled;
            }
            refusals +|= 1;
        }
    }
};
