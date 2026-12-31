//! Reports the previous launch when it did not exit cleanly, on MetaWork's
//! own and once. fault.zig keeps what is known of that launch, Product says
//! whether an exit is reported and as what (`feedback.exitSource`), and this
//! decides when the report goes and carries it through.
//!
//! It goes at one of two moments:
//!
//! * After App.start, once the login that was kept has been restored or
//!   cannot be, and after `fault.starting_ms` at the latest. The report then
//!   names the account.
//! * Before Task history opens, without an account, when the previous launch
//!   ended while it was starting. This one may end the same way, before the
//!   other moment comes. Only then does startup wait for it, for at most
//!   `early_wait`; past that it goes on in the background.
//!
//! Everything here but the worker runs on the main thread. The worker owns
//! what it sends and needs neither the SDK nor the Account.
const std = @import("std");
const log = @import("metawork_log_contract");
const feedback = @import("metawork_product_feedback");
const account_contract = @import("metawork_account_contract");
const fault = @import("app_fault");
const coordinator = @import("feedback_coordinator.zig");
const http = @import("feedback_http_transport.zig");

/// Fires once, `fault.starting_ms` after App.start.
pub const timer_id: u64 = 0x4d57_4558_4954_5250;

/// `session_started_unix_ms` is when the user signed in to the system this
/// time (login_session.zig), and null when nothing says; then the exit is
/// one nobody can explain.
pub fn cause(previous: *const fault.PreviousRun, session_started_unix_ms: ?i64) feedback.ExitCause {
    if (previous.faultOfLastExit() != null) return .crash;
    const session = session_started_unix_ms orelse return .unknown;
    const marker = previous.marker orelse return .unknown;
    // A process whose clock could not be read wrote 0.
    if (marker.started_at_unix_ms <= 0 or session <= marker.started_at_unix_ms) return .unknown;
    return .session_ended;
}

/// Whether the user lets a report go now.
pub const Permission = struct {
    context: *const anyopaque,
    ask_fn: *const fn (*const anyopaque) Answer,

    /// `unknown` while nobody can say yet; the report waits, and is dropped
    /// if that lasts.
    pub const Answer = enum { allowed, refused, unknown };
};

/// What Account says of the login, as last committed.
pub const Login = struct {
    context: *anyopaque,
    read_fn: *const fn (*anyopaque) Status,

    /// `signing_in` is apart because a sign-in changes nothing of `use`
    /// until it ends, and then `use` is another account's.
    pub const Status = struct { signing_in: bool, use: account_contract.Authorization.Use };
};

