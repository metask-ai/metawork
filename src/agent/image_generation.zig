//! Bounded Images Generation codec and injected effects. No service discovery.
const std = @import("std");
const image_metadata = @import("metawork_image_metadata");
const http = @import("agent_http_transport");

pub const max_active_calls = 4;
// At most six JSON bytes per path byte, plus fixed fields and a usize decimal.
pub const min_result_bytes = Receipt.max_path_bytes * 6 + 128;
pub const ResultHeader = struct { allocation_len: usize };
pub const Limits = struct {
    prompt_bytes: usize = 16 * 1024,
    response_bytes: usize = 128 * 1024,
    image_bytes: usize = 64 * 1024,
    result_bytes: usize = min_result_bytes,
    memory_bytes: usize = 4 * 1024 * 1024,
    sends_per_run: usize = 4,
    timeout_ms: u32 = 10_000,

    pub fn validate(self: Limits) bool {
        return self.prompt_bytes > 0 and self.prompt_bytes <= production_limits.prompt_bytes and
            self.response_bytes > 0 and self.response_bytes <= production_limits.response_bytes and
            self.image_bytes > 0 and self.image_bytes <= production_limits.image_bytes and self.image_bytes <= self.response_bytes and
            self.result_bytes >= min_result_bytes and self.result_bytes <= 4096 and
            self.sends_per_run > 0 and self.sends_per_run <= production_limits.sends_per_run and
            self.timeout_ms > 0 and self.timeout_ms <= production_limits.timeout_ms and
            self.memory_bytes <= production_limits.memory_bytes and self.memory_bytes >= self.workingBytes();
    }

    pub fn workingBytes(self: Limits) usize {
        // Request, response/JSON scratch, image, and the result allocated before effects.
        return self.prompt_bytes * 7 + 8192 + self.response_bytes * 5 + self.image_bytes + self.result_bytes + @sizeOf(ResultHeader);
    }
};

pub const production_limits: Limits = .{
    .response_bytes = 16 * 1024 * 1024,
    .image_bytes = 10 * 1024 * 1024,
    .memory_bytes = 256 * 1024 * 1024,
    .timeout_ms = 180_000,
};

pub const Failure = enum {
    unavailable,
    invalid_arguments,
    capacity,
    cancelled,
    not_sent,
    outcome_unknown,
    provider_rejected,
    invalid_response,
    unsupported_output,
};

pub const Format = enum {
    png,
    jpeg,
    webp,
    pub fn mediaType(self: Format) []const u8 {
        return switch (self) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .webp => "image/webp",
        };
    }
    pub fn extension(self: Format) []const u8 {
        return switch (self) {
            .png => "png",
            .jpeg => "jpg",
            .webp => "webp",
        };
    }
};

pub const Receipt = struct {
    pub const max_path_bytes = 512;
    path: [max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    size_bytes: usize,
    format: Format,

    pub fn init(path: []const u8, size: usize, format: Format) error{InvalidPath}!Receipt {
        if (path.len == 0 or path.len > max_path_bytes or path[0] == '/' or
            std.mem.indexOfAny(u8, path, "\\:\x00\r\n") != null or !std.unicode.utf8ValidateSlice(path))
            return error.InvalidPath;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
                return error.InvalidPath;
        }
        var result: Receipt = .{ .size_bytes = size, .format = format };
        @memcpy(result.path[0..path.len], path);
        result.path_len = path.len;
        return result;
    }

    pub fn pathView(self: *const Receipt) []const u8 {
        return self.path[0..self.path_len];
    }
};

pub const Output = struct {
    context: *anyopaque,
    /// A receipt is a committed fact, even if cancellation raced with commit.
    commit_fn: *const fn (*anyopaque, []const u8, Format, *const http.Cancellation) OutputResult,
};

pub const OutputFailure = struct {
    pub const Code = enum { unavailable, cancelled, write_failed, cleanup_incomplete };
    code: Code,
    attempted_path: [Receipt.max_path_bytes]u8 = undefined,
    path_len: usize = 0,

    pub fn init(code: Code, path: []const u8) error{InvalidPath}!OutputFailure {
        const validated = try Receipt.init(path, 0, .png);
        return .{ .code = code, .attempted_path = validated.path, .path_len = validated.path_len };
    }

    pub fn pathView(self: *const OutputFailure) ?[]const u8 {
        return if (self.path_len == 0) null else self.attempted_path[0..self.path_len];
    }
};

