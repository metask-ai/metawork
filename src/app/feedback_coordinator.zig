//! Feedback lifecycle coordinator. On the main thread it frames the report,
//! copies the session files Product names and moves one Account lease into
//! the request; a worker reads the checkpoint, uploads or writes the archive,
//! and the main thread answers the Renderer. Jobs never hold Product state.
const std = @import("std");
const native_sdk = @import("native_sdk");
const feedback = @import("metawork_product_feedback");
const product_task = @import("metawork_product_task");
const account_contract = @import("metawork_account_contract");
const control_ports = @import("metawork_product_control_ports");
const http = @import("feedback_http_transport.zig");

pub const timer_id: u64 = 0x4d574642;
const busy_timer_ms = 100;
const max_jobs = 4;
const max_bridge_id_bytes = 128;
const max_checkpoint_bytes = 64 * 1024 * 1024;

pub const Host = struct {
    context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    start_timer_fn: *const fn (?*anyopaque, u64, u64, bool) anyerror!void,
    cancel_timer_fn: *const fn (?*anyopaque, u64) anyerror!void,
    request_dialog_fn: *const fn (?*anyopaque, u64, u64, control_ports.NativeDialog.Options, *const control_ports.NativeDialog.Completion) anyerror!u64,
    cancel_dialog_fn: *const fn (?*anyopaque, u64) void,
    on_main_thread_fn: *const fn (?*anyopaque) bool,
};

/// Product's view of a Task's latest checkpoint, and the store holding it.
pub const Sessions = struct {
    context: *anyopaque,
    checkpoint_fn: *const fn (*anyopaque, std.mem.Allocator, u64) anyerror!?product_task.checkpoint_record.Record,
    store: ?*product_task.checkpoint_store.FileStore,
};

const State = enum { sent, too_large, rate_limited, rejected, unavailable, saved, cancelled, failed };

const Reply = struct {
    responder: native_sdk.bridge.AsyncResponder,
    bridge_id: [max_bridge_id_bytes]u8,
    bridge_id_len: usize,
    request_id: u64,

    fn send(self: *const Reply, state: State, report_id: ?[]const u8) void {
        var buffer: [256]u8 = undefined;
        const json = if (report_id) |id|
            std.fmt.bufPrint(&buffer, "{{\"requestId\":\"{d}\",\"state\":\"{s}\",\"reportId\":\"{s}\"}}", .{ self.request_id, @tagName(state), id })
        else
            std.fmt.bufPrint(&buffer, "{{\"requestId\":\"{d}\",\"state\":\"{s}\",\"reportId\":null}}", .{ self.request_id, @tagName(state) });
        self.responder.success(self.bridge_id[0..self.bridge_id_len], json catch unreachable) catch {};
    }
};

const OwnedFile = struct { name: []const u8, bytes: []u8 };

