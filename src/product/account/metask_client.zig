//! Product Account Metask protocol client.
const std = @import("std");
const contract = @import("metawork_account_contract");
const state = @import("account_state");
const oauth = @import("account_oauth");
const mechanics = @import("metawork_oauth_mechanics");
const summary = @import("account_summary");
const transport_api = @import("metask_transport");

pub const userinfo_url = oauth.userinfo_url;
pub const usage_stats_url = "https://www.metask-ai.com/v1/usage/stats";
pub const vip_level_url = "https://www.metask-ai.com/api/me/vip";

pub const RequestKind = enum {
    exchange_code,
    refresh_token,
    userinfo,
    avatar,
    usage_stats,
    vip_level,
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
    /// An `avatar` request's version, as Userinfo named it.
    avatar_version: ?[]const u8 = null,
};

pub const UsageStatsRange = struct {
    since: []const u8,
    before: []const u8,
};

pub const Response = transport_api.Response;
pub const MediaType = transport_api.MediaType;
pub const TransportError = transport_api.TransportError;
pub const Cancellation = transport_api.Cancellation;
pub const Observation = transport_api.Observation;
pub const RequestControl = transport_api.RequestControl;

pub const Transport = struct {
    context: *anyopaque,
    perform_fn: *const fn (
        context: *anyopaque,
        request: Request,
        response_buffer: []u8,
    ) TransportError!Response,
    /// Ends connection reuse for a principal whose credentials Account cleared.
    retire_fn: *const fn (context: *anyopaque, principal: []const u8) void,

    pub fn perform(
        self: Transport,
        request: Request,
        response_buffer: []u8,
    ) TransportError!Response {
        const response = try self.perform_fn(self.context, request, response_buffer);
        if (request.control) |control| if (control.observation) |http| http.received(response.status, response.request_id);
        return response;
    }

    pub fn retire(self: Transport, principal: []const u8) void {
        self.retire_fn(self.context, principal);
    }
};

/// For transports that hold no pooled connections, such as test fakes.
pub fn retireNothing(_: *anyopaque, _: []const u8) void {}

pub const ClientError = error{
    OAuthExchangeFailed,
    TokenRefreshFailed,
    Unauthorized,
    /// 403: the account may not do this, whatever its token.
    Forbidden,
    /// Userinfo refused the access token itself; the refresh token may hold.
    TokenInvalid,
    RateLimited,
    ServiceUnavailable,
    ProtocolInvalid,
    Cancelled,
    DeadlineExceeded,
};

pub fn errorCode(client_error: ClientError) contract.ErrorCode {
    return switch (client_error) {
        error.OAuthExchangeFailed => .oauth_exchange_failed,
        error.TokenRefreshFailed => .token_refresh_failed,
        error.Unauthorized => .metask_unauthorized,
        error.Forbidden => .account_operation_failed,
        error.TokenInvalid => .metask_token_invalid,
        error.RateLimited => .metask_rate_limited,
        error.ServiceUnavailable => .metask_service_unavailable,
        error.ProtocolInvalid => .metask_protocol_invalid,
        error.Cancelled => .user_cancelled,
        error.DeadlineExceeded => .deadline_exceeded,
    };
}

pub fn exchangeAuthorizationCode(
    allocator: std.mem.Allocator,
    transport: Transport,
    code: *const oauth.Secret,
    verifier: []const u8,
    callback_port: u16,
    now_unix_seconds: i64,
    control: ?RequestControl,
) ClientError!oauth.TokenSet {
    var request_body: [oauth.Limits.token_body_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &request_body);
    const body = oauth.buildAuthorizationCodeBody(
        &request_body,
        code,
        verifier,
        callback_port,
    ) catch return error.OAuthExchangeFailed;
    var response_storage: [oauth.Limits.token_body_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &response_storage);
    const response = transport.perform(
        .{ .kind = .exchange_code, .principal = null, .body = body, .control = control },
        &response_storage,
    ) catch |err| return transportFailure(err);
    if (response.status != 200)
        return classifyStatus(response.status, true);
    return oauth.parseTokenResponse(
        allocator,
        response.body,
        now_unix_seconds,
    ) catch return error.ProtocolInvalid;
}

