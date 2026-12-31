//! Model-facing GenerateAudio contract, and what the gateway's audio jobs are
//! asked for and answer. `media_job.zig` runs them.
const std = @import("std");
const audio_format = @import("metawork_audio_format");
const http = @import("agent_http_transport");
const images = @import("image_generation.zig");
const media_job = @import("media_job.zig");

pub const name = "GenerateAudio";
pub const description = "Generate one new MP3 audio file from a prompt and save it in the current workspace: a narration, a conversation between several voices or a podcast, with background music and sound effects if wanted, or music or sound effects alone. The audio plays in the conversation after a successful save. The saved audio becomes a result of this turn automatically. If it is material for another file, present that other file instead. After submission, the remote job may complete and be charged even if the local call fails or stops. Do not automatically submit another generation after a failure.";
pub const schema =
    \\{"type":"object","properties":{"prompt":{"type":"string","description":"Describe the requested audio, in at most 10,000 characters: the voices and their tone, every line to be spoken, any music or sound effects, and the length, up to 6 minutes. Write out all the spoken lines in full."}},"required":["prompt"],"additionalProperties":false}
;

/// What the gateway takes in one request.
const max_prompt_characters = 10_000;

pub const tool: media_job.Tool = .{
    .name = name,
    .endpoint_path = "/v1/audio/generations",
    .media_type = audio_format.Format.mp3.mediaType(),
    .extension = ".mp3",
    .directory = "generated-audio",
    .max_prompt_bytes = max_prompt_characters * 4,
    .max_prompt_characters = max_prompt_characters,
    .states = .initComptime(.{
        .{ "queued", .pending },     .{ "processing", .pending },
        .{ "completed", .complete }, .{ "failed", .failed },
        .{ "cancelled", .failed },
    }),
    .body_fn = jobBody,
    .delivery = .{ .file = "audio" },
    .accept_fn = acceptMp3,
};

/// The gateway refuses a request with any field it does not know.
fn jobBody(allocator: std.mem.Allocator, model: []const u8, asked: media_job.Request) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .model = model,
        .generation_mode = "audio_generation",
        .prompt = asked.prompt,
        .response_format = "mp3",
    }, .{});
}

/// Judged by its content alone: what a file server says of the type is its
/// own affair, and what the Host saves is an MP3 or nothing.
fn acceptMp3(_: ?[]const u8, _: ?u64, reader: *std.Io.Reader) media_job.Tool.Acceptance {
    const header = reader.peek(audio_format.header_bytes) catch |err| return switch (err) {
        error.EndOfStream => .refused,
        error.ReadFailed => .unread,
    };
    return if (audio_format.recognize(header) == .mp3) .accepted else .refused;
}

test "GenerateAudio says what it makes, what the prompt must hold and that a job may be charged" {
    for ([_][]const u8{ "narration", "conversation", "podcast", "music and sound effects", "or music or sound effects alone", "result of this turn automatically", "present that other file", "material for another file", "charged even if", "Do not automatically submit" }) |required|
        try std.testing.expect(std.mem.indexOf(u8, description, required) != null);
    for ([_][]const u8{ "10,000 characters", "every line to be spoken", "up to 6 minutes" }) |required|
        try std.testing.expect(std.mem.indexOf(u8, schema, required) != null);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, schema, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.object.get("properties").?.object.count());
}

