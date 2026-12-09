//! Agent-private Streamable HTTP connector over an opaque, preauthorized
//! endpoint capability. This module owns MCP request/response headers,
//! Streamable HTTP status rules, JSON body bounds, which SSE events count as
//! messages, session state, and connector failure policy. SSE frames are
//! decoded by the Foundation SSE contract. The injected endpoint owns
//! authorization, network resources, raw byte pumping, timeout, and
//! cancellation.
//!
//! Each exchange is its own HTTP request, so a failed one leaves nothing
//! behind on the connection. The connection retires only when it cannot
//! carry another exchange: the server no longer knows its Classic session, the
//! protocol broke, or this side cannot go on. Every later request and
//! notification then fails as `fatal` without being sent. A broken protocol
//! or a local failure reports `fatal` at once, the one outcome on which
//! AgentCore also retires the client; the 404 for an expired session is still
//! reported as the complete response it is. Network, timeout, server status,
//! authorization, cancellation, an unknown outcome, and a response beyond this
//! request's bounds fail only their own exchange, never as `fatal`.

const std = @import("std");
const sse = @import("metawork_http_sse");
const envelope = @import("agent_mcp_envelope");
const connector = @import("agent_mcp_connector");
const protocol = @import("agent_mcp_http_protocol");

pub const HeaderName = protocol.HeaderName;
pub const reserved_request_header_names = protocol.reserved_request_header_names;

pub const PortFailure = enum {
    timeout,
    network,
    auth,
    server,
    cancelled,
    indeterminate,
    fatal,
};

pub const Method = enum { post, delete };

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const SinkFlow = enum { continue_reading, stop };

pub const FeedOutcome = struct {
    consumed: usize,
    flow: SinkFlow,
};

pub const ResponseControl = enum { stopped, reply_completed };
pub const ContinuationPost = struct {
    headers: []const Header,
    body: []const u8,
    response_sink: ResponseSink,
};
pub const ResponseAction = union(enum) { stop, continue_reading, post: ContinuationPost };

/// Callback-scoped check capability. The effect retains all credential
/// ownership; Backend only lends the completed envelope back for inspection.
pub const ResponseInspector = struct {
    context: *anyopaque,
    check_fn: *const fn (*anyopaque, []const u8) bool,
};

/// Callback-scoped response consumer owned by Backend. Endpoint
/// implementations may invoke it only during `perform_fn`. Header and byte
/// slices are borrowed for the duration of each callback. `feed_fn` reports
/// the exact consumed prefix so reusable effects can retain trailing bytes.
pub const ResponseSink = struct {
    context: *anyopaque,
    begin_fn: *const fn (*anyopaque, u16) SinkFlow,
    header_fn: *const fn (*anyopaque, []const u8, []const u8) SinkFlow,
    end_headers_fn: *const fn (*anyopaque) SinkFlow,
    feed_fn: *const fn (*anyopaque, []const u8) FeedOutcome,
    finish_fn: *const fn (*anyopaque) SinkFlow,
    inspect_fn: *const fn (*anyopaque, ResponseInspector) bool,
    /// Invoked only after a byte-pump callback has returned. A reply is a
    /// separate POST; reply_completed authorizes resuming the retained stream.
    control_fn: *const fn (*anyopaque, ResponseControl) ResponseAction,
};

pub const Request = struct {
    method: Method,
    headers: []const Header,
    body: []const u8,
    timeout_ms: u32,
    cancellation: connector.Cancellation,
};

pub const PerformOutcome = union(enum) {
    completed,
    failure: PortFailure,
};

/// Opaque capability for one already-authorized endpoint/header set. Its
/// context owns credentials and HTTP implementation details and must outlive
/// Backend. Request fields and ResponseSink are callback-scoped borrows. The
/// effect must quiesce every sink callback before returning.
pub const AuthorizedEndpoint = struct {
    context: *anyopaque,
    validate_fn: *const fn (*anyopaque) bool,
    perform_fn: *const fn (
        *anyopaque,
        Request,
        *const ResponseSink,
    ) PerformOutcome,
};

pub const Config = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    endpoint: AuthorizedEndpoint,
    max_connections: usize = 16,
    max_response_bytes: usize = (connector.Limits{}).max_response_bytes,
    max_session_token_bytes: usize = 1024,
};

pub const Error = error{InvalidConfig};

pub const Backend = struct {
    config: Config,
    active_connections: std.atomic.Value(usize) = .init(0),

    pub fn init(config: Config) Error!Backend {
        if (config.max_connections == 0 or config.max_response_bytes == 0 or
            config.max_response_bytes > (connector.Limits{}).max_response_bytes or
            config.max_session_token_bytes == 0 or
            config.max_session_token_bytes > max_session_token_bytes or
            !config.endpoint.validate_fn(config.endpoint.context))
            return error.InvalidConfig;
        return .{ .config = config };
    }

    pub fn transport(self: *Backend) connector.Transport {
        return .{
            .context = self,
            .open_fn = open,
            .request_fn = request,
            .notify_fn = notify,
            .close_fn = close,
        };
    }

    pub fn deinit(self: *Backend) error{ConnectionsActive}!void {
        if (self.active_connections.load(.acquire) != 0)
            return error.ConnectionsActive;
        self.* = undefined;
    }

    const Connection = struct {
        backend: *Backend,
        purpose: connector.Purpose,
        era: connector.Era,
        session_token: []u8,
        mutex: std.Io.Mutex = .init,
        poisoned: bool = false,

        fn deinit(self: *Connection) void {
            const backend = self.backend;
            closeSession(self);
            secureFree(backend.config.allocator, self.session_token);
            backend.config.allocator.destroy(self);
            releaseCounter(&backend.active_connections);
        }
    };

    fn open(
        context: *anyopaque,
        purpose: connector.Purpose,
        era: connector.Era,
        timeout_ms: u32,
    ) connector.OpenOutcome {
        const self: *Backend = @ptrCast(@alignCast(context));
        if (timeout_ms == 0 or !incrementBounded(
            &self.active_connections,
            self.config.max_connections,
        )) return .{ .failure = .fatal };
        const connection = self.config.allocator.create(Connection) catch {
            releaseCounter(&self.active_connections);
            return .{ .failure = .fatal };
        };
        connection.* = .{
            .backend = self,
            .purpose = purpose,
            .era = era,
            .session_token = &.{},
        };
        return .{ .connection = connection };
    }

    fn request(
        raw_connection: *anyopaque,
        allocator: std.mem.Allocator,
        bytes: []const u8,
        timeout_ms: u32,
        cancellation: connector.Cancellation,
    ) connector.ExchangeOutcome {
        const connection: *Connection = @ptrCast(@alignCast(raw_connection));
        connection.mutex.lockUncancelable(connection.backend.config.io);
        defer connection.mutex.unlock(connection.backend.config.io);
        if (connection.poisoned or timeout_ms == 0)
            return .{ .failure = .fatal };
        if (cancellation.isCancelled())
            return .{ .failure = .cancelled };
        return performRequest(
            connection,
            allocator,
            bytes,
            timeout_ms,
            cancellation,
        );
    }

    fn notify(
        raw_connection: *anyopaque,
        bytes: []const u8,
        timeout_ms: u32,
        cancellation: connector.Cancellation,
    ) ?connector.Failure {
        const connection: *Connection = @ptrCast(@alignCast(raw_connection));
        connection.mutex.lockUncancelable(connection.backend.config.io);
        defer connection.mutex.unlock(connection.backend.config.io);
        if (connection.poisoned or timeout_ms == 0) return .fatal;
        if (cancellation.isCancelled()) return .cancelled;
        return performNotification(
            connection,
            bytes,
            timeout_ms,
            cancellation,
        );
    }

    fn close(raw_connection: *anyopaque) void {
        const connection: *Connection = @ptrCast(@alignCast(raw_connection));
        connection.mutex.lockUncancelable(connection.backend.config.io);
        connection.poisoned = true;
        connection.mutex.unlock(connection.backend.config.io);
        connection.deinit();
    }
};

const ExchangeKind = enum { request, notification, close };

fn performRequest(
    connection: *Backend.Connection,
    allocator: std.mem.Allocator,
    bytes: []const u8,
    timeout_ms: u32,
    cancellation: connector.Cancellation,
) connector.ExchangeOutcome {
    var budget = envelope.Budget.init(connection.backend.config.io, timeout_ms, connection.backend.config.max_response_bytes);
    var collector = ResponseCollector.init(
        allocator,
        .request,
        connection.backend.config.max_response_bytes,
        connection.backend.config.max_session_token_bytes,
    ) catch return endExchange(connection, .fatal);
    defer collector.deinit();
    // A pong accepts only a bounded, empty notification response. It borrows no
    // second full response buffer and lives until the effect has quiesced.
    var pong_collector: ResponseCollector = .{
        .allocator = allocator,
        .kind = .notification,
        .max_session_token_bytes = connection.backend.config.max_session_token_bytes,
        .output = &.{},
    };
    defer pong_collector.deinit();
    if (connection.era != .modern_2026_07_28) collector.pong_collector = &pong_collector;
    collector.request_bytes = bytes;
    collector.budget = &budget;
    const port = performEffect(
        connection,
        bytes,
        budget.remainingMs() orelse return endExchange(connection, .timeout),
        cancellation,
        &collector,
    );
    if (collector.session_expired) connection.poisoned = true;
    switch (port) {
        .failure => |failure| return endExchange(connection, failure),
        .completed => {},
    }
    if (collector.failure) |failure|
        return endExchange(connection, failure);
    if (cancellation.isCancelled()) return endExchange(connection, .cancelled);
    if (budget.remainingMs() == null) return endExchange(connection, .timeout);
    // The effect reported success without delivering a whole response, or the
    // response changed the session.
    if (!collector.complete or
        (!collector.error_status and
            !acceptSessionToken(connection, collector.sessionToken())))
        return endExchange(connection, .fatal);
    if (!collector.error_status and collector.output_len != 0 and !collector.response_matched) {
        const expected = envelope.requestId(bytes) catch return endExchange(connection, .fatal);
        const message = envelope.classify(collector.output[0..collector.output_len], expected) catch return endExchange(connection, .fatal);
        if (message != .response) return endExchange(connection, .fatal);
    }
    if (cancellation.isCancelled()) return endExchange(connection, .cancelled);
    if (budget.remainingMs() == null) return endExchange(connection, .timeout);
    const body = if (collector.output_len == 0)
        @constCast(&[_]u8{})
    else
        allocator.dupe(
            u8,
            collector.output[0..collector.output_len],
        ) catch return endExchange(connection, .fatal);
    return .{ .response = .{
        .http_status = collector.status,
        .body = body,
    } };
}

