//! MetaWork-owned one-shot text Completion.
//!
//! Provider JSON belongs here. DNS, HTTP, TLS and request cancellation are
//! supplied through the injected Transport. Every answer is streamed, received
//! whole and only then read.

const std = @import("std");
const types = @import("completion/types.zig");
const transport = @import("agent_http_transport");
const codec = @import("completion/codec.zig");
const openai = @import("completion/openai_codec.zig");
const responses = @import("completion/openai_responses_codec.zig");
const gemini = @import("completion/gemini_codec.zig");
const anthropic = @import("completion/anthropic_codec.zig");
const model_binding = @import("agent_model_binding");

/// One auxiliary call on top of Completion; see that file.
pub const auxiliary = @import("completion/auxiliary.zig");
pub const Protocol = @import("agent_protocol").Protocol;
pub const Transport = transport.Transport;
pub const HttpRequest = transport.HttpRequest;
pub const HttpHeader = transport.Header;
pub const Cancellation = transport.Cancellation;
pub const TransportError = transport.Error;
pub const TransportResponse = transport.Response;
pub const ModelBinding = model_binding.ModelBinding;
pub const Message = types.Message;
pub const Request = types.Request;
pub const Role = types.Role;
pub const Part = types.Part;
pub const Image = types.Image;
pub const Usage = types.Usage;
pub const StopReason = types.StopReason;
pub const Failure = types.Failure;
pub const Result = types.Result;
pub const CompleteOutcome = types.CompleteOutcome;
/// For the evaluations, which observe an answer beside the codecs.
pub const Events = codec.Events;
pub const max_messages = types.max_messages;
pub const max_output_tokens = types.max_output_tokens;
pub const max_request_bytes = types.max_request_bytes;
pub const max_response_bytes = types.max_response_bytes;
pub const max_result_bytes = types.max_result_bytes;

pub const InitError = error{
    InvalidConfig,
    OutOfMemory,
};

pub const Completion = struct {
    allocator: std.mem.Allocator,
    transport: Transport,
    provider_id: []u8,
    protocol: Protocol,
    credential: []u8,
    base_url: []u8,
    model: []u8,

    pub fn init(
        allocator: std.mem.Allocator,
        network: Transport,
        binding: ModelBinding,
    ) InitError!*Completion {
        try validateConfig(binding);
        const self = try allocator.create(Completion);
        errdefer allocator.destroy(self);
        const provider_id = try allocator.dupe(u8, binding.target.provider_id);
        errdefer allocator.free(provider_id);
        const credential = try allocator.dupe(u8, binding.credential);
        errdefer {
            std.crypto.secureZero(u8, credential);
            allocator.free(credential);
        }
        const base_url = try allocator.dupe(u8, binding.target.base_url);
        errdefer allocator.free(base_url);
        const model = try allocator.dupe(u8, binding.target.model);
        self.* = .{
            .allocator = allocator,
            .transport = network,
            .provider_id = provider_id,
            .protocol = binding.target.protocol,
            .credential = credential,
            .base_url = base_url,
            .model = model,
        };
        return self;
    }

    pub fn newCancellation(self: *const Completion) Cancellation {
        return Cancellation.init(self.transport);
    }

    pub fn complete(
        self: *Completion,
        request: Request,
        cancellation: *const Cancellation,
    ) CompleteOutcome {
        validateRequest(request) catch |failure| return .{ .failure = switch (failure) {
            error.InvalidRequest => .invalid_request,
            error.ResourceLimit => .resource_limit,
        } };
        if (cancellation.isRequested()) return .{ .failure = .cancelled };

        var encoded = switch (self.protocol) {
            .openai_responses => responses.encode(self.allocator, self.codecConfigView(), request),
            .openai_chat_completions => openai.encode(self.allocator, self.codecConfigView(), request),
            .anthropic_messages => anthropic.encode(self.allocator, self.codecConfigView(), request),
            .gemini_native => gemini.encode(self.allocator, self.codecConfigView(), request),
        } catch |failure| return .{ .failure = codecFailure(failure) };
        defer encoded.deinit();
        if (cancellation.isRequested()) return .{ .failure = .cancelled };

        const response_buffer = self.allocator.alloc(u8, types.max_response_bytes) catch
            return .{ .failure = .out_of_memory };
        defer {
            std.crypto.secureZero(u8, response_buffer);
            self.allocator.free(response_buffer);
        }
        const response = self.transport.perform(
            // The codec never sees provider_id; only the transport uses it.
            encoded.view(self.provider_id, request.connect_timeout_ms, request.idle_timeout_ms),
            cancellation,
            response_buffer,
        ) catch |failure| return .{ .failure = transportFailure(failure) };
        if (cancellation.isRequested()) return .{ .failure = .cancelled };
        if (response.status < 200 or response.status > 299) return .{ .failure = .{
            .provider_rejected = types.rejectionForStatus(response.status),
        } };

        const result = switch (self.protocol) {
            .openai_responses => responses.decode(self.allocator, response.body, response_buffer),
            .openai_chat_completions => openai.decode(self.allocator, response.body, response_buffer),
            .anthropic_messages => anthropic.decode(self.allocator, response.body, response_buffer),
            .gemini_native => gemini.decode(self.allocator, response.body, response_buffer),
        } catch |failure| return .{ .failure = codecFailure(failure) };
        return .{ .result = result };
    }

    pub fn deinit(self: *Completion) void {
        const allocator = self.allocator;
        allocator.free(self.provider_id);
        std.crypto.secureZero(u8, self.credential);
        allocator.free(self.credential);
        allocator.free(self.base_url);
        allocator.free(self.model);
        self.* = undefined;
        allocator.destroy(self);
    }

    fn codecConfigView(self: *const Completion) types.CodecConfig {
        return .{
            .credential = self.credential,
            .base_url = self.base_url,
            .model = self.model,
        };
    }
};

