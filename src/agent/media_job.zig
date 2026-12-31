//! A generation the Metask gateway runs as a job: it is submitted once, asked
//! about until it ends, and its file is then downloaded into the Workspace.
//! GenerateVideo and GenerateAudio are each such a tool; what differs between
//! them is their `Tool`. The Run supplies the execution effects.
const std = @import("std");
const delivery = @import("agent_present_files");
const http = @import("agent_http_transport");
const images = @import("image_generation.zig");

/// The file preview's limit on what it plays: whatever is saved can be shown.
pub const max_file_bytes = 64 * 1024 * 1024;
pub const result_bytes = delivery.Receipt.max_path_bytes * 6 + 256;
/// How long a call follows its job before it leaves it to the Host.
pub const timeout_ns = 11 * 60 * std.time.ns_per_s;
/// DNS, TCP and TLS share at most 15 s of each request's budget.
const connect_timeout_ms: u32 = 15_000;
/// Looks in a row that may learn nothing of the job before the call leaves
/// it to the Host. The waits before them double from the interval up to its
/// cap: 5, 10, 20 and 30 s, about a minute.
const max_unanswered = 4;

/// The shortest and the longest of each stretch of lengths a model makes, in
/// whole seconds; a length on its own is both. Zeros follow the last. All
/// zeros: the model list does not say.
pub const Lengths = [32][2]u16;
/// The longest the gateway takes, whichever the model.
const max_seconds = 600;
pub const default_seconds = 5;

pub const Ratio = enum { @"16:9", @"9:16", @"1:1", @"4:3", @"3:4" };

/// What a call asks for.
pub const Request = struct {
    prompt: []const u8,
    /// Null when the call names no length.
    seconds: ?u32 = null,
    ratio: Ratio = .@"16:9",
    /// False only when the call asks for a video without sound.
    audio: bool = true,
};

/// One tool whose generation is a job, fixed at compile time.
pub const Tool = struct {
    name: []const u8,
    /// What the address jobs are submitted to ends in.
    endpoint_path: []const u8,
    media_type: []const u8,
    /// Of the saved file, its dot included.
    extension: []const u8,
    /// Where in the Workspace its files are saved.
    directory: []const u8,
    max_prompt_bytes: usize,
    /// In characters, where the gateway counts them.
    max_prompt_characters: ?usize = null,
    /// Whether a call may name a length and a shape, which the finished job
    /// then tells, and ask for no sound.
    shaped: bool = false,
    /// What each status the gateway reports means. Any other is not an answer.
    states: std.StaticStringMap(State),
    body_fn: *const fn (std.mem.Allocator, model: []const u8, Request) std.mem.Allocator.Error![]u8,
    delivery: Delivery,
    /// Judges what a download brings before any of it is saved. Reads no
    /// further than the first bytes, which stay in the reader.
    accept_fn: *const fn (content_type: ?[]const u8, length: ?u64, *std.Io.Reader) Acceptance,

    pub const State = enum { pending, complete, failed };
    pub const Delivery = union(enum) {
        /// The gateway serves the file itself, under the job's address.
        content,
        /// The finished job names an address, whoever serves it, in the item
        /// of its `files` that has this role.
        file: []const u8,
    };
    pub const Acceptance = enum { accepted, refused, unread };

    pub fn maxArgumentsBytes(self: Tool) usize {
        return self.max_prompt_bytes * 6 + 256;
    }
};

/// The tools, named at run time by who follows a job without its call.
pub const Kind = enum {
    video,
    audio,

    pub fn tool(comptime self: Kind) Tool {
        return switch (self) {
            .video => @import("generate_video.zig").tool,
            .audio => @import("generate_audio.zig").tool,
        };
    }
};

/// What the last request about a job got, for the Host's failure record: what
/// it was for, its HTTP status when a response came back, and the class of the
/// transport error that failed it. It never holds the URL or anything signed
/// in it.
pub const Evidence = struct {
    /// Null before the first request.
    stage: ?enum { submit, query, download } = null,
    http_status: ?u16 = null,
    transport_error: ?images.TransportError = null,

    fn broke(self: *Evidence, err: anyerror) void {
        // Whoever stopped it says so.
        if (err != error.Cancelled) self.transport_error = images.transportError(err);
    }
};

