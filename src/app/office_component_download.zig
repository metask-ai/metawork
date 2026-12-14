//! The Office Python component's downloads over the shared HTTP execution
//! layer. Only a locked input's own addresses are fetched: the caller passes
//! the input and which of its sources to read, never a URL. The download site
//! is never followed through a redirect, as with updates. Only the upstream
//! runtime archive may redirect, once, to GitHub's release asset host.
const std = @import("std");
const http = @import("metawork_http_transport");
const model = @import("metawork_product_office_component");

pub const Source = enum { mirror, upstream };
pub const Error = error{ Network, Cancelled };
pub const release_assets_prefix = "https://release-assets.githubusercontent.com/";

/// The port the installer reads inputs through. A 200 status means the body
/// went to `sink`; any other status is the source's answer, unread.
pub const Fetcher = struct {
    context: *anyopaque,
    fetch_fn: *const fn (*anyopaque, *const model.Input, Source, *std.Io.Writer, *std.Io.Event) Error!u16,

    pub fn fetch(self: Fetcher, input: *const model.Input, source: Source, sink: *std.Io.Writer, cancel: *std.Io.Event) Error!u16 {
        return self.fetch_fn(self.context, input, source, sink, cancel);
    }
};

/// Where a source may redirect to, if anywhere.
pub fn redirectPrefix(input: *const model.Input, source: Source) ?[]const u8 {
    return switch (source) {
        .mirror => null,
        .upstream => if (std.mem.startsWith(u8, input.upstream, model.runtime_prefix)) release_assets_prefix else null,
    };
}

pub const Http = struct {
    engine: *http.Engine,

    pub fn fetcher(self: *Http) Fetcher {
        return .{ .context = self, .fetch_fn = fetch };
    }

    fn fetch(context: *anyopaque, input: *const model.Input, source: Source, sink: *std.Io.Writer, cancel: *std.Io.Event) Error!u16 {
        const self: *Http = @ptrCast(@alignCast(context));
        if (cancel.isSet()) return error.Cancelled;
        const url = switch (source) {
            .mirror => input.mirror,
            .upstream => input.upstream,
        };
        return self.follow(url, sink, cancel, redirectPrefix(input, source));
    }

    /// One GET, and one more only when it redirects into `allowed`.
    fn follow(self: *Http, url: []const u8, sink: *std.Io.Writer, cancel: *std.Io.Event, allowed: ?[]const u8) Error!u16 {
        var location: Location = .{};
        const status = try self.get(url, sink, cancel, if (allowed != null) &location else null);
        if (location.len == 0) return status;
        if (!std.mem.startsWith(u8, location.slice(), allowed.?)) return error.Network;
        return self.get(location.slice(), sink, cancel, null);
    }

    fn get(self: *Http, url: []const u8, sink: *std.Io.Writer, cancel: *std.Io.Event, location: ?*Location) Error!u16 {
        const result = self.engine.run(.{
            .consumer = .office_component,
            .isolation = .public,
            .budget = .{ .progress = .{ .connect = .fromSeconds(15), .idle = .fromSeconds(60), .deadline = .fromNow(self.engine.io, .{ .raw = .fromSeconds(30 * 60), .clock = .boot }) } },
            .cancellation = .event(cancel),
        }, fetchInto, .{ url, sink, location });
        return switch (result.outcome) {
            .completed => |status| status catch |err| mapError(err),
            .failed => |err| mapError(err),
        };
    }

    fn fetchInto(operation: *http.Operation, url: []const u8, sink: *std.Io.Writer, location: ?*Location) http.Error!u16 {
        const uri = std.Uri.parse(url) catch return operation.fail(error.InvalidRequest);
        var request = try operation.open(.GET, uri, .{ .standard_headers = .{ .accept_encoding = .{ .override = "identity" } }, .headers = &.{
            .{ .name = "Cache-Control", .value = "no-cache" },
        } });
        defer request.deinit();
        try request.send(null);
        var response = try request.receiveHead();
        const status: u16 = @intFromEnum(response.head.status);
        if (location) |out| if (status == 302 or status == 307) {
            const target = response.head.location orelse return operation.fail(error.InvalidResponse);
            if (target.len == 0 or target.len > out.bytes.len) return operation.fail(error.InvalidResponse);
            @memcpy(out.bytes[0..target.len], target);
            out.len = target.len;
        };
        if (status != 200) return status;
        if (response.head.content_encoding != .identity) return operation.fail(error.InvalidResponse);
        try request.stream(&response, sink);
        return status;
    }

    fn mapError(err: http.Error) Error {
        return if (err == error.Cancelled) error.Cancelled else error.Network;
    }
};

const Location = struct {
    bytes: [4096]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const Location) []const u8 {
        return self.bytes[0..self.len];
    }
};

