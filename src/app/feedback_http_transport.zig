//! Application-owned feedback requests over the shared HTTP execution layer.
//! The endpoints are Product's. An upload's bearer, when present, is one
//! Account lease moved into that single request; a bundle download carries
//! the service's admin token and nothing of the Account.
const std = @import("std");
const http = @import("metawork_http_transport");
const feedback = @import("metawork_product_feedback");

pub const Upload = struct {
    body: []const u8,
    content_type: []const u8,
    key: []const u8,
    authorization: ?[]const u8,
    principal: ?[]const u8,
};
pub const Response = struct { status: u16, body_len: usize = 0 };
pub const Error = error{ Network, Timeout, Cancelled, InvalidResponse };

/// One report's reproduction bundle, read with the service's admin token.
pub const Download = struct {
    report_id: []const u8,
    authorization: []const u8,
};

pub const Transport = struct {
    context: *anyopaque,
    perform_fn: *const fn (*anyopaque, Upload, []u8, *const std.atomic.Value(u32), *?u64) Error!Response,
    /// Writes the bundle into `sink` and answers the status; nothing is
    /// written for a status other than 200. A sink that refuses more ends
    /// the download as `InvalidResponse`.
    download_fn: *const fn (*anyopaque, Download, *std.Io.Writer, *const std.atomic.Value(u32)) Error!u16,
};

pub const Adapter = struct {
    http: *http.Engine,

    pub fn transport(self: *Adapter) Transport {
        return .{ .context = self, .perform_fn = perform, .download_fn = download };
    }

    fn download(context: *anyopaque, request: Download, sink: *std.Io.Writer, cancellation: *const std.atomic.Value(u32)) Error!u16 {
        const self: *Adapter = @ptrCast(@alignCast(context));
        var url: [128]u8 = undefined;
        return self.downloadAt(feedback.bundleUrl(&url, request.report_id) orelse return error.InvalidResponse, request.authorization, sink, cancellation, .fromSeconds(5 * 60));
    }

    fn downloadAt(self: *Adapter, url: []const u8, authorization: []const u8, sink: *std.Io.Writer, cancellation: *const std.atomic.Value(u32), timeout: std.Io.Duration) Error!u16 {
        if (cancellation.load(.acquire) != 0) return error.Cancelled;
        const result = self.http.run(.{
            .consumer = .feedback,
            .isolation = .of(.feedback_admin, "reports"),
            .budget = .{ .deadline = .fromNow(self.http.io, .{ .raw = timeout, .clock = .boot }) },
            .cancellation = .atomic(cancellation),
        }, fetchBundle, .{ url, authorization, sink });
        return switch (result.outcome) {
            .completed => |status| status catch |err| mapError(err),
            .failed => |err| mapError(err),
        };
    }

    fn fetchBundle(operation: *http.Operation, url: []const u8, authorization: []const u8, sink: *std.Io.Writer) http.Error!u16 {
        const uri = std.Uri.parse(url) catch return operation.fail(error.InvalidRequest);
        var request = try operation.open(.GET, uri, .{ .standard_headers = .{ .accept_encoding = .{ .override = "identity" } }, .headers = &.{
            .{ .name = "Accept", .value = "application/zip" },
            .{ .name = "Authorization", .value = authorization },
        } });
        defer request.deinit();
        try request.send(null);
        var response = try request.receiveHead();
        const status: u16 = @intFromEnum(response.head.status);
        if (status != 200) return status;
        if (response.head.content_encoding != .identity) return operation.fail(error.InvalidResponse);
        try request.stream(&response, sink);
        return status;
    }

    fn perform(context: *anyopaque, upload: Upload, output: []u8, cancellation: *const std.atomic.Value(u32), http_request: *?u64) Error!Response {
        const self: *Adapter = @ptrCast(@alignCast(context));
        http_request.* = null;
        if (cancellation.load(.acquire) != 0) return error.Cancelled;
        const result = self.http.run(.{
            .consumer = .feedback,
            .isolation = if (upload.principal) |principal| .of(.metask_account, principal) else .public,
            .budget = .{ .deadline = .fromNow(self.http.io, .{ .raw = .fromSeconds(60), .clock = .boot }) },
            .cancellation = .atomic(cancellation),
        }, fetch, .{ feedback.endpoint, upload, output });
        http_request.* = result.http_request;
        return switch (result.outcome) {
            .completed => |response| response catch |err| mapError(err),
            .failed => |err| mapError(err),
        };
    }

    fn fetch(operation: *http.Operation, url: []const u8, upload: Upload, output: []u8) http.Error!Response {
        const uri = std.Uri.parse(url) catch return operation.fail(error.InvalidRequest);
        const standard: std.http.Client.Request.Headers = .{ .accept_encoding = .{ .override = "identity" }, .content_type = .{ .override = upload.content_type } };
        var request = if (upload.authorization) |authorization| try operation.open(.POST, uri, .{ .standard_headers = standard, .headers = &.{
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "Idempotency-Key", .value = upload.key },
            .{ .name = "Authorization", .value = authorization },
        } }) else try operation.open(.POST, uri, .{ .standard_headers = standard, .headers = &.{
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "Idempotency-Key", .value = upload.key },
        } });
        defer request.deinit();
        try request.send(upload.body);
        var response = try request.receiveHead();
        const status: u16 = @intFromEnum(response.head.status);
        if (status != 200 and status != 201) return .{ .status = status };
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

