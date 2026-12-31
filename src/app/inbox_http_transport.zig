//! Application-owned MetaTeam open API requests over the shared HTTP engine,
//! and the only inbox file that touches it. The device key travels only as a
//! Bearer header to the bound service base: never in the URL, never across a
//! redirect (the engine follows none) and never in a log line.
//!
//! Small answers are read whole. Message lists, a send's message and the
//! long connection's events are handed on as they arrive, and are bounded by
//! an idle watch instead of a deadline for the whole call: a long sync that
//! keeps receiving keeps going; one that stops receiving ends.
const std = @import("std");
const http = @import("metawork_http_transport");
const inbox = @import("metawork_product_inbox");

/// How long a streamed request may wait. All on the clock that counts sleep.
pub const Watch = struct {
    /// A forward sync, the first or one from head, whose answer may be
    /// computed whole before its first byte. Pending MetaTeam's word on
    /// whether it streams as it computes (A10): this is the one value to
    /// change once it is known.
    pub const open_head_ms: u64 = 60_000;
    /// Every other streamed request, from its start to its answer.
    pub const head_ms: u64 = 15_000;
    /// Between two bytes of an answer.
    pub const idle_ms: u64 = 15_000;
    /// The long connection: from its start to its hello, answer included,
    /// and between two bytes after. MetaTeam pings every 25 s, and counts a
    /// connection silent this long as gone.
    pub const event_ms: u64 = 60_000;
    /// The watch looks at least this often, so a clock that jumped over a
    /// sleep is noticed soon after waking.
    pub const look_ms: u64 = 1_000;
};

pub const Cancellation = struct {
    io: std.Io,
    state: std.Io.Event = .unset,
    /// The watch ended the request: nothing arrived for too long.
    idle: std.atomic.Value(bool) = .init(false),
    /// When the request started, then its last byte, in boot milliseconds.
    activity_ms: std.atomic.Value(u64) = .init(0),
    /// The answer has begun: the idle bound applies instead of the head one.
    answering: std.atomic.Value(bool) = .init(false),
    /// While held, the consumer waits for the inbox lock or commits a batch:
    /// that time is not the network's.
    held: std.atomic.Value(u32) = .init(0),
    /// The bounds of the request running now. `perform` sets all three for
    /// every streamed request, from the kind of request and the two below.
    head_bound_ms: u64 = Watch.head_ms,
    idle_bound_ms: u64 = Watch.idle_ms,
    /// Between two bytes of a message answer.
    idle_ms: u64 = Watch.idle_ms,
    /// The long connection's bound, for its head, its hello and its idle time.
    event_ms: u64 = Watch.event_ms,
    /// A boot-clock instant the request must reach a point by, whatever
    /// arrives before; 0 for none. The long connection sets it at its start,
    /// and its consumer clears it at the hello.
    until_ms: std.atomic.Value(u64) = .init(0),

    pub fn cancel(self: *Cancellation) void {
        self.state.set(self.io);
    }

    pub fn cancelled(self: *const Cancellation) bool {
        return self.state.isSet();
    }

    pub fn now(io: std.Io) u64 {
        const nanoseconds = std.Io.Timestamp.now(io, .boot).nanoseconds;
        return if (nanoseconds <= 0) 0 else @intCast(@divTrunc(nanoseconds, std.time.ns_per_ms));
    }

    pub fn touch(self: *Cancellation) void {
        self.activity_ms.store(now(self.io), .release);
    }

    pub fn hold(self: *Cancellation) void {
        _ = self.held.fetchAdd(1, .acq_rel);
    }

    pub fn release(self: *Cancellation) void {
        self.touch();
        _ = self.held.fetchSub(1, .acq_rel);
    }

    /// The point `until_ms` waited for was reached.
    pub fn reached(self: *Cancellation) void {
        self.until_ms.store(0, .release);
    }

    fn engine(self: *const Cancellation) http.Cancellation {
        return .{ .context = self, .requested_fn = requested, .wait_fn = wait };
    }

    fn requested(context: *const anyopaque) bool {
        const self: *const Cancellation = @ptrCast(@alignCast(context));
        return self.cancelled() or self.idle.load(.acquire);
    }

    /// Ends the request when cancelled, when no byte came within its bound
    /// while the consumer was not holding the request, or at `until_ms`.
    fn wait(io: std.Io, context: *const anyopaque) std.Io.Cancelable!void {
        const self: *Cancellation = @ptrCast(@alignCast(@constCast(context)));
        while (!self.cancelled()) {
            const at = now(io);
            var look: u64 = Watch.look_ms;
            const until = self.until_ms.load(.acquire);
            if (until != 0) {
                if (at >= until) {
                    self.idle.store(true, .release);
                    return;
                }
                look = @min(look, until - at);
            }
            if (self.held.load(.acquire) == 0) {
                const since = self.activity_ms.load(.acquire);
                const bound = if (self.answering.load(.acquire)) self.idle_bound_ms else self.head_bound_ms;
                const elapsed = at -| since;
                if (elapsed >= bound) {
                    self.idle.store(true, .release);
                    return;
                }
                look = @min(look, bound - elapsed);
            }
            self.state.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(look)), .clock = .boot } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return error.Canceled,
            };
        }
    }
};

