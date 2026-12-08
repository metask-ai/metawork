//! Application-owned update policy over the shared HTTP execution layer.
const std = @import("std");
const http = @import("metawork_http_transport");
const update = @import("metawork_product_update");

pub const Cancellation = struct {
    /// Written by the worker and read after join.
    http_request: ?u64 = null,
    io: std.Io,
    state: std.atomic.Value(u32) = .init(0),

    pub fn cancel(self: *Cancellation) void {
        self.state.store(1, .release);
        self.io.futexWake(u32, &self.state.raw, std.math.maxInt(u32));
    }
};

pub const Request = union(enum) { manifest, download: update.Url };
pub const Response = struct { status: u16, body_len: usize = 0 };
pub const Error = error{ Network, Timeout, Cancelled, InvalidResponse };
pub const Transport = struct {
    context: *anyopaque,
    /// `diagnostic` receives the execution evidence when the request itself
    /// failed, and stays null when a response arrived.
    perform_fn: *const fn (*anyopaque, Request, []u8, *Cancellation, *?update.CheckDiagnostic) Error!Response,
    download_fn: *const fn (*anyopaque, update.Url, *std.Io.Writer, *Cancellation) Error!u16,
};

pub const Adapter = struct {
    http: *http.Engine,
    download_consumer: http.Consumer = .update,

    pub fn transport(self: *Adapter) Transport {
        return .{ .context = self, .perform_fn = perform, .download_fn = download };
    }

    fn download(context: *anyopaque, url: update.Url, sink: *std.Io.Writer, cancellation: *Cancellation) Error!u16 {
        const self: *Adapter = @ptrCast(@alignCast(context));
        if (cancellation.state.load(.acquire) != 0) return error.Cancelled;
        if (self.download_consumer == .office_component) {
            const model = @import("metawork_product_office_component");
            const source = url.slice();
            const github = std.mem.startsWith(u8, source, model.runtime_prefix);
            if (!github and !std.mem.startsWith(u8, source, model.wheel_prefix) and !std.mem.startsWith(u8, source, model.mirror_prefix)) return error.InvalidResponse;
            var location: ?update.Url = null;
            const status = try self.streamAt(source, sink, cancellation, .fromSeconds(30 * 60), if (github) &location else null);
            if (location) |redirect| {
                if (!std.mem.startsWith(u8, redirect.slice(), "https://release-assets.githubusercontent.com/")) return error.InvalidResponse;
                return self.downloadAt(redirect.slice(), sink, cancellation, .fromSeconds(30 * 60));
            }
            return status;
        }
        if (!update.validDownloadUrl(url.slice())) return error.InvalidResponse;
        return self.downloadAt(url.slice(), sink, cancellation, .fromSeconds(30 * 60));
    }

    fn downloadAt(self: *Adapter, url: []const u8, sink: *std.Io.Writer, cancellation: *Cancellation, timeout: std.Io.Duration) Error!u16 {
        return self.streamAt(url, sink, cancellation, timeout, null);
    }

    fn streamAt(self: *Adapter, url: []const u8, sink: *std.Io.Writer, cancellation: *Cancellation, timeout: std.Io.Duration, location: ?*?update.Url) Error!u16 {
        const result = self.http.run(.{
            .consumer = self.download_consumer,
            .isolation = .public,
            .budget = .{ .deadline = .fromNow(self.http.io, .{ .raw = timeout, .clock = .boot }) },
            .cancellation = .atomic(&cancellation.state),
        }, fetchInto, .{ url, sink, location });
        cancellation.http_request = result.http_request;
        return switch (result.outcome) {
            .completed => |status| status catch |err| mapError(err),
            .failed => |err| mapError(err),
        };
    }

    fn fetchInto(operation: *http.Operation, url: []const u8, sink: *std.Io.Writer, location: ?*?update.Url) http.Error!u16 {
        const uri = std.Uri.parse(url) catch return operation.fail(error.InvalidRequest);
        var request = try operation.open(.GET, uri, .{ .standard_headers = .{ .accept_encoding = .{ .override = "identity" } }, .headers = &.{
            .{ .name = "Cache-Control", .value = "no-cache" },
        } });
        defer request.deinit();
        try request.send(null);
        var response = try request.receiveHead();
        const status: u16 = @intFromEnum(response.head.status);
        if (location) |out| if (status == 302 or status == 307) {
            out.* = update.Url.init(response.head.location orelse return operation.fail(error.InvalidResponse)) catch return operation.fail(error.InvalidResponse);
        };
        if (status != 200) return status;
        if (response.head.content_encoding != .identity) return operation.fail(error.InvalidResponse);
        try request.stream(&response, sink);
        return status;
    }

    fn perform(context: *anyopaque, request: Request, output: []u8, cancellation: *Cancellation, diagnostic: *?update.CheckDiagnostic) Error!Response {
        const self: *Adapter = @ptrCast(@alignCast(context));
        if (cancellation.state.load(.acquire) != 0) return error.Cancelled;
        const url = switch (request) {
            .manifest => update.manifest_url,
            .download => |*value| value.slice(),
        };
        if (request == .download and !update.validDownloadUrl(url)) return error.InvalidResponse;
        const seconds: i64 = if (request == .manifest) 10 else 5;
        return self.performAt(url, request == .download, output, cancellation, .fromSeconds(seconds), diagnostic);
    }

    fn performAt(self: *Adapter, url: []const u8, head: bool, output: []u8, cancellation: *Cancellation, timeout: std.Io.Duration, diagnostic: *?update.CheckDiagnostic) Error!Response {
        const result = self.http.run(.{
            .consumer = .update,
            .isolation = .public,
            .budget = .{ .deadline = .fromNow(self.http.io, .{ .raw = timeout, .clock = .boot }) },
            .cancellation = .atomic(&cancellation.state),
        }, fetch, .{ url, head, output });
        // Typed facts only. The engine reports no endpoint, address or header,
        // and Product chooses how much of this the user sees.
        diagnostic.* = if (result.diagnostic) |evidence| .{
            .phase = evidence.phase,
            .cause = evidence.cause,
            .elapsed = .fromMilliseconds(evidence.elapsed_ms),
        } else null;
        cancellation.http_request = result.http_request;
        return switch (result.outcome) {
            .completed => |response| response catch |err| mapError(err),
            .failed => |err| mapError(err),
        };
    }

    fn fetch(operation: *http.Operation, url: []const u8, head: bool, output: []u8) http.Error!Response {
        const uri = std.Uri.parse(url) catch return operation.fail(error.InvalidRequest);
        var request = try operation.open(if (head) .HEAD else .GET, uri, .{ .standard_headers = .{ .accept_encoding = .{ .override = "identity" } }, .headers = &.{
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "Cache-Control", .value = "no-cache" },
        } });
        defer request.deinit();
        try request.send(null);
        var response = try request.receiveHead();
        const status: u16 = @intFromEnum(response.head.status);
        // Product chooses endpoints. No package, redirect or error body is read.
        if (head or status != 200) return .{ .status = status };
        if (response.head.content_encoding != .identity) return operation.fail(error.InvalidResponse);
        const body = try request.readAll(&response, output);
        return .{ .status = status, .body_len = body.len };
    }

    fn mapError(err: http.Error) Error {
        return switch (err) {
            error.Cancelled => error.Cancelled,
            error.DeadlineExceeded => error.Timeout,
            error.InvalidRequest, error.InvalidResponse, error.ResponseTooLarge => error.InvalidResponse,
            else => error.Network,
        };
    }
};