const Job = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: http.Transport,
    delivery: feedback.Delivery,
    reply: Reply,
    key: []u8,
    report_json: []u8,
    files: std.ArrayList(OwnedFile) = .empty,
    checkpoint: ?product_task.checkpoint_record.Record = null,
    store: ?*product_task.checkpoint_store.FileStore = null,
    authorization: ?[]u8 = null,
    principal: ?[]u8 = null,
    path: ?[]u8 = null,
    dialog: ?u64 = null,
    cancellation: std.atomic.Value(u32) = .init(0),
    wake_context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    finished: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    state: State = .failed,
    report_id: feedback.ReportId = .{},

    fn run(self: *Job) void {
        defer {
            self.finished.store(true, .release);
            self.wake_fn(self.wake_context) catch {};
        }
        self.readCheckpoint() catch {};
        switch (self.delivery) {
            .upload => self.upload(),
            .archive => self.save(),
        }
    }

    fn readCheckpoint(self: *Job) !void {
        const record = self.checkpoint orelse return;
        const store = self.store orelse return;
        if (record.blob.byte_size > max_checkpoint_bytes) return;
        var cancelled: std.atomic.Value(bool) = .init(false);
        var source = try store.openVerified(record.blob, &cancelled);
        defer source.deinit();
        const bytes = try self.allocator.alloc(u8, @intCast(record.blob.byte_size));
        errdefer self.allocator.free(bytes);
        var filled: usize = 0;
        while (filled < bytes.len) switch (source.read(bytes[filled..])) {
            .bytes => |count| {
                if (count == 0) return error.ShortCheckpoint;
                filled += count;
            },
            else => return error.CheckpointUnreadable,
        };
        const identity = try feedback.encodeCheckpointIdentity(self.allocator, .{
            .logical_session_id = record.session.logical_session_id,
            .generation = record.blob.generation,
            .last_run_id = record.session.last_run_id,
            .last_compact_id = record.session.last_compact_id,
            .model = record.session.model,
        });
        errdefer self.allocator.free(identity);
        try self.files.ensureUnusedCapacity(self.allocator, 2);
        self.files.appendAssumeCapacity(.{ .name = feedback.checkpoint_name, .bytes = bytes });
        self.files.appendAssumeCapacity(.{ .name = feedback.checkpoint_identity_name, .bytes = identity });
    }

    fn attachments(self: *Job) ![]feedback.Attachment {
        const result = try self.allocator.alloc(feedback.Attachment, self.files.items.len);
        for (self.files.items, result) |file, *attachment| attachment.* = .{ .name = file.name, .bytes = file.bytes };
        return result;
    }

    fn upload(self: *Job) void {
        self.state = .unavailable;
        const list = self.attachments() catch return;
        defer self.allocator.free(list);
        var boundary_bytes: [16]u8 = undefined;
        self.io.random(&boundary_bytes);
        var boundary: [48]u8 = undefined;
        const boundary_text = std.fmt.bufPrint(&boundary, "metawork-{x}", .{&boundary_bytes}) catch unreachable;
        var content_type: [80]u8 = undefined;
        const multipart = list.len != 0;
        const body = if (multipart) feedback.multipart(self.allocator, boundary_text, self.report_json, list) catch return else self.report_json;
        defer if (multipart) self.allocator.free(body);
        var output: [feedback.Limits.response_bytes]u8 = undefined;
        const response = self.transport.perform_fn(self.transport.context, .{
            .body = body,
            .content_type = if (multipart) std.fmt.bufPrint(&content_type, "multipart/form-data; boundary={s}", .{boundary_text}) catch unreachable else "application/json",
            .key = self.key,
            .authorization = self.authorization,
            .principal = self.principal,
        }, &output, &self.cancellation) catch return;
        const answer = feedback.classify(self.allocator, response.status, output[0..@min(response.body_len, output.len)]);
        self.state = switch (answer.outcome) {
            .sent => .sent,
            .too_large => .too_large,
            .rate_limited => .rate_limited,
            .rejected => .rejected,
            .unavailable => .unavailable,
        };
        if (answer.id) |id| self.report_id = id;
        if (answer.outcome != .sent)
            std.log.scoped(.metawork).warn("feedback upload consumer=feedback status={d} body_bytes={d} outcome={s}", .{ response.status, body.len, @tagName(answer.outcome) });
    }

    fn save(self: *Job) void {
        self.state = .failed;
        const path = self.path orelse return;
        const list = self.attachments() catch return;
        defer self.allocator.free(list);
        const zip = feedback.archive(self.allocator, self.report_json, list) catch return;
        defer self.allocator.free(zip);
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = zip }) catch return;
        self.state = .saved;
    }

    fn destroy(self: *Job) void {
        self.allocator.free(self.report_json);
        self.release();
    }

    /// Everything but the report, which the caller still owns while the job
    /// is being prepared.
    fn release(self: *Job) void {
        std.debug.assert(self.thread == null);
        for (self.files.items) |file| self.allocator.free(file.bytes);
        self.files.deinit(self.allocator);
        if (self.checkpoint) |*record| record.deinit(self.allocator);
        if (self.authorization) |value| {
            std.crypto.secureZero(u8, value);
            self.allocator.free(value);
        }
        if (self.principal) |value| self.allocator.free(value);
        if (self.path) |value| self.allocator.free(value);
        self.allocator.free(self.key);
        self.allocator.destroy(self);
    }
};