/// Where a request goes and with what. Borrowed for the call.
pub const Target = struct {
    base: []const u8,
    key: []const u8,
    isolation: http.Isolation,
};

/// Where the answer goes: a buffer for a small one, a writer for one read
/// as it arrives. A writer that refuses more ends the read; why is its own.
pub const Body = union(enum) {
    buffer: []u8,
    stream: Stream,
};

pub const Stream = struct {
    sink: *std.Io.Writer,
    /// A forward sync, the first or one from head: it reads to the end on
    /// the engine's standing lane and may wait longer for its first byte.
    forward: bool = false,
};

pub const Response = struct {
    http_request: ?u64 = null,
    status: u16,
    body_len: usize = 0,
    /// For 429 and 503: the server's wait, in whole seconds.
    retry_after_s: ?u32 = null,
};

pub const Error = error{
    Network,
    /// The deadline of a small request, or the idle watch of a streamed one.
    Timeout,
    Cancelled,
    InvalidResponse,
    /// A small answer did not fit, or the stream's writer refused more.
    ResponseTooLarge,
};

pub const Transport = struct {
    context: *anyopaque,
    /// `diagnostic` receives the execution evidence when the request itself
    /// failed, and stays null when a response arrived.
    perform_fn: *const fn (*anyopaque, Target, inbox.Request, Body, *Cancellation, *?inbox.Diagnostic) Error!Response,
};

pub const max_url_bytes = 8192;
const max_authorization_bytes = 4096 + "Bearer ".len;
/// A streamed answer reaches its writer in pieces of at most this much at
/// a time, so its activity is seen as it arrives.
const stream_buffer_bytes = 256;