pub fn refreshWithToken(
    allocator: std.mem.Allocator,
    transport: Transport,
    refresh_token: *const oauth.Secret,
    principal: ?[]const u8,
    now_unix_seconds: i64,
    control: ?RequestControl,
) ClientError!oauth.TokenSet {
    var request_body: [oauth.Limits.token_body_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &request_body);
    const body = oauth.buildRefreshBody(
        &request_body,
        refresh_token,
    ) catch return error.TokenRefreshFailed;
    var response_storage: [oauth.Limits.token_body_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &response_storage);
    const response = transport.perform(
        .{ .kind = .refresh_token, .principal = principal, .body = body, .control = control },
        &response_storage,
    ) catch |err| return transportFailure(err);
    if (response.status != 200)
        return classifyRefreshFailure(response);
    var tokens = oauth.parseTokenResponse(
        allocator,
        response.body,
        now_unix_seconds,
    ) catch return error.ProtocolInvalid;
    if (std.mem.eql(u8, tokens.refresh_token.view(), refresh_token.view())) {
        tokens.deinit();
        return error.ProtocolInvalid;
    }
    return tokens.take();
}

/// Asks Metask to end the authorization a refresh token belongs to. 200 is
/// the only success; Metask answers it for any token it does not know too.
pub fn revokeRefreshToken(
    transport: Transport,
    refresh_token: *const oauth.Secret,
    control: ?RequestControl,
) ClientError!void {
    var request_body: [oauth.Limits.token_body_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &request_body);
    const body = oauth.buildRevokeBody(&request_body, refresh_token) catch return error.ProtocolInvalid;
    var response_storage: [512]u8 = undefined;
    const response = transport.perform(
        .{ .kind = .revoke, .principal = null, .body = body, .control = control },
        &response_storage,
    ) catch |err| return transportFailure(err);
    if (response.status != 200) return nonCredentialFailure(response.status);
}

/// The identity an access token belongs to. Until it is known the request
/// acts for no principal.
pub fn fetchIdentity(
    transport: Transport,
    access_token: []const u8,
    control: ?RequestControl,
) ClientError!state.AccountIdentity {
    var userinfo_storage: [oauth.Limits.current_user_body_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &userinfo_storage);
    const response = transport.perform(
        .{
            .kind = .userinfo,
            .principal = null,
            .bearer = access_token,
            .control = control,
        },
        &userinfo_storage,
    ) catch |err| return transportFailure(err);
    if (response.status != 200)
        return classifyIdentityFailure(response);
    const userinfo = oauth.parseCurrentUser(response.body) catch
        return error.ProtocolInvalid;
    var identity = state.AccountIdentity.init(
        userinfo.accountId(),
        userinfo.usernameView(),
        userinfo.emailHintView(),
        userinfo.phoneHintView(),
    ) catch return error.ProtocolInvalid;
    identity.setAvatarVersion(userinfo.avatarVersionView()) catch return error.ProtocolInvalid;
    return identity;
}

pub const AvatarResponse = union(enum) {
    /// 200 declared as `image/webp`: the body, in the caller's buffer. What
    /// it holds is checked by the caller.
    image: []const u8,
    /// 404: the version is no longer the account's picture.
    missing,
    /// 401, by the gateway's error code.
    unauthorized: contract.Unauthorized,
    failed: ClientError,
};

/// Downloads the picture `version` names with the access token that read
/// it. The buffer bounds the body: one larger fails as a protocol error.
pub fn fetchAvatar(
    transport: Transport,
    bearer: []const u8,
    principal: []const u8,
    version: []const u8,
    buffer: []u8,
    control: ?RequestControl,
) AvatarResponse {
    const response = transport.perform(
        .{
            .kind = .avatar,
            .principal = principal,
            .bearer = bearer,
            .control = control,
            .avatar_version = version,
        },
        buffer,
    ) catch |err| return .{ .failed = transportFailure(err) };
    return switch (response.status) {
        200 => blk: {
            // Checked here as well as by its bytes: nothing else is a picture.
            const media = response.media_type orelse break :blk .{ .failed = error.ProtocolInvalid };
            break :blk if (media.is("image/webp")) .{ .image = response.body } else .{ .failed = error.ProtocolInvalid };
        },
        404 => .missing,
        401 => .{ .unauthorized = .fromCode(oauthError(response)) },
        else => .{ .failed = nonCredentialFailure(response.status) },
    };
}