test "updates HTTP refuses cancellation and untrusted download before any network work" {
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var adapter: Adapter = .{ .http = &engine };
    var cancellation: Cancellation = .{ .io = std.testing.io };
    var buffer: [8]u8 = undefined;
    var bad_url: update.Url = .{ .len = "https://evil.test/package.exe".len };
    @memcpy(bad_url.bytes[0..bad_url.len], "https://evil.test/package.exe");
    var diagnostic: ?update.CheckDiagnostic = null;
    try std.testing.expectError(error.InvalidResponse, adapter.transport().perform_fn(&adapter, .{ .download = bad_url }, &buffer, &cancellation, &diagnostic));
    try std.testing.expect(diagnostic == null);
    cancellation.cancel();
    try std.testing.expectError(error.Cancelled, adapter.transport().perform_fn(&adapter, .manifest, &buffer, &cancellation, &diagnostic));
}

test "updates HTTP real GET and HEAD enforce byte bounds and never follow redirects" {
    const Server = struct {
        listener: *std.Io.net.Server,
        mode: enum { get, head, oversized, redirect, invalid_encoding },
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
            var writes: [4096]u8 = undefined;
            var reader = connection.reader(std.testing.io, &reads);
            var writer = connection.writer(std.testing.io, &writes);
            var server: std.http.Server = .init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            try std.testing.expectEqual(if (self.mode == .head) std.http.Method.HEAD else .GET, request.head.method);
            var headers = request.iterateHeaders();
            var encoding_count: usize = 0;
            var identity_count: usize = 0;
            var cache = false;
            var auth = false;
            while (headers.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "Accept-Encoding")) {
                    encoding_count += 1;
                    if (std.mem.eql(u8, header.value, "identity")) identity_count += 1;
                }
                if (std.ascii.eqlIgnoreCase(header.name, "Cache-Control")) cache = std.mem.eql(u8, header.value, "no-cache");
                if (std.ascii.eqlIgnoreCase(header.name, "Authorization")) auth = true;
            }
            try std.testing.expect(cache and !auth);
            if (self.mode == .redirect) {
                try request.respond("", .{ .status = .found, .keep_alive = false, .extra_headers = &.{.{ .name = "Location", .value = "https://evil.test/package" }} });
            } else if (self.mode == .invalid_encoding) {
                try request.respond("invalid compressed content", .{ .keep_alive = false, .extra_headers = &.{.{ .name = "Content-Encoding", .value = "gzip" }} });
            } else {
                try request.respond(if (self.mode == .oversized) "123456789" else "{}", .{ .keep_alive = false });
            }
            try std.testing.expectEqual(@as(usize, 1), encoding_count);
            try std.testing.expectEqual(@as(usize, 1), identity_count);
        }
    };
    for ([_]@FieldType(Server, "mode"){ .get, .head, .oversized, .redirect, .invalid_encoding }) |mode| {
        var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .nothing });
        defer threaded.deinit();
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try address.listen(std.testing.io, .{ .kernel_backlog = 1 });
        defer listener.deinit(std.testing.io);
        var server: Server = .{ .listener = &listener, .mode = mode };
        const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
        const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/manifest.json", .{listener.socket.address.getPort()});
        defer std.testing.allocator.free(url);
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, threaded.io());
        defer engine.deinit();
        var adapter: Adapter = .{ .http = &engine };
        var cancellation: Cancellation = .{ .io = threaded.io() };
        var buffer: [2]u8 = undefined;
        var diagnostic: ?update.CheckDiagnostic = null;
        const result = adapter.performAt(url, mode == .head, &buffer, &cancellation, .fromSeconds(5), &diagnostic);
        thread.join();
        try std.testing.expectEqual(@as(?anyerror, null), server.failure);
        switch (mode) {
            .get => {
                try std.testing.expectEqual(@as(u16, 200), (try result).status);
                try std.testing.expectEqual(@as(usize, 2), (try result).body_len);
                try std.testing.expectEqualStrings("{}", &buffer);
            },
            .head => {
                try std.testing.expectEqual(@as(u16, 200), (try result).status);
                try std.testing.expectEqual(@as(usize, 0), (try result).body_len);
            },
            .redirect => try std.testing.expectEqual(@as(u16, 302), (try result).status),
            .oversized, .invalid_encoding => try std.testing.expectError(error.InvalidResponse, result),
        }
    }
}

