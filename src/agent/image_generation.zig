//! Bounded Images Generation codec and injected effects. No service discovery.
const std = @import("std");
const image_metadata = @import("metawork_image_metadata");
const http = @import("agent_http_transport");

/// A picture's width and height in pixels.
pub const Size = [2]u32;
pub const max_model_bytes = 256;

/// The most pictures one request carries for the model to edit or follow,
/// and what each may hold.
pub const max_input_images = 3;
pub const max_input_image_bytes: usize = 4 * 1024 * 1024;

/// A picture a request carries, in the prompt's order.
pub const InputImage = struct {
    format: Format,
    bytes: []const u8,

    /// As a `data:` address, the only kind the gateway takes.
    pub fn jsonStringify(self: InputImage, json: *std.json.Stringify) std.json.Stringify.Error!void {
        try json.beginWriteRaw();
        try json.writer.print("\"data:{s};base64,", .{self.format.mediaType()});
        try std.base64.standard.Encoder.encodeWriter(json.writer, self.bytes);
        try json.writer.writeByte('"');
        json.endWriteRaw();
    }
};

// At most six JSON bytes per path byte and two per byte of the model, which
// holds no control character, plus fixed fields and their decimals.
pub const min_result_bytes = Receipt.max_path_bytes * 6 + max_model_bytes * 2 + 192;
pub const ResultHeader = struct { allocation_len: usize };
pub const Limits = struct {
    prompt_bytes: usize = 16 * 1024,
    response_bytes: usize = 128 * 1024,
    image_bytes: usize = 64 * 1024,
    result_bytes: usize = min_result_bytes,
    memory_bytes: usize = 4 * 1024 * 1024,
    /// From when the call has its memory, not while it waits for it.
    timeout_ms: u32 = 10_000,
    /// The least time a picture's download is given, from the answer that
    /// named its address: a slow generation, already charged, leaves it this
    /// much however little of `timeout_ms` remains.
    download_ms: u32 = 5_000,
    /// The first wait before sending again after the gateway refused a
    /// request for concurrency, and before downloading again; the waits
    /// double up to ten times this.
    retry_delay_ms: u32 = 1_000,

    pub fn validate(self: Limits) bool {
        return self.prompt_bytes > 0 and self.prompt_bytes <= production_limits.prompt_bytes and
            self.response_bytes > 0 and self.response_bytes <= production_limits.response_bytes and
            self.image_bytes > 0 and self.image_bytes <= production_limits.image_bytes and self.image_bytes <= self.response_bytes and
            self.result_bytes >= min_result_bytes and self.result_bytes <= 4096 and
            self.timeout_ms > 0 and self.timeout_ms <= production_limits.timeout_ms and
            self.download_ms > 0 and self.download_ms <= production_limits.download_ms and
            self.retry_delay_ms > 0 and self.retry_delay_ms <= production_limits.retry_delay_ms and
            self.memory_bytes <= production_limits.memory_bytes and self.memory_bytes >= self.workingBytes();
    }

    pub fn workingBytes(self: Limits) usize {
        // Request, response, image, and the result allocated before effects.
        // An inline picture is decoded in place, with no scratch beside it; a
        // downloaded one replaces the response that named it.
        return self.prompt_bytes * 7 + 8192 + self.response_bytes + self.image_bytes + self.result_bytes + @sizeOf(ResultHeader);
    }

    /// What a call sending `count` pictures holds besides: each picture, and
    /// its base64 in the request and in the two copies of the request the
    /// execution link makes.
    pub fn inputBytes(count: usize) usize {
        return count * (max_input_image_bytes + 3 * std.base64.standard.Encoder.calcSize(max_input_image_bytes));
    }

    pub fn retryDelayNs(self: Limits, refusals: u32) i96 {
        return concurrencyRetryDelayNs(self.retry_delay_ms, refusals);
    }
};

/// The wait before sending again after `refusals` concurrency refusals:
/// 1, 2, 4 and 8 times the first delay, then ten times it each.
pub fn concurrencyRetryDelayNs(first_ms: u32, refusals: u32) i96 {
    const factor: u32 = @min(10, @as(u32, 1) << @intCast(@min(refusals, 4)));
    return @as(i96, first_ms) * factor * std.time.ns_per_ms;
}

pub const production_limits: Limits = .{
    .response_bytes = 16 * 1024 * 1024,
    .image_bytes = 10 * 1024 * 1024,
    .memory_bytes = 256 * 1024 * 1024,
    .timeout_ms = 180_000,
    .download_ms = 60_000,
};

comptime {
    // Two calls with every picture they may carry run side by side.
    std.debug.assert(2 * (production_limits.workingBytes() + Limits.inputBytes(max_input_images)) <= production_limits.memory_bytes);
}

/// The longest address a generated file is downloaded from. Signed ones carry
/// a token and run to a few hundred bytes, rarely past 2 KiB.
pub const max_image_url_bytes = 4096;
/// Downloads after the first of a picture already generated.
pub const max_download_retries = 3;
/// A download with no byte arriving for this long is broken off.
pub const download_stall_ms: u32 = 15_000;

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
    /// The picture was generated, and may be charged, but not downloaded.
    download_failed,
};

/// How an answer carried its picture, for the call's record. It never holds
/// the address.
pub const AnsweredWith = enum {
    b64_json,
    data_url,
    https_url,
    /// Refused: plain HTTP.
    http_url,
    /// Refused: any other address, or one that is malformed or too long.
    refused_url,
};

/// Why a generation failed, beside its status, when the model and the user
/// can act on it. Every other failure names none.
pub const Reason = enum {
    insufficient_balance,
    quota_exhausted,
    content_rejected,
    /// The call ran out of time, or it is unknown what became of a request
    /// already sent. Never for a call the Run stopped.
    timeout,
    /// GenerateVideo or GenerateAudio did not submit: an earlier call of that
    /// tool in the Run submitted a job whose outcome is unknown, which may
    /// still be charged.
    previous_outcome_unknown,
    /// The model cannot make a video of the length the call names. Nothing
    /// was sent.
    duration_unsupported,
    /// The picture the call names is none the Run may send, or is no still
    /// PNG, JPEG or WebP, or its file is too large. Nothing was sent.
    path_denied,
    unsupported_format,
    size_limit,
    /// The picture is a file of a Workspace that may hold the sessions shared
    /// with MetaCodes, and the Host does not know where those are. Nothing was
    /// sent.
    shared_sessions_unlocated,
    /// The gateway's model takes no pictures.
    images_unsupported,

    /// What the model is told to do where the name alone would not say it.
    pub fn hint(self: Reason) ?[]const u8 {
        return switch (self) {
            .shared_sessions_unlocated => "MetaWork could not find out where the conversations shared with MetaCodes are kept, and this workspace may contain them, so no image file of this workspace is sent. Nothing was sent or charged. An image the user attaches to a message can be used.",
            else => null,
        };
    }
};

/// The gateway's error codes this codec acts on, from the error body
/// `{"error":{"type":…,"code":…,"message":…}}`.
const GatewayCode = enum {
    /// 429: the key's concurrent requests are at their limit. The gateway
    /// refused the request before any provider saw it.
    concurrency_limited,
    /// 402: the account's balance and plans are spent.
    insufficient_balance,
    /// 402: the key's own quota is spent.
    key_quota_exhausted,
    /// 400: the provider's content moderation refused the prompt or the
    /// picture; Metask's data plane answers every such refusal with it.
    content_policy_violation,
    /// 400: the model does not take what the request carries.
    unsupported_content,
};

/// Error bodies are short; anything longer is not the gateway's.
const max_error_body_bytes = 16 * 1024;

fn gatewayCode(body: []const u8) ?GatewayCode {
    if (body.len > max_error_body_bytes) return null;
    var storage: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const Body = struct { @"error": struct { code: ?[]const u8 = null } };
    const parsed = std.json.parseFromSliceLeaky(Body, fixed.allocator(), body, .{ .ignore_unknown_fields = true }) catch return null;
    return std.meta.stringToEnum(GatewayCode, parsed.@"error".code orelse return null);
}

/// What a refusal says the user can act on: the balance or the key's quota
/// is spent, or moderation refused the content.
pub fn rejectionReason(status: u16, body: []const u8) ?Reason {
    const code = gatewayCode(body) orelse return null;
    return switch (status) {
        402 => switch (code) {
            .insufficient_balance => .insufficient_balance,
            .key_quota_exhausted => .quota_exhausted,
            else => null,
        },
        400 => if (code == .content_policy_violation) .content_rejected else null,
        else => null,
    };
}

/// The gateway refused the request for concurrency before any provider saw
/// it: nothing was generated or charged, and it may be sent again.
pub fn concurrencyLimited(status: u16, body: []const u8) bool {
    return status == 429 and gatewayCode(body) == .concurrency_limited;
}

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
            input.model.len == 0 or input.model.len > max_model_bytes or !std.unicode.utf8ValidateSlice(input.model))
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
    const uri = try parseHttps(value, 2048);
    if (uri.query != null or uri.fragment != null) return error.InvalidBinding;
}

/// Whether a generated file may be downloaded from `value`, which the gateway
/// names and someone else may serve: a bounded HTTPS address.
pub fn validateFileUrl(value: []const u8) error{InvalidBinding}!void {
    _ = try parseHttps(value, max_image_url_bytes);
}

/// A bounded HTTPS address without userinfo or anything that hides its host.
fn parseHttps(value: []const u8, max_bytes: usize) error{InvalidBinding}!std.Uri {
    if (value.len == 0 or value.len > max_bytes or !std.unicode.utf8ValidateSlice(value)) return error.InvalidBinding;
    for (value) |byte| if (std.ascii.isControl(byte) or byte == ' ' or byte == '\\') return error.InvalidBinding;
    const uri = std.Uri.parse(value) catch return error.InvalidBinding;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.user != null or uri.password != null or uri.port == 0)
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
    return uri;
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