pub const Coordinator = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: http.Transport,
    environment: feedback.Environment,
    sessions: Sessions,
    credentials: ?account_contract.CredentialSource,
    host: Host,
    /// The previous launch's crash summary, offered once to this launch.
    crash: ?[]u8 = null,
    jobs: [max_jobs]?*Job = @splat(null),
    dialog_completion: control_ports.NativeDialog.Completion = undefined,
    next_dialog: u64 = 1,
    stopped: bool = false,

    fn assertMain(self: *const Coordinator) void {
        std.debug.assert(self.host.on_main_thread_fn(self.host.context));
    }

    pub fn setCrash(self: *Coordinator, summary: []const u8) void {
        if (summary.len == 0) return;
        self.crash = self.allocator.dupe(u8, summary[0..@min(summary.len, feedback.Limits.crash_bytes)]) catch null;
    }

    pub fn crashSummary(self: *const Coordinator) ?[]const u8 {
        return self.crash;
    }

    pub fn describe(self: *Coordinator, task_id: ?u64) feedback.Description {
        self.assertMain();
        var result: feedback.Description = .{ .crash_bytes = if (self.crash) |summary| summary.len else null };
        const id = task_id orelse return result;
        var record = (self.sessions.checkpoint_fn(self.sessions.context, self.allocator, id) catch null) orelse return result;
        defer record.deinit(self.allocator);
        if (record.blob.byte_size <= max_checkpoint_bytes) result.checkpoint_bytes = record.blob.byte_size;
        return result;
    }

    /// Accepts the request and answers it later through `responder`; false
    /// means the request itself was invalid and nothing was taken.
    pub fn submit(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: feedback.Submission) bool {
        self.assertMain();
        if (bridge_id.len > max_bridge_id_bytes or !feedback.validKey(request.key)) return false;
        var reply: Reply = .{ .responder = responder, .bridge_id = undefined, .bridge_id_len = bridge_id.len, .request_id = request.request_id };
        @memcpy(reply.bridge_id[0..bridge_id.len], bridge_id);
        if (request.transcript) |text| if (request.task_id == null or !std.unicode.utf8ValidateSlice(text)) return false;
        const crash = if (request.crash) self.crash orelse return false else null;
        const slot = for (&self.jobs) |*slot| {
            if (slot.* == null) break slot;
        } else {
            reply.send(if (request.delivery == .upload) .unavailable else .failed, null);
            return true;
        };
        if (self.stopped) {
            reply.send(if (request.delivery == .upload) .unavailable else .failed, null);
            return true;
        }
        const report_json = feedback.encodeReport(self.allocator, .{
            .kind = request.kind,
            .description = request.description,
            .environment = self.environment,
            .model = request.model,
            .diagnostics = if (crash != null) .{ .source = .crash } else request.diagnostics,
        }) catch |err| return err == error.OutOfMemory and self.failNow(reply, request.delivery);
        const job = self.prepare(reply, request, report_json, crash) catch {
            self.allocator.free(report_json);
            return self.failNow(reply, request.delivery);
        };
        slot.* = job;
        switch (request.delivery) {
            .upload => self.start(job),
            .archive => {
                const operation = self.next_dialog;
                self.next_dialog += 1;
                job.dialog = operation;
                self.dialog_completion = .{ .context = self, .result_fn = dialogResult };
                _ = self.host.request_dialog_fn(self.host.context, operation, 0, .{ .save = .{ .default_name = "metawork-feedback.zip" } }, &self.dialog_completion) catch {
                    job.dialog = null;
                    self.finish(slot, .failed);
                };
            },
        }
        return true;
    }

    fn failNow(self: *Coordinator, reply: Reply, delivery: feedback.Delivery) bool {
        _ = self;
        reply.send(if (delivery == .upload) .unavailable else .failed, null);
        return true;
    }

    fn prepare(self: *Coordinator, reply: Reply, request: feedback.Submission, report_json: []u8, crash: ?[]const u8) !*Job {
        const key = try self.allocator.dupe(u8, request.key);
        const job = self.allocator.create(Job) catch |err| {
            self.allocator.free(key);
            return err;
        };
        job.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .transport = self.transport,
            .delivery = request.delivery,
            .reply = reply,
            .key = key,
            .report_json = report_json,
            .wake_context = self.host.context,
            .wake_fn = self.host.wake_fn,
        };
        errdefer job.release();
        if (request.transcript) |text| try self.attach(job, feedback.transcript_name, text);
        if (crash) |text| try self.attach(job, feedback.crash_name, text);
        if (request.task_id) |task_id| if (request.transcript != null) {
            job.checkpoint = self.sessions.checkpoint_fn(self.sessions.context, self.allocator, task_id) catch null;
            job.store = self.sessions.store;
        };
        if (request.delivery == .upload) if (self.credentials) |source| if (try source.take()) |taken| {
            var lease = taken;
            defer lease.deinit();
            job.authorization = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{lease.access_token});
            job.principal = try self.allocator.dupe(u8, lease.principal_ref);
        };
        return job;
    }

    fn attach(self: *Coordinator, job: *Job, name: []const u8, bytes: []const u8) !void {
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        try job.files.append(self.allocator, .{ .name = name, .bytes = copy });
    }

    fn start(self: *Coordinator, job: *Job) void {
        job.thread = std.Thread.spawn(.{}, Job.run, .{job}) catch {
            for (&self.jobs) |*slot| if (slot.* == job) self.finish(slot, if (job.delivery == .upload) .unavailable else .failed);
            return;
        };
        self.reconcileTimer();
    }

    fn dialogResult(context: *anyopaque, operation: u64, result: control_ports.NativeDialog.Result) void {
        const self: *Coordinator = @ptrCast(@alignCast(context));
        for (&self.jobs) |*slot| {
            const job = slot.* orelse continue;
            if (job.dialog != operation) continue;
            job.dialog = null;
            switch (result) {
                .files => |files| {
                    const path = std.mem.sliceTo(files.paths, '\n');
                    if (self.stopped or files.count != 1 or path.len == 0) return self.finish(slot, .failed);
                    job.path = self.allocator.dupe(u8, path) catch return self.finish(slot, .failed);
                    self.start(job);
                },
                .cancelled => self.finish(slot, .cancelled),
                .button, .failed => self.finish(slot, .failed),
            }
            return;
        }
    }

    fn finish(self: *Coordinator, slot: *?*Job, state: State) void {
        const job = slot.* orelse return;
        job.reply.send(state, null);
        job.destroy();
        slot.* = null;
        self.reconcileTimer();
    }

    pub fn drain(self: *Coordinator) void {
        self.assertMain();
        for (&self.jobs) |*slot| {
            const job = slot.* orelse continue;
            if (job.thread == null or !job.finished.load(.acquire)) continue;
            job.thread.?.join();
            job.thread = null;
            job.reply.send(job.state, if (job.state == .sent) job.report_id.slice() else null);
            job.destroy();
            slot.* = null;
        }
        self.reconcileTimer();
    }

    pub fn onTimer(self: *Coordinator) void {
        self.drain();
    }

    fn reconcileTimer(self: *Coordinator) void {
        if (self.stopped) return;
        for (self.jobs) |slot| if (slot) |job| if (job.thread != null) {
            self.host.start_timer_fn(self.host.context, timer_id, busy_timer_ms * std.time.ns_per_ms, false) catch {};
            return;
        };
        self.host.cancel_timer_fn(self.host.context, timer_id) catch {};
    }

    pub fn shutdown(self: *Coordinator) void {
        self.assertMain();
        if (self.stopped) return;
        self.stopped = true;
        self.host.cancel_timer_fn(self.host.context, timer_id) catch {};
        for (self.jobs) |slot| if (slot) |job| {
            job.cancellation.store(1, .release);
            if (job.dialog) |handle| self.host.cancel_dialog_fn(self.host.context, handle);
        };
        for (&self.jobs) |*slot| if (slot.*) |job| {
            if (job.thread) |thread| thread.join();
            job.thread = null;
            job.destroy();
            slot.* = null;
        };
        if (self.crash) |summary| self.allocator.free(summary);
        self.crash = null;
    }
};

