//! One auxiliary call: a small question put to a model outside a Run, such as
//! the permission reviewer's advice, a Task's automatic title or ViewImage's
//! description.
//!
//! This owns how such a call is made: reasoning, the deadline with its
//! watchdog, cancellation, how a call failed, what it used, masking before the
//! reply leaves the call, and how many of an owner's calls run at once in the
//! background. What is asked, which model answers, and what the answer means
//! stay with each caller.

const std = @import("std");
const completion = @import("../completion.zig");

const Cancellation = completion.Cancellation;
const Usage = completion.Usage;

/// The model a caller routes a call to, and what its route declares of it.
/// The caller picks the route; nothing here chooses or falls back to another.
pub const Route = struct {
    completion: *completion.Completion,
    /// The route's own statement that this model can answer without
    /// reasoning.
    can_disable_reasoning: bool,
    /// The lowest effort the route states the model can be asked for; null
    /// when it states none to choose from. It matters only to a question that
    /// asks to be reasoned about (`Request.reasoning`).
    lowest_effort: ?completion.Effort = null,
    /// Masking applied to the reply before it leaves the call.
    redaction: ?Redaction = null,
};

/// What the caller masks in a reply's text, on the calling thread, before
/// the text leaves the call. It works in place and may only shorten the text.
pub const Redaction = struct {
    context: ?*anyopaque = null,
    /// `sent` is the credential the request carried.
    apply_fn: *const fn (context: ?*anyopaque, text: []u8, sent: []const u8) Masked,

    pub const Masked = struct { len: usize, redacted: bool };
};

/// How much the model reasons before it answers.
pub const Reasoning = enum {
    /// Not at all where the route can turn it off: a short, direct answer.
    /// Where it cannot, the request says nothing and the model keeps its
    /// default.
    off,
    /// With the route's lowest effort, neither less nor the model's default.
    /// Where the route states no effort, as `off`.
    lowest,
};

/// The question and its budget. Every caller states its own budget: none is
/// inherited from the Run or from another caller.
pub const Request = struct {
    system: []const u8 = "",
    messages: []const completion.Message,
    reasoning: Reasoning = .off,
    max_output_tokens: u64,
    /// DNS, TCP and TLS.
    connect_timeout_ms: u32,
    /// The longest wait with no progress on the socket.
    idle_timeout_ms: u32,
};

/// The whole call's bound, on the awake clock. A call without one is bounded
/// by its idle timeout and by whoever holds its cancellation.
pub const Deadline = struct {
    io: std.Io,
    at: std.Io.Clock.Timestamp,

    pub fn after(io: std.Io, milliseconds: u64) Deadline {
        return .{ .io = io, .at = std.Io.Clock.Timestamp.now(io, .awake).addDuration(.{
            .raw = std.Io.Duration.fromMilliseconds(@intCast(@min(milliseconds, std.math.maxInt(i64)))),
            .clock = .awake,
        }) };
    }

    pub fn expired(self: Deadline) bool {
        return std.Io.Clock.Timestamp.now(self.io, .awake).compare(.gte, self.at);
    }
};

/// How the model stopped. Only `finished` is a whole answer.
pub const Ending = enum {
    finished,
    /// The answer stopped at the output budget; its text may be empty.
    output_limit,
    /// A stop sequence, refusal or content filter ended the answer.
    incomplete,
};

pub const Reply = struct {
    result: completion.Result,
    /// The text's length after the route's masking.
    len: usize,
    redacted: bool = false,

    pub fn text(self: *const Reply) []const u8 {
        return self.result.text[0..self.len];
    }

    pub fn usage(self: *const Reply) Usage {
        return self.result.usage;
    }

    pub fn ending(self: *const Reply) Ending {
        return switch (self.result.stop_reason) {
            .end_turn => .finished,
            .max_tokens => .output_limit,
            .stop_sequence, .refusal, .content_filter => .incomplete,
        };
    }

    pub fn deinit(self: *Reply) void {
        std.crypto.secureZero(u8, self.result.text);
        self.result.deinit();
        self.* = undefined;
    }
};