/// The Run owner retains the immutable strings and effect contexts through
/// callback quiescence. Credentials are copied into one request at a time.
pub const Input = struct {
    endpoint: []const u8,
    /// Models execution source; isolates connection reuse only.
    source: []const u8,
    /// Only a submission names one.
    model: []const u8 = "",
    lengths: Lengths = @splat(@splat(0)),
    credential: images.CredentialReader,
    transport: http.Transport,
    output: Output,
    poll_interval_ms: u32 = 5_000,
    max_poll_backoff_ms: u32 = 30_000,
    /// The first wait before submitting again after the gateway refused the
    /// job for concurrency; the waits double up to ten times this.
    retry_delay_ms: u32 = 1_000,

    pub fn validate(self: Input, comptime tool: Tool) !void {
        try images.validateEndpoint(self.endpoint);
        if (self.poll_interval_ms == 0 or self.poll_interval_ms > self.max_poll_backoff_ms) return error.InvalidBinding;
        if (self.retry_delay_ms == 0 or self.retry_delay_ms > 1_000) return error.InvalidBinding;
        if (!std.mem.endsWith(u8, self.endpoint, tool.endpoint_path) or self.model.len == 0 or self.model.len > 512 or
            !std.unicode.utf8ValidateSlice(self.model)) return error.InvalidBinding;
    }
};

pub const Output = struct {
    context: *anyopaque,
    /// Saves the file of the job. Null instead of a file says the job ended
    /// with none to save; nothing is saved, and the answer means nothing.
    commit_fn: *const fn (*anyopaque, *const Id, ?*std.Io.Reader, ?u64, *const http.Cancellation) Outcome,
    /// Leaves the job to the Host: its call ended without the file and makes
    /// no more requests about it.
    leave_fn: ?*const fn (*anyopaque, *const Id, Left) void = null,
};

/// What the last look of a call that left its job came to.
pub const Left = enum { making, unanswered };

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
        if (size_bytes == 0 or size_bytes > max_file_bytes) return error.InvalidReceipt;
        delivery.validatePath(path) catch return error.InvalidReceipt;
    }
};

pub const Failure = union(enum) {
    invalid_arguments,
    unavailable,
    capacity,
    cancelled,
    not_sent,
    /// A request to submit may have been taken, and no answer names its job.
    outcome_unknown,
    /// The gateway took the job. The call ended without its file, which the
    /// Host goes on fetching: no failure of the tool.
    submitted,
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
            .download_failed, .outcome_unknown, .submitted, .not_sent, .unavailable => .unknown,
        };
    }
};
pub const Outcome = union(enum) { saved: Receipt, failed: Failure };

/// Taken only from its own kind of JSON value: a number in a string is none.
fn Json(comptime T: type, comptime token: std.json.TokenType) type {
    return struct {
        value: T,

        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            if (try source.peekNextTokenType() != token) return error.UnexpectedToken;
            return .{ .value = try std.json.innerParse(T, allocator, source, options) };
        }
    };
}
const JsonText = Json([]const u8, .string);

