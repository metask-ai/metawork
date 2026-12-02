//! Update-only lifecycle coordinator. Jobs hold owned requests and a narrow
//! transport, never Product state, Account credentials or a Native Runtime.
const std = @import("std");
const update = @import("metawork_product_update");
const http = @import("update_http_transport.zig");

pub const timer_id: u64 = 0x4d575550;
pub const Outcome = update.CommandOutcome;
pub const Host = struct {
    context: ?*anyopaque,
    now_ns_fn: *const fn (?*anyopaque) u64,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    start_timer_fn: *const fn (?*anyopaque, u64, u64, bool) anyerror!void,
    cancel_timer_fn: *const fn (?*anyopaque, u64) anyerror!void,
    open_fn: *const fn (?*anyopaque, []const u8) anyerror!void,
    on_main_thread_fn: *const fn (?*anyopaque) bool,
};

const Work = union(enum) { check: update.CheckPreparation, download: update.DownloadPreparation };
const Job = struct {
    allocator: std.mem.Allocator,
    transport: http.Transport,
    work: Work,
    cancellation: http.Cancellation,
    wake_context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    finished: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    check_completion: update.CheckCompletion = .{ .failed = .{ .kind = .unavailable } },
    head_result: update.HeadResult = .network,
    /// Execution evidence for this attempt, absent once a response arrived.
    diagnostic: ?update.CheckDiagnostic = null,

    fn run(self: *Job) void {
        defer {
            self.finished.store(true, .release);
            self.wake_fn(self.wake_context) catch {};
        }
        var buffer: [update.Limits.manifest_bytes]u8 = undefined;
        const request: http.Request = switch (self.work) {
            .check => .manifest,
            .download => |value| .{ .download = value.url },
        };
        const response = self.transport.perform_fn(self.transport.context, request, &buffer, &self.cancellation, &self.diagnostic) catch |err| {
            self.check_completion = .{ .failed = .{ .kind = switch (err) {
                error.Timeout => .timeout,
                error.InvalidResponse => .invalid_manifest,
                else => .network,
            }, .diagnostic = self.diagnostic } };
            self.head_result = if (err == error.Timeout) .timeout else .network;
            return;
        };
        switch (self.work) {
            .check => |input| {
                // A response arrived, so there is no execution evidence: the
                // status or the body is the whole fact.
                if (response.status != 200) return self.answered(response, .network);
                if (response.body_len > buffer.len) return self.answered(response, .invalid_manifest);
                const release = update.parseManifest(self.allocator, buffer[0..response.body_len], input.target) catch
                    return self.answered(response, .invalid_manifest);
                self.check_completion = .{ .release = release };
            },
            .download => self.prechecked(response.status),
        }
    }

    /// A check the server answered with something this client cannot use. The
    /// execution layer logs every request that failed on its way out, and this
    /// is the one failure it cannot see, because the request itself succeeded.
    /// Typed facts only: a status, a byte count and the resulting class, so
    /// the record carries no endpoint, header or response body.
    fn answered(self: *Job, response: http.Response, kind: update.CheckError) void {
        self.check_completion = .{ .failed = .{ .kind = kind } };
        std.log.scoped(.metawork).warn("update check consumer=update status={d} body_bytes={d} kind={s}", .{
            response.status, response.body_len, @tagName(kind),
        });
    }

    /// A download precheck the server answered with a status that rules the
    /// link out. The same blind spot as an unusable check: the request itself
    /// succeeded, so the execution layer never sees it, and the outcome lives
    /// nowhere but in the Product's download error. Typed facts only, and no
    /// part of the address: the download URL comes from the manifest, so it is
    /// an external address this record must never carry.
    fn prechecked(self: *Job, status: u16) void {
        self.head_result = update.headResult(status);
        const ruled_out = ruledOut(self.head_result) orelse return;
        std.log.scoped(.metawork).warn("update download consumer=update status={d} result={s}", .{ status, @tagName(ruled_out) });
    }

    /// The precheck answers worth recording. `accessible` and `unsupported`
    /// both let the handoff proceed, so only the classes that stop it leave a
    /// line; which status means what stays the Product's classification.
    fn ruledOut(result: update.HeadResult) ?update.HeadResult {
        return switch (result) {
            .accessible, .unsupported => null,
            .invalid_link, .network, .timeout => result,
        };
    }

    fn join(self: *Job) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    fn destroy(self: *Job) void {
        std.debug.assert(self.thread == null);
        self.allocator.destroy(self);
    }
};

