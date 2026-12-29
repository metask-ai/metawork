//! Product Account runtime owner.
//!
//! This runtime owns only company identity authorization, OAuth credential
//! rotation, restore, cancellation, and shutdown. Provider catalogs, model
//! selection, source resolution, and their persistence belong to Models.
const std = @import("std");
const builtin = @import("builtin");
const log = @import("metawork_log_contract");
const contract = @import("metawork_account_contract");
const state_impl = @import("account_state");
const oauth = @import("account_oauth");
const metask_client = @import("metask_client");
const credential_store = @import("account_credential_store");
const ports_impl = @import("account_ports");
const loopback_impl = @import("account_loopback");
const login_attempt = @import("account_login_attempt");
const credentials_impl = @import("account_credentials_runtime");
const network_attempt = @import("account_network_attempt");
const summary_impl = @import("account_summary");
const avatar_impl = @import("account_avatar");

/// One repeating timer while a renewal is ahead. It only wakes Account; the
/// clocks decide what is due, and every event-loop turn asks them too.
const beat_timer_id: u64 = 0x4d57_4143_4354_5246;
const beat_interval_ns: u64 = 30 * std.time.ns_per_s;
/// Renew one quarter of the token's lifetime before expiry, clamped to
/// [90s, 240s]: a beat one whole interval late still renews a minute before
/// expiry, a one-hour token gets four minutes for transient retries, and
/// tokens six minutes or shorter keep the 90-second floor instead of
/// renewing back to back.
const renewal_lead_divisor: i64 = 4;
const renewal_lead_min_seconds: i64 = 90;
const renewal_lead_max_seconds: i64 = 240;
/// Keeps a token with a very short lifetime from renewing back to back.
const renewal_min_age_seconds: i64 = 30;
const renewal_retry_seconds: i64 = 30;
/// A token is inspected for this long beyond the latest moment it can end: the
/// boot clock reads whole seconds, and the gateway has a clock of its own.
const masked_margin_seconds: i64 = 60;
/// A stored login is confirmed again and again, ever less often, until it is
/// confirmed or disproved, or someone signs in instead.
const confirm_delays_seconds = [_]i64{ 30, 60, 120, 300 };
/// A 401 renews or verifies at most once in this interval, whichever it is.
const unauthorized_interval_seconds: i64 = 60;
/// The window coming to the front asks Userinfo again only once this long
/// has passed since an identity was last loaded: a profile changed on the
/// website shows on return, and switching windows back and forth costs at
/// most one request a minute.
const profile_refresh_seconds: i64 = 60;

fn failureOrigin(code: contract.ErrorCode) ?log.Origin {
    return switch (code) {
        .none => null,
        .user_cancelled => .user,
        .oauth_callback_rejected, .oauth_exchange_failed, .metask_unauthorized, .metask_token_invalid, .metask_rate_limited, .metask_service_unavailable, .metask_protocol_invalid, .metask_platform_unsupported => .external_service,
        .deadline_exceeded, .oauth_browser_open_failed, .oauth_bind_failed => .environment,
        // The person's credential store: locked, or refusing MetaWork.
        .credential_store_read_locked, .credential_store_write_locked, .credential_store_delete_locked, .credential_store_read_denied, .credential_store_write_denied, .credential_store_delete_denied => .environment,
        .invalid_state, .operation_in_progress, .credential_store_read_failed, .credential_store_write_failed, .credential_store_delete_failed, .refresh_schedule_failed, .local_resource_exhausted, .generation_mismatch, .recovery_state_invalid => .internal,
        .token_refresh_failed, .account_operation_failed => .unknown,
    };
}

const Renewal = enum { keep, reset, token, retry_fixed, retry_backoff };
const AttemptAction = enum {
    begin_login,
    cancel_operation,
    retry_refresh,
    refresh_summary,
    open_recharge,
    open_account_page,
    open_membership,
    logout,
    refresh_token,
    load_identity,

    fn command(action: contract.AccountCommand) AttemptAction {
        return switch (action) {
            inline else => |tag| @field(AttemptAction, @tagName(tag)),
        };
    }
};

const AttemptLog = struct {
    seq: u64,
    start: std.Io.Clock.Timestamp,
    action: AttemptAction,

    fn finish(self: AttemptLog, runtime: *Runtime, code: contract.ErrorCode, renewal: Renewal, http: metask_client.Observation) void {
        const sink = runtime.log_sink orelse return;
        const outcome = Runtime.attemptOutcome(code);
        const level: log.Level = switch (outcome) {
            .succeeded, .cancelled => .info,
            .failed => if (renewal == .retry_fixed or renewal == .retry_backoff) .warn else .@"error",
        };
        sink.record(level, .@"account.attempt_finished", .{
            .attempt_seq = self.seq,
            .action = self.action,
            .outcome = outcome,
            .error_code = code,
            .origin = failureOrigin(code),
            .renewal = renewal,
            .http_request = http.http_request,
            .http_status = http.http_status,
            .request_id = http.request_id,
            .duration_ms = self.start.untilNow(runtime.io).raw.toMilliseconds(),
        });
    }
};

const Moment = credentials_impl.Moment;

fn reached(moment: Moment, platform: ports_impl.Platform) bool {
    return moment.reached(platform.wall_clock.nowUnixSeconds(), platform.boot_clock.nowSeconds());
}

/// One request for a part of the summary: the usage history or the VIP
/// level. Each has its own job, so neither waits for the other or fails with
/// it.
const SummaryJob = struct {
    const Part = union(enum) {
        history: struct {
            attempt_id: u64,
            synced_at_unix_ms: summary_impl.Decimal,
            range: ?summary_impl.HistoryRange,
        },
        vip_level,
    };
    const Answer = union(enum) {
        history: summary_impl.Completion,
        vip_level: summary_impl.VipLevelOutcome,
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    transport: metask_client.Transport,
    wake: WakeSink,
    part: Part,
    lease: contract.OwnedAuthorizationLease,
    lease_active: bool = true,
    http: metask_client.Observation = .{},
    /// The credential generation it asked with.
    generation: u64,
    cancellation: metask_client.Cancellation,
    answer: ?Answer = null,
    finished: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    next: ?*SummaryJob = null,

    fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        transport: metask_client.Transport,
        wake: WakeSink,
        part: Part,
        lease: *contract.OwnedAuthorizationLease,
    ) std.mem.Allocator.Error!*SummaryJob {
        const self = try allocator.create(SummaryJob);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .transport = transport,
            .wake = wake,
            .part = part,
            .generation = lease.authorization_generation,
            .lease = lease.take(),
            .cancellation = metask_client.Cancellation.init(io),
        };
        return self;
    }

    fn start(self: *SummaryJob) std.Thread.SpawnError!void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *SummaryJob) void {
        defer {
            self.lease.deinit();
            self.lease_active = false;
            self.finished.store(true, .release);
            self.wake.notify();
        }
        const deadline = std.Io.Clock.Timestamp.fromNow(self.io, .{
            .raw = .fromSeconds(30),
            .clock = .boot,
        });
        const control: metask_client.RequestControl = .{
            .cancellation = &self.cancellation,
            .deadline = deadline,
            .observation = &self.http,
        };
        const history = switch (self.part) {
            .history => |history| history,
            .vip_level => {
                self.answer = .{ .vip_level = if (metask_client.fetchVipLevel(
                    self.transport,
                    self.lease.access_token,
                    self.lease.principal_ref,
                    control,
                )) |level| .{ .succeeded = level } else |err| .{ .failed = metask_client.errorCode(err) } };
                return;
            },
        };
        var completion: summary_impl.Completion = .{
            .attempt_id = history.attempt_id,
            .principal_ref_len = self.lease.principal_ref.len,
            .synced_at_unix_ms = history.synced_at_unix_ms,
            .history = .not_requested,
        };
        @memcpy(
            completion.principal_ref[0..self.lease.principal_ref.len],
            self.lease.principal_ref,
        );
        completion.history = if (history.range) |range|
            if (metask_client.fetchUsageHistory(
                self.transport,
                self.lease.access_token,
                self.lease.principal_ref,
                range,
                control,
            )) |data|
                .{ .succeeded = data }
            else |err|
                .{ .failed = metask_client.errorCode(err) }
        else
            .{ .failed = .account_operation_failed };
        self.answer = .{ .history = completion };
    }

    fn cancel(self: *SummaryJob) void {
        self.cancellation.cancel();
    }

    fn join(self: *SummaryJob) void {
        const thread = self.thread orelse return;
        thread.join();
        self.thread = null;
    }

    fn deinit(self: *SummaryJob) void {
        std.debug.assert(self.thread == null);
        if (self.lease_active) self.lease.deinit();
        const allocator = self.allocator;
        self.* = undefined;
        allocator.destroy(self);
    }
};

/// One download of the signed-in account's picture, with the access token
/// that read its version. Its bytes reach the main thread in `outcome`.
const AvatarJob = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: metask_client.Transport,
    wake: WakeSink,
    /// The avatar State's download it is.
    id: u64,
    version: [contract.Limits.avatar_version_bytes]u8 = undefined,
    version_len: usize,
    lease: contract.OwnedAuthorizationLease,
    lease_active: bool = true,
    /// The credential generation it asked with.
    generation: u64,
    http: metask_client.Observation = .{},
    cancellation: metask_client.Cancellation,
    outcome: ?avatar_impl.Outcome = null,
    finished: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    next: ?*AvatarJob = null,

    fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        transport: metask_client.Transport,
        wake: WakeSink,
        id: u64,
        version: []const u8,
        lease: *contract.OwnedAuthorizationLease,
    ) std.mem.Allocator.Error!*AvatarJob {
        const self = try allocator.create(AvatarJob);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .transport = transport,
            .wake = wake,
            .id = id,
            .version_len = version.len,
            .generation = lease.authorization_generation,
            .lease = lease.take(),
            .cancellation = metask_client.Cancellation.init(io),
        };
        @memcpy(self.version[0..version.len], version);
        return self;
    }

    fn start(self: *AvatarJob) std.Thread.SpawnError!void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *AvatarJob) void {
        defer {
            self.lease.deinit();
            self.lease_active = false;
            self.finished.store(true, .release);
            self.wake.notify();
        }
        const control: metask_client.RequestControl = .{
            .cancellation = &self.cancellation,
            .deadline = std.Io.Clock.Timestamp.fromNow(self.io, .{ .raw = .fromSeconds(30), .clock = .boot }),
            .observation = &self.http,
        };
        // One byte past the limit tells a picture at the limit from a larger one.
        var storage: [contract.Limits.avatar_bytes + 1]u8 = undefined;
        self.outcome = switch (metask_client.fetchAvatar(
            self.transport,
            self.lease.access_token,
            self.lease.principal_ref,
            self.version[0..self.version_len],
            &storage,
            control,
        )) {
            .image => |body| if (avatar_impl.check(body)) |image| ready: {
                const bytes = self.allocator.dupe(u8, body) catch break :ready .{ .failed = .local_resource_exhausted };
                break :ready .{ .ready = .{ .bytes = bytes, .image = image } };
            } else .{ .failed = .metask_protocol_invalid },
            .missing => .missing,
            .unauthorized => |kind| .{ .unauthorized = kind },
            .failed => |err| .{ .failed = metask_client.errorCode(err) },
        };
    }

    fn cancel(self: *AvatarJob) void {
        self.cancellation.cancel();
    }

    fn join(self: *AvatarJob) void {
        const thread = self.thread orelse return;
        thread.join();
        self.thread = null;
    }

    fn deinit(self: *AvatarJob) void {
        std.debug.assert(self.thread == null);
        if (self.lease_active) self.lease.deinit();
        if (self.outcome) |outcome| switch (outcome) {
            .ready => |value| self.allocator.free(value.bytes),
            .missing, .unauthorized, .failed => {},
        };
        const allocator = self.allocator;
        self.* = undefined;
        allocator.destroy(self);
    }
};

pub const WakeSink = struct {
    context: *anyopaque,
    notify_fn: *const fn (context: *anyopaque) void,

    fn notify(self: WakeSink) void {
        self.notify_fn(self.context);
    }
};

const EffectQueue = struct {
    entry: ?Entry = null,

    const Entry = struct {
        attempt_id: ?u64,
        effect: state_impl.Effect,
        login_exchange: ?login_attempt.CallbackExchangeInput = null,

        fn deinit(self: *Entry) void {
            if (self.login_exchange) |*input| input.deinit();
            self.login_exchange = null;
        }
    };

    fn submit(
        self: *EffectQueue,
        attempt_id: ?u64,
        effect: state_impl.Effect,
        login_exchange: *?login_attempt.CallbackExchangeInput,
    ) bool {
        std.debug.assert((effect == .exchange_login) == (login_exchange.* != null));
        if (self.entry != null) return false;
        self.entry = .{
            .attempt_id = attempt_id,
            .effect = effect,
            .login_exchange = if (login_exchange.*) |*input| input.take() else null,
        };
        login_exchange.* = null;
        return true;
    }

    fn take(self: *EffectQueue) ?Entry {
        const entry = self.entry;
        self.entry = null;
        return entry;
    }
};

const Effects = struct {
    const TokenAnswer = struct {
        attempt_id: u64,
        /// Null once its owner took it.
        grant: ?*credentials_impl.Grant,
    };

    const MailboxResult = union(enum) {
        login_callback: struct {
            attempt_id: u64,
            result: login_attempt.WorkerResult,
        },
        login_exchange: TokenAnswer,
        refresh: TokenAnswer,
        completion: state_impl.WorkerCompletion,

        fn deinit(self: *MailboxResult) void {
            switch (self.*) {
                .login_callback => |*entry| entry.result.deinit(),
                .login_exchange, .refresh => |*entry| if (entry.grant) |grant| grant.destroy(),
                .completion => |*completion| completion.deinit(),
            }
        }

        fn attemptId(self: *const MailboxResult) u64 {
            return switch (self.*) {
                .login_callback => |entry| entry.attempt_id,
                .login_exchange, .refresh => |entry| entry.attempt_id,
                .completion => |completion| completion.attempt_id,
            };
        }
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    wake: WakeSink,
    transport: metask_client.Transport,
    loopback_endpoint: loopback_impl.Endpoint,
    queue: EffectQueue = .{},
    mailbox_mutex: std.Io.Mutex = .init,
    mailbox: ?MailboxResult = null,
    login_attempt: login_attempt.LoginAttempt = .{},
    login_active: bool = false,
    /// The network worker whose result is awaited. Heap owned, so one given
    /// up on can outlive the next one started.
    network: ?*network_attempt.NetworkAttempt = null,
    /// Network workers given up on: told to cancel and never waited for.
    /// Each result is discarded when it comes, and each is joined once its
    /// thread is done. Linked through the attempts; changed under the
    /// mailbox lock.
    abandoned: ?*network_attempt.NetworkAttempt = null,
    mailbox_collision: bool = false,
    /// Set under the mailbox lock once nothing may be woken any more: every
    /// result published after it is only destroyed.
    detached: bool = false,

    fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        transport: metask_client.Transport,
        loopback_endpoint: loopback_impl.Endpoint,
        wake: WakeSink,
    ) Effects {
        return .{
            .allocator = allocator,
            .io = io,
            .transport = transport,
            .loopback_endpoint = loopback_endpoint,
            .wake = wake,
        };
    }

    /// Wakes the main thread unless nothing may be woken any more. Workers
    /// other than these attempts (the summary job) wake through it too.
    fn workerWake(self: *Effects) WakeSink {
        return .{ .context = self, .notify_fn = notifyUnlessDetached };
    }

    fn notifyUnlessDetached(context: *anyopaque) void {
        const self: *Effects = @ptrCast(@alignCast(context));
        self.lockMailbox();
        defer self.unlockMailbox();
        if (!self.detached) self.wake.notify();
    }

    fn loginSink(self: *Effects) login_attempt.ResultSink {
        return .{ .context = self, .publish_fn = publishLoginResult };
    }

    fn publishLoginResult(
        context: *anyopaque,
        attempt_id: u64,
        result: *login_attempt.WorkerResult,
    ) bool {
        const self: *Effects = @ptrCast(@alignCast(context));
        self.lockMailbox();
        defer self.unlockMailbox();
        if (self.detached) return false;
        if (self.mailbox != null) {
            self.mailbox_collision = true;
            return false;
        }
        self.mailbox = .{ .login_callback = .{
            .attempt_id = attempt_id,
            .result = result.take(),
        } };
        self.wake.notify();
        return true;
    }

    fn networkSink(self: *Effects) network_attempt.ResultSink {
        return .{ .context = self, .publish_fn = publishNetworkResult };
    }

    fn publishNetworkResult(
        context: *anyopaque,
        attempt_id: u64,
        result: *network_attempt.Result,
    ) bool {
        const self: *Effects = @ptrCast(@alignCast(context));
        self.lockMailbox();
        defer self.unlockMailbox();
        if (self.detached) return false;
        // A worker given up on only says it is done, so it can be joined.
        var next = self.abandoned;
        while (next) |entry| : (next = entry.next_abandoned) if (entry.attempt_id == attempt_id) {
            self.wake.notify();
            return false;
        };
        if (self.mailbox != null) {
            self.mailbox_collision = true;
            return false;
        }
        self.mailbox = switch (result.take()) {
            .login => |grant| .{ .login_exchange = .{ .attempt_id = attempt_id, .grant = grant } },
            .refresh => |grant| .{ .refresh = .{ .attempt_id = attempt_id, .grant = grant } },
            .completion => |completion| .{ .completion = completion },
            .consumed => return false,
        };
        self.wake.notify();
        return true;
    }

    fn publishCompletion(
        self: *Effects,
        completion_value: state_impl.WorkerCompletion,
    ) void {
        var completion = completion_value;
        self.lockMailbox();
        defer self.unlockMailbox();
        if (self.detached) return completion.deinit();
        if (self.mailbox != null) {
            completion.deinit();
            self.mailbox_collision = true;
            return;
        }
        self.mailbox = .{ .completion = completion };
        self.wake.notify();
    }

    fn takeMailbox(self: *Effects) ?MailboxResult {
        self.lockMailbox();
        defer self.unlockMailbox();
        const result = self.mailbox;
        self.mailbox = null;
        return result;
    }

    fn takeCollision(self: *Effects) bool {
        self.lockMailbox();
        defer self.unlockMailbox();
        const collision = self.mailbox_collision;
        self.mailbox_collision = false;
        return collision;
    }

    fn startLogin(
        self: *Effects,
        attempt_id: u64,
        authorization_url: ports_impl.AuthorizationUrl,
    ) void {
        std.debug.assert(!self.login_active);
        self.login_attempt.start(
            self.allocator,
            self.io,
            self.loopback_endpoint,
            attempt_id,
            self.loginSink(),
        ) catch |err| {
            self.publishCompletion(.{
                .attempt_id = attempt_id,
                .payload = .{ .failed = .fromCode(loginStartError(err)) },
            });
            return;
        };
        self.login_active = true;
        authorization_url.open(
            self.login_attempt.authorizationUrl(),
        ) catch self.failLoginAttempt(
            attempt_id,
            .oauth_browser_open_failed,
        );
    }

    fn startRequest(
        self: *Effects,
        attempt_id: u64,
        work_value: network_attempt.Work,
        now_unix_seconds: i64,
    ) void {
        var work = work_value;
        const refreshing = work == .refresh;
        std.debug.assert(self.network == null);
        const attempt = self.allocator.create(network_attempt.NetworkAttempt) catch {
            work.deinit();
            return self.publishCompletion(.{
                .attempt_id = attempt_id,
                .payload = .{ .failed = .{ .error_code = .local_resource_exhausted, .refresh_not_consumed = refreshing } },
            });
        };
        attempt.* = .{};
        attempt.start(
            self.io,
            attempt_id,
            self.transport,
            work,
            self.networkSink(),
            now_unix_seconds,
        ) catch {
            self.allocator.destroy(attempt);
            return self.publishCompletion(.{
                .attempt_id = attempt_id,
                .payload = .{ .failed = .{ .error_code = .local_resource_exhausted, .refresh_not_consumed = refreshing } },
            });
        };
        self.network = attempt;
    }

    fn failLoginAttempt(
        self: *Effects,
        attempt_id: u64,
        error_code: contract.ErrorCode,
    ) void {
        if (self.login_active) {
            self.login_attempt.cancel();
            self.joinLogin();
        }
        if (self.takeMailbox()) |value| {
            var stale = value;
            stale.deinit();
        }
        self.publishCompletion(.{
            .attempt_id = attempt_id,
            .payload = .{ .failed = .fromCode(error_code) },
        });
    }

    /// Gives up the worker of an attempt without waiting for it. A browser
    /// callback wait ends at once when told to, so it is joined here; a
    /// network request may wait on DNS that no cancel reaches, so it is only
    /// told to cancel and set aside. Either way its result is discarded.
    fn abandon(self: *Effects, attempt_id: u64) void {
        if (self.login_active and self.login_attempt.matches(attempt_id)) {
            self.login_attempt.cancel();
            self.joinLogin();
            return self.discardMailbox(attempt_id);
        }
        const attempt = self.network orelse return self.discardMailbox(attempt_id);
        if (attempt.attempt_id != attempt_id) return self.discardMailbox(attempt_id);
        self.network = null;
        attempt.cancel();
        self.lockMailbox();
        defer self.unlockMailbox();
        attempt.next_abandoned = self.abandoned;
        self.abandoned = attempt;
        if (self.mailbox) |*published| if (published.attemptId() == attempt_id) {
            published.deinit();
            self.mailbox = null;
        };
        self.mailbox_collision = false;
    }

    fn discardMailbox(self: *Effects, attempt_id: u64) void {
        self.lockMailbox();
        defer self.unlockMailbox();
        if (self.mailbox) |*published| if (published.attemptId() == attempt_id) {
            published.deinit();
            self.mailbox = null;
        };
        self.mailbox_collision = false;
    }

    /// Joins every worker given up on whose thread is done, whether or not
    /// it published. True when one was.
    fn reapAbandoned(self: *Effects) bool {
        var reaped = false;
        while (true) {
            self.lockMailbox();
            var link = &self.abandoned;
            const done = while (link.*) |entry| {
                if (entry.done.load(.acquire) != 0) {
                    link.* = entry.next_abandoned;
                    break entry;
                }
                link = &entry.next_abandoned;
            } else null;
            self.unlockMailbox();
            const attempt = done orelse return reaped;
            attempt.join();
            self.destroyNetwork(attempt);
            reaped = true;
        }
    }

    /// Closing: what ends when told to is joined; a request still underway
    /// is given up like any other and left to finish, and what is done by
    /// now is joined. Nothing here waits on DNS.
    fn endForClosing(self: *Effects) void {
        self.endLogin();
        if (self.network) |attempt| {
            if (attempt.done.load(.acquire) != 0) {
                attempt.join();
                self.destroyNetwork(attempt);
                self.network = null;
            } else self.abandon(attempt.attempt_id);
        }
        _ = self.reapAbandoned();
        if (self.takeMailbox()) |value| {
            var discarded = value;
            discarded.deinit();
        }
        _ = self.takeCollision();
    }

    fn destroyNetwork(self: *Effects, attempt: *network_attempt.NetworkAttempt) void {
        attempt.deinit();
        self.allocator.destroy(attempt);
    }

    fn networkRefreshing(self: *const Effects) bool {
        const attempt = self.network orelse return false;
        return attempt.refreshing();
    }

    /// A callback wait ends at once when told to, so it is joined.
    fn endLogin(self: *Effects) void {
        if (!self.login_active) return;
        self.login_attempt.cancel();
        self.joinLogin();
    }

    /// Nothing may be woken any more.
    fn detach(self: *Effects) void {
        self.lockMailbox();
        defer self.unlockMailbox();
        self.detached = true;
    }

    fn joinLogin(self: *Effects) void {
        if (!self.login_active) return;
        self.login_attempt.join();
        self.login_attempt.deinit();
        self.login_active = false;
    }

    fn joinNetwork(self: *Effects, attempt_id: u64, http: *metask_client.Observation) void {
        const attempt = self.network orelse return;
        if (attempt.attempt_id != attempt_id) return;
        attempt.join();
        http.* = attempt.http;
        self.destroyNetwork(attempt);
        self.network = null;
    }

    fn cancelJoinAndDiscard(self: *Effects) void {
        if (self.login_active) {
            self.login_attempt.cancel();
            self.joinLogin();
        }
        if (self.network) |attempt| {
            attempt.cancel();
            attempt.join();
            self.destroyNetwork(attempt);
            self.network = null;
        }
        while (self.abandoned) |attempt| {
            self.abandoned = attempt.next_abandoned;
            attempt.cancel();
            attempt.join();
            self.destroyNetwork(attempt);
        }
        if (self.takeMailbox()) |value| {
            var discarded = value;
            discarded.deinit();
        }
        _ = self.takeCollision();
    }

    fn deinit(self: *Effects) void {
        self.cancelJoinAndDiscard();
        std.debug.assert(self.queue.entry == null);
        self.* = undefined;
    }

    fn lockMailbox(self: *Effects) void {
        self.mailbox_mutex.lockUncancelable(self.io);
    }

    fn unlockMailbox(self: *Effects) void {
        self.mailbox_mutex.unlock(self.io);
    }
};

/// Revokes a refresh token that was deleted, on its own thread: one signed
/// out of, or one a login that cannot renew any more left. It is told to
/// cancel and never waited for, and only the log says when it failed.
const RevokeJob = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: metask_client.Transport,
    wake: WakeSink,
    token: oauth.Secret,
    cancellation: metask_client.Cancellation,
    finished: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    next: ?*RevokeJob = null,
    log_sink: ?log.Sink,

    fn run(self: *RevokeJob) void {
        defer {
            self.finished.store(true, .release);
            self.wake.notify();
        }
        const control: metask_client.RequestControl = .{
            .cancellation = &self.cancellation,
            .deadline = std.Io.Clock.Timestamp.fromNow(self.io, .{ .raw = .fromSeconds(5), .clock = .boot }),
        };
        metask_client.revokeRefreshToken(self.transport, &self.token, control) catch |err|
            recordFailure(self.log_sink, err, failureOrigin(metask_client.errorCode(err)).?);
    }

    fn recordFailure(sink: ?log.Sink, reason: anyerror, origin: log.Origin) void {
        if (sink) |output| output.record(if (reason == error.Cancelled) .info else .@"error", .@"account.revoke_failed", .{ .reason = reason, .origin = origin });
    }

    fn join(self: *RevokeJob) void {
        const thread = self.thread orelse return;
        thread.join();
        self.thread = null;
    }

    fn destroy(self: *RevokeJob) void {
        std.debug.assert(self.thread == null);
        self.token.deinit();
        self.allocator.destroy(self);
    }
};

pub const Prepared = struct {
    transition: state_impl.PreparedTransition,
    login_exchange: ?login_attempt.CallbackExchangeInput = null,
    /// What the commit installs. Its refresh token is stored by now, so a
    /// prepared grant is committed unless the process is closing.
    grant: ?*credentials_impl.Grant = null,
    /// Set by the commit: it installed or ended an access token.
    token_changed: bool = false,
    refresh_after_commit: bool = false,
    /// What the commit makes of the next renewal.
    renewal: Renewal = .keep,
    // Verification may deliberately keep an earlier error in the published view.
    result_code: ?contract.ErrorCode = null,
    /// A deleted refresh token the commit revokes.
    revoke: ?oauth.Secret = null,
    /// The person signed out, whatever the store answered.
    logged_out: bool = false,
    /// Userinfo answered for the login this commit verifies.
    identity_loaded: bool = false,

    pub fn attemptId(self: *const Prepared) ?u64 {
        return self.transition.attempt_id;
    }

    pub fn finishesAttempt(self: *const Prepared) bool {
        return self.transition.finishesAttempt();
    }

    pub fn deinit(self: *Prepared) void {
        if (self.login_exchange) |*input| input.deinit();
        self.login_exchange = null;
        if (self.grant) |grant| grant.destroy();
        self.grant = null;
        if (self.revoke) |*token| token.deinit();
        self.revoke = null;
        self.transition.deinit();
        self.refresh_after_commit = false;
    }
};

pub const AttemptDisposition = enum {
    starts,
    continues,
    finishes,
    /// Gives one attempt up for the one it starts, as a sign-in replaces an
    /// identity request.
    replaces,
    no_attempt,
};

pub const PrepareResult = union(enum) {
    prepared: Prepared,
    rejected: contract.ErrorCode,
    ignored_stale,
};

pub const SummaryRefreshResult = struct {
    result: contract.AccountCommandResult,
    changed: bool,
};