test "Office component redirects only the upstream runtime archive, to release assets" {
    const runtime: model.Input = .{ .name = "cpython.tar.gz", .bytes = 1, .sha256 = "", .mirror = model.mirror_runtime_prefix ++ "cpython.tar.gz", .upstream = model.runtime_prefix ++ "20260901/cpython.tar.gz" };
    const wheel: model.Input = .{ .name = "x.whl", .bytes = 1, .sha256 = "", .mirror = model.mirror_wheel_prefix ++ "x.whl", .upstream = model.wheel_prefix ++ "ab/x.whl" };
    try std.testing.expectEqual(@as(?[]const u8, null), redirectPrefix(&runtime, .mirror));
    try std.testing.expectEqual(@as(?[]const u8, null), redirectPrefix(&wheel, .mirror));
    try std.testing.expectEqual(@as(?[]const u8, null), redirectPrefix(&wheel, .upstream));
    try std.testing.expectEqualStrings(release_assets_prefix, redirectPrefix(&runtime, .upstream).?);
}

/// A loopback server that answers each accepted request from a script.
const ScriptedServer = struct {
    listener: *std.Io.net.Server,
    answers: []const []const u8,
    failure: ?anyerror = null,

    fn run(self: *ScriptedServer) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }
    fn serve(self: *ScriptedServer) !void {
        for (self.answers) |answer| {
            const stream = try self.listener.accept(std.testing.io);
            defer stream.close(std.testing.io);
            var input: [4096]u8 = undefined;
            var output: [512]u8 = undefined;
            var reader = stream.reader(std.testing.io, &input);
            var writer = stream.writer(std.testing.io, &output);
            var server: std.http.Server = .init(&reader.interface, &writer.interface);
            _ = try server.receiveHead();
            try writer.interface.writeAll(answer);
            try writer.interface.flush();
        }
    }
};

test "Office component HTTP detects a dropped body and downloads again on a fresh request" {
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
    var downloads: Http = .{ .engine = &engine };
    var cancel: std.Io.Event = .unset;
    var server: ScriptedServer = .{ .listener = &listener, .answers = &.{
        "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nab",
        "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nabcd",
    } };
    const thread = try std.Thread.spawn(.{}, ScriptedServer.run, .{&server});
    var partial: [16]u8 = undefined;
    var first: std.Io.Writer = .fixed(&partial);
    const dropped = downloads.get(url, &first, &cancel, null);
    var full: [16]u8 = undefined;
    var retry: std.Io.Writer = .fixed(&full);
    const status = downloads.get(url, &retry, &cancel, null);
    thread.join();
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    if (dropped) |_| return error.AcceptedTruncatedBody else |err| try std.testing.expectEqual(error.Network, err);
    try std.testing.expectEqual(@as(u16, 200), try status);
    try std.testing.expectEqualStrings("abcd", retry.buffered());
}

test "Office component HTTP follows one redirect into the allowed host and nothing else" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(std.testing.io, .{ .kernel_backlog = 1 });
    defer listener.deinit(std.testing.io);
    const port = listener.socket.address.getPort();
    const a = std.testing.allocator;
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/", .{port});
    defer a.free(base);
    const url = try std.fmt.allocPrint(a, "{s}archive", .{base});
    defer a.free(url);
    const to_asset = try std.fmt.allocPrint(a, "HTTP/1.1 302 Found\r\nLocation: {s}asset\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{base});
    defer a.free(to_asset);
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nbody";
    const elsewhere = "HTTP/1.1 302 Found\r\nLocation: https://elsewhere.example/asset\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    var engine: http.Engine = undefined;
    engine.init(a, threaded.io());
    defer engine.deinit();
    var downloads: Http = .{ .engine = &engine };
    var cancel: std.Io.Event = .unset;
    var server: ScriptedServer = .{
        .listener = &listener,
        .answers = &.{
            // Allowed: one redirect into the host, then its body.
            to_asset, ok,
            // Not allowed to redirect: the 302 is the answer.
            to_asset,
            // Allowed, but the redirect leaves the host.
            elsewhere,
            // Allowed, and the asset redirects again: never followed twice.
            to_asset, to_asset,
        },
    };
    const thread = try std.Thread.spawn(.{}, ScriptedServer.run, .{&server});
    var buffer: [16]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&buffer);
    try std.testing.expectEqual(@as(u16, 200), try downloads.follow(url, &sink, &cancel, base));
    try std.testing.expectEqualStrings("body", sink.buffered());
    sink = .fixed(&buffer);
    try std.testing.expectEqual(@as(u16, 302), try downloads.follow(url, &sink, &cancel, null));
    try std.testing.expectError(error.Network, downloads.follow(url, &sink, &cancel, base));
    try std.testing.expectEqual(@as(u16, 302), try downloads.follow(url, &sink, &cancel, base));
    thread.join();
    try std.testing.expectEqual(@as(?anyerror, null), server.failure);
    try std.testing.expectEqual(@as(usize, 0), sink.buffered().len);
}