/// A bounded amount shared by calls across Sessions. A call that does not
/// fit waits for room, first come first served, instead of failing.
pub const Budget = struct {
    limit: usize,
    used: std.atomic.Value(usize) = .init(0),
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    /// Calls waiting for room, oldest first. Only the oldest takes room, so
    /// a later, smaller call never overtakes it.
    queue: std.DoublyLinkedList = .{},

    /// Takes `amount` now, if it fits and no call waits before it.
    pub fn tryAcquire(self: *Budget, io: std.Io, amount: usize) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.queue.first == null and self.take(amount);
    }

    /// Waits its turn for `amount`. Takes nothing once `cancellation` is
    /// requested; whoever requests it then calls `wake`.
    pub fn acquire(self: *Budget, io: std.Io, amount: usize, cancellation: *const http.Cancellation) error{ Cancelled, TooLarge }!void {
        if (amount > self.limit) return error.TooLarge;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var turn: std.DoublyLinkedList.Node = .{};
        self.queue.append(&turn);
        defer {
            self.queue.remove(&turn);
            // The call after it may fit now.
            self.condition.broadcast(io);
        }
        while (!cancellation.isRequested()) {
            if (self.queue.first == &turn and self.take(amount)) return;
            self.condition.waitUncancelable(io, &self.mutex);
        }
        return error.Cancelled;
    }

    pub fn release(self: *Budget, io: std.Io, amount: usize) void {
        std.debug.assert(self.used.fetchSub(amount, .acq_rel) >= amount);
        self.wake(io);
    }

    /// Has every waiting call look at its room and its cancellation again.
    pub fn wake(self: *Budget, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.condition.broadcast(io);
    }

    /// Holds the budget while a Run's calls are stopped one at a time, until
    /// `endStop`. A call that sees its own stop gives its room back at once;
    /// held, the budget cannot hand that room to a call still waiting whose
    /// stop is yet to be requested, which would then start its work after
    /// the Run was stopped.
    pub fn beginStop(self: *Budget, io: std.Io) void {
        self.mutex.lockUncancelable(io);
    }

    /// After `beginStop`: every waiting call looks at its room and its
    /// cancellation again, and finds itself stopped.
    pub fn endStop(self: *Budget, io: std.Io) void {
        self.condition.broadcast(io);
        self.mutex.unlock(io);
    }

    fn take(self: *Budget, amount: usize) bool {
        var old = self.used.load(.acquire);
        while (old <= self.limit and amount <= self.limit - old) {
            old = self.used.cmpxchgWeak(old, old + amount, .acq_rel, .acquire) orelse return true;
        }
        return false;
    }
};

pub const Call = struct {
    /// Where the Session that runs the call keeps it, to stop it.
    node: std.DoublyLinkedList.Node = .{},
    cancellation: http.Cancellation,
    finished: std.atomic.Value(bool) = .init(false),
    /// Set when the deadline, not the Run, stopped the call.
    expired: std.atomic.Value(bool) = .init(false),
    /// Read and moved under `deadline_mutex` once the watchdog runs, and
    /// `expired` is set under it: the deadline either passes or moves.
    deadline_ns: i96,
    deadline_mutex: std.Io.Mutex = .init,
    io: std.Io,
    sent: bool = false,
    /// What the last request was answered, or where it failed, for the
    /// call's record. Never the URL or anything signed in it.
    http_status: ?u16 = null,
    transport_error: ?TransportError = null,
    /// How the answer carried the picture, and how often it was downloaded.
    answered_with: ?AnsweredWith = null,
    downloads: u8 = 0,
    /// Why the call failed, for its result.
    reason: ?Reason = null,
    /// Of the picture an image call saved, as it is shown.
    size: Size = .{ 0, 0 },
    /// What the gateway says of the video a call had made: its length, and
    /// its width to height.
    seconds: ?f64 = null,
    ratio: ?[2]u16 = null,

    pub fn watchdog(self: *Call) void {
        while (true) {
            if (self.finished.load(.acquire) or self.cancellation.isRequested()) return;
            if (self.expireAt(self.now())) break;
            std.Io.Timeout.sleep(.{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }, self.io) catch {
                // Nothing would enforce the deadline any more.
                _ = self.expireAt(std.math.maxInt(i96));
                break;
            };
        }
        // Outside the lock: whoever hears of it may take its own.
        self.cancellation.request();
    }

    fn now(self: *const Call) i96 {
        return std.Io.Timestamp.now(self.io, .awake).nanoseconds;
    }

    fn deadline(self: *Call) i96 {
        self.deadline_mutex.lockUncancelable(self.io);
        defer self.deadline_mutex.unlock(self.io);
        return self.deadline_ns;
    }

    pub fn deadlinePassed(self: *Call) bool {
        return self.now() >= self.deadline();
    }

    /// Whether the deadline ends the call at `now_ns`. From then on it cannot
    /// be extended. A call already stopped does not expire as well.
    fn expireAt(self: *Call, now_ns: i96) bool {
        self.deadline_mutex.lockUncancelable(self.io);
        defer self.deadline_mutex.unlock(self.io);
        if (now_ns < self.deadline_ns or self.cancellation.isRequested()) return false;
        self.expired.store(true, .release);
        return true;
    }

    /// Leaves the call at least `window_ms` from now. False, and nothing
    /// changes, when it already ran out of time or was stopped.
    pub fn extend(self: *Call, window_ms: u32) bool {
        return self.extendAt(self.now(), window_ms);
    }

    fn extendAt(self: *Call, now_ns: i96, window_ms: u32) bool {
        self.deadline_mutex.lockUncancelable(self.io);
        defer self.deadline_mutex.unlock(self.io);
        if (now_ns >= self.deadline_ns or self.expired.load(.acquire) or self.cancellation.isRequested()) return false;
        self.deadline_ns = @max(self.deadline_ns, now_ns + @as(i96, window_ms) * std.time.ns_per_ms);
        return true;
    }

    /// Whether the Run stopped the call: Stop, close or shutdown, not its
    /// deadline.
    pub fn stopped(self: *const Call) bool {
        return self.cancellation.isRequested() and !self.expired.load(.acquire);
    }

    /// Whether the call ran out of time: its deadline stopped it, or passed
    /// while it waited.
    pub fn timedOut(self: *Call) bool {
        if (self.expired.load(.acquire)) return true;
        return !self.cancellation.isRequested() and self.deadlinePassed();
    }

    /// Waits `duration_ns`. False when the call is stopped or reaches its
    /// deadline first.
    pub fn pause(self: *Call, duration_ns: i96) bool {
        const end = self.now() + duration_ns;
        while (!self.cancellation.isRequested()) {
            const now_ns = self.now();
            const deadline_ns = self.deadline();
            if (now_ns >= deadline_ns) return false;
            const remaining = @min(end, deadline_ns) - now_ns;
            if (remaining <= 0) return true;
            std.Io.Timeout.sleep(.{ .duration = .{ .raw = .fromNanoseconds(@min(remaining, 50 * std.time.ns_per_ms)), .clock = .awake } }, self.io) catch return false;
        }
        return false;
    }

    /// The call ends without knowing what became of a request it sent.
    pub fn unknown(self: *Call) Outcome {
        self.reason = if (self.stopped()) null else .timeout;
        return .{ .failed = .outcome_unknown };
    }

    /// The call ends before any request reached a provider: stopped, or out
    /// of time.
    fn unsent(self: *Call) Outcome {
        if (self.stopped()) return .{ .failed = .cancelled };
        self.reason = .timeout;
        return .{ .failed = .not_sent };
    }

    /// The call ends without a picture that was generated.
    fn undelivered(self: *Call) Outcome {
        if (self.stopped()) return self.unknown();
        if (self.timedOut()) self.reason = .timeout;
        return .{ .failed = .download_failed };
    }
};

pub const Outcome = union(enum) { saved: Receipt, failed: Failure, output_failure: OutputFailure };

/// Where a request that got no answer failed.
pub const TransportError = enum { dns, connect, tls, write, read, other };

pub fn transportError(err: anyerror) TransportError {
    return switch (err) {
        error.DnsFailed => .dns,
        error.ConnectFailed => .connect,
        error.TlsFailed => .tls,
        error.WriteFailed => .write,
        error.ReadFailed => .read,
        else => .other,
    };
}

pub const Request = struct {
    prompt: []const u8,
    /// Null leaves the picture's size to the model.
    size: ?Size = null,
    images: []const InputImage = &.{},
};

pub fn perform(allocator: std.mem.Allocator, network: http.Transport, binding: *const OwnedBinding, request: Request, limits: Limits, call: *Call) Outcome {
    if (call.cancellation.isRequested()) return call.unsent();
    var size_text: [32]u8 = undefined;
    // Room for the whole body at once: growing would copy its pictures.
    var room = request.prompt.len * 6 + 2048;
    for (request.images) |image| room += std.base64.standard.Encoder.calcSize(image.bytes.len) + 64;
    var body = std.Io.Writer.Allocating.initCapacity(allocator, room) catch return .{ .failed = .capacity };
    defer body.deinit();
    std.json.Stringify.value(.{
        .model = binding.model,
        .prompt = request.prompt,
        .n = @as(u8, 1),
        // The picture's address where the provider has one: a transfer that
        // breaks off is then repeated without generating again. An answer
        // with the picture inline is read just the same.
        .response_format = "url",
        .size = if (request.size) |value| std.fmt.bufPrint(&size_text, "{d}x{d}", .{ value[0], value[1] }) catch unreachable else null,
        .images = if (request.images.len != 0) request.images else null,
    }, .{ .emit_null_optional_fields = false }, &body.writer) catch return .{ .failed = .capacity };
    const buffer = allocator.alloc(u8, limits.response_bytes) catch return .{ .failed = .capacity };
    defer {
        std.crypto.secureZero(u8, buffer);
        allocator.free(buffer);
    }
    // A request the gateway refused for concurrency reached no provider: it
    // is sent again until the call is stopped or out of time.
    var refusals: u32 = 0;
    const answer = while (true) {
        switch (attempt(allocator, network, binding, body.written(), request.images.len != 0, buffer, limits, call)) {
            .answered => |answered| break answered,
            .ended => |outcome| return outcome,
            .refused => {},
        }
        if (!call.pause(limits.retryDelayNs(refusals))) return call.unsent();
        refusals +|= 1;
    };
    // From here on nothing asks for a generation again.
    return deliver(allocator, network, binding, answer, buffer, limits, call);
}