pub fn fetchUsageHistory(
    transport: Transport,
    bearer: []const u8,
    principal: []const u8,
    range: summary.HistoryRange,
    control: ?RequestControl,
) ClientError!summary.UsageHistoryData {
    const stats_range = range.usageStatsRange() catch
        return error.ProtocolInvalid;
    var storage: [192 * 1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &storage);
    const response = transport.perform(
        .{
            .kind = .usage_stats,
            .principal = principal,
            .bearer = bearer,
            .control = control,
            .usage_stats_range = .{
                .since = stats_range.since.view(),
                .before = stats_range.before.view(),
            },
        },
        &storage,
    ) catch |err| return transportFailure(err);
    if (response.status != 200) return classifyStatus(response.status, false);
    return summary.parseUsageStats(response.body, range) catch
        return error.ProtocolInvalid;
}

pub fn fetchVipLevel(
    transport: Transport,
    bearer: []const u8,
    principal: []const u8,
    control: ?RequestControl,
) ClientError!u8 {
    var storage: [16 * 1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &storage);
    const response = transport.perform(
        .{
            .kind = .vip_level,
            .principal = principal,
            .bearer = bearer,
            .control = control,
        },
        &storage,
    ) catch |err| return transportFailure(err);
    if (response.status != 200) return classifyStatus(response.status, false);
    return summary.parseVipLevel(response.body) catch
        return error.ProtocolInvalid;
}

fn transportFailure(transport_error: TransportError) ClientError {
    return switch (transport_error) {
        error.Cancelled, error.CancelledNotSent => error.Cancelled,
        error.DeadlineExceeded, error.DeadlineExceededNotSent => error.DeadlineExceeded,
        error.NetworkFailed, error.NetworkNotSent => error.ServiceUnavailable,
        error.ResponseTooLarge,
        error.ProtocolFailed,
        => error.ProtocolInvalid,
    };
}

fn oauthError(response: Response) ?[]const u8 {
    // Return only known static codes; the bounded parser and its storage die there.
    return mechanics.errorCode(
        .{ .body_bytes = oauth.Limits.token_body_bytes },
        response.body,
        &.{ "invalid_grant", "invalid_request", "invalid_client", "unauthorized_client", "unsupported_grant_type", "invalid_scope", "authorization_revoked", "user_not_found", "invalid_token" },
    );
}

fn classifyRefreshFailure(response: Response) ClientError {
    const code = oauthError(response) orelse return nonCredentialFailure(response.status);
    if (response.status == 400 and std.mem.eql(u8, code, "invalid_grant")) return error.Unauthorized;
    if ((response.status == 401 and std.mem.eql(u8, code, "invalid_client")) or
        (response.status == 400 and (std.mem.eql(u8, code, "invalid_request") or
            std.mem.eql(u8, code, "unauthorized_client") or std.mem.eql(u8, code, "unsupported_grant_type") or
            std.mem.eql(u8, code, "invalid_scope")))) return error.TokenRefreshFailed;
    return nonCredentialFailure(response.status);
}

fn classifyIdentityFailure(response: Response) ClientError {
    if (response.status == 401) {
        if (oauthError(response)) |code| {
            if (std.mem.eql(u8, code, "authorization_revoked") or std.mem.eql(u8, code, "user_not_found")) return error.Unauthorized;
            if (std.mem.eql(u8, code, "invalid_token")) return error.TokenInvalid;
        }
    }
    return nonCredentialFailure(response.status);
}

fn nonCredentialFailure(status: u16) ClientError {
    return switch (status) {
        429 => error.RateLimited,
        500...599 => error.ServiceUnavailable,
        else => error.ProtocolInvalid,
    };
}

fn classifyStatus(status: u16, exchange: bool) ClientError {
    return switch (status) {
        400 => if (exchange) error.OAuthExchangeFailed else error.ProtocolInvalid,
        401 => if (exchange) error.OAuthExchangeFailed else error.Unauthorized,
        403 => if (exchange) error.OAuthExchangeFailed else error.Forbidden,
        429 => error.RateLimited,
        500...599 => error.ServiceUnavailable,
        else => error.ProtocolInvalid,
    };
}

test "outside code exchange 401 refuses the token and 403 the account" {
    try std.testing.expectEqual(error.Unauthorized, classifyStatus(401, false));
    try std.testing.expectEqual(error.Forbidden, classifyStatus(403, false));
    try std.testing.expectEqual(error.OAuthExchangeFailed, classifyStatus(401, true));
    try std.testing.expectEqual(error.OAuthExchangeFailed, classifyStatus(403, true));
}