const TestHarness = struct {
    response: [512]u8 = undefined,
    response_len: usize = 0,
    body: [4096]u8 = undefined,
    body_len: usize = 0,
    content_type: [128]u8 = undefined,
    content_type_len: usize = 0,
    key: [64]u8 = undefined,
    key_len: usize = 0,
    authorized: bool = false,

    fn responder(self: *TestHarness) native_sdk.bridge.AsyncResponder {
        return .{ .context = self, .source = .{}, .respond_fn = respond };
    }

    fn respond(context: *anyopaque, _: native_sdk.bridge.Source, response: []const u8) anyerror!void {
        const self: *TestHarness = @ptrCast(@alignCast(context));
        @memcpy(self.response[0..response.len], response);
        self.response_len = response.len;
    }

    fn transport(self: *TestHarness) http.Transport {
        return .{ .context = self, .perform_fn = perform };
    }

    fn perform(context: *anyopaque, upload: http.Upload, output: []u8, _: *const std.atomic.Value(u32)) http.Error!http.Response {
        const self: *TestHarness = @ptrCast(@alignCast(context));
        @memcpy(self.body[0..upload.body.len], upload.body);
        self.body_len = upload.body.len;
        @memcpy(self.content_type[0..upload.content_type.len], upload.content_type);
        self.content_type_len = upload.content_type.len;
        @memcpy(self.key[0..upload.key.len], upload.key);
        self.key_len = upload.key.len;
        self.authorized = upload.authorization != null;
        const answer = "{\"id\":\"FB-20261203-TESTTEST\",\"duplicate\":false}";
        @memcpy(output[0..answer.len], answer);
        return .{ .status = 201, .body_len = answer.len };
    }

    fn noCheckpoint(_: *anyopaque, _: std.mem.Allocator, _: u64) anyerror!?product_task.checkpoint_record.Record {
        return null;
    }
    fn wake(_: ?*anyopaque) anyerror!void {}
    fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
    fn cancelTimer(_: ?*anyopaque, _: u64) anyerror!void {}
    fn dialog(_: ?*anyopaque, _: u64, _: u64, _: control_ports.NativeDialog.Options, _: *const control_ports.NativeDialog.Completion) anyerror!u64 {
        return error.UnsupportedService;
    }
    fn cancelDialog(_: ?*anyopaque, _: u64) void {}
    fn mainThread(_: ?*anyopaque) bool {
        return true;
    }

    fn coordinator(self: *TestHarness) Coordinator {
        return .{
            .allocator = std.testing.allocator,
            .io = std.testing.io,
            .transport = self.transport(),
            .environment = .{ .version = "0.3.2", .build = "development", .os = "macos", .os_version = "26.1", .arch = "aarch64", .agentcore_version = "0.18.0", .abi_revision = 30 },
            .sessions = .{ .context = self, .checkpoint_fn = noCheckpoint, .store = null },
            .credentials = null,
            .host = .{ .context = null, .wake_fn = wake, .start_timer_fn = timer, .cancel_timer_fn = cancelTimer, .request_dialog_fn = dialog, .cancel_dialog_fn = cancelDialog, .on_main_thread_fn = mainThread },
        };
    }
};