/// What the arguments of a call ask for. The caller frees the prompt.
pub fn parse(comptime tool: Tool, allocator: std.mem.Allocator, arguments: []const u8) !Request {
    if (arguments.len > tool.maxArgumentsBytes()) return error.InvalidArguments;
    const Arguments = if (tool.shaped)
        struct { prompt: JsonText, duration_seconds: ?Json(u32, .number) = null, aspect_ratio: ?JsonText = null, audio: ?bool = null }
    else
        struct { prompt: JsonText };
    const parsed = std.json.parseFromSlice(Arguments, allocator, arguments, .{
        .duplicate_field_behavior = .@"error",
        .max_value_len = tool.max_prompt_bytes,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidArguments;
    defer parsed.deinit();
    const value = parsed.value.prompt.value;
    if (value.len > tool.max_prompt_bytes or std.mem.trim(u8, value, " \r\n\t").len == 0) return error.InvalidArguments;
    const characters = std.unicode.utf8CountCodepoints(value) catch return error.InvalidArguments;
    if (tool.max_prompt_characters) |limit| if (characters > limit) return error.InvalidArguments;
    var asked: Request = .{ .prompt = undefined };
    if (tool.shaped) {
        if (parsed.value.duration_seconds) |seconds| asked.seconds = seconds.value;
        if (parsed.value.aspect_ratio) |ratio|
            asked.ratio = std.meta.stringToEnum(Ratio, ratio.value) orelse return error.InvalidArguments;
        if (parsed.value.audio) |audio| asked.audio = audio;
    }
    asked.prompt = try allocator.dupe(u8, value);
    return asked;
}

/// The length to submit: the one a call names, if the model makes it. Of a
/// call that names none it is the default, or the nearest the model makes.
pub fn chooseLength(lengths: *const Lengths, asked: ?u32) error{ InvalidArguments, Unsupported }!u32 {
    const wanted = asked orelse default_seconds;
    var nearest: ?u32 = null;
    for (lengths) |stretch| {
        if (stretch[0] == 0) break;
        const made = std.math.clamp(wanted, stretch[0], stretch[1]);
        if (nearest == null or distance(made, wanted) < distance(nearest.?, wanted)) nearest = made;
    }
    const made = nearest orelse return if (wanted >= 1 and wanted <= max_seconds) wanted else error.InvalidArguments;
    return if (asked == null or made == wanted) made else error.Unsupported;
}

fn distance(a: u32, b: u32) u32 {
    return @max(a, b) - @min(a, b);
}

/// What a result says beside its outcome.
pub const Facts = struct {
    /// A failure names its reason beside its status when it has one.
    reason: ?images.Reason = null,
    /// What the model makes, when that is why a call was not sent.
    lengths: Lengths = @splat(@splat(0)),
    /// Of a saved video, as the gateway says.
    seconds: ?f64 = null,
    ratio: ?[2]u16 = null,
};

/// What the model is told beside a status that does not say what to do next.
fn message(comptime tool: Tool, failure: Failure, reason: ?images.Reason) ?[]const u8 {
    if (failure == .submitted) return "The job was accepted and may be charged, but its file is not here yet. While MetaWork is open it keeps trying to fetch the file, for up to 24 hours from submission. If it succeeds, the file appears in this reply and in " ++ tool.directory ++ "/. Do not wait for it, check for it repeatedly or submit it again. Tell the user this, and go on with what does not need the file. If the user later asks for something that needs it, look there first.";
    if (reason == .previous_outcome_unknown) return "This call was not submitted and costs nothing. An earlier one in this turn ended without its file and may still be charged. If the user wants another, ask them to request it after this turn ends.";
    return null;
}

pub fn result(comptime tool: Tool, buffer: []u8, outcome: Outcome, facts: Facts) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    var text_storage: [facts.lengths.len * ", 65535-65535".len]u8 = undefined;
    var text = std.Io.Writer.fixed(&text_storage);
    switch (outcome) {
        .saved => |*receipt| {
            try receipt.validate();
            if (!std.mem.endsWith(u8, receipt.pathView(), tool.extension)) return error.InvalidReceipt;
            try std.json.Stringify.value(.{
                .status = "saved",
                .duration_seconds = facts.seconds,
                .aspect_ratio = if (facts.ratio) |ratio| shape: {
                    try text.print("{d}:{d}", .{ ratio[0], ratio[1] });
                    break :shape text.buffered();
                } else null,
                .path = receipt.pathView(),
                .media_type = tool.media_type,
                .size_bytes = receipt.size_bytes,
            }, .{ .emit_null_optional_fields = false }, &writer);
        },
        .failed => |failure| {
            for (facts.lengths) |stretch| {
                if (stretch[0] == 0) break;
                try text.print("{s}{d}", .{ if (text.end == 0) "" else ", ", stretch[0] });
                if (stretch[1] != stretch[0]) try text.print("-{d}", .{stretch[1]});
            }
            try std.json.Stringify.value(.{
                .status = @tagName(failure),
                .reason = if (facts.reason) |value| @tagName(value) else null,
                .duration_seconds = if (text.end != 0) text.buffered() else null,
                .message = message(tool, failure, facts.reason),
            }, .{ .emit_null_optional_fields = false }, &writer);
        },
    }
    return writer.buffered();
}

/// Whether a call's result, as `result` writes it, says that the call left its
/// job to the Host.
pub fn leftToHost(content: []const u8) bool {
    return std.mem.startsWith(u8, content, "{\"status\":\"submitted\"");
}

const max_json_bytes = 64 * 1024;

/// What the gateway calls a job. It never enters a log, a result or a view.
pub const Id = struct {
    pub const max_bytes = 256;
    bytes: [max_bytes]u8 = @splat(0),
    len: u16,

    pub fn init(value: []const u8) error{InvalidJob}!Id {
        if (value.len == 0 or value.len > max_bytes) return error.InvalidJob;
        for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidJob;
        var id: Id = .{ .len = @intCast(value.len) };
        @memcpy(id.bytes[0..value.len], value);
        return id;
    }

    pub fn view(self: *const Id) []const u8 {
        return self.bytes[0..self.len];
    }
};

const Job = struct {
    id: Id,
    state: Tool.State,

    fn decode(comptime tool: Tool, allocator: std.mem.Allocator, body: []const u8) !Job {
        const parsed = try std.json.parseFromSlice(struct { id: ?JsonText = null, task_id: ?JsonText = null, status: JsonText }, allocator, body, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const value = parsed.value;
        const explicit_id = if (value.task_id) |task_id| task_id.value else "";
        const id = if (explicit_id.len > 0) explicit_id else (value.id orelse return error.InvalidJob).value;
        return .{ .id = try .init(id), .state = tool.states.get(value.status.value) orelse return error.InvalidJob };
    }
};

/// The job an answer to a submission says the gateway took and has not failed,
/// for the Host that sent it. Null for any other answer.
pub fn submitted(kind: Kind, allocator: std.mem.Allocator, response: http.Response) ?Id {
    if (response.status < 200 or response.status > 299) return null;
    const job = switch (kind) {
        inline else => |known| Job.decode(comptime known.tool(), allocator, response.body),
    } catch return null;
    return if (job.state == .failed) null else job.id;
}

/// Keeps what a finished job says of its video. What it leaves out, or says
/// in no way that can be read, stays unknown.
fn describe(allocator: std.mem.Allocator, body: []const u8, call: *images.Call) void {
    const parsed = std.json.parseFromSlice(struct { seconds: std.json.Value = .null, ratio: std.json.Value = .null }, allocator, body, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    const seconds: f64 = switch (parsed.value.seconds) {
        .integer => |value| @floatFromInt(value),
        .float => |value| value,
        else => 0,
    };
    // No video here is as short or as long as anything outside this, and the
    // result has room for whatever is in it.
    if (seconds >= 0.1 and seconds < 100_000) call.seconds = seconds;
    if (parsed.value.ratio != .string) return;
    var sides = std.mem.splitScalar(u8, parsed.value.ratio.string, ':');
    const width = std.fmt.parseInt(u16, sides.first(), 10) catch return;
    const height = std.fmt.parseInt(u16, sides.rest(), 10) catch return;
    if (width != 0 and height != 0) call.ratio = .{ width, height };
}

/// The address a finished job names for its file, copied into `storage`: the
/// first item of `files` with `role`. Only an HTTPS one is taken.
fn fileUrl(allocator: std.mem.Allocator, body: []const u8, role: []const u8, storage: *[images.max_image_url_bytes]u8) ![]const u8 {
    const File = struct { role: ?JsonText = null, url: ?JsonText = null };
    const parsed = try std.json.parseFromSlice(struct { files: []const File }, allocator, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    // What was parsed is a copy, and holds the signed address too.
    defer {
        for (parsed.value.files) |file| if (file.url) |url| std.crypto.secureZero(u8, @constCast(url.value));
        parsed.deinit();
    }
    for (parsed.value.files) |file| {
        if (file.role == null or !std.mem.eql(u8, file.role.?.value, role)) continue;
        const url = (file.url orelse return error.InvalidFile).value;
        try images.validateFileUrl(url);
        @memcpy(storage[0..url.len], url);
        return storage[0..url.len];
    }
    return error.InvalidFile;
}

/// One request to the gateway, with the account's credential. A body makes it
/// a submission, and `sent` says whether that may have reached the gateway.
fn request(comptime tool: Tool, input: Input, cancellation: *const http.Cancellation, endpoint: []const u8, body: []const u8, sent: ?*bool, buffer: []u8, stream: ?http.ResponseStream) !http.Response {
    if (cancellation.isRequested()) return error.Cancelled;
    var auth: [7 + 4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &auth);
    const len = input.credential.read_fn(input.credential.context, auth[7..]) orelse return error.CredentialUnavailable;
    if (len == 0 or len > auth.len - 7 or std.mem.indexOfAny(u8, auth[7..][0..len], "\r\n\x00") != null)
        return error.CredentialUnavailable;
    const token = std.mem.trim(u8, auth[7..][0..len], " \t");
    if (token.len == 0) return error.CredentialUnavailable;
    std.mem.copyForwards(u8, auth[7..][0..token.len], token);
    @memcpy(auth[0..7], "Bearer ");
    if (cancellation.isRequested()) return error.Cancelled;
    const attempt = input.transport.performWithEvidence(.{
        .url = endpoint,
        .require_identity_encoding = true,
        .method = if (body.len == 0) .get else .post,
        .headers = &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Accept", .value = if (stream == null) "application/json" else tool.media_type },
            .{ .name = "Authorization", .value = auth[0 .. 7 + token.len], .sensitive = true },
        },
        .body = body,
        .stream = stream,
        .connect_timeout_ms = connect_timeout_ms,
        .idle_timeout_ms = timeout_ns / std.time.ns_per_ms,
        .source = input.source,
    }, cancellation, buffer);
    if (sent) |known| known.* = attempt.evidence.send == .may_have_been_sent;
    return attempt.outcome;
}

/// One download from an address the job named. Whoever serves it, no
/// credential goes with the request, and nothing else that names the account.
fn fetchFile(input: Input, cancellation: *const http.Cancellation, url: []const u8, stream: http.ResponseStream) http.Error!http.Response {
    return input.transport.perform(.{
        .url = url,
        .method = .get,
        .headers = &.{},
        .body = "",
        .require_identity_encoding = true,
        .stream = stream,
        .connect_timeout_ms = connect_timeout_ms,
        .idle_timeout_ms = images.download_stall_ms,
        .source = input.source,
    }, cancellation, &.{});
}

/// Sets `call.reason` beside the outcome: a submission the deadline ended
/// timed out, and so did one nobody knows the outcome of, unless the Run
/// stopped it.
pub fn perform(comptime tool: Tool, allocator: std.mem.Allocator, input: Input, asked: Request, call: *images.Call, evidence: *Evidence) Outcome {
    const outcome = submit(tool, allocator, input, asked, call, evidence);
    if (outcome == .failed and outcome.failed != .submitted and call.reason == null and (call.timedOut() or
        (outcome.failed == .outcome_unknown and !call.stopped()))) call.reason = .timeout;
    return outcome;
}

fn submit(comptime tool: Tool, allocator: std.mem.Allocator, input: Input, asked: Request, call: *images.Call, evidence: *Evidence) Outcome {
    const body = tool.body_fn(allocator, input.model, asked) catch return .{ .failed = .capacity };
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
        evidence.* = .{ .stage = .submit };
        const response = request(tool, input, &call.cancellation, input.endpoint, body, &call.sent, buffer, null) catch |err| {
            evidence.broke(err);
            return .{ .failed = if (call.sent) .outcome_unknown else switch (err) {
                error.Cancelled => if (call.stopped()) .cancelled else .not_sent,
                error.CredentialUnavailable => .unavailable,
                else => .not_sent,
            } };
        };
        evidence.http_status = response.status;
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
    const job = Job.decode(tool, allocator, created.body) catch return .{ .failed = .outcome_unknown };
    const outcome: Outcome = if (job.state == .failed) .{ .failed = .provider_rejected } else follow(tool, allocator, input, call, &job, created.body, evidence);
    // The job ended without a file. Whoever would fetch it after this call
    // need not. What the output refused it knows already.
    if (outcome == .failed) switch (outcome.failed) {
        .provider_rejected, .invalid_response => _ = input.output.commit_fn(input.output.context, &job.id, null, null, &call.cancellation),
        else => {},
    };
    return outcome;
}

/// Looks at the job until something comes of it. The call leaves it to the
/// Host once it is out of time, or once several looks in a row learned
/// nothing: it has made no request about it from then on.
fn follow(comptime tool: Tool, allocator: std.mem.Allocator, input: Input, call: *images.Call, job: *const Job, created: []const u8, evidence: *Evidence) Outcome {
    const id = &job.id;
    // A submission answered with the finished job needs no query.
    const done: ?Answer = if (job.state == .complete) .{ .state = job.state, .body = created } else null;
    var unanswered: u5 = 0;
    while (unanswered < max_unanswered) {
        const wait_ms = if (done != null and unanswered == 0) 0 else @min(@as(i96, input.poll_interval_ms) << unanswered, input.max_poll_backoff_ms);
        if (!call.pause(wait_ms * std.time.ns_per_ms)) break;
        switch (look(tool, allocator, call.io, input, id, &call.cancellation, evidence, done, call)) {
            .saved => |receipt| return .{ .saved = receipt },
            .lost => |failure| return .{ .failed = failure },
            .pending => unanswered = 0,
            .unknown_job, .unanswered => unanswered += 1,
        }
    }
    if (call.stopped()) return .{ .failed = .cancelled };
    if (input.output.leave_fn) |leave| leave(input.output.context, id, if (unanswered == 0) .making else .unanswered);
    return .{ .failed = .submitted };
}

/// What one look at a job came to.
pub const Look = union(enum) {
    saved: Receipt,
    /// Nothing will come of the job any more.
    lost: Failure,
    /// The gateway is still making the file, or a stop broke the look off.
    pending,
    /// The gateway knows no such job under the credential sent.
    unknown_job,
    /// The look learned nothing, or did not get the finished file: its
    /// evidence says what the last request got.
    unanswered,
};

/// Looks once at a job that outlived its call, and downloads its file when it
/// is done. It only reads: nothing is ever submitted. `input` needs no model.
pub fn fetch(kind: Kind, allocator: std.mem.Allocator, io: std.Io, input: Input, id: *const Id, cancellation: *const http.Cancellation, evidence: *Evidence) Look {
    return switch (kind) {
        inline else => |known| look(comptime known.tool(), allocator, io, input, id, cancellation, evidence, null, null),
    };
}

/// The one judgement of a submitted job, for its call and for the Host after
/// it: only what the gateway says of the job, its file or the Workspace ends
/// it, and anything else is asked again. An answer already `known` is not
/// asked for. `call` takes what a finished job says of its video.
fn look(comptime tool: Tool, allocator: std.mem.Allocator, io: std.Io, input: Input, id: *const Id, cancellation: *const http.Cancellation, evidence: *Evidence, known: ?Answer, call: ?*images.Call) Look {
    const found = lookOnce(tool, allocator, io, input, id, cancellation, evidence, known, call);
    // What a stop broke off is no failure of the gateway's.
    return if (found == .unanswered and cancellation.isRequested()) .pending else found;
}

fn lookOnce(comptime tool: Tool, allocator: std.mem.Allocator, io: std.Io, input: Input, id: *const Id, cancellation: *const http.Cancellation, evidence: *Evidence, known: ?Answer, call: ?*images.Call) Look {
    const buffer = allocator.alloc(u8, if (known == null) max_json_bytes else 0) catch return .unanswered;
    defer {
        std.crypto.secureZero(u8, buffer);
        allocator.free(buffer);
    }
    const job = known orelse switch (query(tool, allocator, input, cancellation, id, buffer, evidence)) {
        .answered => |job| job,
        .unanswered => return .unanswered,
        .unknown_job => return .unknown_job,
    };
    switch (job.state) {
        .pending => return .pending,
        .failed => return .{ .lost = .provider_rejected },
        .complete => {},
    }
    if (call) |told| if (tool.shaped) describe(allocator, job.body, told);
    var url_storage: [images.max_image_url_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &url_storage);
    const url = fileAddress(tool, allocator, input, id, job.body, &url_storage) catch |err|
        return if (err == error.OutOfMemory) .unanswered else .{ .lost = .invalid_response };
    // The gateway refuses a second request about one job within 3 s, and a
    // file it serves itself is such a request. A look that asked for it at
    // once would be refused, and so would every look after it.
    if (tool.delivery == .content and !waited(io, cancellation, input.poll_interval_ms)) return .pending;
    return switch (download(tool, input, cancellation, id, url, evidence)) {
        .saved => |receipt| .{ .saved = receipt },
        .failed => |failure| switch (failure) {
            .invalid_response, .output_failed, .cleanup_incomplete => .{ .lost = failure },
            else => .unanswered,
        },
    };
}

/// Waits `duration_ms`. False when it is stopped first.
fn waited(io: std.Io, cancellation: *const http.Cancellation, duration_ms: u32) bool {
    const end = std.Io.Timestamp.now(io, .awake).nanoseconds + @as(i96, duration_ms) * std.time.ns_per_ms;
    while (!cancellation.isRequested()) {
        const remaining = end - std.Io.Timestamp.now(io, .awake).nanoseconds;
        if (remaining <= 0) return true;
        std.Io.Timeout.sleep(.{ .duration = .{ .raw = .fromNanoseconds(@min(remaining, 50 * std.time.ns_per_ms)), .clock = .awake } }, io) catch return false;
    }
    return false;
}

/// What the gateway says of a job.
const Answer = struct { state: Tool.State, body: []const u8 };

const Query = union(enum) {
    answered: Answer,
    unknown_job,
    /// No answer, or none that says how the job is.
    unanswered,
};

/// Asks the gateway once about a job. The answer stays in `buffer`.
fn query(comptime tool: Tool, allocator: std.mem.Allocator, input: Input, cancellation: *const http.Cancellation, id: *const Id, buffer: []u8, evidence: *Evidence) Query {
    var url_buffer: [max_job_url_bytes]u8 = undefined;
    evidence.* = .{ .stage = .query };
    const response = request(tool, input, cancellation, jobUrl(&url_buffer, input.endpoint, id, ""), &.{}, null, buffer, null) catch |err| {
        evidence.broke(err);
        return .unanswered;
    };
    evidence.http_status = response.status;
    switch (response.status) {
        200 => {},
        404 => return .unknown_job,
        else => return .unanswered,
    }
    const job = Job.decode(tool, allocator, response.body) catch return .unanswered;
    if (!std.mem.eql(u8, id.view(), job.id.view())) return .unanswered;
    return .{ .answered = .{ .state = job.state, .body = response.body } };
}

const content_path = "/content";
const max_job_url_bytes = 2048 + 1 + Id.max_bytes + content_path.len;

fn jobUrl(buffer: []u8, endpoint: []const u8, id: *const Id, path: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}/{s}{s}", .{ endpoint, id.view(), path }) catch unreachable;
}

/// Where the file of a finished job is downloaded from, by the answer that
/// said it is done.
fn fileAddress(comptime tool: Tool, allocator: std.mem.Allocator, input: Input, id: *const Id, answer: []const u8, storage: *[images.max_image_url_bytes]u8) ![]const u8 {
    comptime std.debug.assert(images.max_image_url_bytes >= max_job_url_bytes);
    return switch (tool.delivery) {
        .content => jobUrl(storage, input.endpoint, id, content_path),
        .file => |role| fileUrl(allocator, answer, role, storage),
    };
}

fn download(comptime tool: Tool, input: Input, cancellation: *const http.Cancellation, id: *const Id, url: []const u8, evidence: *Evidence) Outcome {
    var receiver: Download(tool) = .{ .output = input.output, .id = id, .cancellation = cancellation };
    const stream: http.ResponseStream = .{ .context = &receiver, .receive_fn = Download(tool).receive };
    evidence.* = .{ .stage = .download };
    const response = switch (tool.delivery) {
        .content => request(tool, input, cancellation, url, &.{}, null, &.{}, stream),
        .file => fetchFile(input, cancellation, url, stream),
    } catch |err| {
        // A cancellation can arrive after the output effect has published the file.
        if (receiver.outcome != .failed or receiver.outcome.failed != .download_failed) return receiver.outcome;
        // Longer than any file taken, whether or not its length was declared.
        if (err == error.ResponseTooLarge) return .{ .failed = .invalid_response };
        evidence.broke(err);
        return receiver.outcome;
    };
    evidence.http_status = response.status;
    // A body handed to the output decides the outcome, whatever the status.
    return receiver.outcome;
}

fn Download(comptime tool: Tool) type {
    return struct {
        output: Output,
        id: *const Id,
        cancellation: *const http.Cancellation,
        outcome: Outcome = .{ .failed = .download_failed },

        fn receive(context: *anyopaque, content_type: ?[]const u8, length: ?u64, reader: *std.Io.Reader) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.cancellation.isRequested()) {
                self.outcome = .{ .failed = .cancelled };
                return;
            }
            if (length != null and length.? > max_file_bytes) {
                self.outcome = .{ .failed = .invalid_response };
                return;
            }
            switch (tool.accept_fn(content_type, length, reader)) {
                .accepted => {},
                .refused => {
                    self.outcome = .{ .failed = .invalid_response };
                    return;
                },
                .unread => return,
            }
            self.outcome = self.output.commit_fn(self.output.context, self.id, reader, length, self.cancellation);
        }
    };
}