/// One generation request: the body of its successful answer, how the call
/// ended, or that the gateway refused it for concurrency.
const Attempt = union(enum) { answered: []const u8, ended: Outcome, refused };

fn attempt(allocator: std.mem.Allocator, network: http.Transport, binding: *const OwnedBinding, request: []const u8, has_images: bool, buffer: []u8, limits: Limits, call: *Call) Attempt {
    if (call.cancellation.isRequested()) return .{ .ended = call.unsent() };
    // Read for every request: a long wait may outlast the copy read before.
    var current: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &current);
    const stored = if (binding.credential_reader) |reader| live: {
        const len = reader.read_fn(reader.context, &current) orelse return .{ .ended = .{ .failed = .unavailable } };
        if (len == 0 or len > current.len or std.mem.indexOfAny(u8, current[0..len], "\r\n\x00") != null) return .{ .ended = .{ .failed = .unavailable } };
        break :live current[0..len];
    } else if (binding.credential.len != 0)
        binding.credential
    else
        // Neither source cannot arrive through `init`, which refuses it.
        // Failing closed keeps that true for a binding built any other way,
        // rather than sending an empty bearer.
        return .{ .ended = .{ .failed = .unavailable } };
    const credential = std.mem.trim(u8, stored, " \t");
    if (credential.len == 0) return .{ .ended = .{ .failed = .unavailable } };
    const bearer = std.fmt.allocPrint(allocator, "Bearer {s}", .{credential}) catch return .{ .ended = .{ .failed = .capacity } };
    defer {
        std.crypto.secureZero(u8, bearer);
        allocator.rawFree(bearer, .of(u8), @returnAddress());
    }
    if (call.cancellation.isRequested()) return .{ .ended = call.unsent() };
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
        if (call.sent) return .{ .ended = call.unknown() };
        return .{ .ended = if (err == error.Cancelled) call.unsent() else .{ .failed = .not_sent } };
    };
    call.http_status = response.status;
    if (concurrencyLimited(response.status, response.body)) {
        call.sent = false;
        return .refused;
    }
    if (call.cancellation.isRequested()) return .{ .ended = call.unknown() };
    if (response.status < 200 or response.status >= 300) {
        call.reason = if (has_images and response.status == 400 and gatewayCode(response.body) == .unsupported_content)
            .images_unsupported
        else
            rejectionReason(response.status, response.body);
        return .{ .ended = .{ .failed = .provider_rejected } };
    }
    return .{ .answered = response.body };
}

/// Reads the picture the answer in `buffer` carries, or downloads the one it
/// names, and saves it.
fn deliver(allocator: std.mem.Allocator, network: http.Transport, binding: *const OwnedBinding, answer: []const u8, buffer: []u8, limits: Limits, call: *Call) Outcome {
    // The address is copied out: its download overwrites the answer.
    var url_storage: [max_image_url_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &url_storage);
    const carried = locate(answer, limits, &url_storage) catch |err| return refusedPicture(call, err);
    call.answered_with = carried.with();
    var decoded: ?[]u8 = null;
    defer if (decoded) |bytes| allocator.free(bytes);
    const picture: []const u8 = switch (carried) {
        .refused => return refusedPicture(call, error.UnsupportedOutput),
        .encoded => |encoded| bytes: {
            decoded = decode(allocator, answer, encoded, limits) catch |err| return refusedPicture(call, err);
            break :bytes decoded.?;
        },
        .url => |url| switch (download(network, binding, url, buffer, limits, call)) {
            .bytes => |bytes| bytes,
            .ended => |outcome| return outcome,
        },
    };
    const checked = checkImage(picture) catch |err| return refusedPicture(call, err);
    call.size = checked.size;
    if (call.cancellation.isRequested()) return call.unknown();
    return switch (binding.output.commit_fn(binding.output.context, picture, checked.format, &call.cancellation)) {
        .saved => |receipt| .{ .saved = receipt },
        .failed => |failure| if (failure.code != .cleanup_incomplete and
            (failure.code == .cancelled or call.cancellation.isRequested()))
            call.unknown()
        else
            .{ .output_failure = failure },
    };
}

/// The answer holds no picture this client takes.
fn refusedPicture(call: *Call, err: anyerror) Outcome {
    if (call.cancellation.isRequested()) return call.unknown();
    return .{ .failed = if (err == error.UnsupportedOutput) .unsupported_output else .invalid_response };
}

/// Downloads a picture that is generated and charged; doing so again does
/// neither. Downloads again when the connection failed or broke off, and
/// after a 429 or a 5xx; any other answer, a redirect included, ends it. No
/// credential goes with the request, whoever serves the address.
fn download(network: http.Transport, binding: *const OwnedBinding, url: []const u8, buffer: []u8, limits: Limits, call: *Call) union(enum) { bytes: []const u8, ended: Outcome } {
    if (!call.extendAt(call.now(), limits.download_ms)) return .{ .ended = call.undelivered() };
    // One byte past the limit tells a picture that fits from a longer one.
    const output = buffer[0..@min(buffer.len, limits.image_bytes + 1)];
    var retries: u32 = 0;
    while (true) : (retries += 1) {
        call.downloads +|= 1;
        call.http_status = null;
        call.transport_error = null;
        if (network.perform(.{
            .url = url,
            .method = .get,
            .headers = &.{},
            .body = "",
            .require_identity_encoding = true,
            .connect_timeout_ms = @min(limits.download_ms, 15_000),
            .idle_timeout_ms = @min(limits.download_ms, download_stall_ms),
            .source = binding.source,
        }, &call.cancellation, output)) |response| {
            call.http_status = response.status;
            switch (response.status) {
                200 => return if (response.body.len > limits.image_bytes)
                    .{ .ended = .{ .failed = .invalid_response } }
                else
                    .{ .bytes = response.body },
                429, 500...599 => {},
                else => return .{ .ended = call.undelivered() },
            }
        } else |err| switch (err) {
            error.Cancelled => return .{ .ended = call.undelivered() },
            error.ResponseTooLarge => return .{ .ended = .{ .failed = .invalid_response } },
            error.DnsFailed, error.ConnectFailed, error.TlsFailed, error.WriteFailed, error.ReadFailed => call.transport_error = transportError(err),
            else => {
                call.transport_error = transportError(err);
                return .{ .ended = call.undelivered() };
            },
        }
        if (retries == max_download_retries or !call.pause(limits.retryDelayNs(retries))) return .{ .ended = call.undelivered() };
    }
}

/// Where the first item of an answer carries its picture.
const Carried = union(enum) {
    encoded: Encoded,
    /// Borrowed from the storage `locate` was given.
    url: []const u8,
    refused: AnsweredWith,

    /// Base64 in the answer: the item's `b64_json`, or its `url` after a
    /// `data:` header of `skip` bytes.
    const Encoded = struct { member: enum { b64_json, url }, skip: usize, len: usize, size: usize };

    fn with(self: Carried) AnsweredWith {
        return switch (self) {
            .encoded => |encoded| if (encoded.member == .b64_json) .b64_json else .data_url,
            .url => .https_url,
            .refused => |form| form,
        };
    }
};

/// Finds the picture in `{"data":[{"b64_json":"…"}]}` or
/// `{"data":[{"url":"…"}]}` without parsing the answer into memory. An item
/// with both gives it inline, and an empty string is no picture.
fn locate(body: []const u8, limits: Limits, url_storage: *[max_image_url_bytes]u8) !Carried {
    if (body.len > limits.response_bytes) return error.InvalidResponse;
    var image: EncodedSize = .{};
    var url: UrlText = .{ .storage = url_storage };
    if (try scan(body, @as(?*EncodedSize, &image), @as(?*UrlText, &url)) != 1) return error.InvalidResponse;
    if (image.len != 0) return .{ .encoded = .{ .member = .b64_json, .skip = 0, .len = image.len, .size = try image.decodedSize() } };
    if (url.whole.len == 0) return error.InvalidResponse;
    const text = url.text();
    if (std.ascii.startsWithIgnoreCase(text, "data:")) {
        const header = (std.mem.indexOfScalar(u8, text, ',') orelse return .{ .refused = .refused_url }) + 1;
        if (!std.ascii.endsWithIgnoreCase(text[0 .. header - 1], ";base64")) return .{ .refused = .refused_url };
        const encoded: EncodedSize = .{ .len = url.whole.len - header, .tail = url.whole.tail };
        return .{ .encoded = .{ .member = .url, .skip = header, .len = encoded.len, .size = try encoded.decodedSize() } };
    }
    if (url.whole.len == text.len) if (parseHttps(text, max_image_url_bytes)) |_| return .{ .url = text } else |_| {};
    return .{ .refused = if (std.ascii.startsWithIgnoreCase(text, "http:")) .http_url else .refused_url };
}

/// Decodes the picture `locate` found: the answer is read once more in
/// place, and only the picture itself is allocated.
fn decode(allocator: std.mem.Allocator, body: []const u8, encoded: Carried.Encoded, limits: Limits) ![]u8 {
    if (encoded.size == 0 or encoded.size > limits.image_bytes) return error.InvalidResponse;
    const image = try allocator.alloc(u8, encoded.size);
    errdefer allocator.free(image);
    var decoder: Base64Stream = .{ .out = image, .encoded_len = encoded.len, .skip = encoded.skip };
    const none: ?*Base64Stream = null;
    _ = switch (encoded.member) {
        .b64_json => try scan(body, @as(?*Base64Stream, &decoder), none),
        .url => try scan(body, none, @as(?*Base64Stream, &decoder)),
    };
    if (decoder.written != encoded.size) return error.InvalidResponse;
    return image;
}