test "updates HTTP deadline and cancellation join a real blocked response before returning" {
    const Server = struct {
        listener: *std.Io.net.Server,
        cancellation: *Cancellation,
        cancel_after_request: bool,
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
            _ = try server.receiveHead();
            if (self.cancel_after_request) self.cancellation.cancel();
            // EOF proves the losing HTTP operation closed its connection.
            _ = reader.interface.takeByte() catch |err| switch (err) {
                error.EndOfStream => return,
                else => return err,
            };
            return error.UnexpectedRequestBody;
        }
    };
    for ([_]bool{ false, true }) |cancel| {
        var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .nothing });
        defer threaded.deinit();
        var cancellation: Cancellation = .{ .io = threaded.io() };
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try address.listen(std.testing.io, .{ .kernel_backlog = 1 });
        defer listener.deinit(std.testing.io);
        var server: Server = .{ .listener = &listener, .cancellation = &cancellation, .cancel_after_request = cancel };
        const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
        const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/manifest.json", .{listener.socket.address.getPort()});
        defer std.testing.allocator.free(url);
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, threaded.io());
        defer engine.deinit();
        var adapter: Adapter = .{ .http = &engine };
        var buffer: [8]u8 = undefined;
        var diagnostic: ?update.CheckDiagnostic = null;
        const result = adapter.performAt(url, false, &buffer, &cancellation, .fromMilliseconds(500), &diagnostic);
        thread.join();
        try std.testing.expectEqual(@as(?anyerror, null), server.failure);
        if (cancel) try std.testing.expectError(error.Cancelled, result) else try std.testing.expectError(error.Timeout, result);
    }
}

