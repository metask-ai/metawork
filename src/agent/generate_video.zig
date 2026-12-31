//! Model-facing GenerateVideo contract, and what the gateway's video jobs are
//! asked for and answer. `media_job.zig` runs them.
const std = @import("std");
const http = @import("agent_http_transport");
const images = @import("image_generation.zig");
const media_job = @import("media_job.zig");

pub const name = "GenerateVideo";
pub const description = "Generate one new MP4 video from a prompt and save it in the current workspace. The video appears in the conversation after a successful save. The saved video becomes a result of this turn automatically. If it is material for another file, present that other file instead. After submission, the remote job may complete and be charged even if the local call fails or stops. Do not automatically submit another generation after a failure.";
pub const schema =
    \\{"type":"object","properties":{"prompt":{"type":"string","description":"Describe the requested video."},"duration_seconds":{"type":"integer","description":"Length in whole seconds; 5 when omitted. Set it only when the user asks for a length. A longer video costs more. If the model cannot make that length, nothing is generated or charged and the result says which lengths it can: ask the user which to use."},"aspect_ratio":{"type":"string","enum":["16:9","9:16","1:1","4:3","3:4"],"description":"Width to height; 16:9 when omitted. Set it only when the user asks for a shape. If the result names another one, tell the user."},"audio":{"type":"boolean","description":"Whether the video has sound; true when omitted. Set it to false only when the user wants no sound at all; saying so in the prompt does not remove it. To leave out only music or speech, say that in the prompt instead."}},"required":["prompt"],"additionalProperties":false}
;

pub const tool: media_job.Tool = .{
    .name = name,
    .endpoint_path = "/v1/videos",
    .media_type = "video/mp4",
    .extension = ".mp4",
    .directory = "generated-videos",
    .max_prompt_bytes = 16 * 1024,
    .shaped = true,
    .states = .initComptime(.{
        .{ "queued", .pending },     .{ "in_progress", .pending }, .{ "pending", .pending }, .{ "running", .pending },
        .{ "completed", .complete }, .{ "succeeded", .complete },  .{ "failed", .failed },   .{ "cancelled", .failed },
        .{ "canceled", .failed },    .{ "error", .failed },        .{ "expired", .failed },
    }),
    .body_fn = jobBody,
    .delivery = .content,
    .accept_fn = acceptMp4,
};

fn jobBody(allocator: std.mem.Allocator, model: []const u8, asked: media_job.Request) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .model = model,
        .input = .{ .prompt = asked.prompt },
        // 720p: every model but the 1080p-only ones makes it. Sound is on by
        // default everywhere, so audio is sent only to turn it off.
        .parameters = .{
            .duration = asked.seconds orelse media_job.default_seconds,
            .resolution = "720p",
            .ratio = asked.ratio,
            .audio = if (asked.audio) null else @as(?bool, false),
        },
    }, .{ .emit_null_optional_fields = false });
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