pub const Reporter = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: http.Transport,
    log_sink: ?log.Sink,
    /// The build running now.
    environment: feedback.Environment,
    previous: fault.PreviousRun,
    /// What the exit is reported as; null when it is not to be, and once it
    /// was handed over or given up.
    source: ?feedback.Source,
    permission: Permission,
    early_wait: std.Io.Duration = .fromSeconds(3),
    login: ?Login = null,
    credentials: ?account_contract.CredentialSource = null,
    /// The confirmation of the kept login that the report waits for.
    epoch: ?u64 = null,
    /// The user began to sign in meanwhile: whoever comes of it was not
    /// there when the previous launch ended.
    signed_in_anew: bool = false,
    sending: ?*Sending = null,

    /// Call before Task history opens.
    pub fn sendEarly(self: *Reporter) void {
        if (self.source == null or !self.previous.endedStarting()) return;
        if (self.permission.ask_fn(self.permission.context) != .allowed) return;
        self.dispatch(false);
        const sending = self.sending orelse return;
        sending.done.waitTimeout(self.io, .{ .duration = .{ .clock = .awake, .raw = self.early_wait } }) catch {};
    }

    /// Call at the end of App.start.
    pub fn begin(self: *Reporter, login: Login, credentials: account_contract.CredentialSource) void {
        self.login = login;
        self.credentials = credentials;
        self.advance(false);
    }

    /// Something the report waits for may have changed.
    pub fn progress(self: *Reporter) void {
        self.advance(false);
    }

    /// The launch has lasted `fault.starting_ms`: it goes now or not at all.
    pub fn deadline(self: *Reporter) void {
        self.advance(true);
        self.source = null;
    }

    fn advance(self: *Reporter, last: bool) void {
        if (self.source == null) return;
        const login = self.login orelse return;
        const restored: enum { pending, restored, absent } = restored: {
            const status = login.read_fn(login.context);
            if (status.signing_in) self.signed_in_anew = true;
            if (self.signed_in_anew) break :restored .absent;
            switch (status.use) {
                .ready => break :restored .restored,
                .stop => break :restored .absent,
                .wait => |epoch| {
                    if (self.epoch == null) self.epoch = epoch;
                    // One confirmation ended without a login, offline say.
                    break :restored if (epoch == self.epoch.?) .pending else .absent;
                },
            }
        };
        switch (self.permission.ask_fn(self.permission.context)) {
            .allowed => {},
            .refused => {
                self.source = null;
                return;
            },
            .unknown => return,
        }
        if (restored == .pending and !last) return;
        self.dispatch(restored == .restored);
    }

    fn dispatch(self: *Reporter, with_account: bool) void {
        const source = self.source.?;
        self.source = null;
        const sending = self.prepare(source, with_account) catch
            return coordinator.Result.failure(.upload, .preparation, .internal).record(self.log_sink, .upload);
        sending.thread = std.Thread.spawn(.{}, Sending.run, .{sending}) catch {
            sending.destroy();
            return coordinator.Result.failure(.upload, .worker_start, .internal).record(self.log_sink, .upload);
        };
        self.sending = sending;
    }

    fn prepare(self: *Reporter, source: feedback.Source, with_account: bool) !*Sending {
        const marker = self.previous.marker.?;
        var environment = self.environment;
        if (!std.mem.eql(u8, marker.version(), self.environment.version)) {
            environment.version = marker.version();
            environment.agentcore_version = null;
            environment.abi_revision = null;
        }
        environment.build = @tagName(marker.artifact_kind);
        if (!feedback.validToken(environment.version, feedback.Limits.token_bytes)) return error.InvalidVersion;
        const sending = try self.allocator.create(Sending);
        sending.* = .{ .allocator = self.allocator, .io = self.io, .transport = self.transport, .log_sink = self.log_sink };
        errdefer sending.destroy();
        // The same exit has the same key: should the marker outlive this
        // launch, the service keeps one report of the two.
        _ = std.fmt.bufPrint(&sending.key, key_format, .{ marker.pid, @as(u64, @bitCast(marker.started_at_unix_ms)) }) catch unreachable;
        var buffer: [feedback.Limits.crash_bytes]u8 = undefined;
        sending.crash = try self.allocator.dupe(u8, fault.describePreviousRun(self.previous, &buffer));
        sending.report_json = try feedback.encodeReport(self.allocator, .{
            .kind = .@"error",
            .description = "",
            .environment = environment,
            .diagnostics = .{ .source = source },
        });
        // Without the account when it cannot be had: nobody retries this.
        if (with_account) if (self.credentials) |credentials| if (credentials.take() catch null) |taken| {
            var lease = taken;
            defer lease.deinit();
            sending.principal = self.allocator.dupe(u8, lease.principal_ref) catch return sending;
            sending.authorization = std.fmt.allocPrint(self.allocator, "Bearer {s}", .{lease.access_token}) catch null;
        };
        return sending;
    }

    /// Stops what is being sent and takes the worker back. Safe to repeat.
    pub fn shutdown(self: *Reporter) void {
        self.source = null;
        const sending = self.sending orelse return;
        self.sending = null;
        sending.cancellation.set(self.io);
        sending.thread.?.join();
        sending.destroy();
    }
};

const key_format = "exit-{x:0>8}-{x:0>16}";

const Sending = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: http.Transport,
    log_sink: ?log.Sink,
    key: [std.fmt.count(key_format, .{ @as(u32, 0), @as(u64, 0) })]u8 = undefined,
    crash: []u8 = &.{},
    report_json: []u8 = &.{},
    authorization: ?[]u8 = null,
    principal: ?[]u8 = null,
    cancellation: std.Io.Event = .unset,
    done: std.Io.Event = .unset,
    thread: ?std.Thread = null,

    fn run(self: *Sending) void {
        defer self.done.set(self.io);
        var report_id: feedback.ReportId = .{};
        const result = coordinator.send(.{
            .allocator = self.allocator,
            .io = self.io,
            .transport = self.transport,
            .key = &self.key,
            .report_json = self.report_json,
            .attachments = &.{.{ .name = feedback.crash_name, .bytes = self.crash }},
            .authorization = self.authorization,
            .principal = if (self.authorization != null) self.principal else null,
            .automatic = true,
            .cancellation = &self.cancellation,
        }, &report_id);
        // The rest stays until shutdown; a login does not outlive its use.
        self.forgetLogin();
        result.record(self.log_sink, .upload);
    }

    fn forgetLogin(self: *Sending) void {
        const value = self.authorization orelse return;
        std.crypto.secureZero(u8, value);
        self.allocator.free(value);
        self.authorization = null;
    }

    fn destroy(self: *Sending) void {
        self.allocator.free(self.crash);
        self.allocator.free(self.report_json);
        self.forgetLogin();
        if (self.principal) |value| self.allocator.free(value);
        self.allocator.destroy(self);
    }
};