fn validateConfig(binding: ModelBinding) InitError!void {
    model_binding.validate(binding, .required_explicit) catch
        return error.InvalidConfig;
}

fn validateRequest(request: Request) error{ InvalidRequest, ResourceLimit }!void {
    if (request.max_output_tokens == 0 or
        request.idle_timeout_ms == 0 or request.connect_timeout_ms == 0 or request.connect_timeout_ms > types.max_connect_timeout_ms or
        request.messages.len == 0 or request.messages.len > types.max_messages or
        !std.unicode.utf8ValidateSlice(request.system))
        return error.InvalidRequest;
    if (request.max_output_tokens > types.max_output_tokens)
        return error.ResourceLimit;
    var total = request.system.len;
    for (request.messages) |message| {
        if ((message.parts.len == 0) == (message.text.len == 0) or !std.unicode.utf8ValidateSlice(message.text)) return error.InvalidRequest;
        if (message.parts.len > 256 or (message.parts.len != 0 and message.role != .user)) return error.InvalidRequest;
        for (message.parts) |part| {
            const size = switch (part) {
                .text => |s| if (s.len != 0 and std.unicode.utf8ValidateSlice(s)) s.len else return error.InvalidRequest,
                .image => |img| size: {
                    if (img.bytes.len == 0) return error.InvalidRequest;
                    if (img.bytes.len > types.max_request_bytes) return error.ResourceLimit;
                    break :size std.base64.standard.Encoder.calcSize(img.bytes.len);
                },
            };
            total = std.math.add(usize, total, size) catch return error.ResourceLimit;
        }
        total = std.math.add(usize, total, message.text.len) catch
            return error.ResourceLimit;
        if (total > types.max_request_bytes) return error.ResourceLimit;
    }
}

fn codecFailure(failure: codec.Error) Failure {
    return switch (failure) {
        error.OutOfMemory => .out_of_memory,
        error.ResourceLimit => .resource_limit,
        error.MalformedResponse => .malformed_response,
        error.UnsupportedResponse => .unsupported_response,
    };
}

fn transportFailure(failure: transport.Error) Failure {
    return switch (failure) {
        error.Cancelled => .cancelled,
        error.ResponseTooLarge, error.ResourceLimit => .resource_limit,
        error.OutOfMemory => .out_of_memory,
        error.DnsFailed => .{ .transport_failed = .dns },
        error.ConnectFailed => .{ .transport_failed = .connect },
        error.TlsFailed => .{ .transport_failed = .tls },
        error.WriteFailed => .{ .transport_failed = .write },
        error.ReadFailed => .{ .transport_failed = .read },
        error.InvalidHttp => .{ .transport_failed = .invalid_http },
        error.Unexpected => .{ .transport_failed = .other },
    };
}