fn performNotification(
    connection: *Backend.Connection,
    bytes: []const u8,
    timeout_ms: u32,
    cancellation: connector.Cancellation,
) ?connector.Failure {
    var collector = ResponseCollector.init(
        connection.backend.config.allocator,
        .notification,
        connection.backend.config.max_response_bytes,
        connection.backend.config.max_session_token_bytes,
    ) catch return endNotification(connection, .fatal);
    defer collector.deinit();
    const port = performEffect(
        connection,
        bytes,
        timeout_ms,
        cancellation,
        &collector,
    );
    if (collector.session_expired) connection.poisoned = true;
    switch (port) {
        .failure => |failure| return endNotification(connection, failure),
        .completed => {},
    }
    if (collector.failure) |failure|
        return endNotification(connection, failure);
    if (!collector.complete or
        !acceptSessionToken(connection, collector.sessionToken()))
        return endNotification(connection, .fatal);
    return null;
}

fn closeSession(connection: *Backend.Connection) void {
    if (connection.session_token.len == 0) return;
    var collector = ResponseCollector.init(
        connection.backend.config.allocator,
        .close,
        connection.backend.config.max_response_bytes,
        connection.backend.config.max_session_token_bytes,
    ) catch return;
    defer collector.deinit();
    _ = performEffect(connection, "", 1000, .{}, &collector);
}

fn performEffect(
    connection: *Backend.Connection,
    body: []const u8,
    timeout_ms: u32,
    cancellation: connector.Cancellation,
    collector: *ResponseCollector,
) PerformOutcome {
    var headers: [6]Header = undefined;
    var method_buf: [envelope.max_method_bytes]u8 = undefined;
    var name_buf: [envelope.max_name_bytes]u8 = undefined;
    var encoded_buf: [11 + std.base64.standard.Encoder.calcSize(envelope.max_name_bytes)]u8 = undefined;
    var count: usize = 0;
    headers[count] = .{
        .name = HeaderName.accept,
        .value = "application/json, text/event-stream",
    };
    count += 1;
    headers[count] = .{
        .name = HeaderName.protocol_version,
        .value = protocolVersion(connection.era),
    };
    count += 1;
    if (collector.kind != .close) {
        headers[count] = .{ .name = HeaderName.content_type, .value = "application/json" };
        count += 1;
    }
    if (collector.kind != .close and connection.era == .modern_2026_07_28) {
        const metadata = envelope.requestMetadata(body, &method_buf, &name_buf) catch return .{ .failure = .fatal };
        // The sentinel encoding is defined for Mcp-Name; Mcp-Method must match literally.
        if (!plainHeaderValue(metadata.method)) return .{ .failure = .fatal };
        headers[count] = .{ .name = HeaderName.method, .value = metadata.method };
        count += 1;
        if (metadata.name) |name| {
            headers[count] = .{ .name = HeaderName.name, .value = encodeHeaderValue(name, &encoded_buf) catch return .{ .failure = .fatal } };
            count += 1;
        }
    }
    if (connection.session_token.len != 0) {
        headers[count] = .{
            .name = HeaderName.session_id,
            .value = connection.session_token,
        };
        count += 1;
    }
    const sink = collector.sink();
    collector.request_headers = headers[0..count];
    collector.request_session = connection.session_token;
    collector.carries_classic_session = connection.session_token.len != 0 and
        connection.era != .modern_2026_07_28;
    const endpoint = connection.backend.config.endpoint;
    return endpoint.perform_fn(endpoint.context, .{
        .method = if (collector.kind == .close) .delete else .post,
        .headers = headers[0..count],
        .body = body,
        .timeout_ms = timeout_ms,
        .cancellation = cancellation,
    }, &sink);
}

fn plainHeaderValue(value: []const u8) bool {
    if (value.len != 0 and (value[0] == ' ' or value[value.len - 1] == ' ')) return false;
    for (value) |byte| if (byte < 0x20 or byte > 0x7e) return false;
    return true;
}

fn encodeHeaderValue(value: []const u8, buffer: []u8) error{NoSpaceLeft}![]const u8 {
    const sentinel = std.mem.startsWith(u8, value, "=?base64?") and std.mem.endsWith(u8, value, "?=");
    if (plainHeaderValue(value) and !sentinel) return value;
    return std.fmt.bufPrint(buffer, "=?base64?{b64}?=", .{value});
}

const ResponseMediaType = enum { json, event_stream };

fn responseMediaType(value: []const u8) ?ResponseMediaType {
    const separator = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    const essence = std.mem.trim(u8, value[0..separator], " \t");
    if (std.ascii.eqlIgnoreCase(essence, "application/json")) return .json;
    if (std.ascii.eqlIgnoreCase(essence, "text/event-stream")) return .event_stream;
    return null;
}