pub const OutputResult = union(enum) { saved: Receipt, failed: OutputFailure };

/// The Host retains this independent reader through Run quiescence, just as
/// it retains the output context. A failed read must never use the initial key.
pub const CredentialReader = struct {
    context: *anyopaque,
    read_fn: *const fn (*anyopaque, []u8) ?usize,
};

pub const BindingInput = struct {
    endpoint: []const u8,
    /// Models execution source; isolates connection reuse only.
    source: []const u8,
    model: []const u8,
    credential: []const u8,
    credential_reader: ?CredentialReader = null,
    output: Output,
};

pub const OwnedBinding = struct {
    endpoint: []u8,
    source: []u8,
    model: []u8,
    credential: []u8,
    credential_reader: ?CredentialReader = null,
    output: Output,

    pub fn init(allocator: std.mem.Allocator, input: BindingInput) !OwnedBinding {
        try validateEndpoint(input.endpoint);
        return copy(allocator, input);
    }

    pub fn initForTesting(allocator: std.mem.Allocator, input: BindingInput) !OwnedBinding {
        try validateTestEndpoint(input.endpoint);
        return copy(allocator, input);
    }

    fn copy(allocator: std.mem.Allocator, input: BindingInput) !OwnedBinding {
        if (input.source.len == 0 or input.source.len > 256 or
            input.model.len == 0 or input.model.len > 256 or !std.unicode.utf8ValidateSlice(input.model))
            return error.InvalidBinding;
        // A reader is the authoritative source of the credential: `execute`
        // reads it live and never looks at these bytes when one is present. So
        // the bytes are optional exactly when a reader is, which is what lets a
        // caller that must not hold the secret -- one on the far side of a
        // process boundary -- bind without putting it on the wire. Supplied
        // bytes are validated exactly as before, and a binding with neither is
        // refused here rather than at request time.
        if (input.credential_reader == null and input.credential.len == 0)
            return error.InvalidBinding;
        if (input.credential.len > 4096 or
            (input.credential.len != 0 and
                std.mem.indexOfAny(u8, input.credential, "\r\n\x00") != null))
            return error.InvalidBinding;
        for (input.model) |byte| if (std.ascii.isControl(byte)) return error.InvalidBinding;
        const endpoint = try allocator.dupe(u8, input.endpoint);
        errdefer allocator.free(endpoint);
        const source = try allocator.dupe(u8, input.source);
        errdefer allocator.free(source);
        const model = try allocator.dupe(u8, input.model);
        errdefer allocator.free(model);
        const credential = try allocator.dupe(u8, input.credential);
        return .{ .endpoint = endpoint, .source = source, .model = model, .credential = credential, .credential_reader = input.credential_reader, .output = input.output };
    }

    pub fn clone(self: *const OwnedBinding, allocator: std.mem.Allocator) !OwnedBinding {
        return copy(allocator, .{
            .endpoint = self.endpoint,
            .source = self.source,
            .model = self.model,
            .credential = self.credential,
            .credential_reader = self.credential_reader,
            .output = self.output,
        });
    }

    pub fn deinit(self: *OwnedBinding, allocator: std.mem.Allocator) void {
        allocator.free(self.endpoint);
        allocator.free(self.source);
        allocator.free(self.model);
        std.crypto.secureZero(u8, self.credential);
        allocator.rawFree(self.credential, .of(u8), @returnAddress());
        self.* = undefined;
    }
};

pub fn validateEndpoint(value: []const u8) error{InvalidBinding}!void {
    if (value.len == 0 or value.len > 2048 or !std.unicode.utf8ValidateSlice(value)) return error.InvalidBinding;
    for (value) |byte| if (std.ascii.isControl(byte) or byte == ' ' or byte == '\\') return error.InvalidBinding;
    const uri = std.Uri.parse(value) catch return error.InvalidBinding;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.user != null or uri.password != null or
        uri.query != null or uri.fragment != null or uri.port == 0)
        return error.InvalidBinding;
    const host = uri.host orelse return error.InvalidBinding;
    const host_bytes = switch (host) {
        .raw, .percent_encoded => |bytes| bytes,
    };
    if (host_bytes.len == 0 or std.mem.indexOfScalar(u8, host_bytes, '%') != null) return error.InvalidBinding;
    const path = switch (uri.path) {
        .raw, .percent_encoded => |bytes| bytes,
    };
    if (path.len == 0 or path[0] != '/') return error.InvalidBinding;
}