test "feedback HTTP refuses a cancelled upload before any network work" {
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var adapter: Adapter = .{ .http = &engine };
    var cancellation: std.atomic.Value(u32) = .init(1);
    var buffer: [8]u8 = undefined;
    var http_request: ?u64 = null;
    try std.testing.expectError(error.Cancelled, adapter.transport().perform_fn(&adapter, .{
        .body = "{}",
        .content_type = "application/json",
        .key = "0f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607",
        .authorization = null,
        .principal = null,
    }, &buffer, &cancellation, &http_request));
    try std.testing.expectEqual(null, http_request);
}

test "feedback HTTP refuses a cancelled or unnamed bundle download before any network work" {
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var adapter: Adapter = .{ .http = &engine };
    var buffer: [8]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&buffer);
    var cancelled: std.atomic.Value(u32) = .init(1);
    try std.testing.expectError(error.Cancelled, adapter.transport().download_fn(&adapter, .{ .report_id = "FB-20261206-TESTTEST", .authorization = "Bearer t" }, &sink, &cancelled));
    var running: std.atomic.Value(u32) = .init(0);
    try std.testing.expectError(error.InvalidResponse, adapter.transport().download_fn(&adapter, .{ .report_id = "FB-2026/../x", .authorization = "Bearer t" }, &sink, &running));
}

test "feedback HTTP downloads a bundle with the admin token, bounded by its sink, and follows no redirect" {
    const Mode = enum { bundle, refused, redirect, oversized, invalid_encoding };
    const Server = struct {
        listener: *std.Io.net.Server,
        mode: Mode,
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
            try std.testing.expectEqual(std.http.Method.GET, request.head.method);
            try std.testing.expectEqualStrings("/api/reports/FB-1A/bundle", request.head.target);
            var headers = request.iterateHeaders();
            var identity: usize = 0;
            var authorized: usize = 0;
            while (headers.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "Accept-Encoding") and std.mem.eql(u8, header.value, "identity")) identity += 1;
                if (std.ascii.eqlIgnoreCase(header.name, "Authorization") and std.mem.eql(u8, header.value, "Bearer admin-token")) authorized += 1;
            }
            switch (self.mode) {
                .bundle, .oversized => try request.respond("PK-bundle-bytes", .{ .keep_alive = false }),
                .refused => try request.respond("{\"error\":\"unauthorized\"}", .{ .status = .unauthorized, .keep_alive = false }),
                .redirect => try request.respond("", .{ .status = .found, .keep_alive = false, .extra_headers = &.{.{ .name = "Location", .value = "https://evil.test/bundle" }} }),
                .invalid_encoding => try request.respond("compressed", .{ .keep_alive = false, .extra_headers = &.{.{ .name = "Content-Encoding", .value = "gzip" }} }),
            }
            try std.testing.expectEqual(@as(usize, 1), identity);
            try std.testing.expectEqual(@as(usize, 1), authorized);
        }
    };
    for (std.enums.values(Mode)) |mode| {
        var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .nothing });
        defer threaded.deinit();
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try address.listen(std.testing.io, .{ .kernel_backlog = 1 });
        defer listener.deinit(std.testing.io);
        var server: Server = .{ .listener = &listener, .mode = mode };
        const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
        var url: [64]u8 = undefined;
        var engine: http.Engine = undefined;
        engine.init(std.testing.allocator, threaded.io());
        defer engine.deinit();
        var adapter: Adapter = .{ .http = &engine };
        var cancellation: std.atomic.Value(u32) = .init(0);
        var buffer: [15]u8 = undefined;
        var sink: std.Io.Writer = .fixed(if (mode == .oversized) buffer[0..14] else &buffer);
        const result = adapter.downloadAt(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/api/reports/FB-1A/bundle", .{listener.socket.address.getPort()}), "Bearer admin-token", &sink, &cancellation, .fromSeconds(5));
        thread.join();
        try std.testing.expectEqual(@as(?anyerror, null), server.failure);
        switch (mode) {
            .bundle => {
                try std.testing.expectEqual(@as(u16, 200), try result);
                try std.testing.expectEqualStrings("PK-bundle-bytes", sink.buffered());
            },
            // Nothing of a refusal or a redirect is written, and the token
            // goes nowhere the service points.
            .refused => {
                try std.testing.expectEqual(@as(u16, 401), try result);
                try std.testing.expectEqual(@as(usize, 0), sink.buffered().len);
            },
            .redirect => {
                try std.testing.expectEqual(@as(u16, 302), try result);
                try std.testing.expectEqual(@as(usize, 0), sink.buffered().len);
            },
            .oversized, .invalid_encoding => try std.testing.expectError(error.InvalidResponse, result),
        }
    }
}
