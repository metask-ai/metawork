//! Application-owned feedback upload over the shared HTTP execution layer.
//! The endpoint is Product's; the bearer, when present, is one Account lease
//! moved into this single request.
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

pub const Transport = struct {
    context: *anyopaque,
    perform_fn: *const fn (*anyopaque, Upload, []u8, *const std.atomic.Value(u32), *?u64) Error!Response,
};

pub const Adapter = struct {
    http: *http.Engine,

    pub fn transport(self: *Adapter) Transport {
        return .{ .context = self, .perform_fn = perform };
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
