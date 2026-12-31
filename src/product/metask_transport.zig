//! Shared Metask HTTP transport values.
//!
//! This leaf describes only Application-owned request execution. It carries no
//! Account or Models state and contains no provider policy.

const std = @import("std");

pub const RequestKind = enum {
    exchange_code,
    refresh_token,
    userinfo,
    /// The signed-in account's picture, by the version Userinfo named.
    avatar,
    usage_stats,
    /// The signed-in account's VIP level.
    vip_level,
    models,
    /// How busy each model is now.
    model_load,
    /// How fast each model uses up quota now.
    model_ratios,
    revoke,
};

pub const Request = struct {
    kind: RequestKind,
    /// Account principal the request acts for; null before the identity is
    /// established (authorization-code exchange and its first userinfo).
    /// Application isolates connection reuse by it.
    principal: ?[]const u8,
    body: []const u8 = "",
    bearer: ?[]const u8 = null,
    control: ?RequestControl = null,
    usage_stats_range: ?UsageStatsRange = null,
    /// The picture version an `avatar` request asks for; the transport puts it
    /// under the one fixed avatar path and nowhere else.
    avatar_version: ?[]const u8 = null,
};

pub const UsageStatsRange = struct {
    since: []const u8,
    before: []const u8,
};

pub const RequestId = @import("metawork_log_contract").RequestId;

pub const Observation = struct {
    http_request: ?u64 = null,
    http_status: ?u16 = null,
    request_id: ?RequestId = null,

    pub fn received(self: *Observation, status: u16, id: ?RequestId) void {
        self.http_status = status;
        self.request_id = id;
    }
};

pub const Response = struct {
    request_id: ?RequestId = null,
    status: u16,
    body: []const u8,
    /// What the response's Content-Type declared, without parameters.
    media_type: ?MediaType = null,
};

/// A response's declared media type: the essence of its Content-Type, the
/// part before any parameter, kept only when short enough to be one.
pub const MediaType = struct {
    bytes: [max_bytes]u8 = undefined,
    len: u8 = 0,

    pub const max_bytes = 64;

    pub fn init(header_value: []const u8) ?MediaType {
        const end = std.mem.indexOfScalar(u8, header_value, ';') orelse header_value.len;
        const essence = std.mem.trim(u8, header_value[0..end], " \t");
        if (essence.len == 0 or essence.len > max_bytes) return null;
        var result: MediaType = .{ .len = @intCast(essence.len) };
        _ = std.ascii.lowerString(result.bytes[0..essence.len], essence);
        return result;
    }

    /// Media types compare without regard to case.
    pub fn is(self: *const MediaType, expected: []const u8) bool {
        return std.ascii.eqlIgnoreCase(self.bytes[0..self.len], expected);
    }
};

test "a declared media type is compared by its essence alone" {
    const webp = MediaType.init(" Image/WebP ; charset=binary").?;
    try std.testing.expect(webp.is("image/webp"));
    try std.testing.expect(!webp.is("image/png"));
    try std.testing.expect(MediaType.init("") == null);
    try std.testing.expect(MediaType.init(";q=1") == null);
    try std.testing.expect(MediaType.init("x" ** (MediaType.max_bytes + 1)) == null);
}

pub const TransportError = error{
    NetworkFailed,
    /// The worker has finished without starting the HTTP request send.
    NetworkNotSent,
    CancelledNotSent,
    DeadlineExceededNotSent,
    ResponseTooLarge,
    ProtocolFailed,
    Cancelled,
    DeadlineExceeded,
};

pub const Cancellation = struct {
    io: std.Io,
    state: std.Io.Event = .unset,

    pub fn init(io: std.Io) Cancellation {
        return .{ .io = io };
    }

    pub fn cancel(self: *Cancellation) void {
        self.state.set(self.io);
    }

    pub fn isCancelled(self: *const Cancellation) bool {
        return self.state.isSet();
    }

    pub fn wait(self: *const Cancellation) void {
        @constCast(&self.state).wait(self.io) catch return;
    }
};

pub const RequestControl = struct {
    cancellation: *const Cancellation,
    deadline: std.Io.Clock.Timestamp,
    observation: ?*Observation = null,
};

pub const Transport = struct {
    context: *anyopaque,
    perform_fn: *const fn (
        context: *anyopaque,
        request: Request,
        response_buffer: []u8,
    ) TransportError!Response,

    pub fn perform(
        self: Transport,
        request: Request,
        response_buffer: []u8,
    ) TransportError!Response {
        return self.perform_fn(self.context, request, response_buffer);
    }
};
