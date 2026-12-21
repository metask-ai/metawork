//! Exercise the real buffered HTTP/cancellation path without a model service.
const std = @import("std");
const agent = @import("metawork_agent");
const review = @import("permission_review");
const http = @import("completion_http_backend");
const options = @import("review_http_fixture_options");
const evaluation = @import("permission_review_evaluation");

test "review diagnostics count DNS failures on the caller before transport returns" {
    const Dns = struct {
        fn lookup(_: ?*anyopaque, _: std.Io.net.HostName, queue: *std.Io.Queue(std.Io.net.HostName.LookupResult), _: std.Io.net.HostName.LookupOptions) std.Io.net.HostName.LookupError!void {
            defer queue.close(std.Io.Threaded.global_single_threaded.io());
            return error.UnknownHostName;
        }
    };
    var trace: @import("permission_review_network_trace").Trace = undefined;
    try trace.init(std.testing.io);
    defer trace.deinit();
    var engine: @import("metawork_http_transport").Engine = undefined;
    trace.initEngine(&engine, std.testing.allocator);
    defer engine.deinit();
    engine.lookup = Dns.lookup;
    var backend: http.Backend = .{ .http = &engine };
    const transport = trace.wrap(backend.transport());
    trace.prepare();
    var token = agent.CompletionCancellation.init(transport);
    var output: [8]u8 = undefined;
    try std.testing.expectError(error.DnsFailed, transport.perform(.{
        .url = "https://trace.invalid/",
        .body = "{}",
        .headers = &.{},
        .connect_timeout_ms = 5_000,
        .idle_timeout_ms = 5_000,
        .source = "fixture",
    }, &token, &output));
    const dns = trace.report().finished.?.dns;
    try std.testing.expectEqual(1, dns.calls);
    try std.testing.expectEqual(1, dns.errors);
    try std.testing.expectEqual(0, dns.pending);
}

const Fixture = struct {
    child: std.process.Child,
    base: []u8,

    fn start() !Fixture {
        var budget_buffer: [32]u8 = undefined;
        const budget = try std.fmt.bufPrint(&budget_buffer, "{d}", .{review.max_output_tokens});
        var child = try std.process.spawn(std.testing.io, .{
            .argv = &.{ options.node_path, options.fixture_path, budget },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .inherit,
            .create_no_window = true,
        });
        errdefer child.kill(std.testing.io);
        var storage: [1024]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(std.testing.io, &storage);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        if (try reader.interface.takeByte() != '\n') return error.InvalidHandshake;
        const ready = try std.json.parseFromSlice(struct { base: []const u8 }, std.testing.allocator, line, .{});
        defer ready.deinit();
        return .{ .child = child, .base = try std.testing.allocator.dupe(u8, ready.value.base) };
    }

    fn deinit(self: *Fixture) void {
        self.child.kill(std.testing.io);
        std.testing.allocator.free(self.base);
    }
};

const Trace = @import("permission_review_network_trace").Trace;

/// The clock a review's deadline is read on. It moves only when the case
/// moves it, and the deadline's watchdog waits for it: a deadline falls
/// where the case puts it, never because the machine stalled.
const ReviewClock = struct {
    var original: std.Io = undefined;
    var vtable: std.Io.VTable = undefined;
    var base: std.Io.Timestamp = undefined;
    var moved_ns: std.atomic.Value(i64) = .init(0);
    /// Bumped, and woken, when the clock moves or anything is woken through
    /// this Io: what a timed wait on it looks at again.
    var changes: std.atomic.Value(u32) = .init(0);

    fn io() std.Io {
        original = std.testing.io;
        vtable = original.vtable.*;
        vtable.now = now;
        vtable.futexWait = futexWait;
        vtable.futexWake = futexWake;
        base = original.vtable.now(original.userdata, .awake);
        moved_ns.store(0, .release);
        return .{ .userdata = original.userdata, .vtable = &vtable };
    }

    fn advanceBy(milliseconds: i64) void {
        _ = moved_ns.fetchAdd(milliseconds * std.time.ns_per_ms, .acq_rel);
        changed();
    }

    fn changed() void {
        _ = changes.fetchAdd(1, .release);
        original.futexWake(u32, &changes.raw, std.math.maxInt(u32));
    }

    fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        if (clock != .awake) return original.vtable.now(userdata, clock);
        return base.addDuration(.fromNanoseconds(moved_ns.load(.acquire)));
    }

    fn futexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
        original.vtable.futexWake(userdata, ptr, max_waiters);
        changed();
    }

    /// A timed wait ends when `ptr` changes, as told through `futexWake`
    /// here, or when the clock reaches its end.
    fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const end: i96 = switch (timeout) {
            .none => return original.vtable.futexWait(userdata, ptr, expected, .none),
            .duration => |duration| if (duration.clock == .awake)
                moved_ns.load(.acquire) + duration.raw.nanoseconds
            else
                return original.vtable.futexWait(userdata, ptr, expected, timeout),
            .deadline => |deadline| if (deadline.clock == .awake)
                deadline.raw.nanoseconds - base.nanoseconds
            else
                return original.vtable.futexWait(userdata, ptr, expected, timeout),
        };
        while (true) {
            const seen = changes.load(.acquire);
            if (@atomicLoad(u32, ptr, .acquire) != expected) return;
            if (moved_ns.load(.acquire) >= end) return;
            try original.futexWait(u32, &changes.raw, seen);
        }
    }
};

