//! Shared Metask HTTP transport values.
//!
//! This leaf describes only Application-owned request execution. It carries no
//! Account or Models state and contains no provider policy.

const std = @import("std");

pub const RequestKind = enum {
    exchange_code,
    refresh_token,
    userinfo,
    usage_stats,
    models,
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
};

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
    state: std.atomic.Value(u32) = .init(0),

    pub fn init(io: std.Io) Cancellation {
        return .{ .io = io };
    }

    pub fn cancel(self: *Cancellation) void {
        self.state.store(1, .release);
        self.io.futexWake(u32, &self.state.raw, std.math.maxInt(u32));
    }

    pub fn isCancelled(self: *const Cancellation) bool {
        return self.state.load(.acquire) != 0;
    }

    pub fn wait(self: *const Cancellation) void {
        while (!self.isCancelled()) {
            self.io.futexWait(u32, &self.state.raw, 0) catch return;
        }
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
