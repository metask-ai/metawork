//! Model-facing GenerateVideo contract. The Run supplies the execution effect.
const std = @import("std");
const delivery = @import("agent_present_files");
const http = @import("agent_http_transport");
const images = @import("image_generation.zig");

pub const name = "GenerateVideo";
pub const description = "Generate one new MP4 video from a prompt and save it in the current workspace. The video appears in the conversation after a successful save. The saved video becomes a result of this turn automatically. If it is material for another file, present that other file instead. After submission, the remote job may complete and be charged even if the local call fails or stops. Do not automatically submit another generation after a failure.";
pub const schema =
    \\{"type":"object","properties":{"prompt":{"type":"string","description":"Describe the requested video."}},"required":["prompt"],"additionalProperties":false}
;

pub const max_prompt_bytes = 16 * 1024;
pub const max_arguments_bytes = max_prompt_bytes * 6 + 64;
pub const result_bytes = delivery.Receipt.max_path_bytes * 6 + 128;
pub const max_file_bytes = 64 * 1024 * 1024;
pub const timeout_ns = 11 * 60 * std.time.ns_per_s;
/// DNS, TCP and TLS share at most 15 s of each request's budget.
const connect_timeout_ms: u32 = 15_000;
/// Content requests after the first, once the job has completed. The waits
/// before them start at the status-query interval and double up to its cap:
/// 5, 10 and 20 s by default, 35 s in all, room for a video the gateway
/// reports complete a few seconds before it can serve it.
pub const max_download_retries = 3;

/// What the last content request of a call got, for the Host's failure
/// record: its HTTP status when a response came back, the class of the
/// transport error that failed it, and how many requests were made. It never
/// holds the URL or anything signed in it.
pub const DownloadEvidence = struct {
    attempts: u8 = 0,
    http_status: ?u16 = null,
    transport_error: ?TransportError = null,
};
pub const TransportError = enum { dns, connect, tls, write, read, other };

/// The Run owner retains the immutable strings and effect contexts through
/// callback quiescence. Credentials are copied into one request at a time.
pub const Input = struct {
    endpoint: []const u8,
    /// Models execution source; isolates connection reuse only.
    source: []const u8,
    model: []const u8,
    credential: images.CredentialReader,
    transport: http.Transport,
    output: Output,
    poll_interval_ms: u32 = 5_000,
    max_poll_backoff_ms: u32 = 30_000,
    /// The first wait before submitting again after the gateway refused the
    /// job for concurrency; the waits double up to ten times this.
    retry_delay_ms: u32 = 1_000,

    pub fn validate(self: Input) !void {
        try images.validateEndpoint(self.endpoint);
        if (self.poll_interval_ms == 0 or self.poll_interval_ms > self.max_poll_backoff_ms) return error.InvalidBinding;
        if (self.retry_delay_ms == 0 or self.retry_delay_ms > 1_000) return error.InvalidBinding;
        if (!std.mem.endsWith(u8, self.endpoint, "/v1/videos") or self.model.len == 0 or self.model.len > 512 or
            !std.unicode.utf8ValidateSlice(self.model)) return error.InvalidBinding;
    }
};

pub const Output = struct {
    context: *anyopaque,
    commit_fn: *const fn (*anyopaque, *std.Io.Reader, ?u64, *const http.Cancellation) Outcome,
};

pub const Receipt = struct {
    path: [delivery.Receipt.max_path_bytes]u8 = @splat(0),
    path_len: usize,
    size_bytes: u64,

    pub fn init(path: []const u8, size_bytes: u64) !Receipt {
        try validateFile(path, size_bytes);
        var receipt: Receipt = .{ .path_len = path.len, .size_bytes = size_bytes };
        @memcpy(receipt.path[0..path.len], path);
        return receipt;
    }

    fn validate(self: *const Receipt) !void {
        if (self.path_len > self.path.len) return error.InvalidReceipt;
        try validateFile(self.path[0..self.path_len], self.size_bytes);
    }

    pub fn pathView(self: *const Receipt) []const u8 {
        return self.path[0..self.path_len];
    }

    fn validateFile(path: []const u8, size_bytes: u64) !void {
        if (size_bytes == 0 or size_bytes > max_file_bytes or !std.mem.endsWith(u8, path, ".mp4")) return error.InvalidReceipt;
        delivery.validatePath(path) catch return error.InvalidReceipt;
    }
};