/// Reads the response as the codec admits it: an object whose `data` member,
/// present once, is an array of objects; in each, `b64_json` and `url` are
/// strings or null and present at most once. Other members are skipped.
/// The first item's `b64_json` goes to `image` and its `url` to `url` piece
/// by piece, escapes resolved. Only nesting takes memory, and that from the
/// stack. Returns the number of `data` items.
fn scan(body: []const u8, image: anytype, url: anytype) !usize {
    var nesting: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&nesting);
    var scanner = std.json.Scanner.initCompleteInput(fixed.allocator(), body);
    var items: usize = 0;
    if (try scanner.next() != .object_begin) return error.InvalidResponse;
    var data = false;
    while (true) {
        const token = try scanner.next();
        if (token == .object_end) break;
        if (try member(&scanner, token) != .data) {
            try scanner.skipValue();
            continue;
        }
        if (data) return error.InvalidResponse;
        data = true;
        if (try scanner.next() != .array_begin) return error.InvalidResponse;
        while (true) {
            const item = try scanner.next();
            if (item == .array_end) break;
            if (item != .object_begin) return error.InvalidResponse;
            const first = items == 0;
            try scanItem(&scanner, if (first) image else null, if (first) url else null);
            items += 1;
        }
    }
    if (!data or try scanner.next() != .end_of_document) return error.InvalidResponse;
    return items;
}

fn scanItem(scanner: *std.json.Scanner, image: anytype, url: anytype) !void {
    var image_seen = false;
    var url_seen = false;
    while (true) {
        const token = try scanner.next();
        if (token == .object_end) return;
        switch (try member(scanner, token)) {
            .b64_json => try textMember(scanner, &image_seen, image),
            .url => try textMember(scanner, &url_seen, url),
            .data, .other => try scanner.skipValue(),
        }
    }
}

/// A member that is a string or null, and in its object once.
fn textMember(scanner: *std.json.Scanner, seen: *bool, sink: anytype) !void {
    if (seen.*) return error.InvalidResponse;
    seen.* = true;
    const value = try scanner.next();
    if (value != .null) try stringValue(scanner, value, sink);
}

const Member = enum { data, b64_json, url, other };

/// The name of the member that `first` starts.
fn member(scanner: *std.json.Scanner, first: std.json.Token) !Member {
    var name: [8]u8 = undefined;
    var len: usize = 0;
    var long = false;
    var token = first;
    while (true) {
        const piece = try stringPiece(&token);
        if (long or len + piece.len > name.len) long = true else {
            @memcpy(name[len..][0..piece.len], piece);
            len += piece.len;
        }
        if (token == .string) break;
        token = try scanner.next();
    }
    if (long) return .other;
    return std.meta.stringToEnum(Member, name[0..len]) orelse .other;
}

/// Hands every piece of the string value `first` starts to `sink`.
fn stringValue(scanner: *std.json.Scanner, first: std.json.Token, sink: anytype) !void {
    var token = first;
    while (true) {
        const piece = try stringPiece(&token);
        if (sink) |target| try target.piece(piece);
        if (token == .string) return;
        token = try scanner.next();
    }
}

fn stringPiece(token: *std.json.Token) ![]const u8 {
    return switch (token.*) {
        .string, .partial_string => |bytes| bytes,
        .partial_string_escaped_1 => |*bytes| bytes,
        .partial_string_escaped_2 => |*bytes| bytes,
        .partial_string_escaped_3 => |*bytes| bytes,
        .partial_string_escaped_4 => |*bytes| bytes,
        else => error.InvalidResponse,
    };
}

/// The first scan: how long the encoded image is, and its last two
/// characters, which may be padding.
const EncodedSize = struct {
    len: usize = 0,
    tail: [2]u8 = .{ 0, 0 },

    fn piece(self: *EncodedSize, bytes: []const u8) !void {
        for (bytes) |byte| {
            self.tail = .{ self.tail[1], byte };
        }
        self.len += bytes.len;
    }

    fn decodedSize(self: *const EncodedSize) !usize {
        if (self.len % 4 != 0) return error.InvalidResponse;
        var size = self.len / 4 * 3;
        if (self.len >= 1 and self.tail[1] == '=') size -= 1;
        if (self.len >= 2 and self.tail[0] == '=') size -= 1;
        return size;
    }
};

/// The first scan of a URL: as much of it as an address may have, and how
/// long all of it is, which for a `data:` URL is the picture.
const UrlText = struct {
    storage: *[max_image_url_bytes]u8,
    whole: EncodedSize = .{},

    fn piece(self: *UrlText, bytes: []const u8) !void {
        const kept = self.text().len;
        const taken = @min(self.storage.len - kept, bytes.len);
        @memcpy(self.storage[kept..][0..taken], bytes[0..taken]);
        try self.whole.piece(bytes);
    }

    fn text(self: *const UrlText) []const u8 {
        return self.storage[0..@min(self.whole.len, self.storage.len)];
    }
};

/// The second scan: standard, padded base64 decoded as it streams by. Only
/// the last group of four may carry padding.
const Base64Stream = struct {
    out: []u8,
    encoded_len: usize,
    /// What comes before the base64, still to be passed over.
    skip: usize = 0,
    seen: usize = 0,
    written: usize = 0,
    group: [4]u8 = undefined,
    group_len: usize = 0,

    fn piece(self: *Base64Stream, bytes: []const u8) !void {
        const passed = @min(self.skip, bytes.len);
        self.skip -= passed;
        var rest = bytes[passed..];
        if (self.group_len != 0) {
            const taken = @min(4 - self.group_len, rest.len);
            @memcpy(self.group[self.group_len..][0..taken], rest[0..taken]);
            self.group_len += taken;
            rest = rest[taken..];
            if (self.group_len < 4) return;
            self.group_len = 0;
            try self.decode(&self.group);
        }
        const whole = rest.len - rest.len % 4;
        if (whole != 0) try self.decode(rest[0..whole]);
        @memcpy(self.group[0 .. rest.len - whole], rest[whole..]);
        self.group_len = rest.len - whole;
    }

    fn decode(self: *Base64Stream, groups: []const u8) !void {
        const decoder = std.base64.standard.Decoder;
        self.seen += groups.len;
        if (self.seen > self.encoded_len) return error.InvalidResponse;
        // Padding ends the string: before its end it is no group's tail.
        if (self.seen < self.encoded_len and groups[groups.len - 1] == '=') return error.InvalidResponse;
        const size = try decoder.calcSizeForSlice(groups);
        if (size > self.out.len - self.written) return error.InvalidResponse;
        try decoder.decode(self.out[self.written..][0..size], groups);
        self.written += size;
    }
};

pub fn validateImage(bytes: []const u8) !Format {
    return (try checkImage(bytes)).format;
}

/// `size` is the picture's as it is shown.
fn checkImage(bytes: []const u8) !struct { format: Format, size: Size } {
    const info = image_metadata.read(bytes) catch |err| return switch (err) {
        error.UnsupportedFormat => error.UnsupportedOutput,
        error.InvalidImage => error.InvalidResponse,
    };
    // Generated provider output keeps its existing strict envelope and limits.
    if (info.animated and info.format == .webp) return error.UnsupportedOutput;
    if (info.encoded_len != bytes.len or info.size.pixels() > 16_000_000) return error.InvalidResponse;
    // Orientations 5 to 8 turn the stored picture on its side.
    const turned = @intFromEnum(info.orientation) >= 5;
    return .{
        .format = switch (info.format) {
            .png => .png,
            .jpeg => .jpeg,
            .webp => .webp,
        },
        .size = if (turned) .{ info.size.height, info.size.width } else .{ info.size.width, info.size.height },
    };
}

/// The picture an answer carries inline, as `deliver` reads it.
fn decodeForTesting(allocator: std.mem.Allocator, body: []const u8, limits: Limits) !struct { bytes: []u8, format: Format } {
    var storage: [max_image_url_bytes]u8 = undefined;
    const encoded = switch (try locate(body, limits, &storage)) {
        .encoded => |encoded| encoded,
        .url => return error.NotInline,
        .refused => return error.UnsupportedOutput,
    };
    const bytes = try decode(allocator, body, encoded, limits);
    errdefer allocator.free(bytes);
    return .{ .bytes = bytes, .format = try validateImage(bytes) };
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
    const outcome = perform(std.testing.allocator, network, &binding, .{ .prompt = "draw" }, .{}, &call);
    try std.testing.expectEqual(Failure.unavailable, outcome.failed);
    try std.testing.expect(!call.sent);
}

test "production image limits bound every input and allow nine maximum working reservations" {
    const io = std.testing.io;
    try std.testing.expect(production_limits.validate());
    try std.testing.expect((Limits{}).validate());
    inline for (.{ "prompt_bytes", "response_bytes", "image_bytes", "memory_bytes", "timeout_ms", "download_ms", "retry_delay_ms" }) |field| {
        var oversized = production_limits;
        @field(oversized, field) += 1;
        try std.testing.expect(!oversized.validate());
    }
    // A 16 MiB response, a 10 MiB image and the request: about 26 MiB.
    const working = production_limits.workingBytes();
    try std.testing.expect(working > 26 * 1024 * 1024 and working < 27 * 1024 * 1024);
    var budget: Budget = .{ .limit = production_limits.memory_bytes };
    for (0..9) |_| try std.testing.expect(budget.tryAcquire(io, working));
    try std.testing.expect(!budget.tryAcquire(io, working));
    budget.release(io, working);
    try std.testing.expect(budget.tryAcquire(io, working));
    for (0..9) |_| budget.release(io, working);
    try std.testing.expectEqual(@as(usize, 0), budget.used.load(.acquire));
}

