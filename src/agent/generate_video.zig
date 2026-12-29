//! Model-facing GenerateVideo contract, and what the gateway's video jobs are
//! asked for and answer. `media_job.zig` runs them.
const std = @import("std");
const http = @import("agent_http_transport");
const images = @import("image_generation.zig");
const media_job = @import("media_job.zig");

pub const name = "GenerateVideo";
pub const description = "Generate one new MP4 video from a prompt and save it in the current workspace. The video appears in the conversation after a successful save. The saved video becomes a result of this turn automatically. If it is material for another file, present that other file instead. After submission, the remote job may complete and be charged even if the local call fails or stops. Do not automatically submit another generation after a failure.";
pub const schema =
    \\{"type":"object","properties":{"prompt":{"type":"string","description":"Describe the requested video."}},"required":["prompt"],"additionalProperties":false}
;

pub const tool: media_job.Tool = .{
    .name = name,
    .endpoint_path = "/v1/videos",
    .media_type = "video/mp4",
    .extension = ".mp4",
    .max_prompt_bytes = 16 * 1024,
    .states = .initComptime(.{
        .{ "queued", .pending },     .{ "in_progress", .pending }, .{ "pending", .pending }, .{ "running", .pending },
        .{ "completed", .complete }, .{ "succeeded", .complete },  .{ "failed", .failed },   .{ "cancelled", .failed },
        .{ "canceled", .failed },    .{ "error", .failed },        .{ "expired", .failed },
    }),
    .body_fn = jobBody,
    .delivery = .content,
    .accept_fn = acceptMp4,
};

fn jobBody(allocator: std.mem.Allocator, model: []const u8, prompt: []const u8) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .model = model,
        .input = .{ .prompt = prompt },
        // Written for seedance-2.0-fast, the default Metask video model:
        // 4-15 s, 480p or 720p as its catalog spells them, no audio output.
        .parameters = .{ .duration = @as(u8, 5), .resolution = "720p", .ratio = "16:9" },
    }, .{});
}

fn acceptMp4(content_type: ?[]const u8, length: ?u64, reader: *std.Io.Reader) media_job.Tool.Acceptance {
    const mime = content_type orelse return .refused;
    const base = std.mem.trim(u8, mime[0 .. std.mem.indexOfScalar(u8, mime, ';') orelse mime.len], " \t");
    if ((!std.ascii.eqlIgnoreCase(base, "video/mp4") and !std.ascii.eqlIgnoreCase(base, "application/octet-stream")) or
        (length != null and length.? < 16)) return .refused;
    const header = reader.peek(12) catch return .unread;
    const box_bytes = std.mem.readInt(u32, header[0..4], .big);
    if (!std.mem.eql(u8, header[4..8], "ftyp") or box_bytes < 16 or (length != null and box_bytes > length.?)) return .refused;
    return .accepted;
}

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
        fn commit(_: *anyopaque, _: *const media_job.Id, _: ?*std.Io.Reader, _: ?u64, _: *const http.Cancellation) media_job.Outcome {
            @panic("no video arrives");
        }
    };
    const Case = struct {
        answers: []const Answer,
        requests: usize,
        failure: std.meta.Tag(media_job.Failure),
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
        const input: media_job.Input = .{
            .endpoint = "https://videos.example.test/v1/videos",
            .source = "fixture-source",
            .model = "fixture-video",
            .credential = .{ .context = &fixture, .read_fn = Fixture.read },
            .transport = transport,
            .output = .{ .context = &fixture, .commit_fn = Fixture.commit },
            .retry_delay_ms = 1,
        };
        try input.validate(tool);
        // The waits alone move the time: how fast the machine runs the test
        // does not decide how many requests fit before the deadline.
        const io = images.ManualClock.start(true);
        var call: images.Call = .{
            .cancellation = http.Cancellation.init(transport),
            .deadline_ns = std.Io.Timestamp.now(io, .awake).nanoseconds + @as(i96, case.deadline_ms) * std.time.ns_per_ms,
            .io = io,
        };
        fixture.call = &call;
        var evidence: media_job.DownloadEvidence = .{};
        const outcome = media_job.perform(tool, std.testing.allocator, input, "a black screen", &call, &evidence);
        try std.testing.expectEqual(case.failure, std.meta.activeTag(outcome.failed));
        try std.testing.expectEqual(case.reason, call.reason);
        try std.testing.expectEqual(case.requests, fixture.requests);
        // A refusal for concurrency submitted nothing; any other answer may have.
        try std.testing.expectEqual(case.failure != .not_sent and case.failure != .cancelled, call.sent);
        var buffer: [media_job.result_bytes]u8 = undefined;
        const encoded = try media_job.result(tool, &buffer, outcome, call.reason);
        try std.testing.expect(std.mem.startsWith(u8, encoded, "{\"status\":\""));
        try std.testing.expectEqual(case.reason != null, std.mem.indexOf(u8, encoded, ",\"reason\":\"") != null);
    }
    var buffer: [media_job.result_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("{\"status\":\"outcome_unknown\",\"reason\":\"insufficient_balance\"}", try media_job.result(tool, &buffer, .{ .failed = .outcome_unknown }, .insufficient_balance));
    try std.testing.expectEqualStrings("{\"status\":\"download_failed\"}", try media_job.result(tool, &buffer, .{ .failed = .download_failed }, null));
}