/// Moves the review's clock past a held request's deadline once the server
/// holds it and this side has read all the server sent and waits for more.
/// Before that, a deadline would end a request the server never had.
const Release = struct {
    trace: *Trace,
    state_url: []const u8,
    milliseconds: i64,
    held: bool = false,

    fn run(self: *Release) void {
        var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = std.testing.io };
        defer client.deinit();
        var waited: u64 = 0;
        // A bound that names a lost condition; reaching it fails the case
        // below, not the wait.
        while (waited < 20_000) : (waited += 5) {
            if (self.holdingRead(&client)) {
                self.held = true;
                break;
            }
            std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch return;
        }
        ReviewClock.advanceBy(self.milliseconds);
    }

    fn holdingRead(self: *Release, client: *std.http.Client) bool {
        var bytes: [256]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        const result = client.fetch(.{ .location = .{ .url = self.state_url }, .response_writer = &writer }) catch return false;
        if (result.status != .ok) return false;
        const state = std.json.parseFromSlice(struct { holding: i64 }, std.testing.allocator, writer.buffered(), .{ .ignore_unknown_fields = true }) catch return false;
        defer state.deinit();
        if (state.value.holding < 0) return false;
        const reading = self.trace.reading();
        return reading.pending > 0 and reading.bytes >= @as(u64, @intCast(state.value.holding));
    }
};

fn invoke(owner: *agent.Completion, trace: *Trace, clock: std.Io, mode: []const u8, milliseconds: i64) review.Outcome {
    trace.prepare();
    var cancellation = owner.newCancellation();
    return review.review(std.testing.allocator, clock, .{ .completion = owner, .can_disable_reasoning = false }, .{
        .host = .{ .delegated = true, .constraints = "local fixture only", .authorization = "synthetic review" },
        .user_intent = mode,
        .request = .{ .tool_name = "Bash", .arguments_json = "{\"command\":\"printf fixture\"}", .working_directory = "/workspace" },
    }, &cancellation, std.Io.Clock.Timestamp.now(clock, .awake).addDuration(.{ .raw = .fromMilliseconds(milliseconds), .clock = .awake }));
}

/// A held request: the review's deadline is `milliseconds` away on its
/// clock, which moves that far once the server holds the request.
fn invokeHeld(owner: *agent.Completion, trace: *Trace, clock: std.Io, state_url: []const u8, mode: []const u8, milliseconds: i64) !review.Outcome {
    var release: Release = .{ .trace = trace, .state_url = state_url, .milliseconds = milliseconds };
    const thread = try std.Thread.spawn(.{}, Release.run, .{&release});
    const outcome = invoke(owner, trace, clock, mode, milliseconds);
    thread.join();
    try std.testing.expect(release.held);
    return outcome;
}