pub const Failure = union(enum) {
    /// Whoever holds the cancellation stopped the call. A reply that had
    /// already arrived was paid for: its usage stays; null when none had.
    cancelled: ?Usage,
    /// The deadline passed, with the usage of a reply that had arrived.
    timeout: ?Usage,
    /// The watchdog that bounds the call could not run: no call was made
    /// (null), or the call was stopped (the usage of a reply that arrived).
    watchdog_unavailable: ?Usage,
    /// The Completion failed; no reply arrived.
    completion: completion.Failure,

    /// What the model reported using, when it replied at all.
    pub fn usage(self: Failure) ?Usage {
        return switch (self) {
            .cancelled, .timeout, .watchdog_unavailable => |value| value,
            .completion => null,
        };
    }
};

pub const Outcome = union(enum) {
    reply: Reply,
    failure: Failure,

    pub fn usage(self: *const Outcome) ?Usage {
        return switch (self.*) {
            .reply => |*value| value.usage(),
            .failure => |failure| failure.usage(),
        };
    }

    pub fn deinit(self: *Outcome) void {
        switch (self.*) {
            .reply => |*value| value.deinit(),
            .failure => {},
        }
        self.* = .{ .failure = .{ .cancelled = null } };
    }
};

fn asked(route: Route, reasoning: Reasoning) completion.Reasoning {
    if (reasoning == .lowest) if (route.lowest_effort) |effort| return .{ .effort = effort };
    return if (route.can_disable_reasoning) .off else .unstated;
}

/// Makes one call. It returns once the Completion and the watchdog are both
/// quiescent, so the route and the cancellation may go as soon as it does.
/// Each call takes a fresh cancellation token; whoever holds it may cancel
/// from another thread. With a deadline the whole call is bounded by it, and a
/// reply that lands after the deadline or a cancellation is never returned.
pub fn call(route: Route, request: Request, cancellation: *Cancellation, deadline: ?Deadline) Outcome {
    if (cancellation.isRequested()) return .{ .failure = .{ .cancelled = null } };
    if (deadline) |bound| if (bound.expired()) return .{ .failure = .{ .timeout = null } };
    var watchdog: Watchdog = .{ .cancellation = cancellation, .deadline = deadline orelse undefined };
    const thread: ?std.Thread = if (deadline != null)
        std.Thread.spawn(.{}, Watchdog.run, .{&watchdog}) catch return .{ .failure = .{ .watchdog_unavailable = null } }
    else
        null;
    const outcome = route.completion.complete(.{
        .system = request.system,
        .messages = request.messages,
        .max_output_tokens = request.max_output_tokens,
        .reasoning = asked(route, request.reasoning),
        .connect_timeout_ms = request.connect_timeout_ms,
        .idle_timeout_ms = request.idle_timeout_ms,
    }, cancellation);
    if (thread) |running| {
        watchdog.finished.set(deadline.?.io);
        running.join();
    }
    var reply: Reply = switch (outcome) {
        .failure => |failure| {
            if (watchdog.timed_out.load(.acquire)) return .{ .failure = .{ .timeout = null } };
            if (watchdog.failed.load(.acquire)) return .{ .failure = .{ .watchdog_unavailable = null } };
            if (cancellation.isRequested()) return .{ .failure = .{ .cancelled = null } };
            if (deadline) |bound| if (bound.expired()) return .{ .failure = .{ .timeout = null } };
            return .{ .failure = .{ .completion = failure } };
        },
        .result => |result| .{ .result = result, .len = result.text.len },
    };
    const late: ?Failure = if (watchdog.timed_out.load(.acquire))
        .{ .timeout = reply.usage() }
    else if (watchdog.failed.load(.acquire))
        .{ .watchdog_unavailable = reply.usage() }
    else if (cancellation.isRequested())
        .{ .cancelled = reply.usage() }
    else if (deadline != null and deadline.?.expired())
        .{ .timeout = reply.usage() }
    else
        null;
    if (late) |failure| {
        reply.deinit();
        return .{ .failure = failure };
    }
    if (route.redaction) |redaction| {
        const masked = redaction.apply_fn(redaction.context, reply.result.text, route.completion.credential);
        std.debug.assert(masked.len <= reply.result.text.len);
        std.crypto.secureZero(u8, reply.result.text[masked.len..]);
        reply.len = masked.len;
        reply.redacted = masked.redacted;
    }
    return .{ .reply = reply };
}

