//! Knowledge service requests over the shared HTTP execution layer. What is
//! asked, and what an answer means, is Product's (src/product/knowledge).
const std = @import("std");
const http = @import("metawork_http_transport");
const service = @import("metawork_product_knowledge").service;

pub const Adapter = struct {
    http: *http.Engine,

    pub fn transport(self: *Adapter) service.Transport {
        return .{ .context = self, .perform_fn = perform };
    }

    fn perform(context: *anyopaque, request: service.Request, control: service.Control, output: []u8, http_request: *?u64) service.TransportError!service.Response {
        const self: *Adapter = @ptrCast(@alignCast(context));
        const result = self.http.run(.{
            .consumer = .knowledge,
            .isolation = .of(.metask_account, request.account),
            .budget = .{ .deadline = control.deadline },
            .cancellation = .event(control.cancellation),
        }, fetch, .{ request, output });
        http_request.* = result.http_request;
        return switch (result.outcome) {
            .completed => |response| response catch |err| mapError(err),
            .failed => |err| mapError(err),
        };
    }

    fn fetch(operation: *http.Operation, request: service.Request, output: []u8) http.Error!service.Response {
        // No credential ever leaves without TLS.
        const uri = std.Uri.parse(request.url) catch return operation.fail(error.InvalidRequest);
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) return operation.fail(error.InvalidRequest);
        var storage: ["Bearer ".len + service.Limits.token_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &storage);
        const credential: std.http.Header = switch (request.credential) {
            .bearer => |value| .{ .name = "Authorization", .value = std.fmt.bufPrint(&storage, "Bearer {s}", .{value}) catch return operation.fail(error.InvalidRequest) },
            .ticket => |value| .{ .name = "X-KB-Read", .value = value },
        };
        const headers = [_]std.http.Header{
            .{ .name = "Accept", .value = "application/json, */*" },
            credential,
            .{ .name = "Origin", .value = service.origin },
        };
        var exchange = try operation.open(switch (request.method) {
            .get => .GET,
            .post => .POST,
        }, uri, .{
            .standard_headers = .{ .accept_encoding = .{ .override = "identity" } },
            .headers = headers[0..if (request.as_page) 3 else 2],
        });
        defer exchange.deinit();
        try exchange.send(if (request.method == .post) "" else null);
        var response = try exchange.receiveHead();
        const status: u16 = @intFromEnum(response.head.status);
        if (status != 200) return .{ .status = status, .body = "" };
        if (response.head.content_encoding != .identity) return operation.fail(error.InvalidResponse);
        var body: std.Io.Writer = .fixed(output);
        exchange.stream(&response, &body) catch |err| {
            if (err != error.ResponseTooLarge or !request.prefix) return err;
            return .{ .status = status, .body = body.buffered(), .whole = false };
        };
        return .{ .status = status, .body = body.buffered() };
    }

    fn mapError(err: http.Error) service.TransportError {
        return switch (err) {
            error.Cancelled => error.Cancelled,
            error.DeadlineExceeded => error.Timeout,
            error.InvalidRequest, error.InvalidResponse, error.ResponseTooLarge => error.InvalidResponse,
            else => error.Network,
        };
    }
};

test "knowledge HTTP sends nothing to an address without TLS" {
    var engine: http.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var adapter: Adapter = .{ .http = &engine };
    // The engine waits on it, which writes to it.
    var cancellation: std.Io.Event = .unset;
    var output: [8]u8 = undefined;
    var http_request: ?u64 = null;
    try std.testing.expectError(error.InvalidResponse, adapter.transport().perform_fn(&adapter, .{
        .url = "http://127.0.0.1:9/api/scopes",
        .credential = .{ .bearer = "session" },
        .account = "1",
    }, .{ .cancellation = &cancellation, .deadline = .fromNow(std.testing.io, .{ .raw = .fromSeconds(5), .clock = .boot }) }, &output, &http_request));
    try std.testing.expectEqual(0, engine.stats().consumers.get(.knowledge).requests);
}