test "updates HTTP registration failure is a network failure rather than cancellation" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .nothing, .concurrent_limit = .nothing });
    defer threaded.deinit();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, threaded.io());
    defer engine.deinit();
    var adapter: Adapter = .{ .http = &engine };
    var cancellation: Cancellation = .{ .io = threaded.io() };
    var buffer: [8]u8 = undefined;
    var diagnostic: ?update.CheckDiagnostic = null;
    try std.testing.expectError(error.Network, adapter.performAt("http://127.0.0.1:1/fixture", false, &buffer, &cancellation, .fromSeconds(30), &diagnostic));
}

test "updates report where a real check stopped and why" {
    const Phase = @FieldType(update.CheckDiagnostic, "phase");
    const Cause = @FieldType(update.CheckDiagnostic, "cause");
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, threaded.io());
    defer engine.deinit();
    var adapter: Adapter = .{ .http = &engine };
    var cancellation: Cancellation = .{ .io = threaded.io() };
    var buffer: [8]u8 = undefined;

    // A reserved name that must not resolve stops before any connection.
    // A refused TCP connection is covered by the engine's own tests: std
    // aborts on the Windows CONNECTION_REFUSED status rather than returning.
    var unresolved: ?update.CheckDiagnostic = null;
    try std.testing.expectError(error.Network, adapter.performAt("http://metawork-update-check.invalid/manifest.json", false, &buffer, &cancellation, .fromSeconds(10), &unresolved));
    try std.testing.expectEqual(Phase.resolve, unresolved.?.phase);
    try std.testing.expectEqual(Cause.dns_failed, unresolved.?.cause);

    // A plain HTTP listener answering an HTTPS request fails the handshake.
    // How finely std classifies a peer that drops a handshake is platform
    // dependent, so this case fixes only the phase, which is the fact a real
    // request has to carry. Each cause is pinned one by one by the engine's
    // own injected tests instead.
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{ .kernel_backlog = 1 });
    defer listener.deinit(std.testing.io);
    const Plaintext = struct {
        fn run(value: *std.Io.net.Server) void {
            var connection = value.accept(std.testing.io) catch return;
            defer connection.close(std.testing.io);
            // Answer the ClientHello with plain HTTP, which is not a TLS
            // record, so the handshake fails rather than the connection.
            var reply: [128]u8 = undefined;
            var writer = connection.writer(std.testing.io, &reply);
            writer.interface.writeAll("HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n") catch return;
            writer.interface.flush() catch return;
        }
    };
    const thread = try std.Thread.spawn(.{}, Plaintext.run, .{&listener});
    defer thread.join();
    const url = try std.fmt.allocPrint(std.testing.allocator, "https://127.0.0.1:{d}/manifest.json", .{listener.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var handshake: ?update.CheckDiagnostic = null;
    try std.testing.expectError(error.Network, adapter.performAt(url, false, &buffer, &cancellation, .fromSeconds(5), &handshake));
    try std.testing.expectEqual(Phase.connect, handshake.?.phase);
    try std.testing.expect(handshake.?.cause == .tls_failed or handshake.?.cause == .connect_failed);
}

test "updates HTTP streams an installer body and refuses an untrusted one" {
    const Server = struct {
        listener: *std.Io.net.Server,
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
            var writes: [4096]u8 = undefined;
            var reader = connection.reader(std.testing.io, &reads);
            var writer = connection.writer(std.testing.io, &writes);
            var server: std.http.Server = .init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            try request.respond("installer bytes", .{ .keep_alive = false });
        }
    };
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{ .kernel_backlog = 1 });
    defer listener.deinit(std.testing.io);
    var server: Server = .{ .listener = &listener };
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/setup.exe", .{listener.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, threaded.io());
    defer engine.deinit();
    var adapter: Adapter = .{ .http = &engine };
    var cancellation: Cancellation = .{ .io = threaded.io() };
    var buffer: [64]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&buffer);
    const status = adapter.downloadAt(url, &sink, &cancellation, .fromSeconds(5));
    thread.join();
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    try std.testing.expectEqual(@as(u16, 200), try status);
    try std.testing.expectEqualStrings("installer bytes", sink.buffered());

    var bad_url: update.Url = .{ .len = "https://evil.test/setup.exe".len };
    @memcpy(bad_url.bytes[0..bad_url.len], "https://evil.test/setup.exe");
    try std.testing.expectError(error.InvalidResponse, adapter.transport().download_fn(&adapter, bad_url, &sink, &cancellation));
}