test "image memory is handed out first come first served and a stopped wait takes nothing" {
    const io = std.testing.io;
    const Waiter = struct {
        budget: *Budget,
        amount: usize,
        cancellation: http.Cancellation = .{},
        outcome: ?error{ Cancelled, TooLarge }!void = null,
        done: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            self.outcome = self.budget.acquire(std.testing.io, self.amount, &self.cancellation);
            self.done.store(true, .release);
        }
        /// Until `count` calls wait or `self` is done: never both.
        fn queuedOrDone(self: *@This(), count: usize) !void {
            while (!self.done.load(.acquire)) {
                self.budget.mutex.lockUncancelable(std.testing.io);
                var queued: usize = 0;
                var node = self.budget.queue.first;
                while (node) |next| : (node = next.next) queued += 1;
                self.budget.mutex.unlock(std.testing.io);
                if (queued == count) return;
                std.Io.Timeout.sleep(.{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } }, std.testing.io) catch {};
            }
            return error.DidNotWait;
        }
    };
    var budget: Budget = .{ .limit = 10 };
    try std.testing.expect(budget.tryAcquire(io, 8));
    // The first waits for 6. The second, though its 2 fit, waits behind it.
    var first: Waiter = .{ .budget = &budget, .amount = 6 };
    const first_thread = try std.Thread.spawn(.{}, Waiter.run, .{&first});
    try first.queuedOrDone(1);
    var second: Waiter = .{ .budget = &budget, .amount = 2 };
    const second_thread = try std.Thread.spawn(.{}, Waiter.run, .{&second});
    try second.queuedOrDone(2);
    try std.testing.expect(!budget.tryAcquire(io, 1));
    // A third is stopped while it waits: it leaves with nothing.
    var third: Waiter = .{ .budget = &budget, .amount = 1 };
    const third_thread = try std.Thread.spawn(.{}, Waiter.run, .{&third});
    try third.queuedOrDone(3);
    third.cancellation.request();
    budget.wake(io);
    third_thread.join();
    try std.testing.expectError(error.Cancelled, third.outcome.?);
    try std.testing.expectEqual(@as(usize, 8), budget.used.load(.acquire));
    try std.testing.expect(!first.done.load(.acquire) and !second.done.load(.acquire));
    budget.release(io, 8);
    first_thread.join();
    second_thread.join();
    try first.outcome.?;
    try second.outcome.?;
    try std.testing.expectEqual(@as(usize, 8), budget.used.load(.acquire));
    try std.testing.expectError(error.TooLarge, budget.acquire(io, 11, &first.cancellation));
    budget.release(io, 6);
    budget.release(io, 2);
    try std.testing.expectEqual(@as(usize, 0), budget.used.load(.acquire));
    try std.testing.expect(budget.queue.first == null);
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
    try std.testing.expectError(error.InvalidResponse, decodeForTesting(allocator, body, .{}));
    const Fixture = struct {
        png: []const u8,
        body: []const u8,
        /// What the gateway must be sent, byte for byte.
        sent: []const u8,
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
            if (!std.mem.eql(u8, request.body, self.sent)) return error.InvalidHttp;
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
    var fixture: Fixture = .{
        .png = png,
        .body = body,
        .sent = "{\"model\":\"fixture-model\",\"prompt\":\"a detailed scene\",\"n\":1,\"response_format\":\"url\"}",
    };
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
    const outcome = perform(allocator, transport, &binding, .{ .prompt = "a detailed scene" }, production_limits, &call);
    try std.testing.expectEqual(png.len, outcome.saved.size_bytes);
    try std.testing.expectEqualStrings("generated-images/fixture.png", outcome.saved.pathView());
    try std.testing.expectEqual(@as(usize, 1), fixture.requests);
    try std.testing.expectEqual(@as(usize, 1), fixture.writes);
    try std.testing.expect(call.sent);

    fixture.sent = "{\"model\":\"fixture-model\",\"prompt\":\"a detailed scene\",\"n\":1,\"response_format\":\"url\",\"size\":\"2720x1536\"}";
    try std.testing.expect(perform(allocator, transport, &binding, .{ .prompt = "a detailed scene", .size = .{ 2720, 1536 } }, production_limits, &call) == .saved);

    fixture.sent = "{\"model\":\"fixture-model\",\"prompt\":\"put image 1 on image 2\",\"n\":1,\"response_format\":\"url\",\"images\":[" ++
        "\"data:image/png;base64,Zmlyc3Q=\",\"data:image/jpeg;base64,c2Vjb25k\",\"data:image/png;base64,//79\"]}";
    try std.testing.expect(perform(allocator, transport, &binding, .{ .prompt = "put image 1 on image 2", .images = &.{
        .{ .format = .png, .bytes = "first" },
        .{ .format = .jpeg, .bytes = "second" },
        .{ .format = .png, .bytes = "\xff\xfe\xfd" },
    } }, production_limits, &call) == .saved);
}

test "image receipts cannot choose a different workspace" {
    for ([_][]const u8{ "../other.png", "/absolute.png", "C:\\image.png", "a//image.png", "./image.png" }) |path|
        try std.testing.expectError(error.InvalidPath, Receipt.init(path, 1, .png));
    _ = try Receipt.init("generated/images/a.png", 12, .png);
}

test "image response decoding preserves PNG bytes and rejects malformed output" {
    const allocator = std.testing.allocator;
    const png = @embedFile("testdata/generated.png");
    const encoded = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    defer allocator.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, png);
    const body = try std.json.Stringify.valueAlloc(allocator, .{ .data = .{.{ .b64_json = encoded }} }, .{});
    defer allocator.free(body);
    const decoded = try decodeForTesting(allocator, body, .{});
    defer allocator.free(decoded.bytes);
    try std.testing.expectEqualSlices(u8, png, decoded.bytes);
    try std.testing.expectError(error.InvalidResponse, decodeForTesting(allocator, "{\"data\":[]}", .{}));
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
        const outcome = perform(fixture.allocator(), transport, &binding, .{ .prompt = "red pixel" }, .{}, &call);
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
        const result = try decodeForTesting(allocator, body, .{});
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

test "a picture stored on its side is measured as it is shown" {
    const jpeg = @embedFile("testdata/generated.jpg");
    const stored = (try checkImage(jpeg)).size;
    try std.testing.expect(stored[0] != stored[1]);
    // Exif orientation 6: a quarter turn.
    const exif = "\xff\xe1\x00\x22Exif\x00\x00MM\x00\x2a\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x06\x00\x00\x00\x00\x00\x00";
    const turned = try checkImage(jpeg[0..2] ++ exif ++ jpeg[2..]);
    try std.testing.expectEqual(Size{ stored[1], stored[0] }, turned.size);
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

test "image decoding allocates only the image and reads escapes, padding and members strictly" {
    const png = @embedFile("testdata/generated.png");
    var encoded: [std.base64.standard.Encoder.calcSize(png.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded, png);
    const Counting = struct {
        allocations: usize = 0,
        largest: usize = 0,
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
        }
        fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.allocations += 1;
            self.largest = @max(self.largest, len);
            return std.testing.allocator.rawAlloc(len, alignment, ra);
        }
        fn free(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
            std.testing.allocator.rawFree(bytes, alignment, ra);
        }
    };
    const allocator = std.testing.allocator;
    // Escaped slashes, as some encoders write them, and members around it.
    var escaped: std.Io.Writer.Allocating = .init(allocator);
    defer escaped.deinit();
    try escaped.writer.writeAll("{\"created\":1,\"data\":[{\"revised_prompt\":\"a \\\"red\\\" pixel\",\"url\":null,\"b64_json\":\"");
    for (encoded) |byte| if (byte == '/') try escaped.writer.writeAll("\\/") else try escaped.writer.writeByte(byte);
    try escaped.writer.writeAll("\"}],\"usage\":{\"total_tokens\":3}}");
    var counting: Counting = .{};
    const decoded = try decodeForTesting(counting.allocator(), escaped.written(), .{});
    defer allocator.free(decoded.bytes);
    try std.testing.expectEqualSlices(u8, png, decoded.bytes);
    try std.testing.expectEqual(@as(usize, 1), counting.allocations);
    try std.testing.expectEqual(png.len, counting.largest);

    const body = try std.json.Stringify.valueAlloc(allocator, .{ .data = .{.{ .b64_json = &encoded }} }, .{});
    defer allocator.free(body);
    const start = std.mem.indexOf(u8, body, &encoded).?;
    // Padding before the end, and a string that is not whole groups.
    var padded = try allocator.dupe(u8, body);
    defer allocator.free(padded);
    padded[start + 3] = '=';
    try std.testing.expect(std.meta.isError(decodeForTesting(allocator, padded, .{})));
    var middle = try allocator.dupe(u8, body);
    defer allocator.free(middle);
    @memcpy(middle[start + 4 ..][0..4], "AA==");
    try std.testing.expect(std.meta.isError(decodeForTesting(allocator, middle, .{})));
    const short = try std.mem.concat(allocator, u8, &.{ body[0 .. start + encoded.len - 1], body[start + encoded.len ..] });
    defer allocator.free(short);
    try std.testing.expectError(error.InvalidResponse, decodeForTesting(allocator, short, .{}));
    const image = "{\"b64_json\":\"" ++ "iVBORw0KGgo=" ++ "\"}";
    for ([_][]const u8{
        "{\"data\":[" ++ image ++ "]} trailing",
        "{\"data\":[" ++ image ++ "],\"data\":[" ++ image ++ "]}",
        "{\"data\":[{\"b64_json\":\"iVBORw0KGgo=\",\"b64_json\":\"iVBORw0KGgo=\"}]}",
        "{\"data\":[{\"url\":null,\"url\":null,\"b64_json\":\"iVBORw0KGgo=\"}]}",
        "{\"data\":[" ++ image ++ "," ++ image ++ "]}",
        "{\"data\":[{\"b64_json\":null}]}",
        "{\"data\":[{\"b64_json\":7}]}",
        "{\"data\":[7]}",
        "{\"data\":{}}",
        "{\"other\":[" ++ image ++ "]}",
        "[" ++ image ++ "]",
    }) |invalid| try std.testing.expect(std.meta.isError(decodeForTesting(allocator, invalid, .{})));
}

