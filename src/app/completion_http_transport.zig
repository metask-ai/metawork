//! Application-owned Completion and streamed download HTTP adapter.
const std = @import("std");
const http = @import("metawork_http_transport");
const agent = @import("metawork_agent");

pub const Backend = struct {
    http: *http.Engine,

    pub fn transport(self: *Backend) agent.CompletionTransport {
        return .{ .context = self, .perform_fn = perform };
    }

    pub fn createCompletion(context: ?*anyopaque, allocator: std.mem.Allocator, binding: agent.ModelBinding) anyerror!*agent.Completion {
        const self: *Backend = @ptrCast(@alignCast(context.?));
        return agent.Completion.init(allocator, self.transport(), binding);
    }

    fn perform(context: ?*anyopaque, request: agent.CompletionHttpRequest, cancellation: *const agent.CompletionCancellation, response_buffer: []u8) agent.CompletionTransportError!agent.CompletionTransportResponse {
        const self: *Backend = @ptrCast(@alignCast(context.?));
        if (request.evidence) |evidence| evidence.* = .{ .send = .not_sent };
        if (request.connect_timeout_ms == 0 or request.idle_timeout_ms == 0 or request.total_timeout_ms == 0) return error.InvalidHttp;
        const result = self.http.run(.{
            .consumer = .completion,
            .isolation = .of(.completion_source, request.source),
            // Each owner supplies the longest silent network wait its operation allows.
            .budget = budget(self.http.io, request),
            .cancellation = .event(&cancellation.event),
        }, fetch, .{ request, response_buffer });
        if (request.evidence) |evidence| evidence.* = .{ .send = result.send, .diagnostic = result.diagnostic };
        const writing = if (result.diagnostic) |fact| fact.phase == .send else false;
        return switch (result.outcome) {
            .completed => |response| response catch |err| mapError(err, writing),
            .failed => |err| mapError(err, writing),
        };
    }

    fn fetch(operation: *http.Operation, input: agent.CompletionHttpRequest, output: []u8) http.Error!agent.CompletionTransportResponse {
        if (input.url.len == 0 or input.headers.len > 16 or
            (input.method == .post and (input.body.len == 0 or input.stream != null)) or
            (input.method == .get and input.body.len != 0)) return operation.fail(error.InvalidRequest);
        var headers: [16]std.http.Header = undefined;
        for (input.headers, 0..) |header, index| headers[index] = .{ .name = header.name, .value = header.value };
        const uri = std.Uri.parse(input.url) catch return operation.fail(error.InvalidRequest);
        var request = try operation.open(if (input.method == .post) .POST else .GET, uri, .{
            .headers = headers[0..input.headers.len],
            .standard_headers = .{ .accept_encoding = if (input.require_identity_encoding) .{ .override = "identity" } else .default },
        });
        defer request.deinit();
        try request.send(if (input.method == .post) input.body else null);
        var response = try request.receiveHead();
        const status: u16 = @intFromEnum(response.head.status);
        if (input.stream) |stream| {
            if (status == 200) {
                if (response.head.content_encoding != .identity) return operation.fail(error.InvalidResponse);
                var transfer_buffer: [1024]u8 = undefined;
                var body: http.Body = undefined;
                try response.openBody(&body, &transfer_buffer);
                defer body.deinit();
                stream.receive_fn(stream.context, response.head.content_type, response.head.content_length, &body.reader);
                if (body.failure) |err| return err;
            }
            return .{ .status = status, .body = &.{} };
        }
        return .{ .status = status, .body = try request.readAll(&response, output) };
    }
};

fn budget(io: std.Io, request: agent.CompletionHttpRequest) http.Budget {
    return .{ .progress = .{
        .connect = .fromMilliseconds(request.connect_timeout_ms),
        .idle = .fromMilliseconds(request.idle_timeout_ms),
        .deadline = if (request.total_timeout_ms) |total| .fromNow(io, .{ .raw = .fromMilliseconds(total), .clock = .boot }) else null,
    } };
}

fn mapError(err: http.Error, writing: bool) agent.CompletionTransportError {
    return switch (err) {
        error.Cancelled => error.Cancelled,
        error.DnsFailed => error.DnsFailed,
        error.ConnectFailed => error.ConnectFailed,
        error.TlsFailed => error.TlsFailed,
        error.WriteFailed => error.WriteFailed,
        error.ReadFailed => error.ReadFailed,
        error.InvalidRequest, error.InvalidResponse => error.InvalidHttp,
        error.ResponseTooLarge => error.ResponseTooLarge,
        error.ResourceLimit => error.ResourceLimit,
        error.OutOfMemory => error.OutOfMemory,
        error.DeadlineExceeded => if (writing) error.WriteFailed else error.ReadFailed,
    };
}

test "Completion HTTP adapter public surface is analyzed" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Backend);
}