const ResponseCollector = struct {
    allocator: std.mem.Allocator,
    kind: ExchangeKind,
    max_session_token_bytes: usize,
    output: []u8,
    output_len: usize = 0,
    media_type: ?ResponseMediaType = null,
    content_type_count: usize = 0,
    session_token: ?[]u8 = null,
    session_token_count: usize = 0,
    sse: ?SseMessages = null,
    /// Room for the one event type MCP accepts. A longer type does not fit and
    /// reads as null, so it cannot be message.
    sse_event_type: ["message".len]u8 = undefined,
    failure: ?PortFailure = null,
    /// The request carried a Classic `MCP-Session-Id`. Only then is a 404 the
    /// server saying it no longer knows the session, after which the client
    /// must initialize a new one (2025-11-25 Session Management). 2026-07-28
    /// has no sessions and answers an unknown method with 404.
    carries_classic_session: bool = false,
    session_expired: bool = false,
    complete: bool = false,
    status: u16 = 0,
    error_status: bool = false,
    request_bytes: ?[]const u8 = null,
    expected_id: ?envelope.Id = null,
    budget: ?*envelope.Budget = null,
    response_matched: bool = false,
    continuation: union(enum) { idle, ping: envelope.Id, replying } = .idle,
    pong_collector: ?*ResponseCollector = null,
    request_headers: []const Header = &.{},
    request_session: []const u8 = &.{},
    pong_headers: [4]Header = undefined,

    fn init(
        allocator: std.mem.Allocator,
        kind: ExchangeKind,
        max_response_bytes: usize,
        max_session_token_bytes_value: usize,
    ) std.mem.Allocator.Error!ResponseCollector {
        return .{
            .allocator = allocator,
            .kind = kind,
            .max_session_token_bytes = max_session_token_bytes_value,
            .output = try allocator.alloc(u8, max_response_bytes),
        };
    }

    fn deinit(self: *ResponseCollector) void {
        if (self.session_token) |token| secureFree(self.allocator, token);
        secureFree(self.allocator, self.output);
        self.* = undefined;
    }

    fn sessionToken(self: *const ResponseCollector) []const u8 {
        return self.session_token orelse &.{};
    }

    fn sink(self: *ResponseCollector) ResponseSink {
        return .{
            .context = self,
            .begin_fn = begin,
            .header_fn = header,
            .end_headers_fn = endHeaders,
            .feed_fn = feed,
            .finish_fn = finish,
            .inspect_fn = inspect,
            .control_fn = control,
        };
    }

    fn begin(raw: *anyopaque, status: u16) SinkFlow {
        const self: *ResponseCollector = @ptrCast(@alignCast(raw));
        self.status = status;
        self.session_expired = status == 404 and self.carries_classic_session;
        switch (self.kind) {
            .request => self.error_status = status < 200 or status >= 300,
            .close => if (status < 200 or status >= 300)
                return self.fail(.server),
            .notification => if (status != 202)
                return self.fail(.server),
        }
        return .continue_reading;
    }

    fn header(
        raw: *anyopaque,
        name: []const u8,
        value: []const u8,
    ) SinkFlow {
        const self: *ResponseCollector = @ptrCast(@alignCast(raw));
        if (self.failure != null or self.complete) return .stop;
        if (std.ascii.eqlIgnoreCase(name, HeaderName.content_type)) {
            if (self.kind != .request or self.error_status) return .continue_reading;
            self.content_type_count += 1;
            if (self.content_type_count != 1)
                return self.fail(.fatal);
            self.media_type = responseMediaType(value) orelse
                return self.fail(.fatal);
            return .continue_reading;
        }
        if (std.ascii.eqlIgnoreCase(name, HeaderName.session_id)) {
            if (self.kind == .close or self.error_status)
                return .continue_reading;
            self.session_token_count += 1;
            if (self.session_token_count != 1 or value.len == 0 or
                value.len > self.max_session_token_bytes or
                !visibleAscii(value)) return self.fail(.fatal);
            self.session_token = self.allocator.dupe(u8, value) catch
                return self.fail(.fatal);
        }
        return .continue_reading;
    }

    fn endHeaders(raw: *anyopaque) SinkFlow {
        const self: *ResponseCollector = @ptrCast(@alignCast(raw));
        if (self.failure != null or self.complete) return .stop;
        if (self.kind != .request or self.error_status) return .continue_reading;
        const media_type = self.media_type orelse return .continue_reading;
        if (media_type == .event_stream) {
            if (self.request_bytes) |request_bytes|
                self.expected_id = envelope.requestId(request_bytes) catch return self.fail(.fatal);
            const max_wire_bytes = std.math.add(
                usize,
                self.output.len,
                max_sse_framing_bytes,
            ) catch return self.fail(.fatal);
            self.sse = SseMessages.init(self.output, &self.sse_event_type, max_wire_bytes);
        }
        return .continue_reading;
    }

    fn feed(raw: *anyopaque, bytes: []const u8) FeedOutcome {
        const self: *ResponseCollector = @ptrCast(@alignCast(raw));
        if (self.failure != null or self.complete or self.continuation != .idle)
            return .{ .consumed = 0, .flow = .stop };
        switch (self.kind) {
            .notification => {
                if (bytes.len == 0)
                    return .{ .consumed = 0, .flow = .continue_reading };
                _ = self.fail(.fatal);
                return .{ .consumed = bytes.len, .flow = .stop };
            },
            .close => {
                const remaining = self.output.len - self.output_len;
                if (bytes.len > remaining) {
                    self.output_len = self.output.len;
                    _ = self.fail(.fatal);
                    return .{ .consumed = remaining, .flow = .stop };
                }
                self.output_len += bytes.len;
                return .{ .consumed = bytes.len, .flow = .continue_reading };
            },
            .request => {},
        }
        if (self.error_status) {
            const remaining = self.output.len - self.output_len;
            if (bytes.len > remaining) {
                if (remaining != 0)
                    @memcpy(self.output[self.output_len..], bytes[0..remaining]);
                self.output_len = self.output.len;
                _ = self.failBeyondBound();
                return .{ .consumed = remaining, .flow = .stop };
            }
            @memcpy(self.output[self.output_len..][0..bytes.len], bytes);
            self.output_len += bytes.len;
            return .{ .consumed = bytes.len, .flow = .continue_reading };
        }
        switch (self.media_type orelse {
            _ = self.fail(.fatal);
            return .{ .consumed = 0, .flow = .stop };
        }) {
            .json => {
                const remaining = self.output.len - self.output_len;
                if (bytes.len > remaining) {
                    if (remaining != 0)
                        @memcpy(self.output[self.output_len..], bytes[0..remaining]);
                    self.output_len = self.output.len;
                    _ = self.failBeyondBound();
                    return .{ .consumed = remaining, .flow = .stop };
                }
                @memcpy(self.output[self.output_len..][0..bytes.len], bytes);
                self.output_len += bytes.len;
                return .{ .consumed = bytes.len, .flow = .continue_reading };
            },
            .event_stream => {
                const messages = &(self.sse orelse {
                    _ = self.fail(.fatal);
                    return .{ .consumed = 0, .flow = .stop };
                });
                for (bytes, 0..) |byte, index| {
                    const delivered = messages.feedByte(byte) catch {
                        _ = self.failBeyondBound();
                        return .{ .consumed = index + 1, .flow = .stop };
                    };
                    if (delivered) |data| {
                        self.output_len = data.len;
                        if (self.expected_id) |expected| {
                            const message = envelope.classify(self.output[0..self.output_len], expected) catch {
                                _ = self.fail(.fatal);
                                return .{ .consumed = index + 1, .flow = .stop };
                            };
                            switch (message) {
                                .response => self.response_matched = true,
                                .notification => {
                                    const budget = self.budget.?;
                                    if (budget.remainingMs() == null) {
                                        _ = self.fail(.timeout);
                                        return .{ .consumed = index + 1, .flow = .stop };
                                    }
                                    if (!budget.discard(self.output_len)) {
                                        _ = self.failBeyondBound();
                                        return .{ .consumed = index + 1, .flow = .stop };
                                    }
                                    self.output_len = 0;
                                    continue;
                                },
                                .ping => |id| {
                                    if (self.pong_collector == null) {
                                        _ = self.fail(.fatal);
                                        return .{ .consumed = index + 1, .flow = .stop };
                                    }
                                    const budget = self.budget.?;
                                    if (budget.remainingMs() == null) {
                                        _ = self.fail(.timeout);
                                        return .{ .consumed = index + 1, .flow = .stop };
                                    }
                                    if (!budget.discard(self.output_len)) {
                                        _ = self.failBeyondBound();
                                        return .{ .consumed = index + 1, .flow = .stop };
                                    }
                                    self.continuation = .{ .ping = id };
                                    return .{ .consumed = index + 1, .flow = .stop };
                                },
                            }
                        }
                        self.complete = true;
                        return .{ .consumed = index + 1, .flow = .stop };
                    }
                }
                return .{ .consumed = bytes.len, .flow = .continue_reading };
            },
        }
    }

    fn finish(raw: *anyopaque) SinkFlow {
        const self: *ResponseCollector = @ptrCast(@alignCast(raw));
        if (self.failure != null or self.complete) return .stop;
        switch (self.kind) {
            .request => if (!self.error_status) {
                if (self.media_type) |media_type| switch (media_type) {
                    .json => {},
                    // The stream ended before the response. A 2025-11-25
                    // server may close it after an event ID and expect the
                    // client to resume, which MCP here does not do: the
                    // request reached the server and its answer is lost, but
                    // the session holds.
                    .event_stream => if ((self.sse orelse
                        return self.fail(.fatal)).wire_bytes != 0)
                        return self.fail(.indeterminate),
                } else if (self.output_len != 0) return self.fail(.fatal);
            },
            .notification, .close => {},
        }
        self.complete = true;
        return .stop;
    }

    fn inspect(raw: *anyopaque, inspector: ResponseInspector) bool {
        const self: *ResponseCollector = @ptrCast(@alignCast(raw));
        // Existing failures and incomplete messages are never delivered by
        // performRequest. Preserve their original transport classification.
        if (self.failure != null or (!self.complete and self.continuation == .idle) or self.kind != .request) return true;
        if (inspector.check_fn(inspector.context, self.output[0..self.output_len])) return true;
        _ = self.fail(.fatal);
        return false;
    }

    fn control(raw: *anyopaque, event: ResponseControl) ResponseAction {
        const self: *ResponseCollector = @ptrCast(@alignCast(raw));
        if (self.failure != null or self.complete) return .stop;
        if (self.budget) |budget| if (budget.remainingMs() == null) {
            _ = self.fail(.timeout);
            return .stop;
        };
        const pong = self.pong_collector orelse return .stop;
        switch (event) {
            .stopped => {
                if (self.continuation != .ping) return .stop;
                const session = if (self.session_token) |value| value else self.request_session;
                if (self.request_session.len != 0 and !std.mem.eql(u8, self.request_session, session)) {
                    _ = self.fail(.fatal);
                    return .stop;
                }
                var count: usize = 0;
                var saw_session = false;
                for (self.request_headers) |header_value| {
                    if (count == self.pong_headers.len) {
                        _ = self.fail(.fatal);
                        return .stop;
                    }
                    self.pong_headers[count] = header_value;
                    if (std.ascii.eqlIgnoreCase(header_value.name, HeaderName.session_id)) {
                        self.pong_headers[count].value = session;
                        saw_session = true;
                    }
                    count += 1;
                }
                if (!saw_session and session.len != 0) {
                    if (count == self.pong_headers.len) {
                        _ = self.fail(.fatal);
                        return .stop;
                    }
                    self.pong_headers[count] = .{ .name = HeaderName.session_id, .value = session };
                    count += 1;
                }
                // Keep one owned buffer. Move the raw id before replacing the
                // ping envelope, including when id precedes jsonrpc/method.
                const id = self.continuation.ping.raw;
                const prefix = "{\"jsonrpc\":\"2.0\",\"id\":";
                const suffix = ",\"result\":{}}";
                const length = std.math.add(usize, id.len, prefix.len + suffix.len) catch {
                    _ = self.fail(.fatal);
                    return .stop;
                };
                if (length > self.output.len) {
                    _ = self.failBeyondBound();
                    return .stop;
                }
                const destination = self.output[prefix.len..][0..id.len];
                if (@intFromPtr(destination.ptr) > @intFromPtr(id.ptr)) std.mem.copyBackwards(u8, destination, id) else std.mem.copyForwards(u8, destination, id);
                @memcpy(self.output[0..prefix.len], prefix);
                @memcpy(self.output[prefix.len + id.len ..][0..suffix.len], suffix);
                self.output_len = length;
                self.continuation = .replying;
                pong.carries_classic_session = session.len != 0;
                return .{ .post = .{ .headers = self.pong_headers[0..count], .body = self.output[0..length], .response_sink = pong.sink() } };
            },
            .reply_completed => {
                const session = if (self.session_token) |value| value else self.request_session;
                if (pong.session_expired) self.session_expired = true;
                if (self.continuation != .replying or pong.failure != null or !pong.complete or
                    (pong.sessionToken().len != 0 and !std.mem.eql(u8, pong.sessionToken(), session)))
                {
                    _ = self.fail(pong.failure orelse .fatal);
                    return .stop;
                }
                if (pong.session_token) |token| secureFree(pong.allocator, token);
                pong.* = .{ .allocator = pong.allocator, .kind = .notification, .max_session_token_bytes = pong.max_session_token_bytes, .output = &.{} };
                self.output_len = 0;
                self.continuation = .idle;
                return .continue_reading;
            },
        }
    }

    fn fail(self: *ResponseCollector, failure: PortFailure) SinkFlow {
        if (self.failure == null) self.failure = failure;
        return .stop;
    }

    /// The response does not fit this request's bounds. A success already
    /// reached the server and its answer is lost; an error status keeps the
    /// class AgentCore gives the complete response. The overflow itself
    /// leaves the session as it was.
    fn failBeyondBound(self: *ResponseCollector) SinkFlow {
        if (!self.error_status) return self.fail(.indeterminate);
        return self.fail(if (self.status == 401 or self.status == 403) .auth else .server);
    }
};

/// MCP's reading of one event-stream response. The Foundation codec frames
/// events by the standard; MCP bounds the bytes of the whole response, fails
/// the exchange on an overflow, and delivers only `message` events with a
/// data line that carried a value. Other events, such as a server's empty
/// priming event, are dropped. A response that ends before its message is
/// rejected by `ResponseCollector.finish`.
const SseMessages = struct {
    decoder: sse.Decoder,
    max_wire_bytes: usize,
    wire_bytes: usize = 0,

    fn init(output: []u8, event_type: []u8, max_wire_bytes: usize) SseMessages {
        return .{
            .decoder = sse.Decoder.init(.{ .data = output, .event_type = event_type }),
            .max_wire_bytes = max_wire_bytes,
        };
    }

    /// The data of the message that ends at this byte, at the start of the
    /// output and valid until the next byte.
    fn feedByte(self: *SseMessages, byte: u8) error{InvalidResponse}!?[]const u8 {
        if (self.wire_bytes == self.max_wire_bytes) return error.InvalidResponse;
        self.wire_bytes += 1;
        return switch (self.decoder.feed(byte)) {
            // MCP does not resume streams, so it ignores the last event ID
            // and the reconnection time.
            .pending, .last_event_id, .retry => null,
            .event => |event| if (isMessage(event.event_type) and hasValue(event.data))
                event.data
            else
                null,
            .overflow => error.InvalidResponse,
            // MCP never calls skipEvent.
            .skipped => unreachable,
        };
    }

    /// The standard types an event `message` when it sets no type or an empty
    /// one, so this is the set MCP accepted before the Foundation codec: no
    /// `event` field, an empty one, or exactly `message`.
    fn isMessage(event_type: ?[]const u8) bool {
        const value = event_type orelse return false;
        return std.mem.eql(u8, value, "message");
    }

    /// SSE lines end at CR or LF, so no value holds an LF, and the data is the
    /// values of the data lines joined by LF. A byte other than LF in the data
    /// is therefore exactly a data line with a value, the condition MCP's
    /// decoder before the Foundation codec required (`saw_data_bytes`).
    fn hasValue(data: []const u8) bool {
        return std.mem.indexOfNone(u8, data, "\n") != null;
    }
};

fn protocolVersion(era: connector.Era) []const u8 {
    return switch (era) {
        .modern_2026_07_28 => "2026-07-28",
        .compat_2025_11_25 => "2025-11-25",
        .compat_2025_06_18 => "2025-06-18",
    };
}