test "an answer carries its picture inline or names an address, and only a safe HTTPS one is taken" {
    const allocator = std.testing.allocator;
    const png = @embedFile("testdata/generated.png");
    const base64 = comptime encoded: {
        var bytes: [std.base64.standard.Encoder.calcSize(png.len)]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&bytes, png);
        const final = bytes;
        break :encoded final;
    };
    const signed = "https://pictures.example.test/a/b.png?Expires=1&Signature=synthetic%2Fsignature%3D";
    // Inline, whatever stands beside it: a data URL's media type is not
    // trusted, and an empty string is no picture.
    for ([_]struct { AnsweredWith, []const u8 }{
        .{ .b64_json, "{\"b64_json\":\"" ++ base64 ++ "\"}" },
        .{ .b64_json, "{\"url\":\"" ++ signed ++ "\",\"b64_json\":\"" ++ base64 ++ "\"}" },
        .{ .b64_json, "{\"b64_json\":\"" ++ base64 ++ "\",\"url\":\"\"}" },
        .{ .data_url, "{\"url\":\"data:image/png;base64," ++ base64 ++ "\"}" },
        .{ .data_url, "{\"b64_json\":\"\",\"url\":\"DATA:text/html;charset=utf-8;BASE64," ++ base64 ++ "\"}" },
        .{ .data_url, "{\"b64_json\":null,\"url\":\"data:;base64," ++ base64 ++ "\"}" },
    }) |case| {
        const body = try std.mem.concat(allocator, u8, &.{ "{\"data\":[", case[1], "]}" });
        defer allocator.free(body);
        var storage: [max_image_url_bytes]u8 = undefined;
        try std.testing.expectEqual(case[0], (try locate(body, .{}, &storage)).with());
        const picture = try decodeForTesting(allocator, body, .{});
        defer allocator.free(picture.bytes);
        try std.testing.expectEqualSlices(u8, png, picture.bytes);
        try std.testing.expectError(error.InvalidResponse, decodeForTesting(allocator, body, .{ .image_bytes = png.len - 1 }));
    }
    const long = "https://pictures.example.test/" ++ "a" ** (max_image_url_bytes - "https://pictures.example.test/".len);
    for ([_]struct { AnsweredWith, []const u8, []const u8 }{
        .{ .https_url, signed, signed },
        // As encoders escape a slash and an ampersand.
        .{ .https_url, "https:\\/\\/pictures.example.test\\/a.png?a=1\\u0026b=2", "https://pictures.example.test/a.png?a=1&b=2" },
        .{ .https_url, "HTTPS://198.18.0.7:8443/a.png", "HTTPS://198.18.0.7:8443/a.png" },
        .{ .https_url, long, long },
        .{ .refused_url, long ++ "a", "" },
        .{ .http_url, "http://pictures.example.test/a.png", "" },
        .{ .http_url, "HTTP://pictures.example.test/a.png", "" },
        .{ .refused_url, "https://user:secret@pictures.example.test/a.png", "" },
        .{ .refused_url, "https://user@pictures.example.test/a.png", "" },
        .{ .refused_url, "https://pictures.example.test/a.png\\r\\nX-Injected: 1", "" },
        .{ .refused_url, "https://pictures.example.test/a b.png", "" },
        .{ .refused_url, "https://pictures.example.test\\\\@other.test/a.png", "" },
        .{ .refused_url, "https://pictures%2eexample.test/a.png", "" },
        .{ .refused_url, "https://pictures.example.test:0/a.png", "" },
        .{ .refused_url, "https:///a.png", "" },
        .{ .refused_url, "//pictures.example.test/a.png", "" },
        .{ .refused_url, "file:///C:/a.png", "" },
        .{ .refused_url, "data:image/png," ++ base64, "" },
        .{ .refused_url, "data:image/png;base64", "" },
    }) |case| {
        const body = try std.mem.concat(allocator, u8, &.{ "{\"data\":[{\"url\":\"", case[1], "\"}]}" });
        defer allocator.free(body);
        var storage: [max_image_url_bytes]u8 = undefined;
        const carried = try locate(body, .{}, &storage);
        try std.testing.expectEqual(case[0], carried.with());
        if (case[0] == .https_url) try std.testing.expectEqualStrings(case[2], carried.url);
    }
    for ([_][]const u8{ "{\"url\":\"\"}", "{\"url\":\"\",\"b64_json\":\"\"}", "{\"url\":7}", "{\"url\":\"data:image/png;base64,\"}", "{\"url\":\"data:image/png;base64,AAA\"}" }) |item| {
        const body = try std.mem.concat(allocator, u8, &.{ "{\"data\":[", item, "]}" });
        defer allocator.free(body);
        try std.testing.expectError(error.InvalidResponse, decodeForTesting(allocator, body, .{}));
    }
}

/// Time as a test moves it: waits end at once and move it on by what they
/// asked for. One test uses it at a time, those of the tools that generate as
/// a job included.
pub const ManualClock = struct {
    var now_ns: std.atomic.Value(i64) = .init(0);
    /// Waits begun, for a test that needs the watchdog to have looked again.
    var waits: std.atomic.Value(usize) = .init(0);
    /// Whether a wait moves the time on, or only yields for a moment.
    var advances: std.atomic.Value(bool) = .init(true);
    var table: std.Io.VTable = undefined;

    pub fn start(moves_on: bool) std.Io {
        now_ns.store(std.time.ns_per_s, .release);
        waits.store(0, .release);
        advances.store(moves_on, .release);
        table = std.testing.io.vtable.*;
        table.now = now;
        table.sleep = sleep;
        return .{ .userdata = std.testing.io.userdata, .vtable = &table };
    }
    fn advance(milliseconds: i64) void {
        _ = now_ns.fetchAdd(milliseconds * std.time.ns_per_ms, .acq_rel);
    }
    fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
        return .{ .nanoseconds = now_ns.load(.acquire) };
    }
    fn sleep(_: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        _ = waits.fetchAdd(1, .acq_rel);
        if (!advances.load(.acquire)) return std.Io.Timeout.sleep(.{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } }, std.testing.io);
        _ = now_ns.fetchAdd(@intCast(timeout.duration.raw.nanoseconds), .acq_rel);
    }
};

test "a call's deadline either passes or moves, and a call out of time or stopped gets no more" {
    const ms = std.time.ns_per_ms;
    // Moved first: the old deadline ends nothing, the new one does.
    var moved: Call = .{ .cancellation = .{}, .deadline_ns = 100 * ms, .io = std.testing.io };
    try std.testing.expect(moved.extendAt(90 * ms, 50));
    try std.testing.expect(!moved.expireAt(100 * ms));
    try std.testing.expect(!moved.expireAt(140 * ms - 1));
    try std.testing.expect(moved.expireAt(140 * ms));
    try std.testing.expect(!moved.extendAt(120 * ms, 50));
    // Passed first, whether or not the watchdog has seen it yet.
    var passed: Call = .{ .cancellation = .{}, .deadline_ns = 100 * ms, .io = std.testing.io };
    try std.testing.expect(!passed.extendAt(100 * ms, 50));
    try std.testing.expectEqual(@as(i96, 100 * ms), passed.deadline_ns);
    try std.testing.expect(passed.expireAt(100 * ms));
    try std.testing.expect(!passed.extendAt(99 * ms, 50));
    // More time than the window is left as it is.
    var early: Call = .{ .cancellation = .{}, .deadline_ns = 100 * ms, .io = std.testing.io };
    try std.testing.expect(early.extendAt(10 * ms, 50));
    try std.testing.expectEqual(@as(i96, 100 * ms), early.deadline_ns);
    // Stopped: no more time, and it did not run out either.
    var stopped: Call = .{ .cancellation = .{}, .deadline_ns = 100 * ms, .io = std.testing.io };
    stopped.cancellation.request();
    try std.testing.expect(!stopped.extendAt(10 * ms, 50));
    try std.testing.expect(!stopped.expireAt(100 * ms));
    try std.testing.expect(stopped.stopped() and !stopped.timedOut());
}

test "the watchdog leaves a call its extended time and ends it at the new deadline" {
    const io = ManualClock.start(false);
    var call: Call = .{ .cancellation = .{}, .deadline_ns = 0, .io = io };
    call.deadline_ns = call.now() + 100 * std.time.ns_per_ms;
    const watchdog = try std.Thread.spawn(.{}, Call.watchdog, .{&call});
    // It has seen the old deadline before that is moved.
    while (ManualClock.waits.load(.acquire) == 0) std.Thread.yield() catch {};
    ManualClock.advance(90);
    try std.testing.expect(call.extendAt(call.now(), 1_000));
    // Past the old deadline: the watchdog looks again and again.
    ManualClock.advance(500);
    const seen = ManualClock.waits.load(.acquire);
    while (ManualClock.waits.load(.acquire) < seen + 3 and !call.cancellation.isRequested()) std.Thread.yield() catch {};
    try std.testing.expect(!call.cancellation.isRequested());
    try std.testing.expect(!call.timedOut());
    ManualClock.advance(500);
    watchdog.join();
    try std.testing.expect(call.cancellation.isRequested());
    try std.testing.expect(call.timedOut() and !call.stopped());
}