pub const Runtime = struct {
    log_sink: ?log.Sink = null,
    next_log_seq: u64 = 1,
    operation_log: ?AttemptLog = null,
    operation_http: metask_client.Observation = .{},
    allocator: std.mem.Allocator,
    io: std.Io,
    main_thread_id: std.Thread.Id,
    account: state_impl.Account = .initRestoring(),
    effects: Effects,
    platform: ?ports_impl.Platform = null,
    credentials: credentials_impl.Credentials = .{},
    summary: summary_impl.State = .{},
    summary_job: ?*SummaryJob = null,
    /// The VIP level's own request, begun with the history's.
    vip_level_job: ?*SummaryJob = null,
    /// Summary jobs told to cancel and not waited for; each is joined once it
    /// has finished.
    retired_summaries: ?*SummaryJob = null,
    /// The signed-in account's picture, in memory only.
    avatar: avatar_impl.State,
    avatar_job: ?*AvatarJob = null,
    /// Avatar downloads told to cancel and not waited for.
    retired_avatars: ?*AvatarJob = null,
    /// A picture Metask no longer had asked Userinfo again once already: a
    /// second one shows the neutral picture rather than ask again.
    avatar_refetched: bool = false,
    /// Identities Userinfo answered so far.
    identity_loads: u64 = 0,
    /// When Userinfo last answered, in boot seconds.
    identity_loaded_at: ?i64 = null,
    /// A verified login is to be asked who it is once Account is idle: the
    /// window came to the front, or its picture was gone.
    profile_refresh: bool = false,
    /// The account page was opened from here: the next time the window comes
    /// to the front, Userinfo is asked whatever the interval.
    profile_page_opened: bool = false,
    /// Revocations, newest first. Only the newest is still wanted; each is
    /// joined once it has finished.
    revokes: ?*RevokeJob = null,
    /// The person's own latest command, and what came of it.
    attempt: ?struct {
        id: u64,
        action: contract.AccountCommand,
        trace: AttemptLog,
        outcome: ?contract.AccountAttempt.Outcome = null,
        error_code: contract.ErrorCode = .none,
        safe_diagnostic: [contract.Limits.safe_diagnostic_bytes]u8 = undefined,
        safe_diagnostic_len: usize = 0,
        /// The operation underway when the command came, which is not its.
        before: ?u64 = null,
        /// The operation its own commit started, once that commit is in.
        started: ?u64 = null,
        committed: bool = false,
    } = null,
    /// Receipts for the person's commands, Account's and the summary's alike.
    next_receipt: u64 = 1,
    /// The token request underway: the clocks when it was issued (no wall
    /// clock before 1970), and whether the marker of the refresh token it
    /// sends is stored.
    request: struct { wall: ?i64 = null, boot: i64 = 0, marked: bool = false } = .{},
    /// When the next renewal is due. Null keeps every automatic one off.
    renew_at: ?Moment = null,
    /// `renew_at` waits out a failure, which an ended token does not cut short.
    retrying: bool = false,
    beat_running: bool = false,
    /// Consecutive failures that reached the server or the store; each waits
    /// longer than the last. A request that never left waits the first wait.
    confirm_failures: usize = 0,
    confirm_ended_boot: i64 = 0,
    /// Advances each time a confirmation has a result.
    renewal_epoch: u64 = 0,
    /// How long closing waits for a renewal underway, from when it begins to.
    close_wait: std.Io.Duration = .fromSeconds(2),
    /// The strongest Metask 401 reported on the current token and not acted
    /// on yet.
    unauthorized: ?struct { generation: u64, kind: contract.Unauthorized } = null,
    /// The generation a 401 renewed already: each is renewed once for one.
    unauthorized_renewed: u64 = 0,
    /// When a 401 last started a renewal or a verification, in boot seconds.
    unauthorized_acted: ?i64 = null,
    /// Userinfo refused a held login's access token: its next confirmation
    /// renews the token instead of asking again.
    renew_next: bool = false,
    stopping: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        main_thread_id: std.Thread.Id,
        transport: metask_client.Transport,
        loopback_endpoint: loopback_impl.Endpoint,
        wake: WakeSink,
    ) Runtime {
        return .{
            .allocator = allocator,
            .io = io,
            .main_thread_id = main_thread_id,
            .effects = .init(allocator, io, transport, loopback_endpoint, wake),
            .avatar = .init(allocator),
        };
    }

    pub fn deinit(self: *Runtime) void {
        self.assertMainThread();
        std.debug.assert(self.platform == null);
        self.cancelSummaryJob();
        while (self.retired_summaries) |job| {
            self.retired_summaries = job.next;
            job.join();
            job.deinit();
        }
        self.cancelAvatarJob();
        while (self.retired_avatars) |job| {
            self.retired_avatars = job.next;
            job.join();
            job.deinit();
        }
        self.avatar.deinit();
        while (self.revokes) |job| {
            self.revokes = job.next;
            job.cancellation.cancel();
            job.join();
            job.destroy();
        }
        self.effects.deinit();
        self.credentials.deinit();
        self.* = undefined;
    }

    pub fn prepareStart(self: *Runtime, platform: ports_impl.Platform) Prepared {
        self.assertMainThread();
        std.debug.assert(self.platform == null);
        self.platform = platform;
        return self.prepareRestore();
    }

    pub fn prepareAutomationStart(self: *Runtime) Prepared {
        self.assertMainThread();
        var restored: state_impl.RestoreResult = .{ .signed_out = {} };
        return preparedFromState(self.account.prepareRestore(&restored));
    }

    pub fn prepareStartUnavailable(self: *Runtime) Prepared {
        self.assertMainThread();
        // No store to read again: only a sign-in, once one exists, can follow.
        return self.preparedSignedOutRestoreFailure(.credential_store_read_failed, false);
    }

    fn startLog(self: *Runtime, action: AttemptAction) AttemptLog {
        const seq = self.next_log_seq;
        self.next_log_seq +%= 1;
        return .{ .seq = seq, .start = .now(self.io, .awake), .action = action };
    }

    /// Opens the person's attempt for a command about to be committed and
    /// returns its receipt; `attempt_before` puts back the one it replaced
    /// if the commit is refused.
    pub fn beginAttempt(self: *Runtime, action: contract.AccountCommand) u64 {
        self.assertMainThread();
        const id = self.next_receipt;
        self.next_receipt +%= 1;
        if (self.next_receipt == 0) self.next_receipt = 1;
        self.attempt = .{ .id = id, .action = action, .trace = self.startLog(.command(action)), .before = self.account.activeAttempt() };
        return id;
    }

    pub fn attemptBefore(self: *Runtime) @TypeOf(self.attempt) {
        return self.attempt;
    }

    pub fn restoreAttempt(self: *Runtime, previous: @TypeOf(self.attempt)) void {
        self.attempt = previous;
    }

    /// What the failure an attempt ended with makes of it.
    /// A background summary refresh that failed. The balance on screen is
    /// then stale or unavailable, and nothing else says why.
    fn recordBackgroundRefreshFailure(self: *const Runtime, code: contract.ErrorCode, http: metask_client.Observation) void {
        self.recordBackgroundFailure(.refresh_summary, code, http);
    }

    /// Background work no one asked for that failed: the summary's refresh,
    /// the VIP level and the picture's download. Nothing on screen says why.
    fn recordBackgroundFailure(self: *const Runtime, operation: Operation, code: contract.ErrorCode, http: metask_client.Observation) void {
        switch (attemptOutcome(code)) {
            .succeeded, .cancelled => return,
            .failed => if (code == .metask_unauthorized) return,
        }
        const sink = self.log_sink orelse return;
        sink.record(.warn, .@"account.operation_failed", .{
            .operation = operation,
            .reason = code,
            .origin = failureOrigin(code),
            .http_request = http.http_request,
            .http_status = http.http_status,
            .request_id = http.request_id,
        });
    }

    /// What Account names in a failure record that has no attempt of its own.
    const Operation = enum { open_recharge, open_account_page, open_membership, refresh_summary, load_vip_level, load_avatar };

    fn attemptOutcome(error_code: contract.ErrorCode) contract.AccountAttempt.Outcome {
        return switch (error_code) {
            .none => .succeeded,
            .user_cancelled => .cancelled,
            else => .failed,
        };
    }

    /// The person's attempt settles once what its own commit started has
    /// ended (a sign-in, once nothing signs in): what Account shows then is
    /// its result. An operation that was already underway is not its.
    fn settleAttempt(self: *Runtime) void {
        const attempt = if (self.attempt) |*value| value else return;
        if (attempt.outcome != null or attempt.action == .refresh_summary) return;
        const active = self.account.activeAttempt();
        if (!attempt.committed) {
            attempt.committed = true;
            if (active != null and active != attempt.before) attempt.started = active;
        }
        // A sign-in that waited for the operation before it starts later.
        if (attempt.action == .begin_login and attempt.started == null and self.account.signingIn())
            attempt.started = active;
        if (attempt.started != null and active == attempt.started) return;
        if (attempt.action == .begin_login and self.account.loginWaiting()) return;
        // Withdrawing a sign-in that waited leaves an older failure in view;
        // it is not the cancellation's.
        if (attempt.action == .cancel_operation) {
            attempt.error_code = .user_cancelled;
            attempt.outcome = .cancelled;
            return;
        }
        const shown = self.account.view();
        attempt.error_code = shown.error_code;
        attempt.outcome = attemptOutcome(shown.error_code);
        attempt.safe_diagnostic_len = @min(shown.safe_diagnostic.len, attempt.safe_diagnostic.len);
        @memcpy(attempt.safe_diagnostic[0..attempt.safe_diagnostic_len], shown.safe_diagnostic[0..attempt.safe_diagnostic_len]);
    }

    pub fn prepareCommand(
        self: *Runtime,
        command: contract.AccountCommand,
    ) PrepareResult {
        self.assertMainThread();
        if (self.stopping) return .{ .rejected = .invalid_state };
        if (command == .retry_refresh) return self.prepareRetryRefresh();
        if (command == .logout) return self.prepareLogout();
        if (command == .refresh_summary) return .{ .rejected = .invalid_state };
        return wrapPrepareResult(self.account.prepareCommand(command));
    }

    pub fn ownsTimer(timer_id: u64) bool {
        return timer_id == beat_timer_id;
    }

    /// What the clocks, and a sign-in that waited, ask of Account now. Every
    /// wake may call it: it commits nothing itself, and answers null until
    /// something is due.
    pub fn prepareDue(self: *Runtime) ?Prepared {
        self.assertMainThread();
        if (self.stopping) return null;
        // A sign-in that waited for the operation begins once it ended.
        if (self.account.loginWaiting() and self.account.activeAttempt() == null)
            return preparedFromState(self.account.prepareWaitingLogin());
        const renew_at = self.renew_at orelse return null;
        const platform = self.platform orelse return null;
        const beating = self.keepBeat(platform);
        if (self.account.activeAttempt() != null) return null;
        // Its own failure is on display already, and unlike a renewal it is
        // waited for even while no clock reads.
        if (self.account.confirming())
            return if (reached(renew_at, platform)) preparedFromState(self.prepareConfirmation(platform)) else null;
        std.debug.assert(self.account.view().state == .authenticated);
        if (self.prepareUnauthorized(platform)) |prepared| return prepared;
        const reported = self.account.view().error_code == .refresh_schedule_failed;
        if (!beating and !reported)
            return preparedFromState(self.account.prepareRefreshScheduleFailure());
        if (beating and reported) return preparedFromState(self.account.prepareRetryRefresh());
        // An ended token is due whatever the clocks say now, unless a failure
        // is waited out first.
        if (!reached(renew_at, platform) and (self.retrying or !self.tokenEnded(platform))) return self.prepareProfileRefresh();
        return preparedFromState(self.account.prepareTokenRefresh());
    }

    /// The window came to the front: the person may have changed their
    /// picture or name on Metask meanwhile. A verified login is asked who it
    /// is again, once Account is idle, unless Userinfo answered less than
    /// `profile_refresh_seconds` ago and the account page was not opened from
    /// here since. One request at a time, and none again after a failure
    /// until the window comes back.
    pub fn refreshProfileOnActivation(self: *Runtime) void {
        self.assertMainThread();
        if (self.stopping or self.account.currentIdentity() == null or self.account.identityInFlight()) return;
        const platform = self.platform orelse return;
        if (!self.profile_page_opened) if (self.identity_loaded_at) |at|
            if (platform.boot_clock.nowSeconds() -| at < profile_refresh_seconds) return;
        self.profile_page_opened = false;
        self.profile_refresh = true;
    }

    /// Asks Userinfo about the verified login, as after a 401: what it finds
    /// replaces the profile, or ends the login if it is gone; a failure shows
    /// nothing and is not tried again.
    fn prepareProfileRefresh(self: *Runtime) ?Prepared {
        if (!self.profile_refresh) return null;
        if (self.account.currentIdentity() == null) {
            self.profile_refresh = false;
            return null;
        }
        return switch (self.account.prepareVerification()) {
            .transition => |transition| blk: {
                self.profile_refresh = false;
                break :blk .{ .transition = transition };
            },
            // Something else is underway: asked again once it has ended.
            .rejected, .ignored_stale => null,
        };
    }

    /// Someone is there for the result: the next confirmation comes as early
    /// as a first failure would allow, and backs off from there again.
    /// Counts while an attempt is underway too: the next wait after it is the
    /// first one again.
    pub fn expedite(self: *Runtime) void {
        self.assertMainThread();
        if (!self.account.renewable()) return;
        self.confirm_failures = 0;
        // Only a wait after a failure is cut short: a token that is fine
        // keeps its renewal point.
        if (!self.retrying or self.account.activeAttempt() != null) return;
        const renew_at = if (self.renew_at) |*value| value else return;
        renew_at.boot = @min(renew_at.boot, self.confirm_ended_boot +| confirm_delays_seconds[0]);
    }

    // Reporters may run on a worker. The sink is installed before startup.
    pub fn recordCredentialRejection(self: *const Runtime, kind: contract.Unauthorized, consumer: contract.CredentialConsumer) void {
        if (self.log_sink) |sink| sink.record(.warn, .@"account.credential_rejected", .{
            .kind = kind,
            .consumer = consumer,
            .origin = log.Origin.external_service,
        });
    }

    /// A Metask 401 reported for the token of `generation`. One for an older
    /// token, or while no login is verified, says nothing now.
    pub fn reportUnauthorized(self: *Runtime, generation: u64, kind: contract.Unauthorized) void {
        self.assertMainThread();
        if (self.stopping or self.account.currentIdentity() == null) return;
        const grant = self.credentials.current orelse return;
        if (generation != grant.generation) return;
        const token = kind == .token or (if (self.unauthorized) |pending| pending.generation == generation and pending.kind == .token else false);
        self.unauthorized = .{ .generation = generation, .kind = if (token) .token else .other };
    }

    /// Any thread: the main thread looks at Account again soon.
    pub fn wakeFromAnyThread(self: *Runtime) void {
        Effects.notifyUnlessDetached(&self.effects);
    }

    /// Acts on a reported 401 once the shared interval allows: the token's
    /// own complaint renews it, once a generation; anything else asks Metask
    /// who this is.
    fn prepareUnauthorized(self: *Runtime, platform: ports_impl.Platform) ?Prepared {
        const pending = self.unauthorized orelse return null;
        if (pending.generation != self.credentials.current.?.generation) {
            self.unauthorized = null;
            return null;
        }
        const now = platform.boot_clock.nowSeconds();
        if (self.unauthorized_acted) |at| if (now -| at < unauthorized_interval_seconds) return null;
        const renews = pending.kind == .token and self.unauthorized_renewed != pending.generation;
        const result = if (renews) self.account.prepareTokenRefresh() else self.account.prepareVerification();
        const transition = switch (result) {
            .transition => |value| value,
            .rejected, .ignored_stale => return null,
        };
        self.unauthorized = null;
        self.unauthorized_acted = now;
        if (renews) self.unauthorized_renewed = pending.generation;
        return .{ .transition = transition };
    }

    fn prepareConfirmation(self: *Runtime, platform: ports_impl.Platform) state_impl.PrepareResult {
        // Userinfo refused the access token: renew it rather than ask again.
        if (self.renew_next) return self.account.prepareRestoredTokenRefresh();
        // An exchanged token is not exchanged again for an identity alone.
        if (self.credentials.current.?.times) |times| if (!reached(times.renews, platform))
            return self.account.prepareRestoredIdentity();
        return self.account.prepareRestoredTokenRefresh();
    }

    /// Starts the beat unless it runs. The event loop also asks what is due,
    /// so a beat that cannot start delays a renewal without stopping it.
    fn keepBeat(self: *Runtime, platform: ports_impl.Platform) bool {
        if (!self.beat_running) {
            platform.timer.start(beat_timer_id, beat_interval_ns, true) catch return false;
            self.beat_running = true;
        }
        return true;
    }

    /// No renewal is ahead. The only place that stops the beat.
    fn clearRenewal(self: *Runtime) void {
        self.renew_at = null;
        self.retrying = false;
        if (!self.beat_running) return;
        self.beat_running = false;
        const platform = self.platform orelse return;
        platform.timer.cancel(beat_timer_id) catch {};
    }

    pub fn prepareRestoredRefresh(self: *Runtime) Prepared {
        self.assertMainThread();
        return preparedFromState(self.account.prepareRestoredTokenRefresh());
    }

    pub fn prepareActiveAttemptFailure(
        self: *Runtime,
        error_code: contract.ErrorCode,
    ) Prepared {
        self.assertMainThread();
        const attempt_id = self.account.activeAttempt() orelse
            @panic("Account effect admission failed without an active attempt");
        var completion: state_impl.WorkerCompletion = .{
            .attempt_id = attempt_id,
            .payload = .{ .failed = .fromCode(error_code) },
        };
        return preparedFromState(self.account.prepareCompletion(&completion));
    }

    pub fn attemptDisposition(
        self: *const Runtime,
        prepared: *const Prepared,
    ) AttemptDisposition {
        const current = self.account.activeAttempt();
        const next = prepared.transition.nextAttemptId();
        const prepared_attempt = prepared.attemptId();
        return if (current == null and next == null)
            .no_attempt
        else if (current == null and next != null and prepared_attempt == next)
            .starts
        else if (current != null and next == current and prepared_attempt == current)
            .continues
        else if (current != null and next == null and prepared_attempt == current)
            .finishes
        else if (current != null and next != null and next != current and prepared_attempt == next)
            .replaces
        else
            unreachable;
    }

    pub fn discardQueuedEffectForShutdown(self: *Runtime) void {
        self.assertMainThread();
        if (self.effects.queue.take()) |entry_value| {
            var entry = entry_value;
            entry.deinit();
        }
    }

    pub fn stopAdmission(self: *Runtime) void {
        self.assertMainThread();
        if (self.stopping) return;
        self.stopping = true;
        self.clearRenewal();
        _ = self.clearSummary();
        _ = self.clearAvatar();
        self.profile_refresh = false;
        // Nothing but a renewal is worth waiting for when closing; told to
        // stop now, the rest has usually finished by the time Account closes.
        if (self.effects.network) |attempt| if (!attempt.refreshing()) self.effects.abandon(attempt.attempt_id);
    }

    pub fn prepareShutdown(self: *Runtime) Prepared {
        self.assertMainThread();
        self.stopAdmission();
        self.discardQueuedEffectForShutdown();
        self.effects.endLogin();
        // A renewal underway has the close wait of its own, from here, so a
        // complete rotation is saved, or an unsent one's marker deleted,
        // while ports are alive. Any other request is given up.
        if (self.effects.network) |attempt| {
            if (attempt.refreshing() and attempt.waitDone(self.close_wait)) {
                attempt.join();
                if (self.prepareNextCompletion()) |result| switch (result) {
                    .prepared => |value| {
                        var observed = value;
                        // Persistence is already settled; never admit Userinfo or
                        // commit a second identity/terminal fact while closing.
                        observed.deinit();
                    },
                    .rejected, .ignored_stale => {},
                };
            } else self.effects.abandon(attempt.attempt_id);
        }
        self.reapAbandoned();
        return .{ .transition = self.account.prepareShutdown() };
    }

    /// Closing left a worker running that is never joined. What it uses
    /// stays alive until the process ends, so neither this Runtime nor the
    /// HTTP engine may be torn down.
    pub fn detached(self: *const Runtime) bool {
        return self.effects.detached;
    }

    pub fn prepareNextCompletion(self: *Runtime) ?PrepareResult {
        self.assertMainThread();
        const mailbox_value = self.effects.takeMailbox() orelse return null;
        var mailbox = mailbox_value;
        defer mailbox.deinit();
        const collision = self.effects.takeCollision();
        return switch (mailbox) {
            .login_callback => |*entry| result: {
                self.effects.joinLogin();
                if (self.account.activeAttempt() != entry.attempt_id)
                    break :result .ignored_stale;
                if (collision)
                    break :result self.prepareFailure(entry.attempt_id, .account_operation_failed);
                break :result switch (entry.result) {
                    .exchange => |*input| self.prepareLoginExchange(entry.attempt_id, input),
                    .failed => |failure| self.prepareFailureValue(entry.attempt_id, failure),
                    .consumed => @panic("Account login mailbox contains consumed result"),
                };
            },
            .login_exchange => |*entry| result: {
                self.effects.joinNetwork(entry.attempt_id, &self.operation_http);
                if (self.account.activeAttempt() != entry.attempt_id)
                    break :result .ignored_stale;
                if (collision)
                    break :result self.prepareFailure(entry.attempt_id, .account_operation_failed);
                break :result self.prepareAuthorizedLogin(entry.attempt_id, &entry.grant);
            },
            .refresh => |*entry| result: {
                self.effects.joinNetwork(entry.attempt_id, &self.operation_http);
                if (self.account.activeAttempt() != entry.attempt_id)
                    break :result .ignored_stale;
                // The server already rotated: it is kept whatever else came.
                break :result self.prepareRefreshedTokens(entry.attempt_id, &entry.grant);
            },
            .completion => |*completion| self.prepareWorkerCompletion(completion, collision),
        };
    }

    pub fn view(self: *Runtime) contract.AccountView {
        self.assertMainThread();
        var result = self.account.view();
        if (result.state == .authenticated) {
            result.summary = self.summary.view();
            // Only the account the picture belongs to shows it.
            if (self.avatar.belongsTo(result.account_id)) result.avatar_revision = self.avatar.revision();
        }
        result.cannot_reach = self.retrying and (result.state == .checking or result.state == .authenticated);
        if (self.attempt) |*attempt| result.attempt = .{
            .id = attempt.id,
            .action = attempt.action,
            .outcome = attempt.outcome,
            .error_code = attempt.error_code,
            .safe_diagnostic = attempt.safe_diagnostic[0..attempt.safe_diagnostic_len],
        };
        contract.validateView(result) catch
            @panic("Account Runtime produced an invalid canonical AccountView");
        return result;
    }

    pub fn summaryFact(self: *Runtime) contract.AccountFact {
        self.assertMainThread();
        return .{ .view = self.view() };
    }

    pub fn refreshSummary(self: *Runtime) SummaryRefreshResult {
        self.assertMainThread();
        if (self.stopping) return .{ .result = .rejected(.invalid_state), .changed = false };
        if (self.summary_job != null)
            return .{ .result = .rejected(.operation_in_progress), .changed = false };
        var lease = (self.credential() catch
            return .{ .result = .rejected(.local_resource_exhausted), .changed = false }) orelse
            return .{ .result = .rejected(.invalid_state), .changed = false };
        defer lease.deinit();
        return self.startSummaryJob(&lease);
    }

    pub fn openRechargePage(self: *Runtime) contract.AccountCommandResult {
        return self.openMetaskPage(.recharge);
    }

    /// The account page is where the picture is changed: once it opened, the
    /// window's next return asks Userinfo whatever the interval.
    pub fn openAccountPage(self: *Runtime) contract.AccountCommandResult {
        const result = self.openMetaskPage(.account);
        if (result.accepted) self.profile_page_opened = true;
        return result;
    }

    pub fn openMembershipPage(self: *Runtime) contract.AccountCommandResult {
        return self.openMetaskPage(.membership);
    }

    fn openMetaskPage(self: *Runtime, page: contract.MetaskPage) contract.AccountCommandResult {
        self.assertMainThread();
        if (self.account.view().state != .authenticated)
            return .rejected(.invalid_state);
        const platform = self.platform orelse
            return .rejected(.metask_platform_unsupported);
        platform.metask_page.open(page) catch |err| {
            // The system would not open the page; the person sees only that
            // it failed.
            if (self.log_sink) |sink| sink.record(.@"error", .@"account.operation_failed", .{
                .operation = switch (page) {
                    .recharge => Operation.open_recharge,
                    .account => Operation.open_account_page,
                    .membership => Operation.open_membership,
                },
                .reason = contract.ErrorCode.account_operation_failed,
                .@"error" = err,
                .origin = if (err == error.WrongThread) log.Origin.internal else log.Origin.environment,
            });
            return .rejected(.account_operation_failed);
        };
        return .acceptedAttempt(null);
    }

    /// The summary belongs to the account. Each credential it was not yet
    /// fetched with fetches it again behind what is shown; true when changed.
    pub fn reconcileSummary(self: *Runtime) bool {
        self.assertMainThread();
        if (self.stopping) return false;
        const current = switch (self.authorization()) {
            .checking, .signed_out => return self.clearSummary(),
            // Still the same account; its next credential fetches again.
            .recovering => return false,
            .available => |value| value,
        };
        // A summary is the account's: a renewal of the same account leaves
        // it as it is, and only the person asks for it again.
        if (self.summary.belongsTo(current.account_id)) return false;
        _ = self.clearSummary();
        var lease = (self.credential() catch return false) orelse return false;
        defer lease.deinit();
        return self.startSummaryJob(&lease).changed;
    }

    /// True when a job ended. A credential that came meanwhile is reconciled
    /// after it.
    pub fn drainSummary(self: *Runtime) bool {
        self.assertMainThread();
        self.reapRetiredSummaries();
        const level_ended = self.drainVipLevel();
        const job = self.summary_job orelse return level_ended;
        if (!job.finished.load(.acquire)) return level_ended;
        job.join();
        if (job.answer) |*answer| {
            const completion = &answer.history;
            // Its 401 is Account's to judge, not the summary's alone.
            if (completion.history == .failed and completion.history.failed == .metask_unauthorized) {
                self.recordCredentialRejection(.other, .summary);
                self.reportUnauthorized(job.generation, .other);
            }
            // A refresh the person asked for has its result.
            var traced = false;
            if (self.attempt) |*attempt| if (attempt.action == .refresh_summary and attempt.outcome == null) {
                traced = true;
                const error_code: contract.ErrorCode = switch (completion.history) {
                    .failed => |code| code,
                    else => .none,
                };
                attempt.error_code = error_code;
                attempt.outcome = attemptOutcome(error_code);
                attempt.trace.finish(self, error_code, .keep, job.http);
            };
            // A refresh no one asked for that failed is recorded here; its
            // 401 was recorded as the credential's rejection.
            if (!traced and completion.history == .failed) self.recordBackgroundRefreshFailure(completion.history.failed, job.http);
            _ = self.summary.complete(completion);
        } else _ = self.summary.fail(job.part.history.attempt_id, .account_operation_failed);
        self.summary_job = null;
        job.deinit();
        return true;
    }

    /// A level that could not be learned leaves what was known of this
    /// account, and only the log says so.
    fn drainVipLevel(self: *Runtime) bool {
        const job = self.vip_level_job orelse return false;
        if (!job.finished.load(.acquire)) return false;
        job.join();
        self.vip_level_job = null;
        defer job.deinit();
        switch (job.answer.?.vip_level) {
            .succeeded => |level| self.summary.learnVipLevel(level),
            .failed => |code| {
                if (code == .metask_unauthorized) {
                    self.recordCredentialRejection(.other, .vip_level);
                    self.reportUnauthorized(job.generation, .other);
                }
                self.recordBackgroundFailure(.load_vip_level, code, job.http);
            },
        }
        return true;
    }

    fn clearSummary(self: *Runtime) bool {
        self.cancelSummaryJob();
        return self.summary.clear();
    }

    /// The picture follows the verified identity: each version Userinfo names
    /// is downloaded once, with the current credential, and kept across
    /// renewals of the same account; it is dropped when the login ends, the
    /// account changes or the account has no picture. A version that failed
    /// is asked for again only after a later identity names it again. True
    /// when what is shown changed.
    pub fn reconcileAvatar(self: *Runtime) bool {
        self.assertMainThread();
        if (self.stopping) return false;
        const identity = self.account.currentIdentity() orelse return self.clearAvatar();
        const account_id = identity.accountId();
        const version = identity.avatarVersion();
        switch (self.avatar.decide(account_id, version, self.identity_loads)) {
            .keep => return false,
            .clear => return self.clearAvatar(),
            .start => {},
        }
        // A login whose token ended waits for its renewal; the commit that
        // installs it comes back here.
        var lease = (self.credential() catch return false) orelse return false;
        defer lease.deinit();
        self.cancelAvatarJob();
        const begun = self.avatar.begin(account_id, version);
        const job = AvatarJob.create(
            self.allocator,
            self.io,
            self.effects.transport,
            self.effects.workerWake(),
            begun.job,
            version,
            &lease,
        ) catch return self.avatar.fail(begun.job, self.identity_loads) or begun.changed;
        job.start() catch {
            job.deinit();
            return self.avatar.fail(begun.job, self.identity_loads) or begun.changed;
        };
        self.avatar_job = job;
        return begun.changed;
    }

    /// True when what is shown changed. A picture Metask no longer has asks
    /// Userinfo for the current one, once; a 401 is Account's to judge like
    /// any other; any other failure shows the neutral picture and is not
    /// tried again.
    pub fn drainAvatar(self: *Runtime) bool {
        self.assertMainThread();
        self.reapRetiredAvatars();
        const job = self.avatar_job orelse return false;
        if (!job.finished.load(.acquire)) return false;
        job.join();
        self.avatar_job = null;
        defer job.deinit();
        const outcome = job.outcome orelse avatar_impl.Outcome{ .failed = .account_operation_failed };
        switch (outcome) {
            .ready => |value| {
                // The State takes the bytes, whatever it makes of them.
                job.outcome = null;
                self.avatar_refetched = false;
                return self.avatar.complete(job.id, value.bytes, value.image);
            },
            .missing => {
                if (!self.avatar_refetched and self.avatar.loading()) {
                    self.avatar_refetched = true;
                    self.profile_refresh = true;
                }
            },
            .unauthorized => |kind| {
                self.recordCredentialRejection(kind, .avatar);
                self.reportUnauthorized(job.generation, kind);
            },
            .failed => |code| self.recordBackgroundFailure(.load_avatar, code, job.http),
        }
        return self.avatar.fail(job.id, self.identity_loads);
    }

    /// The picture for revision `revision`, lent for one main-thread call.
    pub fn avatarSource(self: *Runtime) contract.AvatarSource {
        return .{ .context = self, .lend_fn = lendAvatar };
    }

    fn lendAvatar(context: *anyopaque, revision: u64) ?contract.Avatar {
        const self: *Runtime = @ptrCast(@alignCast(context));
        self.assertMainThread();
        if (self.stopping) return null;
        // The view decides what is shown; only that is lent.
        if (self.view().avatar_revision != revision) return null;
        return self.avatar.lend(revision);
    }

    fn clearAvatar(self: *Runtime) bool {
        self.cancelAvatarJob();
        self.avatar_refetched = false;
        return self.avatar.clear();
    }

    /// Tells the download to cancel without waiting for it, as a summary's.
    fn cancelAvatarJob(self: *Runtime) void {
        const job = self.avatar_job orelse return;
        self.avatar_job = null;
        job.cancel();
        job.next = self.retired_avatars;
        self.retired_avatars = job;
        self.reapRetiredAvatars();
    }

    fn reapRetiredAvatars(self: *Runtime) void {
        var link = &self.retired_avatars;
        while (link.*) |job| {
            if (!job.finished.load(.acquire)) {
                link = &job.next;
                continue;
            }
            link.* = job.next;
            job.join();
            job.deinit();
        }
    }

    pub fn accessTokenProjection(self: *Runtime) contract.AccessTokenProjection {
        self.assertMainThread();
        return .{ .context = self, .visit_fn = visitProjectionTokens };
    }

    fn visitProjectionTokens(context: *anyopaque, visitor_context: *anyopaque, visitor: *const fn (*anyopaque, []const u8) std.mem.Allocator.Error!void) std.mem.Allocator.Error!void {
        const self: *Runtime = @ptrCast(@alignCast(context));
        self.assertMainThread();
        if (self.credentials.accessToken()) |token| try visitor(visitor_context, token);
        var next = self.credentials.retired;
        while (next) |grant| : (next = grant.next) try visitor(visitor_context, grant.accessToken().?);
    }

    /// Lent for the call, to what is already authorized to use it.
    pub fn accessToken(self: *const Runtime) ?[]const u8 {
        self.assertMainThread();
        return self.credentials.accessToken();
    }

    /// What was replaced or ended and whose token nothing accepts any more.
    pub fn expiredGrant(self: *const Runtime) ?*credentials_impl.Grant {
        self.assertMainThread();
        const platform = self.platform orelse return null;
        return self.credentials.expired(platform.boot_clock.nowSeconds());
    }

    pub fn forgetGrant(self: *Runtime, grant: *credentials_impl.Grant) void {
        self.assertMainThread();
        self.credentials.forget(grant);
    }

    /// The current credential, taken whole: account, access token and
    /// generation. Null when nothing may use one now.
    pub fn credential(
        self: *Runtime,
    ) std.mem.Allocator.Error!?contract.OwnedAuthorizationLease {
        self.assertMainThread();
        const identity = self.availableAuthorizationIdentity() orelse return null;
        return contract.OwnedAuthorizationLease.init(
            self.allocator,
            identity.accountId(),
            self.credentials.accessToken().?,
            self.credentials.current.?.generation,
        ) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => unreachable,
        };
    }

    /// Admission and every Task blocker read this one fact, without effect.
    /// Follows the login alone: what Account is doing does not change it, so
    /// a sign-in begun over a held login keeps every consumer waiting.
    pub fn authorization(self: *Runtime) contract.Authorization {
        self.assertMainThread();
        switch (self.account.login()) {
            .none => return if (self.account.storeRead()) .signed_out else .{ .checking = self.renewal_epoch },
            .held => return .{ .checking = self.renewal_epoch },
            .verified => {},
        }
        if (self.availableAuthorizationIdentity() != null)
            return .{ .available = .{ .account_id = self.account.accountId(), .generation = self.credentials.current.?.generation } };
        return .{ .recovering = self.renewal_epoch };
    }

    fn startSummaryJob(
        self: *Runtime,
        lease: *contract.OwnedAuthorizationLease,
    ) SummaryRefreshResult {
        const platform = self.platform orelse return .{
            .result = .rejected(.invalid_state),
            .changed = false,
        };
        const now_seconds = platform.wall_clock.nowUnixSeconds() orelse
            return .{ .result = .rejected(.account_operation_failed), .changed = false };
        if (now_seconds < 0) return .{
            .result = .rejected(.account_operation_failed),
            .changed = false,
        };
        const now_ms = std.math.mul(i64, now_seconds, 1000) catch
            return .{ .result = .rejected(.account_operation_failed), .changed = false };
        const synced_at = summary_impl.Decimal.fromInteger(now_ms, false) catch
            return .{ .result = .rejected(.account_operation_failed), .changed = false };
        const history_range = summary_impl.HistoryRange.fromUnixSeconds(now_seconds) catch null;
        // Nothing asked for another account outlives it.
        if (!self.summary.belongsTo(lease.principal_ref)) _ = self.clearSummary();
        const preparation = self.summary.begin(lease.principal_ref) catch return .{ .result = .rejected(.operation_in_progress), .changed = false };
        self.startVipLevelJob();
        // The job takes the lease.
        const job = SummaryJob.create(
            self.allocator,
            self.io,
            self.effects.transport,
            self.effects.workerWake(),
            .{ .history = .{ .attempt_id = preparation.attempt_id, .synced_at_unix_ms = synced_at, .range = history_range } },
            lease,
        ) catch {
            _ = self.summary.fail(preparation.attempt_id, .local_resource_exhausted);
            return .{ .result = .rejected(.local_resource_exhausted), .changed = true };
        };
        job.start() catch {
            job.deinit();
            _ = self.summary.fail(preparation.attempt_id, .local_resource_exhausted);
            return .{ .result = .rejected(.local_resource_exhausted), .changed = true };
        };
        self.summary_job = job;
        return .{
            .result = .acceptedAttempt(preparation.attempt_id),
            .changed = true,
        };
    }

    /// Asks for the account's VIP level, unless that is underway already.
    /// One that cannot start is a level not known now.
    fn startVipLevelJob(self: *Runtime) void {
        if (self.vip_level_job != null) return;
        var lease = (self.credential() catch return) orelse return;
        defer lease.deinit();
        const job = SummaryJob.create(self.allocator, self.io, self.effects.transport, self.effects.workerWake(), .vip_level, &lease) catch return;
        job.start() catch return job.deinit();
        self.vip_level_job = job;
    }

    /// Tells the jobs to cancel without waiting for them: a request may wait
    /// on DNS that no cancel reaches. Each is joined once it has finished.
    fn cancelSummaryJob(self: *Runtime) void {
        if (self.vip_level_job) |job| {
            self.vip_level_job = null;
            self.retireSummaryJob(job);
        }
        const job = self.summary_job orelse return;
        self.summary_job = null;
        // A refresh the person asked for that is taken away ends cancelled,
        // or nothing would ever report it.
        if (self.attempt) |*attempt| if (attempt.action == .refresh_summary and attempt.outcome == null) {
            attempt.error_code = .user_cancelled;
            attempt.outcome = attemptOutcome(.user_cancelled);
            attempt.trace.finish(self, .user_cancelled, .keep, .{});
        };
        self.retireSummaryJob(job);
    }

    fn retireSummaryJob(self: *Runtime, job: *SummaryJob) void {
        job.cancel();
        job.next = self.retired_summaries;
        self.retired_summaries = job;
        self.reapRetiredSummaries();
    }

    fn reapRetiredSummaries(self: *Runtime) void {
        var link = &self.retired_summaries;
        while (link.*) |job| {
            if (!job.finished.load(.acquire)) {
                link = &job.next;
                continue;
            }
            link.* = job.next;
            job.join();
            job.deinit();
        }
    }

    /// Joins every worker given up on that has finished, and every summary
    /// job told to cancel. Each event-loop turn may call it.
    pub fn reapAbandoned(self: *Runtime) void {
        self.assertMainThread();
        _ = self.effects.reapAbandoned();
        self.reapRetiredSummaries();
        self.reapRetiredAvatars();
        var link = &self.revokes;
        while (link.*) |job| {
            if (!job.finished.load(.acquire)) {
                link = &job.next;
                continue;
            }
            link.* = job.next;
            job.join();
            job.destroy();
        }
    }

    /// Revokes a deleted refresh token. An earlier revocation still underway
    /// is told to stop: only the newest login is still at issue.
    fn startRevoke(self: *Runtime, token_value: oauth.Secret) void {
        var token = token_value;
        var next = self.revokes;
        while (next) |job| : (next = job.next) job.cancellation.cancel();
        const job = self.allocator.create(RevokeJob) catch {
            token.deinit();
            return RevokeJob.recordFailure(self.log_sink, error.OutOfMemory, .internal);
        };
        job.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .transport = self.effects.transport,
            .wake = self.effects.workerWake(),
            .token = token,
            .cancellation = metask_client.Cancellation.init(self.io),
            .log_sink = self.log_sink,
            .next = self.revokes,
        };
        job.thread = std.Thread.spawn(.{}, RevokeJob.run, .{job}) catch {
            job.destroy();
            return RevokeJob.recordFailure(self.log_sink, error.ThreadSpawnFailed, .environment);
        };
        self.revokes = job;
    }

    /// The refresh token a sign-out revokes: the one held, or what an earlier
    /// one could not delete.
    fn revokeCopy(self: *Runtime, platform: ports_impl.Platform) ?oauth.Secret {
        if (self.credentials.refreshToken()) |token| return oauth.Secret.init(self.allocator, token.view()) catch null;
        var storage: [oauth.Limits.secret_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &storage);
        const stored = (platform.credentials.getRefreshToken(&storage) catch return null) orelse return null;
        return oauth.Secret.init(self.allocator, stored) catch null;
    }

    /// A login that cannot renew any more is not left on disk: its token is
    /// deleted and revoked, which also ends a rotation the server may have
    /// committed. What cannot be deleted stays behind its marker.
    fn discardLostLogin(self: *Runtime, failure: *state_impl.WorkerFailure) ?oauth.Secret {
        const platform = self.platform orelse return null;
        const token = self.credentials.refreshToken() orelse return null;
        const revoke = oauth.Secret.init(self.allocator, token.view()) catch null;
        credential_store.commitSignedOut(platform.credentials) catch {
            failure.residue = true;
        };
        return revoke;
    }

    pub fn admitEffect(self: *Runtime, prepared: *Prepared) bool {
        self.assertMainThread();
        if (prepared.transition.takeEffect()) |effect|
            return self.effects.queue.submit(
                prepared.transition.attempt_id,
                effect,
                &prepared.login_exchange,
            );
        return true;
    }

    pub fn commit(self: *Runtime, prepared: *Prepared) void {
        self.assertMainThread();
        const previous_state = self.account.view().state;
        const previous_operation = self.account.activeAttempt();
        const pending_command = if (self.attempt) |a| a.outcome == null else false;
        const terminal = prepared.finishesAttempt();
        const abandoned = prepared.transition.abandoned;
        // A waiter waits for one confirmation's result: not for one given up
        // on, and not for one a sign-in takes over from.
        const renewal_finished = terminal and abandoned == null and
            self.account.confirmationInFlight() and !prepared.transition.loginWaits();
        const ended = prepared.transition.endsLogin();
        const was_signing_in = self.account.signingIn();
        // Pooled connections of the account end with its credential.
        if (ended and self.credentials.available() and self.account.accountId().len != 0)
            self.effects.transport.retire(self.account.accountId());
        prepared.transition.commit(&self.account);
        // Its worker is told to cancel and never waited for; whatever it
        // answers is discarded.
        if (abandoned) |attempt_id| {
            self.effects.abandon(attempt_id);
            self.request = .{};
        }
        // The only place the credential changes.
        prepared.token_changed = ended and self.credentials.available();
        if (prepared.grant) |grant| {
            prepared.grant = null;
            prepared.token_changed = grant.accessToken() != null;
            self.credentials.install(grant);
            self.request.marked = false;
            // A new access token is asked about, not renewed again.
            self.renew_next = false;
        } else if (ended) self.credentials.end();
        std.debug.assert(!ended or self.credentials.current == null);
        std.debug.assert(self.account.view().state != .authenticated or self.credentials.available());
        if (terminal) self.request = .{};
        if (renewal_finished) self.renewal_epoch +%= 1;
        // Userinfo answered: a refresh the window asked for is served, and
        // the interval to the next one starts now.
        if (prepared.identity_loaded) {
            self.identity_loads +%= 1;
            self.profile_refresh = false;
            if (self.platform) |platform| self.identity_loaded_at = platform.boot_clock.nowSeconds();
        }
        if (self.account.currentIdentity() == null) {
            self.profile_refresh = false;
            self.profile_page_opened = false;
        }
        switch (prepared.renewal) {
            .keep => {},
            // A new login's tokens: whatever its predecessor was waiting for
            // is no longer due, and its backoff starts over.
            .reset => {
                self.renew_at = null;
                self.retrying = false;
                self.confirm_failures = 0;
            },
            .token => {
                self.confirm_failures = 0;
                self.retrying = false;
                if (self.credentials.current.?.times) |times| self.renew_at = times.renews;
            },
            .retry_fixed, .retry_backoff => if (self.platform) |platform| {
                const now = platform.boot_clock.nowSeconds();
                var delay = renewal_retry_seconds;
                if (prepared.renewal == .retry_backoff) {
                    delay = confirm_delays_seconds[@min(self.confirm_failures, confirm_delays_seconds.len - 1)];
                    self.confirm_failures += 1;
                }
                self.confirm_ended_boot = now;
                self.renew_at = .{ .wall = null, .boot = now +| delay };
                self.retrying = true;
            },
        }
        // A sign-in that gave up a held login's confirmation and then ended
        // without replacing it leaves nothing scheduled: one is due now.
        if (was_signing_in and terminal and self.account.confirming() and !self.account.loginWaiting() and self.renew_at == null)
            if (self.platform) |platform| {
                self.renew_at = .{ .wall = null, .boot = platform.boot_clock.nowSeconds() };
                self.retrying = false;
            };
        if (!self.account.renewable()) {
            self.confirm_failures = 0;
            self.clearRenewal();
            self.unauthorized = null;
            self.renew_next = false;
        }
        self.settleAttempt();
        const shown = self.account.view();
        if (shown.state != previous_state) if (self.log_sink) |sink| {
            const reason: enum { shutdown, logout, cancelled, failure, login, confirmation, restore } =
                if (self.stopping) .shutdown else if (prepared.logged_out) .logout else if (shown.error_code == .user_cancelled) .cancelled else if (shown.error_code != .none) .failure else if (was_signing_in or self.account.signingIn()) .login else if (previous_operation != null) .confirmation else .restore;
            sink.record(.info, .@"account.state_changed", .{
                .from = previous_state,
                .to = shown.state,
                .reason = reason,
                .error_code = shown.error_code,
                .origin = failureOrigin(shown.error_code),
            });
        };
        const current = self.account.activeAttempt();
        const finished = self.operation_log != null and previous_operation != current;
        if (finished) {
            const code = if (abandoned != null or self.stopping) contract.ErrorCode.user_cancelled else prepared.result_code orelse shown.error_code;
            self.operation_log.?.finish(self, code, prepared.renewal, self.operation_http);
            self.operation_log = null;
            self.operation_http = .{};
        }
        if (pending_command) {
            const command = self.attempt.?;
            if (command.outcome != null and command.started == null and
                !(finished and command.action == .cancel_operation))
                command.trace.finish(self, command.error_code, prepared.renewal, .{});
        }
        if (current != null and current != previous_operation) {
            self.operation_http = .{};
            self.operation_log = if (self.attempt != null and self.attempt.?.outcome == null and self.attempt.?.started == current)
                self.attempt.?.trace
            else
                self.startOperationLog();
        }
        // Only once it is deleted for good is a token revoked.
        if (prepared.revoke) |token| {
            prepared.revoke = null;
            self.startRevoke(token);
        }
    }

    fn startOperationLog(self: *Runtime) AttemptLog {
        return self.startLog(switch (self.account.state.op) {
            .authorize => .begin_login,
            .renew => .refresh_token,
            .identity => .load_identity,
            .idle => unreachable,
        });
    }

    pub fn takeRefreshAfterCommit(
        self: *Runtime,
        prepared: *Prepared,
    ) bool {
        self.assertMainThread();
        const result = prepared.refresh_after_commit;
        prepared.refresh_after_commit = false;
        return result;
    }

    pub fn dispatchCommitted(self: *Runtime) void {
        self.assertMainThread();
        if (self.effects.queue.take()) |entry_value| {
            var entry = entry_value;
            defer entry.deinit();
            self.dispatchEffect(&entry);
        }
    }

    fn prepareWorkerCompletion(
        self: *Runtime,
        completion: *state_impl.WorkerCompletion,
        collision: bool,
    ) PrepareResult {
        const refresh_attempt = self.account.refreshInFlight();
        self.effects.joinNetwork(completion.attempt_id, &self.operation_http);
        if (self.account.activeAttempt() != completion.attempt_id) return .ignored_stale;
        if (collision and self.account.activeAttempt() == completion.attempt_id) {
            completion.deinit();
            completion.* = .{
                .attempt_id = completion.attempt_id,
                .payload = .{ .failed = .fromCode(.account_operation_failed) },
            };
        }
        // The marker could not be stored, so nothing was sent.
        const store_failed = refresh_attempt and completion.payload == .failed and
            storeWriteFailure(completion.payload.failed.error_code);
        var marked = self.request.marked;
        if (completion.payload == .failed and refresh_attempt and
            marked and completion.payload.failed.refresh_not_consumed)
        {
            if (self.platform) |platform| {
                // The delete outcome, not the displayed failure, grants permission.
                if (platform.credentials.clearRefreshMarker()) {
                    marked = false;
                } else |err| completion.payload.failed.error_code = accountStoreError(err);
            }
        }
        const verifying = self.account.verifying();
        var revoke: ?oauth.Secret = null;
        errdefer if (revoke) |*token| token.deinit();
        // A verification that found another account ended the login it
        // asked about: its token is deleted, and revoked so it stops working
        // on Metask's side too.
        if (verifying and completion.payload == .identity_loaded and
            !std.mem.eql(u8, completion.payload.identity_loaded.accountId(), self.account.accountId()))
        {
            if (self.credentials.refreshToken()) |token| revoke = oauth.Secret.init(self.allocator, token.view()) catch null;
            completion.deinit();
            completion.* = .{
                .attempt_id = completion.attempt_id,
                .payload = .{ .failed = .fromCode(.metask_unauthorized) },
            };
        }
        // Userinfo refused the access token, not the login: it is renewed.
        if (completion.payload == .failed and completion.payload.failed.error_code == .metask_token_invalid) {
            if (verifying) {
                self.unauthorized = .{ .generation = self.credentials.current.?.generation, .kind = .token };
            } else self.renew_next = true;
        }
        if (completion.payload == .failed and
            completion.payload.failed.error_code == .metask_unauthorized and
            self.account.activeRequestUsesCredential())
        {
            const deletion = self.deleteInvalidCredential();
            completion.payload.failed.error_code = deletion.error_code;
            completion.payload.failed.residue = deletion.residue;
        }

        // Only a refresh proven unsent, whose marker is gone, can be sent
        // again. An explicit request or client rejection was not consumed,
        // but sending it again cannot succeed.
        const retry_unsent_refresh = refresh_attempt and !marked and
            completion.payload == .failed and completion.payload.failed.refresh_not_consumed and
            completion.payload.failed.error_code != .token_refresh_failed;
        // The exchanged token is held and kept; an identity that cannot be
        // read now says nothing about it. Only the server saying the
        // authorization is gone ends the login.
        const keeps_identity = self.account.identityInFlight() and
            completion.payload == .failed and identityKeepsLogin(completion.payload.failed.error_code);
        // A verification that found nothing out leaves the schedule alone.
        const retry_identity = keeps_identity and !verifying;
        const token_refused = retry_identity and completion.payload.failed.error_code == .metask_token_invalid;
        if (completion.payload == .failed) {
            if (retry_unsent_refresh or keeps_identity) {
                completion.payload.failed.retryable = true;
            } else if (refresh_attempt) {
                self.loseRenewal(&completion.payload.failed);
                // Its marker blocks the token for good, so it is deleted and
                // revoked: nothing is lost, and a rotation the server may have
                // committed ends with it. One already deleted is not again.
                const deleted = completion.payload.failed.error_code == .metask_unauthorized or
                    storeDeleteFailure(completion.payload.failed.error_code);
                if (marked and !deleted) {
                    std.debug.assert(revoke == null);
                    revoke = self.discardLostLogin(&completion.payload.failed);
                }
            }
        }
        const loaded_identity = completion.payload == .identity_loaded;
        const result_code: contract.ErrorCode = if (loaded_identity) .none else completion.payload.failed.error_code;
        return switch (self.account.prepareCompletion(completion)) {
            .transition => |transition| .{
                .prepared = .{
                    .transition = transition,
                    .result_code = result_code,
                    // A request that never left wrote nothing and reached no one:
                    // it is tried again in the fixed interval. One the server
                    // answered without a result, or one the store refused, backs
                    // off.
                    .renewal = if (loaded_identity and transition.view().state == .authenticated)
                        .token
                    else if ((retry_unsent_refresh and !store_failed) or token_refused)
                        .retry_fixed
                    else if (retry_unsent_refresh or retry_identity)
                        .retry_backoff
                    else
                        .keep,
                    .revoke = revoke,
                    .identity_loaded = loaded_identity and transition.view().state == .authenticated,
                },
            },
            .rejected => |error_code| blk: {
                if (revoke) |*token| token.deinit();
                break :blk .{ .rejected = error_code };
            },
            .ignored_stale => blk: {
                if (revoke) |*token| token.deinit();
                break :blk .ignored_stale;
            },
        };
    }

    /// A verified session's refresh ended in a way it cannot safely send
    /// again. Sign out now, exactly as a restore from the same store would:
    /// the durable token and blocking marker stay as they are, and the commit
    /// ends the credential, so this process never sends it again.
    fn loseRenewal(self: *const Runtime, failure: *state_impl.WorkerFailure) void {
        if (self.account.currentIdentity() == null) return;
        if (failure.error_code == .metask_unauthorized or storeDeleteFailure(failure.error_code)) {
            failure.retryable = false;
        } else failure.* = .renewalLost(failure.error_code);
    }

    fn prepareRenewalFailure(
        self: *Runtime,
        attempt_id: u64,
        error_code: contract.ErrorCode,
    ) PrepareResult {
        var failure: state_impl.WorkerFailure = .fromCode(error_code);
        self.loseRenewal(&failure);
        return self.prepareFailureValue(attempt_id, failure);
    }

    const Deletion = struct {
        error_code: contract.ErrorCode,
        /// The refresh token is still stored, its marker beside it.
        residue: bool = false,
    };

    /// Deletes what is stored; the failure it reports ends the login either
    /// way. A marker goes first, so whatever is left is never sent.
    fn deleteInvalidCredential(self: *Runtime) Deletion {
        const platform = self.platform orelse return .{ .error_code = .credential_store_delete_failed };
        if (self.credentials.current) |grant| if (!self.request.marked)
            platform.credentials.beginRefresh(&grant.refresh_token) catch |err| {
                // An error may still have stored it.
                platform.credentials.clearRefreshMarker() catch {};
                return .{ .error_code = accountStoreError(err) };
            };
        credential_store.commitSignedOut(platform.credentials) catch |err|
            return .{ .error_code = accountStoreError(err), .residue = true };
        return .{ .error_code = .metask_unauthorized };
    }

    /// Deletes what is stored and signs out in one commit, whatever is
    /// underway: a worker has its own copy, and its result is discarded. A
    /// marker goes first, so a token that could not be deleted is never sent;
    /// a renewal underway stored one for this token already, and what a
    /// logout left has one stored.
    fn prepareLogout(self: *Runtime) PrepareResult {
        if (!self.account.acceptsLogout()) return .{ .rejected = .invalid_state };
        // Clearing what an earlier end left behind ends no login: nothing
        // that runs is stopped for it.
        const clearing = self.account.residue();
        const platform = self.platform orelse
            return .{ .prepared = preparedFromState(self.account.prepareLogoutFailure(.fromCode(.credential_store_write_failed))) };
        if (!self.account.residue() and !self.request.marked) {
            const grant = self.credentials.current.?;
            platform.credentials.beginRefresh(&grant.refresh_token) catch |err| {
                // An error may still have stored it; nothing else changed.
                platform.credentials.clearRefreshMarker() catch {};
                return .{ .prepared = preparedFromState(self.account.prepareLogoutFailure(.fromCode(accountStoreError(err)))) };
            };
        }
        // Revoked even when it cannot be deleted: that is what keeps it from
        // working.
        const revoke = self.revokeCopy(platform);
        var failure: ?state_impl.WorkerFailure = null;
        credential_store.commitSignedOut(platform.credentials) catch |err| {
            failure = .fromCode(accountStoreError(err));
        };
        var prepared = preparedFromState(self.account.prepareSignedOut(failure != null, failure));
        prepared.revoke = revoke;
        prepared.logged_out = !clearing;
        return .{ .prepared = prepared };
    }

    fn prepareAuthorizedLogin(
        self: *Runtime,
        attempt_id: u64,
        grant: *?*credentials_impl.Grant,
    ) PrepareResult {
        const transition = switch (self.account.prepareTokensStored()) {
            .transition => |transition| transition,
            .rejected, .ignored_stale => return self.prepareFailure(attempt_id, .account_operation_failed),
        };
        // The held login the new one replaces stops working on Metask's side
        // too once its token is overwritten.
        var replaced: ?oauth.Secret = if (self.credentials.refreshToken()) |token|
            oauth.Secret.init(self.allocator, token.view()) catch null
        else
            null;
        self.storeGrant(grant.*.?) catch |err| {
            if (replaced) |*token| token.deinit();
            return self.prepareFailure(attempt_id, accountStoreError(err));
        };
        return .{ .prepared = .{
            .transition = transition,
            .grant = credentials_impl.Grant.take(grant),
            .renewal = .reset,
            .revoke = replaced,
        } };
    }

    fn prepareLoginExchange(
        self: *Runtime,
        attempt_id: u64,
        input: *login_attempt.CallbackExchangeInput,
    ) PrepareResult {
        return switch (self.account.prepareLoginExchange(attempt_id)) {
            .transition => |transition| .{ .prepared = .{
                .transition = transition,
                .login_exchange = input.take(),
            } },
            .rejected => |error_code| .{ .rejected = error_code },
            .ignored_stale => .ignored_stale,
        };
    }

    fn prepareRefreshedTokens(
        self: *Runtime,
        attempt_id: u64,
        grant: *?*credentials_impl.Grant,
    ) PrepareResult {
        const transition = switch (self.account.prepareTokensStored()) {
            .transition => |transition| transition,
            .rejected, .ignored_stale => return self.prepareRenewalFailure(attempt_id, .account_operation_failed),
        };
        self.storeGrant(grant.*.?) catch |err| return self.prepareRenewalFailure(attempt_id, accountStoreError(err));
        return .{ .prepared = .{
            .transition = transition,
            .grant = credentials_impl.Grant.take(grant),
            .renewal = if (self.account.currentIdentity() != null) .token else .keep,
        } };
    }

    /// Nothing after the save can refuse the grant. A marker left behind is
    /// bound to the replaced refresh token and blocks nothing.
    fn storeGrant(self: *Runtime, grant: *credentials_impl.Grant) credential_store.StoreError!void {
        const platform = self.platform orelse return error.WriteFailed;
        try credential_store.commitRefresh(platform.credentials, &grant.refresh_token);
        platform.credentials.clearRefreshMarker() catch {};
        self.dateGrant(platform, grant);
    }

    fn prepareFailure(
        self: *Runtime,
        attempt_id: u64,
        error_code: contract.ErrorCode,
    ) PrepareResult {
        return self.prepareFailureValue(attempt_id, .fromCode(error_code));
    }

    fn prepareFailureValue(
        self: *Runtime,
        attempt_id: u64,
        failure: state_impl.WorkerFailure,
    ) PrepareResult {
        var completion: state_impl.WorkerCompletion = .{
            .attempt_id = attempt_id,
            .payload = .{ .failed = failure },
        };
        defer completion.deinit();
        return wrapPrepareResult(self.account.prepareCompletion(&completion));
    }

    fn dispatchEffect(self: *Runtime, entry: *EffectQueue.Entry) void {
        switch (entry.effect) {
            .begin_oauth => {
                const attempt_id = entry.attempt_id orelse
                    @panic("OAuth effect has no attempt");
                const platform = self.platform orelse {
                    self.publishFailure(attempt_id, .credential_store_read_failed);
                    return;
                };
                self.effects.startLogin(attempt_id, platform.authorization_url);
            },
            .exchange_login => {
                const attempt_id = entry.attempt_id orelse
                    @panic("login exchange effect has no attempt");
                const platform = self.platform orelse {
                    self.publishFailure(attempt_id, .credential_store_read_failed);
                    return;
                };
                const now = platform.wall_clock.nowUnixSeconds();
                const input = if (entry.login_exchange) |*value| value else {
                    self.publishFailure(attempt_id, .account_operation_failed);
                    return;
                };
                const grant = credentials_impl.Grant.create(self.allocator) catch {
                    self.publishFailure(attempt_id, .local_resource_exhausted);
                    return;
                };
                self.request = .{ .wall = now, .boot = platform.boot_clock.nowSeconds() };
                // Without a wall clock (before 1970) the answer is dated
                // from 0 and only its lifetime is kept, on the boot clock.
                self.effects.startRequest(attempt_id, .{ .login_exchange = .{ .input = input.take(), .grant = grant } }, now orelse 0);
            },
            .refresh_token => {
                const attempt_id = entry.attempt_id orelse
                    @panic("token refresh effect has no attempt");
                const refresh_token = self.credentials.refreshToken() orelse {
                    self.publishFailure(attempt_id, .credential_store_read_failed);
                    return;
                };
                const platform = self.platform orelse {
                    self.publishFailure(attempt_id, .credential_store_read_failed);
                    return;
                };
                const now = platform.wall_clock.nowUnixSeconds();
                // No marker means no HTTP: these failures are safely retryable.
                var work = self.refreshWork(refresh_token) catch {
                    self.publishUnsentRefreshFailure(attempt_id, .local_resource_exhausted);
                    return;
                };
                platform.credentials.beginRefresh(refresh_token) catch |err| {
                    work.deinit();
                    // An error may still have stored it.
                    platform.credentials.clearRefreshMarker() catch {};
                    self.publishUnsentRefreshFailure(attempt_id, accountStoreError(err));
                    return;
                };
                self.request = .{ .wall = now, .boot = platform.boot_clock.nowSeconds(), .marked = true };
                self.effects.startRequest(attempt_id, work, now orelse 0);
            },
            .load_identity => {
                const attempt_id = entry.attempt_id orelse
                    @panic("identity effect has no attempt");
                const access_token = self.credentials.accessToken() orelse {
                    self.publishFailure(attempt_id, .credential_store_read_failed);
                    return;
                };
                const copy = oauth.Secret.init(self.allocator, access_token) catch {
                    self.publishFailure(attempt_id, .local_resource_exhausted);
                    return;
                };
                self.effects.startRequest(attempt_id, .{ .load_identity = copy }, 0);
            },
            .shutdown => {
                self.effects.endForClosing();
                // Summaries and revocations that finished meanwhile too.
                self.reapAbandoned();
                // What still runs (a request in DNS no cancel reaches) is
                // never joined: what it publishes is only destroyed and wakes
                // no one, and a renewal left so keeps its marker.
                if (self.effects.abandoned != null or self.retired_summaries != null or self.revokes != null) self.effects.detach();
                self.platform = null;
            },
        }
    }

    fn refreshWork(self: *Runtime, refresh_token: *const oauth.Secret) !network_attempt.Work {
        var token = try oauth.Secret.init(self.allocator, refresh_token.view());
        errdefer token.deinit();
        return .{ .refresh = .{
            .token = token,
            .principal = .init(self.account.accountId()),
            .grant = try credentials_impl.Grant.create(self.allocator),
        } };
    }

    fn publishFailure(self: *Runtime, attempt_id: u64, error_code: contract.ErrorCode) void {
        self.effects.publishCompletion(.{
            .attempt_id = attempt_id,
            .payload = .{ .failed = .fromCode(error_code) },
        });
    }

    /// A refresh that failed locally before writing its marker, so before
    /// any HTTP: the retained refresh token is untouched.
    fn publishUnsentRefreshFailure(self: *Runtime, attempt_id: u64, error_code: contract.ErrorCode) void {
        self.effects.publishCompletion(.{
            .attempt_id = attempt_id,
            .payload = .{ .failed = .{ .error_code = error_code, .refresh_not_consumed = true } },
        });
    }

    fn renewalLeadSeconds(lifetime: i64) i64 {
        return std.math.clamp(
            @divTrunc(lifetime, renewal_lead_divisor),
            renewal_lead_min_seconds,
            renewal_lead_max_seconds,
        );
    }

    /// Its renewal comes one quarter of its lifetime before its end (clamped
    /// to [90s, 240s]), never earlier than `renewal_min_age_seconds` after
    /// load and never past expiry, using the same lead on both clocks. Without
    /// a wall clock (before 1970) the answer was dated from 0, so its expiry
    /// is its lifetime and only the boot clock judges it.
    fn dateGrant(self: *const Runtime, platform: ports_impl.Platform, grant: *credentials_impl.Grant) void {
        const lifetime = grant.expires_at -| (self.request.wall orelse 0);
        const lead = renewalLeadSeconds(lifetime);
        const boot_now = platform.boot_clock.nowSeconds();
        const boot_expires = self.request.boot +| lifetime;
        grant.masked_until = boot_now +| lifetime +| masked_margin_seconds;
        const wall_expires: ?i64 = if (self.request.wall != null) grant.expires_at else null;
        const wall_now = platform.wall_clock.nowUnixSeconds() orelse self.request.wall;
        grant.times = .{
            .expires = .{ .wall = wall_expires, .boot = boot_expires },
            .renews = .{
                .wall = if (wall_expires) |at|
                    @min(@max(at -| lead, (wall_now orelse at) +| renewal_min_age_seconds), at)
                else
                    null,
                .boot = @min(@max(boot_expires -| lead, boot_now +| renewal_min_age_seconds), boot_expires),
            },
        };
    }

    /// Ended once either clock reached its end. Setting a clock back does not
    /// bring it back, and an ended token is due for renewal.
    fn tokenEnded(self: *Runtime, platform: ports_impl.Platform) bool {
        const grant = self.credentials.current orelse return true;
        if (grant.ended) return true;
        const times = grant.times orelse return false;
        if (reached(times.expires, platform)) grant.ended = true;
        return grant.ended;
    }

    /// Renews now when the token is due for it. Otherwise only the beat can
    /// have failed, and it is started again. A store that could not be read
    /// is read again.
    fn prepareRetryRefresh(self: *Runtime) PrepareResult {
        if (self.account.readsStoreAgain()) {
            if (self.platform == null) return .{ .rejected = .invalid_state };
            return .{ .prepared = self.prepareRestore() };
        }
        if (self.account.confirming()) {
            if (!self.account.view().actions.retry) return .{ .rejected = .invalid_state };
            const platform = self.platform orelse return .{ .rejected = .invalid_state };
            self.confirm_failures = 0;
            return wrapPrepareResult(self.prepareConfirmation(platform));
        }
        if (self.account.view().state != .authenticated or self.account.activeAttempt() != null)
            return .{ .rejected = .invalid_state };
        const grant = self.credentials.current.?;
        const platform = self.platform orelse return .{ .rejected = .invalid_state };
        const times = grant.times orelse return .{ .rejected = .invalid_state };
        // A renewal that failed is tried again now, wherever its schedule is.
        if (self.retrying or reached(times.renews, platform) or self.tokenEnded(platform))
            return wrapPrepareResult(self.account.prepareTokenRefresh());
        return wrapPrepareResult(if (self.keepBeat(platform))
            self.account.prepareRetryRefresh()
        else
            self.account.prepareRefreshScheduleFailure());
    }

    fn availableAuthorizationIdentity(self: *Runtime) ?state_impl.AccountIdentity {
        if (self.account.view().state != .authenticated) return null;
        const platform = self.platform orelse return null;
        if (self.credentials.current.?.times == null or self.tokenEnded(platform)) return null;
        return self.account.currentIdentity();
    }

    /// Reads the store strictly. What it cannot read now may be read later,
    /// and nothing is written over it; what it holds that is not valid is
    /// replaced by the next sign-in. Neither keeps the application from
    /// starting.
    fn prepareRestore(self: *Runtime) Prepared {
        var restored = credential_store.restore(
            self.allocator,
            self.platform.?.credentials,
        ) catch |err| return self.preparedSignedOutRestoreFailure(accountRestoreError(err), restoreUnreadable(err));
        defer restored.deinit();
        return switch (restored) {
            // A login that may have been spent is not kept: its token is
            // deleted and revoked.
            .blocked => |*token| blk: {
                var failure: state_impl.WorkerFailure = .fromCode(.token_refresh_failed);
                credential_store.commitSignedOut(self.platform.?.credentials) catch {
                    failure.residue = true;
                };
                var prepared = preparedFromState(self.account.prepareSignedOutRestoreFailure(failure, false));
                prepared.revoke = oauth.Secret.init(self.allocator, token.view()) catch null;
                break :blk prepared;
            },
            .signed_out => blk: {
                var value: state_impl.RestoreResult = .{ .signed_out = {} };
                break :blk preparedFromState(self.account.prepareRestore(&value));
            },
            .account => |*account| blk: {
                const grant = credentials_impl.Grant.createStored(self.allocator, account.refresh_token.view()) catch |err|
                    return self.preparedSignedOutRestoreFailure(accountRestoreError(err), restoreUnreadable(err));
                var value: state_impl.RestoreResult = .{ .refresh_only = {} };
                var prepared = preparedFromState(self.account.prepareRestore(&value));
                prepared.grant = grant;
                prepared.refresh_after_commit = true;
                break :blk prepared;
            },
        };
    }

    fn preparedSignedOutRestoreFailure(
        self: *Runtime,
        error_code: contract.ErrorCode,
        unreadable: bool,
    ) Prepared {
        return preparedFromState(self.account.prepareSignedOutRestoreFailure(.fromCode(error_code), unreadable));
    }

    fn assertMainThread(self: *const Runtime) void {
        std.debug.assert(std.Thread.getCurrentId() == self.main_thread_id);
    }
};