pub const Coordinator = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    management: update.Management,
    transport: http.Transport,
    host: Host,
    check: ?*Job = null,
    download: ?*Job = null,
    stopped: bool = true,

    fn now(self: *const Coordinator) u64 {
        return self.host.now_ns_fn(self.host.context) / std.time.ns_per_ms;
    }

    fn assertMain(self: *const Coordinator) void {
        std.debug.assert(self.host.on_main_thread_fn(self.host.context));
    }

    pub fn start(self: *Coordinator, automatic: bool) void {
        self.assertMain();
        self.stopped = false;
        self.management.start_fn(self.management.context, self.now(), automatic);
        self.reconcileTimer();
    }

    fn startJob(self: *Coordinator, work: Work) !*Job {
        const job = try self.allocator.create(Job);
        errdefer self.allocator.destroy(job);
        job.* = .{ .allocator = self.allocator, .transport = self.transport, .work = work, .cancellation = .{ .io = self.io }, .wake_context = self.host.context, .wake_fn = self.host.wake_fn };
        job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
        return job;
    }

    pub fn requestCheck(self: *Coordinator) Outcome {
        self.assertMain();
        if (self.stopped) return .unavailable;
        if (self.check != null) return .accepted;
        const input = self.management.begin_check_fn(self.management.context) orelse return .unavailable;
        self.check = self.startJob(.{ .check = input }) catch {
            self.management.complete_check_fn(self.management.context, self.now(), input.id, .{ .failed = .{ .kind = .unavailable } });
            return .unavailable;
        };
        self.reconcileTimer();
        return if (self.stopped) .unavailable else .accepted;
    }

    pub fn requestDownload(self: *Coordinator, expected_version: []const u8) Outcome {
        self.assertMain();
        if (self.stopped) return .unavailable;
        if (self.download) |job| {
            // A new document cannot coalesce onto a revoked old document's
            // job, even while that job is finishing its cancellation drain.
            if (job.cancellation.state.load(.acquire) != 0) return .unavailable;
            return if (std.mem.eql(u8, expected_version, job.work.download.version.text.slice())) .accepted else .rejected;
        }
        const input = self.management.begin_download_fn(self.management.context, expected_version) orelse return .rejected;
        self.download = self.startJob(.{ .download = input }) catch {
            _ = self.management.complete_download_fn(self.management.context, input.id, .network);
            return .unavailable;
        };
        self.reconcileTimer();
        return if (self.stopped) .unavailable else .accepted;
    }

    pub fn openWebsite(self: *Coordinator) bool {
        self.assertMain();
        if (self.stopped) return false;
        self.host.open_fn(self.host.context, update.website_url) catch return false;
        return true;
    }

    pub fn cancelDownload(self: *Coordinator) void {
        self.assertMain();
        if (self.download) |job| job.cancellation.cancel();
        self.management.cancel_download_fn(self.management.context);
    }

    pub fn drain(self: *Coordinator) void {
        self.assertMain();
        if (self.stopped) return;
        if (self.check) |job| if (job.finished.load(.acquire)) {
            job.join();
            self.management.complete_check_fn(self.management.context, self.now(), job.work.check.id, job.check_completion);
            job.destroy();
            self.check = null;
        };
        if (self.download) |job| if (job.finished.load(.acquire)) {
            job.join();
            if (self.management.complete_download_fn(self.management.context, job.work.download.id, job.head_result)) |url| {
                const opened = if (self.host.open_fn(self.host.context, url.slice())) |_| true else |_| false;
                self.management.browser_result_fn(self.management.context, opened);
            }
            job.destroy();
            self.download = null;
        };
        self.reconcileTimer();
    }

    pub fn onTimer(self: *Coordinator) void {
        self.assertMain();
        if (self.stopped) return;
        self.drain();
        if (self.management.next_check_fn(self.management.context)) |at| if (self.now() >= at) {
            _ = self.requestCheck();
        };
        self.reconcileTimer();
    }

    fn reconcileTimer(self: *Coordinator) void {
        if (self.stopped) return;
        const busy = self.check != null or self.download != null;
        const next = self.management.next_check_fn(self.management.context);
        const ms: u64 = if (busy) 50 else if (next) |at| @max(1, at -| self.now()) else {
            self.host.cancel_timer_fn(self.host.context, timer_id) catch {};
            return;
        };
        // This short timer is also the completion wake recovery path. No
        // Renderer polling or Agent worker is needed to finish a request.
        self.host.start_timer_fn(self.host.context, timer_id, ms *| std.time.ns_per_ms, false) catch self.shutdown();
    }

    pub fn shutdown(self: *Coordinator) void {
        self.assertMain();
        if (self.stopped) return;
        self.stopped = true;
        self.management.stop_fn(self.management.context);
        self.host.cancel_timer_fn(self.host.context, timer_id) catch {};
        if (self.check) |job| job.cancellation.cancel();
        if (self.download) |job| job.cancellation.cancel();
        if (self.check) |job| {
            job.join();
            job.destroy();
        }
        if (self.download) |job| {
            job.join();
            job.destroy();
        }
        self.check = null;
        self.download = null;
    }
};