pub fn validateTestEndpoint(value: []const u8) !void {
    // Only the isolated initializer consumes this target. Product init has no override.
    if (value.len > 512) return error.InvalidBinding;
    const prefix = "http://127.0.0.1:";
    const suffix = "/v1/images/generations";
    if (!std.mem.startsWith(u8, value, prefix) or !std.mem.endsWith(u8, value, suffix))
        return error.InvalidBinding;
    const port_text = value[prefix.len .. value.len - suffix.len];
    if (port_text.len == 0) return error.InvalidBinding;
    for (port_text) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidBinding;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidBinding;
    if (port == 0) return error.InvalidBinding;
}

pub const Budget = struct {
    limit: usize,
    used: std.atomic.Value(usize) = .init(0),

    pub fn acquire(self: *Budget, amount: usize) bool {
        var old = self.used.load(.acquire);
        while (old <= self.limit and amount <= self.limit - old) {
            old = self.used.cmpxchgWeak(old, old + amount, .acq_rel, .acquire) orelse return true;
        }
        return false;
    }

    pub fn release(self: *Budget, amount: usize) void {
        std.debug.assert(self.used.fetchSub(amount, .acq_rel) >= amount);
    }
};

pub const Call = struct {
    cancellation: http.Cancellation,
    finished: std.atomic.Value(bool) = .init(false),
    deadline_ns: i96,
    io: std.Io,
    sent: bool = false,
    /// What the provider answered, or where the request failed, for the
    /// failure's record. Never the URL or anything signed in it.
    http_status: ?u16 = null,
    transport_error: ?TransportError = null,

    pub fn watchdog(self: *Call) void {
        while (std.Io.Timestamp.now(self.io, .awake).nanoseconds < self.deadline_ns) {
            if (self.finished.load(.acquire) or self.cancellation.isRequested()) return;
            std.Io.Timeout.sleep(.{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }, self.io) catch break;
        }
        if (!self.finished.load(.acquire)) self.cancellation.request();
    }
};

pub const Outcome = union(enum) { saved: Receipt, failed: Failure, output_failure: OutputFailure };

/// Where a request that got no answer failed, as GenerateVideo names it.
pub const TransportError = enum { dns, connect, tls, write, read, other };

fn transportError(err: anyerror) TransportError {
    return switch (err) {
        error.DnsFailed => .dns,
        error.ConnectFailed => .connect,
        error.TlsFailed => .tls,
        error.WriteFailed => .write,
        error.ReadFailed => .read,
        else => .other,
    };
}

