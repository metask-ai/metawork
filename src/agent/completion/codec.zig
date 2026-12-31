const std = @import("std");
const sse = @import("metawork_http_sse");
const transport = @import("agent_http_transport");
const types = @import("types.zig");

pub const Error = error{
    OutOfMemory,
    ResourceLimit,
    MalformedResponse,
    UnsupportedResponse,
};

const Dialect = enum { responses, chat, anthropic, gemini };

pub fn Content(comptime dialect: Dialect) type {
    return struct {
        text: []const u8 = "",
        parts: []const types.Part = &.{},

        pub fn jsonStringify(self: @This(), json: *std.json.Stringify) std.json.Stringify.Error!void {
            if (self.parts.len == 0 and dialect != .gemini) return json.write(self.text);
            try json.beginArray();
            if (self.parts.len == 0) try json.write(.{ .text = self.text });
            for (self.parts) |part| switch (part) {
                .text => |s| switch (dialect) {
                    .responses => try json.write(.{ .type = "input_text", .text = s }),
                    .chat, .anthropic => try json.write(.{ .type = "text", .text = s }),
                    .gemini => try json.write(.{ .text = s }),
                },
                .image => |img| {
                    const data = ImageData{ .image = img, .as_url = dialect == .chat or dialect == .responses };
                    switch (dialect) {
                        .responses => try json.write(.{ .type = "input_image", .image_url = data }),
                        .chat => try json.write(.{ .type = "image_url", .image_url = .{ .url = data } }),
                        .anthropic => try json.write(.{ .type = "image", .source = .{ .type = "base64", .media_type = img.mime(), .data = data } }),
                        .gemini => try json.write(.{ .inlineData = .{ .mimeType = img.mime(), .data = data } }),
                    }
                },
            };
            try json.endArray();
        }
    };
}

const ImageData = struct {
    image: types.Image,
    as_url: bool,

    pub fn jsonStringify(self: ImageData, json: *std.json.Stringify) std.json.Stringify.Error!void {
        try json.beginWriteRaw();
        try json.writer.writeByte('"');
        if (self.as_url) try json.writer.print("data:{s};base64,", .{self.image.mime()});
        try std.base64.standard.Encoder.encodeWriter(json.writer, self.image.bytes);
        try json.writer.writeByte('"');
        json.endWriteRaw();
    }
};

pub const max_headers: usize = 6;

pub const EncodedRequest = struct {
    allocator: std.mem.Allocator,
    url: []u8,
    body: []u8,
    headers: [max_headers]transport.Header = undefined,
    owned_header_values: [max_headers][]u8 = undefined,
    header_count: usize = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        url: []const u8,
        body: []u8,
    ) Error!EncodedRequest {
        errdefer allocator.free(body);
        if (body.len > types.max_request_bytes) return error.ResourceLimit;
        return .{
            .allocator = allocator,
            .url = try allocator.dupe(u8, url),
            .body = body,
        };
    }

    pub fn addHeader(
        self: *EncodedRequest,
        name: []const u8,
        value: []const u8,
        sensitive: bool,
    ) Error!void {
        if (self.header_count == max_headers) return error.ResourceLimit;
        const owned = try self.allocator.dupe(u8, value);
        self.owned_header_values[self.header_count] = owned;
        self.headers[self.header_count] = .{
            .name = name,
            .value = owned,
            .sensitive = sensitive,
        };
        self.header_count += 1;
    }

    pub fn view(self: *const EncodedRequest, source: []const u8, connect_timeout_ms: u32, idle_timeout_ms: u32) transport.HttpRequest {
        return .{
            .url = self.url,
            .headers = self.headers[0..self.header_count],
            .body = self.body,
            .connect_timeout_ms = connect_timeout_ms,
            .idle_timeout_ms = idle_timeout_ms,
            .source = source,
            // Compression may hold small events back, and a model that is
            // writing would look like a silent connection.
            .require_identity_encoding = true,
        };
    }

    pub fn deinit(self: *EncodedRequest) void {
        for (0..self.header_count) |index| {
            const value = self.owned_header_values[index];
            if (self.headers[index].sensitive)
                std.crypto.secureZero(u8, value);
            self.allocator.free(value);
        }
        self.allocator.free(self.url);
        self.allocator.free(self.body);
        self.* = undefined;
    }
};