const TestHost = struct {
    state: update.Runtime,
    main_thread: std.Thread.Id,
    now_ms: u64 = 0,
    timer_ns: ?u64 = null,
    timer_fails: bool = false,
    wake_fails: bool = false,
    browser_fails: bool = false,
    opened: usize = 0,
    last_url: [update.Limits.url_bytes]u8 = undefined,
    last_url_len: usize = 0,
    requests: std.atomic.Value(u32) = .init(0),
    head_status: u16 = 200,
    check_status: u16 = 200,
    diagnostic: ?update.CheckDiagnostic = null,
    fail_check: ?http.Error = null,
    block_download: bool = false,
    block_check: bool = false,
    body: []const u8 = "{\"version\":\"0.2.8\",\"downloads\":{\"macos\":{\"arm64\":\"https://downloads.metask-ai.com/metawork/new.dmg?release=0.2.8\"}}}",

    fn init() !TestHost {
        return .{ .state = try update.Runtime.init("0.2.7", .{ .os = .macos, .arch = .arm64 }), .main_thread = std.Thread.getCurrentId() };
    }
    fn owner(context: *anyopaque) *TestHost {
        return @ptrCast(@alignCast(context));
    }
    fn start(context: *anyopaque, ms: u64, automatic: bool) void {
        owner(context).state.start(ms, automatic);
    }
    fn next(context: *anyopaque) ?u64 {
        return owner(context).state.next_check_ms;
    }
    fn beginCheck(context: *anyopaque) ?update.CheckPreparation {
        const self = owner(context);
        return .{ .id = self.state.beginCheck() orelse return null, .target = self.state.target };
    }
    fn completeCheck(context: *anyopaque, ms: u64, id: u64, completion: update.CheckCompletion) void {
        const self = owner(context);
        std.debug.assert(std.Thread.getCurrentId() == self.main_thread);
        _ = self.state.completeCheck(ms, id, completion);
    }
    fn beginDownload(context: *anyopaque, version: []const u8) ?update.DownloadPreparation {
        return owner(context).state.beginDownload(version);
    }
    fn completeDownload(context: *anyopaque, id: u64, result: update.HeadResult) ?update.Url {
        const self = owner(context);
        std.debug.assert(std.Thread.getCurrentId() == self.main_thread);
        return self.state.completeDownload(id, result);
    }
    fn browserResult(context: *anyopaque, opened: bool) void {
        owner(context).state.browserResult(opened);
    }
    fn cancel(context: *anyopaque) void {
        owner(context).state.cancelDownload();
    }
    fn stop(context: *anyopaque) void {
        owner(context).state.stop();
    }
    fn now(context: ?*anyopaque) u64 {
        return owner(context.?).now_ms * std.time.ns_per_ms;
    }
    fn wake(context: ?*anyopaque) !void {
        if (owner(context.?).wake_fails) return error.InjectedWakeFailure;
    }
    fn arm(context: ?*anyopaque, id: u64, ns: u64, repeating: bool) !void {
        const self = owner(context.?);
        try std.testing.expectEqual(timer_id, id);
        try std.testing.expect(!repeating);
        if (self.timer_fails) return error.InjectedTimerFailure;
        self.timer_ns = ns;
    }
    fn disarm(context: ?*anyopaque, id: u64) !void {
        try std.testing.expectEqual(timer_id, id);
        owner(context.?).timer_ns = null;
    }
    fn open(context: ?*anyopaque, url: []const u8) !void {
        const self = owner(context.?);
        try std.testing.expectEqual(self.main_thread, std.Thread.getCurrentId());
        if (self.browser_fails) return error.HandlerUnavailable;
        self.opened += 1;
        @memcpy(self.last_url[0..url.len], url);
        self.last_url_len = url.len;
    }
    fn onMain(context: ?*anyopaque) bool {
        return owner(context.?).main_thread == std.Thread.getCurrentId();
    }
    fn perform(context: *anyopaque, request: http.Request, output: []u8, cancellation: *const http.Cancellation, diagnostic: *?update.CheckDiagnostic) http.Error!http.Response {
        const self = owner(context);
        _ = self.requests.fetchAdd(1, .release);
        diagnostic.* = self.diagnostic;
        if ((request == .manifest and self.block_check) or (request == .download and self.block_download)) {
            while (cancellation.state.load(.acquire) == 0) std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch return error.Cancelled;
            return error.Cancelled;
        }
        if (request == .download) return .{ .status = self.head_status };
        if (self.fail_check) |failure| return failure;
        @memcpy(output[0..self.body.len], self.body);
        return .{ .status = self.check_status, .body_len = self.body.len };
    }
    fn coordinator(self: *TestHost) Coordinator {
        return .{ .allocator = std.testing.allocator, .io = std.testing.io, .management = .{ .context = self, .start_fn = start, .next_check_fn = next, .begin_check_fn = beginCheck, .complete_check_fn = completeCheck, .begin_download_fn = beginDownload, .complete_download_fn = completeDownload, .browser_result_fn = browserResult, .cancel_download_fn = cancel, .stop_fn = stop }, .transport = .{ .context = self, .perform_fn = perform }, .host = .{ .context = self, .now_ns_fn = now, .wake_fn = wake, .start_timer_fn = arm, .cancel_timer_fn = disarm, .open_fn = open, .on_main_thread_fn = onMain } };
    }
    fn settle(coordinator_value: *Coordinator) !void {
        for (0..1000) |_| {
            coordinator_value.drain();
            if (coordinator_value.check == null and coordinator_value.download == null) return;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.UpdateDidNotSettle;
    }
    fn awaitRequests(self: *TestHost, count: u32) !void {
        for (0..1000) |_| {
            if (self.requests.load(.acquire) >= count) return;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.UpdateDidNotStart;
    }
};

test "updates lifecycle starts after delay, coalesces requests and recovers a missed wake with its timer" {
    var host = try TestHost.init();
    host.wake_fails = true;
    var coordinator = host.coordinator();
    coordinator.start(true);
    defer coordinator.shutdown();
    try std.testing.expectEqual(30_000 * std.time.ns_per_ms, host.timer_ns.?);
    host.now_ms = 29_999;
    coordinator.onTimer();
    try std.testing.expectEqual(@as(u32, 0), host.requests.load(.acquire));
    host.now_ms = 30_000;
    coordinator.onTimer();
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestCheck());
    try std.testing.expectEqual(50 * std.time.ns_per_ms, host.timer_ns.?);
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(@as(u32, 1), host.requests.load(.acquire));
    try std.testing.expect(host.state.view().updateAvailable);
    try std.testing.expectEqual(update.Limits.interval_ms * std.time.ns_per_ms, host.timer_ns.?);
}

test "updates arm the short interval after a failed check and the ordinary one after a success" {
    var host = try TestHost.init();
    host.fail_check = error.Network;
    var coordinator = host.coordinator();
    coordinator.start(true);
    defer coordinator.shutdown();
    host.now_ms = 30_000;
    coordinator.onTimer();
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(update.CheckState.failed, host.state.view().checkState);
    // The result, not the attempt, decides the next automatic check, so the
    // failure is already armed at the short interval rather than a whole day.
    try std.testing.expectEqual(update.Limits.retry_interval_ms * std.time.ns_per_ms, host.timer_ns.?);
    host.fail_check = null;
    host.now_ms += update.Limits.retry_interval_ms;
    coordinator.onTimer();
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(@as(u32, 2), host.requests.load(.acquire));
    try std.testing.expectEqual(update.CheckState.succeeded, host.state.view().checkState);
    try std.testing.expectEqual(update.Limits.interval_ms * std.time.ns_per_ms, host.timer_ns.?);
}

test "updates download errors never auto-open the website and unsupported HEAD still hands off" {
    var host = try TestHost.init();
    var coordinator = host.coordinator();
    coordinator.start(false);
    defer coordinator.shutdown();
    try std.testing.expect(host.timer_ns == null);
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestCheck());
    try TestHost.settle(&coordinator);
    host.head_status = 404;
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestDownload("0.2.8"));
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(update.DownloadError.invalid_link, host.state.view().downloadError);
    try std.testing.expectEqual(@as(usize, 0), host.opened);
    try std.testing.expect(coordinator.openWebsite());
    try std.testing.expectEqualStrings(update.website_url, host.last_url[0..host.last_url_len]);
    host.head_status = 501;
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestDownload("0.2.8"));
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(@as(usize, 2), host.opened);
    try std.testing.expectEqualStrings("https://downloads.metask-ai.com/metawork/new.dmg?release=0.2.8", host.last_url[0..host.last_url_len]);
    try std.testing.expectEqual(update.DownloadState.opened, host.state.view().downloadState);
    try std.testing.expect(host.state.view().updateAvailable);
    host.browser_fails = true;
    _ = coordinator.requestDownload("0.2.8");
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(update.DownloadError.browser_unavailable, host.state.view().downloadError);
}