pub const TestSupport = if (builtin.is_test) struct {
    var loopback_context: u8 = 0;
    const credential_capacity = 4096;

    pub const Platform = struct {
        now_unix_seconds: ?i64 = 100,
        refresh_token: [credential_capacity]u8 = undefined,
        refresh_token_len: ?usize = null,
        refresh_marker: ?[credential_store.marker_bytes]u8 = null,
        marker_write_fails: bool = false,
        marker_delete_fails: bool = false,
        marker_read_fails: bool = false,
        credential_read_fails: bool = false,
        /// What a failing token read says.
        credential_read_error: credential_store.StoreError = error.ReadFailed,
        credential_write_fails: bool = false,
        /// What a failing token write says.
        credential_write_error: credential_store.StoreError = error.WriteFailed,
        credential_write_count: usize = 0,
        credential_delete_fails: bool = false,
        authorization_open_fails: bool = false,
        page_open_fails: bool = false,
        timer_start_fails: bool = false,
        timer_cancel_fails: bool = false,
        authorization_open_count: usize = 0,
        recharge_open_count: usize = 0,
        account_page_open_count: usize = 0,
        membership_open_count: usize = 0,
        timer_start_count: usize = 0,
        timer_cancel_count: usize = 0,
        last_timer_id: ?u64 = null,
        last_timer_interval_ns: u64 = 0,
        /// The boot clock follows the wall clock until a test parts them.
        boot_seconds: ?i64 = null,

        pub fn ports(self: *Platform) ports_impl.Platform {
            return .{
                .credentials = .{
                    .context = self,
                    .set_refresh_token_fn = setRefreshToken,
                    .get_refresh_token_fn = getRefreshToken,
                    .delete_refresh_token_fn = deleteRefreshToken,
                    .set_refresh_marker_fn = setRefreshMarker,
                    .get_refresh_marker_fn = getRefreshMarker,
                    .delete_refresh_marker_fn = deleteRefreshMarker,
                },
                .authorization_url = .{
                    .context = self,
                    .open_fn = openAuthorizationUrl,
                },
                .metask_page = .{
                    .context = self,
                    .open_fn = openMetaskPage,
                },
                .timer = .{
                    .context = self,
                    .start_fn = startTimer,
                    .cancel_fn = cancelTimer,
                },
                .wall_clock = .{
                    .context = self,
                    .now_unix_seconds_fn = nowUnixSeconds,
                },
                .boot_clock = .{
                    .context = self,
                    .now_seconds_fn = nowBootSeconds,
                },
            };
        }

        pub fn setStoredRefreshToken(self: *Platform, value: []const u8) !void {
            if (value.len == 0 or value.len > self.refresh_token.len)
                return error.InvalidTestCredential;
            @memcpy(self.refresh_token[0..value.len], value);
            self.refresh_token_len = value.len;
        }

        fn setRefreshMarker(context: *anyopaque, value: []const u8) credential_store.StoreError!void {
            const self: *Platform = @ptrCast(@alignCast(context));
            if (self.marker_write_fails) return error.WriteFailed;
            self.refresh_marker = value[0..credential_store.marker_bytes].*;
        }
        fn getRefreshMarker(context: *anyopaque, output: []u8) credential_store.StoreError!?[]const u8 {
            const self: *Platform = @ptrCast(@alignCast(context));
            if (self.marker_read_fails) return error.ReadFailed;
            const marker = self.refresh_marker orelse return null;
            @memcpy(output[0..marker.len], &marker);
            return output[0..marker.len];
        }
        fn deleteRefreshMarker(context: *anyopaque) credential_store.StoreError!void {
            const self: *Platform = @ptrCast(@alignCast(context));
            if (self.marker_delete_fails) return error.DeleteFailed;
            self.refresh_marker = null;
        }

        fn setRefreshToken(
            context: *anyopaque,
            value: []const u8,
        ) credential_store.StoreError!void {
            const self: *Platform = @ptrCast(@alignCast(context));
            self.credential_write_count += 1;
            if (self.credential_write_fails) return self.credential_write_error;
            if (value.len > self.refresh_token.len) return error.WriteFailed;
            @memcpy(self.refresh_token[0..value.len], value);
            self.refresh_token_len = value.len;
        }

        fn getRefreshToken(
            context: *anyopaque,
            output: []u8,
        ) credential_store.StoreError!?[]const u8 {
            const self: *Platform = @ptrCast(@alignCast(context));
            if (self.credential_read_fails) return self.credential_read_error;
            const len = self.refresh_token_len orelse return null;
            if (len > output.len) return error.ReadFailed;
            @memcpy(output[0..len], self.refresh_token[0..len]);
            return output[0..len];
        }

        fn deleteRefreshToken(context: *anyopaque) credential_store.StoreError!void {
            const self: *Platform = @ptrCast(@alignCast(context));
            if (self.credential_delete_fails) return error.DeleteFailed;
            if (self.refresh_token_len) |len|
                std.crypto.secureZero(u8, self.refresh_token[0..len]);
            self.refresh_token_len = null;
        }

        fn openAuthorizationUrl(context: *anyopaque, _: []const u8) !void {
            const self: *Platform = @ptrCast(@alignCast(context));
            self.authorization_open_count += 1;
            if (self.authorization_open_fails) return error.OpenFailed;
        }

        fn openMetaskPage(context: *anyopaque, url: []const u8) !void {
            const self: *Platform = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, url, contract.recharge_page_url)) {
                self.recharge_open_count += 1;
            } else if (std.mem.eql(u8, url, contract.account_page_url)) {
                self.account_page_open_count += 1;
            } else if (std.mem.eql(u8, url, contract.membership_page_url)) {
                self.membership_open_count += 1;
            } else return error.InvalidUrl;
            if (self.page_open_fails) return error.OpenFailed;
        }

        fn startTimer(
            context: *anyopaque,
            timer_id: u64,
            interval_ns: u64,
            repeats: bool,
        ) !void {
            const self: *Platform = @ptrCast(@alignCast(context));
            std.debug.assert(repeats);
            self.timer_start_count += 1;
            self.last_timer_id = timer_id;
            self.last_timer_interval_ns = interval_ns;
            if (self.timer_start_fails) return error.TimerStartFailed;
        }

        fn cancelTimer(context: *anyopaque, timer_id: u64) !void {
            const self: *Platform = @ptrCast(@alignCast(context));
            self.timer_cancel_count += 1;
            self.last_timer_id = timer_id;
            if (self.timer_cancel_fails) return error.TimerCancelFailed;
        }

        fn nowUnixSeconds(context: *anyopaque) ?i64 {
            const self: *Platform = @ptrCast(@alignCast(context));
            return self.now_unix_seconds;
        }

        fn nowBootSeconds(context: *anyopaque) i64 {
            const self: *Platform = @ptrCast(@alignCast(context));
            return self.boot_seconds orelse self.now_unix_seconds orelse 0;
        }
    };

    pub const Loopback = struct {
        open_fails: bool = false,
        wait_failure: enum { cancelled, deadline_exceeded } = .cancelled,
        open_count: usize = 0,
        wait_count: usize = 0,
        cancel_count: usize = 0,
        close_count: usize = 0,

        pub fn endpoint(self: *Loopback) loopback_impl.Endpoint {
            return .{
                .context = self,
                .open_fn = open,
                .wait_fn = wait,
                .cancel_fn = cancel,
                .close_fn = close,
            };
        }

        fn open(context: *anyopaque) loopback_impl.ServerError!u16 {
            const self: *Loopback = @ptrCast(@alignCast(context));
            self.open_count += 1;
            if (self.open_fails) return error.BindFailed;
            return login_attempt.TestSupport.callback_port;
        }

        fn wait(
            context: *anyopaque,
            _: loopback_impl.RequestSink,
            _: std.Io.Clock.Timestamp,
        ) loopback_impl.ServerError!void {
            const self: *Loopback = @ptrCast(@alignCast(context));
            self.wait_count += 1;
            return switch (self.wait_failure) {
                .cancelled => error.Cancelled,
                .deadline_exceeded => error.DeadlineExceeded,
            };
        }

        fn cancel(context: *anyopaque) void {
            const self: *Loopback = @ptrCast(@alignCast(context));
            self.cancel_count += 1;
        }

        fn close(context: *anyopaque) void {
            const self: *Loopback = @ptrCast(@alignCast(context));
            self.close_count += 1;
        }
    };

    pub fn loopbackEndpoint() loopback_impl.Endpoint {
        return .{
            .context = &loopback_context,
            .open_fn = testLoopbackOpen,
            .wait_fn = testLoopbackWait,
            .cancel_fn = testLoopbackCancel,
            .close_fn = testLoopbackClose,
        };
    }

    /// A grant requested now, as a completed token request leaves it.
    fn issuedGrant(runtime: *Runtime, access_token: []const u8, refresh_token: []const u8, expires_at: i64) !*credentials_impl.Grant {
        const grant = try credentials_impl.TestSupport.issued(runtime.allocator, access_token, refresh_token, expires_at);
        if (runtime.platform) |platform| {
            runtime.request = .{ .wall = platform.wall_clock.nowUnixSeconds(), .boot = platform.boot_clock.nowSeconds() };
            runtime.dateGrant(platform, grant);
        }
        return grant;
    }

    pub fn prepareAuthenticated(
        runtime: *Runtime,
        account_id: []const u8,
        display_name: []const u8,
        access_token: []const u8,
        refresh_token: []const u8,
        expires_at: i64,
    ) !Prepared {
        const transition = try state_impl.TestSupport.prepareAuthenticated(
            &runtime.account,
            try state_impl.AccountIdentity.init(
                account_id,
                display_name,
                "u***@example.com",
                "",
            ),
        );
        return .{
            .transition = transition,
            .grant = try issuedGrant(runtime, access_token, refresh_token, expires_at),
        };
    }

    pub fn prepareAuthenticatedAndSchedule(
        runtime: *Runtime,
        account_id: []const u8,
        display_name: []const u8,
        access_token: []const u8,
        refresh_token: []const u8,
        expires_at: i64,
    ) !Prepared {
        var prepared = try prepareAuthenticated(
            runtime,
            account_id,
            display_name,
            access_token,
            refresh_token,
            expires_at,
        );
        prepared.renewal = .token;
        return prepared;
    }

    pub fn attachPlatform(runtime: *Runtime, platform: *Platform) void {
        std.debug.assert(runtime.platform == null);
        runtime.platform = platform.ports();
    }

    pub fn detachPlatform(runtime: *Runtime) void {
        runtime.platform = null;
    }

    pub fn joinSummary(runtime: *Runtime) void {
        const job = runtime.summary_job orelse
            @panic("test Account has no summary job");
        job.join();
        if (runtime.vip_level_job) |level| level.join();
    }

    pub fn prepareBeginLoginWithoutEffect(runtime: *Runtime) Prepared {
        var begin = switch (runtime.prepareCommand(.begin_login)) {
            .prepared => |prepared| prepared,
            else => @panic("test Account cannot begin login"),
        };
        _ = begin.transition.takeEffect() orelse
            @panic("test login has no OAuth effect");
        return begin;
    }

    pub fn commitBeginLoginWithoutDispatch(runtime: *Runtime) u64 {
        var begin = prepareBeginLoginWithoutEffect(runtime);
        defer begin.deinit();
        runtime.commit(&begin);
        return runtime.account.activeAttempt() orelse
            @panic("test login has no active attempt");
    }

    pub fn prepareLoginExchange(
        runtime: *Runtime,
        input: *login_attempt.CallbackExchangeInput,
    ) Prepared {
        const attempt_id = runtime.account.activeAttempt() orelse
            @panic("test Account has no active login attempt");
        return switch (runtime.prepareLoginExchange(attempt_id, input)) {
            .prepared => |prepared| prepared,
            else => @panic("test Account cannot continue to login exchange"),
        };
    }

    pub fn exchangeInput(
        allocator: std.mem.Allocator,
        code_value: []const u8,
    ) !login_attempt.CallbackExchangeInput {
        return login_attempt.TestSupport.exchangeInput(
            allocator,
            std.testing.io,
            code_value,
            .{ .raw = .fromSeconds(5 * 60), .clock = .boot },
        );
    }

    /// The renewal a due moment starts, whether or not one is due.
    pub fn prepareTokenRefresh(runtime: *Runtime) Prepared {
        return preparedFromState(runtime.account.prepareTokenRefresh());
    }

    pub fn prepareTokenRefreshWithoutEffect(runtime: *Runtime) Prepared {
        var prepared = prepareTokenRefresh(runtime);
        _ = prepared.transition.takeEffect() orelse
            @panic("test token refresh has no effect");
        return prepared;
    }

    pub fn publishFailure(
        runtime: *Runtime,
        attempt_id: u64,
        error_code: contract.ErrorCode,
    ) void {
        runtime.publishFailure(attempt_id, error_code);
    }

    /// A refresh that ended before any HTTP, as the Runtime publishes it.
    pub fn publishUnsentRefreshFailure(runtime: *Runtime, error_code: contract.ErrorCode) void {
        runtime.publishUnsentRefreshFailure(runtime.account.activeAttempt().?, error_code);
    }

    pub fn publishLoginExchange(
        runtime: *Runtime,
        attempt_id: u64,
        input: *login_attempt.CallbackExchangeInput,
    ) void {
        var result: login_attempt.WorkerResult = .{ .exchange = input.take() };
        runtime.effects.loginSink().publish(attempt_id, &result);
    }

    pub fn joinNetwork(runtime: *Runtime) void {
        if (runtime.effects.network) |attempt| attempt.join();
    }

    pub fn occupyEffectQueue(runtime: *Runtime) void {
        std.debug.assert(runtime.effects.queue.entry == null);
        runtime.effects.queue.entry = .{ .attempt_id = 99, .effect = .begin_oauth };
    }

    pub fn clearEffectQueue(runtime: *Runtime) void {
        if (runtime.effects.queue.take()) |entry_value| {
            var entry = entry_value;
            entry.deinit();
        }
    }

    fn testLoopbackOpen(_: *anyopaque) loopback_impl.ServerError!u16 {
        return login_attempt.TestSupport.callback_port;
    }

    fn testLoopbackWait(
        _: *anyopaque,
        _: loopback_impl.RequestSink,
        _: std.Io.Clock.Timestamp,
    ) loopback_impl.ServerError!void {
        return error.Cancelled;
    }

    fn testLoopbackCancel(_: *anyopaque) void {}
    fn testLoopbackClose(_: *anyopaque) void {}
} else struct {};