pub fn perform(allocator: std.mem.Allocator, network: http.Transport, binding: *const OwnedBinding, prompt: []const u8, limits: Limits, call: *Call) Outcome {
    if (call.cancellation.isRequested()) return .{ .failed = .cancelled };
    const request = std.json.Stringify.valueAlloc(allocator, .{
        .model = binding.model,
        .prompt = prompt,
        .n = @as(u8, 1),
        .response_format = "b64_json",
    }, .{}) catch return .{ .failed = .capacity };
    defer allocator.free(request);
    var current: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &current);
    const stored = if (binding.credential_reader) |reader| live: {
        const len = reader.read_fn(reader.context, &current) orelse return .{ .failed = .unavailable };
        if (len == 0 or len > current.len or std.mem.indexOfAny(u8, current[0..len], "\r\n\x00") != null) return .{ .failed = .unavailable };
        break :live current[0..len];
    } else if (binding.credential.len != 0)
        binding.credential
    else
        // Neither source cannot arrive through `init`, which refuses it.
        // Failing closed keeps that true for a binding built any other way,
        // rather than sending an empty bearer.
        return .{ .failed = .unavailable };
    const credential = std.mem.trim(u8, stored, " \t");
    if (credential.len == 0) return .{ .failed = .unavailable };
    const bearer = std.fmt.allocPrint(allocator, "Bearer {s}", .{credential}) catch return .{ .failed = .capacity };
    defer {
        std.crypto.secureZero(u8, bearer);
        allocator.rawFree(bearer, .of(u8), @returnAddress());
    }
    const buffer = allocator.alloc(u8, limits.response_bytes) catch return .{ .failed = .capacity };
    defer {
        std.crypto.secureZero(u8, buffer);
        allocator.free(buffer);
    }
    if (call.cancellation.isRequested()) return .{ .failed = .cancelled };
    const result = network.performWithEvidence(.{
        .url = binding.endpoint,
        .headers = &.{ .{ .name = "Content-Type", .value = "application/json" }, .{ .name = "Authorization", .value = bearer, .sensitive = true } },
        .body = request,
        // DNS, TCP and TLS share at most 15 s of the call budget.
        .connect_timeout_ms = @min(limits.timeout_ms, 15_000),
        .idle_timeout_ms = limits.timeout_ms,
        .source = binding.source,
    }, &call.cancellation, buffer);
    call.sent = result.evidence.send == .may_have_been_sent;
    const response = result.outcome catch |err| {
        if (err != error.Cancelled) call.transport_error = transportError(err);
        return .{ .failed = if (call.sent) .outcome_unknown else if (err == error.Cancelled) .cancelled else .not_sent };
    };
    call.http_status = response.status;
    if (call.cancellation.isRequested()) return .{ .failed = .outcome_unknown };
    if (response.status < 200 or response.status >= 300) return .{ .failed = .provider_rejected };
    const decoded = decode(allocator, response.body, limits) catch |err| return .{ .failed = if (call.cancellation.isRequested()) .outcome_unknown else switch (err) {
        error.UnsupportedOutput => .unsupported_output,
        else => .invalid_response,
    } };
    defer allocator.free(decoded.bytes);
    if (call.cancellation.isRequested()) return .{ .failed = .outcome_unknown };
    return switch (binding.output.commit_fn(binding.output.context, decoded.bytes, decoded.format, &call.cancellation)) {
        .saved => |receipt| .{ .saved = receipt },
        .failed => |failure| if (failure.code != .cleanup_incomplete and
            (failure.code == .cancelled or call.cancellation.isRequested()))
            .{ .failed = .outcome_unknown }
        else
            .{ .output_failure = failure },
    };
}

pub const Decoded = struct { bytes: []const u8, format: Format };

pub fn decode(allocator: std.mem.Allocator, body: []const u8, limits: Limits) !Decoded {
    if (body.len > limits.response_bytes) return error.InvalidResponse;
    const scratch = try allocator.alloc(u8, limits.response_bytes * 4);
    defer allocator.free(scratch);
    var arena = std.heap.FixedBufferAllocator.init(scratch);
    const Wire = struct { data: []const struct { b64_json: ?[]const u8 = null, url: ?[]const u8 = null } };
    const wire = try std.json.parseFromSliceLeaky(Wire, arena.allocator(), body, .{
        .ignore_unknown_fields = true,
        .duplicate_field_behavior = .@"error",
        .max_value_len = limits.response_bytes,
    });
    if (wire.data.len != 1) return error.InvalidResponse;
    const item = wire.data[0];
    if (item.url != null) return error.UnsupportedOutput;
    const encoded = item.b64_json orelse return error.InvalidResponse;
    const size = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
    if (size == 0 or size > limits.image_bytes) return error.InvalidResponse;
    const image = try allocator.alloc(u8, size);
    errdefer allocator.free(image);
    try std.base64.standard.Decoder.decode(image, encoded);
    return .{ .bytes = image, .format = try validateImage(image) };
}

pub fn validateImage(bytes: []const u8) !Format {
    const info = image_metadata.read(bytes) catch |err| return switch (err) {
        error.UnsupportedFormat => error.UnsupportedOutput,
        error.InvalidImage => error.InvalidResponse,
    };
    // Generated provider output keeps its existing strict envelope and limits.
    if (info.animated and info.format == .webp) return error.UnsupportedOutput;
    if (info.encoded_len != bytes.len or info.size.pixels() > 16_000_000) return error.InvalidResponse;
    return switch (info.format) {
        .png => .png,
        .jpeg => .jpeg,
        .webp => .webp,
    };
}

test "fixture targets cannot escape the loopback image endpoint" {
    try validateTestEndpoint("http://127.0.0.1:12345/v1/images/generations");
    for ([_][]const u8{ "https://www.metask-ai.com/v1/images/generations", "http://127.0.0.1:0/v1/images/generations", "http://127.0.0.1:10/elsewhere", "http://127.0.0.1:10@evil/v1/images/generations" }) |value|
        try std.testing.expectError(error.InvalidBinding, validateTestEndpoint(value));
}

