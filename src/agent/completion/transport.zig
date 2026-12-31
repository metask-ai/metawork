const std = @import("std");

const contract = @import("metawork_http_contract");

pub const Evidence = struct {
    send: contract.Send,
    diagnostic: ?contract.Diagnostic = null,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
    sensitive: bool = false,
};

pub const HttpRequest = struct {
    /// Optional synchronous result, also written on transport failure.
    evidence: ?*Evidence = null,
    url: []const u8,
    headers: []const Header,
    body: []const u8,
    method: enum { post, get } = .post,
    stream: ?ResponseStream = null,
    require_identity_encoding: bool = false,
    /// Bound for DNS, TCP and TLS. The overall request is bounded by the
    /// caller's own cancellation, so every caller states this explicitly.
    connect_timeout_ms: u32,
    /// The longest wait with no progress on the socket. What a provider sends
    /// only to keep the connection open counts as progress.
    idle_timeout_ms: u32,
    /// Bound for this one exchange, connecting included, however much keeps
    /// arriving. Null when the caller bounds it by its own cancellation.
    total_timeout_ms: ?u32 = null,
    /// The execution source (`provider_id`) that owns this request. It only
    /// isolates connection reuse and never enters the HTTP request.
    source: []const u8,
};

/// A successful response is borrowed only while the transport worker runs
/// this callback. Header strings must be consumed before reading the body.
pub const ResponseStream = struct {
    context: *anyopaque,
    receive_fn: *const fn (*anyopaque, ?[]const u8, ?u64, *std.Io.Reader) void,
};

pub const Cancellation = struct {
    state: std.atomic.Value(u32) = .init(0),
    event: std.Io.Event = .unset,
    signal_context: ?*anyopaque = null,
    signal_fn: ?*const fn (?*anyopaque, *Cancellation) void = null,

    pub fn init(transport: Transport) Cancellation {
        return .{
            .signal_context = transport.context,
            .signal_fn = transport.signal_cancellation_fn,
        };
    }

    pub fn request(self: *Cancellation) void {
        if (self.state.swap(1, .acq_rel) != 0) return;
        // A diagnostic observer snapshots the pending call at cancellation.
        defer self.event.set(std.Io.Threaded.global_single_threaded.io());
        if (self.signal_fn) |signal| signal(self.signal_context, self);
    }

    pub fn isRequested(self: *const Cancellation) bool {
        return self.state.load(.acquire) != 0;
    }

    pub fn wait(self: *const Cancellation, io: std.Io) void {
        @constCast(&self.event).wait(io) catch return;
    }
};

pub const Error = error{
    Cancelled,
    DnsFailed,
    ConnectFailed,
    TlsFailed,
    WriteFailed,
    ReadFailed,
    InvalidHttp,
    ResponseTooLarge,
    ResourceLimit,
    OutOfMemory,
    Unexpected,
};

pub const Response = struct {
    status: u16,
    body: []const u8,
};

pub const Transport = struct {
    context: ?*anyopaque = null,
    perform_fn: *const fn (
        ?*anyopaque,
        HttpRequest,
        *const Cancellation,
        []u8,
    ) Error!Response,
    signal_cancellation_fn: ?*const fn (
        ?*anyopaque,
        *Cancellation,
    ) void = null,

    /// Preserves the engine's facts with either outcome. Forwarding adapters
    /// may delegate using perform() and the borrowed request.evidence slot.
    pub fn performWithEvidence(self: Transport, request: HttpRequest, cancellation: *const Cancellation, response_buffer: []u8) struct { evidence: Evidence, outcome: Error!Response } {
        var evidence: Evidence = undefined;
        var tracked = request;
        tracked.evidence = &evidence;
        const outcome = self.perform(tracked, cancellation, response_buffer);
        return .{ .evidence = evidence, .outcome = outcome };
    }

    pub fn perform(
        self: Transport,
        request: HttpRequest,
        cancellation: *const Cancellation,
        response_buffer: []u8,
    ) Error!Response {
        // A transport without affirmative evidence cannot rule out delivery.
        if (request.evidence) |evidence| evidence.* = .{ .send = .may_have_been_sent };
        return self.perform_fn(
            self.context,
            request,
            cancellation,
            response_buffer,
        );
    }
};

test "Cancellation notification is first-writer idempotent" {
    const Fixture = struct {
        var signals: usize = 0;

        fn perform(
            _: ?*anyopaque,
            _: HttpRequest,
            _: *const Cancellation,
            _: []u8,
        ) Error!Response {
            return error.Unexpected;
        }

        fn signal(_: ?*anyopaque, _: *Cancellation) void {
            signals += 1;
        }
    };
    Fixture.signals = 0;
    var cancellation = Cancellation.init(.{
        .perform_fn = Fixture.perform,
        .signal_cancellation_fn = Fixture.signal,
    });
    cancellation.request();
    cancellation.request();
    try std.testing.expect(cancellation.isRequested());
    try std.testing.expectEqual(@as(usize, 1), Fixture.signals);
}