fn settle(self: *Coordinator) void {
    for (self.jobs) |slot| if (slot) |job| {
        while (!job.finished.load(.acquire)) std.Thread.yield() catch {};
    };
    self.drain();
}

test "feedback upload sends the closed report under the caller's key and answers with the report id" {
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    defer coordinator.shutdown();
    const key = "0f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607";
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge-1", .{
        .delivery = .upload,
        .request_id = 7,
        .kind = .@"error",
        .description = "",
        .model = "glm-5.3",
        .diagnostics = .{ .source = .run, .category = "rate_limited", .http_status = 429 },
        .key = key,
    }));
    settle(&coordinator);
    try std.testing.expectEqualStrings("application/json", harness.content_type[0..harness.content_type_len]);
    try std.testing.expectEqualStrings(key, harness.key[0..harness.key_len]);
    try std.testing.expect(!harness.authorized);
    try std.testing.expect(std.mem.indexOf(u8, harness.body[0..harness.body_len], "\"diagnostics\":{\"source\":\"run\",\"category\":\"rate_limited\",\"http_status\":429}") != null);
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "{\"requestId\":\"7\",\"state\":\"sent\",\"reportId\":\"FB-20261203-TESTTEST\"}") != null);
}

test "feedback with a session uploads multipart and refuses a transcript without its Task" {
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    defer coordinator.shutdown();
    const request: feedback.Submission = .{
        .delivery = .upload,
        .request_id = 8,
        .kind = .bug,
        .description = "edited the wrong file",
        .key = "1f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607",
        .transcript = "{\"role\":\"user\",\"blocks\":[]}\n",
    };
    try std.testing.expect(!coordinator.submit(harness.responder(), "bridge-2", request));
    var with_task = request;
    with_task.task_id = 3;
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge-2", with_task));
    settle(&coordinator);
    try std.testing.expect(std.mem.startsWith(u8, harness.content_type[0..harness.content_type_len], "multipart/form-data; boundary=metawork-"));
    try std.testing.expect(std.mem.indexOf(u8, harness.body[0..harness.body_len], "filename=\"transcript.jsonl\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "\"state\":\"sent\"") != null);
}

test "feedback refuses a crash report when this launch holds no crash record" {
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    defer coordinator.shutdown();
    try std.testing.expect(!coordinator.submit(harness.responder(), "bridge-3", .{
        .delivery = .upload,
        .request_id = 9,
        .kind = .@"error",
        .description = "",
        .key = "2f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607",
        .crash = true,
    }));
}