fn wrapPrepareResult(result: state_impl.PrepareResult) PrepareResult {
    return switch (result) {
        .transition => |transition| .{ .prepared = .{ .transition = transition } },
        .rejected => |error_code| .{ .rejected = error_code },
        .ignored_stale => .ignored_stale,
    };
}

/// Userinfo ends a login only for `authorization_revoked` and `user_not_found`
/// (published integration guide §3.5, §6), which arrive here as
/// `metask_unauthorized`; deleting what is stored may then have failed too.
fn identityKeepsLogin(error_code: contract.ErrorCode) bool {
    return error_code != .metask_unauthorized and !storeDeleteFailure(error_code);
}

/// A write to the store that did not happen, whyever.
fn storeWriteFailure(error_code: contract.ErrorCode) bool {
    return switch (error_code) {
        .credential_store_write_failed, .credential_store_write_locked, .credential_store_write_denied => true,
        else => false,
    };
}

/// A delete from the store that did not happen, whyever.
fn storeDeleteFailure(error_code: contract.ErrorCode) bool {
    return switch (error_code) {
        .credential_store_delete_failed, .credential_store_delete_locked, .credential_store_delete_denied => true,
        else => false,
    };
}

fn preparedFromState(result: state_impl.PrepareResult) Prepared {
    return switch (result) {
        .transition => |transition| .{ .transition = transition },
        .rejected, .ignored_stale => @panic("Account runtime lost its required transition"),
    };
}

/// A read that may succeed later: the store did not answer, was locked or
/// refused, or no memory was left to hold what it answered.
fn restoreUnreadable(err: anyerror) bool {
    return switch (err) {
        error.ReadFailed, error.ReadLocked, error.ReadDenied, error.OutOfMemory => true,
        else => false,
    };
}

fn accountRestoreError(err: anyerror) contract.ErrorCode {
    return switch (err) {
        error.OutOfMemory => .local_resource_exhausted,
        error.ReadFailed, error.ReadLocked, error.ReadDenied, error.DeleteFailed, error.DeleteLocked, error.DeleteDenied => accountStoreError(err),
        error.WriteFailed, error.WriteLocked, error.WriteDenied => .account_operation_failed,
        else => .recovery_state_invalid,
    };
}

fn accountStoreError(err: anyerror) contract.ErrorCode {
    return switch (err) {
        error.ReadFailed => .credential_store_read_failed,
        error.WriteFailed => .credential_store_write_failed,
        error.DeleteFailed => .credential_store_delete_failed,
        error.ReadLocked => .credential_store_read_locked,
        error.WriteLocked => .credential_store_write_locked,
        error.DeleteLocked => .credential_store_delete_locked,
        error.ReadDenied => .credential_store_read_denied,
        error.WriteDenied => .credential_store_write_denied,
        error.DeleteDenied => .credential_store_delete_denied,
        else => .account_operation_failed,
    };
}

fn loginStartError(err: login_attempt.StartError) contract.ErrorCode {
    return switch (err) {
        error.BindFailed => .oauth_bind_failed,
        error.AuthorizationUrlFailed, error.RandomFailed => .oauth_callback_rejected,
        error.ThreadSpawnFailed, error.AlreadyStarted, error.InvalidAttempt => .local_resource_exhausted,
    };
}

const RuntimeTestTransport = struct {
    calls: usize = 0,
    failure: metask_client.TransportError = error.NetworkFailed,
    retired: [32]u8 = undefined,
    retired_len: ?usize = null,
    retire_count: usize = 0,

    fn port(self: *RuntimeTestTransport) metask_client.Transport {
        return .{ .context = self, .perform_fn = perform, .retire_fn = retire };
    }

    fn retire(context: *anyopaque, principal: []const u8) void {
        const self: *RuntimeTestTransport = @ptrCast(@alignCast(context));
        self.retire_count += 1;
        @memcpy(self.retired[0..principal.len], principal);
        self.retired_len = principal.len;
    }

    fn perform(
        context: *anyopaque,
        request: metask_client.Request,
        _: []u8,
    ) metask_client.TransportError!metask_client.Response {
        const self: *RuntimeTestTransport = @ptrCast(@alignCast(context));
        // A revocation runs on its own thread; only the Account calls count.
        if (request.kind == .revoke) return self.failure;
        self.calls += 1;
        return self.failure;
    }
};

fn runtimeTestWake(_: *anyopaque) void {}

fn initRuntimeForUnitTest(transport: *RuntimeTestTransport) !Runtime {
    return Runtime.init(
        std.testing.allocator,
        std.testing.io,
        std.Thread.getCurrentId(),
        transport.port(),
        TestSupport.loopbackEndpoint(),
        .{ .context = transport, .notify_fn = runtimeTestWake },
    );
}

test "authorization lease requires authenticated matching unexpired credentials" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var authenticated = try TestSupport.prepareAuthenticated(
        &runtime,
        "account-1",
        "Metask User",
        "access-token",
        "refresh-token",
        101,
    );
    defer authenticated.deinit();
    runtime.commit(&authenticated);

    var lease = (try runtime.credential()).?;
    defer lease.deinit();
    const generation = lease.authorization_generation;
    try std.testing.expectEqual(generation, runtime.authorization().use().ready);

    // Run preparation must call the lease capability at admission. Neither
    // cached authenticated state nor a matching generation proves the clock
    // still permits a new consumer, and no notification is needed to expire it.
    // Without a wall clock the boot clock alone judges it.
    platform.boot_seconds = 100;
    platform.now_unix_seconds = null;
    try std.testing.expectEqual(generation, runtime.authorization().use().ready);
    platform.boot_seconds = null;
    platform.now_unix_seconds = 101;
    try std.testing.expect((try runtime.credential()) == null);
    try std.testing.expect(runtime.authorization() == .recovering);
    // An ended token stays ended whatever a clock says later.
    platform.now_unix_seconds = 100;
    try std.testing.expect((try runtime.credential()) == null);
    try std.testing.expect(runtime.authorization() == .recovering);
    try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
    try std.testing.expectEqual(generation, runtime.credentials.current.?.generation);
    // Already handed-off owned credentials retain their independent lifetime.
    try std.testing.expectEqualStrings("access-token", lease.access_token);
}

test "a login that ends retires its account's pooled connections once" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var authenticated = try TestSupport.prepareAuthenticated(
        &runtime,
        "account-1",
        "Metask User",
        "access-token",
        "refresh-token",
        101,
    );
    defer authenticated.deinit();
    runtime.commit(&authenticated);
    try std.testing.expectEqual(@as(usize, 0), transport.retire_count);
    try logOut(&runtime);
    try std.testing.expectEqual(@as(usize, 1), transport.retire_count);
    try std.testing.expectEqualStrings("account-1", transport.retired[0..transport.retired_len.?]);
    // Nothing left to retire once the credential is gone.
    var stopped = runtime.prepareShutdown();
    defer stopped.deinit();
    _ = stopped.transition.takeEffect();
    runtime.commit(&stopped);
    try std.testing.expectEqual(@as(usize, 1), transport.retire_count);
}

test "incomplete profile identity still issues an authorization lease" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var authenticated: Prepared = .{
        .grant = try TestSupport.issuedGrant(&runtime, "access-token", "refresh-token", 200),
        .transition = try state_impl.TestSupport.prepareAuthenticated(
            &runtime.account,
            try state_impl.AccountIdentity.init("account-1", "", "", ""),
        ),
    };
    defer authenticated.deinit();
    runtime.commit(&authenticated);

    var lease = (try runtime.credential()).?;
    defer lease.deinit();
    try std.testing.expectEqualStrings("account-1", lease.principal_ref);
    try std.testing.expectEqualStrings("access-token", lease.access_token);
    try std.testing.expectEqual(lease.authorization_generation, runtime.authorization().use().ready);
}

test "the recharge and membership pages open only for an authenticated Account" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }

    try std.testing.expectEqual(
        contract.ErrorCode.invalid_state,
        runtime.openRechargePage().error_code,
    );
    try std.testing.expectEqual(contract.ErrorCode.invalid_state, runtime.openMembershipPage().error_code);

    var authenticated = try TestSupport.prepareAuthenticated(
        &runtime,
        "account-1",
        "Metask User",
        "access-token",
        "refresh-token",
        200,
    );
    defer authenticated.deinit();
    runtime.commit(&authenticated);

    try std.testing.expect(runtime.openRechargePage().accepted);
    try std.testing.expectEqual(@as(usize, 1), platform.recharge_open_count);

    // The page the system would not open is recorded once with its error.
    var records: log.testing.Records = .{ .only = .@"account.operation_failed" };
    runtime.log_sink = records.sink();
    defer runtime.log_sink = null;
    platform.page_open_fails = true;
    const failed = runtime.openRechargePage();
    try std.testing.expect(!failed.accepted);
    try std.testing.expectEqual(
        contract.ErrorCode.account_operation_failed,
        failed.error_code,
    );
    try std.testing.expectEqual(@as(usize, 2), platform.recharge_open_count);
    try std.testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"account.operation_failed", .@"error", .{
        .operation = "open_recharge",
        .reason = "account_operation_failed",
        .@"error" = "OpenFailed",
        .origin = "environment",
    });

    // The membership page opens by the same rules.
    const membership = runtime.openMembershipPage();
    try std.testing.expectEqual(contract.ErrorCode.account_operation_failed, membership.error_code);
    try std.testing.expectEqual(@as(usize, 2), records.count);
    try records.expect(1, .@"account.operation_failed", .@"error", .{ .operation = "open_membership", .reason = "account_operation_failed", .@"error" = "OpenFailed", .origin = "environment" });
    platform.page_open_fails = false;
    try std.testing.expect(runtime.openMembershipPage().accepted);
    try std.testing.expectEqual(@as(usize, 2), platform.membership_open_count);
}

test "prepared attempt disposition distinguishes all four transition classes" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    defer runtime.deinit();

    var no_attempt = runtime.prepareAutomationStart();
    defer no_attempt.deinit();
    try std.testing.expectEqual(
        AttemptDisposition.no_attempt,
        runtime.attemptDisposition(&no_attempt),
    );
    runtime.commit(&no_attempt);

    var starts = switch (runtime.prepareCommand(.begin_login)) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer starts.deinit();
    try std.testing.expectEqual(
        AttemptDisposition.starts,
        runtime.attemptDisposition(&starts),
    );
    _ = starts.transition.takeEffect();
    runtime.commit(&starts);

    var finishes = switch (runtime.prepareCommand(.cancel_operation)) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer finishes.deinit();
    try std.testing.expectEqual(
        AttemptDisposition.finishes,
        runtime.attemptDisposition(&finishes),
    );

    var input = try login_attempt.TestSupport.exchangeInput(
        std.testing.allocator,
        std.testing.io,
        "authorization-code",
        .{ .raw = .fromSeconds(5 * 60), .clock = .boot },
    );
    defer input.deinit();
    var continues = switch (runtime.prepareLoginExchange(
        runtime.account.activeAttempt().?,
        &input,
    )) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer continues.deinit();
    try std.testing.expectEqual(
        AttemptDisposition.continues,
        runtime.attemptDisposition(&continues),
    );
}

test "cold restore alone consumes a retained refresh credential" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{};
    try platform.setStoredRefreshToken("retained-refresh-token");
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }

    var restored = runtime.prepareStart(platform.ports());
    defer restored.deinit();
    try std.testing.expectEqual(contract.AccountState.checking, restored.transition.view().state);
    try std.testing.expect(runtime.takeRefreshAfterCommit(&restored));
    runtime.commit(&restored);

    var refresh = runtime.prepareRestoredRefresh();
    defer refresh.deinit();
    try std.testing.expectEqual(
        AttemptDisposition.starts,
        runtime.attemptDisposition(&refresh),
    );
    try std.testing.expect(refresh.transition.takeEffect().? == .refresh_token);
}

/// Reads a stored login without confirming it: held, nothing underway.
fn holdStoredLogin(runtime: *Runtime, platform: *TestSupport.Platform, refresh_token: []const u8) !void {
    try platform.setStoredRefreshToken(refresh_token);
    var start = runtime.prepareStart(platform.ports());
    defer start.deinit();
    _ = runtime.takeRefreshAfterCommit(&start);
    runtime.commit(&start);
}

test "unauthorized login code exchange preserves the retained credential" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try holdStoredLogin(&runtime, &platform, "retained-refresh");

    _ = TestSupport.commitBeginLoginWithoutDispatch(&runtime);
    var input = try TestSupport.exchangeInput(std.testing.allocator, "authorization-code");
    defer input.deinit();
    var exchange = TestSupport.prepareLoginExchange(&runtime, &input);
    defer exchange.deinit();
    _ = exchange.transition.takeEffect() orelse
        return error.TestUnexpectedResult;
    runtime.commit(&exchange);

    TestSupport.publishFailure(
        &runtime,
        runtime.account.activeAttempt().?,
        .metask_unauthorized,
    );
    var failed = switch (runtime.prepareNextCompletion().?) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer failed.deinit();
    try std.testing.expectEqualStrings(
        "retained-refresh",
        platform.refresh_token[0..platform.refresh_token_len.?],
    );
    runtime.commit(&failed);
    // The held login is still the one to confirm.
    try std.testing.expectEqual(contract.AccountState.checking, runtime.view().state);
    try std.testing.expectEqualStrings("retained-refresh", runtime.credentials.refreshToken().?.view());
}