pub const Adapter = struct {
    http: *http.Engine,

    pub fn transport(self: *Adapter) Transport {
        return .{ .context = self, .perform_fn = perform };
    }

    /// Closes idle connections of a binding that ended; Application calls
    /// this when the key it was opened with is forgotten.
    pub fn retire(context: *anyopaque, isolation: http.Isolation) void {
        const self: *Adapter = @ptrCast(@alignCast(context));
        self.http.retire(isolation);
    }

    fn perform(context: *anyopaque, target: Target, request: inbox.Request, body: Body, cancellation: *Cancellation, diagnostic: *?inbox.Diagnostic) Error!Response {
        const self: *Adapter = @ptrCast(@alignCast(context));
        diagnostic.* = null;
        if (cancellation.cancelled()) return error.Cancelled;
        var url_buffer: [max_url_bytes]u8 = undefined;
        var url = std.Io.Writer.fixed(&url_buffer);
        inbox.writeUrl(&url, target.base, request) catch return error.InvalidResponse;
        const post: ?inbox.Post = switch (request) {
            .send, .read => |value| value,
            else => null,
        };
        if (request == .send and !inbox.validRequestKey(request.send.request_key orelse "")) return error.InvalidResponse;
        const key = std.mem.trim(u8, target.key, " \t");
        if (key.len == 0 or key.len > max_authorization_bytes - "Bearer ".len) return error.InvalidResponse;
        var authorization: [max_authorization_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &authorization);
        @memcpy(authorization[0.."Bearer ".len], "Bearer ");
        @memcpy(authorization["Bearer ".len..][0..key.len], key);
        const header = authorization[0 .. "Bearer ".len + key.len];
        const streamed = body == .stream;
        const forward = streamed and body.stream.forward;
        const events = request == .events;
        // The long connection is read as it arrives, or not at all.
        if (events and !streamed) return error.InvalidResponse;
        if (streamed) {
            cancellation.head_bound_ms = if (events) cancellation.event_ms else if (forward) Watch.open_head_ms else Watch.head_ms;
            cancellation.idle_bound_ms = if (events) cancellation.event_ms else cancellation.idle_ms;
            cancellation.answering.store(false, .release);
            cancellation.idle.store(false, .release);
            cancellation.touch();
            // The hello must come within the bound of the start, whatever
            // arrives before it.
            cancellation.until_ms.store(if (events) Cancellation.now(self.http.io) +| cancellation.event_ms else 0, .release);
        }
        const seconds: i64 = if (request == .read) 15 else 10;
        const result = self.http.run(.{
            .consumer = .inbox,
            .isolation = target.isolation,
            .budget = if (streamed) .{ .connect = .fromSeconds(10) } else .{ .deadline = .fromNow(self.http.io, .{ .raw = .fromSeconds(seconds), .clock = .boot }) },
            .cancellation = if (streamed) cancellation.engine() else .event(&cancellation.state),
            // A read to the end, and the long connection, run as long as
            // their answer comes.
            .standing = forward or events,
        }, fetch, .{ url.buffered(), header, request, post, body, cancellation });
        // Typed facts only: the engine reports no endpoint, address or header.
        diagnostic.* = if (result.diagnostic) |evidence| .{
            .phase = evidence.phase,
            .cause = if (evidence.cause == .cancelled and cancellation.idle.load(.acquire)) .deadline_exceeded else evidence.cause,
            .elapsed = .fromMilliseconds(evidence.elapsed_ms),
        } else null;
        return switch (result.outcome) {
            .completed => |answer| completed: {
                var response = answer catch |err| return mapError(err, cancellation);
                response.http_request = result.http_request;
                break :completed response;
            },
            .failed => |err| mapError(err, cancellation),
        };
    }

    /// A read is a GET. A send or a read mark is a POST; the engine never
    /// replays a POST, and nothing here sends it a second time.
    fn fetch(operation: *http.Operation, url: []const u8, authorization: []const u8, request_kind: inbox.Request, post: ?inbox.Post, body: Body, cancellation: *Cancellation) http.Error!Response {
        const uri = std.Uri.parse(url) catch return operation.fail(error.InvalidRequest);
        var request = if (post) |message| if (message.request_key) |key| try operation.open(.POST, uri, .{
            .standard_headers = .{ .accept_encoding = .{ .override = "identity" }, .content_type = .{ .override = "application/json" } },
            .headers = &.{
                .{ .name = "Accept", .value = "application/json" },
                .{ .name = "X-Request-Id", .value = key },
                .{ .name = "Authorization", .value = authorization },
            },
        }) else try operation.open(.POST, uri, .{
            .standard_headers = .{ .accept_encoding = .{ .override = "identity" }, .content_type = .{ .override = "application/json" } },
            .headers = &.{
                .{ .name = "Accept", .value = "application/json" },
                .{ .name = "Authorization", .value = authorization },
            },
        }) else try operation.open(.GET, uri, .{ .standard_headers = .{ .accept_encoding = .{ .override = "identity" } }, .headers = &.{
            .{ .name = "Accept", .value = if (request_kind == .events) "text/event-stream" else "application/json" },
            .{ .name = "Cache-Control", .value = "no-cache" },
            .{ .name = "Authorization", .value = authorization },
        } });
        defer request.deinit();
        try request.send(if (post) |message| message.body else null);
        var response = try request.receiveHead();
        cancellation.answering.store(true, .release);
        cancellation.touch();
        const status: u16 = @intFromEnum(response.head.status);
        // A refusal or a server error is the whole fact; its body is not read.
        if (status < 200 or status > 299) return .{ .status = status, .retry_after_s = retryAfter(&response.head) };
        if (response.head.content_encoding != .identity) {
            // A send is decided by its status: MetaTeam took the message.
            if (request_kind == .send) return .{ .status = status };
            return operation.fail(error.InvalidResponse);
        }
        // Anything but an event stream is no long connection.
        if (request_kind == .events and !eventStream(response.head.content_type)) return operation.fail(error.InvalidResponse);
        switch (body) {
            .buffer => |output| {
                const bytes = try request.readAll(&response, output);
                return .{ .status = status, .body_len = bytes.len };
            },
            .stream => |stream| {
                var watched: WatchedSink = .{ .sink = stream.sink, .cancellation = cancellation, .writer = .{ .vtable = &.{ .drain = WatchedSink.drain }, .buffer = &.{} } };
                var buffer: [stream_buffer_bytes]u8 = undefined;
                watched.writer.buffer = &buffer;
                request.stream(&response, &watched.writer) catch |err| {
                    // A send's message that cannot be read is still sent.
                    if (request_kind == .send and err != error.Cancelled) return .{ .status = status };
                    return err;
                };
                return .{ .status = status };
            },
        }
    }

    fn mapError(err: http.Error, cancellation: *const Cancellation) Error {
        if (cancellation.idle.load(.acquire) and !cancellation.cancelled()) return error.Timeout;
        return switch (err) {
            error.Cancelled => error.Cancelled,
            error.DeadlineExceeded => error.Timeout,
            error.ResponseTooLarge => error.ResponseTooLarge,
            error.InvalidRequest, error.InvalidResponse => error.InvalidResponse,
            else => error.Network,
        };
    }
};

/// Passes each piece of the answer on and marks the request active.
const WatchedSink = struct {
    sink: *std.Io.Writer,
    cancellation: *Cancellation,
    writer: std.Io.Writer,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *WatchedSink = @alignCast(@fieldParentPtr("writer", w));
        self.cancellation.touch();
        try self.sink.writeAll(w.buffer[0..w.end]);
        w.end = 0;
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.sink.writeAll(bytes);
            consumed += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.sink.writeAll(last);
        consumed += last.len * splat;
        try self.sink.flush();
        return consumed;
    }
};

/// `text/event-stream`, with any parameters.
fn eventStream(content_type: ?[]const u8) bool {
    const value = content_type orelse return false;
    const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, value[0..end], " \t"), "text/event-stream");
}

/// `Retry-After` in whole seconds only; a date is not counted.
fn retryAfter(head: *const std.http.Client.Response.Head) ?u32 {
    var headers = head.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "retry-after")) continue;
        return std.fmt.parseInt(u32, std.mem.trim(u8, header.value, " \t"), 10) catch null;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests: real loopback HTTP, a real engine.

const testing = std.testing;

/// Collects what a streamed answer delivered.
const Collector = struct {
    writer: std.Io.Writer,
    bytes: std.ArrayList(u8) = .empty,
    drains: usize = 0,

    fn init() Collector {
        return .{ .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} } };
    }
    fn deinit(self: *Collector) void {
        self.bytes.deinit(testing.allocator);
    }
    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Collector = @alignCast(@fieldParentPtr("writer", w));
        self.drains += 1;
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            self.bytes.appendSlice(testing.allocator, bytes) catch return error.WriteFailed;
            consumed += bytes.len;
        }
        for (0..splat) |_| self.bytes.appendSlice(testing.allocator, data[data.len - 1]) catch return error.WriteFailed;
        return consumed + data[data.len - 1].len * splat;
    }
};