test "GenerateAudio counts the prompt in characters, as the gateway does" {
    const allocator = std.testing.allocator;
    const Arguments = struct {
        fn of(text: []const u8, count: usize) ![]u8 {
            const value = try std.testing.allocator.alloc(u8, text.len * count);
            defer std.testing.allocator.free(value);
            for (0..count) |index| @memcpy(value[index * text.len ..][0..text.len], text);
            return std.json.Stringify.valueAlloc(std.testing.allocator, .{ .prompt = value }, .{});
        }
    };
    for ([_][]const u8{ "a", "声", "🎧" }) |text| {
        const longest = try Arguments.of(text, max_prompt_characters);
        defer allocator.free(longest);
        const value = (try media_job.parse(tool, allocator, longest)).prompt;
        defer allocator.free(value);
        try std.testing.expectEqual(text.len * max_prompt_characters, value.len);
        const longer = try Arguments.of(text, max_prompt_characters + 1);
        defer allocator.free(longer);
        try std.testing.expectError(error.InvalidArguments, media_job.parse(tool, allocator, longer));
    }
    for ([_][]const u8{ "", "{}", "{\"prompt\":\" \\n\"}", "{\"prompt\":1}", "{\"prompt\":\"a\",\"duration\":3}", "{\"prompt\":\"a\",\"duration_seconds\":5}", "{\"prompt\":\"a\",\"duration_seconds\":null}", "{\"prompt\":\"a\",\"aspect_ratio\":\"16:9\"}", "{\"prompt\":\"a\",\"prompt\":\"b\"}" }) |arguments|
        try std.testing.expectError(error.InvalidArguments, media_job.parse(tool, allocator, arguments));
}

