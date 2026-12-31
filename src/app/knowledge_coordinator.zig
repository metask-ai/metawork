//! Knowledge requests of the Renderer. Product decides what may be asked and
//! what an answer says; this runs each request on a thread of its own with one
//! Account lease, and answers on the main thread. A request that came while
//! Account was still confirming or renewing the login waits for that here.
//! What was asked for one account is never answered for another.
const std = @import("std");
const log = @import("metawork_log_contract");
const native_sdk = @import("native_sdk");
const account_contract = @import("metawork_account_contract");
const knowledge = @import("metawork_product_knowledge");

const service = knowledge.service;

/// One of each kind the Renderer waits for, and as many cancelled ones whose
/// thread has not ended yet.
const max_jobs = 8;
const max_bridge_id_bytes = 128;
/// What the SDK's one answer holds, less its envelope.
const max_result_bytes = native_sdk.bridge.max_response_bytes - 1024;
/// One piece of work, from when it is asked for. The Renderer waits a little longer
/// (frontend/src/services/requests/knowledge.ts).
const work_time: std.Io.Duration = .fromSeconds(40);

pub const Host = struct {
    context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    on_main_thread_fn: *const fn (?*anyopaque) bool,
};

/// Whether the user has started using knowledge spaces with an account
/// (src/app/settings.zig).
pub const Consent = struct {
    context: *anyopaque,
    started_fn: *const fn (*anyopaque, account: []const u8) bool,
    /// False when it could not be recorded.
    start_fn: *const fn (*anyopaque, account: []const u8) bool,
};

pub const StartOutcome = enum { started, account_changed, unavailable };

const Reply = struct {
    responder: native_sdk.bridge.AsyncResponder,
    bridge_id: [max_bridge_id_bytes]u8,
    bridge_id_len: usize,
    request_id: u64,

    fn id(self: *const Reply) []const u8 {
        return self.bridge_id[0..self.bridge_id_len];
    }

    fn send(self: *const Reply, answer: []const u8) void {
        self.responder.success(self.id(), answer) catch
            self.responder.fail(self.id(), .handler_failed, "Knowledge spaces are unavailable") catch {};
    }

    fn refuse(self: *const Reply, refusal: knowledge.Refusal) void {
        var buffer: [96]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        knowledge.writeRefusal(&writer, self.request_id, refusal) catch unreachable;
        self.send(writer.buffered());
    }
};

const Job = struct {
    allocator: std.mem.Allocator,
    request: knowledge.Request,
    /// Whose page asked.
    account: []const u8,
    /// When it is over, the wait for Account included.
    deadline: std.Io.Clock.Timestamp,
    /// Null once answered; the thread may still be ending.
    reply: ?Reply,
    host: Host,
    unauthorized: account_contract.UnauthorizedReport,
    cancellation: std.Io.Event = .unset,
    /// Null while the job waits for Account.
    lease: ?account_contract.OwnedAuthorizationLease = null,
    thread: ?std.Thread = null,
    work: service.Work = undefined,
    arena: std.heap.ArenaAllocator,
    worker: service.Worker = undefined,
    result: service.Result = undefined,
    finished: std.atomic.Value(bool) = .init(false),

    fn run(self: *Job) void {
        defer {
            self.finished.store(true, .release);
            self.host.wake_fn(self.host.context) catch {};
        }
        self.result = self.worker.perform(self.work);
        // Why is Account's to find out: it asks Metask itself.
        if (self.worker.tokenRefused()) self.unauthorized.report(self.lease.?.authorization_generation, .other, .knowledge);
    }

    fn refuse(self: *Job, refusal: knowledge.Refusal) void {
        const reply = self.reply orelse return;
        self.reply = null;
        reply.refuse(refusal);
    }

    fn destroy(self: *Job) void {
        std.debug.assert(self.thread == null and self.reply == null);
        if (self.lease) |*lease| lease.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }
};