const Exchange = struct {
    method: ?std.http.Method = null,
    target: [256]u8 = undefined,
    target_len: usize = 0,
    authorization: [256]u8 = undefined,
    authorization_len: usize = 0,
    accept: [64]u8 = undefined,
    accept_len: usize = 0,
    encoding_count: usize = 0,
    identity_count: usize = 0,
    request_id: [80]u8 = undefined,
    request_id_len: usize = 0,
    body: [256]u8 = undefined,
    body_len: usize = 0,

    fn copy(into: []u8, value: []const u8) usize {
        const length = @min(into.len, value.len);
        @memcpy(into[0..length], value[0..length]);
        return length;
    }
    fn record(self: *Exchange, request: *std.http.Server.Request) !void {
        self.method = request.head.method;
        self.target_len = copy(&self.target, request.head.target);
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "Accept-Encoding")) {
                self.encoding_count += 1;
                if (std.mem.eql(u8, header.value, "identity")) self.identity_count += 1;
            }
            if (std.ascii.eqlIgnoreCase(header.name, "Authorization")) self.authorization_len = copy(&self.authorization, header.value);
            if (std.ascii.eqlIgnoreCase(header.name, "Accept")) self.accept_len = copy(&self.accept, header.value);
            if (std.ascii.eqlIgnoreCase(header.name, "X-Request-Id")) self.request_id_len = copy(&self.request_id, header.value);
        }
        const length: usize = @intCast(request.head.content_length orelse 0);
        self.body_len = @min(length, self.body.len);
        if (length != 0) {
            var body_buffer: [64]u8 = undefined;
            try request.readerExpectNone(&body_buffer).readSliceAll(self.body[0..self.body_len]);
        }
    }
};

/// One connection: record the request, then do what the test asks.
const Server = struct {
    listener: std.Io.net.Server,
    exchange: Exchange = .{},
    failure: ?anyerror = null,
    thread: ?std.Thread = null,
    respond_fn: *const fn (*std.http.Server.Request, *std.Io.Writer) anyerror!void,

    fn start(self: *Server) !void {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        self.listener = try address.listen(testing.io, .{ .kernel_backlog = 4 });
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }
    fn stop(self: *Server) void {
        if (self.thread) |thread| thread.join();
        self.listener.deinit(testing.io);
    }
    fn base(self: *Server, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "http://127.0.0.1:{d}/team", .{self.listener.socket.address.getPort()}) catch unreachable;
    }
    fn run(self: *Server) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }
    fn serve(self: *Server) !void {
        var connection = try self.listener.accept(testing.io);
        defer connection.close(testing.io);
        var reads: [4096]u8 = undefined;
        var writes: [4096]u8 = undefined;
        var reader = connection.reader(testing.io, &reads);
        var writer = connection.writer(testing.io, &writes);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        try self.exchange.record(&request);
        try self.respond_fn(&request, &writer.interface);
    }
};

/// A boot clock that stands still until the test moves it on. A bound then
/// passes because of what has arrived, and never because the machine is slow.
const HeldClock = struct {
    var at_ms: std.atomic.Value(i64) = .init(0);
    /// Reads still to come before `looked` is posted.
    var unread: std.atomic.Value(i32) = .init(0);
    /// A permit for each move that the request's watch has seen and gone past.
    var looked: std.Io.Semaphore = .{};

    fn hold() void {
        at_ms.store(std.Io.Clock.boot.now(testing.io).toMilliseconds(), .release);
        unread.store(0, .release);
        looked = .{};
    }
    /// The first read after it may have begun before, the second is after it,
    /// and the third shows that the second ended nothing.
    fn move(ms: i64) void {
        _ = at_ms.fetchAdd(ms, .acq_rel);
        unread.store(3, .release);
    }
    fn now(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        if (clock != .boot) return clock.now(testing.io);
        const value: std.Io.Timestamp = .{ .nanoseconds = @as(i96, at_ms.load(.acquire)) * std.time.ns_per_ms };
        if (unread.load(.acquire) > 0 and unread.fetchSub(1, .acq_rel) == 1) looked.post(testing.io);
        return value;
    }
};

const Rig = struct {
    threaded: std.Io.Threaded,
    vtable: std.Io.VTable = undefined,
    engine: http.Engine = undefined,
    adapter: Adapter = undefined,
    cancellation: Cancellation = undefined,

    fn init(self: *Rig) void {
        self.threaded = .init(testing.allocator, .{ .async_limit = .nothing });
        self.start(self.threaded.io());
    }
    /// The same on `HeldClock`.
    fn initHeld(self: *Rig) void {
        self.threaded = .init(testing.allocator, .{ .async_limit = .nothing });
        const io = self.threaded.io();
        self.vtable = io.vtable.*;
        self.vtable.now = HeldClock.now;
        HeldClock.hold();
        self.start(.{ .userdata = io.userdata, .vtable = &self.vtable });
    }
    fn start(self: *Rig, io: std.Io) void {
        self.engine.init(testing.allocator, io);
        self.adapter = .{ .http = &self.engine };
        self.cancellation = .{ .io = io };
    }
    fn deinit(self: *Rig) void {
        self.engine.deinit();
        self.threaded.deinit();
    }
    fn perform(self: *Rig, base: []const u8, request: inbox.Request, body: Body, diagnostic: *?inbox.Diagnostic) Error!Response {
        return self.adapter.transport().perform_fn(&self.adapter, .{ .base = base, .key = test_key, .isolation = .of(.inbox, "server") }, request, body, &self.cancellation, diagnostic);
    }
};