test "image credential reader failure never sends the initial credential" {
    const Effects = struct {
        fn read(_: *anyopaque, _: []u8) ?usize {
            return null;
        }
        fn send(_: ?*anyopaque, _: http.HttpRequest, _: *const http.Cancellation, _: []u8) http.Error!http.Response {
            @panic("unavailable credential must not send HTTP");
        }
        fn commit(_: *anyopaque, _: []const u8, _: Format, _: *const http.Cancellation) OutputResult {
            @panic("unavailable credential must not produce a file");
        }
    };
    var context: u8 = 0;
    const network: http.Transport = .{ .context = &context, .perform_fn = Effects.send };
    var binding = try OwnedBinding.initForTesting(std.testing.allocator, .{
        .endpoint = "http://127.0.0.1:1234/v1/images/generations",
        .source = "fixture-source",
        .model = "fixture-image",
        .credential = "synthetic-initial-key",
        .credential_reader = .{ .context = &context, .read_fn = Effects.read },
        .output = .{ .context = &context, .commit_fn = Effects.commit },
    });
    defer binding.deinit(std.testing.allocator);
    var call: Call = .{ .cancellation = http.Cancellation.init(network), .deadline_ns = 0, .io = std.testing.io };
    const outcome = perform(std.testing.allocator, network, &binding, "draw", .{}, &call);
    try std.testing.expectEqual(Failure.unavailable, outcome.failed);
    try std.testing.expect(!call.sent);
}

test "production image limits bound every input and allow two maximum working reservations" {
    try std.testing.expect(production_limits.validate());
    try std.testing.expect((Limits{}).validate());
    inline for (.{ "prompt_bytes", "response_bytes", "image_bytes", "memory_bytes", "sends_per_run", "timeout_ms" }) |field| {
        var oversized = production_limits;
        @field(oversized, field) += 1;
        try std.testing.expect(!oversized.validate());
    }
    var budget: Budget = .{ .limit = production_limits.memory_bytes };
    const working = production_limits.workingBytes();
    try std.testing.expect(budget.acquire(working));
    try std.testing.expect(budget.acquire(working));
    try std.testing.expect(!budget.acquire(working));
    budget.release(working);
    try std.testing.expect(budget.acquire(working));
    budget.release(working);
    budget.release(working);
    try std.testing.expectEqual(@as(usize, 0), budget.used.load(.acquire));
}

test "production target structure and isolated fixture admission remain separate" {
    const Fixture = struct {
        fn output(_: *anyopaque, _: []const u8, _: Format, _: *const http.Cancellation) OutputResult {
            return .{ .failed = .{ .code = .write_failed } };
        }
    };
    var context: u8 = 0;
    var input: BindingInput = .{
        .endpoint = "https://images.example.test/v1/images/generations",
        .source = "fixture-source",
        .model = "fixture-model",
        .credential = "synthetic-secret",
        .output = .{ .context = &context, .commit_fn = Fixture.output },
    };
    var binding = try OwnedBinding.init(std.testing.allocator, input);
    defer binding.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(input.endpoint, binding.endpoint);
    try std.testing.expectError(error.InvalidBinding, OwnedBinding.initForTesting(std.testing.allocator, input));
    for ([_][]const u8{
        "http://127.0.0.1:1/v1/images/generations",
        "https://user:secret@images.example.test/v1/images/generations",
        "https://images.example.test/v1/images/generations?token=secret",
        "https://images.example.test/v1/images/generations#fragment",
        "https://images.example.test:0/v1/images/generations",
        "https://images.example.test",
        "https://images.example.test\\@other.test/v1/images/generations",
        "https://images%2eexample.test/v1/images/generations",
        "https://images.example.test/\r\n",
    }) |endpoint| try std.testing.expectError(error.InvalidBinding, validateEndpoint(endpoint));
    input.credential = "secret\r\nInjected: yes";
    try std.testing.expectError(error.InvalidBinding, OwnedBinding.init(std.testing.allocator, input));
    input.credential = "synthetic-secret";
    input.model = "model\n";
    try std.testing.expectError(error.InvalidBinding, OwnedBinding.init(std.testing.allocator, input));
}