const FakeTransport = struct {
    step: usize = 0,

    fn transport(self: *FakeTransport) Transport {
        return .{ .context = self, .perform_fn = perform, .retire_fn = retireNothing };
    }

    fn perform(
        context: *anyopaque,
        request: Request,
        response_buffer: []u8,
    ) TransportError!Response {
        const self: *FakeTransport = @ptrCast(@alignCast(context));
        const body = switch (self.step) {
            0 => blk: {
                if (request.kind != .exchange_code or request.bearer != null)
                    return error.ProtocolFailed;
                if (std.mem.indexOf(
                    u8,
                    request.body,
                    "client_id=metawork",
                ) == null) return error.ProtocolFailed;
                if (std.mem.indexOf(
                    u8,
                    request.body,
                    "redirect_uri=http%3A%2F%2Flocalhost%3A49152%2Fauth%2Fmetask%2Fcallback",
                ) == null) return error.ProtocolFailed;
                break :blk
                \\{"access_token":"access","refresh_token":"refresh","token_type":"Bearer","expires_in":3600}
                ;
            },
            1 => blk: {
                if (request.kind != .userinfo or
                    !std.mem.eql(u8, request.bearer orelse "", "access"))
                    return error.ProtocolFailed;
                break :blk
                \\{"sub":"1","email":"user@example.com","email_verified":true,"name":"Meta User","phone_number":"13800138000","client_id":"metawork","authorization_id":"auth-1"}
                ;
            },
            else => return error.ProtocolFailed,
        };
        if (body.len > response_buffer.len) return error.ResponseTooLarge;
        @memcpy(response_buffer[0..body.len], body);
        self.step += 1;
        return .{ .status = 200, .body = response_buffer[0..body.len] };
    }
};

test "login exchanges tokens before resolving a strict identity" {
    var fake: FakeTransport = .{};
    var code = try oauth.Secret.init(
        std.testing.allocator,
        "authorization-code",
    );
    defer code.deinit();
    var tokens = try exchangeAuthorizationCode(
        std.testing.allocator,
        fake.transport(),
        &code,
        "verifier",
        49152,
        100,
        null,
    );
    defer tokens.deinit();
    try std.testing.expectEqualStrings("access", tokens.access_token.view());
    try std.testing.expectEqual(@as(usize, 1), fake.step);
    const identity = try fetchIdentity(fake.transport(), tokens.access_token.view(), null);
    try std.testing.expectEqualStrings(
        "1",
        identity.accountId(),
    );
    try std.testing.expectEqualStrings(
        "Meta User",
        identity.displayName(),
    );
    try std.testing.expectEqualStrings(
        "u***@example.com",
        identity.emailHint(),
    );
    try std.testing.expectEqualStrings("138****8000", identity.phoneHint());
    try std.testing.expectEqual(@as(usize, 2), fake.step);
}

test "userinfo failure never infers a principal from the token" {
    var failing = struct {
        fn perform(
            _: *anyopaque,
            request: Request,
            output: []u8,
        ) TransportError!Response {
            if (request.kind != .userinfo) return error.ProtocolFailed;
            const body = "{}";
            @memcpy(output[0..body.len], body);
            return .{ .status = 503, .body = output[0..body.len] };
        }
    }{};
    try std.testing.expectError(
        error.ServiceUnavailable,
        fetchIdentity(
            .{ .context = &failing, .perform_fn = @TypeOf(failing).perform, .retire_fn = retireNothing },
            "access",
            null,
        ),
    );
}