const test_key = "mtk-SENTINEL-key";

fn respondMe(request: *std.http.Server.Request, _: *std.Io.Writer) !void {
    try request.respond("{\"data\":{\"id\":\"u-1\"}}", .{ .keep_alive = false });
}

fn respondRefused(request: *std.http.Server.Request, _: *std.Io.Writer) !void {
    try request.respond("{\"error\":{\"code\":\"401\"}}", .{ .status = .unauthorized, .keep_alive = false });
}

fn respondBusy(request: *std.http.Server.Request, _: *std.Io.Writer) !void {
    try request.respond("", .{ .status = .too_many_requests, .keep_alive = false, .extra_headers = &.{.{ .name = "Retry-After", .value = "120" }} });
}

test "inbox HTTP sends the key only as a Bearer header, reads small answers whole and keeps a server's wait" {
    for ([_]struct { *const fn (*std.http.Server.Request, *std.Io.Writer) anyerror!void, u16, ?u32 }{
        .{ respondMe, 200, null },
        .{ respondRefused, 401, null },
        .{ respondBusy, 429, 120 },
    }) |case| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        var server: Server = .{ .listener = undefined, .respond_fn = case[0] };
        try server.start();
        var base_buffer: [64]u8 = undefined;
        var buffer: [64]u8 = undefined;
        var diagnostic: ?inbox.Diagnostic = null;
        const result = try rig.perform(server.base(&base_buffer), .me, .{ .buffer = &buffer }, &diagnostic);
        server.stop();
        try testing.expectEqual(@as(usize, 1), server.exchange.encoding_count);
        try testing.expectEqual(@as(usize, 1), server.exchange.identity_count);
        try testing.expectEqual(@as(?anyerror, null), server.failure);
        try testing.expectEqualStrings("/team/open/v1/me", server.exchange.target[0..server.exchange.target_len]);
        try testing.expectEqualStrings("Bearer " ++ test_key, server.exchange.authorization[0..server.exchange.authorization_len]);
        try testing.expectEqual(case[1], result.status);
        try testing.expectEqual(case[2], result.retry_after_s);
        if (case[1] == 200) try testing.expectEqualStrings("{\"data\":{\"id\":\"u-1\"}}", buffer[0..result.body_len]);
        try testing.expect(diagnostic == null);
        try testing.expectEqual(@as(u64, 1), rig.engine.stats().consumers.get(.inbox).requests);
    }
}

fn respondMessage(request: *std.http.Server.Request, _: *std.Io.Writer) !void {
    try request.respond("{\"data\":{\"message\":{\"id\":\"m1\"}}}", .{ .keep_alive = false });
}

fn respondGzip(request: *std.http.Server.Request, _: *std.Io.Writer) !void {
    try request.respond("not gzip at all", .{ .keep_alive = false, .extra_headers = &.{.{ .name = "Content-Encoding", .value = "gzip" }} });
}

test "inbox HTTP posts a message once with its request key, and its status decides even when the body cannot be read" {
    const request_key = "0b6f7c2e-7d1a-4c55-9f0e-2a4b6c8d0e1f";
    const body = "{\"to\":[\"u-1\"],\"text\":\"hi\"}";
    for ([_]*const fn (*std.http.Server.Request, *std.Io.Writer) anyerror!void{ respondMessage, respondGzip }) |respond| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        var server: Server = .{ .listener = undefined, .respond_fn = respond };
        try server.start();
        var base_buffer: [64]u8 = undefined;
        var collector: Collector = .init();
        defer collector.deinit();
        var diagnostic: ?inbox.Diagnostic = null;
        const result = try rig.perform(server.base(&base_buffer), .{ .send = .{ .body = body, .request_key = request_key } }, .{ .stream = .{ .sink = &collector.writer } }, &diagnostic);
        server.stop();
        try testing.expectEqual(@as(usize, 1), server.exchange.encoding_count);
        try testing.expectEqual(@as(usize, 1), server.exchange.identity_count);
        try testing.expectEqual(@as(?anyerror, null), server.failure);
        try testing.expectEqual(std.http.Method.POST, server.exchange.method.?);
        try testing.expectEqualStrings("/team/open/v1/messages", server.exchange.target[0..server.exchange.target_len]);
        try testing.expectEqualStrings(request_key, server.exchange.request_id[0..server.exchange.request_id_len]);
        try testing.expectEqualStrings(body, server.exchange.body[0..server.exchange.body_len]);
        try testing.expectEqual(@as(u16, 200), result.status);
        if (respond == respondMessage) try testing.expectEqualStrings("{\"data\":{\"message\":{\"id\":\"m1\"}}}", collector.bytes.items);
    }
    // A request key that could break the header is never sent.
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    var collector: Collector = .init();
    defer collector.deinit();
    var diagnostic: ?inbox.Diagnostic = null;
    try testing.expectError(error.InvalidResponse, rig.perform("http://127.0.0.1:9", .{ .send = .{ .body = "{}", .request_key = "a\r\nX-Evil: 1" } }, .{ .stream = .{ .sink = &collector.writer } }, &diagnostic));
    try testing.expectEqual(@as(u64, 0), rig.engine.stats().consumers.get(.inbox).requests);
}