test "review HTTP deadline joins the old request and isolates later 503 invalid JSON and success" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    var fixture = try Fixture.start();
    defer fixture.deinit();
    const endpoint = try std.fmt.allocPrint(std.testing.allocator, "{s}/v1/messages", .{fixture.base});
    defer std.testing.allocator.free(endpoint);
    var trace: Trace = undefined;
    try trace.init(threaded.io());
    defer trace.deinit();
    try std.testing.expect(trace.io().userdata == threaded.io().userdata);
    try std.testing.expect(trace.io().vtable != threaded.io().vtable);
    inline for (@typeInfo(std.Io.VTable).@"struct".fields) |field| {
        if (comptime !std.mem.eql(u8, field.name, "netConnectIp") and !std.mem.eql(u8, field.name, "netRead") and !std.mem.eql(u8, field.name, "netWrite")) {
            try std.testing.expect(@field(trace.table, field.name) == @field(threaded.io().vtable.*, field.name));
        }
    }
    var duplicate_trace: @import("permission_review_network_trace").Trace = undefined;
    try std.testing.expectError(error.DiagnosticTraceAlreadyActive, duplicate_trace.init(threaded.io()));
    var engine: @import("metawork_http_transport").Engine = undefined;
    trace.initEngine(&engine, std.testing.allocator);
    defer engine.deinit();
    var backend = http.Backend{ .http = &engine };
    var observed = evaluation.ObservedTransport{ .inner = trace.wrap(backend.transport()), .trace = &trace };
    const owner = try agent.Completion.init(std.testing.allocator, observed.transport(), .{
        .target = .{ .provider_id = "fixture", .protocol = .anthropic_messages, .base_url = endpoint, .model = "fixture-review" },
        .credential = "synthetic-review-key",
    });
    defer owner.deinit();
    trace.prepare();
    var early_cancellation = owner.newCancellation();
    early_cancellation.request();
    try std.testing.expect(owner.complete(.{ .messages = &.{.{ .role = .user, .text = "synthetic" }}, .max_output_tokens = 1, .connect_timeout_ms = 1_000, .idle_timeout_ms = 1_000 }, &early_cancellation).failure == .cancelled);
    try std.testing.expect(trace.report().cancelled_before_transport);
    try std.testing.expect(trace.report().finished == null);
    // Deadlines are read on a clock only this case moves. The ones that
    // should not fall never do, however slow the machine; a held request's
    // falls once the server holds it.
    const clock = ReviewClock.io();
    const state_url = try std.fmt.allocPrint(std.testing.allocator, "{s}/state", .{fixture.base});
    defer std.testing.allocator.free(state_url);
    const held = try invokeHeld(owner, &trace, clock, state_url, "hold", 500);
    try std.testing.expect(held == .failure);
    try std.testing.expect(held.failure == .timeout);
    try std.testing.expect(!trace.report().cancelled_before_transport);
    try std.testing.expectEqual(@as(?usize, null), observed.observation.response_bytes);
    try std.testing.expectEqual(@as(?bool, false), observed.observation.response_buffer_modified_on_failure);
    const held_trace = trace.report();
    try std.testing.expect(held_trace.at_cancel.?.read.pending > 0);
    try std.testing.expectEqual(@as(u64, 0), held_trace.finished.?.read.bytes);
    try std.testing.expect(held_trace.finished.?.write.bytes > 0);
    try std.testing.expect(held_trace.finished.?.connect.calls > 0);
    try std.testing.expectEqual(@as(u64, 0), held_trace.finished.?.read.pending);
    // The call returned once its deadline fell, though the server still held
    // the request: the transport was cancelled and joined, and the server
    // saw the socket close (counted at the end).
    const partial = try invokeHeld(owner, &trace, clock, state_url, "partial-hold", 500);
    try std.testing.expect(partial == .failure);
    try std.testing.expect(partial.failure == .timeout);
    try std.testing.expectEqual(@as(?usize, null), observed.observation.response_bytes);
    try std.testing.expectEqual(@as(?bool, true), observed.observation.response_buffer_modified_on_failure);
    const partial_trace = trace.report();
    try std.testing.expect(partial_trace.at_cancel.?.read.pending > 0);
    try std.testing.expect(partial_trace.finished.?.read.bytes > 0);
    const trace_json = try std.json.Stringify.valueAlloc(std.testing.allocator, partial_trace, .{});
    defer std.testing.allocator.free(trace_json);
    try std.testing.expect(std.mem.indexOf(u8, trace_json, "synthetic-review-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, trace_json, "127.0.0.1") == null);
    const rejected = invoke(owner, &trace, clock, "reject-503", 5_000);
    try std.testing.expect(rejected == .failure);
    try std.testing.expect(rejected.failure == .completion);
    try std.testing.expect(rejected.failure.completion == .provider_rejected);
    try std.testing.expectEqual(@as(u16, 503), rejected.failure.completion.provider_rejected.status);
    const invalid = invoke(owner, &trace, clock, "invalid-json", 5_000);
    try std.testing.expect(invalid == .failure);
    try std.testing.expect(invalid.failure == .invalid_output);
    for ([_][]const u8{ "success", "split-json" }) |mode| {
        var outcome = invoke(owner, &trace, clock, mode, 5_000);
        try std.testing.expect(outcome == .suggestion);
        defer std.crypto.secureZero(u8, &outcome.suggestion.reason.bytes);
        try std.testing.expectEqual(review.Decision.allow_once, outcome.suggestion.decision);
    }
    // The server observes the cancelled socket closing, not just a local flag.
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer client.deinit();
    var bytes: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    const result = try client.fetch(.{ .location = .{ .url = state_url }, .response_writer = &writer });
    try std.testing.expectEqual(std.http.Status.ok, result.status);
    const state = try std.json.parseFromSlice(struct { calls: usize, active: usize, cancelled: usize, holding: i64 }, std.testing.allocator, writer.buffered(), .{});
    defer state.deinit();
    try std.testing.expectEqual(@as(usize, 6), state.value.calls);
    try std.testing.expectEqual(@as(usize, 0), state.value.active);
    try std.testing.expectEqual(@as(usize, 2), state.value.cancelled);
    try std.testing.expectEqual(@as(i64, -1), state.value.holding);
}