const Harness = struct {
    answer: Permission.Answer = .allowed,
    login: Login.Status = .{ .signing_in = false, .use = .{ .wait = 0 } },
    /// Holds each upload until it is cancelled.
    stuck: bool = false,
    uploads: std.atomic.Value(usize) = .init(0),
    cancelled: bool = false,
    authorized: bool = false,
    key: [64]u8 = undefined,
    key_len: usize = 0,
    body: [16 * 1024]u8 = undefined,
    body_len: usize = 0,

    const running: feedback.Environment = .{ .version = "0.3.13", .build = "release", .os = "windows", .os_version = "10.0.19045", .arch = "x86_64", .agentcore_version = "0.23.0", .abi_revision = 39 };

    fn reporter(self: *Harness, previous: fault.PreviousRun, source: ?feedback.Source) Reporter {
        return .{
            .allocator = std.testing.allocator,
            .io = std.testing.io,
            .transport = .{ .context = self, .perform_fn = perform },
            .log_sink = null,
            .environment = running,
            .previous = previous,
            .source = source,
            .permission = .{ .context = self, .ask_fn = ask },
        };
    }

    fn begin(self: *Harness, reporter_: *Reporter) void {
        reporter_.begin(.{ .context = self, .read_fn = read }, .{ .context = self, .take_fn = take });
    }

    fn perform(context: *anyopaque, upload: http.Upload, output: []u8, cancel: *const std.Io.Event, _: *?u64) http.Error!http.Response {
        const self: *Harness = @ptrCast(@alignCast(context));
        self.authorized = upload.authorization != null;
        @memcpy(self.key[0..upload.key.len], upload.key);
        self.key_len = upload.key.len;
        @memcpy(self.body[0..upload.body.len], upload.body);
        self.body_len = upload.body.len;
        _ = self.uploads.fetchAdd(1, .release);
        if (self.stuck) {
            @constCast(cancel).waitUncancelable(std.testing.io);
            self.cancelled = true;
            return error.Cancelled;
        }
        const answer = "{\"id\":\"FB-20261231-TESTTEST\",\"duplicate\":false}";
        @memcpy(output[0..answer.len], answer);
        return .{ .status = 201, .body_len = answer.len };
    }

    fn ask(context: *const anyopaque) Permission.Answer {
        const self: *const Harness = @ptrCast(@alignCast(context));
        return self.answer;
    }

    fn read(context: *anyopaque) Login.Status {
        const self: *Harness = @ptrCast(@alignCast(context));
        return self.login;
    }

    fn take(_: *anyopaque) std.mem.Allocator.Error!?account_contract.OwnedAuthorizationLease {
        return account_contract.OwnedAuthorizationLease.init(std.testing.allocator, "principal-1", "token-1", 1) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => unreachable,
        };
    }

    /// Waits for what the reporter handed to its worker, if anything.
    fn settle(self: *const Harness, reporter_: *const Reporter) usize {
        if (reporter_.sending) |sending| sending.done.waitUncancelable(std.testing.io);
        return self.uploads.load(.acquire);
    }
};

fn ended(phase: fault.MarkerPhase, version: []const u8) fault.PreviousRun {
    var marker: fault.Marker = .{ .pid = 0x1a2b, .started_at_unix_ms = 1_798_000_000_000, .role = .ui, .artifact_kind = .release, .phase = phase, .version_storage = @splat(0) };
    @memcpy(marker.version_storage[0..version.len], version);
    return .{ .marker = marker, .record = null };
}