test "production image codec delivers a PNG beyond fixture byte limits through a fake transport" {
    const allocator = std.testing.allocator;
    const small_png = @embedFile("testdata/generated.png");
    // A legal ancillary text chunk grows a real PNG without storing a large
    // binary fixture or relying on a native decoder. Pixel data stays intact.
    const text_len = 2 * 1024 * 1024;
    const offset = 33;
    const png = try allocator.alloc(u8, small_png.len + text_len + 12);
    defer allocator.free(png);
    @memcpy(png[0..offset], small_png[0..offset]);
    std.mem.writeInt(u32, png[offset..][0..4], text_len, .big);
    @memcpy(png[offset + 4 ..][0..4], "tEXt");
    @memset(png[offset + 8 ..][0..text_len], 'x');
    @memcpy(png[offset + 8 ..][0..8], "Fixture\x00");
    std.mem.writeInt(u32, png[offset + 8 + text_len ..][0..4], std.hash.Crc32.hash(png[offset + 4 ..][0 .. text_len + 4]), .big);
    @memcpy(png[offset + text_len + 12 ..], small_png[offset..]);
    _ = try validateImage(png);
    const encoded = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    defer allocator.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, png);
    const body = try std.json.Stringify.valueAlloc(allocator, .{ .data = .{.{ .b64_json = encoded }} }, .{});
    defer allocator.free(body);
    try std.testing.expect(body.len > 1024 * 1024);
    try std.testing.expectError(error.InvalidResponse, decode(allocator, body, .{}));
    const Fixture = struct {
        png: []const u8,
        body: []const u8,
        requests: usize = 0,
        writes: usize = 0,
        fn fetch(context: ?*anyopaque, request: http.HttpRequest, _: *const http.Cancellation, buffer: []u8) http.Error!http.Response {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.requests += 1;
            if (!std.mem.eql(u8, request.url, "https://images.example.test/v1/images/generations")) return error.Unexpected;
            var has_auth = false;
            for (request.headers) |header| if (std.ascii.eqlIgnoreCase(header.name, "Authorization")) {
                if (!header.sensitive or !std.mem.eql(u8, header.value, "Bearer synthetic-secret")) return error.Unexpected;
                has_auth = true;
            };
            if (!has_auth) return error.Unexpected;
            const parsed = std.json.parseFromSlice(struct { model: []const u8, prompt: []const u8, n: u8, response_format: []const u8 }, std.testing.allocator, request.body, .{}) catch return error.InvalidHttp;
            defer parsed.deinit();
            if (!std.mem.eql(u8, parsed.value.model, "fixture-model") or !std.mem.eql(u8, parsed.value.prompt, "a detailed scene") or
                parsed.value.n != 1 or !std.mem.eql(u8, parsed.value.response_format, "b64_json")) return error.Unexpected;
            if (buffer.len < self.body.len) return error.ResponseTooLarge;
            @memcpy(buffer[0..self.body.len], self.body);
            return .{ .status = 200, .body = buffer[0..self.body.len] };
        }
        fn output(context: *anyopaque, bytes: []const u8, format: Format, _: *const http.Cancellation) OutputResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.writes += 1;
            std.testing.expectEqualSlices(u8, self.png, bytes) catch return .{ .failed = .{ .code = .write_failed } };
            return .{ .saved = Receipt.init("generated-images/fixture.png", bytes.len, format) catch unreachable };
        }
    };
    var fixture: Fixture = .{ .png = png, .body = body };
    const transport: http.Transport = .{ .context = &fixture, .perform_fn = Fixture.fetch };
    var binding = try OwnedBinding.init(allocator, .{
        .endpoint = "https://images.example.test/v1/images/generations",
        .source = "fixture-source",
        .model = "fixture-model",
        .credential = "synthetic-secret",
        .output = .{ .context = &fixture, .commit_fn = Fixture.output },
    });
    defer binding.deinit(allocator);
    var call: Call = .{ .cancellation = http.Cancellation.init(transport), .deadline_ns = 0, .io = std.testing.io };
    const outcome = perform(allocator, transport, &binding, "a detailed scene", production_limits, &call);
    try std.testing.expectEqual(png.len, outcome.saved.size_bytes);
    try std.testing.expectEqualStrings("generated-images/fixture.png", outcome.saved.pathView());
    try std.testing.expectEqual(@as(usize, 1), fixture.requests);
    try std.testing.expectEqual(@as(usize, 1), fixture.writes);
    try std.testing.expect(call.sent);
}