fn acceptSessionToken(
    connection: *Backend.Connection,
    token: []const u8,
) bool {
    if (token.len == 0) return true;
    if (token.len > connection.backend.config.max_session_token_bytes or
        !visibleAscii(token)) return false;
    if (connection.session_token.len != 0)
        return std.mem.eql(u8, connection.session_token, token);
    connection.session_token = connection.backend.config.allocator.dupe(
        u8,
        token,
    ) catch return false;
    return true;
}

/// A failed exchange. A `fatal` one retires the connection, as AgentCore
/// retires its client on that outcome too. Every other failure ends this
/// exchange alone and the next one is sent as usual, unless the server said
/// the session expired.
fn endExchange(
    connection: *Backend.Connection,
    failure: PortFailure,
) connector.ExchangeOutcome {
    if (failure == .fatal) connection.poisoned = true;
    return .{ .failure = mapFailure(failure) };
}

fn endNotification(
    connection: *Backend.Connection,
    failure: PortFailure,
) connector.Failure {
    if (failure == .fatal) connection.poisoned = true;
    return mapFailure(failure);
}

fn mapFailure(failure: PortFailure) connector.Failure {
    return switch (failure) {
        .timeout => .timeout,
        .network => .network,
        .auth => .auth,
        .server => .server,
        .cancelled => .cancelled,
        .indeterminate => .indeterminate,
        .fatal => .fatal,
    };
}

fn visibleAscii(bytes: []const u8) bool {
    for (bytes) |byte| if (byte < 0x21 or byte > 0x7e) return false;
    return true;
}

const max_session_token_bytes: usize = 16 * 1024;
const max_sse_framing_bytes: usize = 64 * 1024;

fn secureFree(allocator: std.mem.Allocator, bytes: []u8) void {
    if (bytes.len == 0) return;
    std.crypto.secureZero(u8, bytes);
    allocator.free(bytes);
}

fn incrementBounded(counter: *std.atomic.Value(usize), limit: usize) bool {
    var current = counter.load(.acquire);
    while (current < limit) {
        if (counter.cmpxchgWeak(
            current,
            current + 1,
            .acq_rel,
            .acquire,
        )) |observed| {
            current = observed;
        } else return true;
    }
    return false;
}

fn releaseCounter(counter: *std.atomic.Value(usize)) void {
    const previous = counter.fetchSub(1, .acq_rel);
    if (previous == 0) @panic("MCP HTTP connection reference underflow");
}

test "HTTP protocol versions remain Agent transport facts" {
    try std.testing.expectEqualStrings("2026-07-28", protocolVersion(.modern_2026_07_28));
    try std.testing.expectEqualStrings("2025-11-25", protocolVersion(.compat_2025_11_25));
    try std.testing.expectEqualStrings("2025-06-18", protocolVersion(.compat_2025_06_18));
}

test "HTTP protocol reserves only Agent-owned request headers" {
    try std.testing.expect(!protocol.isReservedRequestHeader("Mcp-Parameter"));
    inline for (.{
        "accept",
        "CONTENT-TYPE",
        "mcp-protocol-version",
        "MCP-SESSION-ID",
        "mCP-method",
        "Mcp-NAME",
        "mcP-ParaM-Region",
    }) |name| try std.testing.expect(protocol.isReservedRequestHeader(name));
    try std.testing.expect(!protocol.isReservedRequestHeader("Accept-Encoding"));
    try std.testing.expect(!protocol.isReservedRequestHeader("Host"));
}

test "HTTP header values use canonical UTF-8 Base64 only when required" {
    const cases = [_]struct { raw: []const u8, wire: []const u8 }{
        .{ .raw = "echo tool", .wire = "echo tool" },
        .{ .raw = "x=?base64?a?=", .wire = "x=?base64?a?=" },
        .{ .raw = "=?BASE64?x?=", .wire = "=?BASE64?x?=" },
        .{ .raw = "雪", .wire = "=?base64?6Zuq?=" },
        .{ .raw = "a\tb", .wire = "=?base64?YQli?=" },
        .{ .raw = "a\r\nb", .wire = "=?base64?YQ0KYg==?=" },
        .{ .raw = "\x7f", .wire = "=?base64?fw==?=" },
        .{ .raw = " a", .wire = "=?base64?IGE=?=" },
        .{ .raw = "a ", .wire = "=?base64?YSA=?=" },
        .{ .raw = "=?base64?literal?=", .wire = "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?=" },
    };
    var buffer: [64]u8 = undefined;
    for (cases) |case| try std.testing.expectEqualStrings(case.wire, try encodeHeaderValue(case.raw, &buffer));
    try std.testing.expectError(error.NoSpaceLeft, encodeHeaderValue("雪", buffer[0..1]));
}

test "HTTP classifies JSON and event-stream response media types" {
    try std.testing.expectEqual(
        ResponseMediaType.json,
        responseMediaType(" Application/JSON ; charset=utf-8").?,
    );
    try std.testing.expectEqual(
        ResponseMediaType.event_stream,
        responseMediaType("text/event-stream; charset=utf-8").?,
    );
    try std.testing.expectEqual(
        @as(?ResponseMediaType, null),
        responseMediaType("text/plain"),
    );
}

fn expectSseMessage(
    input: []const u8,
    expected: []const u8,
    expect_early_stop: bool,
) !void {
    var collector = try ResponseCollector.init(
        std.testing.allocator,
        .request,
        128,
        1024,
    );
    defer collector.deinit();
    const sink = collector.sink();
    try std.testing.expectEqual(SinkFlow.continue_reading, sink.begin_fn(sink.context, 200));
    try std.testing.expectEqual(
        SinkFlow.continue_reading,
        sink.header_fn(sink.context, "Content-Type", "text/event-stream"),
    );
    try std.testing.expectEqual(
        SinkFlow.continue_reading,
        sink.end_headers_fn(sink.context),
    );
    const fed = sink.feed_fn(sink.context, input);
    try std.testing.expectEqual(SinkFlow.stop, fed.flow);
    if (expect_early_stop)
        try std.testing.expect(fed.consumed < input.len)
    else
        try std.testing.expectEqual(input.len, fed.consumed);
    try std.testing.expectEqual(@as(?PortFailure, null), collector.failure);
    try std.testing.expect(collector.complete);
    try std.testing.expectEqualStrings(expected, collector.output[0..collector.output_len]);
}

test "HTTP normalizes one bounded SSE message without waiting for EOF" {
    try expectSseMessage(
        "\xef\xbb\xbf: heartbeat\r\n" ++
            "event: ping\r\n" ++
            "data: ignored\r\n\r\n" ++
            "event: message\r\n" ++
            "data: {\"jsonrpc\":\"2.0\",\r\n" ++
            "data: \"id\":1}\r\n\r\n" ++
            "data: trailing-must-not-be-read\r\n\r\n",
        "{\"jsonrpc\":\"2.0\",\n\"id\":1}",
        true,
    );
}

test "HTTP skips empty SSE events before one bounded message" {
    try expectSseMessage(
        "id: empty-event\n" ++
            "data:\n\n" ++
            "event: message\n" ++
            "id: response-event\n" ++
            "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
        false,
    );
}

test "HTTP skips SSE events containing only empty data lines" {
    try expectSseMessage(
        "data:\n" ++
            "data:\n\n" ++
            "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
        false,
    );
}

test "HTTP rejects an SSE payload beyond the response bound" {
    var collector = try ResponseCollector.init(
        std.testing.allocator,
        .request,
        4,
        1024,
    );
    defer collector.deinit();
    const sink = collector.sink();
    _ = sink.begin_fn(sink.context, 200);
    _ = sink.header_fn(sink.context, "Content-Type", "text/event-stream");
    _ = sink.end_headers_fn(sink.context);
    const fed = sink.feed_fn(sink.context, "data: 12345\n\n");
    try std.testing.expectEqual(SinkFlow.stop, fed.flow);
    // The request reached the server; only its answer is lost.
    try std.testing.expectEqual(@as(?PortFailure, .indeterminate), collector.failure);
    // It stops at the fifth data byte, the first that does not fit.
    try std.testing.expectEqual(@as(usize, 11), fed.consumed);
}

test "HTTP bounds ignored SSE framing bytes" {
    var collector = try ResponseCollector.init(
        std.testing.allocator,
        .request,
        4,
        1024,
    );
    defer collector.deinit();
    const sink = collector.sink();
    _ = sink.begin_fn(sink.context, 200);
    _ = sink.header_fn(sink.context, "Content-Type", "text/event-stream");
    _ = sink.end_headers_fn(sink.context);
    const input = try std.testing.allocator.alloc(
        u8,
        collector.output.len + max_sse_framing_bytes + 1,
    );
    defer std.testing.allocator.free(input);
    @memset(input, 'x');
    input[0] = ':';
    const fed = sink.feed_fn(sink.context, input);
    try std.testing.expectEqual(SinkFlow.stop, fed.flow);
    try std.testing.expectEqual(@as(?PortFailure, .indeterminate), collector.failure);
    // The last byte is the first past the budget.
    try std.testing.expectEqual(input.len, fed.consumed);
}

test "HTTP reads part of an SSE byte order mark as ordinary bytes" {
    // The standard drops only a whole mark, so part of one is content; MCP's
    // decoder before the Foundation codec rejected it at once. Here the bytes
    // open the first line's field name, `data` becomes an unknown field and
    // the event has no data: the stream reads on, and a response that ends
    // without a message fails as indeterminate when it finishes.
    var collector = try ResponseCollector.init(
        std.testing.allocator,
        .request,
        128,
        1024,
    );
    defer collector.deinit();
    const sink = collector.sink();
    _ = sink.begin_fn(sink.context, 200);
    _ = sink.header_fn(sink.context, "Content-Type", "text/event-stream");
    _ = sink.end_headers_fn(sink.context);
    const input = "\xef\xbbdata: {}\n\n";
    const fed = sink.feed_fn(sink.context, input);
    try std.testing.expectEqual(SinkFlow.continue_reading, fed.flow);
    try std.testing.expectEqual(input.len, fed.consumed);
    try std.testing.expectEqual(@as(?PortFailure, null), collector.failure);
    try std.testing.expect(!collector.complete);
    try std.testing.expectEqual(SinkFlow.stop, sink.finish_fn(sink.context));
    try std.testing.expectEqual(@as(?PortFailure, .indeterminate), collector.failure);

    // After a line of its own, the next message is delivered.
    try expectSseMessage(
        "\xef\xbb\n" ++
            "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
        false,
    );
}