test "exit report names the build that ended, and the AgentCore only when it is this one's" {
    for ([_][]const u8{ "0.3.12", "0.3.13" }) |version| {
        var harness: Harness = .{ .login = .{ .signing_in = false, .use = .stop } };
        var reporter = harness.reporter(ended(.running, version), .abnormal_exit);
        defer reporter.shutdown();
        harness.begin(&reporter);
        try std.testing.expectEqual(1, harness.settle(&reporter));
        const body = harness.body[0..harness.body_len];
        const report = try std.fmt.allocPrint(std.testing.allocator, "{{\"kind\":\"error\",\"description\":\"\",\"client\":{{\"product\":\"metawork\",\"version\":\"{s}\",\"build\":\"release\",\"os\":\"windows\",\"os_version\":\"10.0.19045\",\"arch\":\"x86_64\"{s}}},\"diagnostics\":{{\"source\":\"abnormal_exit\"}}}}\r\n", .{ version, if (std.mem.eql(u8, version, Harness.running.version)) ",\"agentcore_version\":\"0.23.0\",\"abi_revision\":39" else "" });
        defer std.testing.allocator.free(report);
        try std.testing.expect(std.mem.indexOf(u8, body, report) != null);
        // The report and what is known of the exit, and no other file.
        try std.testing.expectEqual(2, std.mem.count(u8, body, "Content-Disposition: form-data;"));
        try std.testing.expect(std.mem.indexOf(u8, body, "filename=\"crash.txt\"") != null);
        // The key is the exit's own, whoever reports it.
        try std.testing.expectEqualStrings("exit-00001a2b-000001a2a126bc00", harness.key[0..harness.key_len]);
        try std.testing.expect(feedback.validKey(harness.key[0..harness.key_len]));
    }
}

test "exit report tells a crash, a login since and an exit nobody can explain apart" {
    var previous = ended(.running, "0.3.12");
    const started = previous.marker.?.started_at_unix_ms;
    try std.testing.expectEqual(feedback.ExitCause.session_ended, cause(&previous, started + 1));
    try std.testing.expectEqual(feedback.ExitCause.unknown, cause(&previous, started));
    try std.testing.expectEqual(feedback.ExitCause.unknown, cause(&previous, started - 1));
    // Nothing says when the user signed in, or when the launch started.
    try std.testing.expectEqual(feedback.ExitCause.unknown, cause(&previous, null));
    previous.marker.?.started_at_unix_ms = 0;
    try std.testing.expectEqual(feedback.ExitCause.unknown, cause(&previous, started));
    // A fault record decides whatever came after.
    previous.marker.?.started_at_unix_ms = started;
    var record: fault.Record = undefined;
    record.pid = previous.marker.?.pid;
    record.process_started_at_unix_ms = started;
    record.fault = .{ .kind = .posix_signal, .attempts = 1, .code = 11, .signal_code = 0, .access_kind = null, .thread_id = 1, .address = 0, .ip = 0, .sp = 0, .fp = 0, .at_unix_ms = started + 5, .frame_count = 0, .frames = @splat(0) };
    previous.record = record;
    try std.testing.expectEqual(feedback.ExitCause.crash, cause(&previous, started + 1));
}

test "exit report goes early for each of several launches that all end while starting" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const lease = try tmp.dir.createFile(std.testing.io, "lease", .{ .read = true, .truncate = false });
    defer lease.close(std.testing.io);
    const options: fault.Options = .{ .role = .ui, .directory = "", .identity = .{ .version = "0.3.13", .artifact_kind = .release, .core_manifest_sha256 = @splat(0), .core_abi_revision = 39 } };
    try std.testing.expect(fault.adoptInstanceMarker(lease, options) == null);
    var harness: Harness = .{};
    for (1..4) |launch| {
        const previous: fault.PreviousRun = .{ .marker = fault.adoptInstanceMarker(lease, options), .record = null };
        var reporter = harness.reporter(previous, .abnormal_exit);
        // It ends here, before App.start. Its report has gone already.
        defer reporter.shutdown();
        // However slow this machine is, the answer ends the wait.
        reporter.early_wait = .fromSeconds(60);
        reporter.sendEarly();
        try std.testing.expect(reporter.sending.?.done.isSet());
        try std.testing.expectEqual(launch, harness.uploads.load(.acquire));
        try std.testing.expect(!harness.authorized);
    }
    // One that lasted is not in a hurry.
    fault.markRunning(lease);
    var reporter = harness.reporter(.{ .marker = fault.adoptInstanceMarker(lease, options), .record = null }, .abnormal_exit);
    defer reporter.shutdown();
    reporter.sendEarly();
    try std.testing.expect(reporter.sending == null);
}

test "exit report that is stuck lets startup go on, and is taken back whenever the launch ends" {
    var harness: Harness = .{ .stuck = true };
    var reporter = harness.reporter(ended(.starting, "0.3.12"), .crash);
    defer reporter.shutdown();
    reporter.early_wait = .fromMilliseconds(1);
    reporter.sendEarly();
    try std.testing.expect(!reporter.sending.?.done.isSet());
    // It is not sent again at the other moment.
    harness.login.use = .stop;
    harness.begin(&reporter);
    reporter.deadline();
    reporter.shutdown();
    try std.testing.expect(harness.cancelled);
    try std.testing.expectEqual(1, harness.uploads.load(.acquire));
}