/// Metask and the file server a finished job names, answering as scripted.
const Fixture = struct {
    const endpoint = "https://audio.example.test/v1/audio/generations";
    const file_url = "https://files.example.test/out/a.mp3?signature=s%2Bg&expires=1";
    const mp3 = "ID3\x04\x00\x00\x00\x00\x00\x00\xff\xfb\x90\x64rest of the audio";
    const Answer = union(enum) { json: struct { u16, []const u8 }, failure: http.Error };
    const Download = union(enum) { status: u16, failure: http.Error, body: []const u8, declared: struct { u64, []const u8 }, broken: []const u8 };

    created: Answer = .{ .json = .{ 202, "{\"id\":\"aud_1\",\"object\":\"audio.generation\",\"status\":\"queued\"}" } },
    queries: []const Answer = &.{.{ .json = .{ 200, completed } }},
    downloads: []const Download = &.{.{ .body = mp3 }},
    stop_at_download: ?usize = null,
    /// What ends the call there is its deadline, not the Run.
    expires: bool = false,
    /// The Run stops the call as the file's answer begins.
    stops_as_it_comes: bool = false,
    call: ?*images.Call = null,
    started_ns: i96 = 0,
    creates: usize = 0,
    queried: usize = 0,
    /// When each of the first queries came, in seconds from the call's start.
    asked_s: [16]u32 = @splat(0),
    downloaded: usize = 0,
    saved: std.ArrayList(u8) = .empty,
    commits: usize = 0,
    /// Whether the output was told that the job ended without a file.
    ended: bool = false,
    /// What had been asked and downloaded as the job was left to the Host, and
    /// what the call's last look came to.
    left: ?struct { [2]usize, media_job.Left } = null,
    /// The call runs out of time as its file is saved.
    expires_as_it_is_saved: bool = false,

    const completed =
        \\{"id":"aud_1","status":"completed","duration_ms":1500,"files":[{"type":"text","role":"transcript","url":"https://files.example.test/t"},{"type":"audio","role":"audio","url":"https:\/\/files.example.test\/out\/a.mp3?signature=s%2Bg\u0026expires=1","duration_ms":1500}]}
    ;

    fn header(request: http.HttpRequest, wanted: []const u8) ?[]const u8 {
        for (request.headers) |entry| if (std.ascii.eqlIgnoreCase(entry.name, wanted)) return entry.value;
        return null;
    }

    fn perform(context: ?*anyopaque, request: http.HttpRequest, _: *const http.Cancellation, buffer: []u8) http.Error!http.Response {
        const self: *Fixture = @ptrCast(@alignCast(context.?));
        if (std.mem.startsWith(u8, request.url, endpoint)) {
            if (request.stream != null or !std.mem.eql(u8, header(request, "Authorization") orelse return error.Unexpected, "Bearer synthetic-key")) return error.Unexpected;
            const answer = if (request.method == .post) created: {
                self.creates += 1;
                const wanted = "{\"model\":\"fixture-audio\",\"generation_mode\":\"audio_generation\",\"prompt\":\"say hello\",\"response_format\":\"mp3\"}";
                if (request.url.len != endpoint.len or !std.mem.eql(u8, request.body, wanted)) return error.Unexpected;
                break :created self.created;
            } else queried: {
                if (!std.mem.eql(u8, request.url[endpoint.len..], "/aud_1")) return error.Unexpected;
                defer self.queried += 1;
                if (self.call) |call| if (self.queried < self.asked_s.len) {
                    self.asked_s[self.queried] = @intCast(@divTrunc(std.Io.Timestamp.now(call.io, .awake).nanoseconds - self.started_ns, std.time.ns_per_s));
                };
                break :queried self.queries[@min(self.queried, self.queries.len - 1)];
            };
            switch (answer) {
                .failure => |failure| return failure,
                .json => |json| {
                    @memcpy(buffer[0..json[1].len], json[1]);
                    return .{ .status = json[0], .body = buffer[0..json[1].len] };
                },
            }
        }
        // Whoever serves the file is told nothing but its address.
        if (!std.mem.eql(u8, request.url, file_url) or request.method != .get or request.headers.len != 0 or request.body.len != 0) return error.Unexpected;
        const stream = request.stream orelse return error.Unexpected;
        defer self.downloaded += 1;
        if (self.stop_at_download == self.downloaded) {
            self.call.?.expired.store(self.expires, .release);
            self.call.?.cancellation.request();
            return error.Cancelled;
        }
        switch (self.downloads[@min(self.downloaded, self.downloads.len - 1)]) {
            .status => |status| return .{ .status = status, .body = &.{} },
            .failure => |failure| return failure,
            .body => |bytes| {
                if (self.stops_as_it_comes) self.call.?.cancellation.request();
                var reader: std.Io.Reader = .fixed(bytes);
                stream.receive_fn(stream.context, null, null, &reader);
            },
            .declared => |declared| {
                var reader: std.Io.Reader = .fixed(declared[1]);
                stream.receive_fn(stream.context, "audio/mpeg", declared[0], &reader);
            },
            .broken => |bytes| {
                var storage: [64]u8 = undefined;
                var broken: Broken = .{ .bytes = bytes, .interface = .{ .vtable = &.{ .stream = Broken.fill }, .buffer = &storage, .seek = 0, .end = 0 } };
                stream.receive_fn(stream.context, "audio/mpeg", null, &broken.interface);
                return error.ReadFailed;
            },
        }
        return .{ .status = 200, .body = &.{} };
    }

    /// Hands over some of a file, then fails as a connection that broke does.
    const Broken = struct {
        bytes: []const u8,
        interface: std.Io.Reader,

        fn fill(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *Broken = @alignCast(@fieldParentPtr("interface", reader));
            if (self.bytes.len == 0) return error.ReadFailed;
            const count = try writer.write(limit.sliceConst(self.bytes));
            self.bytes = self.bytes[count..];
            return count;
        }
    };

    fn read(_: *anyopaque, out: []u8) ?usize {
        @memcpy(out[0..13], "synthetic-key");
        return 13;
    }

    fn commit(context: *anyopaque, id: *const media_job.Id, file: ?*std.Io.Reader, _: ?u64, _: *const http.Cancellation) media_job.Outcome {
        const self: *Fixture = @ptrCast(@alignCast(context));
        std.debug.assert(std.mem.eql(u8, id.view(), "aud_1"));
        const reader = file orelse {
            self.ended = true;
            return .{ .failed = .unavailable };
        };
        self.commits += 1;
        self.saved.clearRetainingCapacity();
        reader.appendRemaining(std.testing.allocator, &self.saved, .limited(1024)) catch return .{ .failed = .download_failed };
        if (self.expires_as_it_is_saved) {
            self.call.?.expired.store(true, .release);
            self.call.?.cancellation.request();
        }
        return .{ .saved = media_job.Receipt.init("generated-audio/a.mp3", self.saved.items.len) catch unreachable };
    }

    fn leave(context: *anyopaque, id: *const media_job.Id, last: media_job.Left) void {
        const self: *Fixture = @ptrCast(@alignCast(context));
        std.debug.assert(self.left == null and std.mem.eql(u8, id.view(), "aud_1"));
        self.left = .{ .{ self.queried, self.downloaded }, last };
    }

    /// One look from outside the call.
    fn look(self: *Fixture, evidence: *media_job.Evidence) !media_job.Look {
        const transport: http.Transport = .{ .context = self, .perform_fn = perform };
        var cancellation: http.Cancellation = .init(transport);
        return media_job.fetch(.audio, std.testing.allocator, std.testing.io, .{
            .endpoint = endpoint,
            .source = "fixture-source",
            .credential = .{ .context = self, .read_fn = read },
            .transport = transport,
            .output = .{ .context = self, .commit_fn = commit },
        }, &try media_job.Id.init("aud_1"), &cancellation, evidence);
    }

    fn run(self: *Fixture, deadline_ms: u32, evidence: *media_job.Evidence, buffer: []u8) !struct { outcome: media_job.Outcome, sent: bool, text: []const u8 } {
        const transport: http.Transport = .{ .context = self, .perform_fn = perform };
        const input: media_job.Input = .{
            .endpoint = endpoint,
            .source = "fixture-source",
            .model = "fixture-audio",
            .credential = .{ .context = self, .read_fn = read },
            .transport = transport,
            .output = .{ .context = self, .commit_fn = commit, .leave_fn = leave },
        };
        try input.validate(tool);
        // The waits alone move the time.
        const io = images.ManualClock.start(true);
        var call: images.Call = .{
            .cancellation = http.Cancellation.init(transport),
            .deadline_ns = std.Io.Timestamp.now(io, .awake).nanoseconds + @as(i96, deadline_ms) * std.time.ns_per_ms,
            .io = io,
        };
        self.call = &call;
        self.started_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
        const outcome = media_job.perform(tool, std.testing.allocator, input, .{ .prompt = "say hello" }, &call, evidence);
        return .{ .outcome = outcome, .sent = call.sent, .text = try media_job.result(tool, buffer, outcome, .{ .reason = call.reason, .seconds = call.seconds, .ratio = call.ratio }) };
    }
};