const FakeTransport = struct {
    response: []const u8,
    private_provider_id: ?[]const u8 = null,
    status: u16 = 200,
    failure: ?transport.Error = null,
    perform_count: usize = 0,
    saw_sensitive_header: bool = false,
    request_streaming: bool = false,
    request_uncompressed: bool = false,
    request_has_responses_input: bool = false,

    fn port(self: *FakeTransport) Transport {
        return .{ .context = self, .perform_fn = perform };
    }

    fn perform(
        context: ?*anyopaque,
        request: HttpRequest,
        cancellation: *const Cancellation,
        response_buffer: []u8,
    ) transport.Error!transport.Response {
        const self: *FakeTransport = @ptrCast(@alignCast(context.?));
        self.perform_count += 1;
        if (self.failure) |failure| return failure;
        if (self.private_provider_id) |id| {
            if (std.mem.indexOf(u8, request.url, id) != null or
                std.mem.indexOf(u8, request.body, id) != null) return error.Unexpected;
            for (request.headers) |header| {
                if (std.mem.indexOf(u8, header.name, id) != null or
                    std.mem.indexOf(u8, header.value, id) != null) return error.Unexpected;
            }
        }
        if (cancellation.isRequested()) return error.Cancelled;
        for (request.headers) |header|
            self.saw_sensitive_header = self.saw_sensitive_header or header.sensitive;
        var parsed = std.json.parseFromSlice(std.json.Value, std.testing.allocator, request.body, .{}) catch
            return error.Unexpected;
        defer parsed.deinit();
        const fields = parsed.value.object;
        self.request_streaming = if (fields.get("stream")) |stream| stream.bool else std.mem.endsWith(u8, request.url, ":streamGenerateContent?alt=sse");
        self.request_uncompressed = request.require_identity_encoding;
        self.request_has_responses_input = fields.contains("input") and !fields.contains("messages");
        if (self.response.len > response_buffer.len) return error.ResponseTooLarge;
        @memcpy(response_buffer[0..self.response.len], self.response);
        return .{ .status = self.status, .body = response_buffer[0..self.response.len] };
    }
};

test "invalid config and request fail before Transport" {
    var fake = FakeTransport{ .response = "{}" };
    try std.testing.expectError(error.InvalidConfig, Completion.init(
        std.testing.allocator,
        fake.port(),
        .{
            .target = .{
                .provider_id = "fixture-provider",
                .protocol = .openai_responses,
                .base_url = "https://example.test",
                .model = "m",
            },
            .credential = "",
        },
    ));
    var oversized_credential = [_]u8{0xff} ** (model_binding.max_credential_bytes + 1);
    try std.testing.expectError(error.InvalidConfig, Completion.init(
        std.testing.allocator,
        fake.port(),
        .{
            .target = .{
                .provider_id = "fixture-provider",
                .protocol = .openai_responses,
                .base_url = "https://example.test",
                .model = "m",
            },
            .credential = &oversized_credential,
        },
    ));
    const owner = try Completion.init(std.testing.allocator, fake.port(), .{
        .target = .{
            .provider_id = "fixture-provider",
            .protocol = .openai_chat_completions,
            .base_url = "https://example.test/v1/chat/completions",
            .model = "m",
        },
        .credential = "secret",
    });
    defer owner.deinit();
    var cancellation = owner.newCancellation();
    try std.testing.expectEqual(
        Failure.invalid_request,
        owner.complete(.{ .messages = &.{}, .max_output_tokens = 4096, .connect_timeout_ms = 1_000, .idle_timeout_ms = 1_000 }, &cancellation).failure,
    );
    try std.testing.expectEqual(
        Failure.invalid_request,
        owner.complete(.{
            .messages = &.{.{ .role = .user, .text = "hello" }},
            .max_output_tokens = 0,
            .connect_timeout_ms = 1_000,
            .idle_timeout_ms = 1_000,
        }, &cancellation).failure,
    );
    try std.testing.expectEqual(
        Failure.resource_limit,
        owner.complete(.{
            .messages = &.{.{ .role = .user, .text = "hello" }},
            .max_output_tokens = max_output_tokens + 1,
            .connect_timeout_ms = 1_000,
            .idle_timeout_ms = 1_000,
        }, &cancellation).failure,
    );
    for ([_]u32{ 0, types.max_connect_timeout_ms + 1 }) |connect_timeout_ms| try std.testing.expectEqual(
        Failure.invalid_request,
        owner.complete(.{
            .messages = &.{.{ .role = .user, .text = "hello" }},
            .max_output_tokens = 1,
            .connect_timeout_ms = connect_timeout_ms,
            .idle_timeout_ms = 1_000,
        }, &cancellation).failure,
    );
    try std.testing.expectEqual(@as(usize, 0), fake.perform_count);
}