pub const Coordinator = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    management: knowledge.Management,
    transport: service.Transport,
    credentials: account_contract.CredentialSource,
    authorization: account_contract.AuthorizationQuery,
    unauthorized: account_contract.UnauthorizedReport,
    consent: Consent,
    host: Host,
    jobs: [max_jobs]?*Job = @splat(null),
    stopped: bool = false,

    fn assertMain(self: *const Coordinator) void {
        std.debug.assert(self.host.on_main_thread_fn(self.host.context));
    }

    /// The user starts using knowledge spaces with `account`, the one they
    /// were shown.
    pub fn start(self: *Coordinator, account: []const u8) StartOutcome {
        self.assertMain();
        switch (self.authorization.status()) {
            .available => |value| if (!std.mem.eql(u8, value.account_id, account)) return .account_changed,
            .signed_out => return .account_changed,
            // Nobody can say now that it is the one signed in.
            .checking, .recovering => return .unavailable,
        }
        return if (self.consent.start_fn(self.consent.context, account)) .started else .unavailable;
    }

    /// Reads for `account`, the one whose page asks. Returns true once this
    /// owner has answered or will answer.
    pub fn read(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request_id: u64, account: []const u8, request: knowledge.Request) bool {
        self.assertMain();
        if (self.stopped or bridge_id.len > max_bridge_id_bytes) return false;
        // The Renderer shows one list, one set of figures, one space and one
        // file of it.
        for (&self.jobs) |*slot| if (slot.*) |job| if (std.meta.activeTag(job.request) == std.meta.activeTag(request)) self.abandon(slot, .superseded);
        var reply: Reply = .{ .responder = responder, .bridge_id = undefined, .bridge_id_len = bridge_id.len, .request_id = request_id };
        @memcpy(reply.bridge_id[0..bridge_id.len], bridge_id);
        const slot = for (&self.jobs) |*slot| {
            if (slot.* == null) break slot;
        } else {
            reply.refuse(.unavailable);
            return true;
        };
        slot.* = self.prepare(reply, account, request) catch {
            reply.refuse(.unavailable);
            return true;
        };
        self.advance(slot);
        return true;
    }

    fn prepare(self: *Coordinator, reply: Reply, account: []const u8, request: knowledge.Request) std.mem.Allocator.Error!*Job {
        const job = try self.allocator.create(Job);
        errdefer self.allocator.destroy(job);
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        errdefer arena.deinit();
        const owned = try request.clone(arena.allocator());
        const whose = try arena.allocator().dupe(u8, account);
        job.* = .{
            .allocator = self.allocator,
            .request = owned,
            .account = whose,
            .deadline = .fromNow(self.io, .{ .raw = work_time, .clock = .boot }),
            .reply = reply,
            .host = self.host,
            .unauthorized = self.unauthorized,
            .arena = arena,
        };
        return job;
    }

    /// Account committed `authorization`: what another account asked for ends
    /// at once, and nothing begins inside Account's own step.
    pub fn follow(self: *Coordinator, authorization: account_contract.Authorization) void {
        self.assertMain();
        const current: ?[]const u8 = switch (authorization) {
            .available => |value| value.account_id,
            .signed_out => null,
            // The same login, about to be usable or not.
            .checking, .recovering => return,
        };
        self.management.follow(current);
        for (&self.jobs) |*slot| if (slot.*) |job| {
            const same = if (current) |account| std.mem.eql(u8, account, job.account) else false;
            if (!same) self.abandon(slot, .superseded);
        };
    }

    /// Every wake: what finished is answered, and what waited for Account goes
    /// on.
    pub fn drain(self: *Coordinator) void {
        self.assertMain();
        self.follow(self.authorization.status());
        for (&self.jobs) |*slot| {
            const job = slot.* orelse continue;
            if (job.thread == null) {
                self.advance(slot);
                continue;
            }
            if (!job.finished.load(.acquire)) continue;
            job.thread.?.join();
            job.thread = null;
            slot.* = null;
            self.answer(job, job.result, job.worker.faults[0..job.worker.fault_count]);
        }
    }

    /// The Renderer that asked is gone.
    pub fn cancelReads(self: *Coordinator) void {
        self.assertMain();
        for (&self.jobs) |*slot| self.abandon(slot, .superseded);
    }

    pub fn shutdown(self: *Coordinator) void {
        self.assertMain();
        self.stopped = true;
        self.cancelReads();
        for (&self.jobs) |*slot| if (slot.*) |job| {
            job.thread.?.join();
            job.thread = null;
            job.destroy();
            slot.* = null;
        };
    }

    /// Starts a job that has no thread, or ends it.
    fn advance(self: *Coordinator, slot: *?*Job) void {
        const job = slot.*.?;
        // Whoever asked has stopped waiting too.
        if (job.deadline.durationFromNow(self.io).raw.nanoseconds <= 0) return self.abandon(slot, .unavailable);
        const caller: knowledge.Caller = switch (self.authorization.status()) {
            .checking, .recovering => return,
            .signed_out => .signed_out,
            .available => |value| if (!std.mem.eql(u8, value.account_id, job.account))
                return self.abandon(slot, .superseded)
            else if (self.consent.started_fn(self.consent.context, value.account_id)) .{ .account = value.account_id } else .not_started,
        };
        switch (self.management.admit(caller, job.request)) {
            .refused => |refusal| self.abandon(slot, refusal),
            .work => |work| self.launch(job, work) catch |err| {
                slot.* = null;
                self.answer(job, .{ .failed = error.Unavailable }, &.{.{ .step = .start, .err = err }});
            },
        }
    }

    fn launch(self: *Coordinator, job: *Job, work: service.Work) !void {
        job.lease = try self.credentials.take() orelse return error.CredentialUnavailable;
        job.work = work;
        job.worker = .{
            .allocator = self.allocator,
            .arena = job.arena.allocator(),
            .transport = self.transport,
            .control = .{ .cancellation = &job.cancellation, .deadline = job.deadline },
            .account = job.account,
            .token = job.lease.?.access_token,
        };
        job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
    }

    /// Answers now. A job with a thread keeps its place until the thread ends.
    fn abandon(self: *Coordinator, slot: *?*Job, refusal: knowledge.Refusal) void {
        const job = slot.* orelse return;
        job.refuse(refusal);
        job.cancellation.set(self.io);
        if (job.thread != null) return;
        slot.* = null;
        job.destroy();
    }

    fn answer(self: *Coordinator, job: *Job, result: service.Result, faults: []const service.Fault) void {
        defer job.destroy();
        const reply = job.reply orelse return;
        job.reply = null;
        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();
        self.management.answer(&output.writer, reply.request_id, job.account, result, faults) catch
            return reply.refuse(.unavailable);
        if (output.written().len > max_result_bytes) {
            // The SDK would send nothing at all.
            output.clearRetainingCapacity();
            self.management.answer(&output.writer, reply.request_id, job.account, .{ .failed = error.InvalidResponse }, &.{.{ .step = .answer, .err = error.ResponseTooLarge }}) catch
                return reply.refuse(.unavailable);
        }
        reply.send(output.written());
    }
};