test "GenerateAudio submits one job, asks until it is done and downloads its file without the credential" {
    var fixture: Fixture = .{
        .queries = &.{
            .{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"queued\",\"files\":null}" } },
            .{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"processing\",\"files\":[]}" } },
            // A look that learns nothing is made again, later each time, until
            // one is answered.
            .{ .failure = error.ReadFailed },
            .{ .json = .{ 400, "{}" } },
            .{ .json = .{ 404, "{}" } },
            .{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"processing\"}" } },
            // So is one that does not get the finished file.
            .{ .json = .{ 200, Fixture.completed } },
        },
        .downloads = &.{ .{ .failure = error.ConnectFailed }, .{ .status = 503 }, .{ .broken = Fixture.mp3 }, .{ .body = Fixture.mp3 } },
    };
    defer fixture.saved.deinit(std.testing.allocator);
    var evidence: media_job.Evidence = .{};
    var buffer: [media_job.result_bytes]u8 = undefined;
    const done = try fixture.run(media_job.timeout_ns / std.time.ns_per_ms, &evidence, &buffer);
    try std.testing.expectEqualStrings("{\"status\":\"saved\",\"path\":\"generated-audio/a.mp3\",\"media_type\":\"audio/mpeg\",\"size_bytes\":31}", done.text);
    try std.testing.expectEqualStrings(Fixture.mp3, fixture.saved.items);
    try std.testing.expectEqual([4]usize{ 1, 10, 4, 2 }, [4]usize{ fixture.creates, fixture.queried, fixture.downloaded, fixture.commits });
    try std.testing.expectEqualSlices(u32, &.{ 5, 10, 15, 25, 45, 75, 80, 90, 110, 140 }, fixture.asked_s[0..10]);
    try std.testing.expectEqual(media_job.Evidence{ .stage = .download, .http_status = 200 }, evidence);
}