fn respondRead(request: *std.http.Server.Request, _: *std.Io.Writer) !void {
    try request.respond("{\"data\":{\"marked\":2,\"unread\":0}}", .{ .keep_alive = false });
}

test "inbox HTTP marks read with a plain POST" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    var server: Server = .{ .listener = undefined, .respond_fn = respondRead };
    try server.start();
    var base_buffer: [64]u8 = undefined;
    var buffer: [64]u8 = undefined;
    var diagnostic: ?inbox.Diagnostic = null;
    const result = try rig.perform(server.base(&base_buffer), .{ .read = .{ .body = "{\"peer\":\"me\",\"upTo\":\"m1\"}" } }, .{ .buffer = &buffer }, &diagnostic);
    server.stop();
    try testing.expectEqual(@as(usize, 1), server.exchange.encoding_count);
    try testing.expectEqual(@as(usize, 1), server.exchange.identity_count);
    try testing.expectEqual(@as(u16, 200), result.status);
    try testing.expectEqualStrings("/team/open/v1/read", server.exchange.target[0..server.exchange.target_len]);
    try testing.expectEqualStrings("{\"peer\":\"me\",\"upTo\":\"m1\"}", server.exchange.body[0..server.exchange.body_len]);
    try testing.expectEqual(@as(usize, 0), server.exchange.request_id_len);
}

/// A head, then the body a byte at a time every 60 ms: slow but steady.
fn respondTrickle(_: *std.http.Server.Request, writer: *std.Io.Writer) !void {
    const body = "{\"data\":{\"messages\":[]}}";
    try writer.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len});
    try writer.flush();
    for (body) |byte| {
        try std.Io.sleep(testing.io, .fromMilliseconds(60), .awake);
        try writer.writeByte(byte);
        try writer.flush();
    }
}

/// A head and part of the body, then nothing for longer than the idle bound.
fn respondStall(_: *std.http.Server.Request, writer: *std.Io.Writer) !void {
    try writer.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 64\r\nConnection: close\r\n\r\n{\"data\":");
    try writer.flush();
    std.Io.sleep(testing.io, .fromMilliseconds(1500), .awake) catch {};
}

test "inbox HTTP bounds a streamed answer by its idle time, never by its total length" {
    {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        rig.cancellation.idle_ms = 400;
        var server: Server = .{ .listener = undefined, .respond_fn = respondTrickle };
        try server.start();
        var base_buffer: [64]u8 = undefined;
        var collector: Collector = .init();
        defer collector.deinit();
        var diagnostic: ?inbox.Diagnostic = null;
        // About 1.5 s in all, far past the idle bound, and never idle that long.
        const result = try rig.perform(server.base(&base_buffer), .{ .messages = .{ .after_id = "7" } }, .{ .stream = .{ .sink = &collector.writer, .forward = true } }, &diagnostic);
        server.stop();
        try testing.expectEqual(@as(u16, 200), result.status);
        try testing.expectEqualStrings("{\"data\":{\"messages\":[]}}", collector.bytes.items);
        try testing.expectEqualStrings("/team/open/v1/messages?afterId=7", server.exchange.target[0..server.exchange.target_len]);
    }
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.cancellation.idle_ms = 300;
    var server: Server = .{ .listener = undefined, .respond_fn = respondStall };
    try server.start();
    var base_buffer: [64]u8 = undefined;
    var collector: Collector = .init();
    defer collector.deinit();
    var diagnostic: ?inbox.Diagnostic = null;
    try testing.expectError(error.Timeout, rig.perform(server.base(&base_buffer), .{ .messages = .{ .after_id = "7" } }, .{ .stream = .{ .sink = &collector.writer, .forward = true } }, &diagnostic));
    server.stop();
    try testing.expect(diagnostic.?.cause == .deadline_exceeded);
}

/// Released by a test to let a held long connection end.
var event_release: std.atomic.Value(bool) = .init(false);

fn eventHead(writer: *std.Io.Writer, content_type: []const u8) !void {
    try writer.print("HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n", .{content_type});
    try writer.flush();
}

/// A hello, then nothing until the test releases it.
fn respondHeldEvents(_: *std.http.Server.Request, writer: *std.Io.Writer) !void {
    try eventHead(writer, "text/event-stream; charset=utf-8");
    try writer.writeAll("event: hello\ndata: {}\n\n");
    try writer.flush();
    var waited: usize = 0;
    while (!event_release.load(.acquire) and waited < 500) : (waited += 1) std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
}