const testing = std.testing;

/// Account, the settings and the Bridge as a test drives them, over the
/// scripted service. A worker's end is one permit of `ended`.
const Harness = struct {
    aggregate: knowledge.Runtime = .init(testing.allocator, null),
    status: account_contract.Authorization = .{ .available = .{ .account_id = "7", .generation = 3 } },
    started: bool = true,
    refused_generation: ?u64 = null,
    /// Account has nothing to lend after all.
    lends_nothing: bool = false,
    script: service.testing.Service = .{ .answers = &.{.{ .path = "/me/knowledge-bases", .body = service.testing.spaces_body }} },
    /// Holds each request until the test lets it go or the job is cancelled.
    gate: ?*std.Io.Event = null,
    entered: std.Io.Event = .unset,
    /// Whether the request let go was told to stop.
    stopped_request: bool = false,
    ended: std.Io.Semaphore = .{},
    answers: std.ArrayList(u8) = .empty,
    coordinator: Coordinator = undefined,

    fn init(self: *Harness) void {
        self.coordinator = .{
            .allocator = testing.allocator,
            .io = testing.io,
            .management = self.aggregate.management(knowledge.testing.credentials),
            .transport = .{ .context = self, .perform_fn = perform },
            .credentials = .{ .context = self, .take_fn = take },
            .authorization = .{ .context = self, .status_fn = authorizationStatus },
            .unauthorized = .{ .context = self, .report_fn = report },
            .consent = .{ .context = self, .started_fn = hasStarted, .start_fn = recordStart },
            .host = .{ .context = self, .wake_fn = wake, .on_main_thread_fn = onMain },
        };
    }

    fn deinit(self: *Harness) void {
        self.coordinator.shutdown();
        self.aggregate.deinit();
        self.answers.deinit(testing.allocator);
    }

    fn from(context: ?*anyopaque) *Harness {
        return @ptrCast(@alignCast(context.?));
    }
    fn authorizationStatus(context: *anyopaque) account_contract.Authorization {
        return from(context).status;
    }
    fn take(context: *anyopaque) std.mem.Allocator.Error!?account_contract.OwnedAuthorizationLease {
        const self = from(context);
        if (self.status != .available or self.lends_nothing) return null;
        return account_contract.OwnedAuthorizationLease.init(testing.allocator, self.status.available.account_id, service.testing.Service.token, self.status.available.generation) catch return error.OutOfMemory;
    }
    fn report(context: *anyopaque, generation: u64, _: account_contract.Unauthorized, _: account_contract.CredentialConsumer) void {
        from(context).refused_generation = generation;
    }
    fn hasStarted(context: *anyopaque, _: []const u8) bool {
        return from(context).started;
    }
    fn recordStart(context: *anyopaque, _: []const u8) bool {
        from(context).started = true;
        return true;
    }
    fn wake(context: ?*anyopaque) anyerror!void {
        from(context).ended.post(testing.io);
    }
    fn onMain(_: ?*anyopaque) bool {
        return true;
    }
    fn perform(context: *anyopaque, request: service.Request, control: service.Control, output: []u8, http_request: *?u64) service.TransportError!service.Response {
        const self = from(context);
        self.entered.set(testing.io);
        if (self.gate) |gate| {
            gate.waitUncancelable(testing.io);
            self.stopped_request = control.cancellation.isSet();
            if (self.stopped_request) return error.Cancelled;
        }
        const inner = self.script.transport();
        return inner.perform_fn(inner.context, request, control, output, http_request);
    }
    fn respond(context: *anyopaque, _: native_sdk.bridge.Source, response: []const u8) anyerror!void {
        const self = from(context);
        try self.answers.appendSlice(testing.allocator, response);
        try self.answers.append(testing.allocator, '\n');
    }

    fn read(self: *Harness, request_id: u64, request: knowledge.Request) !void {
        try testing.expect(self.coordinator.read(.{ .context = self, .source = .{}, .respond_fn = respond }, "call", request_id, "7", request));
    }
    /// One worker has ended; the main thread hears of it.
    fn finishOne(self: *Harness) void {
        self.ended.waitUncancelable(testing.io);
        self.coordinator.drain();
    }
    fn expectAnswer(self: *Harness, text: []const u8) !void {
        defer self.answers.clearRetainingCapacity();
        try testing.expect(std.mem.indexOf(u8, self.answers.items, text) != null);
    }
};