/// The events of a streamed response that was received whole, in order, each
/// as its JSON object. What says the answer ended is each protocol's own; an
/// error the provider reports in the stream fails the answer wherever it is.
pub const Events = struct {
    /// Holds one event's JSON at a time, so an answer of many small events
    /// takes no more than its largest one.
    scratch: std.heap.ArenaAllocator,
    decoder: sse.Decoder,
    event_type: [32]u8,
    body: []const u8,
    position: usize,

    /// Fed after the body: a last event the provider did not close with a
    /// blank line still counts. A half-received one is not JSON and fails.
    const closing = "\n\n";

    /// `storage` holds one event's data and is at least as long as `body`. It
    /// may be the memory `body` was received into: data is written behind the
    /// byte being read. `self` stays in place until `deinit`.
    pub fn init(self: *Events, allocator: std.mem.Allocator, body: []const u8, storage: []u8) void {
        std.debug.assert(storage.len >= body.len);
        self.* = .{
            .scratch = .init(allocator),
            .decoder = undefined,
            .event_type = undefined,
            .body = body,
            .position = 0,
        };
        self.decoder = .init(.{ .data = storage, .event_type = &self.event_type });
    }

    pub fn deinit(self: *Events) void {
        self.scratch.deinit();
        self.* = undefined;
    }

    /// Valid until the next call. Null once the stream is over: at `[DONE]`,
    /// or with the body.
    pub fn next(self: *Events) Error!?std.json.ObjectMap {
        while (self.position < self.body.len + closing.len) {
            const byte = if (self.position < self.body.len) self.body[self.position] else closing[self.position - self.body.len];
            self.position += 1;
            const event = switch (self.decoder.feed(byte)) {
                .event => |event| event,
                .overflow => return error.ResourceLimit,
                .pending, .skipped, .last_event_id, .retry => continue,
            };
            if (event.event_type) |name| if (std.mem.eql(u8, name, "error")) return error.MalformedResponse;
            const data = std.mem.trim(u8, event.data, " \t\r\n");
            if (data.len == 0) continue;
            if (std.mem.eql(u8, data, "[DONE]")) {
                self.position = self.body.len + closing.len;
                return null;
            }
            _ = self.scratch.reset(.retain_capacity);
            const fields = try object(std.json.parseFromSliceLeaky(std.json.Value, self.scratch.allocator(), data, .{}) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.MalformedResponse,
            });
            if (fields.get("error")) |value| if (value != .null) return error.MalformedResponse;
            if (fields.get("type")) |value| if (value == .string and std.mem.eql(u8, value.string, "error")) return error.MalformedResponse;
            return fields;
        }
        return null;
    }
};

/// What the events of one answer add up to. Only an answer whose model said
/// why it stopped is whole; once it has, neither the text nor the reason may
/// change.
pub const Answer = struct {
    text: std.ArrayList(u8) = .empty,
    usage: types.Usage = .{},
    stop_reason: ?types.StopReason = null,

    pub fn deinit(self: *Answer, allocator: std.mem.Allocator) void {
        self.text.deinit(allocator);
        self.* = undefined;
    }

    pub fn append(self: *Answer, allocator: std.mem.Allocator, text: []const u8) Error!void {
        if (text.len == 0) return;
        if (self.stop_reason != null) return error.MalformedResponse;
        try appendText(allocator, &self.text, text);
    }

    pub fn stop(self: *Answer, reason: types.StopReason) Error!void {
        if (self.stop_reason) |earlier| if (earlier != reason) return error.MalformedResponse;
        self.stop_reason = reason;
    }

    pub fn finish(self: *Answer, allocator: std.mem.Allocator) Error!types.Result {
        const reason = self.stop_reason orelse return error.MalformedResponse;
        return finishResult(allocator, &self.text, self.usage, reason);
    }
};

pub fn object(value: std.json.Value) Error!std.json.ObjectMap {
    return switch (value) {
        .object => |result| result,
        else => error.MalformedResponse,
    };
}

pub fn array(value: std.json.Value) Error!std.json.Array {
    return switch (value) {
        .array => |result| result,
        else => error.MalformedResponse,
    };
}

pub fn string(value: std.json.Value) Error![]const u8 {
    return switch (value) {
        .string => |result| result,
        else => error.MalformedResponse,
    };
}

pub fn optionalString(value: std.json.Value) Error!?[]const u8 {
    return switch (value) {
        .null => null,
        .string => |result| result,
        else => error.MalformedResponse,
    };
}

pub fn boolean(value: std.json.Value) Error!bool {
    return switch (value) {
        .bool => |result| result,
        else => error.MalformedResponse,
    };
}

pub fn unsigned(value: std.json.Value) Error!u64 {
    return switch (value) {
        .integer => |result| if (result < 0)
            error.MalformedResponse
        else
            @intCast(result),
        else => error.MalformedResponse,
    };
}