test "a request's own bound reaches the engine beside its idle limit, and one without has none" {
    const io = std.testing.io;
    var request: agent.CompletionHttpRequest = .{ .url = "https://example.test", .headers = &.{}, .body = "{}", .connect_timeout_ms = 1_000, .idle_timeout_ms = 2_000, .source = "fixture-source" };
    try std.testing.expectEqual(null, budget(io, request).progress.deadline);
    request.total_timeout_ms = 60_000;
    const before = std.Io.Clock.boot.now(io).toMilliseconds();
    const limits = budget(io, request).progress;
    const after = std.Io.Clock.boot.now(io).toMilliseconds();
    const end = limits.deadline.?.raw.toMilliseconds();
    try std.testing.expectEqual(std.Io.Clock.boot, limits.deadline.?.clock);
    try std.testing.expect(end >= before + 60_000 and end <= after + 60_000);
    try std.testing.expectEqual(2_000, limits.idle.toMilliseconds());
}

test "Completion HTTP registration failure settles an already started request" {
    const Dns = struct {
        var started = std.atomic.Value(bool).init(false);
        fn lookup(_: ?*anyopaque, _: std.Io.net.HostName, resolved: *std.Io.Queue(std.Io.net.HostName.LookupResult), _: std.Io.net.HostName.LookupOptions) std.Io.net.HostName.LookupError!void {
            started.store(true, .release);
            resolved.close(std.Io.Threaded.global_single_threaded.io());
            return error.UnknownHostName;
        }
    };
    for (0..2) |capacity| {
        var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .nothing, .concurrent_limit = .limited(capacity) });
        defer threaded.deinit();
        const vtable = threaded.io().vtable.*;

        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, .{ .userdata = threaded.io().userdata, .vtable = &vtable });
        engine.lookup = Dns.lookup;
        defer engine.deinit();
        var backend: Backend = .{ .http = &engine };
        var cancellation = agent.CompletionCancellation.init(backend.transport());
        var buffer: [32]u8 = undefined;
        try std.testing.expectError(error.ResourceLimit, backend.transport().perform(.{ .url = "https://completion.invalid/messages", .headers = &.{}, .body = "fixture", .connect_timeout_ms = 5_000, .idle_timeout_ms = 5_000, .source = "fixture-source" }, &cancellation, &buffer));
        try std.testing.expect(!Dns.started.load(.acquire));
    }
}

test "Completion lost response is a read failure after one POST" {
    const Server = struct {
        listener: *std.Io.net.Server,
        received: bool = false,
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }
        fn serve(self: *@This()) !void {
            var connection = try self.listener.accept(std.testing.io);
            defer connection.close(std.testing.io);
            var reads: [4096]u8 = undefined;
            var writes: [256]u8 = undefined;
            var reader = connection.reader(std.testing.io, &reads);
            var writer = connection.writer(std.testing.io, &writes);
            var server: std.http.Server = .init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            try std.testing.expectEqual(std.http.Method.POST, request.head.method);
            var bytes: [2]u8 = undefined;
            try request.readerExpectNone(&.{}).readSliceAll(&bytes);
            try std.testing.expectEqualStrings("{}", &bytes);
            self.received = true;
        }
    };
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var backend: Backend = .{ .http = &engine };
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    var server: Server = .{ .listener = &listener };
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/complete", .{listener.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var cancellation = agent.CompletionCancellation.init(backend.transport());
    var output: [8]u8 = undefined;
    const result = backend.transport().perform(.{ .url = url, .headers = &.{}, .body = "{}", .connect_timeout_ms = 5_000, .idle_timeout_ms = 5_000, .source = "fixture-source" }, &cancellation, &output);
    thread.join();
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    try std.testing.expect(server.received);
    try std.testing.expectError(error.ReadFailed, result);
}