test "every way GenerateAudio fails has one result, and none names the file's address" {
    const Case = struct {
        created: ?Fixture.Answer = null,
        queries: ?[]const Fixture.Answer = null,
        downloads: []const Fixture.Download = &.{.{ .body = Fixture.mp3 }},
        stop_at_download: ?usize = null,
        stops_as_it_comes: bool = false,
        /// What ends the call at `stop_at_download` is its deadline.
        expires: bool = false,
        text: []const u8,
        queried: ?usize = null,
        downloaded: usize = 0,
    };
    const invalid = "{\"status\":\"invalid_response\"}";
    const submitted = "{\"status\":\"submitted\",\"message\":\"The job was accepted and may be charged, but its file is not here yet. While MetaWork is open it keeps trying to fetch the file, for up to 24 hours from submission. If it succeeds, the file appears in this reply and in generated-audio/. Do not wait for it, check for it repeatedly or submit it again. Tell the user this, and go on with what does not need the file. If the user later asks for something that needs it, look there first.\"}";
    for ([_]Case{
        // The job was never taken.
        .{ .created = .{ .json = .{ 400, "{\"error\":{\"code\":\"content_policy_violation\"}}" } }, .text = "{\"status\":\"provider_rejected\",\"reason\":\"content_rejected\"}" },
        .{ .created = .{ .json = .{ 402, "{\"error\":{\"code\":\"insufficient_balance\"}}" } }, .text = "{\"status\":\"outcome_unknown\",\"reason\":\"insufficient_balance\"}" },
        .{ .created = .{ .json = .{ 403, "{\"error\":{\"code\":\"vip_level_insufficient\"}}" } }, .text = "{\"status\":\"provider_rejected\"}" },
        .{ .created = .{ .json = .{ 429, "{\"error\":{\"code\":\"rate_limited\"}}" } }, .text = "{\"status\":\"provider_rejected\"}" },
        .{ .created = .{ .json = .{ 202, "{\"id\":\"aud/1\",\"status\":\"queued\"}" } }, .text = "{\"status\":\"outcome_unknown\",\"reason\":\"timeout\"}" },
        // It ended without a file.
        .{ .queries = &.{.{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"failed\"}" } }}, .text = "{\"status\":\"provider_rejected\"}" },
        .{ .queries = &.{.{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"cancelled\"}" } }}, .text = "{\"status\":\"provider_rejected\"}" },
        // Nothing says how it is, four looks in a row: it is left to the Host.
        .{ .queries = &.{.{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"paused\"}" } }}, .text = submitted, .queried = 4 },
        .{ .queries = &.{.{ .json = .{ 400, "{}" } }}, .text = submitted, .queried = 4 },
        .{ .queries = &.{.{ .json = .{ 404, "{}" } }}, .text = submitted, .queried = 4 },
        .{ .queries = &.{.{ .json = .{ 200, "{\"id\":\"aud_2\",\"status\":\"completed\"}" } }}, .text = submitted, .queried = 4 },
        .{ .queries = &.{.{ .failure = error.ConnectFailed }}, .text = submitted, .queried = 4 },
        // Still being made as the call runs out of time.
        .{ .queries = &.{.{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"processing\"}" } }}, .text = submitted, .queried = 131 },
        // It is done, and names no address a file is taken from.
        .{ .queries = &.{.{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"completed\"}" } }}, .text = invalid },
        .{ .queries = &.{.{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"completed\",\"files\":[{\"role\":\"cover\",\"url\":\"https://files.example.test/c\"}]}" } }}, .text = invalid },
        .{ .queries = &.{.{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"completed\",\"files\":[{\"role\":\"audio\",\"url\":\"http://files.example.test/a.mp3\"}]}" } }}, .text = invalid },
        .{ .queries = &.{.{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"completed\",\"files\":[{\"role\":\"audio\",\"url\":\"https://user@files.example.test/a.mp3\"}]}" } }}, .text = invalid },
        // The file does not come.
        .{ .downloads = &.{.{ .status = 403 }}, .text = submitted, .queried = 4, .downloaded = 4 },
        .{ .downloads = &.{.{ .broken = Fixture.mp3 }}, .text = submitted, .queried = 4, .downloaded = 4 },
        .{ .stop_at_download = 0, .expires = true, .text = submitted, .queried = 1, .downloaded = 1 },
        // What comes is too large, or no MP3.
        .{ .downloads = &.{.{ .declared = .{ media_job.max_file_bytes + 1, Fixture.mp3 } }}, .text = invalid, .downloaded = 1 },
        .{ .downloads = &.{.{ .failure = error.ResponseTooLarge }}, .text = invalid, .downloaded = 1 },
        .{ .downloads = &.{.{ .body = "<html>not found</html>" }}, .text = invalid, .downloaded = 1 },
        .{ .downloads = &.{.{ .body = "RIFF\x24\x00\x00\x00WAVEfmt " }}, .text = invalid, .downloaded = 1 },
        .{ .downloads = &.{.{ .body = "ID3" }}, .text = invalid, .downloaded = 1 },
        .{ .stop_at_download = 0, .text = "{\"status\":\"cancelled\"}", .downloaded = 1 },
        .{ .stops_as_it_comes = true, .text = "{\"status\":\"cancelled\"}", .downloaded = 1 },
    }) |case| {
        errdefer std.debug.print("expected {s}\n", .{case.text});
        var fixture: Fixture = .{ .downloads = case.downloads, .stop_at_download = case.stop_at_download, .stops_as_it_comes = case.stops_as_it_comes, .expires = case.expires };
        defer fixture.saved.deinit(std.testing.allocator);
        if (case.created) |created| fixture.created = created;
        if (case.queries) |queries| fixture.queries = queries;
        var evidence: media_job.Evidence = .{};
        var buffer: [media_job.result_bytes]u8 = undefined;
        const done = try fixture.run(media_job.timeout_ns / std.time.ns_per_ms, &evidence, &buffer);
        try std.testing.expectEqualStrings(case.text, done.text);
        try std.testing.expectEqual(@as(usize, 1), fixture.creates);
        if (case.queried) |queried| try std.testing.expectEqual(queried, fixture.queried);
        try std.testing.expectEqual(case.downloaded, fixture.downloaded);
        try std.testing.expectEqual(@as(@TypeOf(evidence.stage), if (case.created != null) .submit else if (case.downloaded != 0) .download else .query), evidence.stage);
        try std.testing.expect(done.sent);
        // Only a job that can bring no file any more is given up.
        const taken = case.created == null;
        try std.testing.expectEqual(taken and (done.outcome.failed == .provider_rejected or done.outcome.failed == .invalid_response), fixture.ended);
        // One left to the Host is left once, after the call's last request.
        try std.testing.expectEqual(done.outcome.failed == .submitted, fixture.left != null);
        if (fixture.left) |left| {
            try std.testing.expectEqual([2]usize{ fixture.queried, fixture.downloaded }, left[0]);
            // Four looks learned nothing, or the call ran out of time.
            try std.testing.expectEqual(@as(media_job.Left, if (fixture.queried == 4) .unanswered else .making), left[1]);
        }
    }
}