pub const Failure = union(enum) {
    invalid_arguments,
    unavailable,
    capacity,
    cancelled,
    not_sent,
    outcome_unknown,
    provider_rejected,
    invalid_response,
    download_failed,
    output_failed: enum { filesystem, resource, link_closed },
    cleanup_incomplete,

    pub fn origin(self: Failure) @import("metawork_log_contract").Origin {
        return switch (self) {
            .invalid_arguments, .cancelled => .user,
            .capacity => .internal,
            .provider_rejected, .invalid_response => .external_service,
            .output_failed => |source| switch (source) {
                .filesystem => .environment,
                .resource => .internal,
                .link_closed => .unknown,
            },
            .cleanup_incomplete => .environment,
            .download_failed, .outcome_unknown, .not_sent, .unavailable => .unknown,
        };
    }
};
pub const Outcome = union(enum) { saved: Receipt, failed: Failure };

const JsonText = struct {
    value: []const u8,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !JsonText {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return .{ .value = try std.json.innerParse([]const u8, allocator, source, options) };
    }
};

pub fn prompt(allocator: std.mem.Allocator, arguments: []const u8) ![]u8 {
    if (arguments.len > max_arguments_bytes) return error.InvalidArguments;
    const parsed = std.json.parseFromSlice(struct { prompt: JsonText }, allocator, arguments, .{
        .duplicate_field_behavior = .@"error",
        .max_value_len = max_prompt_bytes,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidArguments;
    defer parsed.deinit();
    const value = parsed.value.prompt.value;
    if (value.len > max_prompt_bytes or std.mem.trim(u8, value, " \r\n\t").len == 0 or
        !std.unicode.utf8ValidateSlice(value)) return error.InvalidArguments;
    return allocator.dupe(u8, value);
}

/// A failure names its `reason` beside its status when it has one.
pub fn result(buffer: []u8, outcome: Outcome, reason: ?images.Reason) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    switch (outcome) {
        .saved => |*receipt| {
            try receipt.validate();
            try std.json.Stringify.value(.{
                .status = "saved",
                .path = receipt.path[0..receipt.path_len],
                .media_type = "video/mp4",
                .size_bytes = receipt.size_bytes,
            }, .{}, &writer);
        },
        .failed => |failure| try std.json.Stringify.value(.{
            .status = @tagName(failure),
            .reason = if (reason) |value| @tagName(value) else null,
        }, .{ .emit_null_optional_fields = false }, &writer),
    }
    return writer.buffered();
}

const max_id_bytes = 256;
const max_json_bytes = 64 * 1024;
const TaskState = enum { pending, complete, failed };
const Task = struct {
    id: [max_id_bytes]u8 = undefined,
    id_len: usize,
    state: TaskState,

    fn decode(allocator: std.mem.Allocator, body: []const u8) !Task {
        const parsed = try std.json.parseFromSlice(struct { id: ?JsonText = null, task_id: ?JsonText = null, status: JsonText }, allocator, body, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const value = parsed.value;
        const explicit_id = if (value.task_id) |task_id| task_id.value else "";
        const id = if (explicit_id.len > 0) explicit_id else (value.id orelse return error.InvalidTask).value;
        if (id.len == 0 or id.len > max_id_bytes) return error.InvalidTask;
        for (id) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidTask;
        const state = std.StaticStringMap(TaskState).initComptime(.{
            .{ "queued", .pending },     .{ "in_progress", .pending }, .{ "pending", .pending }, .{ "running", .pending },
            .{ "completed", .complete }, .{ "succeeded", .complete },  .{ "failed", .failed },   .{ "cancelled", .failed },
            .{ "canceled", .failed },    .{ "error", .failed },        .{ "expired", .failed },
        }).get(value.status.value) orelse return error.InvalidTask;
        var task: Task = .{ .id_len = id.len, .state = state };
        @memcpy(task.id[0..id.len], id);
        return task;
    }

    fn idView(self: *const Task) []const u8 {
        return self.id[0..self.id_len];
    }
};

fn request(input: Input, call: *images.Call, endpoint: []const u8, body: []const u8, buffer: []u8, stream: ?http.ResponseStream) !http.Response {
    if (call.cancellation.isRequested()) return error.Cancelled;
    var auth: [7 + 4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &auth);
    const len = input.credential.read_fn(input.credential.context, auth[7..]) orelse return error.CredentialUnavailable;
    if (len == 0 or len > auth.len - 7 or std.mem.indexOfAny(u8, auth[7..][0..len], "\r\n\x00") != null)
        return error.CredentialUnavailable;
    const token = std.mem.trim(u8, auth[7..][0..len], " \t");
    if (token.len == 0) return error.CredentialUnavailable;
    std.mem.copyForwards(u8, auth[7..][0..token.len], token);
    @memcpy(auth[0..7], "Bearer ");
    if (call.cancellation.isRequested()) return error.Cancelled;
    const attempt = input.transport.performWithEvidence(.{
        .url = endpoint,
        .require_identity_encoding = true,
        .method = if (body.len == 0) .get else .post,
        .headers = &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Accept", .value = if (stream == null) "application/json" else "video/mp4" },
            .{ .name = "Authorization", .value = auth[0 .. 7 + token.len], .sensitive = true },
        },
        .body = body,
        .stream = stream,
        .connect_timeout_ms = connect_timeout_ms,
        .idle_timeout_ms = timeout_ns / std.time.ns_per_ms,
        .source = input.source,
    }, &call.cancellation, buffer);
    if (body.len != 0) call.sent = attempt.evidence.send == .may_have_been_sent;
    return attempt.outcome;
}

/// Sets `call.reason` beside the outcome: a call the deadline ended timed
/// out, and so did one that lost track of a submitted job, unless the Run
/// stopped it.
pub fn perform(allocator: std.mem.Allocator, input: Input, value: []const u8, call: *images.Call, evidence: *DownloadEvidence) Outcome {
    const outcome = submit(allocator, input, value, call, evidence);
    if (outcome == .failed and call.reason == null and (call.timedOut() or
        (outcome.failed == .outcome_unknown and !call.stopped()))) call.reason = .timeout;
    return outcome;
}

fn submit(allocator: std.mem.Allocator, input: Input, value: []const u8, call: *images.Call, evidence: *DownloadEvidence) Outcome {
    const body = std.json.Stringify.valueAlloc(allocator, .{
        .model = input.model,
        .input = .{ .prompt = value },
        // Written for seedance-2.0-fast, the default Metask video model:
        // 4-15 s, 480p or 720p as its catalog spells them, no audio output.
        .parameters = .{ .duration = @as(u8, 5), .resolution = "720p", .ratio = "16:9" },
    }, .{}) catch return .{ .failed = .capacity };
    defer allocator.free(body);
    const buffer = allocator.alloc(u8, max_json_bytes) catch return .{ .failed = .capacity };
    defer {
        std.crypto.secureZero(u8, buffer);
        allocator.free(buffer);
    }
    // A job the gateway refused for concurrency reached no provider: it is
    // submitted again until the call is stopped or out of time.
    var refusals: u32 = 0;
    const created = while (true) {
        const response = request(input, call, input.endpoint, body, buffer, null) catch |err| return .{ .failed = if (call.sent) .outcome_unknown else switch (err) {
            error.Cancelled => if (call.stopped()) .cancelled else .not_sent,
            error.CredentialUnavailable => .unavailable,
            else => .not_sent,
        } };
        if (!images.concurrencyLimited(response.status, response.body)) break response;
        call.sent = false;
        if (!call.pause(images.concurrencyRetryDelayNs(input.retry_delay_ms, refusals))) return .{ .failed = if (call.stopped()) .cancelled else .not_sent };
        refusals +|= 1;
    };
    call.reason = images.rejectionReason(created.status, created.body);
    switch (created.status) {
        200...299 => {},
        400, 401, 403, 404, 422, 429 => return .{ .failed = .provider_rejected },
        else => return .{ .failed = .outcome_unknown },
    }
    const initial = Task.decode(allocator, created.body) catch return .{ .failed = .outcome_unknown };
    var url_buffer: [2048 + 1 + max_id_bytes + "/content".len]u8 = undefined;
    const query_url = std.fmt.bufPrint(&url_buffer, "{s}/{s}", .{ input.endpoint, initial.idView() }) catch unreachable;
    var state = initial.state;
    const poll_interval_ns = @as(i96, input.poll_interval_ms) * std.time.ns_per_ms;
    const max_poll_backoff_ns = @as(i96, input.max_poll_backoff_ms) * std.time.ns_per_ms;
    var interval_ns = poll_interval_ns;
    while (state == .pending) {
        if (!call.pause(interval_ns)) return .{ .failed = .outcome_unknown };
        const queried = request(input, call, query_url, &.{}, buffer, null) catch |err| switch (err) {
            error.DnsFailed, error.ConnectFailed, error.TlsFailed, error.WriteFailed, error.ReadFailed => {
                interval_ns = @min(interval_ns * 2, max_poll_backoff_ns);
                continue;
            },
            else => return .{ .failed = .outcome_unknown },
        };
        if (queried.status == 429 or (queried.status >= 500 and queried.status <= 599)) {
            interval_ns = @min(interval_ns * 2, max_poll_backoff_ns);
            continue;
        }
        if (queried.status != 200) return .{ .failed = .outcome_unknown };
        const task = Task.decode(allocator, queried.body) catch return .{ .failed = .outcome_unknown };
        if (!std.mem.eql(u8, initial.idView(), task.idView())) return .{ .failed = .outcome_unknown };
        state = task.state;
        interval_ns = poll_interval_ns;
    }
    if (state == .failed) return .{ .failed = .provider_rejected };
    @memcpy(url_buffer[query_url.len..][0.."/content".len], "/content");
    const content_url = url_buffer[0 .. query_url.len + "/content".len];
    // The job is done and charged; reading it again creates and charges
    // nothing. Read again while the gateway may still be preparing the video,
    // is busy, or the connection failed; stop at anything else.
    interval_ns = poll_interval_ns;
    var retries: usize = 0;
    while (true) {
        switch (download(input, call, content_url, evidence)) {
            .done => |outcome| return outcome,
            .again => {},
        }
        if (retries == max_download_retries) return .{ .failed = .download_failed };
        retries += 1;
        if (!call.pause(interval_ns)) {
            return .{ .failed = if (call.deadlinePassed()) .download_failed else .cancelled };
        }
        interval_ns = @min(interval_ns * 2, max_poll_backoff_ns);
    }
}

const DownloadAttempt = union(enum) { done: Outcome, again };

fn download(input: Input, call: *images.Call, url: []const u8, evidence: *DownloadEvidence) DownloadAttempt {
    var receiver: Download = .{ .output = input.output, .cancellation = &call.cancellation };
    evidence.* = .{ .attempts = evidence.attempts +| 1 };
    const response = request(input, call, url, &.{}, &.{}, .{ .context = &receiver, .receive_fn = Download.receive }) catch |err| {
        // A cancellation can arrive after the output effect has published the file.
        if (receiver.outcome != .failed or receiver.outcome.failed != .download_failed) return .{ .done = receiver.outcome };
        if (err == error.Cancelled) return .{ .done = .{ .failed = .cancelled } };
        const class: TransportError = switch (err) {
            error.DnsFailed => .dns,
            error.ConnectFailed => .connect,
            error.TlsFailed => .tls,
            error.WriteFailed => .write,
            error.ReadFailed => .read,
            else => .other,
        };
        evidence.transport_error = class;
        return if (class == .other) .{ .done = receiver.outcome } else .again;
    };
    evidence.http_status = response.status;
    // A body handed to the output decides the outcome, whatever it was.
    if (receiver.received) return .{ .done = receiver.outcome };
    return switch (response.status) {
        // Not ready yet, rate limited, or a gateway or upstream failure.
        409, 429, 500...599 => .again,
        else => .{ .done = receiver.outcome },
    };
}

const Download = struct {
    output: Output,
    cancellation: *const http.Cancellation,
    outcome: Outcome = .{ .failed = .download_failed },
    received: bool = false,

    fn receive(context: *anyopaque, content_type: ?[]const u8, length: ?u64, reader: *std.Io.Reader) void {
        const self: *Download = @ptrCast(@alignCast(context));
        self.received = true;
        if (self.cancellation.isRequested()) return;
        const mime = content_type orelse {
            self.outcome = .{ .failed = .invalid_response };
            return;
        };
        const base = std.mem.trim(u8, mime[0 .. std.mem.indexOfScalar(u8, mime, ';') orelse mime.len], " \t");
        if ((!std.ascii.eqlIgnoreCase(base, "video/mp4") and !std.ascii.eqlIgnoreCase(base, "application/octet-stream")) or
            (length != null and (length.? < 16 or length.? > max_file_bytes)))
        {
            self.outcome = .{ .failed = .invalid_response };
            return;
        }
        const header = reader.peek(12) catch return;
        const box_bytes = std.mem.readInt(u32, header[0..4], .big);
        if (!std.mem.eql(u8, header[4..8], "ftyp") or box_bytes < 16 or (length != null and box_bytes > length.?)) {
            self.outcome = .{ .failed = .invalid_response };
            return;
        }
        self.outcome = self.output.commit_fn(self.output.context, reader, length, self.cancellation);
    }
};

test "GenerateVideo says the saved video is already a result and its material's file is presented" {
    for ([_][]const u8{ "result of this turn automatically", "present that other file", "material for another file", "charged even if", "Do not automatically submit" }) |required|
        try std.testing.expect(std.mem.indexOf(u8, description, required) != null);
    for ([_][]const u8{ "wanted the video itself", "hand the saved file over", "DeliverFile", "deliver" }) |retired|
        try std.testing.expect(std.mem.indexOf(u8, description, retired) == null);
    try std.testing.expect(std.mem.indexOf(u8, description, "only if the user explicitly requests") == null);
}

test "GenerateVideo submits again after a concurrency refusal and names what a refusal says" {
    const limited = "{\"error\":{\"type\":\"concurrency_limited\",\"code\":\"concurrency_limited\",\"message\":\"该授权的并发已达上限，请稍后重试\"}}";
    const Answer = struct { u16, []const u8 };
    const Fixture = struct {
        answers: []const Answer,
        requests: usize = 0,
        stop_after: ?usize = null,
        call: ?*images.Call = null,
        fn fetch(context: ?*anyopaque, value: http.HttpRequest, _: *const http.Cancellation, buffer: []u8) http.Error!http.Response {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (value.method != .post) return error.Unexpected;
            const status, const body = self.answers[@min(self.requests, self.answers.len - 1)];
            self.requests += 1;
            if (self.stop_after == self.requests) self.call.?.cancellation.request();
            @memcpy(buffer[0..body.len], body);
            return .{ .status = status, .body = buffer[0..body.len] };
        }
        fn read(_: *anyopaque, out: []u8) ?usize {
            @memcpy(out[0..13], "synthetic-key");
            return 13;
        }
        fn commit(_: *anyopaque, _: *std.Io.Reader, _: ?u64, _: *const http.Cancellation) Outcome {
            @panic("no video arrives");
        }
    };
    const Case = struct {
        answers: []const Answer,
        requests: usize,
        failure: std.meta.Tag(Failure),
        reason: ?images.Reason,
        stop_after: ?usize = null,
        deadline_ms: u32 = 10_000,
    };
    for ([_]Case{
        .{ .answers = &.{ .{ 429, limited }, .{ 429, limited }, .{ 400, "{\"error\":{\"code\":\"content_policy_violation\"}}" } }, .requests = 3, .failure = .provider_rejected, .reason = .content_rejected },
        .{ .answers = &.{.{ 402, "{\"error\":{\"code\":\"insufficient_balance\"}}" }}, .requests = 1, .failure = .outcome_unknown, .reason = .insufficient_balance },
        .{ .answers = &.{.{ 402, "{\"error\":{\"code\":\"key_quota_exhausted\"}}" }}, .requests = 1, .failure = .outcome_unknown, .reason = .quota_exhausted },
        .{ .answers = &.{.{ 429, "{\"error\":{\"code\":\"rate_limited\"}}" }}, .requests = 1, .failure = .provider_rejected, .reason = null },
        .{ .answers = &.{.{ 503, limited }}, .requests = 1, .failure = .outcome_unknown, .reason = .timeout },
        .{ .answers = &.{.{ 429, limited }}, .requests = 2, .failure = .cancelled, .reason = null, .stop_after = 2 },
        // Sent at 0, 1, 3, 7, 15 and 25 ms; the next would be past the deadline.
        .{ .answers = &.{.{ 429, limited }}, .requests = 6, .failure = .not_sent, .reason = .timeout, .deadline_ms = 30 },
    }) |case| {
        var fixture: Fixture = .{ .answers = case.answers, .stop_after = case.stop_after };
        const transport: http.Transport = .{ .context = &fixture, .perform_fn = Fixture.fetch };
        const input: Input = .{
            .endpoint = "https://videos.example.test/v1/videos",
            .source = "fixture-source",
            .model = "fixture-video",
            .credential = .{ .context = &fixture, .read_fn = Fixture.read },
            .transport = transport,
            .output = .{ .context = &fixture, .commit_fn = Fixture.commit },
            .retry_delay_ms = 1,
        };
        try input.validate();
        // The waits alone move the time: how fast the machine runs the test
        // does not decide how many requests fit before the deadline.
        const io = images.ManualClock.start(true);
        var call: images.Call = .{
            .cancellation = http.Cancellation.init(transport),
            .deadline_ns = std.Io.Timestamp.now(io, .awake).nanoseconds + @as(i96, case.deadline_ms) * std.time.ns_per_ms,
            .io = io,
        };
        fixture.call = &call;
        var evidence: DownloadEvidence = .{};
        const outcome = perform(std.testing.allocator, input, "a black screen", &call, &evidence);
        try std.testing.expectEqual(case.failure, std.meta.activeTag(outcome.failed));
        try std.testing.expectEqual(case.reason, call.reason);
        try std.testing.expectEqual(case.requests, fixture.requests);
        // A refusal for concurrency submitted nothing; any other answer may have.
        try std.testing.expectEqual(case.failure != .not_sent and case.failure != .cancelled, call.sent);
        var buffer: [result_bytes]u8 = undefined;
        const encoded = try result(&buffer, outcome, call.reason);
        try std.testing.expect(std.mem.startsWith(u8, encoded, "{\"status\":\""));
        try std.testing.expectEqual(case.reason != null, std.mem.indexOf(u8, encoded, ",\"reason\":\"") != null);
    }
    var buffer: [result_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("{\"status\":\"outcome_unknown\",\"reason\":\"insufficient_balance\"}", try result(&buffer, .{ .failed = .outcome_unknown }, .insufficient_balance));
    try std.testing.expectEqualStrings("{\"status\":\"download_failed\"}", try result(&buffer, .{ .failed = .download_failed }, null));
}