test "exit report names the restored login and no other" {
    const Case = struct { before: Login.Status, after: ?Login.Status, late: bool = false, authorized: bool };
    const waiting: Login.Status = .{ .signing_in = false, .use = .{ .wait = 4 } };
    const ready: Login.Status = .{ .signing_in = false, .use = .{ .ready = 1 } };
    for ([_]Case{
        .{ .before = ready, .after = null, .authorized = true },
        .{ .before = .{ .signing_in = false, .use = .stop }, .after = null, .authorized = false },
        .{ .before = waiting, .after = ready, .authorized = true },
        // The kept login could not be confirmed, offline say.
        .{ .before = waiting, .after = .{ .signing_in = false, .use = .{ .wait = 5 } }, .authorized = false },
        .{ .before = waiting, .after = null, .late = true, .authorized = false },
        // The user signs in meanwhile, which changes nothing of `use`.
        .{ .before = waiting, .after = .{ .signing_in = true, .use = .{ .wait = 4 } }, .authorized = false },
    }) |case| {
        var harness: Harness = .{ .login = case.before };
        var reporter = harness.reporter(ended(.running, "0.3.12"), .crash);
        defer reporter.shutdown();
        reporter.progress();
        harness.begin(&reporter);
        if (case.after != null or case.late) {
            reporter.progress();
            try std.testing.expect(reporter.sending == null);
        }
        if (case.after) |status| {
            harness.login = status;
            reporter.progress();
        }
        if (case.late) reporter.deadline();
        try std.testing.expectEqual(1, harness.settle(&reporter));
        try std.testing.expectEqual(case.authorized, harness.authorized);
        // The login's copy ends with the upload, not with the launch.
        try std.testing.expect(reporter.sending.?.authorization == null);
        reporter.progress();
        reporter.deadline();
        try std.testing.expectEqual(1, harness.settle(&reporter));
    }
    // Whoever signed in while nobody could say whether it may go.
    var harness: Harness = .{ .answer = .unknown, .login = .{ .signing_in = true, .use = .{ .wait = 4 } } };
    var reporter = harness.reporter(ended(.running, "0.3.12"), .crash);
    defer reporter.shutdown();
    harness.begin(&reporter);
    harness.login = ready;
    harness.answer = .allowed;
    reporter.progress();
    try std.testing.expectEqual(1, harness.settle(&reporter));
    try std.testing.expect(!harness.authorized);
}

test "exit report goes only when the user allows it by then" {
    const Case = struct { early: Permission.Answer, begun: Permission.Answer, later: Permission.Answer = .allowed, uploads: usize };
    for ([_]Case{
        .{ .early = .refused, .begun = .refused, .uploads = 0 },
        .{ .early = .unknown, .begun = .unknown, .later = .unknown, .uploads = 0 },
        .{ .early = .unknown, .begun = .unknown, .later = .refused, .uploads = 0 },
        .{ .early = .unknown, .begun = .unknown, .later = .allowed, .uploads = 1 },
        // Turned off while it waits.
        .{ .early = .unknown, .begun = .allowed, .later = .refused, .uploads = 0 },
    }) |case| {
        var harness: Harness = .{ .answer = case.early };
        var reporter = harness.reporter(ended(.starting, "0.3.12"), .crash);
        defer reporter.shutdown();
        reporter.sendEarly();
        try std.testing.expect(reporter.sending == null);
        harness.answer = case.begun;
        harness.begin(&reporter);
        try std.testing.expect(reporter.sending == null);
        harness.answer = case.later;
        reporter.deadline();
        try std.testing.expectEqual(case.uploads, harness.settle(&reporter));
        // Past the deadline nothing goes any more.
        harness.answer = .allowed;
        reporter.progress();
        try std.testing.expectEqual(case.uploads, harness.settle(&reporter));
    }
}

test "exit report of an exit that is not reported does nothing" {
    var harness: Harness = .{ .login = .{ .signing_in = false, .use = .stop } };
    var reporter = harness.reporter(ended(.starting, "0.3.12"), null);
    defer reporter.shutdown();
    reporter.sendEarly();
    harness.begin(&reporter);
    reporter.deadline();
    try std.testing.expectEqual(0, harness.settle(&reporter));
}