/// One whole answer of each protocol. `stop` ends the event that says why the
/// model stopped; everything before it is an answer still being written.
const StreamedAnswer = struct {
    protocol: Protocol,
    base_url: []const u8,
    response: []const u8,
    stop: []const u8,
    usage: Usage,
    /// What must never follow the stop.
    more_text: []const u8,
    other_stop: []const u8,
};
const streamed_answers = [_]StreamedAnswer{
    .{
        .protocol = .anthropic_messages,
        .base_url = "https://api.anthropic.com/v1/messages",
        .response = codec.testStream(&.{
            "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":9,\"output_tokens\":1,\"cache_read_input_tokens\":4}}}",
            "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}",
            "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"hidden\"}}",
            "{\"type\":\"content_block_stop\",\"index\":0}",
            "{\"type\":\"ping\"}",
            "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
            "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"two \"}}",
            "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"parts\"}}",
            "{\"type\":\"content_block_stop\",\"index\":1}",
            "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":6}}",
            "{\"type\":\"message_stop\"}",
        }),
        .stop = "\"usage\":{\"output_tokens\":6}}",
        .usage = .{ .input_tokens = 9, .output_tokens = 6, .cache_read_input_tokens = 4 },
        .more_text = codec.testStream(&.{"{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"more\"}}"}),
        .other_stop = codec.testStream(&.{"{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}"}),
    },
    .{
        .protocol = .openai_chat_completions,
        .base_url = "https://api.openai.com/v1/chat/completions",
        .response = codec.testStream(&.{
            "{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\",\"reasoning_content\":\"hidden\"},\"finish_reason\":null}],\"usage\":null}",
            "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"two \"},\"finish_reason\":null}],\"usage\":null}",
            "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"parts\"},\"finish_reason\":null}],\"usage\":null}",
            "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":null}",
            "{\"choices\":[],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":6,\"prompt_tokens_details\":{\"cached_tokens\":4}}}",
            "[DONE]",
        }),
        .stop = "\"finish_reason\":\"stop\"}],\"usage\":null}",
        .usage = .{ .input_tokens = 9, .output_tokens = 6, .cache_read_input_tokens = 4 },
        .more_text = codec.testStream(&.{"{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"more\"}}]}"}),
        .other_stop = codec.testStream(&.{"{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}"}),
    },
    .{
        .protocol = .openai_responses,
        // A custom endpoint must not select or rewrite the protocol.
        .base_url = "https://example.test/custom-endpoint",
        .response = codec.testStream(&.{
            "{\"type\":\"response.created\",\"response\":{\"status\":\"in_progress\",\"output\":[],\"usage\":null}}",
            "{\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"two parts\"}",
            "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"two \"},{\"type\":\"output_text\",\"text\":\"parts\"}]}],\"usage\":{\"input_tokens\":9,\"output_tokens\":6,\"input_tokens_details\":{\"cached_tokens\":4}}}}",
        }),
        .stop = "\"cached_tokens\":4}}}}",
        .usage = .{ .input_tokens = 9, .output_tokens = 6, .cache_read_input_tokens = 4 },
        .more_text = codec.testStream(&.{"{\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"more\"}"}),
        .other_stop = codec.testStream(&.{"{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"output\":[]}}"}),
    },
    .{
        .protocol = .gemini_native,
        .base_url = "https://generativelanguage.googleapis.com",
        .response = codec.testStream(&.{
            "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hidden\",\"thought\":true},{\"text\":\"two \"}]},\"index\":0}],\"usageMetadata\":{\"promptTokenCount\":9,\"cachedContentTokenCount\":4,\"thoughtsTokenCount\":2}}",
            "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"parts\"}]},\"finishReason\":\"STOP\",\"index\":0}],\"usageMetadata\":{\"promptTokenCount\":9,\"candidatesTokenCount\":4,\"thoughtsTokenCount\":2}}",
        }),
        .stop = "\"candidatesTokenCount\":4,\"thoughtsTokenCount\":2}}",
        .usage = .{ .input_tokens = 9, .output_tokens = 6, .cache_read_input_tokens = 4 },
        .more_text = codec.testStream(&.{"{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"more\"}]}}]}"}),
        .other_stop = codec.testStream(&.{"{\"candidates\":[{\"finishReason\":\"MAX_TOKENS\"}]}"}),
    },
};