test "Office component HTTP detects a dropped body and downloads again on a fresh request" {
    const Server = struct {
        listener: *std.Io.net.Server,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }
        fn serve(self: *@This()) !void {
            for ([_]bool{ false, true }) |complete| {
                const stream = try self.listener.accept(std.testing.io);
                defer stream.close(std.testing.io);
                var input: [4096]u8 = undefined;
                var output: [512]u8 = undefined;
                var reader = stream.reader(std.testing.io, &input);
                var writer = stream.writer(std.testing.io, &output);
                var server: std.http.Server = .init(&reader.interface, &writer.interface);
                _ = try server.receiveHead();
                try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\n");
                try writer.interface.writeAll(if (complete) "abcd" else "ab");
                try writer.interface.flush();
            }
        }
    };
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{ .kernel_backlog = 1 });
    defer listener.deinit(std.testing.io);
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/component", .{listener.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, threaded.io());
    defer engine.deinit();
    var adapter: Adapter = .{ .http = &engine, .download_consumer = .office_component };
    var cancellation: Cancellation = .{ .io = threaded.io() };
    var server: Server = .{ .listener = &listener };
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    var partial: [16]u8 = undefined;
    var first: std.Io.Writer = .fixed(&partial);
    const dropped = adapter.downloadAt(url, &first, &cancellation, .fromSeconds(5));
    var full: [16]u8 = undefined;
    var retry: std.Io.Writer = .fixed(&full);
    const status = adapter.downloadAt(url, &retry, &cancellation, .fromSeconds(5));
    thread.join();
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    if (dropped) |_| return error.AcceptedTruncatedBody else |err| try std.testing.expect(err == error.Network or err == error.InvalidResponse);
    try std.testing.expectEqual(@as(u16, 200), try status);
    try std.testing.expectEqualStrings("abcd", retry.buffered());
}