test "unauthorized login identity validation deletes the newly committed credential" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try holdStoredLogin(&runtime, &platform, "retained-refresh");

    _ = TestSupport.commitBeginLoginWithoutDispatch(&runtime);
    var input = try TestSupport.exchangeInput(std.testing.allocator, "authorization-code");
    defer input.deinit();
    var exchange = TestSupport.prepareLoginExchange(&runtime, &input);
    defer exchange.deinit();
    _ = exchange.transition.takeEffect() orelse
        return error.TestUnexpectedResult;
    runtime.commit(&exchange);

    var grant: ?*credentials_impl.Grant = try credentials_impl.TestSupport.issued(std.testing.allocator, "new-access", "new-refresh", 200);
    var loading_identity = switch (runtime.prepareAuthorizedLogin(
        runtime.account.activeAttempt().?,
        &grant,
    )) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer loading_identity.deinit();
    try std.testing.expectEqualStrings(
        "new-refresh",
        platform.refresh_token[0..platform.refresh_token_len.?],
    );
    _ = loading_identity.transition.takeEffect() orelse
        return error.TestUnexpectedResult;
    runtime.commit(&loading_identity);

    TestSupport.publishFailure(
        &runtime,
        runtime.account.activeAttempt().?,
        .metask_unauthorized,
    );
    var signed_out = switch (runtime.prepareNextCompletion().?) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer signed_out.deinit();
    try std.testing.expectEqual(@as(?usize, null), platform.refresh_token_len);
    runtime.commit(&signed_out);
    try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
    try std.testing.expect((try runtime.credential()) == null);
}

test "a verified login refuses a sign-in and keeps its lease" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var authenticated = try TestSupport.prepareAuthenticated(
        &runtime,
        "account-1",
        "Metask User",
        "access-token",
        "refresh-token",
        200,
    );
    defer authenticated.deinit();
    runtime.commit(&authenticated);
    try std.testing.expect(runtime.prepareCommand(.begin_login) == .rejected);
    var lease = (try runtime.credential()).?;
    defer lease.deinit();
    try std.testing.expectEqualStrings("access-token", lease.access_token);
}

test "healthy refresh window preserves authorization generation" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var authenticated = try TestSupport.prepareAuthenticated(
        &runtime,
        "account-1",
        "Metask User",
        "access-token",
        "refresh-token",
        150,
    );
    defer authenticated.deinit();
    runtime.commit(&authenticated);
    var before = (try runtime.credential()).?;
    const generation = before.authorization_generation;
    before.deinit();

    var refreshing = TestSupport.prepareTokenRefreshWithoutEffect(&runtime);
    defer refreshing.deinit();
    runtime.commit(&refreshing);

    var during = (try runtime.credential()).?;
    defer during.deinit();
    try std.testing.expectEqual(generation, during.authorization_generation);
}

test "unauthorized refresh deletes the retained credential before signing out" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    try platform.setStoredRefreshToken("refresh-token");
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var authenticated = try TestSupport.prepareAuthenticated(
        &runtime,
        "account-1",
        "Metask User",
        "access-token",
        "refresh-token",
        150,
    );
    defer authenticated.deinit();
    runtime.commit(&authenticated);
    var refreshing = TestSupport.prepareTokenRefreshWithoutEffect(&runtime);
    defer refreshing.deinit();
    runtime.commit(&refreshing);

    TestSupport.publishFailure(
        &runtime,
        runtime.account.activeAttempt().?,
        .metask_unauthorized,
    );
    var signed_out = switch (runtime.prepareNextCompletion().?) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer signed_out.deinit();
    try std.testing.expectEqual(@as(?usize, null), platform.refresh_token_len);
    runtime.commit(&signed_out);
    try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
    try std.testing.expectEqual(contract.ErrorCode.metask_unauthorized, runtime.view().error_code);
    try std.testing.expect((try runtime.credential()) == null);
}

test "retry refresh restarts the beat and renews a token that is due" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var authenticated = try TestSupport.prepareAuthenticated(
        &runtime,
        "account-1",
        "Metask User",
        "access-token",
        "refresh-token",
        200,
    );
    defer authenticated.deinit();
    runtime.commit(&authenticated);

    var scheduled = switch (runtime.prepareCommand(.retry_refresh)) {
        .prepared => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(scheduled.attemptId() == null);
    try std.testing.expectEqual(@as(usize, 1), platform.timer_start_count);
    scheduled.deinit();

    platform.now_unix_seconds = 150;
    var refresh = switch (runtime.prepareCommand(.retry_refresh)) {
        .prepared => |value| value,
        else => return error.TestUnexpectedResult,
    };
    defer refresh.deinit();
    try std.testing.expect(refresh.attemptId() != null);
    try std.testing.expect(refresh.transition.takeEffect().? == .refresh_token);
}

test "cold restore request error preserves the retained refresh credential" {
    const RequestErrorTransport = struct {
        fn perform(_: *anyopaque, request: metask_client.Request, output: []u8) metask_client.TransportError!metask_client.Response {
            if (request.kind != .refresh_token or !std.mem.eql(
                u8,
                request.body,
                "grant_type=refresh_token&client_id=metawork&refresh_token=retained-refresh",
            )) return error.ProtocolFailed;
            const body = "{\"error\":\"invalid_request\",\"error_description\":\"client_id required\"}";
            @memcpy(output[0..body.len], body);
            return .{ .status = 400, .body = output[0..body.len] };
        }
    };
    var context: u8 = 0;
    var runtime = Runtime.init(
        std.testing.allocator,
        std.testing.io,
        std.Thread.getCurrentId(),
        .{ .context = &context, .perform_fn = RequestErrorTransport.perform, .retire_fn = metask_client.retireNothing },
        TestSupport.loopbackEndpoint(),
        .{ .context = &context, .notify_fn = runtimeTestWake },
    );
    var platform: TestSupport.Platform = .{};
    try platform.setStoredRefreshToken("retained-refresh");
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var restored = runtime.prepareStart(platform.ports());
    defer restored.deinit();
    try std.testing.expect(runtime.takeRefreshAfterCommit(&restored));
    runtime.commit(&restored);
    var refresh = runtime.prepareRestoredRefresh();
    defer refresh.deinit();
    try std.testing.expect(runtime.admitEffect(&refresh));
    runtime.commit(&refresh);
    runtime.dispatchCommitted();
    TestSupport.joinNetwork(&runtime);
    var failed = switch (runtime.prepareNextCompletion().?) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer failed.deinit();
    runtime.commit(&failed);
    try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
    try std.testing.expectEqual(contract.ErrorCode.token_refresh_failed, runtime.view().error_code);
    try std.testing.expectEqualStrings("retained-refresh", platform.refresh_token[0..platform.refresh_token_len.?]);
}

fn beginTestRefresh(runtime: *Runtime, platform: *TestSupport.Platform) !void {
    TestSupport.attachPlatform(runtime, platform);
    var authenticated = try TestSupport.prepareAuthenticatedAndSchedule(runtime, "account-1", "Metask", "access-token", "refresh-token", 200);
    defer authenticated.deinit();
    runtime.commit(&authenticated);
    var refresh = TestSupport.prepareTokenRefresh(runtime);
    defer refresh.deinit();
    try std.testing.expect(runtime.admitEffect(&refresh));
    runtime.commit(&refresh);
    runtime.dispatchCommitted();
}

/// Commits the renewal the clocks find due and sends it.
fn startDueRenewal(runtime: *Runtime) !void {
    var refresh = runtime.prepareDue() orelse return error.TestUnexpectedResult;
    defer refresh.deinit();
    try std.testing.expect(refresh.attemptId() != null);
    try std.testing.expect(runtime.admitEffect(&refresh));
    runtime.commit(&refresh);
    runtime.dispatchCommitted();
}

fn finishTestRefresh(runtime: *Runtime) !void {
    TestSupport.joinNetwork(runtime);
    var failed = switch (runtime.prepareNextCompletion().?) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer failed.deinit();
    runtime.commit(&failed);
    runtime.dispatchCommitted();
}

test "marker write failure sends no refresh HTTP and remains safely retryable" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{ .marker_write_fails = true };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try beginTestRefresh(&runtime, &platform);
    TestSupport.joinNetwork(&runtime);
    var failed = switch (runtime.prepareNextCompletion().?) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer failed.deinit();
    runtime.commit(&failed);
    runtime.dispatchCommitted();
    try std.testing.expectEqual(@as(usize, 0), transport.calls);
    try std.testing.expect(platform.refresh_marker == null);
    try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
    try std.testing.expectEqual(contract.ErrorCode.credential_store_write_failed, runtime.view().error_code);
    // Nothing was sent, so the session keeps its identity and retries.
    try std.testing.expect(runtime.prepareDue() == null);
    platform.now_unix_seconds = 129;
    try std.testing.expect(runtime.prepareDue() == null);
    platform.now_unix_seconds = 130;
    try startDueRenewal(&runtime);
    try std.testing.expect(runtime.credentials.available());
}

test "a renewal sent without a wall clock dates its token by the boot clock alone" {
    var transport: RotationTestTransport = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    var platform: TestSupport.Platform = .{ .boot_seconds = 500 };
    try platform.setStoredRefreshToken("refresh-token");
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    TestSupport.attachPlatform(&runtime, &platform);
    var authenticated = try TestSupport.prepareAuthenticated(&runtime, "account-1", "Metask", "access-token", "refresh-token", 200);
    defer authenticated.deinit();
    runtime.commit(&authenticated);
    var refresh = TestSupport.prepareTokenRefresh(&runtime);
    defer refresh.deinit();
    try std.testing.expect(runtime.admitEffect(&refresh));
    runtime.commit(&refresh);
    platform.now_unix_seconds = null;
    runtime.dispatchCommitted();
    try finishTestRefresh(&runtime);
    try std.testing.expectEqual(@as(usize, 1), transport.calls);
    try std.testing.expectEqual(contract.ErrorCode.none, runtime.view().error_code);
    try std.testing.expectEqualStrings("new-access", runtime.credentials.accessToken().?);
    try std.testing.expect(runtime.authorization() == .available);
    const times = runtime.credentials.current.?.times.?;
    try std.testing.expect(times.expires.wall == null and times.renews.wall == null);
    try std.testing.expectEqual(@as(i64, 4100), times.expires.boot);
    platform.boot_seconds = 3859;
    try std.testing.expect(runtime.prepareDue() == null);
    platform.boot_seconds = 3860;
    try startDueRenewal(&runtime);
    try finishTestRefresh(&runtime);
}

test "unknown transport result blocks timer retry cancelled reauthentication and restart" {
    for ([_]metask_client.TransportError{ error.NetworkFailed, error.Cancelled, error.DeadlineExceeded }) |failure| {
        var transport: RuntimeTestTransport = .{ .failure = failure };
        var runtime = try initRuntimeForUnitTest(&transport);
        var platform: TestSupport.Platform = .{};
        try platform.setStoredRefreshToken("refresh-token");
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try beginTestRefresh(&runtime, &platform);
        try finishTestRefresh(&runtime);
        try std.testing.expectEqual(@as(usize, 1), transport.calls);
        // The verified session ends now, as a restart would end it.
        try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
        try std.testing.expectEqual(contract.ErrorCode.token_refresh_failed, runtime.view().error_code);
        try std.testing.expect(!runtime.credentials.available());
        // Blocked for good, the token is deleted and revoked.
        try std.testing.expect(platform.refresh_token_len == null and platform.refresh_marker == null);
        try std.testing.expect(runtime.revokes != null);
        try std.testing.expect(runtime.prepareCommand(.retry_refresh) == .rejected);
        // Nothing renews a signed-out Account, however late it is.
        for ([_]i64{ 150, 200, 4000 }) |now| {
            platform.now_unix_seconds = now;
            try std.testing.expect(runtime.prepareDue() == null);
            try std.testing.expect(runtime.authorization() == .signed_out);
        }
        try std.testing.expectEqual(@as(usize, 0), platform.timer_start_count);
        _ = TestSupport.commitBeginLoginWithoutDispatch(&runtime);
        var cancel = switch (runtime.prepareCommand(.cancel_operation)) {
            .prepared => |p| p,
            else => return error.TestUnexpectedResult,
        };
        defer cancel.deinit();
        _ = cancel.transition.takeEffect();
        runtime.commit(&cancel);
        try std.testing.expect(runtime.prepareCommand(.retry_refresh) == .rejected);
        var restarted = try initRuntimeForUnitTest(&transport);
        defer {
            TestSupport.detachPlatform(&restarted);
            restarted.deinit();
        }
        var restored = restarted.prepareStart(platform.ports());
        defer restored.deinit();
        restarted.commit(&restored);
        try std.testing.expect(!restarted.takeRefreshAfterCommit(&restored));
        // Nothing is left to restore.
        try std.testing.expectEqual(contract.AccountState.signed_out, restarted.view().state);
        try std.testing.expectEqual(contract.ErrorCode.none, restarted.view().error_code);
        try std.testing.expectEqual(@as(usize, 1), transport.calls);
    }
}

const ResponseTestTransport = struct {
    status: u16,
    body: []const u8,
    calls: usize = 0,

    fn port(self: *@This()) metask_client.Transport {
        return .{ .context = self, .perform_fn = perform, .retire_fn = metask_client.retireNothing };
    }

    fn perform(context: *anyopaque, request: metask_client.Request, output: []u8) metask_client.TransportError!metask_client.Response {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (request.kind != .refresh_token) return error.ProtocolFailed;
        self.calls += 1;
        @memcpy(output[0..self.body.len], self.body);
        return .{ .status = self.status, .body = output[0..self.body.len], .request_id = log.RequestId.init("gw-final") };
    }
};

test "a refresh answered without a rotation signs out exactly as restore would" {
    const Case = struct { status: u16, body: []const u8, cause: []const u8, blocks: bool };
    for ([_]Case{
        .{ .status = 429, .body = "{}", .cause = "metask_rate_limited", .blocks = true },
        .{ .status = 500, .body = "{}", .cause = "metask_service_unavailable", .blocks = true },
        .{ .status = 503, .body = "{\"error\":\"server_error\"}", .cause = "metask_service_unavailable", .blocks = true },
        .{ .status = 404, .body = "{}", .cause = "metask_protocol_invalid", .blocks = true },
        .{ .status = 200, .body = "{\"access_token\":", .cause = "metask_protocol_invalid", .blocks = true },
        .{ .status = 400, .body = "{\"error\":\"invalid_request\"}", .cause = "", .blocks = false },
        .{ .status = 400, .body = "{\"error\":\"invalid_scope\"}", .cause = "", .blocks = false },
        .{ .status = 401, .body = "{\"error\":\"invalid_client\"}", .cause = "", .blocks = false },
    }) |case| {
        var transport: ResponseTestTransport = .{ .status = case.status, .body = case.body };
        var records: log.testing.Records = .{ .only = .@"account.attempt_finished" };
        var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
        runtime.log_sink = records.sink();
        var platform: TestSupport.Platform = .{};
        try platform.setStoredRefreshToken("refresh-token");
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try beginTestRefresh(&runtime, &platform);
        try finishTestRefresh(&runtime);
        try std.testing.expectEqual(@as(usize, 1), transport.calls);
        try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
        try std.testing.expectEqual(contract.ErrorCode.token_refresh_failed, runtime.view().error_code);
        try std.testing.expectEqualStrings(case.cause, runtime.view().safe_diagnostic);
        try std.testing.expectEqual(@as(usize, 1), records.count);
        try records.expect(0, .@"account.attempt_finished", .@"error", .{
            .action = "refresh_token",
            .outcome = "failed",
            .error_code = "token_refresh_failed",
            .origin = "unknown",
            .renewal = "keep",
            .http_status = case.status,
            .request_id = "gw-final",
        });
        try std.testing.expect(!runtime.credentials.available());
        try std.testing.expect(runtime.authorization() == .signed_out);
        platform.now_unix_seconds = 4000;
        try std.testing.expect(runtime.prepareDue() == null);
        // One that may have been spent is deleted with its marker; one
        // that was not is kept.
        try std.testing.expectEqual(case.blocks, platform.refresh_token_len == null);
        try std.testing.expect(platform.refresh_marker == null);

        // A restart from the same store tries what was kept once more.
        var restarted = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
        defer {
            TestSupport.detachPlatform(&restarted);
            restarted.deinit();
        }
        var restored = restarted.prepareStart(platform.ports());
        defer restored.deinit();
        const restores = restarted.takeRefreshAfterCommit(&restored);
        restarted.commit(&restored);
        try std.testing.expectEqual(!case.blocks, restores);
        if (restores) {
            var restore_refresh = restarted.prepareRestoredRefresh();
            defer restore_refresh.deinit();
            try std.testing.expect(restarted.admitEffect(&restore_refresh));
            restarted.commit(&restore_refresh);
            restarted.dispatchCommitted();
            try finishTestRefresh(&restarted);
        }
        try std.testing.expectEqual(contract.AccountState.signed_out, restarted.view().state);
        try std.testing.expectEqual(if (case.blocks) contract.ErrorCode.none else .token_refresh_failed, restarted.view().error_code);
        try std.testing.expectEqual(@as(usize, if (case.blocks) 1 else 2), transport.calls);
    }
}

test "every Account state answers one authorization" {
    const Use = contract.Authorization.Use;
    var transport: RotationTestTransport = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    try platform.setStoredRefreshToken("refresh-token");
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    // Confirming a stored login: not started, restored, refreshing.
    try std.testing.expectEqual(Use{ .wait = 0 }, runtime.authorization().use());
    var start = runtime.prepareStart(platform.ports());
    defer start.deinit();
    runtime.commit(&start);
    try std.testing.expectEqual(Use{ .wait = 0 }, runtime.authorization().use());
    var restore = runtime.prepareRestoredRefresh();
    defer restore.deinit();
    try std.testing.expect(runtime.admitEffect(&restore));
    runtime.commit(&restore);
    TestSupport.clearEffectQueue(&runtime);
    try std.testing.expectEqual(@as(u64, 0), runtime.authorization().checking);

    var verified_transport: RuntimeTestTransport = .{};
    var verified = try initRuntimeForUnitTest(&verified_transport);
    var verified_platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    TestSupport.attachPlatform(&verified, &verified_platform);
    defer {
        TestSupport.detachPlatform(&verified);
        verified.deinit();
    }
    var authenticated = try TestSupport.prepareAuthenticated(&verified, "account-1", "Metask", "access-token", "refresh-token", 200);
    defer authenticated.deinit();
    verified.commit(&authenticated);
    const generation = verified.credentials.current.?.generation;
    try std.testing.expectEqualStrings("account-1", verified.authorization().available.account_id);
    try std.testing.expectEqual(Use{ .ready = generation }, verified.authorization().use());
    // The identity is borrowed from committed state, not from a copy.
    try std.testing.expectEqual(verified.account.accountId().ptr, verified.authorization().available.account_id.ptr);
    // Without a wall clock the boot clock alone says whether it still holds.
    verified_platform.boot_seconds = 100;
    verified_platform.now_unix_seconds = null;
    try std.testing.expectEqual(Use{ .ready = generation }, verified.authorization().use());
    // An expired token recovers and stays expired whatever a clock says
    // later; an attempt underway always has an outcome.
    verified_platform.boot_seconds = null;
    verified_platform.now_unix_seconds = 200;
    try std.testing.expectEqual(Use{ .wait = 0 }, verified.authorization().use());
    verified_platform.now_unix_seconds = 100;
    try std.testing.expectEqual(@as(u64, 0), verified.authorization().recovering);
    var refresh = TestSupport.prepareTokenRefreshWithoutEffect(&verified);
    defer refresh.deinit();
    verified.commit(&refresh);
    try std.testing.expect(verified.authorization() == .recovering);
    TestSupport.publishUnsentRefreshFailure(&verified, .account_operation_failed);
    var unsent = switch (verified.prepareNextCompletion().?) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer unsent.deinit();
    verified.commit(&unsent);
    try std.testing.expectEqual(Use{ .wait = 1 }, verified.authorization().use());

    // A verified login is never replaced by a sign-in: changing accounts
    // means signing out first.
    try std.testing.expect(verified.prepareCommand(.begin_login) == .rejected);
    try std.testing.expectEqual(Use{ .wait = 1 }, verified.authorization().use());

    try logOut(&verified);
    try std.testing.expect(verified.authorization() == .signed_out);

    for ([_]enum { automation, unavailable, shutdown }{ .automation, .unavailable, .shutdown }) |ending| {
        var other_transport: RuntimeTestTransport = .{};
        var other = try initRuntimeForUnitTest(&other_transport);
        defer other.deinit();
        var prepared = switch (ending) {
            .automation => other.prepareAutomationStart(),
            .unavailable => other.prepareStartUnavailable(),
            .shutdown => other.prepareShutdown(),
        };
        defer prepared.deinit();
        _ = prepared.transition.takeEffect();
        other.commit(&prepared);
        try std.testing.expect(other.authorization() == .signed_out);
    }
}

test "the beat starts a due renewal and no query does" {
    var transport: RotationTestTransport = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    try platform.setStoredRefreshToken("refresh-token");
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    TestSupport.attachPlatform(&runtime, &platform);
    // A token that lives ten seconds is renewed when it ends, not thirty
    // seconds after it came.
    var authenticated = try TestSupport.prepareAuthenticatedAndSchedule(&runtime, "account-1", "Metask", "access-token", "refresh-token", 110);
    defer authenticated.deinit();
    runtime.commit(&authenticated);
    try std.testing.expect(runtime.prepareDue() == null);
    try std.testing.expectEqual(@as(usize, 1), platform.timer_start_count);
    try std.testing.expectEqual(beat_interval_ns, platform.last_timer_interval_ns);
    const generation = runtime.credentials.current.?.generation;
    try std.testing.expectEqual(@as(?i64, 110), runtime.renew_at.?.wall);
    platform.now_unix_seconds = 109;
    try std.testing.expect(runtime.prepareDue() == null);
    // However late the beat, a query only reads.
    platform.now_unix_seconds = 230;
    for (0..3) |_| try std.testing.expectEqual(contract.Authorization.Use{ .wait = 0 }, runtime.authorization().use());
    try std.testing.expect(runtime.account.activeAttempt() == null);
    try std.testing.expectEqual(@as(usize, 1), platform.timer_start_count);

    try startDueRenewal(&runtime);
    // An attempt underway is the recovery; nothing starts beside it.
    try std.testing.expect(runtime.prepareDue() == null);
    try finishTestRefresh(&runtime);
    try std.testing.expectEqual(contract.Authorization.Use{ .ready = runtime.credentials.current.?.generation }, runtime.authorization().use());
    try std.testing.expect(runtime.credentials.current.?.generation != generation);
    try std.testing.expectEqual(@as(u64, 1), runtime.renewal_epoch);
    try std.testing.expectEqual(@as(usize, 1), transport.calls);
    // The new token is due four minutes before its own expiry.
    platform.now_unix_seconds = 3589;
    try std.testing.expect(runtime.prepareDue() == null);
    platform.now_unix_seconds = 3590;
    try startDueRenewal(&runtime);
    try finishTestRefresh(&runtime);
    try std.testing.expectEqual(@as(usize, 1), platform.timer_start_count);
}

test "a confirmation missed during a login starts when the login ends" {
    const Ending = enum { cancelled, callback_failed, deadline };
    for ([_]Ending{ .cancelled, .callback_failed, .deadline }) |ending| {
        var transport: ConfirmTransport = .{};
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try startStoredLogin(&runtime, &platform);

        const login = TestSupport.commitBeginLoginWithoutDispatch(&runtime);
        platform.now_unix_seconds = 140;
        try std.testing.expect(runtime.prepareDue() == null);
        // Signing in changes nothing a consumer waits for.
        try std.testing.expect(runtime.authorization() == .checking);
        switch (ending) {
            .cancelled => {
                var cancel = switch (runtime.prepareCommand(.cancel_operation)) {
                    .prepared => |prepared| prepared,
                    else => return error.TestUnexpectedResult,
                };
                defer cancel.deinit();
                _ = cancel.transition.takeEffect();
                runtime.commit(&cancel);
            },
            .callback_failed, .deadline => {
                var result: login_attempt.WorkerResult = .{ .failed = .fromCode(if (ending == .deadline)
                    .deadline_exceeded
                else
                    .oauth_callback_rejected) };
                runtime.effects.loginSink().publish(login, &result);
                var failed = switch (runtime.prepareNextCompletion().?) {
                    .prepared => |prepared| prepared,
                    else => return error.TestUnexpectedResult,
                };
                defer failed.deinit();
                runtime.commit(&failed);
                runtime.dispatchCommitted();
            },
        }
        try std.testing.expectEqual(contract.AccountState.checking, runtime.view().state);
        try std.testing.expect(runtime.authorization() == .checking);
        var refresh = runtime.prepareDue() orelse return error.TestUnexpectedResult;
        defer refresh.deinit();
        try std.testing.expect(refresh.transition.takeEffect().? == .refresh_token);
    }
}

test "a login's exchanged token replaces the held one and is kept while its identity cannot be read" {
    var transport: ConfirmTransport = .{};
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try startStoredLogin(&runtime, &platform);
    transport.refresh = .answered;
    transport.identity = .unavailable;
    try loginAgain(&runtime);
    try expectUnconfirmed(&runtime, .metask_service_unavailable);
    // The held login's token, overwritten, is revoked.
    try joinRevokes(&runtime);
    try std.testing.expectEqual(@as(usize, 1), transport.revokes.load(.acquire));
    // The unsent confirmation counted once; the login's exchange answered second.
    try std.testing.expectEqualStrings("next-refresh", platform.refresh_token[0..platform.refresh_token_len.?]);
    try std.testing.expectEqualStrings("next-access", runtime.credentials.accessToken().?);
    // A new login backs off from the start and asks only for its identity.
    try std.testing.expectEqual(@as(i64, 130), runtime.renew_at.?.boot);
    transport.identity = .answered;
    platform.now_unix_seconds = 130;
    try startDueRenewal(&runtime);
    try settleAttempt(&runtime);
    try std.testing.expect(runtime.authorization() == .available);
    try std.testing.expectEqual(@as(usize, 2), transport.refreshes);
    try std.testing.expectEqual(@as(usize, 2), transport.identities);
}

test "either clock ends a token and starts its renewal" {
    const Clocks = struct { wall: i64, boot: i64 };
    // The wall clock set back, then set forward.
    for ([_]Clocks{ .{ .wall = 100, .boot = 600 }, .{ .wall = 1100, .boot = 500 } }) |clocks| {
        var transport: RuntimeTestTransport = .{};
        var runtime = try initRuntimeForUnitTest(&transport);
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 1000, .boot_seconds = 500 };
        TestSupport.attachPlatform(&runtime, &platform);
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        var authenticated = try TestSupport.prepareAuthenticatedAndSchedule(&runtime, "account-1", "Metask", "access-token", "refresh-token", 1100);
        defer authenticated.deinit();
        runtime.commit(&authenticated);
        try std.testing.expect(runtime.prepareDue() == null);
        platform.now_unix_seconds = clocks.wall;
        platform.boot_seconds = clocks.boot;
        try std.testing.expect((try runtime.credential()) == null);
        try std.testing.expect(runtime.authorization() == .recovering);
        var refresh = runtime.prepareDue() orelse return error.TestUnexpectedResult;
        defer refresh.deinit();
        try std.testing.expect(refresh.transition.takeEffect().? == .refresh_token);
    }
}

/// The whole logout: one commit, whatever the store answered.
fn logOut(runtime: *Runtime) !void {
    var logout = switch (runtime.prepareCommand(.logout)) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer logout.deinit();
    // It starts nothing; an operation underway is given up by it.
    try std.testing.expect(logout.transition.takeEffect() == null);
    try std.testing.expect(logout.attemptId() == runtime.account.activeAttempt());
    runtime.commit(&logout);
}

/// Exchanges a code for tokens, then asks for their identity.
fn loginAgain(runtime: *Runtime) !void {
    _ = TestSupport.commitBeginLoginWithoutDispatch(runtime);
    var input = try TestSupport.exchangeInput(std.testing.allocator, "authorization-code");
    defer input.deinit();
    var exchange = TestSupport.prepareLoginExchange(runtime, &input);
    defer exchange.deinit();
    try std.testing.expect(runtime.admitEffect(&exchange));
    runtime.commit(&exchange);
    runtime.dispatchCommitted();
    try settleAttempt(runtime);
}

test "a logout is one commit whether it deleted everything, nothing, all but the token, or all but its marker" {
    const Outcome = enum { done, marker_kept, token_kept, marker_left };
    for (std.enums.values(Outcome)) |outcome| {
        var transport: ConfirmTransport = .{ .refresh = .answered };
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{
            .now_unix_seconds = 100,
            .marker_write_fails = outcome == .marker_kept,
            .credential_delete_fails = outcome == .token_kept,
            .marker_delete_fails = outcome == .marker_left,
        };
        try platform.setStoredRefreshToken("refresh-token");
        TestSupport.attachPlatform(&runtime, &platform);
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        var authenticated = try TestSupport.prepareAuthenticatedAndSchedule(&runtime, "account-1", "Metask", "access-token", "refresh-token", 200);
        defer authenticated.deinit();
        runtime.commit(&authenticated);
        try logOut(&runtime);
        switch (outcome) {
            .done, .marker_left => {
                // A marker without its token blocks nothing: no failure.
                try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
                try std.testing.expectEqual(contract.ErrorCode.none, runtime.view().error_code);
                try std.testing.expect(runtime.credentials.current == null and !runtime.account.residue());
                try std.testing.expect(platform.refresh_token_len == null);
                try std.testing.expectEqual(outcome == .marker_left, platform.refresh_marker != null);
                continue;
            },
            .marker_kept => {
                // Nothing was deleted, so the login goes on with what it holds.
                try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
                try std.testing.expectEqualStrings("access-token", runtime.credentials.accessToken().?);
                try std.testing.expect(platform.refresh_marker == null);
            },
            .token_kept => {
                // No login is held any more; what is stored is blocked.
                try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
                try std.testing.expectEqual(contract.ErrorCode.credential_store_delete_failed, runtime.view().error_code);
                try std.testing.expect(runtime.account.residue() and runtime.credentials.current == null);
                try std.testing.expect(platform.refresh_token_len != null and platform.refresh_marker != null);
                try std.testing.expect(runtime.authorization() == .signed_out);
            },
        }
        // Logging out again finishes what could not be deleted.
        platform.marker_write_fails = false;
        platform.credential_delete_fails = false;
        try logOut(&runtime);
        try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
        try std.testing.expect(!runtime.account.residue());
        try std.testing.expect(platform.refresh_token_len == null and platform.refresh_marker == null);
        try std.testing.expect(runtime.prepareCommand(.logout) == .rejected);
    }
}

test "a login that ends keeps no credential and its tokens are inspected until they end" {
    const Ending = enum { logout, renewal, login_identity, confirmation };
    const Inspection = struct {
        seen: [2][]const u8 = undefined,
        count: usize = 0,
        fn visit(context: *anyopaque, token: []const u8) std.mem.Allocator.Error!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.seen[self.count] = token;
            self.count += 1;
        }
    };
    for (std.enums.values(Ending)) |ending| {
        // Only an identity the server says is gone ends a held login.
        var transport: ConfirmTransport = .{ .refresh = if (ending == .renewal) .lost else .answered, .identity = .revoked };
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        switch (ending) {
            .confirmation => try startStoredLogin(&runtime, &platform),
            .login_identity => {
                try holdStoredLogin(&runtime, &platform, "refresh-token");
                try loginAgain(&runtime);
            },
            .logout, .renewal => {
                TestSupport.attachPlatform(&runtime, &platform);
                var authenticated = try TestSupport.prepareAuthenticatedAndSchedule(&runtime, "account-1", "Metask", "access-token", "refresh-token", 200);
                defer authenticated.deinit();
                runtime.commit(&authenticated);
                if (ending == .logout) {
                    try logOut(&runtime);
                } else {
                    platform.now_unix_seconds = 130;
                    try startDueRenewal(&runtime);
                    try settleAttempt(&runtime);
                }
            },
        }
        try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
        try std.testing.expect(runtime.credentials.current == null);
        const expected: []const []const u8 = switch (ending) {
            .logout, .renewal => &.{"access-token"},
            .login_identity, .confirmation => &.{"new-access"},
        };
        var inspection: Inspection = .{};
        try runtime.accessTokenProjection().visit(&inspection, Inspection.visit);
        try std.testing.expectEqual(expected.len, inspection.count);
        for (expected, inspection.seen[0..inspection.count]) |token, seen| try std.testing.expectEqualStrings(token, seen);
        var retired = runtime.credentials.retired;
        while (retired) |grant| : (retired = grant.next) try std.testing.expect(!grant.refresh_token.owned);
        // A minute past the latest moment the server can have meant.
        const ends: i64 = switch (ending) {
            .logout, .renewal => 260,
            .login_identity, .confirmation => 3760,
        };
        platform.boot_seconds = ends - 1;
        platform.now_unix_seconds = 100_000;
        while (runtime.expiredGrant()) |grant| runtime.forgetGrant(grant);
        try std.testing.expect(runtime.credentials.retired != null);
        platform.boot_seconds = ends;
        const last = runtime.expiredGrant().?;
        try std.testing.expectEqualStrings(expected[0], last.accessToken().?);
        runtime.forgetGrant(last);
        try std.testing.expect(runtime.credentials.retired == null);
    }
}