/// Waits for the call to finish or the deadline to pass, whichever is first;
/// it never polls. A wait ends early only to look at the clock again.
const Watchdog = struct {
    cancellation: *Cancellation,
    deadline: Deadline,
    finished: std.Io.Event = .unset,
    timed_out: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *Watchdog) void {
        while (!self.finished.isSet()) {
            if (self.deadline.expired()) {
                self.timed_out.store(true, .release);
                self.cancellation.request();
                return;
            }
            self.finished.waitTimeout(self.deadline.io, .{ .deadline = self.deadline.at }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    self.failed.store(true, .release);
                    self.cancellation.request();
                    return;
                },
            };
        }
    }
};

/// How a finished job tells its owner to come and reap it.
pub const Wake = struct {
    context: ?*anyopaque = null,
    wake_fn: *const fn (?*anyopaque) bool,
};

/// At most `capacity` auxiliary calls of one owner in the background, each on
/// its own thread. Only the owner's thread starts, cancels and reaps them; a
/// job's thread touches only its own `Work`. A job holds nothing of its
/// owner's state: it owns what it needs, and what it brings back the owner
/// checks against its own state before using it.
///
/// `Work` runs the call with `run(*Work, *Cancellation)` and releases what it
/// owns with `deinit(*Work)`.
pub fn Jobs(comptime Work: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        pub const limit = capacity;

        pub const Job = struct {
            allocator: std.mem.Allocator,
            work: Work,
            cancellation: Cancellation,
            wake: Wake,
            thread: ?std.Thread = null,
            done: std.atomic.Value(bool) = .init(false),

            fn execute(self: *Job) void {
                self.work.run(&self.cancellation);
                self.done.store(true, .release);
                _ = self.wake.wake_fn(self.wake.context);
            }

            /// The job keeps its place until it is reaped.
            pub fn cancel(self: *Job) void {
                self.cancellation.request();
            }
        };

        jobs: [capacity]?*Job = @splat(null),

        pub fn full(self: *const Self) bool {
            for (self.jobs) |entry| if (entry == null) return false;
            return true;
        }

        /// Starts `work` on its own thread; the lane owns it from then on. On
        /// failure nothing was started and the caller still owns `work`.
        pub fn start(self: *Self, allocator: std.mem.Allocator, work: Work, cancellation: Cancellation, wake: Wake) (error{Full} || std.mem.Allocator.Error || std.Thread.SpawnError)!*Job {
            const slot = for (&self.jobs) |*entry| {
                if (entry.* == null) break entry;
            } else return error.Full;
            const job = try allocator.create(Job);
            errdefer allocator.destroy(job);
            job.* = .{ .allocator = allocator, .work = work, .cancellation = cancellation, .wake = wake };
            job.thread = try std.Thread.spawn(.{}, Job.execute, .{job});
            slot.* = job;
            return job;
        }

        /// A finished job, joined and out of its place, for the owner to
        /// settle and then `destroy`.
        pub fn reap(self: *Self) ?*Job {
            for (&self.jobs) |*entry| {
                const job = entry.* orelse continue;
                if (!job.done.load(.acquire)) continue;
                job.thread.?.join();
                job.thread = null;
                entry.* = null;
                return job;
            }
            return null;
        }

        /// Cancels a running job and waits for its thread: the next one in
        /// place, out of it, for the owner to settle and then `destroy`. For
        /// shutdown, after which nothing starts again.
        pub fn stop(self: *Self) ?*Job {
            for (&self.jobs) |*entry| {
                const job = entry.* orelse continue;
                job.cancel();
                job.thread.?.join();
                job.thread = null;
                entry.* = null;
                return job;
            }
            return null;
        }

        pub fn destroy(job: *Job) void {
            job.cancel();
            if (job.thread) |thread| thread.join();
            job.work.deinit();
            const allocator = job.allocator;
            allocator.destroy(job);
        }
    };
}

const testing = std.testing;