test "a generated picture is downloaded, again when the transfer fails, and never generated again" {
    const allocator = std.testing.allocator;
    const png = @embedFile("testdata/generated.png");
    const address = "https://pictures.example.test/out/a.png?Expires=1&Signature=synthetic-signature";
    const Reply = union(enum) { body: struct { u16, []const u8 }, failed: http.Error, stop, late };
    const Fixture = struct {
        replies: []const Reply,
        generated_after_ms: i64,
        posts: usize = 0,
        gets: usize = 0,
        writes: usize = 0,
        call: *Call = undefined,
        fn fetch(context: ?*anyopaque, request: http.HttpRequest, _: *const http.Cancellation, buffer: []u8) http.Error!http.Response {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (request.method == .post) {
                self.posts += 1;
                ManualClock.advance(self.generated_after_ms);
                const body = "{\"data\":[{\"b64_json\":\"\",\"url\":\"" ++ address ++ "\"}]}";
                @memcpy(buffer[0..body.len], body);
                return .{ .status = 200, .body = buffer[0..body.len] };
            }
            // Nothing the caller holds goes to whoever serves the picture.
            std.testing.expectEqualStrings(address, request.url) catch return error.Unexpected;
            std.testing.expectEqual(@as(usize, 0), request.headers.len) catch return error.Unexpected;
            std.testing.expectEqual(@as(usize, 0), request.body.len) catch return error.Unexpected;
            const reply = self.replies[@min(self.gets, self.replies.len - 1)];
            self.gets += 1;
            switch (reply) {
                .body => |answer| {
                    if (answer[1].len > buffer.len) return error.ResponseTooLarge;
                    @memcpy(buffer[0..answer[1].len], answer[1]);
                    return .{ .status = answer[0], .body = buffer[0..answer[1].len] };
                },
                .failed => |err| return err,
                .stop => {
                    self.call.cancellation.request();
                    return error.Cancelled;
                },
                .late => {
                    // As the watchdog ends it while it reads.
                    ManualClock.advance(20_000);
                    self.call.expired.store(true, .release);
                    self.call.cancellation.request();
                    return error.Cancelled;
                },
            }
        }
        fn output(context: *anyopaque, bytes: []const u8, format: Format, _: *const http.Cancellation) OutputResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.writes += 1;
            std.testing.expectEqualSlices(u8, png, bytes) catch return .{ .failed = .{ .code = .write_failed } };
            return .{ .saved = Receipt.init("generated-images/downloaded.png", bytes.len, format) catch unreachable };
        }
    };
    const Case = struct {
        replies: []const Reply,
        gets: usize,
        outcome: union(enum) { saved, failed: Failure },
        reason: ?Reason = null,
        status: ?u16 = null,
        transport: ?TransportError = null,
        /// How long the generation took, of a call given 10 s in all.
        generated_after_ms: i64 = 100,
        image_bytes: usize = 64 * 1024,
    };
    const good: Reply = .{ .body = .{ 200, png } };
    const lost: Reply = .{ .failed = error.ReadFailed };
    const refused_xml = "<Error><Code>AccessDenied</Code></Error>";
    for ([_]Case{
        .{ .replies = &.{good}, .gets = 1, .outcome = .saved, .status = 200 },
        .{ .replies = &.{good}, .gets = 1, .outcome = .saved, .status = 200, .image_bytes = png.len },
        // Broken off, busy, or no connection: again, up to three times.
        .{ .replies = &.{ lost, good }, .gets = 2, .outcome = .saved, .status = 200 },
        .{ .replies = &.{ .{ .body = .{ 429, "" } }, .{ .body = .{ 503, "busy" } }, .{ .failed = error.ConnectFailed }, good }, .gets = 4, .outcome = .saved, .status = 200 },
        .{ .replies = &.{ .{ .failed = error.WriteFailed }, .{ .failed = error.DnsFailed }, .{ .failed = error.TlsFailed }, good }, .gets = 4, .outcome = .saved, .status = 200 },
        .{ .replies = &.{lost}, .gets = 4, .outcome = .{ .failed = .download_failed }, .transport = .read },
        .{ .replies = &.{ lost, .{ .body = .{ 502, "" } } }, .gets = 4, .outcome = .{ .failed = .download_failed }, .status = 502 },
        // Any other answer is final, a redirect included.
        .{ .replies = &.{.{ .body = .{ 403, refused_xml } }}, .gets = 1, .outcome = .{ .failed = .download_failed }, .status = 403 },
        .{ .replies = &.{.{ .body = .{ 404, refused_xml } }}, .gets = 1, .outcome = .{ .failed = .download_failed }, .status = 404 },
        .{ .replies = &.{.{ .body = .{ 302, "" } }}, .gets = 1, .outcome = .{ .failed = .download_failed }, .status = 302 },
        .{ .replies = &.{.{ .body = .{ 206, png } }}, .gets = 1, .outcome = .{ .failed = .download_failed }, .status = 206 },
        .{ .replies = &.{.{ .failed = error.InvalidHttp }}, .gets = 1, .outcome = .{ .failed = .download_failed }, .transport = .other },
        .{ .replies = &.{.{ .failed = error.ResourceLimit }}, .gets = 1, .outcome = .{ .failed = .download_failed }, .transport = .other },
        // What arrived is no picture this client takes, or too large.
        .{ .replies = &.{.{ .body = .{ 200, "<html>not a picture</html>" } }}, .gets = 1, .outcome = .{ .failed = .unsupported_output }, .status = 200 },
        .{ .replies = &.{.{ .body = .{ 200, png[0 .. png.len - 1] } }}, .gets = 1, .outcome = .{ .failed = .invalid_response }, .status = 200 },
        .{ .replies = &.{good}, .gets = 1, .outcome = .{ .failed = .invalid_response }, .status = 200, .image_bytes = png.len - 1 },
        .{ .replies = &.{good}, .gets = 1, .outcome = .{ .failed = .invalid_response }, .image_bytes = png.len - 2 },
        // Stopped: as for every call stopped once sent.
        .{ .replies = &.{.stop}, .gets = 1, .outcome = .{ .failed = .outcome_unknown } },
        .{ .replies = &.{ lost, .stop }, .gets = 2, .outcome = .{ .failed = .outcome_unknown } },
        .{ .replies = &.{.late}, .gets = 1, .outcome = .{ .failed = .download_failed }, .reason = .timeout },
        // A slow generation leaves 1 ms, and its download still gets its
        // window: enough here for the waits of 1, 2 and 4 s.
        .{ .replies = &.{ lost, lost, lost, good }, .gets = 4, .outcome = .saved, .status = 200, .generated_after_ms = 9_999 },
        // Out of time before the address arrived: not downloaded.
        .{ .replies = &.{good}, .gets = 0, .outcome = .{ .failed = .download_failed }, .reason = .timeout, .status = 200, .generated_after_ms = 10_000 },
    }) |case| {
        var fixture: Fixture = .{ .replies = case.replies, .generated_after_ms = case.generated_after_ms };
        const transport: http.Transport = .{ .context = &fixture, .perform_fn = Fixture.fetch };
        var binding = try OwnedBinding.init(allocator, .{ .endpoint = "https://images.example.test/v1/images/generations", .source = "fixture-source", .model = "fixture-image", .credential = "synthetic-image-key", .output = .{ .context = &fixture, .commit_fn = Fixture.output } });
        defer binding.deinit(allocator);
        var call: Call = .{ .cancellation = http.Cancellation.init(transport), .deadline_ns = 0, .io = ManualClock.start(true) };
        call.deadline_ns = call.now() + 10 * std.time.ns_per_s;
        fixture.call = &call;
        const outcome = perform(allocator, transport, &binding, .{ .prompt = "red pixel" }, .{ .image_bytes = case.image_bytes, .download_ms = 8_000 }, &call);
        switch (case.outcome) {
            .saved => try std.testing.expectEqual(png.len, outcome.saved.size_bytes),
            .failed => |failure| try std.testing.expectEqual(failure, outcome.failed),
        }
        try std.testing.expectEqual(@as(usize, 1), fixture.posts);
        try std.testing.expectEqual(case.gets, fixture.gets);
        try std.testing.expectEqual(case.gets, call.downloads);
        try std.testing.expectEqual(@as(usize, if (case.outcome == .saved) 1 else 0), fixture.writes);
        try std.testing.expectEqual(case.reason, call.reason);
        try std.testing.expectEqual(case.status, call.http_status);
        try std.testing.expectEqual(case.transport, call.transport_error);
        try std.testing.expectEqual(@as(?AnsweredWith, .https_url), call.answered_with);
        // Generated and perhaps charged, whatever became of the download.
        try std.testing.expect(call.sent);
    }
}

test "a refused address is never requested and a generation held back for concurrency gets no more time" {
    const limited = "{\"error\":{\"code\":\"concurrency_limited\"}}";
    const Fixture = struct {
        status: u16,
        body: []const u8,
        posts: usize = 0,
        fn fetch(context: ?*anyopaque, request: http.HttpRequest, _: *const http.Cancellation, buffer: []u8) http.Error!http.Response {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (request.method != .post) @panic("a refused address was requested");
            self.posts += 1;
            @memcpy(buffer[0..self.body.len], self.body);
            return .{ .status = self.status, .body = buffer[0..self.body.len] };
        }
        fn output(_: *anyopaque, _: []const u8, _: Format, _: *const http.Cancellation) OutputResult {
            @panic("no image arrives");
        }
    };
    for ([_]struct { Fixture, Failure, ?Reason, ?AnsweredWith }{
        .{ .{ .status = 200, .body = "{\"data\":[{\"url\":\"http://pictures.example.test/a.png\"}]}" }, .unsupported_output, null, .http_url },
        .{ .{ .status = 200, .body = "{\"data\":[{\"url\":\"https://user:secret@pictures.example.test/a.png\"}]}" }, .unsupported_output, null, .refused_url },
        .{ .{ .status = 429, .body = limited }, .not_sent, .timeout, null },
    }) |case| {
        var fixture = case[0];
        const transport: http.Transport = .{ .context = &fixture, .perform_fn = Fixture.fetch };
        var binding = try OwnedBinding.init(std.testing.allocator, .{ .endpoint = "https://images.example.test/v1/images/generations", .source = "fixture-source", .model = "fixture-image", .credential = "synthetic-image-key", .output = .{ .context = &fixture, .commit_fn = Fixture.output } });
        defer binding.deinit(std.testing.allocator);
        var call: Call = .{ .cancellation = http.Cancellation.init(transport), .deadline_ns = 0, .io = ManualClock.start(true) };
        const deadline_ns = call.now() + 10 * std.time.ns_per_s;
        call.deadline_ns = deadline_ns;
        const outcome = perform(std.testing.allocator, transport, &binding, .{ .prompt = "red pixel" }, .{}, &call);
        try std.testing.expectEqual(case[1], outcome.failed);
        try std.testing.expectEqual(case[2], call.reason);
        try std.testing.expectEqual(case[3], call.answered_with);
        try std.testing.expectEqual(@as(u8, 0), call.downloads);
        try std.testing.expectEqual(deadline_ns, call.deadline_ns);
        // Sent at 0, 1, 3 and 7 s; the next would be past the deadline.
        try std.testing.expectEqual(@as(usize, if (case[1] == .not_sent) 4 else 1), fixture.posts);
    }
}