/// The request these tests complete, answered with `response`.
fn completeStreamed(answer: StreamedAnswer, response: []const u8) !CompleteOutcome {
    var fake = FakeTransport{ .response = response };
    const owner = try Completion.init(std.testing.allocator, fake.port(), .{
        .target = .{
            .provider_id = "fixture-provider",
            .protocol = answer.protocol,
            .base_url = answer.base_url,
            .model = "model",
        },
        .credential = "secret",
    });
    defer owner.deinit();
    var cancellation = owner.newCancellation();
    const outcome = owner.complete(.{
        .messages = &.{.{ .role = .user, .text = "hello" }},
        .max_output_tokens = 4096,
        .connect_timeout_ms = 1_000,
        .idle_timeout_ms = 1_000,
    }, &cancellation);
    try std.testing.expect(fake.saw_sensitive_header);
    try std.testing.expect(fake.request_streaming);
    try std.testing.expect(fake.request_uncompressed);
    try std.testing.expectEqual(answer.protocol == .openai_responses, fake.request_has_responses_input);
    try std.testing.expectEqual(@as(usize, 1), fake.perform_count);
    return outcome;
}

/// Only the reading of `response`, in memory of its own size.
fn readStreamed(protocol: Protocol, response: []const u8) codec.Error!types.Result {
    return switch (protocol) {
        .openai_responses => codec.testDecode(responses.decode, response),
        .openai_chat_completions => codec.testDecode(openai.decode, response),
        .anthropic_messages => codec.testDecode(anthropic.decode, response),
        .gemini_native => codec.testDecode(gemini.decode, response),
    };
}

fn expectMalformed(answer: StreamedAnswer, response: []const u8) !void {
    var result = readStreamed(answer.protocol, response) catch |failure| return std.testing.expectEqual(error.MalformedResponse, failure);
    result.deinit();
    return error.UnfinishedAnswerAccepted;
}

test "every protocol streams one answer: its text without the thinking, how it ended and its last usage" {
    for (streamed_answers) |answer| {
        var outcome = try completeStreamed(answer, answer.response);
        if (outcome != .result) return error.TestUnexpectedResult;
        defer outcome.result.deinit();
        try std.testing.expectEqualStrings("two parts", outcome.result.text);
        try std.testing.expectEqual(StopReason.end_turn, outcome.result.stop_reason);
        try std.testing.expectEqual(answer.usage, outcome.result.usage);
    }
}

test "an answer cut anywhere before its model said why it stopped is a failure, never a shorter answer" {
    for (streamed_answers) |answer| {
        const whole = std.mem.lastIndexOf(u8, answer.response, answer.stop).? + answer.stop.len;
        for (0..whole) |length| {
            try expectMalformed(answer, answer.response[0..length]);
        }
        // What only closes the stream may be missing.
        var result = try readStreamed(answer.protocol, answer.response[0..whole]);
        defer result.deinit();
        try std.testing.expectEqualStrings("two parts", result.text);
    }
}

test "after the stop, more text, another reason or an error fails the answer" {
    for (streamed_answers) |answer| {
        const ending = std.mem.lastIndexOf(u8, answer.response, answer.stop).? + answer.stop.len;
        for ([_][]const u8{ answer.more_text, answer.other_stop, "event: error\ndata:\n\n" }) |late| {
            const response = try std.mem.concat(std.testing.allocator, u8, &.{ answer.response[0..ending], "\n\n", late });
            defer std.testing.allocator.free(response);
            try expectMalformed(answer, response);
        }
    }
}

test "a provider that ignores streaming and answers with one JSON document fails" {
    for (streamed_answers, [_][]const u8{
        "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"whole\"}],\"stop_reason\":\"end_turn\"}",
        "{\"choices\":[{\"message\":{\"content\":\"whole\"},\"finish_reason\":\"stop\"}]}",
        "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"whole\"}]}]}",
        "[{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"whole\"}]},\"finishReason\":\"STOP\"}]}]",
    }) |answer, document| {
        try expectMalformed(answer, document);
    }
}