const FakeTransport = struct {
    response: []const u8 = "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"answer\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":3,\"output_tokens\":5}}",
    status: u16 = 200,
    failure: ?completion.TransportError = null,
    block_until_cancel: bool = false,
    /// Requests cancellation while the reply is on its way back.
    cancel_on_response: ?*Cancellation = null,
    calls: usize = 0,
    entered: std.Io.Event = .unset,
    observed_cancellation: bool = false,
    body: [4096]u8 = undefined,
    body_len: usize = 0,

    fn port(self: *FakeTransport) completion.Transport {
        return .{ .context = self, .perform_fn = perform };
    }

    fn perform(context: ?*anyopaque, request: completion.HttpRequest, cancellation: *const Cancellation, buffer: []u8) completion.TransportError!completion.TransportResponse {
        const self: *FakeTransport = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (request.body.len > self.body.len) return error.Unexpected;
        @memcpy(self.body[0..request.body.len], request.body);
        self.body_len = request.body.len;
        self.entered.set(testing.io);
        if (self.block_until_cancel) {
            const guard = Deadline.after(testing.io, 2000);
            while (!cancellation.isRequested()) {
                if (guard.expired()) return error.Unexpected;
                @constCast(cancellation).event.waitTimeout(testing.io, .{ .duration = .{
                    .raw = std.Io.Duration.fromMilliseconds(5),
                    .clock = .awake,
                } }) catch {};
            }
            self.observed_cancellation = true;
            return error.Cancelled;
        }
        if (self.cancel_on_response) |token| token.request();
        if (self.failure) |failure| return failure;
        @memcpy(buffer[0..self.response.len], self.response);
        return .{ .status = self.status, .body = buffer[0..self.response.len] };
    }

    fn sent(self: *const FakeTransport) []const u8 {
        return self.body[0..self.body_len];
    }

    fn owner(self: *FakeTransport, protocol: completion.Protocol) !*completion.Completion {
        return completion.Completion.init(testing.allocator, self.port(), .{
            .target = .{ .provider_id = "fixture-provider", .protocol = protocol, .base_url = "https://example.test/v1", .model = "m" },
            .credential = "fixture-credential",
        });
    }
};

const test_request: Request = .{
    .system = "s",
    .messages = &.{.{ .role = .user, .text = "hi" }},
    .max_output_tokens = 8,
    .connect_timeout_ms = 1_000,
    .idle_timeout_ms = 1_000,
};

test "a route that declares it can turn reasoning off sends the protocol's own control, and one that does not sends the plain request" {
    for ([_]struct { protocol: completion.Protocol, field: []const u8 }{
        .{ .protocol = .openai_responses, .field = ",\"reasoning\":{\"effort\":\"none\"}" },
        .{ .protocol = .openai_chat_completions, .field = ",\"reasoning_effort\":\"none\"" },
        .{ .protocol = .anthropic_messages, .field = ",\"thinking\":{\"type\":\"disabled\"}" },
        .{ .protocol = .gemini_native, .field = ",\"thinkingConfig\":{\"thinkingBudget\":0}" },
    }) |case| {
        var bodies: [2][4096]u8 = undefined;
        var lengths: [2]usize = undefined;
        for ([_]bool{ false, true }, 0..) |can_disable_reasoning, index| {
            var fake: FakeTransport = .{ .failure = error.ConnectFailed };
            const owner = try fake.owner(case.protocol);
            defer owner.deinit();
            var cancellation = owner.newCancellation();
            var outcome = call(.{ .completion = owner, .can_disable_reasoning = can_disable_reasoning }, test_request, &cancellation, null);
            defer outcome.deinit();
            try testing.expectEqual(completion.Failure{ .transport_failed = .connect }, outcome.failure.completion);
            @memcpy(bodies[index][0..fake.body_len], fake.sent());
            lengths[index] = fake.body_len;
        }
        const plain = bodies[0][0..lengths[0]];
        const disabled = bodies[1][0..lengths[1]];
        try testing.expect(std.mem.indexOf(u8, plain, "reasoning") == null and std.mem.indexOf(u8, plain, "thinking") == null);
        // Turning reasoning off adds the one field and changes nothing else.
        const at = std.mem.indexOf(u8, disabled, case.field) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(plain.len + case.field.len, disabled.len);
        try testing.expectEqualStrings(plain[0..at], disabled[0..at]);
        try testing.expectEqualStrings(plain[at..], disabled[at + case.field.len ..]);

        // The same request through the Completion directly, with nothing
        // asked of reasoning, is the plain body byte for byte.
        var direct: FakeTransport = .{ .failure = error.ConnectFailed };
        const owner = try direct.owner(case.protocol);
        defer owner.deinit();
        var cancellation = owner.newCancellation();
        _ = owner.complete(.{ .system = test_request.system, .messages = test_request.messages, .max_output_tokens = test_request.max_output_tokens, .connect_timeout_ms = test_request.connect_timeout_ms, .idle_timeout_ms = test_request.idle_timeout_ms }, &cancellation);
        try testing.expectEqualStrings(direct.sent(), plain);
    }
}