test "Completion borrowed GET preserves framing errors after the receiver returns" {
    const Fixture = struct {
        fn serve(listener: *std.Io.net.Server, head: []const u8, data: []const u8) !void {
            const io = std.testing.io;
            var stream = try listener.accept(io);
            defer stream.close(io);
            var reads: [1024]u8 = undefined;
            var writes: [256]u8 = undefined;
            var reader = stream.reader(io, &reads);
            var writer = stream.writer(io, &writes);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            _ = try server.receiveHead();
            try writer.interface.print("HTTP/1.1 200 OK\r\n{s}\r\n\r\n{s}", .{ head, data });
            try writer.interface.flush();
        }
        fn receive(raw: *anyopaque, _: ?[]const u8, _: ?u64, reader: *std.Io.Reader) void {
            const received: *usize = @ptrCast(@alignCast(raw));
            received.* = reader.discardRemaining() catch return;
        }
    };
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var adapter: Backend = .{ .http = &engine };
    const transport = adapter.transport();
    var cancellation = agent.CompletionCancellation.init(transport);
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/", .{listener.socket.address.getPort()});
    for ([_]struct { head: []const u8, data: []const u8, failure: ?agent.CompletionTransportError }{
        .{ .head = "Connection: close", .data = "abc", .failure = null },
        .{ .head = "Content-Length: 4", .data = "abc", .failure = error.ReadFailed },
        .{ .head = "Transfer-Encoding: chunked", .data = "3\r\nabc\r\n", .failure = error.ReadFailed },
        .{ .head = "Transfer-Encoding: chunked", .data = "3\r\nabcXX", .failure = error.InvalidHttp },
    }) |case| {
        var peer = try std.testing.io.concurrent(Fixture.serve, .{ &listener, case.head, case.data });
        defer _ = peer.cancel(std.testing.io) catch {};
        var received: usize = 0;
        const result = transport.performWithEvidence(.{ .url = url, .method = .get, .headers = &.{}, .body = "", .source = "fixture", .connect_timeout_ms = 5000, .idle_timeout_ms = 5000, .stream = .{ .context = &received, .receive_fn = Fixture.receive } }, &cancellation, &.{});
        try peer.await(std.testing.io);
        try std.testing.expectEqual(.may_have_been_sent, result.evidence.send);
        if (case.failure) |failure| {
            try std.testing.expectError(failure, result.outcome);
            try std.testing.expectEqual(.body, result.evidence.diagnostic.?.phase);
            try std.testing.expectEqual(0, received);
        } else {
            try std.testing.expectEqual(200, (try result.outcome).status);
            try std.testing.expect(result.evidence.diagnostic == null);
            try std.testing.expectEqual(3, received);
        }
    }
}

test "Completion blocked streamed GET neither blocks another request nor outlives cancel" {
    const Stream = struct {
        entered: std.Io.Event = .unset,
        returned: std.atomic.Value(bool) = .init(false),
        fn receive(context: *anyopaque, _: ?[]const u8, _: ?u64, reader: *std.Io.Reader) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.entered.set(std.testing.io);
            defer self.returned.store(true, .release);
            _ = reader.takeByte() catch return;
        }
    };
    const Server = struct {
        listener: *std.Io.net.Server,
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }
        fn serve(self: *@This()) !void {
            var held = try self.listener.accept(std.testing.io);
            defer held.close(std.testing.io);
            var held_reads: [4096]u8 = undefined;
            var held_writes: [256]u8 = undefined;
            var held_reader = held.reader(std.testing.io, &held_reads);
            var held_writer = held.writer(std.testing.io, &held_writes);
            var first: std.http.Server = .init(&held_reader.interface, &held_writer.interface);
            _ = try first.receiveHead();
            try held_writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n");
            try held_writer.interface.flush();
            var other = try self.listener.accept(std.testing.io);
            defer other.close(std.testing.io);
            var reads: [4096]u8 = undefined;
            var writes: [256]u8 = undefined;
            var reader = other.reader(std.testing.io, &reads);
            var writer = other.writer(std.testing.io, &writes);
            var second: std.http.Server = .init(&reader.interface, &writer.interface);
            var request = try second.receiveHead();
            try request.respond("{}", .{ .keep_alive = false });
            try std.testing.expectError(error.EndOfStream, held_reader.interface.takeByte());
        }
    };
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var backend: Backend = .{ .http = &engine };
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    var server: Server = .{ .listener = &listener };
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/stream", .{listener.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var stream: Stream = .{};
    var cancellation = agent.CompletionCancellation.init(backend.transport());
    var held_output: [8]u8 = undefined;
    var held = try std.testing.io.concurrent(Backend.perform, .{
        @as(?*anyopaque, &backend),
        @as(agent.CompletionHttpRequest, .{ .method = .get, .url = url, .headers = &.{}, .body = "", .stream = .{ .context = &stream, .receive_fn = Stream.receive }, .connect_timeout_ms = 5_000, .idle_timeout_ms = 5_000, .source = "fixture-source" }),
        &cancellation,
        &held_output,
    });
    defer {
        cancellation.request();
        _ = held.cancel(std.testing.io) catch {};
    }
    stream.entered.waitUncancelable(std.testing.io);
    var other_cancellation = agent.CompletionCancellation.init(backend.transport());
    var output: [8]u8 = undefined;
    const other = try backend.transport().perform(.{ .method = .get, .url = url, .headers = &.{}, .body = "", .connect_timeout_ms = 5_000, .idle_timeout_ms = 5_000, .source = "fixture-source" }, &other_cancellation, &output);
    try std.testing.expectEqualStrings("{}", other.body);
    try std.testing.expect(!stream.returned.load(.acquire));
    cancellation.request();
    try std.testing.expectError(error.Cancelled, held.await(std.testing.io));
    thread.join();
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    try std.testing.expect(stream.returned.load(.acquire));
}