test "image receipts cannot choose a different workspace" {
    for ([_][]const u8{ "../other.png", "/absolute.png", "C:\\image.png", "a//image.png", "./image.png" }) |path|
        try std.testing.expectError(error.InvalidPath, Receipt.init(path, 1, .png));
    _ = try Receipt.init("generated/images/a.png", 12, .png);
}

test "image response decoding preserves PNG bytes and rejects malformed or redirected output" {
    const allocator = std.testing.allocator;
    const png = @embedFile("testdata/generated.png");
    const encoded = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    defer allocator.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, png);
    const body = try std.json.Stringify.valueAlloc(allocator, .{ .data = .{.{ .b64_json = encoded }} }, .{});
    defer allocator.free(body);
    const decoded = try decode(allocator, body, .{});
    defer allocator.free(decoded.bytes);
    try std.testing.expectEqualSlices(u8, png, decoded.bytes);
    try std.testing.expectError(error.UnsupportedOutput, decode(allocator, "{\"data\":[{\"url\":\"https://other.test/image.png\"}]}", .{}));
    try std.testing.expectError(error.InvalidResponse, decode(allocator, "{\"data\":[]}", .{}));
    var broken = try allocator.dupe(u8, png);
    defer allocator.free(broken);
    broken[20] ^= 1;
    try std.testing.expectError(error.InvalidResponse, validateImage(broken));
    try std.testing.expectError(error.InvalidResponse, validateImage(png[0 .. png.len - 1]));
}

test "post-send cancellation reports unknown and preserves incomplete cleanup facts" {
    const Fixture = struct {
        const Phase = enum { before_send, response, decoded, output, cleanup };
        body: []const u8,
        phase: Phase,
        decode_token: ?*http.Cancellation = null,
        requests: usize = 0,
        writes: usize = 0,
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }
        fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            const bytes = std.testing.allocator.rawAlloc(len, alignment, ra);
            if (len == @embedFile("testdata/generated.png").len) if (self.decode_token) |token| {
                self.decode_token = null;
                token.request();
            };
            return bytes;
        }
        fn resize(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
            return std.testing.allocator.rawResize(bytes, alignment, len, ra);
        }
        fn remap(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
            return std.testing.allocator.rawRemap(bytes, alignment, len, ra);
        }
        fn free(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
            std.testing.allocator.rawFree(bytes, alignment, ra);
        }
        fn fetch(context: ?*anyopaque, _: http.HttpRequest, token: *const http.Cancellation, buffer: []u8) http.Error!http.Response {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.requests += 1;
            if (self.phase == .response) @constCast(token).request();
            if (self.phase == .decoded) self.decode_token = @constCast(token);
            @memcpy(buffer[0..self.body.len], self.body);
            return .{ .status = 200, .body = buffer[0..self.body.len] };
        }
        fn output(context: *anyopaque, _: []const u8, _: Format, token: *const http.Cancellation) OutputResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.writes += 1;
            @constCast(token).request();
            if (self.phase == .cleanup) return .{ .failed = OutputFailure.init(.cleanup_incomplete, "generated-images/attempted.png") catch unreachable };
            return .{ .failed = .{ .code = .cancelled } };
        }
    };
    const png = @embedFile("testdata/generated.png");
    var encoded: [std.base64.standard.Encoder.calcSize(png.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded, png);
    const body = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .data = .{.{ .b64_json = &encoded }} }, .{});
    defer std.testing.allocator.free(body);
    for (std.enums.values(Fixture.Phase)) |phase| {
        var fixture: Fixture = .{ .phase = phase, .body = body };
        const transport: http.Transport = .{ .context = &fixture, .perform_fn = Fixture.fetch };
        var binding = try OwnedBinding.initForTesting(std.testing.allocator, .{ .endpoint = "http://127.0.0.1:1/v1/images/generations", .source = "fixture-source", .model = "fixture-image", .credential = "synthetic-image-key", .output = .{ .context = &fixture, .commit_fn = Fixture.output } });
        defer binding.deinit(std.testing.allocator);
        var call: Call = .{ .cancellation = http.Cancellation.init(transport), .deadline_ns = 0, .io = std.testing.io };
        if (phase == .before_send) call.cancellation.request();
        const outcome = perform(fixture.allocator(), transport, &binding, "red pixel", .{}, &call);
        if (phase == .cleanup) {
            try std.testing.expectEqual(OutputFailure.Code.cleanup_incomplete, outcome.output_failure.code);
            try std.testing.expectEqualStrings("generated-images/attempted.png", outcome.output_failure.pathView().?);
        } else try std.testing.expectEqual(if (phase == .before_send) Failure.cancelled else Failure.outcome_unknown, outcome.failed);
        try std.testing.expectEqual(@as(usize, if (phase == .before_send) 0 else 1), fixture.requests);
        try std.testing.expectEqual(@as(usize, if (phase == .output or phase == .cleanup) 1 else 0), fixture.writes);
    }
}