test "only a question that asks to be reasoned about is sent with the route's lowest effort, and is sent as any other where the route states none" {
    for ([_]struct { protocol: completion.Protocol, effort: []const u8, disabled: []const u8 }{
        .{ .protocol = .openai_responses, .effort = ",\"reasoning\":{\"effort\":\"low\"}", .disabled = ",\"reasoning\":{\"effort\":\"none\"}" },
        .{ .protocol = .openai_chat_completions, .effort = ",\"reasoning_effort\":\"low\"", .disabled = ",\"reasoning_effort\":\"none\"" },
        .{ .protocol = .anthropic_messages, .effort = ",\"output_config\":{\"effort\":\"low\"},\"thinking\":{\"type\":\"adaptive\"}", .disabled = ",\"thinking\":{\"type\":\"disabled\"}" },
        .{ .protocol = .gemini_native, .effort = ",\"thinkingConfig\":{\"thinkingLevel\":\"LOW\"}", .disabled = ",\"thinkingConfig\":{\"thinkingBudget\":0}" },
    }) |case| for ([_]struct { reasoning: Reasoning, lowest: ?completion.Effort, can_disable: bool, field: enum { effort, disabled, none } }{
        .{ .reasoning = .lowest, .lowest = .low, .can_disable = true, .field = .effort },
        .{ .reasoning = .lowest, .lowest = .low, .can_disable = false, .field = .effort },
        .{ .reasoning = .lowest, .lowest = null, .can_disable = true, .field = .disabled },
        .{ .reasoning = .lowest, .lowest = null, .can_disable = false, .field = .none },
        .{ .reasoning = .off, .lowest = .low, .can_disable = true, .field = .disabled },
        .{ .reasoning = .off, .lowest = .low, .can_disable = false, .field = .none },
    }) |asks| {
        var plain: FakeTransport = .{ .failure = error.ConnectFailed };
        var fake: FakeTransport = .{ .failure = error.ConnectFailed };
        for ([_]*FakeTransport{ &plain, &fake }, 0..) |transport, index| {
            const owner = try transport.owner(case.protocol);
            defer owner.deinit();
            var cancellation = owner.newCancellation();
            var request = test_request;
            if (index == 1) request.reasoning = asks.reasoning;
            const route: Route = if (index == 0) .{ .completion = owner, .can_disable_reasoning = false } else .{ .completion = owner, .can_disable_reasoning = asks.can_disable, .lowest_effort = asks.lowest };
            _ = call(route, request, &cancellation, null);
        }
        const field = switch (asks.field) {
            .effort => case.effort,
            .disabled => case.disabled,
            .none => "",
        };
        const at = std.mem.indexOf(u8, fake.sent(), field) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(plain.sent()[0..at], fake.sent()[0..at]);
        try testing.expectEqualStrings(plain.sent()[at..], fake.sent()[at + field.len ..]);
    };
}

test "a reply comes back with its usage and how the model stopped" {
    for ([_]struct { stop: []const u8, ending: Ending }{
        .{ .stop = "end_turn", .ending = .finished },
        .{ .stop = "max_tokens", .ending = .output_limit },
        .{ .stop = "stop_sequence", .ending = .incomplete },
        .{ .stop = "refusal", .ending = .incomplete },
    }) |case| {
        const wire = try std.fmt.allocPrint(testing.allocator, "{{\"type\":\"message\",\"content\":[{{\"type\":\"text\",\"text\":\"answer\"}}],\"stop_reason\":\"{s}\",\"usage\":{{\"input_tokens\":3,\"output_tokens\":5}}}}", .{case.stop});
        defer testing.allocator.free(wire);
        var fake: FakeTransport = .{ .response = wire };
        const owner = try fake.owner(.anthropic_messages);
        defer owner.deinit();
        var cancellation = owner.newCancellation();
        var outcome = call(.{ .completion = owner, .can_disable_reasoning = false }, test_request, &cancellation, Deadline.after(testing.io, 2000));
        defer outcome.deinit();
        try testing.expectEqualStrings("answer", outcome.reply.text());
        try testing.expectEqual(case.ending, outcome.reply.ending());
        try testing.expectEqual(Usage{ .input_tokens = 3, .output_tokens = 5 }, outcome.usage().?);
        try testing.expectEqual(@as(usize, 1), fake.calls);
    }
}