test "updates disconnect cancels only the pending download, while shutdown joins all work" {
    var host = try TestHost.init();
    var coordinator = host.coordinator();
    coordinator.start(false);
    defer coordinator.shutdown();
    _ = coordinator.requestCheck();
    try TestHost.settle(&coordinator);
    host.block_download = true;
    _ = coordinator.requestDownload("0.2.8");
    try host.awaitRequests(2);
    coordinator.cancelDownload();
    try std.testing.expectEqual(Outcome.unavailable, coordinator.requestDownload("0.2.8"));
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(@as(usize, 0), host.opened);
    try std.testing.expectEqual(update.DownloadState.idle, host.state.view().downloadState);
    host.block_check = true;
    _ = coordinator.requestCheck();
    try host.awaitRequests(3);
    coordinator.shutdown();
    try std.testing.expect(coordinator.check == null and coordinator.download == null);
    try std.testing.expectEqual(update.CheckState.unavailable, host.state.view().checkState);
    try std.testing.expectEqual(Outcome.unavailable, coordinator.requestCheck());
    try std.testing.expect(!coordinator.openWebsite());
}

test "updates publish execution evidence for transport failures and none for answered requests" {
    const transport_failures = [_]struct { failure: http.Error, kind: update.CheckError }{
        .{ .failure = error.Timeout, .kind = .timeout },
        .{ .failure = error.Network, .kind = .network },
        .{ .failure = error.InvalidResponse, .kind = .invalid_manifest },
    };
    const evidence: update.CheckDiagnostic = .{ .phase = .connect, .cause = .tls_failed, .elapsed = .under_5s };
    for (transport_failures) |case| {
        var host = try TestHost.init();
        host.fail_check = case.failure;
        host.diagnostic = evidence;
        var coordinator = host.coordinator();
        coordinator.start(false);
        defer coordinator.shutdown();
        try std.testing.expectEqual(Outcome.accepted, coordinator.requestCheck());
        try TestHost.settle(&coordinator);
        try std.testing.expectEqual(case.kind, host.state.view().checkError);
        try std.testing.expectEqual(evidence.phase, host.state.view().checkDiagnostic.?.phase);
        try std.testing.expectEqual(evidence.cause, host.state.view().checkDiagnostic.?.cause);
    }
    // A rejected status and an unusable manifest are answered requests: the
    // execution layer did not fail, so there is no evidence to publish.
    const answered = [_]struct { status: u16, body: []const u8, kind: update.CheckError }{
        .{ .status = 503, .body = "{}", .kind = .network },
        .{ .status = 200, .body = "not a manifest", .kind = .invalid_manifest },
    };
    for (answered) |case| {
        var host = try TestHost.init();
        host.check_status = case.status;
        host.body = case.body;
        var coordinator = host.coordinator();
        coordinator.start(false);
        defer coordinator.shutdown();
        try std.testing.expectEqual(Outcome.accepted, coordinator.requestCheck());
        try TestHost.settle(&coordinator);
        try std.testing.expectEqual(case.kind, host.state.view().checkError);
        try std.testing.expect(host.state.view().checkDiagnostic == null);
    }
    // No request at all leaves no evidence either.
    var host = try TestHost.init();
    var coordinator = host.coordinator();
    coordinator.start(false);
    coordinator.shutdown();
    try std.testing.expectEqual(Outcome.unavailable, coordinator.requestCheck());
    try std.testing.expect(host.state.view().checkDiagnostic == null);
}