test "HTTP ends SSE lines at a lone CR" {
    try expectSseMessage(
        "event: ping\rdata: ignored\r\r" ++
            "data: {\"jsonrpc\":\"2.0\",\r" ++
            "data: \"id\":1}\r\r",
        "{\"jsonrpc\":\"2.0\",\n\"id\":1}",
        false,
    );
}

test "HTTP ignores SSE field names longer than 16 bytes" {
    try expectSseMessage(
        "dataXXXXXXXXXXXXX: lost\n" ++
            "eventXXXXXXXXXXXX: lost\n" ++
            "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
        false,
    );
}

test "HTTP reads an SSE data line without a colon as an empty data line" {
    try expectSseMessage(
        "data\n" ++
            "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n",
        "\n{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
        false,
    );
}

test "HTTP delivers only unnamed SSE events and events named message" {
    // Only no name or exactly message counts. A longer name never does,
    // whether it extends message (messagex, 17 bytes from message) or not (16
    // bytes, or after message, where the last event line wins); nor does a
    // shorter one (messag).
    try expectSseMessage(
        "event: messagex\ndata: ignored\n\n" ++
            "event: messag\ndata: ignored\n\n" ++
            "event: messageXXXXXXXXXX\ndata: ignored\n\n" ++
            "event: abcdefghijklmnop\ndata: ignored\n\n" ++
            "event: message\nevent: abcdefghijklmnopq\ndata: ignored\n\n" ++
            "event: other\nevent: message\n" ++
            "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
        false,
    );
}

const list_request =
    \\{"jsonrpc":"2.0","method":"tools/list","id":1,"params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
;
const initialized_notification =
    \\{"jsonrpc":"2.0","method":"notifications/initialized"}
;

const FakeEndpoint = struct {
    valid: bool = true,
    validate_metadata: bool = true,
    failure: ?PortFailure = null,
    status: u16 = 200,
    notification_status: u16 = 202,
    /// Reports completion without finishing the response.
    skip_finish: bool = false,
    content_type: []const u8 = "application/json",
    response_body: ?[]const u8 = null,
    session_token: []const u8 = &.{},
    expected_protocol_version: ?[]const u8 = null,
    expected_session_token: []const u8 = &.{},
    empty_body: bool = false,
    calls: usize = 0,
    saw_notification: bool = false,
    deletes: usize = 0,
    headers_valid: bool = true,
    pongs: usize = 0,
    pong_status: u16 = 202,
    pong_body: ?[]const u8 = null,
    pong_session: ?[]const u8 = null,
    expected_pong: ?[]const u8 = null,
    pong_valid: bool = true,
    pong_delay_ms: u64 = 0,

    fn capability(self: *FakeEndpoint) AuthorizedEndpoint {
        return .{
            .context = self,
            .validate_fn = validate,
            .perform_fn = performEndpoint,
        };
    }

    fn validate(context: *anyopaque) bool {
        const self: *FakeEndpoint = @ptrCast(@alignCast(context));
        return self.valid;
    }

    fn performEndpoint(
        context: *anyopaque,
        request_value: Request,
        sink: *const ResponseSink,
    ) PerformOutcome {
        const self: *FakeEndpoint = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.checkProtocolHeaders(request_value);
        if (!self.headers_valid) {
            if (sink.begin_fn(sink.context, 400) == .stop) return .completed;
            _ = sink.header_fn(sink.context, "Content-Type", "application/json");
            _ = sink.end_headers_fn(sink.context);
            _ = sink.feed_fn(sink.context,
                \\{"jsonrpc":"2.0","id":1,"error":{"code":-32020,"message":"Header mismatch"}}
            );
            _ = sink.finish_fn(sink.context);
            return .completed;
        }
        if (self.failure) |failure| return .{ .failure = failure };
        if (request_value.method == .delete) {
            self.deletes += 1;
            if (sink.begin_fn(sink.context, 200) == .stop) return .completed;
            if (sink.end_headers_fn(sink.context) == .stop) return .completed;
            _ = sink.finish_fn(sink.context);
            return .completed;
        }
        const notification = std.mem.eql(u8, request_value.body, initialized_notification);
        self.saw_notification = notification;
        if (sink.begin_fn(
            sink.context,
            if (notification) self.notification_status else self.status,
        ) == .stop) return .completed;
        if (!notification and sink.header_fn(
            sink.context,
            "Content-Type",
            self.content_type,
        ) == .stop) return .completed;
        if (self.session_token.len != 0 and sink.header_fn(
            sink.context,
            "Mcp-Session-Id",
            self.session_token,
        ) == .stop) return .completed;
        if (sink.end_headers_fn(sink.context) == .stop) return .completed;
        if (!notification and !self.empty_body) {
            const body = self.response_body orelse if (self.status >= 200 and self.status < 300)
                "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}"
            else
                request_value.body;
            var offset: usize = 0;
            while (offset < body.len) {
                if (request_value.cancellation.isCancelled()) return .{ .failure = .cancelled };
                const fed = sink.feed_fn(sink.context, body[offset..]);
                if (fed.consumed > body.len - offset or (fed.consumed == 0 and fed.flow == .continue_reading)) return .{ .failure = .fatal };
                offset += fed.consumed;
                if (fed.flow == .stop) switch (sink.control_fn(sink.context, .stopped)) {
                    .stop => return .completed,
                    .continue_reading => return .{ .failure = .fatal },
                    .post => |post| {
                        self.pongs += 1;
                        if (self.expected_pong) |expected| self.pong_valid = self.pong_valid and std.mem.eql(u8, expected, post.body);
                        const session = if (self.session_token.len != 0) self.session_token else headerValue(request_value.headers, HeaderName.session_id) orelse "";
                        self.pong_valid = self.pong_valid and
                            headerValue(post.headers, "Mcp-Method") == null and headerValue(post.headers, "Mcp-Name") == null and
                            std.mem.eql(u8, headerValue(post.headers, HeaderName.session_id) orelse "", session) and
                            std.mem.eql(u8, headerValue(post.headers, HeaderName.protocol_version) orelse "", headerValue(request_value.headers, HeaderName.protocol_version) orelse "") and
                            std.mem.eql(u8, headerValue(post.headers, HeaderName.content_type) orelse "", "application/json");
                        if (self.pong_delay_ms != 0) std.Io.sleep(std.testing.io, .fromMilliseconds(@intCast(self.pong_delay_ms)), .awake) catch return .{ .failure = .cancelled };
                        const reply = post.response_sink;
                        if (reply.begin_fn(reply.context, self.pong_status) == .continue_reading) {
                            if (self.pong_session) |value| _ = reply.header_fn(reply.context, HeaderName.session_id, value);
                            if (reply.end_headers_fn(reply.context) == .continue_reading) {
                                if (self.pong_body) |value| _ = reply.feed_fn(reply.context, value);
                                _ = reply.finish_fn(reply.context);
                            }
                        }
                        switch (sink.control_fn(sink.context, .reply_completed)) {
                            .continue_reading => continue,
                            .stop => return .completed,
                            .post => return .{ .failure = .fatal },
                        }
                    },
                };
            }
        }
        if (!self.skip_finish) _ = sink.finish_fn(sink.context);
        return .completed;
    }

    fn checkProtocolHeaders(self: *FakeEndpoint, request_value: Request) void {
        const headers = request_value.headers;
        const version = headerValue(headers, "MCP-Protocol-Version") orelse "";
        const expected = self.expected_protocol_version orelse "2026-07-28";
        self.headers_valid = self.headers_valid and
            std.mem.eql(u8, version, expected) and
            std.mem.eql(u8, headerValue(headers, "Accept") orelse "", "application/json, text/event-stream") and
            ((request_value.method == .post) == std.mem.eql(u8, headerValue(headers, "Content-Type") orelse "", "application/json"));
        if (self.expected_session_token.len != 0) {
            const session = if (self.calls == 1) "" else self.expected_session_token;
            self.headers_valid = self.headers_valid and std.mem.eql(u8, headerValue(headers, "Mcp-Session-Id") orelse "", session);
        }
        if (request_value.method == .delete or !std.mem.eql(u8, version, "2026-07-28")) {
            self.headers_valid = self.headers_valid and headerValue(headers, "Mcp-Method") == null and headerValue(headers, "Mcp-Name") == null;
            return;
        }
        if (self.validate_metadata) self.headers_valid = self.headers_valid and validMetadata(headers, request_value.body);
    }

    fn validMetadata(headers: []const Header, body: []const u8) bool {
        const Message = struct {
            method: []const u8,
            id: ?u64 = null,
            params: struct {
                name: ?[]const u8 = null,
                uri: ?[]const u8 = null,
                _meta: struct { @"io.modelcontextprotocol/protocolVersion": ?[]const u8 = null } = .{},
            } = .{},
        };
        const parsed = std.json.parseFromSlice(Message, std.testing.allocator, body, .{ .ignore_unknown_fields = true }) catch return false;
        defer parsed.deinit();
        const msg = parsed.value;
        if (msg.id != null and !std.mem.eql(u8, msg.params._meta.@"io.modelcontextprotocol/protocolVersion" orelse "", "2026-07-28")) return false;
        if (!std.mem.eql(u8, headerValue(headers, "Mcp-Method") orelse return false, msg.method)) return false;
        const wire_name = headerValue(headers, "Mcp-Name");
        const name = if (std.mem.eql(u8, msg.method, "resources/read"))
            msg.params.uri orelse return false
        else if (std.mem.eql(u8, msg.method, "tools/call") or std.mem.eql(u8, msg.method, "prompts/get"))
            msg.params.name orelse return false
        else
            return wire_name == null;
        const wire = wire_name orelse return false;
        const sentinel = std.mem.startsWith(u8, wire, "=?base64?") and std.mem.endsWith(u8, wire, "?=") and wire.len >= 11;
        const printable = for (name) |c| {
            if (c < 0x20 or c > 0x7e) break false;
        } else true;
        const literal_sentinel = std.mem.startsWith(u8, name, "=?base64?") and std.mem.endsWith(u8, name, "?=");
        const needs_encoding = !printable or std.mem.trim(u8, name, " ").len != name.len or literal_sentinel;
        if (sentinel != needs_encoding) return false;
        if (!sentinel) return std.mem.eql(u8, wire, name);
        var decoded: [4096]u8 = undefined;
        const payload = wire[9 .. wire.len - 2];
        const decoder = std.base64.standard.Decoder;
        const len = decoder.calcSizeForSlice(payload) catch return false;
        if (len > decoded.len) return false;
        decoder.decode(decoded[0..len], payload) catch return false;
        return std.mem.eql(u8, decoded[0..len], name);
    }

    fn headerValue(headers: []const Header, name: []const u8) ?[]const u8 {
        var result: ?[]const u8 = null;
        for (headers) |header| if (std.ascii.eqlIgnoreCase(header.name, name)) {
            if (result != null) return null;
            result = header.value;
        };
        return result;
    }
};

test "HTTP endpoint capability is validated and connection count is bounded" {
    var invalid: FakeEndpoint = .{ .valid = false };
    try std.testing.expectError(error.InvalidConfig, Backend.init(.{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .endpoint = invalid.capability(),
    }));
    var endpoint: FakeEndpoint = .{};
    var backend = try Backend.init(.{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .endpoint = endpoint.capability(),
        .max_connections = 1,
    });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = switch (transport.open_fn(
        transport.context,
        .actual,
        .modern_2026_07_28,
        1000,
    )) {
        .connection => |value| value,
        .failure => return error.TestUnexpectedResult,
    };
    switch (transport.open_fn(
        transport.context,
        .actual,
        .modern_2026_07_28,
        1000,
    )) {
        .failure => |failure| try std.testing.expectEqual(
            connector.Failure.fatal,
            failure,
        ),
        .connection => |extra| {
            transport.close_fn(extra);
            return error.TestUnexpectedResult;
        },
    }
    transport.close_fn(connection);
    try std.testing.expectEqual(@as(usize, 0), endpoint.deletes);
}

test "HTTP owns protocol headers, complete envelope bytes, and session token" {
    var endpoint: FakeEndpoint = .{
        .session_token = "session-1",
        .expected_protocol_version = "2025-11-25",
        .expected_session_token = "session-1",
    };
    var backend = try Backend.init(.{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .endpoint = endpoint.capability(),
    });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = switch (transport.open_fn(
        transport.context,
        .actual,
        .compat_2025_11_25,
        1000,
    )) {
        .connection => |value| value,
        .failure => return error.TestUnexpectedResult,
    };
    var connection_open = true;
    defer if (connection_open) transport.close_fn(connection);
    const response = switch (transport.request_fn(
        connection,
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}",
        1000,
        .{},
    )) {
        .response => |value| value,
        .failure => return error.TestUnexpectedResult,
    };
    defer std.testing.allocator.free(response.body);
    try std.testing.expectEqual(@as(u32, 200), response.http_status);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", response.body);
    try std.testing.expectEqual(
        @as(?connector.Failure, null),
        transport.notify_fn(connection, initialized_notification, 1000, .{}),
    );
    try std.testing.expect(endpoint.saw_notification);
    transport.close_fn(connection);
    connection_open = false;
    try std.testing.expect(endpoint.headers_valid);
    try std.testing.expectEqual(@as(usize, 1), endpoint.deletes);
}