const list: knowledge.Request = .{ .spaces = .{ .fresh = false } };

test "knowledge requests: nothing is sent before the user starts, and starting is for the account they saw" {
    var harness: Harness = .{ .started = false };
    harness.init();
    defer harness.deinit();
    try harness.read(1, list);
    try harness.expectAnswer("not_started");
    try testing.expectEqual(StartOutcome.account_changed, harness.coordinator.start("8"));
    try testing.expect(!harness.started);
    try testing.expectEqual(StartOutcome.started, harness.coordinator.start("7"));
    try testing.expectEqual(0, harness.script.count);
    try harness.read(2, list);
    harness.finishOne();
    try harness.expectAnswer("Research");
}

test "knowledge requests: one that came during a renewal waits for it, and a refused token goes to Account" {
    var harness: Harness = .{ .status = .{ .recovering = 1 }, .script = .{ .answers = &.{.{ .path = "/me/knowledge-bases", .status = 401 }} } };
    harness.init();
    defer harness.deinit();
    try harness.read(1, list);
    harness.coordinator.drain();
    try testing.expectEqual(0, harness.answers.items.len);
    harness.status = .{ .available = .{ .account_id = "7", .generation = 4 } };
    harness.coordinator.drain();
    harness.finishOne();
    try harness.expectAnswer("unavailable");
    try testing.expectEqual(4, harness.refused_generation.?);
}

test "knowledge requests: one that could not begin is answered, and the log says why" {
    var harness: Harness = .{ .lends_nothing = true };
    harness.init();
    defer harness.deinit();
    var records: log.testing.Records = .{};
    harness.aggregate.log_sink = records.sink();
    try harness.read(1, list);
    try harness.expectAnswer("unavailable");
    try records.expect(0, .@"knowledge.request_failed", .@"error", .{ .step = "start", .@"error" = "CredentialUnavailable", .origin = "internal" });
}

test "knowledge requests: what one account asked is never answered for the next" {
    var gate: std.Io.Event = .unset;
    var harness: Harness = .{ .gate = &gate };
    harness.init();
    defer harness.deinit();
    // It must go before the harness ends the worker behind it.
    defer gate.set(testing.io);
    try harness.read(1, list);
    harness.entered.waitUncancelable(testing.io);
    // Account tells of it as it commits, before any wake.
    harness.status = .{ .available = .{ .account_id = "8", .generation = 1 } };
    harness.coordinator.follow(harness.status);
    try harness.expectAnswer("superseded");
    gate.set(testing.io);
    harness.finishOne();
    try testing.expect(harness.stopped_request);
    try testing.expectEqual(0, harness.answers.items.len);
    try testing.expectEqual(null, harness.coordinator.jobs[0]);

    // Nor when it had waited for a login that turned out to be another's.
    harness.gate = null;
    harness.status = .{ .recovering = 1 };
    try harness.read(2, list);
    harness.status = .{ .available = .{ .account_id = "8", .generation = 2 } };
    harness.coordinator.drain();
    try harness.expectAnswer("superseded");
    try testing.expectEqual(0, harness.script.count);
}