fn respondJsonEvents(_: *std.http.Server.Request, writer: *std.Io.Writer) !void {
    try eventHead(writer, "application/json");
    try writer.writeAll("{}");
    try writer.flush();
}

/// The long connection's bound in the test below, on `HeldClock`: from its
/// start to its hello and, past the hello, between two bytes.
const event_bound_ms: u64 = 100;
/// Less than the bound, and more than half of it.
const event_step_ms: u64 = 60;

/// The client ended the connection while it was still being pinged.
var pings_cut: std.atomic.Value(bool) = .init(false);
/// Set by the test once the connection has ended.
var silence_release: std.Io.Event = .unset;

/// Pings every 10 ms, and never a hello, until the client ends the
/// connection; or 20 s pass, which only a client that never ends it allows.
fn respondPingsUntilCut(_: *std.http.Server.Request, writer: *std.Io.Writer) !void {
    try eventHead(writer, "text/event-stream");
    for (0..2_000) |_| {
        writer.writeAll(": ping\n\n") catch break;
        writer.flush() catch break;
        std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    } else return;
    pings_cut.store(true, .release);
}

/// A hello, a ping, and a mark, each once the client has let the time pass
/// that the one before moved on; then silence until the test releases it.
fn respondHelloPingsPastBound(_: *std.http.Server.Request, writer: *std.Io.Writer) !void {
    try eventHead(writer, "text/event-stream");
    for ([_][]const u8{ "event: hello\ndata: {}\n\n", ": ping\n\n" }) |piece| {
        writer.writeAll(piece) catch return;
        writer.flush() catch return;
        HeldClock.looked.waitUncancelable(testing.io);
    }
    writer.writeAll(": past the bound\n\n") catch return;
    writer.flush() catch return;
    silence_release.waitUncancelable(testing.io);
}

/// Collects the long connection and, like its consumer, marks the hello.
const EventCollector = struct {
    collector: Collector = .init(),
    cancellation: *Cancellation,
    hello_seen: bool = false,
    /// What the test does once a piece is in.
    arrived_fn: ?*const fn (*EventCollector) void = null,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *EventCollector = @alignCast(@fieldParentPtr("collector", @as(*Collector, @alignCast(@fieldParentPtr("writer", w)))));
        const consumed = try Collector.drain(w, data, splat);
        if (!@atomicLoad(bool, &self.hello_seen, .acquire) and std.mem.indexOf(u8, self.collector.bytes.items, "event: hello\n") != null) {
            self.cancellation.reached();
            @atomicStore(bool, &self.hello_seen, true, .release);
        }
        if (self.arrived_fn) |arrived| arrived(self);
        return consumed;
    }
    fn init(cancellation: *Cancellation) EventCollector {
        var value: EventCollector = .{ .cancellation = cancellation };
        value.collector.writer.vtable = &.{ .drain = drain };
        return value;
    }
};

/// Holds a standing slot until released.
const StandingHold = struct {
    entered: std.Io.Semaphore = .{ .permits = 0 },
    release: std.Io.Event = .unset,

    fn wait(operation: *http.Operation, self: *StandingHold) u8 {
        self.entered.post(operation.io());
        self.release.waitUncancelable(operation.io());
        return 1;
    }
    fn complete(_: *http.Operation) u8 {
        return 2;
    }
};

fn standingControl(engine: *http.Engine) http.Control {
    return .{ .consumer = .inbox, .isolation = .public, .budget = .{ .deadline = .fromNow(engine.io, .{ .raw = .fromSeconds(10), .clock = .awake }) }, .standing = true };
}

fn performEvents(rig: *Rig, base: []const u8, sink: *std.Io.Writer, result: *Error!Response) void {
    var diagnostic: ?inbox.Diagnostic = null;
    result.* = rig.perform(base, .events, .{ .stream = .{ .sink = sink } }, &diagnostic);
}

test "inbox HTTP opens the long connection as an event stream on the standing lane; any other answer is no long connection" {
    event_release.store(false, .release);
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    var server: Server = .{ .listener = undefined, .respond_fn = respondHeldEvents };
    try server.start();
    var base_buffer: [64]u8 = undefined;
    const base = server.base(&base_buffer);
    var events = EventCollector.init(&rig.cancellation);
    defer events.collector.deinit();
    var result: Error!Response = error.Network;
    const thread = try std.Thread.spawn(.{}, performEvents, .{ &rig, base, &events.collector.writer, &result });
    var waited: usize = 0;
    while (!@atomicLoad(bool, &events.hello_seen, .acquire) and waited < 300) : (waited += 1) std.Io.sleep(testing.io, .fromMilliseconds(10), .awake) catch {};
    try testing.expect(@atomicLoad(bool, &events.hello_seen, .acquire));
    // The long connection holds one of the two standing slots: one more
    // standing read fits beside it, a third does not.
    var hold: StandingHold = .{};
    const holder = try std.Thread.spawn(.{}, struct {
        fn run(engine: *http.Engine, value: *StandingHold) void {
            _ = engine.run(standingControl(engine), StandingHold.wait, .{value});
        }
    }.run, .{ &rig.engine, &hold });
    try hold.entered.wait(rig.threaded.io());
    try testing.expectEqual(error.ResourceLimit, rig.engine.run(standingControl(&rig.engine), StandingHold.complete, .{}).outcome.failed);
    hold.release.set(rig.threaded.io());
    holder.join();
    event_release.store(true, .release);
    thread.join();
    server.stop();
    try testing.expectEqual(@as(u16, 200), (try result).status);
    try testing.expectEqualStrings("/team/open/v1/events", server.exchange.target[0..server.exchange.target_len]);
    try testing.expectEqualStrings("text/event-stream", server.exchange.accept[0..server.exchange.accept_len]);
    try testing.expectEqualStrings("Bearer " ++ test_key, server.exchange.authorization[0..server.exchange.authorization_len]);

    var other: Rig = undefined;
    other.init();
    defer other.deinit();
    var json: Server = .{ .listener = undefined, .respond_fn = respondJsonEvents };
    try json.start();
    var collector: Collector = .init();
    defer collector.deinit();
    var diagnostic: ?inbox.Diagnostic = null;
    try testing.expectError(error.InvalidResponse, other.perform(json.base(&base_buffer), .events, .{ .stream = .{ .sink = &collector.writer } }, &diagnostic));
    json.stop();
    // Read whole, it is refused before anything is sent.
    var buffer: [16]u8 = undefined;
    try testing.expectError(error.InvalidResponse, other.perform("http://127.0.0.1:9", .events, .{ .buffer = &buffer }, &diagnostic));
}