test "GenerateVideo takes a length, one of five shapes and whether it has sound, and nothing else besides the prompt" {
    const allocator = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(struct { properties: struct { aspect_ratio: struct { @"enum": []const media_job.Ratio } } }, allocator, schema, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualSlices(media_job.Ratio, std.enums.values(media_job.Ratio), parsed.value.properties.aspect_ratio.@"enum");
    for ([_]struct { []const u8, ?u32, media_job.Ratio, bool }{
        .{ "{\"prompt\":\"a\"}", null, .@"16:9", true },
        .{ "{\"prompt\":\"a\",\"duration_seconds\":null,\"aspect_ratio\":null,\"audio\":null}", null, .@"16:9", true },
        .{ "{\"aspect_ratio\":\"9:16\",\"duration_seconds\":10,\"prompt\":\"a\",\"audio\":true}", 10, .@"9:16", true },
        .{ "{\"prompt\":\"a\",\"duration_seconds\":10.0,\"aspect_ratio\":\"3:4\",\"audio\":false}", 10, .@"3:4", false },
    }) |case| {
        const asked = try media_job.parse(tool, allocator, case[0]);
        defer allocator.free(asked.prompt);
        try std.testing.expectEqualStrings("a", asked.prompt);
        try std.testing.expectEqual(case[1], asked.seconds);
        try std.testing.expectEqual(case[2], asked.ratio);
        try std.testing.expectEqual(case[3], asked.audio);
    }
    for ([_][]const u8{
        "\"duration_seconds\":\"10\"", "\"duration_seconds\":10.5",        "\"duration_seconds\":-5",
        "\"duration_seconds\":true",   "\"duration_seconds\":99999999999", "\"duration_seconds\":5,\"duration_seconds\":5",
        "\"aspect_ratio\":\"21:9\"",   "\"aspect_ratio\":\"\"",            "\"aspect_ratio\":0",
        "\"aspect_ratio\":\"0\"",      "\"aspect_ratio\":[\"16:9\"]",      "\"aspect_ratio\":\"1:1\",\"aspect_ratio\":\"1:1\"",
        "\"duration\":5",              "\"resolution\":\"1080p\"",         "\"audio\":\"false\"",
        "\"audio\":0",
    }) |fields| {
        errdefer std.debug.print("{s}\n", .{fields});
        const arguments = try std.fmt.allocPrint(allocator, "{{\"prompt\":\"a\",{s}}}", .{fields});
        defer allocator.free(arguments);
        try std.testing.expectError(error.InvalidArguments, media_job.parse(tool, allocator, arguments));
    }
    // The longest prompt leaves room for the rest.
    const prompt = try allocator.alloc(u8, tool.max_prompt_bytes);
    defer allocator.free(prompt);
    @memset(prompt, 1);
    const longest = try std.json.Stringify.valueAlloc(allocator, .{ .prompt = prompt, .duration_seconds = 600, .aspect_ratio = "16:9", .audio = false }, .{ .whitespace = .indent_4 });
    defer allocator.free(longest);
    const asked = try media_job.parse(tool, allocator, longest);
    defer allocator.free(asked.prompt);
    try std.testing.expectEqual(600, asked.seconds.?);
}

test "a length is sent as it was asked for or not at all, and one nobody asked for is 5 s or the nearest" {
    const Case = struct { stretches: []const [2]u16, asked: ?u32, sent: error{ InvalidArguments, Unsupported }!u32 };
    const range = &[_][2]u16{.{ 4, 15 }};
    const fixed = &[_][2]u16{ .{ 6, 6 }, .{ 10, 10 } };
    for ([_]Case{
        .{ .stretches = range, .asked = null, .sent = 5 },
        .{ .stretches = range, .asked = 4, .sent = 4 },
        .{ .stretches = range, .asked = 15, .sent = 15 },
        .{ .stretches = range, .asked = 3, .sent = error.Unsupported },
        .{ .stretches = range, .asked = 16, .sent = error.Unsupported },
        .{ .stretches = range, .asked = 0, .sent = error.Unsupported },
        .{ .stretches = range, .asked = 1800, .sent = error.Unsupported },
        .{ .stretches = &.{.{ 8, 12 }}, .asked = null, .sent = 8 },
        .{ .stretches = &.{.{ 1, 3 }}, .asked = null, .sent = 3 },
        .{ .stretches = fixed, .asked = null, .sent = 6 },
        .{ .stretches = &.{ .{ 10, 10 }, .{ 3, 3 } }, .asked = null, .sent = 3 },
        .{ .stretches = fixed, .asked = 10, .sent = 10 },
        .{ .stretches = fixed, .asked = 8, .sent = error.Unsupported },
        // The model list does not say: the gateway decides.
        .{ .stretches = &.{}, .asked = null, .sent = 5 },
        .{ .stretches = &.{}, .asked = 1, .sent = 1 },
        .{ .stretches = &.{}, .asked = 600, .sent = 600 },
        .{ .stretches = &.{}, .asked = 0, .sent = error.InvalidArguments },
        .{ .stretches = &.{}, .asked = 601, .sent = error.InvalidArguments },
    }) |case| {
        var lengths: media_job.Lengths = @splat(@splat(0));
        @memcpy(lengths[0..case.stretches.len], case.stretches);
        try std.testing.expectEqual(case.sent, media_job.chooseLength(&lengths, case.asked));
    }
}

test "GenerateVideo asks for the length, shape and sound of the call, and tells of the video only what the gateway said" {
    const Gateway = struct {
        /// Added to the answer, which says at once that the job is done.
        said: []const u8,
        body: [256]u8 = undefined,
        body_len: usize = 0,

        fn perform(context: ?*anyopaque, request: http.HttpRequest, _: *const http.Cancellation, buffer: []u8) http.Error!http.Response {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (request.stream) |stream| {
                var reader: std.Io.Reader = .fixed("\x00\x00\x00\x18ftypisom rest of the video");
                stream.receive_fn(stream.context, "video/mp4", null, &reader);
                return .{ .status = 200, .body = &.{} };
            }
            if (request.method != .post) return error.Unexpected;
            @memcpy(self.body[0..request.body.len], request.body);
            self.body_len = request.body.len;
            return .{ .status = 200, .body = std.fmt.bufPrint(buffer, "{{\"task_id\":\"vid_1\",\"status\":\"completed\"{s}}}", .{self.said}) catch unreachable };
        }
        fn read(_: *anyopaque, out: []u8) ?usize {
            @memcpy(out[0..13], "synthetic-key");
            return 13;
        }
        fn commit(_: *anyopaque, _: *const media_job.Id, _: ?*std.Io.Reader, _: ?u64, _: *const http.Cancellation) media_job.Outcome {
            return .{ .saved = media_job.Receipt.init("generated-videos/a.mp4", 28) catch unreachable };
        }
    };
    const plain = "{\"model\":\"fixture-video\",\"input\":{\"prompt\":\"a black screen\"},\"parameters\":{\"duration\":5,\"resolution\":\"720p\",\"ratio\":\"16:9\"}}";
    for ([_]struct { said: []const u8, told: []const u8, seconds: ?u32 = null, ratio: media_job.Ratio = .@"16:9", audio: bool = true, body: []const u8 = plain }{
        .{ .said = "", .told = "" },
        .{
            .said = "",
            .told = "",
            .audio = false,
            .body = "{\"model\":\"fixture-video\",\"input\":{\"prompt\":\"a black screen\"},\"parameters\":{\"duration\":5,\"resolution\":\"720p\",\"ratio\":\"16:9\",\"audio\":false}}",
        },
        .{
            .said = ",\"seconds\":10,\"ratio\":\"9:16\"",
            .told = "\"duration_seconds\":10,\"aspect_ratio\":\"9:16\",",
            .seconds = 10,
            .ratio = .@"9:16",
            .body = "{\"model\":\"fixture-video\",\"input\":{\"prompt\":\"a black screen\"},\"parameters\":{\"duration\":10,\"resolution\":\"720p\",\"ratio\":\"9:16\"}}",
        },
        // It made another one.
        .{ .said = ",\"seconds\":5.041667,\"ratio\":\"21:9\"", .told = "\"duration_seconds\":5.041667,\"aspect_ratio\":\"21:9\"," },
        .{ .said = ",\"seconds\":5", .told = "\"duration_seconds\":5," },
        .{ .said = ",\"ratio\":\"1:1\"", .told = "\"aspect_ratio\":\"1:1\"," },
        .{ .said = ",\"seconds\":null,\"ratio\":\"\"", .told = "" },
        .{ .said = ",\"seconds\":0,\"ratio\":null", .told = "" },
        .{ .said = ",\"seconds\":\"5\",\"ratio\":169", .told = "" },
        .{ .said = ",\"seconds\":-5,\"ratio\":\"adaptive\"", .told = "" },
        .{ .said = ",\"seconds\":1e300,\"ratio\":\"0:9\"", .told = "" },
        .{ .said = ",\"seconds\":1e-300,\"ratio\":\"9\"", .told = "" },
        .{ .said = ",\"seconds\":{\"a\":1},\"ratio\":\"16:9:1\"", .told = "" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.said});
        var gateway: Gateway = .{ .said = case.said };
        const transport: http.Transport = .{ .context = &gateway, .perform_fn = Gateway.perform };
        const io = images.ManualClock.start(true);
        var call: images.Call = .{
            .cancellation = http.Cancellation.init(transport),
            .deadline_ns = std.Io.Timestamp.now(io, .awake).nanoseconds + 60 * std.time.ns_per_s,
            .io = io,
        };
        var evidence: media_job.Evidence = .{};
        const outcome = media_job.perform(tool, std.testing.allocator, .{
            .endpoint = "https://videos.example.test/v1/videos",
            .source = "fixture-source",
            .model = "fixture-video",
            .credential = .{ .context = &gateway, .read_fn = Gateway.read },
            .transport = transport,
            .output = .{ .context = &gateway, .commit_fn = Gateway.commit },
        }, .{ .prompt = "a black screen", .seconds = case.seconds, .ratio = case.ratio, .audio = case.audio }, &call, &evidence);
        try std.testing.expectEqualStrings(case.body, gateway.body[0..gateway.body_len]);
        var buffer: [media_job.result_bytes]u8 = undefined;
        var wanted: [256]u8 = undefined;
        try std.testing.expectEqualStrings(
            try std.fmt.bufPrint(&wanted, "{{\"status\":\"saved\",{s}\"path\":\"generated-videos/a.mp4\",\"media_type\":\"video/mp4\",\"size_bytes\":28}}", .{case.told}),
            try media_job.result(tool, &buffer, outcome, .{ .seconds = call.seconds, .ratio = call.ratio }),
        );
    }
}

test "GenerateVideo names the lengths there are, and its longest results fit" {
    var buffer: [media_job.result_bytes]u8 = undefined;
    for ([_]struct { []const [2]u16, []const u8 }{
        .{ &.{.{ 4, 15 }}, "4-15" },
        .{ &.{ .{ 5, 5 }, .{ 10, 10 } }, "5, 10" },
    }) |case| {
        var facts: media_job.Facts = .{ .reason = .duration_unsupported };
        @memcpy(facts.lengths[0..case[0].len], case[0]);
        var wanted: [128]u8 = undefined;
        try std.testing.expectEqualStrings(
            try std.fmt.bufPrint(&wanted, "{{\"status\":\"not_sent\",\"reason\":\"duration_unsupported\",\"duration_seconds\":\"{s}\"}}", .{case[1]}),
            try media_job.result(tool, &buffer, .{ .failed = .not_sent }, facts),
        );
    }
    const full = std.math.maxInt(u16);
    _ = try media_job.result(tool, &buffer, .{ .failed = .not_sent }, .{ .reason = .duration_unsupported, .lengths = @splat(.{ full - 1, full }) });
    const max_path_bytes = @typeInfo(@FieldType(media_job.Receipt, "path")).array.len;
    const path = "a" ** (max_path_bytes - tool.extension.len) ++ tool.extension;
    _ = try media_job.result(tool, &buffer, .{ .saved = try .init(path, media_job.max_file_bytes) }, .{ .seconds = 99_999.123456789012, .ratio = .{ full, full } });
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
        var evidence: media_job.Evidence = .{};
        const outcome = media_job.perform(tool, std.testing.allocator, input, .{ .prompt = "a black screen" }, &call, &evidence);
        try std.testing.expectEqual(case.failure, std.meta.activeTag(outcome.failed));
        try std.testing.expectEqual(case.reason, call.reason);
        try std.testing.expectEqual(case.requests, fixture.requests);
        // A refusal for concurrency submitted nothing; any other answer may have.
        try std.testing.expectEqual(case.failure != .not_sent and case.failure != .cancelled, call.sent);
        var buffer: [media_job.result_bytes]u8 = undefined;
        const encoded = try media_job.result(tool, &buffer, outcome, .{ .reason = call.reason });
        try std.testing.expect(std.mem.startsWith(u8, encoded, "{\"status\":\""));
        try std.testing.expectEqual(case.reason != null, std.mem.indexOf(u8, encoded, ",\"reason\":\"") != null);
    }
    var buffer: [media_job.result_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("{\"status\":\"outcome_unknown\",\"reason\":\"insufficient_balance\"}", try media_job.result(tool, &buffer, .{ .failed = .outcome_unknown }, .{ .reason = .insufficient_balance }));
    try std.testing.expectEqualStrings(
        "{\"status\":\"not_sent\",\"reason\":\"previous_outcome_unknown\",\"message\":\"This call was not submitted and costs nothing. An earlier one in this turn ended without its file and may still be charged. If the user wants another, ask them to request it after this turn ends.\"}",
        try media_job.result(tool, &buffer, .{ .failed = .not_sent }, .{ .reason = .previous_outcome_unknown }),
    );
    try std.testing.expect(std.mem.indexOf(u8, try media_job.result(tool, &buffer, .{ .failed = .submitted }, .{}), "in this reply and in generated-videos/. Do not wait") != null);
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
        fn look(self: *@This(), cancellation: *http.Cancellation, evidence: *media_job.Evidence) !media_job.Look {
            const transport: http.Transport = .{ .context = self, .perform_fn = perform };
            return media_job.fetch(.video, std.testing.allocator, self.io, .{
                .endpoint = "https://videos.example.test/v1/videos",
                .source = "fixture-source",
                .credential = .{ .context = self, .read_fn = read },
                .transport = transport,
                .output = .{ .context = self, .commit_fn = commit },
            }, &try media_job.Id.init("vid_1"), cancellation, evidence);
        }
    };
    // The waits alone move the time.
    const io = images.ManualClock.start(true);
    var cancellation: http.Cancellation = .{};
    var evidence: media_job.Evidence = .{};
    var gateway: Gateway = .{ .io = io };
    try std.testing.expectEqualDeep(media_job.Look{ .saved = try .init("generated-videos/a.mp4", 28) }, try gateway.look(&cancellation, &evidence));
    try std.testing.expectEqual([2]usize{ 1, 1 }, gateway.requests);
    // Asked about a moment ago: refused, and left to the next look.
    var recent: Gateway = .{ .io = io };
    recent.asked_ns = recent.now();
    try std.testing.expectEqual(.unanswered, try recent.look(&cancellation, &evidence));
    try std.testing.expectEqual(media_job.Evidence{ .stage = .query, .http_status = 429 }, evidence);
    try std.testing.expectEqual([2]usize{ 1, 0 }, recent.requests);
    var stopped: Gateway = .{ .io = io, .stop = &cancellation };
    try std.testing.expectEqual(.pending, try stopped.look(&cancellation, &evidence));
    try std.testing.expectEqual([2]usize{ 1, 0 }, stopped.requests);
}