const RotationTestTransport = struct {
    identity_failure: bool = false,
    unsent_failures_remaining: usize = 0,
    calls: usize = 0,
    fn port(self: *@This()) metask_client.Transport {
        return .{ .context = self, .perform_fn = perform, .retire_fn = metask_client.retireNothing };
    }
    fn perform(context: *anyopaque, request: metask_client.Request, output: []u8) metask_client.TransportError!metask_client.Response {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (request.kind == .refresh_token and self.unsent_failures_remaining != 0) {
            self.unsent_failures_remaining -= 1;
            return error.NetworkNotSent;
        }
        const body = if (request.kind == .refresh_token or request.kind == .exchange_code)
            "{\"access_token\":\"new-access\",\"refresh_token\":\"new-refresh\",\"token_type\":\"Bearer\",\"expires_in\":3600}"
        else if (request.kind == .userinfo and self.identity_failure)
            "{\"error\":\"invalid_token\"}"
        else
            return error.ProtocolFailed;
        @memcpy(output[0..body.len], body);
        return .{ .status = if (request.kind == .userinfo) 401 else 200, .body = output[0..body.len] };
    }
};

const ConfirmTransport = struct {
    refresh: enum { unsent, lost, answered } = .unsent,
    identity: enum { unavailable, revoked, malformed, answered, other_account, token_refused } = .answered,
    refreshes: usize = 0,
    identities: usize = 0,
    revokes: std.atomic.Value(usize) = .init(0),

    fn runtimeFor(self: *@This()) Runtime {
        return Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), .{ .context = self, .perform_fn = perform, .retire_fn = metask_client.retireNothing }, TestSupport.loopbackEndpoint(), .{ .context = self, .notify_fn = runtimeTestWake });
    }

    fn perform(context: *anyopaque, request: metask_client.Request, output: []u8) metask_client.TransportError!metask_client.Response {
        const self: *@This() = @ptrCast(@alignCast(context));
        const body = switch (request.kind) {
            .refresh_token, .exchange_code => blk: {
                self.refreshes += 1;
                switch (self.refresh) {
                    .unsent => return error.NetworkNotSent,
                    .lost => return error.NetworkFailed,
                    .answered => {},
                }
                // A rotation always brings another refresh token.
                break :blk if (self.refreshes % 2 == 1)
                    "{\"access_token\":\"new-access\",\"refresh_token\":\"new-refresh\",\"token_type\":\"Bearer\",\"expires_in\":3600}"
                else
                    "{\"access_token\":\"next-access\",\"refresh_token\":\"next-refresh\",\"token_type\":\"Bearer\",\"expires_in\":3600}";
            },
            .userinfo => blk: {
                self.identities += 1;
                break :blk switch (self.identity) {
                    .unavailable => return .{ .status = 503, .body = "" },
                    .revoked => "{\"error\":\"authorization_revoked\"}",
                    .malformed => "{}",
                    .answered => "{\"sub\":\"account-1\",\"name\":\"Metask\",\"client_id\":\"metawork\",\"authorization_id\":\"authorization-1\"}",
                    .other_account => "{\"sub\":\"account-2\",\"name\":\"Other\",\"client_id\":\"metawork\",\"authorization_id\":\"authorization-2\"}",
                    .token_refused => "{\"error\":\"invalid_token\"}",
                };
            },
            .revoke => {
                _ = self.revokes.fetchAdd(1, .acq_rel);
                return .{ .status = 200, .body = output[0..0] };
            },
            else => return error.ProtocolFailed,
        };
        @memcpy(output[0..body.len], body);
        const refused = request.kind == .userinfo and (self.identity == .revoked or self.identity == .token_refused);
        return .{ .status = if (refused) 401 else 200, .body = output[0..body.len] };
    }
};

fn joinRevokes(runtime: *Runtime) !void {
    while (runtime.revokes) |job| {
        while (!job.finished.load(.acquire)) try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        runtime.reapAbandoned();
    }
}

/// Starts over a stored login and lets its first confirmation end.
fn startStoredLogin(runtime: *Runtime, platform: *TestSupport.Platform) !void {
    try platform.setStoredRefreshToken("refresh-token");
    var start = runtime.prepareStart(platform.ports());
    defer start.deinit();
    try std.testing.expect(runtime.takeRefreshAfterCommit(&start));
    runtime.commit(&start);
    var refresh = runtime.prepareRestoredRefresh();
    defer refresh.deinit();
    try std.testing.expect(runtime.admitEffect(&refresh));
    runtime.commit(&refresh);
    runtime.dispatchCommitted();
    try settleAttempt(runtime);
}

fn settleAttempt(runtime: *Runtime) !void {
    while (runtime.account.activeAttempt() != null) {
        TestSupport.joinNetwork(runtime);
        var next = switch (runtime.prepareNextCompletion().?) {
            .prepared => |prepared| prepared,
            else => return error.TestUnexpectedResult,
        };
        defer next.deinit();
        try std.testing.expect(runtime.admitEffect(&next));
        runtime.commit(&next);
        runtime.dispatchCommitted();
    }
}

fn expectUnconfirmed(runtime: *Runtime, error_code: contract.ErrorCode) !void {
    try std.testing.expectEqual(contract.AccountState.checking, runtime.view().state);
    try std.testing.expectEqual(error_code, runtime.view().error_code);
    try std.testing.expect(runtime.view().actions.retry);
    try std.testing.expect(runtime.authorization() == .checking);
}

test "a stored login confirmed by nothing sent is tried every thirty seconds, by a bad answer ever less often" {
    var transport: ConfirmTransport = .{};
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try startStoredLogin(&runtime, &platform);
    var now: i64 = 100;
    for (1..4) |failures| {
        try expectUnconfirmed(&runtime, .metask_service_unavailable);
        try std.testing.expectEqual(contract.Authorization.Use{ .wait = failures }, runtime.authorization().use());
        try std.testing.expect(platform.refresh_marker == null);
        now += 30;
        platform.now_unix_seconds = now - 1;
        try std.testing.expect(runtime.prepareDue() == null);
        platform.now_unix_seconds = now;
        // The last one reaches the server; its identity does not come.
        if (failures == 3) transport = .{ .refresh = .answered, .identity = .unavailable, .refreshes = transport.refreshes };
        try startDueRenewal(&runtime);
        try settleAttempt(&runtime);
    }
    for ([_]i64{ 30, 60, 120, 300, 300 }) |delay| {
        try expectUnconfirmed(&runtime, .metask_service_unavailable);
        now += delay;
        platform.now_unix_seconds = now - 1;
        try std.testing.expect(runtime.prepareDue() == null);
        platform.now_unix_seconds = now;
        try startDueRenewal(&runtime);
        try std.testing.expectEqual(contract.ErrorCode.metask_service_unavailable, runtime.view().error_code);
        try std.testing.expect(!runtime.view().actions.retry);
        try settleAttempt(&runtime);
    }
    try std.testing.expectEqual(@as(usize, 4), transport.refreshes);
    try std.testing.expectEqual(@as(usize, 6), transport.identities);
    // Someone is there for it: at once when the last attempt is thirty
    // seconds old, and patient from the start again.
    platform.now_unix_seconds = now + 29;
    runtime.expedite();
    try std.testing.expect(runtime.prepareDue() == null);
    platform.now_unix_seconds = now + 30;
    try startDueRenewal(&runtime);
    try settleAttempt(&runtime);
    platform.now_unix_seconds = now + 60;
    transport.identity = .answered;
    try startDueRenewal(&runtime);
    try settleAttempt(&runtime);
    try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
    try std.testing.expectEqual(contract.ErrorCode.none, runtime.view().error_code);
    try std.testing.expect(runtime.authorization() == .available);
    try std.testing.expectEqual(@as(usize, 1), platform.credential_write_count);
    try std.testing.expectEqual(@as(usize, 0), runtime.confirm_failures);
}

test "a reason to try now renews nothing that is fine" {
    var transport: ConfirmTransport = .{ .refresh = .answered };
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try startStoredLogin(&runtime, &platform);
    try std.testing.expect(runtime.authorization() == .available);
    const renews_at = runtime.renew_at.?;
    platform.now_unix_seconds = 1000;
    runtime.expedite();
    try std.testing.expect(runtime.prepareDue() == null);
    try std.testing.expect(std.meta.eql(renews_at, runtime.renew_at.?));
    try std.testing.expectEqual(@as(usize, 1), transport.refreshes);
}

test "a reason to try now that comes while a confirmation is underway still counts" {
    for ([_]bool{ false, true }) |expedited| {
        var transport: ConfirmTransport = .{ .refresh = .answered, .identity = .unavailable };
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try startStoredLogin(&runtime, &platform);
        platform.now_unix_seconds = 130;
        try startDueRenewal(&runtime);
        if (expedited) runtime.expedite();
        try settleAttempt(&runtime);
        // The wait after it is the first one again, not the second.
        try std.testing.expectEqual(@as(i64, if (expedited) 160 else 190), runtime.renew_at.?.boot);
    }
}

test "a 401 that does not say why asks who the login is, and only Metask's answer ends it" {
    const Case = enum { same, unavailable, other_account, revoked, token_refused };
    for (std.enums.values(Case)) |case| {
        var transport: ConfirmTransport = .{ .refresh = .answered };
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try startStoredLogin(&runtime, &platform);
        const renews_at = runtime.renew_at.?;
        transport.identity = switch (case) {
            .same => .answered,
            .unavailable => .unavailable,
            .other_account => .other_account,
            .revoked => .revoked,
            .token_refused => .token_refused,
        };
        runtime.reportUnauthorized(runtime.credentials.current.?.generation, .other);
        try startDueRenewal(&runtime);
        try std.testing.expect(runtime.account.verifying());
        try std.testing.expect(runtime.authorization() == .available);
        try settleAttempt(&runtime);
        switch (case) {
            // Nothing found out: nothing shown, nothing rescheduled.
            .same, .unavailable => {
                try std.testing.expect(runtime.authorization() == .available);
                try std.testing.expectEqual(contract.ErrorCode.none, runtime.view().error_code);
                try std.testing.expect(std.meta.eql(renews_at, runtime.renew_at.?));
            },
            .other_account, .revoked => {
                try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
                try std.testing.expect(platform.refresh_token_len == null);
                // Another account's token is revoked as it is deleted; one
                // Metask already revoked is not asked about again.
                try joinRevokes(&runtime);
                try std.testing.expectEqual(@as(usize, if (case == .other_account) 1 else 0), transport.revokes.load(.acquire));
            },
            // The access token itself: renewed once the minute is over.
            .token_refused => {
                try std.testing.expect(runtime.authorization() == .available);
                platform.now_unix_seconds = 159;
                try std.testing.expect(runtime.prepareDue() == null);
                platform.now_unix_seconds = 160;
                try startDueRenewal(&runtime);
                try std.testing.expect(runtime.account.refreshInFlight());
                try settleAttempt(&runtime);
                try std.testing.expectEqual(@as(usize, 2), transport.refreshes);
            },
        }
    }
}

test "a 401 on the token renews it at once, and only for the current token" {
    var transport: ConfirmTransport = .{ .refresh = .answered };
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try startStoredLogin(&runtime, &platform);
    const generation = runtime.credentials.current.?.generation;
    // Another token's 401 says nothing about this one.
    runtime.reportUnauthorized(generation + 1, .token);
    try std.testing.expect(runtime.prepareDue() == null);
    // Its own renews it now, however far its renewal point is.
    runtime.reportUnauthorized(generation, .token);
    try startDueRenewal(&runtime);
    try std.testing.expect(runtime.account.refreshInFlight());
    try settleAttempt(&runtime);
    const renewed = runtime.credentials.current.?.generation;
    try std.testing.expect(renewed != generation);
    // The old token's late 401 is ignored; the new one's waits out the minute.
    runtime.reportUnauthorized(generation, .token);
    try std.testing.expect(runtime.prepareDue() == null);
    runtime.reportUnauthorized(renewed, .token);
    platform.now_unix_seconds = 159;
    try std.testing.expect(runtime.prepareDue() == null);
    platform.now_unix_seconds = 160;
    try startDueRenewal(&runtime);
    try std.testing.expect(runtime.account.refreshInFlight());
    try settleAttempt(&runtime);
    try std.testing.expectEqual(@as(usize, 3), transport.refreshes);
}

test "a stored login whose confirmation was sent and lost is signed out for good" {
    var transport: ConfirmTransport = .{};
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try startStoredLogin(&runtime, &platform);
    try expectUnconfirmed(&runtime, .metask_service_unavailable);
    transport.refresh = .lost;
    platform.now_unix_seconds = 130;
    try startDueRenewal(&runtime);
    try settleAttempt(&runtime);
    try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
    // What may have been spent is deleted and revoked.
    try std.testing.expect(platform.refresh_token_len == null and platform.refresh_marker == null);
    runtime.expedite();
    for ([_]i64{ 160, 1000, 100_000 }) |now| {
        platform.now_unix_seconds = now;
        try std.testing.expect(runtime.prepareDue() == null);
    }
    try std.testing.expectEqual(@as(usize, 2), transport.refreshes);
}

test "an exchanged token is kept while its identity cannot be reached" {
    for ([_]bool{ true, false }) |valid| {
        var transport: ConfirmTransport = .{ .refresh = .answered, .identity = .unavailable };
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try startStoredLogin(&runtime, &platform);
        try expectUnconfirmed(&runtime, .metask_service_unavailable);
        try std.testing.expectEqualStrings("new-refresh", platform.refresh_token[0..platform.refresh_token_len.?]);
        transport.identity = if (valid) .answered else .revoked;
        platform.now_unix_seconds = 130;
        try startDueRenewal(&runtime);
        try settleAttempt(&runtime);
        try std.testing.expectEqual(@as(usize, 1), transport.refreshes);
        try std.testing.expectEqual(@as(usize, 2), transport.identities);
        if (valid) {
            try std.testing.expect(runtime.authorization() == .available);
        } else {
            try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
            try std.testing.expectEqual(contract.ErrorCode.metask_unauthorized, runtime.view().error_code);
            try std.testing.expect(platform.refresh_token_len == null);
        }
    }
    // Once the exchanged token itself is due, it is exchanged before it is used.
    var transport: ConfirmTransport = .{ .refresh = .answered, .identity = .unavailable };
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try startStoredLogin(&runtime, &platform);
    platform.now_unix_seconds = 3610;
    try startDueRenewal(&runtime);
    try settleAttempt(&runtime);
    try std.testing.expectEqual(@as(usize, 2), transport.refreshes);
    try expectUnconfirmed(&runtime, .metask_service_unavailable);
}

test "a login that cannot be confirmed can be retried or replaced and is kept otherwise" {
    const Ending = enum { cancelled, callback_failed, exchange_failed, identity_failed };
    for ([_]Ending{ .cancelled, .callback_failed, .exchange_failed, .identity_failed }) |ending| {
        var transport: ConfirmTransport = .{};
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        // Nothing to retry or replace before it was ever tried.
        try std.testing.expect(runtime.prepareCommand(.retry_refresh) == .rejected);
        try std.testing.expect(runtime.prepareCommand(.begin_login) == .rejected);
        try startStoredLogin(&runtime, &platform);
        platform.now_unix_seconds = 130;
        try startDueRenewal(&runtime);
        try std.testing.expect(runtime.prepareCommand(.retry_refresh) == .rejected);
        // A sign-in is taken while the confirmation is underway; it waits.
        var waiting = switch (runtime.prepareCommand(.begin_login)) {
            .prepared => |prepared| prepared,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expect(waiting.transition.loginWaits());
        waiting.deinit();
        try settleAttempt(&runtime);
        // Nothing was sent: the next try is thirty seconds on.
        try std.testing.expectEqual(@as(i64, 160), runtime.renew_at.?.boot);
        // At once, and patient from the start again.
        var retry = switch (runtime.prepareCommand(.retry_refresh)) {
            .prepared => |prepared| prepared,
            else => return error.TestUnexpectedResult,
        };
        defer retry.deinit();
        try std.testing.expect(runtime.admitEffect(&retry));
        runtime.commit(&retry);
        runtime.dispatchCommitted();
        try settleAttempt(&runtime);
        try std.testing.expectEqual(@as(usize, 3), transport.refreshes);
        try std.testing.expectEqual(@as(i64, 160), runtime.renew_at.?.boot);

        const login = TestSupport.commitBeginLoginWithoutDispatch(&runtime);
        try std.testing.expect(runtime.authorization() == .checking);
        platform.now_unix_seconds = 200;
        try std.testing.expect(runtime.prepareDue() == null);
        switch (ending) {
            .cancelled => {
                var cancel = switch (runtime.prepareCommand(.cancel_operation)) {
                    .prepared => |prepared| prepared,
                    else => return error.TestUnexpectedResult,
                };
                defer cancel.deinit();
                _ = cancel.transition.takeEffect();
                runtime.commit(&cancel);
                try expectUnconfirmed(&runtime, .user_cancelled);
            },
            .callback_failed => {
                var result: login_attempt.WorkerResult = .{ .failed = .fromCode(.oauth_callback_rejected) };
                runtime.effects.loginSink().publish(login, &result);
                var failed = switch (runtime.prepareNextCompletion().?) {
                    .prepared => |prepared| prepared,
                    else => return error.TestUnexpectedResult,
                };
                defer failed.deinit();
                runtime.commit(&failed);
                try expectUnconfirmed(&runtime, .oauth_callback_rejected);
            },
            .exchange_failed, .identity_failed => {
                if (ending == .identity_failed) transport.refresh = .answered;
                transport.identity = .unavailable;
                var input = try TestSupport.exchangeInput(std.testing.allocator, "authorization-code");
                defer input.deinit();
                var exchange = TestSupport.prepareLoginExchange(&runtime, &input);
                defer exchange.deinit();
                try std.testing.expect(runtime.admitEffect(&exchange));
                runtime.commit(&exchange);
                runtime.dispatchCommitted();
                try settleAttempt(&runtime);
                if (ending == .exchange_failed) try expectUnconfirmed(&runtime, .metask_service_unavailable);
            },
        }
        if (ending == .identity_failed) {
            // The new token replaced the stored one and is kept: its identity
            // is asked again from the start of the backoff.
            try expectUnconfirmed(&runtime, .metask_service_unavailable);
            try std.testing.expectEqual(@as(i64, 230), runtime.renew_at.?.boot);
            continue;
        }
        try std.testing.expectEqual(@as(i64, 160), runtime.renew_at.?.boot);
        const refreshes = transport.refreshes;
        try startDueRenewal(&runtime);
        try settleAttempt(&runtime);
        try std.testing.expectEqual(refreshes + 1, transport.refreshes);
    }
}

test "failed replacement save retains matching marker and forbids another attempt" {
    var transport: RotationTestTransport = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    var platform: TestSupport.Platform = .{ .credential_write_fails = true };
    try platform.setStoredRefreshToken("refresh-token");
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try beginTestRefresh(&runtime, &platform);
    try finishTestRefresh(&runtime);
    try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
    try std.testing.expectEqual(contract.ErrorCode.token_refresh_failed, runtime.view().error_code);
    try std.testing.expectEqualStrings("credential_store_write_failed", runtime.view().safe_diagnostic);
    try std.testing.expect(!runtime.credentials.available());
    try std.testing.expectEqualStrings("refresh-token", platform.refresh_token[0..platform.refresh_token_len.?]);
    try std.testing.expect(runtime.prepareCommand(.retry_refresh) == .rejected);
    var restored = try credential_store.restore(std.testing.allocator, platform.ports().credentials);
    defer restored.deinit();
    try std.testing.expect(restored == .blocked);
    try std.testing.expectEqual(@as(usize, 1), transport.calls);
}

test "a rotation answered when no memory is left is saved and installed" {
    const Exhausting = struct {
        memory: std.testing.FailingAllocator,
        fn perform(context: *anyopaque, request: metask_client.Request, output: []u8) metask_client.TransportError!metask_client.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (request.kind != .refresh_token) return error.ProtocolFailed;
            self.memory.fail_index = self.memory.alloc_index;
            const body = "{\"access_token\":\"" ++ longest_access ++ "\",\"refresh_token\":\"" ++ longest_refresh ++ "\",\"token_type\":\"Bearer\",\"expires_in\":3600}";
            @memcpy(output[0..body.len], body);
            return .{ .status = 200, .body = output[0..body.len] };
        }
        const longest_access = "a" ** oauth.Limits.secret_bytes;
        const longest_refresh = "r" ** oauth.Limits.secret_bytes;
    };
    var transport: Exhausting = .{ .memory = .init(std.testing.allocator, .{}) };
    var runtime = Runtime.init(transport.memory.allocator(), std.testing.io, std.Thread.getCurrentId(), .{ .context = &transport, .perform_fn = Exhausting.perform, .retire_fn = metask_client.retireNothing }, TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    var platform: TestSupport.Platform = .{};
    try platform.setStoredRefreshToken("refresh-token");
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try beginTestRefresh(&runtime, &platform);
    try finishTestRefresh(&runtime);
    try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
    try std.testing.expectEqualStrings(Exhausting.longest_refresh, platform.refresh_token[0..platform.refresh_token_len.?]);
    try std.testing.expectEqualStrings(Exhausting.longest_access, runtime.credentials.accessToken().?);
    try std.testing.expect(!transport.memory.has_induced_failure);
}

test "userinfo invalid token preserves the newly committed restore credential" {
    var transport: RotationTestTransport = .{ .identity_failure = true };
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    var platform: TestSupport.Platform = .{};
    try platform.setStoredRefreshToken("refresh-token");
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var start = runtime.prepareStart(platform.ports());
    defer start.deinit();
    runtime.commit(&start);
    var refresh = runtime.prepareRestoredRefresh();
    defer refresh.deinit();
    try std.testing.expect(runtime.admitEffect(&refresh));
    runtime.commit(&refresh);
    runtime.dispatchCommitted();
    TestSupport.joinNetwork(&runtime);
    var identity = switch (runtime.prepareNextCompletion().?) {
        .prepared => |p| p,
        else => return error.TestUnexpectedResult,
    };
    defer identity.deinit();
    try std.testing.expect(runtime.admitEffect(&identity));
    runtime.commit(&identity);
    runtime.dispatchCommitted();
    try finishTestRefresh(&runtime);
    // Not a refusal of the authorization: the exchanged login stays held and
    // is confirmed again later.
    try std.testing.expectEqualStrings("new-refresh", platform.refresh_token[0..platform.refresh_token_len.?]);
    try std.testing.expectEqual(contract.AccountState.checking, runtime.view().state);
    try std.testing.expect(runtime.view().actions.retry);
    try std.testing.expect(runtime.renew_at != null);
    try std.testing.expect(platform.refresh_marker == null);
    try std.testing.expectEqual(@as(usize, 2), transport.calls);
}

test "explicit nonconsumption restores permission only after marker deletion" {
    const RequestFailure = struct {
        fn perform(_: *anyopaque, _: metask_client.Request, output: []u8) metask_client.TransportError!metask_client.Response {
            const body = "{\"error\":\"invalid_client\"}";
            @memcpy(output[0..body.len], body);
            return .{ .status = 401, .body = output[0..body.len] };
        }
    };
    for ([_]bool{ false, true }) |delete_fails| {
        var context: u8 = 0;
        var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), .{ .context = &context, .perform_fn = RequestFailure.perform, .retire_fn = metask_client.retireNothing }, TestSupport.loopbackEndpoint(), .{ .context = &context, .notify_fn = runtimeTestWake });
        var platform: TestSupport.Platform = .{ .marker_delete_fails = delete_fails };
        try platform.setStoredRefreshToken("refresh-token");
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try beginTestRefresh(&runtime, &platform);
        try finishTestRefresh(&runtime);
        try std.testing.expectEqualStrings("refresh-token", platform.refresh_token[0..platform.refresh_token_len.?]);
        try std.testing.expectEqual(delete_fails, platform.refresh_marker != null);
        try std.testing.expect(runtime.renew_at == null);
        try std.testing.expectEqual(@as(usize, 0), platform.credential_write_count);
    }
}

test "committed replacement remains available after marker cleanup failure" {
    var transport: RotationTestTransport = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    var platform: TestSupport.Platform = .{ .marker_delete_fails = true };
    try platform.setStoredRefreshToken("refresh-token");
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try beginTestRefresh(&runtime, &platform);
    TestSupport.joinNetwork(&runtime);
    var completed = switch (runtime.prepareNextCompletion().?) {
        .prepared => |p| p,
        else => return error.TestUnexpectedResult,
    };
    defer completed.deinit();
    runtime.commit(&completed);
    try std.testing.expectEqual(@as(usize, 1), platform.credential_write_count);
    var lease = (try runtime.credential()).?;
    defer lease.deinit();
    try std.testing.expectEqualStrings("new-access", lease.access_token);
    var restored = try credential_store.restore(std.testing.allocator, platform.ports().credentials);
    defer restored.deinit();
    try std.testing.expectEqualStrings("new-refresh", restored.account.refresh_token.view());
}

test "shutdown does not retry a rotation that already failed storage" {
    var transport: RotationTestTransport = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    var platform: TestSupport.Platform = .{ .credential_write_fails = true };
    try platform.setStoredRefreshToken("refresh-token");
    defer runtime.deinit();
    try beginTestRefresh(&runtime, &platform);
    try finishTestRefresh(&runtime);
    try std.testing.expectEqual(@as(usize, 1), platform.credential_write_count);
    var stopped = runtime.prepareShutdown();
    defer stopped.deinit();
    try std.testing.expect(runtime.admitEffect(&stopped));
    runtime.commit(&stopped);
    runtime.dispatchCommitted();
    try std.testing.expectEqual(@as(usize, 1), platform.credential_write_count);
    try std.testing.expect(platform.refresh_marker != null);
    try std.testing.expectEqual(@as(usize, 1), transport.calls);
}

test "refresh not sent clears blocking marker and permits retry and cold restore" {
    for ([_]metask_client.TransportError{ error.NetworkNotSent, error.CancelledNotSent, error.DeadlineExceededNotSent }) |failure| {
        for ([_]bool{ false, true }) |marker_delete_fails| {
            var transport: RuntimeTestTransport = .{ .failure = failure };
            var runtime = try initRuntimeForUnitTest(&transport);
            var platform: TestSupport.Platform = .{ .marker_delete_fails = marker_delete_fails };
            try platform.setStoredRefreshToken("refresh-token");
            defer {
                TestSupport.detachPlatform(&runtime);
                runtime.deinit();
            }
            try beginTestRefresh(&runtime, &platform);
            try finishTestRefresh(&runtime);
            try std.testing.expectEqual(@as(usize, 1), transport.calls);
            try std.testing.expectEqual(marker_delete_fails, runtime.renew_at == null);
            try std.testing.expectEqual(marker_delete_fails, platform.refresh_marker != null);
            try std.testing.expectEqualStrings("refresh-token", platform.refresh_token[0..platform.refresh_token_len.?]);
            if (marker_delete_fails) {
                try std.testing.expectEqual(contract.ErrorCode.credential_store_delete_failed, runtime.view().error_code);
                try std.testing.expect(runtime.prepareCommand(.retry_refresh) == .rejected);
            } else {
                try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
                try std.testing.expectEqual(metask_client.errorCode(switch (failure) {
                    error.NetworkNotSent => error.ServiceUnavailable,
                    error.CancelledNotSent => error.Cancelled,
                    error.DeadlineExceededNotSent => error.DeadlineExceeded,
                    else => unreachable,
                }), runtime.view().error_code);
                var retry = switch (runtime.prepareCommand(.retry_refresh)) {
                    .prepared => |value| value,
                    else => return error.TestUnexpectedResult,
                };
                defer retry.deinit();
                platform.now_unix_seconds = 130;
                var due = runtime.prepareDue() orelse return error.TestUnexpectedResult;
                defer due.deinit();
                try std.testing.expect(due.transition.takeEffect().? == .refresh_token);
            }
            var restarted = try initRuntimeForUnitTest(&transport);
            defer {
                TestSupport.detachPlatform(&restarted);
                restarted.deinit();
            }
            var restored = restarted.prepareStart(platform.ports());
            defer restored.deinit();
            restarted.commit(&restored);
            try std.testing.expectEqual(!marker_delete_fails, restarted.takeRefreshAfterCommit(&restored));
            try std.testing.expectEqual(@as(usize, 1), transport.calls);
        }
    }
}

test "renewal attempt logs the scheduled retry and its success with separate sequences" {
    var transport: RotationTestTransport = .{ .unsent_failures_remaining = 1 };
    var records: log.testing.Records = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    runtime.log_sink = records.sink();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 140 };
    try platform.setStoredRefreshToken("refresh-token");
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try beginTestRefresh(&runtime, &platform);
    try finishTestRefresh(&runtime);
    platform.now_unix_seconds = 170;
    try startDueRenewal(&runtime);
    try finishTestRefresh(&runtime);
    try std.testing.expectEqual(@as(usize, 3), records.count);
    try records.expect(0, .@"account.state_changed", .info, .{ .from = "checking", .to = "authenticated", .reason = "restore", .error_code = "none" });
    try records.expect(1, .@"account.attempt_finished", .warn, .{ .action = "refresh_token", .attempt_seq = 1, .outcome = "failed", .error_code = "metask_service_unavailable", .origin = "external_service", .renewal = "retry_fixed", .http_status = null, .request_id = null });
    try records.expect(2, .@"account.attempt_finished", .info, .{ .action = "refresh_token", .attempt_seq = 2, .outcome = "succeeded", .error_code = "none", .origin = null, .renewal = "token", .http_status = 200 });
}