test "a Completion failure is kept with no usage, and nothing is sent once cancelled or out of time" {
    var fake: FakeTransport = .{ .status = 429 };
    const owner = try fake.owner(.anthropic_messages);
    defer owner.deinit();
    var active = owner.newCancellation();
    const rejected = call(.{ .completion = owner, .can_disable_reasoning = false }, test_request, &active, null).failure;
    try testing.expectEqual(@as(u16, 429), rejected.completion.provider_rejected.status);
    try testing.expect(rejected.usage() == null);
    var cancelled = owner.newCancellation();
    cancelled.request();
    try testing.expectEqual(Failure{ .cancelled = null }, call(.{ .completion = owner, .can_disable_reasoning = false }, test_request, &cancelled, null).failure);
    var fresh = owner.newCancellation();
    try testing.expectEqual(Failure{ .timeout = null }, call(.{ .completion = owner, .can_disable_reasoning = false }, test_request, &fresh, Deadline.after(testing.io, 0)).failure);
    try testing.expectEqual(@as(usize, 1), fake.calls);
}

test "the deadline cancels a blocked call, and the call returns only after the transport has" {
    var fake: FakeTransport = .{ .block_until_cancel = true };
    const owner = try fake.owner(.anthropic_messages);
    defer owner.deinit();
    var cancellation = owner.newCancellation();
    const outcome = call(.{ .completion = owner, .can_disable_reasoning = true }, test_request, &cancellation, Deadline.after(testing.io, 50));
    try testing.expectEqual(Failure{ .timeout = null }, outcome.failure);
    try testing.expect(fake.observed_cancellation);
}

test "the caller's cancellation settles a blocked call" {
    const Canceller = struct {
        fn run(fake: *FakeTransport, token: *Cancellation) void {
            fake.entered.waitTimeout(testing.io, .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(2000), .clock = .awake } }) catch {};
            token.request();
        }
    };
    var fake: FakeTransport = .{ .block_until_cancel = true };
    const owner = try fake.owner(.anthropic_messages);
    defer owner.deinit();
    var cancellation = owner.newCancellation();
    const thread = try std.Thread.spawn(.{}, Canceller.run, .{ &fake, &cancellation });
    const outcome = call(.{ .completion = owner, .can_disable_reasoning = false }, test_request, &cancellation, Deadline.after(testing.io, 2000));
    thread.join();
    try testing.expectEqual(Failure{ .cancelled = null }, outcome.failure);
    try testing.expect(fake.observed_cancellation);
}

test "a reply cancelled on its way back is dropped and its text never leaves" {
    var fake: FakeTransport = .{};
    const owner = try fake.owner(.anthropic_messages);
    defer owner.deinit();
    var cancellation = owner.newCancellation();
    fake.cancel_on_response = &cancellation;
    // Completion itself drops a reply that lands after the cancellation.
    try testing.expectEqual(Failure{ .cancelled = null }, call(.{ .completion = owner, .can_disable_reasoning = false }, test_request, &cancellation, null).failure);
}