test "a file the answer to the submission already names is downloaded, whatever the status queries say" {
    var fixture: Fixture = .{
        .created = .{ .json = .{ 200, Fixture.completed } },
        .queries = &.{.{ .json = .{ 400, "{}" } }},
        .downloads = &.{ .{ .status = 503 }, .{ .body = Fixture.mp3 } },
    };
    defer fixture.saved.deinit(std.testing.allocator);
    var evidence: media_job.Evidence = .{};
    var buffer: [media_job.result_bytes]u8 = undefined;
    const done = try fixture.run(media_job.timeout_ns / std.time.ns_per_ms, &evidence, &buffer);
    try std.testing.expect(done.outcome == .saved);
    try std.testing.expectEqual([4]usize{ 1, 0, 2, 1 }, [4]usize{ fixture.creates, fixture.queried, fixture.downloaded, fixture.commits });
}

test "a file saved as the call runs out of time is the call's, and the Host is left nothing to fetch" {
    var fixture: Fixture = .{ .expires_as_it_is_saved = true };
    defer fixture.saved.deinit(std.testing.allocator);
    var evidence: media_job.Evidence = .{};
    var buffer: [media_job.result_bytes]u8 = undefined;
    const done = try fixture.run(media_job.timeout_ns / std.time.ns_per_ms, &evidence, &buffer);
    try std.testing.expect(done.outcome == .saved);
    try std.testing.expectEqual(@as(usize, 1), fixture.commits);
    try std.testing.expect(fixture.left == null and !fixture.ended);
}