test "a sign-in whose token cannot be saved says why the store refused, and records it" {
    const Case = struct { refused: credential_store.StoreError, code: contract.ErrorCode, origin: []const u8 };
    for ([_]Case{
        .{ .refused = error.WriteLocked, .code = .credential_store_write_locked, .origin = "environment" },
        .{ .refused = error.WriteDenied, .code = .credential_store_write_denied, .origin = "environment" },
        .{ .refused = error.WriteFailed, .code = .credential_store_write_failed, .origin = "internal" },
    }) |case| {
        var transport: ConfirmTransport = .{ .refresh = .answered };
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        var start = runtime.prepareStart(platform.ports());
        defer start.deinit();
        runtime.commit(&start);
        try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
        platform.credential_write_fails = true;
        platform.credential_write_error = case.refused;
        var records: log.testing.Records = .{};
        runtime.log_sink = records.sink();
        _ = runtime.beginAttempt(.begin_login);
        try loginAgain(&runtime);
        // Nothing was saved, so nothing signs in.
        try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
        try std.testing.expectEqual(case.code, runtime.view().error_code);
        try std.testing.expect(runtime.view().actions.login);
        try std.testing.expect(platform.refresh_token_len == null);
        try std.testing.expect(!runtime.credentials.available());
        const attempt = runtime.view().attempt.?;
        try std.testing.expectEqual(contract.AccountCommand.begin_login, attempt.action);
        try std.testing.expectEqual(contract.AccountAttempt.Outcome.failed, attempt.outcome.?);
        try std.testing.expectEqual(case.code, attempt.error_code);
        try std.testing.expectEqual(@as(usize, 3), records.count);
        try records.expect(0, .@"account.state_changed", .info, .{ .from = "signed_out", .to = "authorizing", .reason = "login", .error_code = "none" });
        try records.expect(1, .@"account.state_changed", .info, .{ .from = "authorizing", .to = "signed_out", .reason = "failure", .error_code = @tagName(case.code), .origin = case.origin });
        try records.expect(2, .@"account.attempt_finished", .@"error", .{ .action = "begin_login", .outcome = "failed", .error_code = @tagName(case.code), .origin = case.origin, .renewal = "keep" });
    }
}

test "a renewal that fails in the background leaves the person's own attempt as it was" {
    var transport: ConfirmTransport = .{ .refresh = .answered };
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var start = runtime.prepareStart(platform.ports());
    defer start.deinit();
    runtime.commit(&start);
    const receipt = runtime.beginAttempt(.begin_login);
    try loginAgain(&runtime);
    try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
    const signed_in = runtime.view().attempt.?;
    try std.testing.expectEqual(receipt, signed_in.id);
    try std.testing.expectEqual(contract.AccountAttempt.Outcome.succeeded, signed_in.outcome.?);

    // The token ends and its renewal cannot reach Metask: Account keeps the
    // login and retries, and the failure is not the person's command.
    transport.refresh = .unsent;
    platform.now_unix_seconds = 100 + 3600;
    try startDueRenewal(&runtime);
    try finishTestRefresh(&runtime);
    const view = runtime.view();
    try std.testing.expectEqual(contract.AccountState.authenticated, view.state);
    try std.testing.expectEqual(contract.ErrorCode.metask_service_unavailable, view.error_code);
    const after = view.attempt.?;
    try std.testing.expectEqual(receipt, after.id);
    try std.testing.expectEqual(contract.AccountCommand.begin_login, after.action);
    try std.testing.expectEqual(contract.AccountAttempt.Outcome.succeeded, after.outcome.?);
    try std.testing.expectEqual(contract.ErrorCode.none, after.error_code);
}

test "a store that cannot be read says why, and is read again" {
    const Case = struct { refused: credential_store.StoreError, code: contract.ErrorCode };
    for ([_]Case{
        .{ .refused = error.ReadLocked, .code = .credential_store_read_locked },
        .{ .refused = error.ReadDenied, .code = .credential_store_read_denied },
        .{ .refused = error.ReadFailed, .code = .credential_store_read_failed },
    }) |case| {
        var transport: RuntimeTestTransport = .{};
        var runtime = try initRuntimeForUnitTest(&transport);
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100, .credential_read_fails = true, .credential_read_error = case.refused };
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try platform.setStoredRefreshToken("stored-refresh");
        var start = runtime.prepareStart(platform.ports());
        defer start.deinit();
        runtime.commit(&start);
        try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
        try std.testing.expectEqual(case.code, runtime.view().error_code);
        try std.testing.expect(runtime.account.readsStoreAgain());
        try std.testing.expect(runtime.view().actions.retry);
        try std.testing.expectEqual(@as(usize, 0), platform.credential_write_count);
    }
}

test "a cancelled browser sign-in logs one finished attempt" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    defer runtime.deinit();
    var restored = runtime.prepareAutomationStart();
    defer restored.deinit();
    runtime.commit(&restored);
    var records: log.testing.Records = .{ .only = .@"account.attempt_finished" };
    runtime.log_sink = records.sink();
    _ = runtime.beginAttempt(.begin_login);
    _ = TestSupport.commitBeginLoginWithoutDispatch(&runtime);
    var cancel = runtime.prepareCommand(.cancel_operation).prepared;
    defer cancel.deinit();
    _ = runtime.beginAttempt(.cancel_operation);
    runtime.commit(&cancel);
    try std.testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"account.attempt_finished", .info, .{ .action = "begin_login", .attempt_seq = 1, .outcome = "cancelled", .error_code = "user_cancelled", .origin = "user", .renewal = "keep" });
}

test "unsent refresh retries on the beat and recovers after access expiry" {
    var transport: RotationTestTransport = .{ .unsent_failures_remaining = 2 };
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 140 };
    try platform.setStoredRefreshToken("refresh-token");
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try beginTestRefresh(&runtime, &platform);
    try finishTestRefresh(&runtime);

    for ([_]i64{ 170, 200 }) |now| {
        platform.now_unix_seconds = now;
        if (now == 200) {
            try std.testing.expect((try runtime.credential()) == null);
            try std.testing.expectEqual(contract.Authorization.Use{ .wait = 2 }, runtime.authorization().use());
        }
        platform.now_unix_seconds = now - 1;
        try std.testing.expect(runtime.prepareDue() == null);
        platform.now_unix_seconds = now;
        try startDueRenewal(&runtime);
        try finishTestRefresh(&runtime);
        if (now == 170) try std.testing.expect(platform.refresh_marker == null);
    }
    try std.testing.expectEqual(@as(usize, 3), transport.calls);
    try std.testing.expectEqual(@as(usize, 1), platform.timer_start_count);
    try std.testing.expectEqual(@as(usize, 1), platform.credential_write_count);
    try std.testing.expectEqualStrings("new-refresh", platform.refresh_token[0..platform.refresh_token_len.?]);
    try std.testing.expect(platform.refresh_marker == null);
    try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
    try std.testing.expectEqual(contract.ErrorCode.none, runtime.view().error_code);
    var lease = (try runtime.credential()).?;
    defer lease.deinit();
    try std.testing.expectEqualStrings("new-access", lease.access_token);
    try std.testing.expectEqual(@as(usize, 0), platform.authorization_open_count);
}

test "a beat that cannot start is reported once and delays nothing due" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{ .timer_start_fails = true };
    try platform.setStoredRefreshToken("refresh-token");
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var authenticated = try TestSupport.prepareAuthenticatedAndSchedule(&runtime, "account-1", "Metask", "access-token", "refresh-token", 200);
    defer authenticated.deinit();
    runtime.commit(&authenticated);
    var failed = runtime.prepareDue() orelse return error.TestUnexpectedResult;
    defer failed.deinit();
    runtime.commit(&failed);
    try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
    try std.testing.expectEqual(contract.ErrorCode.refresh_schedule_failed, runtime.view().error_code);
    for (0..3) |_| try std.testing.expect(runtime.prepareDue() == null);
    // Any event-loop turn still finds the renewal due.
    platform.now_unix_seconds = 130;
    var refresh = runtime.prepareDue() orelse return error.TestUnexpectedResult;
    try std.testing.expect(refresh.transition.takeEffect().? == .refresh_token);
    refresh.deinit();
    // The first beat that starts takes the report back.
    platform.now_unix_seconds = 100;
    platform.timer_start_fails = false;
    var started = runtime.prepareDue() orelse return error.TestUnexpectedResult;
    defer started.deinit();
    runtime.commit(&started);
    try std.testing.expectEqual(contract.ErrorCode.none, runtime.view().error_code);
    try std.testing.expect(runtime.prepareDue() == null);
}

test "stopping suppresses a prepared unsent refresh retry" {
    var transport: RuntimeTestTransport = .{ .failure = error.NetworkNotSent };
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{};
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try beginTestRefresh(&runtime, &platform);
    TestSupport.joinNetwork(&runtime);
    var failed = switch (runtime.prepareNextCompletion().?) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer failed.deinit();
    runtime.commit(&failed);
    runtime.stopAdmission();
    platform.now_unix_seconds = 4000;
    try std.testing.expect(runtime.prepareDue() == null);
    try std.testing.expectEqual(@as(usize, 0), platform.timer_start_count);
}

/// Holds a request of the chosen kind until the test lets it go, then
/// answers it: a token request with a rotation, Userinfo with an identity.
const HeldTransport = struct {
    hold_tokens: bool = false,
    hold_identity: bool = false,
    unsent: bool = false,
    started: std.Io.Event = .unset,
    release: std.Io.Event = .unset,

    fn runtimeFor(self: *@This()) Runtime {
        return Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), .{ .context = self, .perform_fn = perform, .retire_fn = metask_client.retireNothing }, TestSupport.loopbackEndpoint(), .{ .context = self, .notify_fn = runtimeTestWake });
    }

    fn perform(context: *anyopaque, request: metask_client.Request, output: []u8) metask_client.TransportError!metask_client.Response {
        const self: *@This() = @ptrCast(@alignCast(context));
        const tokens = request.kind == .refresh_token or request.kind == .exchange_code;
        if ((tokens and self.hold_tokens) or (request.kind == .userinfo and self.hold_identity)) {
            self.started.set(std.testing.io);
            self.release.wait(std.testing.io) catch return error.NetworkNotSent;
        }
        if (self.unsent) return error.NetworkNotSent;
        const body = if (tokens)
            "{\"access_token\":\"held-access\",\"refresh_token\":\"held-refresh\",\"token_type\":\"Bearer\",\"expires_in\":3600}"
        else if (request.kind == .userinfo)
            "{\"sub\":\"account-1\",\"name\":\"Metask\",\"client_id\":\"metawork\",\"authorization_id\":\"authorization-1\"}"
        else
            return error.ProtocolFailed;
        @memcpy(output[0..body.len], body);
        return .{ .status = 200, .body = output[0..body.len] };
    }
};

/// Commits the next result and dispatches what it starts.
fn commitNextResult(runtime: *Runtime) !void {
    TestSupport.joinNetwork(runtime);
    var next = switch (runtime.prepareNextCompletion().?) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer next.deinit();
    try std.testing.expect(runtime.admitEffect(&next));
    runtime.commit(&next);
    runtime.dispatchCommitted();
}

/// Lets the worker given up on finish, and joins it.
fn finishAbandoned(runtime: *Runtime, transport: *HeldTransport) !void {
    transport.release.set(std.testing.io);
    runtime.effects.abandoned.?.join();
    runtime.reapAbandoned();
    try std.testing.expect(runtime.effects.abandoned == null);
    try std.testing.expect(runtime.prepareNextCompletion() == null);
}

test "a logout ends the login at once whatever Account is doing and discards what answers late" {
    const Doing = enum { confirmation, identity, callback, exchange };
    for (std.enums.values(Doing)) |doing| {
        var transport: HeldTransport = .{ .hold_tokens = doing != .identity, .hold_identity = doing == .identity };
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
        defer {
            transport.release.set(std.testing.io);
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try holdStoredLogin(&runtime, &platform, "stored-refresh");
        switch (doing) {
            .confirmation, .identity => {
                var refresh = runtime.prepareRestoredRefresh();
                defer refresh.deinit();
                try std.testing.expect(runtime.admitEffect(&refresh));
                runtime.commit(&refresh);
                runtime.dispatchCommitted();
                if (doing == .identity) try commitNextResult(&runtime);
            },
            .callback, .exchange => {
                _ = TestSupport.commitBeginLoginWithoutDispatch(&runtime);
                if (doing == .exchange) {
                    var input = try TestSupport.exchangeInput(std.testing.allocator, "authorization-code");
                    defer input.deinit();
                    var exchange = TestSupport.prepareLoginExchange(&runtime, &input);
                    defer exchange.deinit();
                    try std.testing.expect(runtime.admitEffect(&exchange));
                    runtime.commit(&exchange);
                    runtime.dispatchCommitted();
                }
            },
        }
        if (doing != .callback) try transport.started.wait(std.testing.io);
        try std.testing.expect(runtime.account.activeAttempt() != null);

        try logOut(&runtime);
        try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
        try std.testing.expect(runtime.authorization() == .signed_out);
        try std.testing.expect(runtime.account.activeAttempt() == null and runtime.credentials.current == null);
        try std.testing.expect(platform.refresh_token_len == null and platform.refresh_marker == null);
        if (doing == .callback) {
            try std.testing.expect(runtime.prepareNextCompletion() == null);
            continue;
        }
        // What answers after the logout is destroyed, never stored.
        try finishAbandoned(&runtime, &transport);
        try std.testing.expect(platform.refresh_token_len == null);
        try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
    }
}

test "a sign-in waits for a confirmation underway and is not needed if it confirms the login" {
    for ([_]bool{ false, true }) |confirmed| {
        var transport: HeldTransport = .{ .hold_tokens = true, .unsent = !confirmed };
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
        defer {
            transport.release.set(std.testing.io);
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try holdStoredLogin(&runtime, &platform, "stored-refresh");
        var refresh = runtime.prepareRestoredRefresh();
        defer refresh.deinit();
        try std.testing.expect(runtime.admitEffect(&refresh));
        runtime.commit(&refresh);
        runtime.dispatchCommitted();
        try transport.started.wait(std.testing.io);
        const epoch = runtime.authorization().checking;

        var login = switch (runtime.prepareCommand(.begin_login)) {
            .prepared => |prepared| prepared,
            else => return error.TestUnexpectedResult,
        };
        defer login.deinit();
        try std.testing.expect(login.transition.takeEffect() == null);
        const receipt = runtime.beginAttempt(.begin_login);
        runtime.commit(&login);
        try std.testing.expectEqual(contract.AccountState.authorizing, runtime.view().state);
        try std.testing.expect(runtime.view().actions.cancel);
        // Messages keep waiting for the same confirmation.
        try std.testing.expectEqual(epoch, runtime.authorization().checking);
        // The confirmation was underway before the sign-in: its end is not
        // the sign-in's.
        try std.testing.expectEqual(receipt, runtime.view().attempt.?.id);
        try std.testing.expect(runtime.view().attempt.?.outcome == null);

        transport.release.set(std.testing.io);
        try commitNextResult(&runtime);
        if (confirmed) {
            try settleAttempt(&runtime);
            try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
            try std.testing.expectEqual(contract.AccountAttempt.Outcome.succeeded, runtime.view().attempt.?.outcome.?);
            try std.testing.expect(!runtime.account.loginWaiting());
            try std.testing.expect(runtime.prepareDue() == null);
            continue;
        }
        // The confirmation proved nothing; the sign-in takes over from it and
        // the messages wait on through it.
        try std.testing.expectEqual(epoch, runtime.authorization().checking);
        var begun = runtime.prepareDue() orelse return error.TestUnexpectedResult;
        defer begun.deinit();
        try std.testing.expect(begun.transition.takeEffect().? == .begin_oauth);
        runtime.commit(&begun);
        try std.testing.expectEqual(contract.AccountState.authorizing, runtime.view().state);
        try std.testing.expectEqualStrings("stored-refresh", platform.refresh_token[0..platform.refresh_token_len.?]);
        try std.testing.expect(runtime.view().attempt.?.outcome == null);
        // Withdrawn now, the sign-in ends as cancelled at once.
        var cancel = switch (runtime.prepareCommand(.cancel_operation)) {
            .prepared => |prepared| prepared,
            else => return error.TestUnexpectedResult,
        };
        defer cancel.deinit();
        const cancelled = runtime.beginAttempt(.cancel_operation);
        try std.testing.expectEqual(receipt + 1, cancelled);
        runtime.commit(&cancel);
        try std.testing.expectEqual(cancelled, runtime.view().attempt.?.id);
        try std.testing.expectEqual(contract.AccountAttempt.Outcome.cancelled, runtime.view().attempt.?.outcome.?);
    }
}

test "a sign-in withdrawn while a confirmation goes on is cancelled, not the confirmation's result" {
    var transport: HeldTransport = .{ .hold_tokens = true, .unsent = true };
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        transport.release.set(std.testing.io);
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try holdStoredLogin(&runtime, &platform, "stored-refresh");
    var refresh = runtime.prepareRestoredRefresh();
    defer refresh.deinit();
    try std.testing.expect(runtime.admitEffect(&refresh));
    runtime.commit(&refresh);
    runtime.dispatchCommitted();
    try transport.started.wait(std.testing.io);
    for ([_]contract.AccountCommand{ .begin_login, .cancel_operation }) |command| {
        var prepared = switch (runtime.prepareCommand(command)) {
            .prepared => |value| value,
            else => return error.TestUnexpectedResult,
        };
        defer prepared.deinit();
        _ = runtime.beginAttempt(command);
        runtime.commit(&prepared);
    }
    try std.testing.expect(runtime.account.refreshInFlight());
    try std.testing.expectEqual(contract.AccountAttempt.Outcome.cancelled, runtime.view().attempt.?.outcome.?);
    try std.testing.expectEqual(contract.ErrorCode.user_cancelled, runtime.view().attempt.?.error_code);
    transport.release.set(std.testing.io);
    try commitNextResult(&runtime);
    try std.testing.expectEqual(contract.AccountAttempt.Outcome.cancelled, runtime.view().attempt.?.outcome.?);
}

test "a sign-in gives up an identity request and keeps the authorization waiting" {
    var transport: HeldTransport = .{ .hold_identity = true };
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        transport.release.set(std.testing.io);
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try holdStoredLogin(&runtime, &platform, "stored-refresh");
    var refresh = runtime.prepareRestoredRefresh();
    defer refresh.deinit();
    try std.testing.expect(runtime.admitEffect(&refresh));
    runtime.commit(&refresh);
    runtime.dispatchCommitted();
    try commitNextResult(&runtime);
    try transport.started.wait(std.testing.io);
    const epoch = runtime.authorization().checking;

    var login = switch (runtime.prepareCommand(.begin_login)) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer login.deinit();
    try std.testing.expectEqual(AttemptDisposition.replaces, runtime.attemptDisposition(&login));
    try std.testing.expect(login.transition.takeEffect().? == .begin_oauth);
    runtime.commit(&login);
    // The browser opens at once; the identity request is left to finish.
    try std.testing.expectEqual(contract.AccountState.authorizing, runtime.view().state);
    try std.testing.expect(runtime.effects.network == null and runtime.effects.abandoned != null);
    try std.testing.expectEqual(epoch, runtime.authorization().checking);
    try finishAbandoned(&runtime, &transport);
    try std.testing.expectEqual(contract.AccountState.authorizing, runtime.view().state);
    // Given up, the sign-in leaves the held login to be confirmed at once.
    var cancel = switch (runtime.prepareCommand(.cancel_operation)) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer cancel.deinit();
    _ = cancel.transition.takeEffect();
    runtime.commit(&cancel);
    try std.testing.expectEqual(contract.AccountState.checking, runtime.view().state);
    var confirmation = runtime.prepareDue() orelse return error.TestUnexpectedResult;
    defer confirmation.deinit();
    try std.testing.expect(confirmation.transition.takeEffect().? == .load_identity);
}

test "closing waits for a renewal underway only its own close wait and gives up any other request" {
    const Case = enum { renewal_unsent, renewal_silent, identity };
    for (std.enums.values(Case)) |case| {
        var transport: HeldTransport = .{ .hold_tokens = case == .renewal_silent, .hold_identity = case == .identity, .unsent = case == .renewal_unsent };
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
        defer {
            transport.release.set(std.testing.io);
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try holdStoredLogin(&runtime, &platform, "stored-refresh");
        var refresh = runtime.prepareRestoredRefresh();
        defer refresh.deinit();
        try std.testing.expect(runtime.admitEffect(&refresh));
        runtime.commit(&refresh);
        runtime.dispatchCommitted();
        if (case == .identity) try commitNextResult(&runtime);
        if (case != .renewal_unsent) try transport.started.wait(std.testing.io);

        runtime.close_wait = if (case == .renewal_silent) .fromMilliseconds(50) else .fromSeconds(10);
        const begun: std.Io.Clock.Timestamp = .now(std.testing.io, .awake);
        var closing = runtime.prepareShutdown();
        defer closing.deinit();
        // The closing effect runs too: nothing in it waits for a request.
        try std.testing.expect(runtime.admitEffect(&closing));
        runtime.commit(&closing);
        runtime.dispatchCommitted();
        try std.testing.expect(runtime.platform == null);
        const waited_ns = std.Io.Clock.Timestamp.now(std.testing.io, .awake).raw.nanoseconds - begun.raw.nanoseconds;
        switch (case) {
            // Back unsent in time: its marker is deleted and nothing is left.
            .renewal_unsent => {
                try std.testing.expect(!runtime.detached() and platform.refresh_marker == null);
                try std.testing.expectEqualStrings("stored-refresh", platform.refresh_token[0..platform.refresh_token_len.?]);
            },
            // No answer in its time: left running, its marker kept, so the
            // next start asks for a sign-in.
            .renewal_silent => {
                try std.testing.expect(waited_ns >= 50 * std.time.ns_per_ms and waited_ns < 5 * std.time.ns_per_s);
                try std.testing.expect(runtime.detached() and platform.refresh_marker != null);
            },
            // Not waited for at all.
            .identity => {
                try std.testing.expect(waited_ns < 5 * std.time.ns_per_s);
                try std.testing.expect(runtime.detached());
                try std.testing.expectEqualStrings("held-refresh", platform.refresh_token[0..platform.refresh_token_len.?]);
            },
        }
    }
}

/// Answers a revocation and remembers what it was asked to revoke.
const RevokeTransport = struct {
    status: u16 = 200,
    body: [256]u8 = undefined,
    body_len: usize = 0,
    revokes: std.atomic.Value(usize) = .init(0),

    fn runtimeFor(self: *@This()) Runtime {
        return Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), .{ .context = self, .perform_fn = perform, .retire_fn = metask_client.retireNothing }, TestSupport.loopbackEndpoint(), .{ .context = self, .notify_fn = runtimeTestWake });
    }

    fn perform(context: *anyopaque, request: metask_client.Request, output: []u8) metask_client.TransportError!metask_client.Response {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (request.kind != .revoke) return error.ProtocolFailed;
        @memcpy(self.body[0..request.body.len], request.body);
        self.body_len = request.body.len;
        _ = self.revokes.fetchAdd(1, .release);
        return .{ .status = self.status, .body = output[0..0] };
    }

    fn expectRevoked(self: *@This(), runtime: *Runtime, count: usize) !void {
        while (runtime.revokes) |job| {
            while (!job.finished.load(.acquire)) try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            runtime.reapAbandoned();
        }
        try std.testing.expectEqual(count, self.revokes.load(.acquire));
        try std.testing.expectEqualStrings("token=stored-refresh&token_type_hint=refresh_token&client_id=metawork", self.body[0..self.body_len]);
    }
};

test "a rejected revocation reports only the typed failure after sign-out" {
    var transport: RevokeTransport = .{ .status = 503 };
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{};
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try holdStoredLogin(&runtime, &platform, "private-log-sentinel");
    var records: log.testing.Records = .{};
    runtime.log_sink = records.sink();
    try logOut(&runtime);
    try joinRevokes(&runtime);
    try std.testing.expectEqual(@as(usize, 2), records.count);
    try records.expect(0, .@"account.state_changed", .info, .{ .from = "checking", .to = "signed_out", .reason = "logout", .error_code = "none" });
    try records.expect(1, .@"account.revoke_failed", .@"error", .{ .reason = "ServiceUnavailable", .origin = "external_service" });
}

test "signing out revokes the refresh token it deletes, and one it could not delete" {
    for ([_]bool{ false, true }) |delete_fails| {
        var transport: RevokeTransport = .{};
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100, .credential_delete_fails = delete_fails };
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try holdStoredLogin(&runtime, &platform, "stored-refresh");
        try logOut(&runtime);
        try transport.expectRevoked(&runtime, 1);
        try std.testing.expectEqual(delete_fails, platform.refresh_token_len != null);
        if (!delete_fails) continue;
        // Clearing what was left revokes it again: that keeps it from working.
        // No login ends there, so nothing that runs is stopped for it.
        var clear = switch (runtime.prepareCommand(.logout)) {
            .prepared => |prepared| prepared,
            else => return error.TestUnexpectedResult,
        };
        defer clear.deinit();
        try std.testing.expect(!clear.logged_out);
        runtime.commit(&clear);
        try transport.expectRevoked(&runtime, 2);
    }
}

test "a token its marker blocks at start is deleted and revoked" {
    var transport: RevokeTransport = .{};
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try platform.setStoredRefreshToken("stored-refresh");
    var stored = try oauth.Secret.init(std.testing.allocator, "stored-refresh");
    defer stored.deinit();
    try platform.ports().credentials.beginRefresh(&stored);
    var start = runtime.prepareStart(platform.ports());
    defer start.deinit();
    try std.testing.expect(!runtime.takeRefreshAfterCommit(&start));
    runtime.commit(&start);
    try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
    try std.testing.expectEqual(contract.ErrorCode.token_refresh_failed, runtime.view().error_code);
    try std.testing.expect(platform.refresh_token_len == null and platform.refresh_marker == null);
    try transport.expectRevoked(&runtime, 1);
}

test "a summary refresh the person asked for ends cancelled when it is taken away" {
    var transport: RuntimeTestTransport = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 1_789_440_000 };
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var authenticated = try TestSupport.prepareAuthenticated(&runtime, "account-1", "Metask", "access-token", "refresh-token", 1_789_441_000);
    defer authenticated.deinit();
    runtime.commit(&authenticated);
    const receipt = runtime.beginAttempt(.refresh_summary);
    try std.testing.expect(runtime.refreshSummary().result.accepted);
    try std.testing.expect(runtime.view().attempt.?.outcome == null);
    _ = runtime.clearSummary();
    const attempt = runtime.view().attempt.?;
    try std.testing.expectEqual(receipt, attempt.id);
    try std.testing.expectEqual(contract.AccountAttempt.Outcome.cancelled, attempt.outcome.?);
    try std.testing.expectEqual(contract.ErrorCode.user_cancelled, attempt.error_code);
    // One table maps every result, so none makes a view that fails its checks.
    for (std.enums.values(contract.ErrorCode)) |code| {
        const outcome = Runtime.attemptOutcome(code);
        try std.testing.expectEqual(code == .none, outcome == .succeeded);
        try std.testing.expectEqual(code == .user_cancelled, outcome == .cancelled);
    }
}

test "a background summary refresh that failed is recorded once, and not a cancellation or a rejected credential" {
    var transport: RuntimeTestTransport = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    defer runtime.deinit();
    var records: log.testing.Records = .{ .only = .@"account.operation_failed" };
    runtime.log_sink = records.sink();
    const http: metask_client.Observation = .{};
    runtime.recordBackgroundRefreshFailure(.user_cancelled, http);
    runtime.recordBackgroundRefreshFailure(.metask_unauthorized, http);
    try std.testing.expectEqual(@as(usize, 0), records.count);
    runtime.recordBackgroundRefreshFailure(.metask_service_unavailable, http);
    try std.testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"account.operation_failed", .warn, .{
        .operation = "refresh_summary",
        .reason = "metask_service_unavailable",
        .origin = "external_service",
    });
}

test "once closing left a worker running, nothing it does wakes anyone" {
    const Wakes = struct {
        fn count(context: *anyopaque) void {
            const wakes: *std.atomic.Value(usize) = @ptrCast(@alignCast(context));
            _ = wakes.fetchAdd(1, .acq_rel);
        }
    };
    var wakes: std.atomic.Value(usize) = .init(0);
    var transport: RuntimeTestTransport = .{};
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &wakes, .notify_fn = Wakes.count });
    defer runtime.deinit();
    const wake = runtime.effects.workerWake();
    wake.notify();
    try std.testing.expectEqual(@as(usize, 1), wakes.load(.acquire));
    runtime.effects.detach();
    wake.notify();
    runtime.effects.publishCompletion(.{ .attempt_id = 1, .payload = .{ .failed = .fromCode(.account_operation_failed) } });
    try std.testing.expectEqual(@as(usize, 1), wakes.load(.acquire));
    try std.testing.expect(runtime.prepareNextCompletion() == null);
}

test "a store that cannot be read is read again, and one that holds no valid record asks for a sign-in" {
    var transport: RuntimeTestTransport = .{};
    var runtime = try initRuntimeForUnitTest(&transport);
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100, .credential_read_fails = true };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try platform.setStoredRefreshToken("stored-refresh");
    var start = runtime.prepareStart(platform.ports());
    defer start.deinit();
    try std.testing.expect(!runtime.takeRefreshAfterCommit(&start));
    runtime.commit(&start);
    try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
    try std.testing.expectEqual(contract.ErrorCode.credential_store_read_failed, runtime.view().error_code);
    try std.testing.expect(runtime.account.readsStoreAgain());
    // Reading again writes nothing over what is stored.
    try std.testing.expectEqual(@as(usize, 0), platform.credential_write_count);
    platform.credential_read_fails = false;
    var again = switch (runtime.prepareCommand(.retry_refresh)) {
        .prepared => |prepared| prepared,
        else => return error.TestUnexpectedResult,
    };
    defer again.deinit();
    try std.testing.expect(runtime.takeRefreshAfterCommit(&again));
    runtime.commit(&again);
    try std.testing.expectEqual(contract.AccountState.checking, runtime.view().state);
    try std.testing.expectEqualStrings("stored-refresh", runtime.credentials.refreshToken().?.view());

    // A marker this version never writes: reading again cannot help.
    var other_transport: RuntimeTestTransport = .{};
    var other = try initRuntimeForUnitTest(&other_transport);
    var other_platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        TestSupport.detachPlatform(&other);
        other.deinit();
    }
    try other_platform.setStoredRefreshToken("stored-refresh");
    other_platform.refresh_marker = @splat('x');
    var invalid = other.prepareStart(other_platform.ports());
    defer invalid.deinit();
    other.commit(&invalid);
    try std.testing.expectEqual(contract.AccountState.signed_out, other.view().state);
    try std.testing.expectEqual(contract.ErrorCode.recovery_state_invalid, other.view().error_code);
    try std.testing.expect(!other.account.readsStoreAgain());
    try std.testing.expect(other.prepareCommand(.retry_refresh) == .rejected);
}