test "updates timer failure closes the capability instead of starting a parallel scheduling path" {
    var host = try TestHost.init();
    host.timer_fails = true;
    var coordinator = host.coordinator();
    coordinator.start(true);
    defer coordinator.shutdown();
    try std.testing.expectEqual(update.CheckState.unavailable, host.state.view().checkState);
    try std.testing.expectEqual(Outcome.unavailable, coordinator.requestCheck());
    try std.testing.expectEqual(@as(u32, 0), host.requests.load(.acquire));
}

test "updates record a download precheck the server answered but which rules the link out" {
    // Which status means what stays the Product's classification: 404/410 are
    // a link that is gone, a 503 or a redirect we refuse to follow are a
    // network answer, and 200 or a server that will not do HEAD both let the
    // handoff proceed with nothing to record.
    try std.testing.expectEqual(update.HeadResult.invalid_link, Job.ruledOut(update.headResult(404)).?);
    try std.testing.expectEqual(update.HeadResult.invalid_link, Job.ruledOut(update.headResult(410)).?);
    try std.testing.expectEqual(update.HeadResult.network, Job.ruledOut(update.headResult(503)).?);
    try std.testing.expectEqual(update.HeadResult.network, Job.ruledOut(update.headResult(302)).?);
    try std.testing.expectEqual(@as(?update.HeadResult, null), Job.ruledOut(update.headResult(200)));
    try std.testing.expectEqual(@as(?update.HeadResult, null), Job.ruledOut(update.headResult(405)));
    try std.testing.expectEqual(@as(?update.HeadResult, null), Job.ruledOut(update.headResult(501)));

    // A recorded precheck still reaches the Product as the same failure, and
    // still hands nothing to the browser.
    var host = try TestHost.init();
    var coordinator = host.coordinator();
    coordinator.start(false);
    defer coordinator.shutdown();
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestCheck());
    try TestHost.settle(&coordinator);
    host.head_status = 503;
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestDownload("0.2.8"));
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(update.DownloadError.network, host.state.view().downloadError);
    try std.testing.expectEqual(@as(usize, 0), host.opened);
}