test "service instances share a protocol without sharing identity or sending it on the wire" {
    var identities = [_][18]u8{ "service-instance-a".*, "service-instance-b".* };
    for (&identities, [_][]const u8{ "service-instance-a", "service-instance-b" }) |*id, expected| {
        var fake = FakeTransport{
            .private_provider_id = expected,
            .response = codec.testStream(&.{"{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}],\"usage\":{}}}"}),
        };
        const owner = try Completion.init(std.testing.allocator, fake.port(), .{
            .target = .{
                .provider_id = id,
                .protocol = .openai_responses,
                .base_url = "https://example.test/v1/responses",
                .model = "model",
            },
            .credential = "secret",
        });
        defer owner.deinit();
        @memset(id, 'x');
        try std.testing.expectEqualStrings(expected, owner.provider_id);
        var cancellation = owner.newCancellation();
        var result = switch (owner.complete(.{
            .messages = &.{.{ .role = .user, .text = "hello" }},
            .max_output_tokens = 4096,
            .connect_timeout_ms = 1_000,
            .idle_timeout_ms = 1_000,
        }, &cancellation)) {
            .result => |value| value,
            .failure => return error.TestUnexpectedResult,
        };
        defer result.deinit();
        try std.testing.expectEqualStrings("ok", result.text);
        try std.testing.expectEqual(@as(usize, 1), fake.perform_count);
    }
}

test "cancellation and provider rejection are explicit outcomes" {
    var fake = FakeTransport{ .response = "{}", .status = 429 };
    const owner = try Completion.init(std.testing.allocator, fake.port(), .{
        .target = .{
            .provider_id = "fixture-provider",
            .protocol = .openai_responses,
            .base_url = "https://example.test/v1/responses",
            .model = "m",
        },
        .credential = "secret",
    });
    defer owner.deinit();
    var cancellation = owner.newCancellation();
    cancellation.request();
    try std.testing.expectEqual(
        Failure.cancelled,
        owner.complete(.{
            .messages = &.{.{ .role = .user, .text = "hi" }},
            .max_output_tokens = 4096,
            .connect_timeout_ms = 1_000,
            .idle_timeout_ms = 1_000,
        }, &cancellation).failure,
    );
    try std.testing.expectEqual(@as(usize, 0), fake.perform_count);

    var active = owner.newCancellation();
    const rejected = owner.complete(.{
        .messages = &.{.{ .role = .user, .text = "hi" }},
        .max_output_tokens = 4096,
        .connect_timeout_ms = 1_000,
        .idle_timeout_ms = 1_000,
    }, &active);
    try std.testing.expectEqual(@as(u16, 429), rejected.failure.provider_rejected.status);
}

test "transport resource failures preserve their typed Completion semantics" {
    var fake = FakeTransport{ .response = "{}" };
    const owner = try Completion.init(std.testing.allocator, fake.port(), .{
        .target = .{
            .provider_id = "fixture-provider",
            .protocol = .openai_responses,
            .base_url = "https://example.test/v1/responses",
            .model = "m",
        },
        .credential = "secret",
    });
    defer owner.deinit();
    var cancellation = owner.newCancellation();
    const cases = [_]struct {
        transport_error: transport.Error,
        expected: Failure,
    }{
        .{ .transport_error = error.Cancelled, .expected = .cancelled },
        .{ .transport_error = error.ResponseTooLarge, .expected = .resource_limit },
        .{ .transport_error = error.ResourceLimit, .expected = .resource_limit },
        .{ .transport_error = error.OutOfMemory, .expected = .out_of_memory },
        .{ .transport_error = error.Unexpected, .expected = .{ .transport_failed = .other } },
    };
    for (cases) |case| {
        fake.failure = case.transport_error;
        const outcome = owner.complete(.{
            .messages = &.{.{ .role = .user, .text = "hello" }},
            .max_output_tokens = 4096,
            .connect_timeout_ms = 1_000,
            .idle_timeout_ms = 1_000,
        }, &cancellation);
        try std.testing.expectEqualDeep(case.expected, outcome.failure);
    }
}