/// Metask as the picture sees it: Userinfo names a version, and the avatar
/// path answers for it as `avatar` says.
const AvatarTransport = struct {
    picture: []const u8 = "\"https://www.metask-ai.com/api/oauth/avatar/v1\"",
    identity: enum { answered, unavailable } = .answered,
    avatar: enum { webp, png_type, damaged, oversized, missing, token_refused, revoked, unavailable } = .webp,
    refreshes: usize = 0,
    identities: usize = 0,
    avatars: usize = 0,
    /// The last avatar request, as the worker sent it.
    version: [16]u8 = undefined,
    version_len: usize = 0,
    bearer: [16]u8 = undefined,
    bearer_len: usize = 0,
    principal: [16]u8 = undefined,
    principal_len: usize = 0,

    fn runtimeFor(self: *@This()) Runtime {
        return Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), .{ .context = self, .perform_fn = perform, .retire_fn = metask_client.retireNothing }, TestSupport.loopbackEndpoint(), .{ .context = self, .notify_fn = runtimeTestWake });
    }

    fn lastVersion(self: *const @This()) []const u8 {
        return self.version[0..self.version_len];
    }

    fn perform(context: *anyopaque, request: metask_client.Request, output: []u8) metask_client.TransportError!metask_client.Response {
        const self: *@This() = @ptrCast(@alignCast(context));
        var storage: [512]u8 = undefined;
        var media_type: ?[]const u8 = "application/json";
        var status: u16 = 200;
        const body: []const u8 = switch (request.kind) {
            .refresh_token => blk: {
                self.refreshes += 1;
                break :blk if (self.refreshes % 2 == 1)
                    "{\"access_token\":\"new-access\",\"refresh_token\":\"new-refresh\",\"token_type\":\"Bearer\",\"expires_in\":3600}"
                else
                    "{\"access_token\":\"next-access\",\"refresh_token\":\"next-refresh\",\"token_type\":\"Bearer\",\"expires_in\":3600}";
            },
            .userinfo => blk: {
                self.identities += 1;
                if (self.identity == .unavailable) return .{ .status = 503, .body = output[0..0] };
                break :blk std.fmt.bufPrint(&storage, "{{\"sub\":\"account-1\",\"name\":\"Metask\",\"client_id\":\"metawork\",\"authorization_id\":\"authorization-1\",\"picture\":{s}}}", .{self.picture}) catch return error.ProtocolFailed;
            },
            .avatar => blk: {
                self.avatars += 1;
                const version = request.avatar_version orelse return error.ProtocolFailed;
                const bearer = request.bearer orelse return error.ProtocolFailed;
                const principal = request.principal orelse return error.ProtocolFailed;
                @memcpy(self.version[0..version.len], version);
                self.version_len = version.len;
                @memcpy(self.bearer[0..bearer.len], bearer);
                self.bearer_len = bearer.len;
                @memcpy(self.principal[0..principal.len], principal);
                self.principal_len = principal.len;
                media_type = "image/webp";
                break :blk switch (self.avatar) {
                    .webp => avatar_impl.test_webp,
                    .png_type => png: {
                        media_type = "image/png";
                        break :png avatar_impl.test_webp;
                    },
                    .damaged => "RIFF\x12\x00\x00\x00WEBXVP8L",
                    // Larger than any buffer Account offers.
                    .oversized => return error.ResponseTooLarge,
                    .missing => missing: {
                        status = 404;
                        media_type = null;
                        break :missing "";
                    },
                    .token_refused => refused: {
                        status = 401;
                        media_type = "application/json";
                        break :refused "{\"error\":\"invalid_token\"}";
                    },
                    .revoked => revoked: {
                        status = 401;
                        media_type = "application/json";
                        break :revoked "{\"error\":\"authorization_revoked\"}";
                    },
                    .unavailable => unavailable: {
                        status = 502;
                        media_type = null;
                        break :unavailable "";
                    },
                };
            },
            .revoke => return .{ .status = 200, .body = output[0..0] },
            else => return error.ProtocolFailed,
        };
        if (body.len > output.len) return error.ResponseTooLarge;
        @memcpy(output[0..body.len], body);
        return .{
            .status = status,
            .body = output[0..body.len],
            .media_type = if (media_type) |value| metask_client.MediaType.init(value) else null,
        };
    }
};

/// Lets the picture's download end and takes its result; true when what is
/// shown changed.
fn finishAvatar(runtime: *Runtime) !bool {
    const job = runtime.avatar_job orelse return error.TestUnexpectedResult;
    while (!job.finished.load(.acquire)) try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    return runtime.drainAvatar();
}

test "a picture Userinfo names is downloaded with the same token, kept in memory and lent by revision alone" {
    var transport: AvatarTransport = .{};
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try startStoredLogin(&runtime, &platform);
    try std.testing.expectEqualStrings("v1", runtime.account.currentIdentity().?.avatarVersion());
    // Nothing is shown until the picture is here.
    try std.testing.expect(!runtime.reconcileAvatar());
    try std.testing.expect(runtime.view().avatar_revision == null);
    try std.testing.expect(try finishAvatar(&runtime));
    try std.testing.expectEqualStrings("v1", transport.lastVersion());
    try std.testing.expectEqualStrings("new-access", transport.bearer[0..transport.bearer_len]);
    try std.testing.expectEqualStrings("account-1", transport.principal[0..transport.principal_len]);
    const revision = runtime.view().avatar_revision.?;
    const source = runtime.avatarSource();
    const lent = source.lend(revision).?;
    try std.testing.expectEqualStrings(avatar_impl.test_webp, lent.bytes);
    try std.testing.expectEqual(@as(u32, 2), lent.width);
    try std.testing.expect(source.lend(revision + 1) == null);
    // A renewal of the same account keeps the picture and asks for nothing.
    runtime.reportUnauthorized(runtime.credentials.current.?.generation, .token);
    try startDueRenewal(&runtime);
    try std.testing.expect(runtime.account.refreshInFlight());
    try settleAttempt(&runtime);
    try std.testing.expectEqual(@as(usize, 2), transport.refreshes);
    try std.testing.expect(!runtime.reconcileAvatar());
    try std.testing.expect(runtime.avatar_job == null);
    try std.testing.expectEqual(revision, runtime.view().avatar_revision.?);
    try std.testing.expectEqual(@as(usize, 1), transport.avatars);
    // Signing out drops it: nothing is shown or lent any more.
    try logOut(&runtime);
    try std.testing.expect(runtime.reconcileAvatar());
    try std.testing.expect(runtime.view().avatar_revision == null);
    try std.testing.expect(source.lend(revision) == null);
}

test "a picture that is absent or not one of Metask's avatars signs in all the same and shows the neutral picture" {
    const Case = struct { picture: []const u8 = "\"https://www.metask-ai.com/api/oauth/avatar/v1\"", avatar: @FieldType(AvatarTransport, "avatar") = .webp, downloads: usize };
    for ([_]Case{
        .{ .picture = "null", .downloads = 0 },
        .{ .picture = "\"https://cdn.example.com/api/oauth/avatar/v1\"", .downloads = 0 },
        .{ .picture = "\"https://www.metask-ai.com/api/me/avatar/v1\"", .downloads = 0 },
        .{ .picture = "\"https://www.metask-ai.com/api/oauth/avatar/" ++ "v" ** 129 ++ "\"", .downloads = 0 },
        .{ .avatar = .png_type, .downloads = 1 },
        .{ .avatar = .damaged, .downloads = 1 },
        .{ .avatar = .oversized, .downloads = 1 },
        .{ .avatar = .unavailable, .downloads = 1 },
    }) |case| {
        var transport: AvatarTransport = .{ .picture = case.picture, .avatar = case.avatar };
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        var records: log.testing.Records = .{ .only = .@"account.operation_failed" };
        runtime.log_sink = records.sink();
        defer runtime.log_sink = null;
        try startStoredLogin(&runtime, &platform);
        try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
        try std.testing.expect(runtime.authorization() == .available);
        _ = runtime.reconcileAvatar();
        if (case.downloads != 0) _ = try finishAvatar(&runtime);
        try std.testing.expectEqual(case.downloads, transport.avatars);
        try std.testing.expect(runtime.view().avatar_revision == null);
        // Not tried again until another identity names it.
        try std.testing.expect(!runtime.reconcileAvatar());
        try std.testing.expect(runtime.avatar_job == null);
        try std.testing.expect(!runtime.profile_refresh);
        // A failed download is recorded, without the picture.
        try std.testing.expectEqual(case.downloads, records.count);
    }
}

test "a picture Metask no longer has asks Userinfo once, and its successor is shown" {
    for ([_]bool{ true, false }) |replaced| {
        var transport: AvatarTransport = .{ .avatar = .missing };
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try startStoredLogin(&runtime, &platform);
        _ = runtime.reconcileAvatar();
        try std.testing.expect(!try finishAvatar(&runtime));
        try std.testing.expect(runtime.profile_refresh);
        // Userinfo is asked again, as after a 401, by the next due check.
        if (replaced) {
            transport.picture = "\"https://www.metask-ai.com/api/oauth/avatar/v2\"";
            transport.avatar = .webp;
        }
        try startDueRenewal(&runtime);
        try std.testing.expect(runtime.account.verifying());
        try settleAttempt(&runtime);
        try std.testing.expectEqual(@as(usize, 2), transport.identities);
        try std.testing.expect(!runtime.profile_refresh);
        _ = runtime.reconcileAvatar();
        const shown = try finishAvatar(&runtime);
        try std.testing.expectEqual(@as(usize, 2), transport.avatars);
        if (replaced) {
            try std.testing.expect(shown);
            try std.testing.expectEqualStrings("v2", transport.lastVersion());
            try std.testing.expect(runtime.view().avatar_revision != null);
        } else {
            // Gone again: the neutral picture, and Userinfo is not asked a
            // second time.
            try std.testing.expect(!shown);
            try std.testing.expect(!runtime.profile_refresh);
            try std.testing.expect(runtime.prepareDue() == null);
            try std.testing.expect(runtime.view().avatar_revision == null);
        }
    }
}

test "a 401 on the picture is Account's to judge like any other" {
    for ([_]@FieldType(AvatarTransport, "avatar"){ .token_refused, .revoked }) |answer| {
        var transport: AvatarTransport = .{ .avatar = answer };
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        var records: log.testing.Records = .{ .only = .@"account.credential_rejected" };
        runtime.log_sink = records.sink();
        defer runtime.log_sink = null;
        try startStoredLogin(&runtime, &platform);
        _ = runtime.reconcileAvatar();
        _ = try finishAvatar(&runtime);
        const reported = runtime.unauthorized.?;
        try std.testing.expectEqual(runtime.credentials.current.?.generation, reported.generation);
        try std.testing.expectEqual(if (answer == .token_refused) contract.Unauthorized.token else contract.Unauthorized.other, reported.kind);
        try records.expect(0, .@"account.credential_rejected", .warn, .{ .kind = @tagName(reported.kind), .consumer = "avatar", .origin = "external_service" });
        // The token is renewed, or Userinfo asked, as for any consumer.
        try startDueRenewal(&runtime);
        try std.testing.expect(if (answer == .token_refused) runtime.account.refreshInFlight() else runtime.account.verifying());
        try settleAttempt(&runtime);
        try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
        try std.testing.expect(runtime.view().avatar_revision == null);
    }
}

test "the window coming to the front asks who the login is once a minute, at once after the account page opened" {
    var transport: AvatarTransport = .{};
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100 };
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    try startStoredLogin(&runtime, &platform);
    _ = runtime.reconcileAvatar();
    _ = try finishAvatar(&runtime);
    const first = runtime.view().avatar_revision.?;
    try std.testing.expectEqual(@as(usize, 1), transport.identities);
    // Within the minute: nothing.
    platform.now_unix_seconds = 159;
    runtime.refreshProfileOnActivation();
    try std.testing.expect(!runtime.profile_refresh);
    try std.testing.expect(runtime.prepareDue() == null);
    // The picture changed on the website meanwhile.
    transport.picture = "\"https://www.metask-ai.com/api/oauth/avatar/v2\"";
    // After it: one request, and no second while it is underway.
    platform.now_unix_seconds = 160;
    runtime.refreshProfileOnActivation();
    try startDueRenewal(&runtime);
    try std.testing.expect(runtime.account.verifying());
    runtime.refreshProfileOnActivation();
    try std.testing.expect(!runtime.profile_refresh);
    try settleAttempt(&runtime);
    try std.testing.expectEqual(@as(usize, 2), transport.identities);
    try std.testing.expectEqualStrings("v2", runtime.account.currentIdentity().?.avatarVersion());
    // The old picture stays until the new one is here.
    try std.testing.expect(!runtime.reconcileAvatar());
    try std.testing.expectEqual(first, runtime.view().avatar_revision.?);
    try std.testing.expect(try finishAvatar(&runtime));
    try std.testing.expect(runtime.view().avatar_revision.? != first);
    // Opening the account page from here asks on the next return, however
    // soon, and only once.
    try std.testing.expect(runtime.openAccountPage().accepted);
    try std.testing.expectEqual(@as(usize, 1), platform.account_page_open_count);
    platform.now_unix_seconds = 170;
    runtime.refreshProfileOnActivation();
    try startDueRenewal(&runtime);
    try settleAttempt(&runtime);
    try std.testing.expectEqual(@as(usize, 3), transport.identities);
    platform.now_unix_seconds = 175;
    runtime.refreshProfileOnActivation();
    try std.testing.expect(!runtime.profile_refresh);
    // A refresh that fails keeps the identity and the picture, shows nothing
    // and is not tried again by itself.
    const shown = runtime.view().avatar_revision.?;
    transport.identity = .unavailable;
    platform.now_unix_seconds = 240;
    runtime.refreshProfileOnActivation();
    try startDueRenewal(&runtime);
    try settleAttempt(&runtime);
    try std.testing.expectEqual(@as(usize, 4), transport.identities);
    try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
    try std.testing.expectEqual(contract.ErrorCode.none, runtime.view().error_code);
    try std.testing.expect(runtime.authorization() == .available);
    try std.testing.expectEqual(shown, runtime.view().avatar_revision.?);
    try std.testing.expect(runtime.prepareDue() == null);
    // Signed out, the window coming back asks nothing.
    try logOut(&runtime);
    platform.now_unix_seconds = 400;
    runtime.refreshProfileOnActivation();
    try std.testing.expect(!runtime.profile_refresh);
}

/// Metask as the summary sees it, each request on its own worker: the usage
/// history always fails, and the VIP level answers as `level` says.
const SummaryPartsTransport = struct {
    level: enum { body, unavailable, refused, unauthorized, network } = .body,
    level_body: []const u8 = "{\"level\":1}",
    histories: std.atomic.Value(usize) = .init(0),
    levels: std.atomic.Value(usize) = .init(0),
    /// Keeps the next request of one part underway.
    held: ?metask_client.RequestKind = null,
    release: std.Io.Event = .unset,

    fn runtimeFor(self: *@This()) Runtime {
        return Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), .{ .context = self, .perform_fn = perform, .retire_fn = metask_client.retireNothing }, TestSupport.loopbackEndpoint(), .{ .context = self, .notify_fn = runtimeTestWake });
    }

    fn perform(context: *anyopaque, request: metask_client.Request, output: []u8) metask_client.TransportError!metask_client.Response {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.held == request.kind) self.release.wait(std.testing.io) catch return error.NetworkFailed;
        const status: u16, const body: []const u8 = switch (request.kind) {
            .usage_stats => blk: {
                _ = self.histories.fetchAdd(1, .acq_rel);
                break :blk .{ 503, "{}" };
            },
            .vip_level => blk: {
                _ = self.levels.fetchAdd(1, .acq_rel);
                if (!std.mem.eql(u8, request.bearer orelse "", "access-token") or request.principal == null) return error.ProtocolFailed;
                break :blk switch (self.level) {
                    .body => .{ 200, self.level_body },
                    .unavailable => .{ 502, "" },
                    .refused => .{ 403, "{}" },
                    .unauthorized => .{ 401, "{}" },
                    .network => return error.NetworkFailed,
                };
            },
            .revoke => .{ 200, "" },
            else => return error.ProtocolFailed,
        };
        @memcpy(output[0..body.len], body);
        return .{ .status = status, .body = output[0..body.len] };
    }
};

fn signInForSummary(runtime: *Runtime, account_id: []const u8) !void {
    var authenticated = try TestSupport.prepareAuthenticated(runtime, account_id, "Metask", "access-token", "refresh-token", 1_789_441_000);
    defer authenticated.deinit();
    runtime.commit(&authenticated);
    _ = runtime.reconcileSummary();
}

fn finishSummary(runtime: *Runtime) void {
    TestSupport.joinSummary(runtime);
    _ = runtime.drainSummary();
}

fn refreshSummaryAgain(runtime: *Runtime) !void {
    try std.testing.expect(runtime.refreshSummary().result.accepted);
    finishSummary(runtime);
}

test "the VIP level is asked for with the usage history, and one that cannot be learned keeps the last" {
    var transport: SummaryPartsTransport = .{};
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 1_789_440_000 };
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var records: log.testing.Records = .{ .only = .@"account.operation_failed" };
    runtime.log_sink = records.sink();
    defer runtime.log_sink = null;
    // An answer without a usable level is a level not known, not level 0.
    transport.level_body = "{\"level\":-1}";
    try signInForSummary(&runtime, "account-1");
    try std.testing.expectEqual(@as(?u8, null), runtime.view().summary.vip_level);
    finishSummary(&runtime);
    try std.testing.expectEqual(@as(?u8, null), runtime.view().summary.vip_level);
    // The history failing says nothing of the level.
    for ([_]u8{ 0, 1, 5 }) |level| {
        var body: [32]u8 = undefined;
        transport.level_body = try std.fmt.bufPrint(&body, "{{\"level\":{d}}}", .{level});
        try refreshSummaryAgain(&runtime);
        try std.testing.expectEqual(@as(?u8, level), runtime.view().summary.vip_level);
        try std.testing.expectEqual(contract.SummaryAvailability.unavailable, runtime.view().summary.history.availability);
    }
    // Nor does any way of not learning it take away what was known.
    records.count = 0;
    for ([_]@FieldType(SummaryPartsTransport, "level"){ .unavailable, .refused, .network }) |level| {
        transport.level = level;
        try refreshSummaryAgain(&runtime);
        try std.testing.expectEqual(@as(?u8, 5), runtime.view().summary.vip_level);
    }
    transport.level = .body;
    transport.level_body = "{\"level\":\"6\"}";
    try refreshSummaryAgain(&runtime);
    try std.testing.expectEqual(@as(?u8, 5), runtime.view().summary.vip_level);
    // Both parts of all four refreshes are on record, each under its own name.
    try std.testing.expectEqual(@as(usize, 8), records.count);
    try records.expect(0, .@"account.operation_failed", .warn, .{ .operation = "load_vip_level", .reason = "metask_service_unavailable", .origin = "external_service" });
    // Each refresh asked each once.
    try std.testing.expectEqual(transport.histories.load(.acquire), transport.levels.load(.acquire));
}

test "the usage history and the VIP level never wait for each other" {
    for ([_]metask_client.RequestKind{ .usage_stats, .vip_level }) |held| {
        var transport: SummaryPartsTransport = .{ .held = held };
        var runtime = transport.runtimeFor();
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 1_789_440_000 };
        TestSupport.attachPlatform(&runtime, &platform);
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        defer transport.release.set(std.testing.io);
        try signInForSummary(&runtime, "account-1");
        const answered = if (held == .usage_stats) runtime.vip_level_job.? else runtime.summary_job.?;
        answered.join();
        try std.testing.expect(runtime.drainSummary());
        const summary = runtime.view().summary;
        try std.testing.expectEqual(@as(?u8, if (held == .usage_stats) 1 else null), summary.vip_level);
        try std.testing.expectEqual(if (held == .usage_stats) contract.SummaryOperation.refreshing else contract.SummaryOperation.idle, summary.operation);
        if (held == .vip_level) {
            // A refresh meanwhile asks for the history alone: the level is
            // underway already.
            try std.testing.expect(runtime.refreshSummary().result.accepted);
            runtime.summary_job.?.join();
            try std.testing.expect(runtime.drainSummary());
            try std.testing.expectEqual(@as(usize, 2), transport.histories.load(.acquire));
        }
        // Signing out takes both away at once, without waiting for the one
        // still underway, and its late answer shows nothing.
        try logOut(&runtime);
        _ = runtime.reconcileSummary();
        try std.testing.expect(runtime.summary_job == null and runtime.vip_level_job == null);
        try std.testing.expect(runtime.retired_summaries != null);
        try std.testing.expectEqual(@as(?u8, null), runtime.view().summary.vip_level);
        transport.release.set(std.testing.io);
        runtime.retired_summaries.?.join();
        try std.testing.expect(!runtime.drainSummary());
        try std.testing.expect(runtime.retired_summaries == null);
        try std.testing.expectEqual(@as(?u8, null), runtime.summary.view().vip_level);
    }
}

test "another account never shows the last one's VIP level" {
    var transport: SummaryPartsTransport = .{ .level = .unavailable };
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 1_789_440_000 };
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    // What the account signed in before this one was shown.
    const before = try runtime.summary.begin("account-0");
    runtime.summary.learnVipLevel(4);
    try std.testing.expect(runtime.summary.fail(before.attempt_id, .metask_service_unavailable));
    try signInForSummary(&runtime, "account-1");
    try std.testing.expectEqualStrings("account-1", runtime.view().account_id);
    try std.testing.expectEqual(@as(?u8, null), runtime.view().summary.vip_level);
    finishSummary(&runtime);
    try std.testing.expectEqual(@as(?u8, null), runtime.view().summary.vip_level);
}

test "a 401 on the VIP level is Account's to judge like any other" {
    var transport: SummaryPartsTransport = .{ .level = .unauthorized };
    var runtime = transport.runtimeFor();
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 1_789_440_000 };
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }
    var records: log.testing.Records = .{ .only = .@"account.credential_rejected" };
    runtime.log_sink = records.sink();
    defer runtime.log_sink = null;
    try signInForSummary(&runtime, "account-1");
    finishSummary(&runtime);
    const reported = runtime.unauthorized.?;
    try std.testing.expectEqual(runtime.credentials.current.?.generation, reported.generation);
    try std.testing.expectEqual(contract.Unauthorized.other, reported.kind);
    try std.testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"account.credential_rejected", .warn, .{ .kind = "other", .consumer = "vip_level", .origin = "external_service" });
    try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
    try std.testing.expectEqual(@as(?u8, null), runtime.view().summary.vip_level);
}

test "renewal lead time scales to one quarter of lifetime clamped between 90 and 240 seconds on both clocks" {
    const Case = struct {
        lifetime: i64,
        expected_wait: i64,
    };
    const cases = [_]Case{
        .{ .lifetime = 3_600, .expected_wait = 3_360 },
        .{ .lifetime = 960, .expected_wait = 720 },
        .{ .lifetime = 600, .expected_wait = 450 },
        .{ .lifetime = 360, .expected_wait = 270 },
        .{ .lifetime = 300, .expected_wait = 210 },
        .{ .lifetime = 60, .expected_wait = 30 },
        .{ .lifetime = 30, .expected_wait = 30 },
    };
    const wall_start: i64 = 1_000;
    const boot_start: i64 = 500;

    for (cases) |case| {
        var transport: RotationTestTransport = .{};
        var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
        var platform: TestSupport.Platform = .{ .now_unix_seconds = wall_start, .boot_seconds = boot_start };
        try platform.setStoredRefreshToken("refresh-token");
        TestSupport.attachPlatform(&runtime, &platform);
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }

        var authenticated = try TestSupport.prepareAuthenticatedAndSchedule(
            &runtime,
            "account-1",
            "Metask",
            "access-token",
            "refresh-token",
            wall_start + case.lifetime,
        );
        defer authenticated.deinit();
        runtime.commit(&authenticated);

        const expected_wall = wall_start + case.expected_wait;
        const expected_boot = boot_start + case.expected_wait;
        try std.testing.expectEqual(@as(?i64, expected_wall), runtime.renew_at.?.wall);
        try std.testing.expectEqual(expected_boot, runtime.renew_at.?.boot);

        // Wall clock: one second early is not due; the exact second is due alone.
        platform.now_unix_seconds = expected_wall - 1;
        platform.boot_seconds = expected_boot - 1;
        try std.testing.expect(runtime.prepareDue() == null);
        platform.now_unix_seconds = expected_wall;
        {
            var wall_due = runtime.prepareDue() orelse return error.TestUnexpectedResult;
            defer wall_due.deinit();
            try std.testing.expect(wall_due.transition.takeEffect().? == .refresh_token);
        }

        // Boot clock: one second early is not due; the exact second is due alone.
        platform.now_unix_seconds = expected_wall - 1;
        platform.boot_seconds = expected_boot - 1;
        try std.testing.expect(runtime.prepareDue() == null);
        platform.boot_seconds = expected_boot;
        {
            var boot_due = runtime.prepareDue() orelse return error.TestUnexpectedResult;
            defer boot_due.deinit();
            try std.testing.expect(boot_due.transition.takeEffect().? == .refresh_token);
        }
    }

    // A token shorter than the 30-second minimum age still renews at expiry, never later.
    var transport: RotationTestTransport = .{};
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 100, .boot_seconds = 50 };
    var tiny_runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    TestSupport.attachPlatform(&tiny_runtime, &platform);
    defer {
        TestSupport.detachPlatform(&tiny_runtime);
        tiny_runtime.deinit();
    }
    var tiny_auth = try TestSupport.prepareAuthenticatedAndSchedule(&tiny_runtime, "account-1", "Metask", "access-token", "refresh-token", 110);
    defer tiny_auth.deinit();
    tiny_runtime.commit(&tiny_auth);
    try std.testing.expectEqual(@as(?i64, 110), tiny_runtime.renew_at.?.wall);
    try std.testing.expectEqual(@as(i64, 60), tiny_runtime.renew_at.?.boot);
}

test "five-minute token consecutive renewals keep the main 210-second interval" {
    const FiveMinuteTransport = struct {
        calls: usize = 0,
        fn port(self: *@This()) metask_client.Transport {
            return .{ .context = self, .perform_fn = perform, .retire_fn = metask_client.retireNothing };
        }
        fn perform(context: *anyopaque, request: metask_client.Request, output: []u8) metask_client.TransportError!metask_client.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (request.kind != .refresh_token) return error.ProtocolFailed;
            self.calls += 1;
            const body = if (self.calls % 2 == 1)
                "{\"access_token\":\"five-min-access-1\",\"refresh_token\":\"five-min-refresh-1\",\"token_type\":\"Bearer\",\"expires_in\":300}"
            else
                "{\"access_token\":\"five-min-access-2\",\"refresh_token\":\"five-min-refresh-2\",\"token_type\":\"Bearer\",\"expires_in\":300}";
            @memcpy(output[0..body.len], body);
            return .{ .status = 200, .body = output[0..body.len] };
        }
    };
    const main_interval: i64 = 300 - 90;
    var transport: FiveMinuteTransport = .{};
    var platform: TestSupport.Platform = .{ .now_unix_seconds = 1_000, .boot_seconds = 500 };
    try platform.setStoredRefreshToken("refresh-token");
    var runtime = Runtime.init(std.testing.allocator, std.testing.io, std.Thread.getCurrentId(), transport.port(), TestSupport.loopbackEndpoint(), .{ .context = &transport, .notify_fn = runtimeTestWake });
    TestSupport.attachPlatform(&runtime, &platform);
    defer {
        TestSupport.detachPlatform(&runtime);
        runtime.deinit();
    }

    var auth = try TestSupport.prepareAuthenticatedAndSchedule(&runtime, "account-1", "Metask", "access-token", "refresh-token", 1_300);
    defer auth.deinit();
    runtime.commit(&auth);
    const first_wall = runtime.renew_at.?.wall.?;
    const first_boot = runtime.renew_at.?.boot;
    try std.testing.expectEqual(@as(i64, 1_210), first_wall);
    try std.testing.expectEqual(@as(i64, 710), first_boot);
    platform.now_unix_seconds = first_wall - 1;
    platform.boot_seconds = first_boot - 1;
    try std.testing.expect(runtime.prepareDue() == null);

    platform.now_unix_seconds = first_wall;
    platform.boot_seconds = first_boot;
    try startDueRenewal(&runtime);
    try finishTestRefresh(&runtime);
    try std.testing.expectEqual(@as(usize, 1), transport.calls);
    try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
    try std.testing.expectEqual(contract.ErrorCode.none, runtime.view().error_code);
    const second_wall = runtime.renew_at.?.wall.?;
    const second_boot = runtime.renew_at.?.boot;
    try std.testing.expect(second_wall - first_wall >= main_interval);
    try std.testing.expect(second_boot - first_boot >= main_interval);
    try std.testing.expectEqual(@as(i64, 1_420), second_wall);
    try std.testing.expectEqual(@as(i64, 920), second_boot);
    platform.now_unix_seconds = second_wall - 1;
    platform.boot_seconds = second_boot - 1;
    try std.testing.expect(runtime.prepareDue() == null);
    try std.testing.expectEqual(@as(usize, 1), transport.calls);

    platform.now_unix_seconds = second_wall;
    platform.boot_seconds = second_boot;
    try startDueRenewal(&runtime);
    try finishTestRefresh(&runtime);
    try std.testing.expectEqual(@as(usize, 2), transport.calls);
    try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
    try std.testing.expectEqual(contract.ErrorCode.none, runtime.view().error_code);
    const third_wall = runtime.renew_at.?.wall.?;
    const third_boot = runtime.renew_at.?.boot;
    try std.testing.expect(third_wall - second_wall >= main_interval);
    try std.testing.expect(third_boot - second_boot >= main_interval);
    try std.testing.expectEqual(@as(i64, 1_630), third_wall);
    try std.testing.expectEqual(@as(i64, 1_130), third_boot);
    platform.now_unix_seconds = third_wall - 1;
    platform.boot_seconds = third_boot - 1;
    try std.testing.expect(runtime.prepareDue() == null);
    try std.testing.expectEqual(@as(usize, 2), transport.calls);
}

test "renewal lead time change keeps rotating-token safety boundary intact" {
    const unsent_cases = [_]struct {
        failure: metask_client.TransportError,
        expected_error: contract.ErrorCode,
    }{
        .{ .failure = error.NetworkNotSent, .expected_error = .metask_service_unavailable },
        .{ .failure = error.DeadlineExceededNotSent, .expected_error = .deadline_exceeded },
        .{ .failure = error.CancelledNotSent, .expected_error = .user_cancelled },
    };
    for (unsent_cases) |case| {
        var transport: RuntimeTestTransport = .{ .failure = case.failure };
        var runtime = try initRuntimeForUnitTest(&transport);
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100, .boot_seconds = 100 };
        try platform.setStoredRefreshToken("refresh-token");
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try beginTestRefresh(&runtime, &platform);
        try finishTestRefresh(&runtime);
        try std.testing.expectEqual(contract.AccountState.authenticated, runtime.view().state);
        try std.testing.expectEqual(case.expected_error, runtime.view().error_code);
        try std.testing.expectEqualStrings("refresh-token", platform.refresh_token[0..platform.refresh_token_len.?]);
        try std.testing.expect(platform.refresh_marker == null);
        try std.testing.expect(runtime.revokes == null);
        try std.testing.expectEqual(@as(?i64, null), runtime.renew_at.?.wall);
        try std.testing.expectEqual(@as(i64, 130), runtime.renew_at.?.boot);
        platform.now_unix_seconds = 129;
        platform.boot_seconds = 129;
        try std.testing.expect(runtime.prepareDue() == null);
        platform.now_unix_seconds = 130;
        platform.boot_seconds = 130;
        var due = runtime.prepareDue() orelse return error.TestUnexpectedResult;
        defer due.deinit();
        try std.testing.expect(due.transition.takeEffect().? == .refresh_token);
    }

    for ([_]metask_client.TransportError{
        error.NetworkFailed,
        error.DeadlineExceeded,
        error.Cancelled,
    }) |failure| {
        var transport: RuntimeTestTransport = .{ .failure = failure };
        var runtime = try initRuntimeForUnitTest(&transport);
        var platform: TestSupport.Platform = .{ .now_unix_seconds = 100, .boot_seconds = 100 };
        try platform.setStoredRefreshToken("refresh-token");
        defer {
            TestSupport.detachPlatform(&runtime);
            runtime.deinit();
        }
        try beginTestRefresh(&runtime, &platform);
        try finishTestRefresh(&runtime);
        try std.testing.expectEqual(contract.AccountState.signed_out, runtime.view().state);
        try std.testing.expectEqual(contract.ErrorCode.token_refresh_failed, runtime.view().error_code);
        try std.testing.expect(platform.refresh_token_len == null);
        try std.testing.expect(platform.refresh_marker == null);
        try std.testing.expect(runtime.revokes != null);
        try std.testing.expect(runtime.renew_at == null);
        platform.now_unix_seconds = 130;
        platform.boot_seconds = 130;
        try std.testing.expect(runtime.prepareDue() == null);
    }
}