/// The exchange after a failed one, against a healthy endpoint. On a usable
/// connection the next request and notification reach the endpoint; on a
/// retired one both fail as fatal without reaching it.
fn expectNextExchanges(
    transport: connector.Transport,
    connection: *anyopaque,
    endpoint: *FakeEndpoint,
    usable: bool,
) !void {
    endpoint.failure = null;
    endpoint.status = 200;
    endpoint.notification_status = 202;
    endpoint.skip_finish = false;
    endpoint.content_type = "application/json";
    endpoint.response_body = null;
    endpoint.empty_body = false;
    const before = endpoint.calls;
    const outcome = transport.request_fn(connection, std.testing.allocator, list_request, 1000, .{});
    defer if (outcome == .response) std.testing.allocator.free(outcome.response.body);
    const notified = transport.notify_fn(connection, initialized_notification, 1000, .{});
    if (usable) {
        try std.testing.expect(outcome == .response);
        try std.testing.expectEqual(@as(u32, 200), outcome.response.http_status);
        try std.testing.expectEqual(@as(?connector.Failure, null), notified);
        try std.testing.expectEqual(before + 2, endpoint.calls);
        try std.testing.expect(endpoint.headers_valid);
    } else {
        try std.testing.expect(outcome == .failure);
        try std.testing.expectEqual(connector.Failure.fatal, outcome.failure);
        try std.testing.expectEqual(@as(?connector.Failure, .fatal), notified);
        try std.testing.expectEqual(before, endpoint.calls);
    }
}

test "HTTP indeterminate failure keeps the connection for the next request and notification" {
    var endpoint: FakeEndpoint = .{ .failure = .indeterminate };
    var backend = try Backend.init(.{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .endpoint = endpoint.capability(),
    });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = switch (transport.open_fn(
        transport.context,
        .actual,
        .modern_2026_07_28,
        1000,
    )) {
        .connection => |value| value,
        .failure => return error.TestUnexpectedResult,
    };
    defer transport.close_fn(connection);
    switch (transport.request_fn(
        connection,
        std.testing.allocator,
        list_request,
        1000,
        .{},
    )) {
        .failure => |failure| try std.testing.expectEqual(
            connector.Failure.indeterminate,
            failure,
        ),
        .response => |response| {
            if (response.body.len != 0) std.testing.allocator.free(response.body);
            return error.TestUnexpectedResult;
        },
    }
    try std.testing.expectEqual(@as(usize, 1), endpoint.calls);
    try expectNextExchanges(transport, connection, &endpoint, true);
    endpoint.failure = .indeterminate;
    try std.testing.expectEqual(
        @as(?connector.Failure, .indeterminate),
        transport.notify_fn(connection, initialized_notification, 1000, .{}),
    );
    try expectNextExchanges(transport, connection, &endpoint, true);
}

test "HTTP endpoint failures map exactly and retire the connection only when fatal" {
    for ([_]PortFailure{ .timeout, .network, .auth, .server, .cancelled, .indeterminate, .fatal }) |failure| {
        for ([_]bool{ false, true }) |notification| {
            var endpoint: FakeEndpoint = .{ .failure = failure };
            var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability() });
            defer backend.deinit() catch unreachable;
            const transport = backend.transport();
            const connection = transport.open_fn(transport.context, .actual, .modern_2026_07_28, 1000).connection;
            defer transport.close_fn(connection);
            if (notification) {
                try std.testing.expectEqual(@as(?connector.Failure, mapFailure(failure)), transport.notify_fn(connection, initialized_notification, 1000, .{}));
            } else {
                const outcome = transport.request_fn(connection, std.testing.allocator, list_request, 1000, .{});
                try std.testing.expect(outcome == .failure);
                try std.testing.expectEqual(mapFailure(failure), outcome.failure);
            }
            try std.testing.expectEqual(@as(usize, 1), endpoint.calls);
            try expectNextExchanges(transport, connection, &endpoint, failure != .fatal);
        }
    }
}

test "HTTP sends the next call after a read failure that may have delivered the previous one" {
    // #466: a reused connection failed while reading a tools/call response.
    // The connector retired the connection, so AgentCore retired the client
    // and every later call failed without being sent.
    const call = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}}}";
    for ([_]connector.Era{ .modern_2026_07_28, .compat_2025_11_25 }) |era| {
        // A Classic connection keeps its session across the failure.
        const session: []const u8 = if (era == .modern_2026_07_28) "" else "classic-session";
        for ([_]PortFailure{ .network, .indeterminate }) |read_failure| {
            var endpoint: FakeEndpoint = .{ .expected_protocol_version = protocolVersion(era), .session_token = session, .expected_session_token = session };
            var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability() });
            defer backend.deinit() catch unreachable;
            const transport = backend.transport();
            const connection = transport.open_fn(transport.context, .actual, era, 1000).connection;
            defer transport.close_fn(connection);
            const first = transport.request_fn(connection, std.testing.allocator, call, 1000, .{});
            try std.testing.expect(first == .response);
            std.testing.allocator.free(first.response.body);
            endpoint.failure = read_failure;
            const lost = transport.request_fn(connection, std.testing.allocator, call, 1000, .{});
            try std.testing.expectEqual(mapFailure(read_failure), lost.failure);
            endpoint.failure = null;
            const next = transport.request_fn(connection, std.testing.allocator, call, 1000, .{});
            try std.testing.expect(next == .response);
            defer std.testing.allocator.free(next.response.body);
            try std.testing.expectEqual(@as(u32, 200), next.response.http_status);
            try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", next.response.body);
            // The server received every call, the last with the same session.
            try std.testing.expectEqual(@as(usize, 3), endpoint.calls);
            try std.testing.expect(endpoint.headers_valid);
        }
    }
}

const ExchangeCase = struct {
    era: connector.Era = .modern_2026_07_28,
    /// The server issues this session on a first, healthy exchange.
    session: []const u8 = &.{},
    notify: bool = false,
    status: u16 = 200,
    notification_status: u16 = 202,
    pong_status: u16 = 202,
    content_type: []const u8 = "application/json",
    body: ?[]const u8 = null,
    skip_finish: bool = false,
    changed_session: ?[]const u8 = null,
    /// The failing exchange reports this failure, or else a complete
    /// response with `http_status`.
    failure: ?connector.Failure = null,
    http_status: u32 = 0,
    usable: bool,
};

fn expectExchangeCase(case: ExchangeCase) !void {
    var endpoint: FakeEndpoint = .{
        .expected_protocol_version = protocolVersion(case.era),
        .session_token = case.session,
        .expected_session_token = case.session,
    };
    var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability(), .max_response_bytes = 64 });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = transport.open_fn(transport.context, .actual, case.era, 1000).connection;
    defer transport.close_fn(connection);
    if (case.session.len != 0) {
        const first = transport.request_fn(connection, std.testing.allocator, list_request, 1000, .{});
        try std.testing.expect(first == .response);
        std.testing.allocator.free(first.response.body);
    }
    endpoint.status = case.status;
    endpoint.notification_status = case.notification_status;
    endpoint.pong_status = case.pong_status;
    endpoint.content_type = case.content_type;
    endpoint.response_body = case.body;
    endpoint.skip_finish = case.skip_finish;
    if (case.changed_session) |value| endpoint.session_token = value;
    if (case.notify) {
        try std.testing.expectEqual(case.failure, transport.notify_fn(connection, initialized_notification, 1000, .{}));
    } else {
        const outcome = transport.request_fn(connection, std.testing.allocator, list_request, 1000, .{});
        defer if (outcome == .response) std.testing.allocator.free(outcome.response.body);
        if (case.failure) |failure| {
            try std.testing.expect(outcome == .failure);
            try std.testing.expectEqual(failure, outcome.failure);
        } else {
            try std.testing.expect(outcome == .response);
            try std.testing.expectEqual(case.http_status, outcome.response.http_status);
        }
    }
    endpoint.session_token = case.session;
    try expectNextExchanges(transport, connection, &endpoint, case.usable);
}

const over_bound_result = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"text\":\"" ++ "x" ** 64 ++ "\"}}";