test "gateway refusals name the reason the user can act on and nothing else" {
    const body = struct {
        fn of(comptime code: []const u8) []const u8 {
            return "{\"error\":{\"type\":\"" ++ code ++ "\",\"code\":\"" ++ code ++ "\",\"message\":\"可用余额不足\"}}";
        }
    }.of;
    try std.testing.expectEqual(Reason.insufficient_balance, rejectionReason(402, body("insufficient_balance")).?);
    try std.testing.expectEqual(Reason.quota_exhausted, rejectionReason(402, body("key_quota_exhausted")).?);
    try std.testing.expectEqual(Reason.content_rejected, rejectionReason(400, "{\"error\":{\"message\":\"the prompt was rejected by the image model's safety system\",\"type\":\"invalid_request_error\",\"code\":\"content_policy_violation\"}}").?);
    for ([_]struct { u16, []const u8 }{
        .{ 402, body("payment_required") },
        .{ 400, body("insufficient_balance") },
        .{ 429, body("concurrency_limited") },
        .{ 400, body("unsupported_content") },
        .{ 403, body("content_policy_violation") },
        .{ 402, "{\"error\":{\"code\":null}}" },
        .{ 402, "insufficient_balance" },
        .{ 402, "{\"error\":\"insufficient_balance\"}" },
    }) |case| try std.testing.expectEqual(@as(?Reason, null), rejectionReason(case[0], case[1]));
    try std.testing.expect(concurrencyLimited(429, body("concurrency_limited")));
    try std.testing.expect(!concurrencyLimited(429, body("rate_limited")));
    try std.testing.expect(!concurrencyLimited(429, "synthetic-image-key"));
    try std.testing.expect(!concurrencyLimited(503, body("concurrency_limited")));
    var waits: [6]i96 = undefined;
    for (&waits, 0..) |*wait, refusals| wait.* = production_limits.retryDelayNs(@intCast(refusals));
    try std.testing.expectEqualSlices(i96, &.{ 1, 2, 4, 8, 10, 10 }, &.{
        @divExact(waits[0], std.time.ns_per_s), @divExact(waits[1], std.time.ns_per_s), @divExact(waits[2], std.time.ns_per_s),
        @divExact(waits[3], std.time.ns_per_s), @divExact(waits[4], std.time.ns_per_s), @divExact(waits[5], std.time.ns_per_s),
    });
    try std.testing.expectEqual(production_limits.retryDelayNs(9), production_limits.retryDelayNs(std.math.maxInt(u32)));
}

test "a concurrency refusal is sent again unsent until it succeeds, and nothing else is" {
    const png = @embedFile("testdata/generated.png");
    var encoded: [std.base64.standard.Encoder.calcSize(png.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded, png);
    const success = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .data = .{.{ .b64_json = &encoded }} }, .{});
    defer std.testing.allocator.free(success);
    const limited = "{\"error\":{\"type\":\"concurrency_limited\",\"code\":\"concurrency_limited\",\"message\":\"该授权的并发已达上限，请稍后重试\"}}";
    const Answer = struct { u16, []const u8 };
    const Fixture = struct {
        answers: []const Answer,
        success: []const u8,
        requests: usize = 0,
        writes: usize = 0,
        /// Stops the call once this many requests were answered.
        stop_after: ?usize = null,
        call: ?*Call = null,
        fn fetch(context: ?*anyopaque, _: http.HttpRequest, _: *const http.Cancellation, buffer: []u8) http.Error!http.Response {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            defer self.requests += 1;
            if (self.stop_after) |count| if (self.requests + 1 == count) self.call.?.cancellation.request();
            const status, const body = if (self.requests < self.answers.len) self.answers[self.requests] else Answer{ 200, self.success };
            @memcpy(buffer[0..body.len], body);
            return .{ .status = status, .body = buffer[0..body.len] };
        }
        fn output(context: *anyopaque, bytes: []const u8, format: Format, _: *const http.Cancellation) OutputResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.writes += 1;
            return .{ .saved = Receipt.init("generated-images/retried.png", bytes.len, format) catch unreachable };
        }
    };
    const Case = struct {
        images: []const InputImage = &.{},
        answers: []const Answer,
        requests: usize,
        outcome: union(enum) { saved, failed: Failure },
        reason: ?Reason = null,
        status: u16,
        stop_after: ?usize = null,
        deadline_ms: ?u32 = null,
    };
    const limits: Limits = .{ .retry_delay_ms = 1 };
    for ([_]Case{
        // Refused twice for concurrency, then answered: sent three times.
        .{ .answers = &.{ .{ 429, limited }, .{ 429, limited } }, .requests = 3, .outcome = .saved, .status = 200 },
        // Every other refusal ends the call at once.
        .{ .answers = &.{.{ 429, "{\"error\":{\"code\":\"rate_limited\"}}" }}, .requests = 1, .outcome = .{ .failed = .provider_rejected }, .status = 429 },
        .{ .answers = &.{.{ 402, "{\"error\":{\"code\":\"insufficient_balance\"}}" }}, .requests = 1, .outcome = .{ .failed = .provider_rejected }, .reason = .insufficient_balance, .status = 402 },
        .{ .answers = &.{.{ 402, "{\"error\":{\"code\":\"key_quota_exhausted\"}}" }}, .requests = 1, .outcome = .{ .failed = .provider_rejected }, .reason = .quota_exhausted, .status = 402 },
        .{ .answers = &.{.{ 400, "{\"error\":{\"code\":\"content_policy_violation\"}}" }}, .requests = 1, .outcome = .{ .failed = .provider_rejected }, .reason = .content_rejected, .status = 400 },
        // Only a call that sent pictures learns that the model takes none.
        .{ .images = &.{.{ .format = .png, .bytes = png }}, .answers = &.{.{ 400, "{\"error\":{\"code\":\"unsupported_content\"}}" }}, .requests = 1, .outcome = .{ .failed = .provider_rejected }, .reason = .images_unsupported, .status = 400 },
        .{ .answers = &.{.{ 400, "{\"error\":{\"code\":\"unsupported_content\"}}" }}, .requests = 1, .outcome = .{ .failed = .provider_rejected }, .status = 400 },
        .{ .answers = &.{.{ 503, limited }}, .requests = 1, .outcome = .{ .failed = .provider_rejected }, .status = 503 },
        // Stopped between refusals: nothing was sent.
        .{ .answers = &.{ .{ 429, limited }, .{ 429, limited } }, .requests = 2, .outcome = .{ .failed = .cancelled }, .status = 429, .stop_after = 2 },
        // Attempts at 0, 1, 3, 7, 15 and 25 ms. The next wait hits 30 ms.
        .{ .answers = &([_]Answer{.{ 429, limited }} ** 6), .requests = 6, .outcome = .{ .failed = .not_sent }, .reason = .timeout, .status = 429, .deadline_ms = 30 },
    }) |case| {
        var fixture: Fixture = .{ .answers = case.answers, .success = success, .stop_after = case.stop_after };
        const transport: http.Transport = .{ .context = &fixture, .perform_fn = Fixture.fetch };
        var binding = try OwnedBinding.initForTesting(std.testing.allocator, .{ .endpoint = "http://127.0.0.1:1/v1/images/generations", .source = "fixture-source", .model = "fixture-image", .credential = "synthetic-image-key", .output = .{ .context = &fixture, .commit_fn = Fixture.output } });
        defer binding.deinit(std.testing.allocator);
        const io = ManualClock.start(true);
        const now = std.Io.Timestamp.now(io, .awake).nanoseconds;
        var call: Call = .{
            .cancellation = http.Cancellation.init(transport),
            .deadline_ns = now + @as(i96, case.deadline_ms orelse 10_000) * std.time.ns_per_ms,
            .io = io,
        };
        fixture.call = &call;
        const outcome = perform(std.testing.allocator, transport, &binding, .{ .prompt = "red pixel", .images = case.images }, limits, &call);
        switch (case.outcome) {
            .saved => try std.testing.expectEqual(png.len, outcome.saved.size_bytes),
            .failed => |failure| try std.testing.expectEqual(failure, outcome.failed),
        }
        try std.testing.expectEqual(case.requests, fixture.requests);
        try std.testing.expectEqual(case.reason, call.reason);
        try std.testing.expectEqual(@as(?u16, case.status), call.http_status);
        // A refusal for concurrency leaves nothing sent; any other answer may be charged.
        try std.testing.expectEqual(case.outcome == .saved or case.outcome.failed == .provider_rejected, call.sent);
        try std.testing.expectEqual(@as(usize, if (case.outcome == .saved) 1 else 0), fixture.writes);
    }
}

test "an unknown outcome is a timeout unless the Run stopped the call" {
    const Fixture = struct {
        fn fetch(_: ?*anyopaque, _: http.HttpRequest, token: *const http.Cancellation, _: []u8) http.Error!http.Response {
            // Sent, and the answer lost, or stopped while it was awaited.
            if (token.isRequested()) return error.Cancelled;
            return error.ReadFailed;
        }
        fn output(_: *anyopaque, _: []const u8, _: Format, _: *const http.Cancellation) OutputResult {
            @panic("no image arrives");
        }
    };
    var context: u8 = 0;
    const transport: http.Transport = .{ .context = &context, .perform_fn = Fixture.fetch };
    var binding = try OwnedBinding.initForTesting(std.testing.allocator, .{ .endpoint = "http://127.0.0.1:1/v1/images/generations", .source = "fixture-source", .model = "fixture-image", .credential = "synthetic-image-key", .output = .{ .context = &context, .commit_fn = Fixture.output } });
    defer binding.deinit(std.testing.allocator);
    for ([_]enum { lost, expired, stopped }{ .lost, .expired, .stopped }) |case| {
        var call: Call = .{ .cancellation = http.Cancellation.init(transport), .deadline_ns = 0, .io = std.testing.io };
        const outcome = switch (case) {
            .lost => perform(std.testing.allocator, transport, &binding, .{ .prompt = "red pixel" }, .{}, &call),
            .expired, .stopped => stopped: {
                // What remains once the request is out: the answer is lost.
                call.sent = true;
                if (case == .expired) call.expired.store(true, .release);
                call.cancellation.request();
                break :stopped call.unknown();
            },
        };
        try std.testing.expectEqual(Failure.outcome_unknown, outcome.failed);
        try std.testing.expectEqual(@as(?Reason, if (case == .stopped) null else .timeout), call.reason);
    }
}