test "masking runs on the reply before it leaves and may shorten it" {
    const Mask = struct {
        seen: []const u8 = "",

        fn apply(context: ?*anyopaque, text: []u8, sent: []const u8) Redaction.Masked {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.seen = sent;
            const at = std.mem.indexOf(u8, text, sent) orelse return .{ .len = text.len, .redacted = false };
            @memcpy(text[at..][0..3], "***");
            std.mem.copyForwards(u8, text[at + 3 ..], text[at + sent.len ..]);
            return .{ .len = text.len - sent.len + 3, .redacted = true };
        }
    };
    var fake: FakeTransport = .{ .response = "{\"type\":\"message\",\"content\":[{\"type\":\"text\",\"text\":\"key fixture-credential here\"}],\"stop_reason\":\"end_turn\",\"usage\":{}}" };
    const owner = try fake.owner(.anthropic_messages);
    defer owner.deinit();
    var mask: Mask = .{};
    var cancellation = owner.newCancellation();
    var outcome = call(.{ .completion = owner, .can_disable_reasoning = false, .redaction = .{ .context = &mask, .apply_fn = Mask.apply } }, test_request, &cancellation, null);
    defer outcome.deinit();
    try testing.expectEqualStrings("fixture-credential", mask.seen);
    try testing.expectEqualStrings("key *** here", outcome.reply.text());
    try testing.expect(outcome.reply.redacted);
    try testing.expect(std.mem.indexOf(u8, outcome.reply.result.text, "fixture-credential") == null);
}

test "a failure reports the usage of a reply that had arrived, and none without one" {
    const replied: Usage = .{ .input_tokens = 3, .output_tokens = 5 };
    for ([_]Failure{ .{ .timeout = replied }, .{ .cancelled = replied }, .{ .watchdog_unavailable = replied } }) |failure|
        try testing.expectEqual(replied, failure.usage().?);
    for ([_]Failure{ .{ .timeout = null }, .{ .cancelled = null }, .{ .watchdog_unavailable = null }, .{ .completion = .cancelled } }) |failure|
        try testing.expect(failure.usage() == null);
}

const HeldWork = struct {
    released: *std.Io.Event,
    deinits: *usize,
    cancelled: bool = false,

    fn run(self: *HeldWork, cancellation: *Cancellation) void {
        while (!self.released.isSet() and !cancellation.isRequested())
            self.released.waitTimeout(testing.io, .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(5), .clock = .awake } }) catch {};
        self.cancelled = cancellation.isRequested();
    }

    fn deinit(self: *HeldWork) void {
        self.deinits.* += 1;
    }
};

/// Each wake sets the next event, so a test waits for exactly the wake it
/// expects instead of polling the lane.
const Wakes = struct {
    count: std.atomic.Value(usize) = .init(0),
    events: [4]std.Io.Event = @splat(.unset),

    fn wake(context: ?*anyopaque) bool {
        const self: *Wakes = @ptrCast(@alignCast(context.?));
        self.events[self.count.fetchAdd(1, .acq_rel)].set(testing.io);
        return true;
    }

    fn expectWake(self: *Wakes, index: usize) !void {
        self.events[index].waitTimeout(testing.io, .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(2000), .clock = .awake } }) catch return error.TestUnexpectedResult;
    }
};

test "a lane runs at most its capacity, and its owner reaps, cancels or stops each job" {
    const Lane = Jobs(HeldWork, 2);
    var lane: Lane = .{};
    var released: std.Io.Event = .unset;
    var held: std.Io.Event = .unset;
    var deinits: usize = 0;
    var wakes: Wakes = .{};
    const wake: Wake = .{ .context = &wakes, .wake_fn = Wakes.wake };
    const first = try lane.start(testing.allocator, .{ .released = &released, .deinits = &deinits }, .{}, wake);
    const second = try lane.start(testing.allocator, .{ .released = &released, .deinits = &deinits }, .{}, wake);
    try testing.expect(lane.full());
    try testing.expectError(error.Full, lane.start(testing.allocator, .{ .released = &released, .deinits = &deinits }, .{}, wake));
    try testing.expect(lane.reap() == null);

    first.cancel();
    try wakes.expectWake(0);
    const cancelled = lane.reap().?;
    try testing.expect(cancelled == first and cancelled.work.cancelled);
    Lane.destroy(cancelled);
    try testing.expect(!lane.full());

    released.set(testing.io);
    try wakes.expectWake(1);
    const finished = lane.reap().?;
    try testing.expect(finished == second and !finished.work.cancelled);
    Lane.destroy(finished);

    _ = try lane.start(testing.allocator, .{ .released = &held, .deinits = &deinits }, .{}, wake);
    const stopped = lane.stop().?;
    try testing.expect(stopped.work.cancelled);
    Lane.destroy(stopped);
    try testing.expect(lane.stop() == null and lane.reap() == null);
    try testing.expectEqual(@as(usize, 3), deinits);
}