test "HTTP status, bound and early-end failures leave the connection usable" {
    for ([_]ExchangeCase{
        // Complete error responses go to AgentCore as they are.
        .{ .status = 502, .body = "error evidence", .http_status = 502, .usable = true },
        .{ .status = 401, .body = "error evidence", .http_status = 401, .usable = true },
        .{ .status = 403, .body = "error evidence", .http_status = 403, .usable = true },
        // A 2026-07-28 404 answers an unknown method; it never ends a session.
        .{ .session = "modern-session", .status = 404, .body = "not found", .http_status = 404, .usable = true },
        .{ .session = "modern-session", .notify = true, .notification_status = 404, .failure = .server, .usable = true },
        // A Classic 404 without a session is no session's end either.
        .{ .era = .compat_2025_11_25, .status = 404, .body = "not found", .http_status = 404, .usable = true },
        .{ .notify = true, .notification_status = 500, .failure = .server, .usable = true },
        // A response beyond this request's bounds loses only its answer.
        .{ .body = over_bound_result, .failure = .indeterminate, .usable = true },
        .{ .content_type = "text/event-stream", .body = "data: " ++ over_bound_result ++ "\n\n", .failure = .indeterminate, .usable = true },
        .{ .status = 502, .body = "x" ** 100, .failure = .server, .usable = true },
        .{ .status = 401, .body = "x" ** 100, .failure = .auth, .usable = true },
        // The stream ends after a priming event, before the response.
        .{ .content_type = "text/event-stream", .body = "id: primed\ndata:\n\n", .failure = .indeterminate, .usable = true },
        .{ .era = .compat_2025_11_25, .session = "classic-session", .content_type = "text/event-stream", .body = "id: primed\ndata:\n\n", .failure = .indeterminate, .usable = true },
    }) |case| try expectExchangeCase(case);
}

test "HTTP expired sessions and broken protocol retire the connection" {
    for ([_]ExchangeCase{
        // The server no longer knows this Classic session: the complete 404
        // still reaches AgentCore, then nothing more is sent.
        .{ .era = .compat_2025_11_25, .session = "classic-session", .status = 404, .body = "gone", .http_status = 404, .usable = false },
        .{ .era = .compat_2025_06_18, .session = "classic-session", .status = 404, .body = "gone", .http_status = 404, .usable = false },
        .{ .era = .compat_2025_11_25, .session = "classic-session", .status = 404, .body = "x" ** 100, .failure = .server, .usable = false },
        .{ .era = .compat_2025_11_25, .session = "classic-session", .notify = true, .notification_status = 404, .failure = .server, .usable = false },
        .{ .era = .compat_2025_11_25, .session = "classic-session", .content_type = "text/event-stream", .body = "data: {\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n", .pong_status = 404, .failure = .server, .usable = false },
        // Not a JSON-RPC response, or not the one requested.
        .{ .body = "not json", .failure = .fatal, .usable = false },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}", .failure = .fatal, .usable = false },
        .{ .content_type = "text/event-stream", .body = "data: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n\n", .failure = .fatal, .usable = false },
        // A success of the wrong media type.
        .{ .content_type = "text/html", .body = "<html></html>", .failure = .fatal, .usable = false },
        // The effect reports success without a whole response.
        .{ .skip_finish = true, .failure = .fatal, .usable = false },
        // The response changes the session.
        .{ .era = .compat_2025_11_25, .session = "classic-session", .changed_session = "other-session", .failure = .fatal, .usable = false },
    }) |case| try expectExchangeCase(case);
}

test "HTTP retires a connection that cannot allocate for a response" {
    var endpoint: FakeEndpoint = .{};
    var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability() });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = transport.open_fn(transport.context, .actual, .modern_2026_07_28, 1000).connection;
    defer transport.close_fn(connection);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const outcome = transport.request_fn(connection, failing.allocator(), list_request, 1000, .{});
    try std.testing.expect(outcome == .failure);
    try std.testing.expectEqual(connector.Failure.fatal, outcome.failure);
    try std.testing.expectEqual(@as(usize, 0), endpoint.calls);
    try expectNextExchanges(transport, connection, &endpoint, false);
}

test "HTTP complete authorization response preserves status for AgentCore" {
    var endpoint: FakeEndpoint = .{ .status = 401, .empty_body = true };
    var backend = try Backend.init(.{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .endpoint = endpoint.capability(),
    });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = switch (transport.open_fn(
        transport.context,
        .actual,
        .modern_2026_07_28,
        1000,
    )) {
        .connection => |value| value,
        .failure => return error.TestUnexpectedResult,
    };
    defer transport.close_fn(connection);
    switch (transport.request_fn(
        connection,
        std.testing.allocator,
        list_request,
        1000,
        .{},
    )) {
        .failure => return error.TestUnexpectedResult,
        .response => |response| {
            try std.testing.expectEqual(@as(u32, 401), response.http_status);
            try std.testing.expectEqual(@as(usize, 0), response.body.len);
        },
    }
}

test "HTTP complete protocol rejection preserves raw status and body" {
    var endpoint: FakeEndpoint = .{ .status = 400, .response_body = "legacy evidence" };
    var backend = try Backend.init(.{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .endpoint = endpoint.capability(),
    });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = switch (transport.open_fn(
        transport.context,
        .disposable_probe,
        .modern_2026_07_28,
        1000,
    )) {
        .connection => |value| value,
        .failure => return error.TestUnexpectedResult,
    };
    defer transport.close_fn(connection);
    const response = switch (transport.request_fn(
        connection,
        std.testing.allocator,
        list_request,
        1000,
        .{},
    )) {
        .failure => return error.TestUnexpectedResult,
        .response => |value| value,
    };
    defer std.testing.allocator.free(response.body);
    try std.testing.expectEqual(@as(u32, 400), response.http_status);
    try std.testing.expectEqualStrings("legacy evidence", response.body);
}

test "HTTP error responses preserve status and body regardless of media type" {
    for ([_]u16{ 400, 401, 403, 502 }) |status| {
        for ([_][]const u8{ "text/html", "text/plain", "application/octet-stream" }) |media_type| {
            var endpoint: FakeEndpoint = .{ .status = status, .content_type = media_type, .response_body = "error evidence" };
            var backend = try Backend.init(.{
                .io = std.testing.io,
                .allocator = std.testing.allocator,
                .endpoint = endpoint.capability(),
            });
            defer backend.deinit() catch unreachable;
            const transport = backend.transport();
            const connection = switch (transport.open_fn(transport.context, .actual, .modern_2026_07_28, 1000)) {
                .connection => |value| value,
                .failure => return error.TestUnexpectedResult,
            };
            defer transport.close_fn(connection);
            const response = switch (transport.request_fn(connection, std.testing.allocator, list_request, 1000, .{})) {
                .response => |value| value,
                .failure => return error.TestUnexpectedResult,
            };
            defer std.testing.allocator.free(response.body);
            try std.testing.expectEqual(@as(u32, status), response.http_status);
            try std.testing.expectEqualStrings("error evidence", response.body);
        }
    }
}

test "HTTP successful HTML remains an invalid response" {
    var collector = try ResponseCollector.init(std.testing.allocator, .request, 128, 128);
    defer collector.deinit();
    const sink = collector.sink();
    try std.testing.expectEqual(SinkFlow.continue_reading, sink.begin_fn(sink.context, 200));
    try std.testing.expectEqual(SinkFlow.stop, sink.header_fn(sink.context, "Content-Type", "text/html"));
    try std.testing.expectEqual(@as(?PortFailure, .fatal), collector.failure);
}

test "HTTP SSE skips notifications in one POST and returns the complete matching envelope" {
    var endpoint: FakeEndpoint = .{ .content_type = "text/event-stream", .response_body = "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"value\":42}}\n\n" };
    var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability() });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = switch (transport.open_fn(transport.context, .actual, .modern_2026_07_28, 1000)) {
        .connection => |value| value,
        else => return error.TestUnexpectedResult,
    };
    defer transport.close_fn(connection);
    const response = switch (transport.request_fn(connection, std.testing.allocator, list_request, 1000, .{})) {
        .response => |value| value,
        else => return error.TestUnexpectedResult,
    };
    defer std.testing.allocator.free(response.body);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"value\":42}}", response.body);
    try std.testing.expectEqual(@as(usize, 1), endpoint.calls);
}

test "HTTP inspection sees the complete envelope across SSE chunks" {
    const Probe = struct {
        fn check(raw: *anyopaque, bytes: []const u8) bool {
            const called: *bool = @ptrCast(@alignCast(raw));
            called.* = true;
            return std.mem.indexOf(u8, bytes, "credential-leak") == null;
        }
    };
    var collector = try ResponseCollector.init(std.testing.allocator, .request, 1024, 128);
    defer collector.deinit();
    collector.request_bytes = list_request;
    const sink = collector.sink();
    _ = sink.begin_fn(sink.context, 200);
    _ = sink.header_fn(sink.context, "Content-Type", "text/event-stream");
    _ = sink.end_headers_fn(sink.context);
    try std.testing.expect(sink.feed_fn(sink.context, "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"credential-").flow == .continue_reading);
    try std.testing.expect(sink.feed_fn(sink.context, "leak\"}\n\n").flow == .stop);
    var called = false;
    try std.testing.expect(!sink.inspect_fn(sink.context, .{ .context = &called, .check_fn = Probe.check }));
    try std.testing.expect(called);
    try std.testing.expectEqual(@as(?PortFailure, .fatal), collector.failure);
}

test "HTTP SSE accepts more than 128 notifications without replaying POST" {
    const notification = "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\n";
    var endpoint: FakeEndpoint = .{ .content_type = "text/event-stream", .response_body = notification ** 129 ++ "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n" };
    var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability(), .max_response_bytes = 16 * 1024 });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = switch (transport.open_fn(transport.context, .actual, .modern_2026_07_28, 1000)) {
        .connection => |value| value,
        else => return error.TestUnexpectedResult,
    };
    defer transport.close_fn(connection);
    const response = switch (transport.request_fn(connection, std.testing.allocator, list_request, 1000, .{})) {
        .response => |value| value,
        else => return error.TestUnexpectedResult,
    };
    defer std.testing.allocator.free(response.body);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", response.body);
    try std.testing.expectEqual(@as(usize, 1), endpoint.calls);
}