test "Userinfo's picture becomes the identity's avatar version, its absence none" {
    const Userinfo = struct {
        body: []const u8,
        fn perform(context: *anyopaque, request: Request, output: []u8) TransportError!Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (request.kind != .userinfo) return error.ProtocolFailed;
            @memcpy(output[0..self.body.len], self.body);
            return .{ .status = 200, .body = output[0..self.body.len] };
        }
    };
    var with_picture: Userinfo = .{ .body =
        \\{"sub":"1","client_id":"metawork","authorization_id":"auth-1","picture":"https://www.metask-ai.com/api/oauth/avatar/0123456789abcdef0123456789abcdef"}
    };
    const identity = try fetchIdentity(.{ .context = &with_picture, .perform_fn = Userinfo.perform, .retire_fn = retireNothing }, "access", null);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", identity.avatarVersion());
    var elsewhere: Userinfo = .{ .body =
        \\{"sub":"1","client_id":"metawork","authorization_id":"auth-1","picture":"https://cdn.example.com/api/oauth/avatar/0123456789abcdef0123456789abcdef"}
    };
    const other = try fetchIdentity(.{ .context = &elsewhere, .perform_fn = Userinfo.perform, .retire_fn = retireNothing }, "access", null);
    try std.testing.expectEqualStrings("1", other.accountId());
    try std.testing.expectEqualStrings("", other.avatarVersion());
}

test "an avatar is a 200 declared as WebP; 404 and 401 say what they mean" {
    const Avatar = struct {
        status: u16,
        media_type: ?[]const u8 = "image/webp",
        body: []const u8 = "RIFF",
        fn perform(context: *anyopaque, request: Request, output: []u8) TransportError!Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (request.kind != .avatar or
                !std.mem.eql(u8, request.avatar_version orelse "", "v1") or
                !std.mem.eql(u8, request.bearer orelse "", "access") or
                !std.mem.eql(u8, request.principal orelse "", "account-1"))
                return error.ProtocolFailed;
            if (self.body.len > output.len) return error.ResponseTooLarge;
            @memcpy(output[0..self.body.len], self.body);
            return .{
                .status = self.status,
                .body = output[0..self.body.len],
                .media_type = if (self.media_type) |value| transport_api.MediaType.init(value) else null,
            };
        }
        fn fetch(self: *@This(), buffer: []u8) AvatarResponse {
            return fetchAvatar(.{ .context = self, .perform_fn = perform, .retire_fn = retireNothing }, "access", "account-1", "v1", buffer, null);
        }
    };
    var buffer: [8]u8 = undefined;
    var ok: Avatar = .{ .status = 200, .media_type = "image/webp; q=1" };
    try std.testing.expectEqualStrings("RIFF", ok.fetch(&buffer).image);
    for ([_]?[]const u8{ null, "image/png", "application/json", "image/webp-x" }) |media_type| {
        var wrong: Avatar = .{ .status = 200, .media_type = media_type };
        try std.testing.expectEqual(error.ProtocolInvalid, wrong.fetch(&buffer).failed);
    }
    var large: Avatar = .{ .status = 200, .body = "RIFF0000WEBP" };
    try std.testing.expectEqual(error.ProtocolInvalid, large.fetch(&buffer).failed);
    var missing: Avatar = .{ .status = 404, .media_type = null, .body = "" };
    try std.testing.expect(missing.fetch(&buffer) == .missing);
    var expired: Avatar = .{ .status = 401, .media_type = "application/json", .body = "{\"error\":\"invalid_token\"}" };
    var big_buffer: [64]u8 = undefined;
    try std.testing.expectEqual(contract.Unauthorized.token, expired.fetch(&big_buffer).unauthorized);
    var revoked: Avatar = .{ .status = 401, .media_type = "application/json", .body = "{\"error\":\"authorization_revoked\"}" };
    try std.testing.expectEqual(contract.Unauthorized.other, revoked.fetch(&big_buffer).unauthorized);
    var unavailable: Avatar = .{ .status = 502, .media_type = null, .body = "" };
    try std.testing.expectEqual(error.ServiceUnavailable, unavailable.fetch(&buffer).failed);
    var refused: Avatar = .{ .status = 403, .media_type = null, .body = "" };
    try std.testing.expectEqual(error.ProtocolInvalid, refused.fetch(&buffer).failed);
}

test "refresh requires and installs the rotated refresh token" {
    var previous = try oauth.Secret.init(std.testing.allocator, "old-refresh");
    defer previous.deinit();
    var fake = struct {
        fn perform(
            _: *anyopaque,
            request: Request,
            response_buffer: []u8,
        ) TransportError!Response {
            if (request.kind != .refresh_token or
                !std.mem.eql(
                    u8,
                    request.body,
                    "grant_type=refresh_token&client_id=metawork&refresh_token=old-refresh",
                ))
                return error.ProtocolFailed;
            const body =
                \\{"access_token":"new-access","refresh_token":"new-refresh","token_type":"bearer","expires_in":30}
            ;
            @memcpy(response_buffer[0..body.len], body);
            return .{ .status = 200, .body = response_buffer[0..body.len] };
        }
    }{};
    var tokens = try refreshWithToken(
        std.testing.allocator,
        .{ .context = &fake, .perform_fn = @TypeOf(fake).perform, .retire_fn = retireNothing },
        &previous,
        null,
        20,
        null,
    );
    defer tokens.deinit();
    try std.testing.expectEqualStrings("new-access", tokens.access_token.view());
    try std.testing.expectEqualStrings("new-refresh", tokens.refresh_token.view());
    try std.testing.expectEqual(@as(i64, 50), tokens.expires_at);
}