test "Completion clears its owned credential copy" {
    var storage: [8 * 1024]u8 = [_]u8{0xaa} ** (8 * 1024);
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var fake = FakeTransport{ .response = "{}" };
    const owner = try Completion.init(fixed.allocator(), fake.port(), .{
        .target = .{
            .provider_id = "fixture-provider",
            .protocol = .openai_responses,
            .base_url = "https://example.test/v1/responses",
            .model = "m",
        },
        .credential = "FIXTURE_SECRET",
    });
    try std.testing.expect(std.mem.indexOf(u8, &storage, "FIXTURE_SECRET") != null);
    owner.deinit();
    try std.testing.expectEqual(
        @as(?usize, null),
        std.mem.indexOf(u8, &storage, "FIXTURE_SECRET"),
    );
}

test "Completion public surface is fully analyzed" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Completion);
    std.testing.refAllDecls(auxiliary);
}

test "image requests encode the ordered parts in all four provider dialects" {
    const cfg = types.CodecConfig{ .credential = "fixture", .model = "m", .base_url = "https://example.test" };
    const request = Request{ .messages = &.{.{ .role = .user, .parts = &.{ .{ .text = "Read this" }, .{ .image = .{ .format = .jpeg, .bytes = "\xff\xd8\xff" } } } }}, .max_output_tokens = 1024, .connect_timeout_ms = 1_000, .idle_timeout_ms = 1_000 };
    inline for (.{ responses, openai, anthropic, gemini }, .{
        \\[{"type":"input_text","text":"Read this"},{"type":"input_image","image_url":"data:image/jpeg;base64,/9j/"}]
        ,
        \\[{"type":"text","text":"Read this"},{"type":"image_url","image_url":{"url":"data:image/jpeg;base64,/9j/"}}]
        ,
        \\[{"type":"text","text":"Read this"},{"type":"image","source":{"type":"base64","media_type":"image/jpeg","data":"/9j/"}}]
        ,
        \\[{"text":"Read this"},{"inlineData":{"mimeType":"image/jpeg","data":"/9j/"}}]
        ,
    }) |encoder, snapshot| {
        var encoded = try encoder.encode(std.testing.allocator, cfg, request);
        defer encoded.deinit();
        try std.testing.expect(std.mem.indexOf(u8, encoded.body, snapshot) != null);
    }
}

test "Completion omits reasoning control by default and encodes disabling per protocol" {
    const cfg = types.CodecConfig{ .credential = "fixture", .model = "m", .base_url = "https://example.test" };
    inline for (.{
        .{ responses, "{\"model\":\"m\",", "\"instructions\":\"s\",", "\"input\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_output_tokens\":8", ",\"reasoning\":{\"effort\":\"none\"}", ",\"stream\":true,\"store\":false}" },
        .{ openai, "{\"model\":\"m\",\"messages\":[", "{\"role\":\"system\",\"content\":\"s\"},", "{\"role\":\"user\",\"content\":\"hi\"}],\"max_completion_tokens\":8", ",\"reasoning_effort\":\"none\"", ",\"stream\":true,\"stream_options\":{\"include_usage\":true}}" },
        .{ anthropic, "{\"model\":\"m\",", "\"system\":\"s\",", "\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":8", ",\"thinking\":{\"type\":\"disabled\"}", ",\"stream\":true}" },
        .{ gemini, "{", "\"systemInstruction\":{\"parts\":[{\"text\":\"s\"}]},", "\"contents\":[{\"role\":\"user\",\"parts\":[{\"text\":\"hi\"}]}],\"generationConfig\":{\"maxOutputTokens\":8", ",\"thinkingConfig\":{\"thinkingBudget\":0}", "}}" },
    }) |fixture| {
        const encoder, const prefix, const system_field, const messages, const disabled_field, const suffix = fixture;
        inline for (.{ false, true }) |with_system| {
            const body = prefix ++ (if (with_system) system_field else "") ++ messages;
            var request: Request = .{ .system = if (with_system) "s" else "", .messages = &.{.{ .role = .user, .text = "hi" }}, .max_output_tokens = 8, .connect_timeout_ms = 1000, .idle_timeout_ms = 1000 };
            var original = try encoder.encode(std.testing.allocator, cfg, request);
            defer original.deinit();
            try std.testing.expectEqualStrings(body ++ suffix, original.body);

            request.disable_reasoning = true;
            var disabled = try encoder.encode(std.testing.allocator, cfg, request);
            defer disabled.deinit();
            try std.testing.expectEqualStrings(body ++ disabled_field ++ suffix, disabled.body);
        }
    }
}