test "HTTP SSE replies outside the pump and resumes the same buffered stream for both legacy eras" {
    const result = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"value\":42}}";
    const Case = struct { ping: []const u8, pong: []const u8 };
    for ([_]connector.Era{ .compat_2025_11_25, .compat_2025_06_18 }) |era| {
        for ([_]Case{
            .{ .ping = "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":-9}", .pong = "{\"jsonrpc\":\"2.0\",\"id\":-9,\"result\":{}}" },
            .{ .ping = "{\"id\":\"pong\\u002did\",\"method\":\"ping\",\"jsonrpc\":\"2.0\"}", .pong = "{\"jsonrpc\":\"2.0\",\"id\":\"pong\\u002did\",\"result\":{}}" },
        }) |case| {
            const stream = try std.fmt.allocPrint(std.testing.allocator, "data: {s}\r\n\r\ndata: {{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}}\n\ndata: {s}\n\ndata: {s}\n\n", .{ case.ping, case.ping, result });
            defer std.testing.allocator.free(stream);
            var endpoint: FakeEndpoint = .{ .content_type = "text/event-stream", .response_body = stream, .session_token = "stream-session", .expected_session_token = "stream-session", .expected_protocol_version = protocolVersion(era), .expected_pong = case.pong };
            var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability() });
            defer backend.deinit() catch unreachable;
            const transport = backend.transport();
            const connection = transport.open_fn(transport.context, .actual, era, 1000).connection;
            defer transport.close_fn(connection);
            const outcome = transport.request_fn(connection, std.testing.allocator, list_request, 1000, .{});
            try std.testing.expect(outcome == .response);
            defer std.testing.allocator.free(outcome.response.body);
            try std.testing.expectEqualStrings(result, outcome.response.body);
            try std.testing.expectEqual(@as(usize, 1), endpoint.calls);
            try std.testing.expectEqual(@as(usize, 2), endpoint.pongs);
            try std.testing.expect(endpoint.pong_valid and endpoint.headers_valid);
        }
    }
}

test "HTTP pong rejection body and session mismatch cannot release the original response" {
    const Case = struct { status: u16 = 202, body: ?[]const u8 = null, session: ?[]const u8 = null, failure: connector.Failure = .fatal };
    for ([_]Case{ .{ .status = 500, .failure = .server }, .{ .body = "unexpected" }, .{ .session = "different-session" } }) |case| {
        var endpoint: FakeEndpoint = .{ .expected_protocol_version = "2025-11-25", .content_type = "text/event-stream", .response_body = "data: {\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n", .session_token = "stream-session", .expected_session_token = "stream-session", .pong_status = case.status, .pong_body = case.body, .pong_session = case.session };
        var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability() });
        defer backend.deinit() catch unreachable;
        const transport = backend.transport();
        const connection = transport.open_fn(transport.context, .actual, .compat_2025_11_25, 1000).connection;
        defer transport.close_fn(connection);
        const outcome = transport.request_fn(connection, std.testing.allocator, list_request, 1000, .{});
        try std.testing.expectEqual(case.failure, outcome.failure);
        try std.testing.expectEqual(@as(usize, 1), endpoint.calls);
        try std.testing.expectEqual(@as(usize, 1), endpoint.pongs);
    }
}

test "HTTP pong continuation retains the cumulative bytes and original deadline" {
    for ([_]bool{ false, true }) |deadline| {
        var endpoint: FakeEndpoint = .{ .expected_protocol_version = "2025-11-25", .content_type = "text/event-stream", .response_body = "data: {\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}\n\n" ** 2 ++ "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n", .pong_delay_ms = if (deadline) 60 else 0 };
        var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability(), .max_response_bytes = if (deadline) 4096 else 64 });
        defer backend.deinit() catch unreachable;
        const transport = backend.transport();
        const connection = transport.open_fn(transport.context, .actual, .compat_2025_11_25, 1000).connection;
        defer transport.close_fn(connection);
        const outcome = transport.request_fn(connection, std.testing.allocator, list_request, if (deadline) 30 else 1000, .{});
        // Past the deadline, or past the bytes the response may discard.
        try std.testing.expectEqual(if (deadline) connector.Failure.timeout else .indeterminate, outcome.failure);
        try std.testing.expectEqual(@as(usize, 1), endpoint.calls);
        try std.testing.expectEqual(@as(usize, 1), endpoint.pongs);
        try expectNextExchanges(transport, connection, &endpoint, true);
    }
}

test "HTTP cannot reply into a changed session on an existing connection" {
    var endpoint: FakeEndpoint = .{ .expected_protocol_version = "2025-11-25", .session_token = "original-session", .expected_session_token = "original-session" };
    var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability() });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = transport.open_fn(transport.context, .actual, .compat_2025_11_25, 1000).connection;
    defer transport.close_fn(connection);
    const rpc = list_request;
    const first = transport.request_fn(connection, std.testing.allocator, rpc, 1000, .{});
    try std.testing.expect(first == .response);
    defer std.testing.allocator.free(first.response.body);
    endpoint.content_type = "text/event-stream";
    endpoint.session_token = "replacement-session";
    endpoint.response_body = "data: {\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n";
    const second = transport.request_fn(connection, std.testing.allocator, rpc, 1000, .{});
    try std.testing.expectEqual(connector.Failure.fatal, second.failure);
    try std.testing.expectEqual(@as(usize, 2), endpoint.calls);
    try std.testing.expectEqual(@as(usize, 0), endpoint.pongs);
    try expectNextExchanges(transport, connection, &endpoint, false);
}

test "HTTP many pongs fit one bounded response reservation without per-pong buffers" {
    const result = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}";
    var endpoint: FakeEndpoint = .{ .expected_protocol_version = "2025-11-25", .content_type = "text/event-stream", .response_body = "data: {\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}\n\n" ** 129 ++ "data: " ++ result ++ "\n\n" };
    var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability(), .max_response_bytes = 16 * 1024 });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = transport.open_fn(transport.context, .actual, .compat_2025_11_25, 1000).connection;
    defer transport.close_fn(connection);
    var reservation: [16 * 1024 + 64]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&reservation);
    const outcome = transport.request_fn(connection, fixed.allocator(), list_request, 1000, .{});
    try std.testing.expect(outcome == .response);
    defer fixed.allocator().free(outcome.response.body);
    try std.testing.expectEqualStrings(result, outcome.response.body);
    try std.testing.expectEqual(@as(usize, 129), endpoint.pongs);
    try std.testing.expectEqual(@as(usize, 1), endpoint.calls);
    try std.testing.expectEqual(@as(usize, 16 * 1024 + result.len), fixed.end_index);
}

test "HTTP SSE rejects response mismatch byte exhaustion and missing terminal envelope without replaying POST" {
    const notification = "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\n";
    const flood = notification ** 129 ++ "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n";
    const Case = struct { body: []const u8, failure: connector.Failure };
    for ([_]Case{
        // Discarded notifications past the bound lose only this answer.
        .{ .body = flood, .failure = .indeterminate },
        // A response to another request, or a ping 2026-07-28 forbids, breaks the protocol.
        .{ .body = "data: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n\n", .failure = .fatal },
        .{ .body = "data: {\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}\n\n", .failure = .fatal },
    }) |case| {
        var endpoint: FakeEndpoint = .{ .content_type = "text/event-stream", .response_body = case.body };
        var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability(), .max_response_bytes = 1024 });
        defer backend.deinit() catch unreachable;
        const transport = backend.transport();
        const connection = switch (transport.open_fn(transport.context, .actual, .modern_2026_07_28, 1000)) {
            .connection => |value| value,
            else => return error.TestUnexpectedResult,
        };
        defer transport.close_fn(connection);
        const outcome = transport.request_fn(connection, std.testing.allocator, list_request, 1000, .{});
        try std.testing.expect(outcome == .failure);
        try std.testing.expectEqual(case.failure, outcome.failure);
        try std.testing.expectEqual(@as(usize, 1), endpoint.calls);
        try expectNextExchanges(transport, connection, &endpoint, case.failure != .fatal);
    }
}

test "HTTP complete successful response may have an empty body" {
    var endpoint: FakeEndpoint = .{ .status = 204, .empty_body = true };
    var backend = try Backend.init(.{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .endpoint = endpoint.capability(),
    });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = switch (transport.open_fn(
        transport.context,
        .actual,
        .modern_2026_07_28,
        1000,
    )) {
        .connection => |value| value,
        .failure => return error.TestUnexpectedResult,
    };
    defer transport.close_fn(connection);
    const response = switch (transport.request_fn(
        connection,
        std.testing.allocator,
        list_request,
        1000,
        .{},
    )) {
        .failure => return error.TestUnexpectedResult,
        .response => |value| value,
    };
    try std.testing.expectEqual(@as(u32, 204), response.http_status);
    try std.testing.expectEqual(@as(usize, 0), response.body.len);
}

test "modern HTTP mirrors methods and names for requests and notifications" {
    // Subsequent named requests exercise all six headers, including the session ID.
    var endpoint: FakeEndpoint = .{ .session_token = "fixture-session", .expected_session_token = "fixture-session" };
    var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability() });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = transport.open_fn(transport.context, .actual, .modern_2026_07_28, 1000).connection;
    defer transport.close_fn(connection);
    const meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}";
    for ([_][]const u8{
        list_request,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\"," ++ meta ++ "}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"params\":{\"name\":\"\\u96ea\"," ++ meta ++ "},\"method\":\"prompts/get\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"resources/read\",\"params\":{\"uri\":\"file:///a b\"," ++ meta ++ "}}",
    }) |rpc| {
        const outcome = transport.request_fn(connection, std.testing.allocator, rpc, 1000, .{});
        try std.testing.expect(outcome == .response);
        defer std.testing.allocator.free(outcome.response.body);
        if (outcome.response.http_status != 200) std.debug.print("HTTP {d}: {s}\n", .{ outcome.response.http_status, outcome.response.body });
        try std.testing.expectEqual(@as(u32, 200), outcome.response.http_status);
    }
    try std.testing.expectEqual(@as(?connector.Failure, null), transport.notify_fn(connection, initialized_notification, 1000, .{}));
    try std.testing.expect(endpoint.saw_notification);
}

test "modern HTTP fails a server ping without sending a pong" {
    // A permissive server can still accept the request and send a forbidden ping.
    var endpoint: FakeEndpoint = .{ .validate_metadata = false, .content_type = "text/event-stream", .response_body = "data: {\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n" };
    var backend = try Backend.init(.{ .io = std.testing.io, .allocator = std.testing.allocator, .endpoint = endpoint.capability() });
    defer backend.deinit() catch unreachable;
    const transport = backend.transport();
    const connection = transport.open_fn(transport.context, .actual, .modern_2026_07_28, 1000).connection;
    defer transport.close_fn(connection);
    const outcome = transport.request_fn(connection, std.testing.allocator, list_request, 1000, .{});
    defer if (outcome == .response) std.testing.allocator.free(outcome.response.body);
    try std.testing.expectEqual(@as(usize, 0), endpoint.pongs);
    try std.testing.expect(outcome == .failure and outcome.failure == .fatal);
    endpoint.validate_metadata = true;
    try expectNextExchanges(transport, connection, &endpoint, false);
}