test "refresh HTTP 400 distinguishes invalid grant from request and protocol errors" {
    const Case = struct { body: []const u8, expected: ClientError };
    const cases = [_]Case{
        .{ .body = "{\"error\":\"invalid_grant\",\"error_description\":\"refresh token expired\"}", .expected = error.Unauthorized },
        .{ .body = "{\"error\":\"invalid_request\",\"error_description\":\"client_id required\"}", .expected = error.TokenRefreshFailed },
        .{ .body = "{\"error\":\"invalid_client\"}", .expected = error.ProtocolInvalid },
        .{ .body = "{\"error\":\"unauthorized_client\"}", .expected = error.TokenRefreshFailed },
        .{ .body = "{\"error\":\"unsupported_grant_type\"}", .expected = error.TokenRefreshFailed },
        .{ .body = "{\"error\":\"invalid_scope\"}", .expected = error.TokenRefreshFailed },
        .{ .body = "{\"error\":\"unknown\"}", .expected = error.ProtocolInvalid },
        .{ .body = "{\"error\":42}", .expected = error.ProtocolInvalid },
        .{ .body = "{}", .expected = error.ProtocolInvalid },
        .{ .body = "<html>Bad Request</html>", .expected = error.ProtocolInvalid },
    };
    const ErrorTransport = struct {
        body: []const u8,
        fn perform(context: *anyopaque, request: Request, output: []u8) TransportError!Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (request.kind != .refresh_token or !std.mem.eql(
                u8,
                request.body,
                "grant_type=refresh_token&client_id=metawork&refresh_token=retained-refresh",
            )) return error.ProtocolFailed;
            @memcpy(output[0..self.body.len], self.body);
            return .{ .status = 400, .body = output[0..self.body.len] };
        }
    };
    var token = try oauth.Secret.init(std.testing.allocator, "retained-refresh");
    defer token.deinit();
    for (cases) |case| {
        var transport: ErrorTransport = .{ .body = case.body };
        try std.testing.expectError(case.expected, refreshWithToken(
            std.testing.allocator,
            .{ .context = &transport, .perform_fn = ErrorTransport.perform, .retire_fn = retireNothing },
            &token,
            null,
            100,
            null,
        ));
    }
}

test "refresh and identity invalidate only exact endpoint error pairs" {
    try std.testing.expectEqual(error.TokenRefreshFailed, classifyRefreshFailure(.{ .status = 401, .body = "{\"error\":\"invalid_client\"}" }));
    try std.testing.expectEqual(error.ProtocolInvalid, classifyRefreshFailure(.{ .status = 401, .body = "{\"error\":\"invalid_grant\"}" }));
    try std.testing.expectEqual(error.ProtocolInvalid, classifyRefreshFailure(.{ .status = 403, .body = "{}" }));
    try std.testing.expectEqual(error.ServiceUnavailable, classifyRefreshFailure(.{ .status = 503, .body = "{\"error\":\"invalid_grant\"}" }));
    try std.testing.expectEqual(error.ProtocolInvalid, classifyIdentityFailure(.{ .status = 403, .body = "{\"error\":\"authorization_revoked\"}" }));
    try std.testing.expectEqual(error.Unauthorized, classifyIdentityFailure(.{ .status = 401, .body = "{\"error\":\"authorization_revoked\"}" }));
    try std.testing.expectEqual(error.Unauthorized, classifyIdentityFailure(.{ .status = 401, .body = "{\"error\":\"user_not_found\"}" }));
    try std.testing.expectEqual(error.TokenInvalid, classifyIdentityFailure(.{ .status = 401, .body = "{\"error\":\"invalid_token\"}" }));
}

test {
    _ = @import("oauth_wire_test.zig");
}