/// The object's `name`, or null when it is missing or null.
pub fn present(fields: std.json.ObjectMap, name: []const u8) ?std.json.Value {
    const value = fields.get(name) orelse return null;
    return if (value == .null) null else value;
}

/// The one candidate a request without `n` is answered with, or null when the
/// event carries none, such as one that only reports usage.
pub fn onlyChoice(fields: std.json.ObjectMap, name: []const u8) Error!?std.json.ObjectMap {
    const choices = try array(present(fields, name) orelse return null);
    if (choices.items.len == 0) return null;
    if (choices.items.len != 1) return error.UnsupportedResponse;
    const choice = try object(choices.items[0]);
    if (present(choice, "index")) |index| if (try unsigned(index) != 0) return error.UnsupportedResponse;
    return choice;
}

/// Usage counts are totals, reported once or several times: the latest report
/// of each stands, and one that leaves a count out leaves it as it was.
pub fn updateCount(count: *u64, usage: std.json.ObjectMap, name: []const u8) Error!void {
    count.* = try unsigned(present(usage, name) orelse return);
}

pub fn appendText(
    allocator: std.mem.Allocator,
    output: *std.ArrayList(u8),
    text: []const u8,
) Error!void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.MalformedResponse;
    const next_len = std.math.add(usize, output.items.len, text.len) catch
        return error.ResourceLimit;
    if (next_len > types.max_result_bytes) return error.ResourceLimit;
    output.appendSlice(allocator, text) catch return error.OutOfMemory;
}

pub fn finishResult(
    allocator: std.mem.Allocator,
    output: *std.ArrayList(u8),
    usage: types.Usage,
    stop_reason: types.StopReason,
) Error!types.Result {
    // Reasoning can exhaust the generation budget before any final text. Keep
    // that valid terminal fact for consumers to reject as incomplete; it is
    // different from an empty response claiming successful completion.
    if (output.items.len == 0 and stop_reason != .max_tokens) return error.MalformedResponse;
    return .{
        .allocator = allocator,
        .text = output.toOwnedSlice(allocator) catch return error.OutOfMemory,
        .usage = usage,
        .stop_reason = stop_reason,
    };
}

test "Encoded request owns and marks sensitive headers" {
    var encoded = try EncodedRequest.init(
        std.testing.allocator,
        "https://example.test",
        try std.testing.allocator.dupe(u8, "{}"),
    );
    defer encoded.deinit();
    try encoded.addHeader("authorization", "Bearer secret", true);
    try std.testing.expect(encoded.view("fixture-source", 1, 1).headers[0].sensitive);
    try std.testing.expectEqualStrings("Bearer secret", encoded.view("fixture-source", 1, 1).headers[0].value);
}

/// A streamed response of these events, for the codecs' tests.
pub fn testStream(comptime events: []const []const u8) []const u8 {
    return comptime stream: {
        var body: []const u8 = "";
        for (events) |event| body = body ++ "data: " ++ event ++ "\n\n";
        break :stream body;
    };
}

/// Decodes as Completion does, in the memory the body was received into.
pub fn testDecode(comptime decode: anytype, body: []const u8) Error!types.Result {
    const buffer = try std.testing.allocator.dupe(u8, body);
    defer std.testing.allocator.free(buffer);
    return decode(std.testing.allocator, buffer, buffer);
}

test "events are read past comments, empty data and a missing last blank line, and end at [DONE]" {
    var storage: [256]u8 = undefined;
    for ([_][]const u8{
        ": ping\n\ndata:\n\nevent: ping\ndata: {\"n\":1}\n\ndata: {\"n\":2}",
        "data: {\"n\":1}\r\n\r\ndata: {\ndata: \"n\":2}\n\ndata: [DONE]\n\ndata: {\"n\":3}\n\n",
    }) |body| {
        var events: Events = undefined;
        events.init(std.testing.allocator, body, &storage);
        defer events.deinit();
        for ([_]i64{ 1, 2 }) |n| try std.testing.expectEqual(n, (try events.next()).?.get("n").?.integer);
        try std.testing.expectEqual(null, try events.next());
        try std.testing.expectEqual(null, try events.next());
    }
}

test "an error event, an event that is not an object and half an event all fail" {
    var storage: [256]u8 = undefined;
    for ([_][]const u8{
        "event: error\ndata:\n\n",
        "data: {\"type\":\"error\"}\n\n",
        "data: {\"error\":{\"message\":\"overloaded\"}}\n\n",
        "data: 1\n\n",
        "data: {\"n\":",
    }) |body| {
        var events: Events = undefined;
        events.init(std.testing.allocator, body, &storage);
        defer events.deinit();
        try std.testing.expectError(error.MalformedResponse, events.next());
    }
}