test "a look from outside the call asks once, only reads, and says what came of the job" {
    const invalid: media_job.Look = .{ .lost = .invalid_response };
    const Case = struct {
        query: Fixture.Answer = .{ .json = .{ 200, Fixture.completed } },
        download: Fixture.Download = .{ .body = Fixture.mp3 },
        found: media_job.Look,
        /// Of a look that learned nothing.
        got: media_job.Evidence = .{},
        downloaded: usize = 0,
    };
    for ([_]Case{
        .{ .query = .{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"processing\"}" } }, .found = .pending },
        .{ .query = .{ .failure = error.ConnectFailed }, .found = .unanswered, .got = .{ .stage = .query, .transport_error = .connect } },
        .{ .query = .{ .json = .{ 401, "{}" } }, .found = .unanswered, .got = .{ .stage = .query, .http_status = 401 } },
        .{ .query = .{ .json = .{ 429, "{}" } }, .found = .unanswered, .got = .{ .stage = .query, .http_status = 429 } },
        .{ .query = .{ .json = .{ 503, "bad gateway" } }, .found = .unanswered, .got = .{ .stage = .query, .http_status = 503 } },
        .{ .query = .{ .json = .{ 200, "{\"id\":\"aud_2\",\"status\":\"completed\"}" } }, .found = .unanswered, .got = .{ .stage = .query, .http_status = 200 } },
        .{ .query = .{ .json = .{ 404, "{}" } }, .found = .unknown_job },
        .{ .query = .{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"failed\"}" } }, .found = .{ .lost = .provider_rejected } },
        .{ .query = .{ .json = .{ 200, "{\"id\":\"aud_1\",\"status\":\"completed\"}" } }, .found = invalid },
        // Downloaded once: whatever may pass waits for the next look.
        .{ .download = .{ .status = 503 }, .found = .unanswered, .got = .{ .stage = .download, .http_status = 503 }, .downloaded = 1 },
        .{ .download = .{ .status = 403 }, .found = .unanswered, .got = .{ .stage = .download, .http_status = 403 }, .downloaded = 1 },
        .{ .download = .{ .broken = Fixture.mp3 }, .found = .unanswered, .got = .{ .stage = .download, .transport_error = .read }, .downloaded = 1 },
        .{ .download = .{ .failure = error.ResponseTooLarge }, .found = invalid, .downloaded = 1 },
        .{ .download = .{ .body = "<html>not found</html>" }, .found = invalid, .downloaded = 1 },
        .{ .found = .{ .saved = try .init("generated-audio/a.mp3", Fixture.mp3.len) }, .downloaded = 1 },
    }) |case| {
        errdefer std.debug.print("expected {any}\n", .{case.found});
        var fixture: Fixture = .{ .queries = &.{case.query}, .downloads = &.{case.download} };
        defer fixture.saved.deinit(std.testing.allocator);
        var evidence: media_job.Evidence = .{};
        try std.testing.expectEqualDeep(case.found, try fixture.look(&evidence));
        if (case.found == .unanswered) try std.testing.expectEqual(case.got, evidence);
        try std.testing.expectEqual([3]usize{ 0, 1, case.downloaded }, [3]usize{ fixture.creates, fixture.queried, fixture.downloaded });
    }
}

test "the Host knows the job an accepted submission names, and no other answer names one" {
    const id = media_job.submitted(.audio, std.testing.allocator, .{ .status = 202, .body = "{\"id\":\"aud_1\",\"status\":\"queued\"}" }).?;
    try std.testing.expectEqualStrings("aud_1", id.view());
    for ([_]http.Response{
        .{ .status = 429, .body = "{\"id\":\"aud_1\",\"status\":\"queued\"}" },
        .{ .status = 200, .body = "{\"id\":\"aud_1\",\"status\":\"failed\"}" },
        .{ .status = 200, .body = "{\"id\":\"aud/1\",\"status\":\"queued\"}" },
        .{ .status = 200, .body = "<html>" },
    }) |answer| try std.testing.expect(media_job.submitted(.audio, std.testing.allocator, answer) == null);
}