test "a look at a finished video asks for its file 3 s after its status at the earliest, once, and a stop ends the wait" {
    const Gateway = struct {
        io: std.Io,
        asked_ns: ?i96 = null,
        /// Queries and downloads.
        requests: [2]usize = .{ 0, 0 },
        /// Stopped as the status is answered.
        stop: ?*http.Cancellation = null,

        fn now(self: *const @This()) i96 {
            return std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        }
        fn perform(context: ?*anyopaque, request: http.HttpRequest, _: *const http.Cancellation, buffer: []u8) http.Error!http.Response {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (request.method != .get) return error.Unexpected;
            self.requests[@intFromBool(request.stream != null)] += 1;
            const early = if (self.asked_ns) |at| self.now() - at < 3 * std.time.ns_per_s else false;
            self.asked_ns = self.now();
            if (early) return .{ .status = 429, .body = &.{} };
            if (request.stream) |stream| {
                var reader: std.Io.Reader = .fixed("\x00\x00\x00\x18ftypisom rest of the video");
                stream.receive_fn(stream.context, "video/mp4", null, &reader);
                return .{ .status = 200, .body = &.{} };
            }
            if (self.stop) |cancellation| cancellation.request();
            const body = "{\"id\":\"vid_1\",\"status\":\"completed\"}";
            @memcpy(buffer[0..body.len], body);
            return .{ .status = 200, .body = buffer[0..body.len] };
        }
        fn read(_: *anyopaque, out: []u8) ?usize {
            @memcpy(out[0..13], "synthetic-key");
            return 13;
        }
        fn commit(_: *anyopaque, _: *const media_job.Id, _: ?*std.Io.Reader, _: ?u64, _: *const http.Cancellation) media_job.Outcome {
            return .{ .saved = media_job.Receipt.init("generated-videos/a.mp4", 28) catch unreachable };
        }
        fn look(self: *@This(), cancellation: *http.Cancellation) !media_job.Fetched {
            const transport: http.Transport = .{ .context = self, .perform_fn = perform };
            return media_job.fetch(.video, std.testing.allocator, self.io, .{
                .endpoint = "https://videos.example.test/v1/videos",
                .source = "fixture-source",
                .credential = .{ .context = self, .read_fn = read },
                .transport = transport,
                .output = .{ .context = self, .commit_fn = commit },
            }, &try media_job.Id.init("vid_1"), cancellation);
        }
    };
    // The waits alone move the time.
    const io = images.ManualClock.start(true);
    var cancellation: http.Cancellation = .{};
    var gateway: Gateway = .{ .io = io };
    try std.testing.expectEqualDeep(media_job.Fetched{ .saved = try .init("generated-videos/a.mp4", 28) }, try gateway.look(&cancellation));
    try std.testing.expectEqual([2]usize{ 1, 1 }, gateway.requests);
    // Asked about a moment ago: refused, and left to the next look.
    var recent: Gateway = .{ .io = io };
    recent.asked_ns = recent.now();
    try std.testing.expectEqualDeep(media_job.Fetched{ .later = .{ .http_status = 429 } }, try recent.look(&cancellation));
    try std.testing.expectEqual([2]usize{ 1, 0 }, recent.requests);
    var stopped: Gateway = .{ .io = io, .stop = &cancellation };
    try std.testing.expectEqualDeep(media_job.Fetched{ .later = null }, try stopped.look(&cancellation));
    try std.testing.expectEqual([2]usize{ 1, 0 }, stopped.requests);
}