// These encoded 3x2 fixtures cover baseline/progressive JPEG and lossy,
// lossless, and extended-alpha WebP; no runtime codec dependency is required.
test "image formats preserve encoded bytes without trusting provider MIME" {
    const allocator = std.testing.allocator;
    inline for (.{
        .{ Format.png, @embedFile("testdata/generated.png") },
        .{ Format.jpeg, @embedFile("testdata/generated.jpg") },
        .{ Format.jpeg, @embedFile("testdata/generated-progressive.jpg") },
        .{ Format.webp, @embedFile("testdata/generated.webp") },
        .{ Format.webp, @embedFile("testdata/generated-lossless.webp") },
        .{ Format.webp, @embedFile("testdata/generated-alpha.webp") },
    }) |entry| {
        try std.testing.expectEqual(entry[0], try validateImage(entry[1]));
        const with_tail = try std.mem.concat(allocator, u8, &.{ entry[1], "appended-file-data" });
        defer allocator.free(with_tail);
        const facts = try image_metadata.read(with_tail);
        try std.testing.expectEqual(entry[1].len, facts.encoded_len);
        try std.testing.expectEqual(@as(usize, 18), with_tail.len - facts.encoded_len);
        // Preview can admit this complete container, but generated output keeps
        // the existing exact-envelope policy.
        try std.testing.expectError(error.InvalidResponse, validateImage(with_tail));
        const encoded = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(entry[1].len));
        defer allocator.free(encoded);
        _ = std.base64.standard.Encoder.encode(encoded, entry[1]);
        const body = try std.json.Stringify.valueAlloc(allocator, .{ .data = .{.{ .b64_json = encoded, .mime_type = "image/gif" }} }, .{});
        defer allocator.free(body);
        const result = try decode(allocator, body, .{});
        defer allocator.free(result.bytes);
        try std.testing.expectEqual(entry[0], result.format);
        try std.testing.expectEqualSlices(u8, entry[1], result.bytes);
        for (0..entry[1].len) |length| {
            if (validateImage(entry[1][0..length])) |_| return error.TruncatedImageAccepted else |_| {}
        }
    }
    try std.testing.expectError(error.UnsupportedOutput, validateImage("GIF89a"));
    var jpeg = @embedFile("testdata/generated.jpg").*;
    const sof = std.mem.indexOf(u8, &jpeg, "\xff\xc0").?;
    @memset(jpeg[sof + 5 .. sof + 9], 0xff);
    try std.testing.expectError(error.InvalidResponse, validateImage(&jpeg));
    var webp = @embedFile("testdata/generated.webp").*;
    std.mem.writeInt(u32, webp[4..8], 0, .little);
    try std.testing.expectError(error.InvalidResponse, validateImage(&webp));
    var animated = @embedFile("testdata/generated-alpha.webp").*;
    animated[20] |= 2;
    try std.testing.expectError(error.UnsupportedOutput, validateImage(&animated));
}

test "PNG animation is a fact without changing generated PNG acceptance" {
    const png = @embedFile("testdata/generated.png");
    var apng: [png.len + 20]u8 = undefined;
    @memcpy(apng[0..33], png[0..33]);
    std.mem.writeInt(u32, apng[33..37], 8, .big);
    @memcpy(apng[37..41], "acTL");
    std.mem.writeInt(u32, apng[41..45], 1, .big);
    std.mem.writeInt(u32, apng[45..49], 0, .big);
    std.mem.writeInt(u32, apng[49..53], std.hash.Crc32.hash(apng[37..49]), .big);
    @memcpy(apng[53..], png[33..]);
    try std.testing.expect((try image_metadata.read(&apng)).animated);
    try std.testing.expectEqual(Format.png, try validateImage(&apng));
    apng[41] ^= 1;
    try std.testing.expectError(error.InvalidImage, image_metadata.read(&apng));
}