/// The first two pings pass the bound together, and neither does alone.
fn passBoundWithPings(events: *EventCollector) void {
    if (events.collector.drains <= 2) HeldClock.move(event_step_ms);
}

/// The hello and the ping pass the bound together; the mark is the last to
/// arrive, and a whole bound passes after it.
fn passBoundThenFallSilent(events: *EventCollector) void {
    const marked = std.mem.indexOf(u8, events.collector.bytes.items, ": past the bound") != null;
    HeldClock.move(if (marked) event_bound_ms else event_step_ms);
}

test "inbox HTTP ends the long connection without a hello in its bound, whatever arrives before, and once silent for its bound after" {
    // Only what arrives moves the clock on, so no bound can pass before it.
    {
        var rig: Rig = undefined;
        rig.initHeld();
        defer rig.deinit();
        rig.cancellation.event_ms = event_bound_ms;
        pings_cut.store(false, .release);
        var server: Server = .{ .listener = undefined, .respond_fn = respondPingsUntilCut };
        try server.start();
        var base_buffer: [64]u8 = undefined;
        var events = EventCollector.init(&rig.cancellation);
        defer events.collector.deinit();
        events.arrived_fn = passBoundWithPings;
        var diagnostic: ?inbox.Diagnostic = null;
        // Pings keep it from idling; only the hello would do.
        const ended = rig.perform(server.base(&base_buffer), .events, .{ .stream = .{ .sink = &events.collector.writer } }, &diagnostic);
        server.stop();
        try testing.expectError(error.Timeout, ended);
        try testing.expect(diagnostic.?.cause == .deadline_exceeded);
        try testing.expect(std.mem.indexOf(u8, events.collector.bytes.items, ": ping") != null);
        // Ended while the pings still came, so by the bound and not by them.
        try testing.expect(pings_cut.load(.acquire));
    }
    var rig: Rig = undefined;
    rig.initHeld();
    defer rig.deinit();
    rig.cancellation.event_ms = event_bound_ms;
    silence_release = .unset;
    var server: Server = .{ .listener = undefined, .respond_fn = respondHelloPingsPastBound };
    try server.start();
    var base_buffer: [64]u8 = undefined;
    var events = EventCollector.init(&rig.cancellation);
    defer events.collector.deinit();
    events.arrived_fn = passBoundThenFallSilent;
    var diagnostic: ?inbox.Diagnostic = null;
    // Past the hello the pings keep it open beyond the bound; silence ends it.
    const ended = rig.perform(server.base(&base_buffer), .events, .{ .stream = .{ .sink = &events.collector.writer } }, &diagnostic);
    // Lets the server go, wherever it waits.
    for (0..2) |_| HeldClock.looked.post(testing.io);
    silence_release.set(testing.io);
    server.stop();
    try testing.expectError(error.Timeout, ended);
    try testing.expect(diagnostic.?.cause == .deadline_exceeded);
    try testing.expect(@atomicLoad(bool, &events.hello_seen, .acquire));
    try testing.expect(std.mem.indexOf(u8, events.collector.bytes.items, ": past the bound") != null);
}

test "inbox HTTP reports where an unreachable service stopped" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    // Bind and release a port so nothing listens on it.
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(testing.io, .{ .kernel_backlog = 1 });
    const port = listener.socket.address.getPort();
    listener.deinit(testing.io);
    const base = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}", .{port});
    defer testing.allocator.free(base);
    var buffer: [32]u8 = undefined;
    var diagnostic: ?inbox.Diagnostic = null;
    try testing.expectError(error.Network, rig.perform(base, .unread, .{ .buffer = &buffer }, &diagnostic));
    try testing.expect(diagnostic.?.phase == .connect);
    rig.cancellation.cancel();
    try testing.expectError(error.Cancelled, rig.perform(base, .unread, .{ .buffer = &buffer }, &diagnostic));
}
