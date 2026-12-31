//! Feedback lifecycle coordinator. On the main thread it checks the report,
//! copies the transcript the Renderer staged and, for an upload while signed
//! in, moves one Account lease into the request; a worker packs the log
//! directory into a report the user sends, frames the report, and uploads it
//! or writes the archive, and the main thread answers the Renderer. Jobs
//! never hold Product state.
const std = @import("std");
const log = @import("metawork_log_contract");
const native_sdk = @import("native_sdk");
const feedback = @import("metawork_product_feedback");
const account_contract = @import("metawork_account_contract");
const control_ports = @import("metawork_product_control_ports");
const http = @import("feedback_http_transport.zig");

pub const timer_id: u64 = 0x4d574642;
const busy_timer_ms = 100;
const max_jobs = 4;
const max_bridge_id_bytes = 128;
/// Transcripts staged at once: the report being prepared and one before it.
const max_staged = 2;

pub const Host = struct {
    context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    start_timer_fn: *const fn (?*anyopaque, u64, u64, bool) anyerror!void,
    cancel_timer_fn: *const fn (?*anyopaque, u64) anyerror!void,
    request_dialog_fn: *const fn (?*anyopaque, u64, u64, control_ports.NativeDialog.Options, *const control_ports.NativeDialog.Completion) anyerror!u64,
    cancel_dialog_fn: *const fn (?*anyopaque, u64) void,
    on_main_thread_fn: *const fn (?*anyopaque) bool,
};

/// How long a report waits for the window process to write out its log.
/// Past it the logs are packed as they are, and the report says the last
/// records may be missing.
pub const log_flush_ms = 1000;

/// The log directory, which every report the user sends carries.
pub const Logs = struct {
    context: ?*anyopaque,
    /// The log directory, absolute.
    directory: []const u8,
    /// This launch's log session, as log lines print it.
    session: []const u8,
    /// Asks the window process to write out what it has recorded by `until`;
    /// false when it did not finish. Called on a report's worker thread. The
    /// execution process's writer writes each record at once, and its file
    /// holds little, so it is not asked.
    flush_fn: *const fn (?*anyopaque, std.Io.Clock.Timestamp) bool,
    /// Records what the Runs still going are doing, before a report takes the
    /// log. Main thread.
    note_runs_fn: *const fn (?*anyopaque) void,
};

/// What `metawork.feedback.describe` tells the Renderer.
pub const Description = struct {
    /// The previous run's crash summary, until a report has taken it.
    crash_bytes: ?usize,
    /// Whether the logs a report carries include detailed diagnostics.
    detail_logs: bool,
    /// Whether this build sends automatic reports at all.
    automatic_reports: bool,
};

/// A transcript the Renderer sends in bounded parts, keyed by its report.
const Staged = struct {
    key: [feedback.Limits.key_max_bytes]u8,
    key_len: usize,
    bytes: std.ArrayList(u8) = .empty,

    fn named(self: *const Staged, key: []const u8) bool {
        return std.mem.eql(u8, self.key[0..self.key_len], key);
    }
};

const State = enum { sent, too_large, rate_limited, rejected, unavailable, saved, cancelled, failed };

const Reason = enum { invalid_request, busy, stopped, encoding, preparation, worker_start, dialog, invalid_path, attachments, archive, write_file, transport };

const Result = struct {
    state: State,
    reason: ?Reason = null,
    origin: ?log.Origin = null,
    http_request: ?u64 = null,
    http_status: ?u16 = null,
    body_bytes: usize = 0,

    fn failure(delivery: feedback.Delivery, reason: Reason, origin: log.Origin) Result {
        return .{ .state = if (delivery == .upload) .unavailable else .failed, .reason = reason, .origin = origin };
    }

    fn record(self: Result, port: ?log.Sink, delivery: feedback.Delivery) void {
        const sink = port orelse return;
        const level: log.Level = switch (self.state) {
            .sent, .saved, .cancelled => .info,
            .rate_limited => .warn,
            .unavailable => if (self.http_status != null) .warn else .@"error",
            .rejected, .too_large, .failed => .@"error",
        };
        switch (delivery) {
            .upload => {
                sink.record(level, .@"feedback.upload_finished", .{
                    .outcome = self.state,
                    .reason = self.reason,
                    .origin = self.origin,
                    .http_request = self.http_request,
                    .http_status = self.http_status,
                    .body_bytes = self.body_bytes,
                });
            },
            .archive => {
                sink.record(level, .@"feedback.archive_finished", .{
                    .outcome = self.state,
                    .reason = self.reason,
                    .origin = self.origin,
                });
            },
        }
    }
};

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
    /// Holds the report's own copies of the request's text.
    arena: std.heap.ArenaAllocator,
    report: feedback.Report,
    /// Framed by the worker once the logs are packed.
    report_json: ?[]u8 = null,
    /// Sent by MetaWork on its own: it carries no logs, and nobody retries it.
    automatic: bool,
    logs: ?Logs = null,
    /// The largest request the service takes, which the logs must fit.
    upload_limit: u64 = feedback.Limits.upload_bytes,
    files: std.ArrayList(OwnedFile) = .empty,
    authorization: ?[]u8 = null,
    principal: ?[]u8 = null,
    path: ?[]u8 = null,
    dialog: ?u64 = null,
    dialog_handle: ?u64 = null,
    cancellation: std.Io.Event = .unset,
    wake_context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    finished: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    result: Result = undefined,
    report_id: feedback.ReportId = .{},

    /// The request's text lives only as long as its Bridge call; the report
    /// keeps its own copies.
    fn ownReport(self: *Job) std.mem.Allocator.Error!void {
        const arena = self.arena.allocator();
        self.report.description = try arena.dupe(u8, self.report.description);
        if (self.report.model) |model| self.report.model = try arena.dupe(u8, model);
        if (self.report.diagnostics) |*diagnostics| {
            inline for (.{ "category", "code", "request_id" }) |field| if (@field(diagnostics, field)) |text| {
                @field(diagnostics, field) = try arena.dupe(u8, text);
            };
        }
    }

    fn spawn(self: *Job) std.Thread.SpawnError!std.Thread {
        return std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Job) void {
        defer {
            self.finished.store(true, .release);
            self.wake_fn(self.wake_context) catch {};
        }
        self.result = self.perform();
    }

    fn perform(self: *Job) Result {
        if (!self.automatic) self.report.logs = self.attachLogs();
        self.report_json = feedback.encodeReport(self.allocator, self.report) catch
            return .failure(self.delivery, .encoding, .internal);
        return switch (self.delivery) {
            .upload => self.upload(),
            .archive => self.save(),
        };
    }

    /// Packs the log directory into `logs.zip` beside the other files. Logs
    /// never keep a report from going: whatever goes wrong, the report says
    /// so and goes without them.
    fn attachLogs(self: *Job) feedback.Logs {
        const logs = self.logs orelse return .{ .omitted = .unavailable };
        const complete = logs.flush_fn(logs.context, .fromNow(self.io, .{ .clock = .awake, .raw = .fromMilliseconds(log_flush_ms) }));
        var other: u64 = 0;
        for (self.files.items) |file| other += file.bytes.len;
        const bytes = self.packLogs(logs.directory, feedback.logRoom(self.upload_limit, other)) catch |err| return .{ .omitted = switch (err) {
            error.Unreadable => .unreadable,
            error.TooLarge => .too_large,
            error.OutOfMemory, error.Stopped => .failed,
        } };
        self.files.append(self.allocator, .{ .name = feedback.logs_name, .bytes = bytes }) catch {
            self.allocator.free(bytes);
            return .{ .omitted = .failed };
        };
        return .{ .attached = .{ .complete = complete } };
    }

    /// Every `.log` file in the directory, the most recently written first.
    fn packLogs(self: *Job, directory: []const u8, room: u64) (error{ Unreadable, TooLarge, Stopped } || std.mem.Allocator.Error)![]u8 {
        var dir = std.Io.Dir.openDirAbsolute(self.io, directory, .{ .iterate = true }) catch return error.Unreadable;
        defer dir.close(self.io);
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const LogFile = struct {
            name: []const u8,
            bytes: u64,
            modified_ns: i96,

            fn newer(_: void, a: @This(), b: @This()) bool {
                return a.modified_ns > b.modified_ns or (a.modified_ns == b.modified_ns and std.mem.order(u8, a.name, b.name) == .lt);
            }
        };
        var listing: std.ArrayList(LogFile) = .empty;
        var iterator = dir.iterate();
        while (iterator.next(self.io) catch return error.Unreadable) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".log")) continue;
            // Retention may remove an archive while this lists them.
            const stat = dir.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch continue;
            try listing.append(arena.allocator(), .{ .name = try arena.allocator().dupe(u8, entry.name), .bytes = stat.size, .modified_ns = stat.mtime.nanoseconds });
        }
        std.mem.sort(LogFile, listing.items, {}, LogFile.newer);
        var zip = try feedback.LogZip.init(self.allocator, room);
        defer zip.deinit();
        for (listing.items) |file| {
            // Closing does not wait for the rest of a large directory.
            if (self.cancellation.isSet()) return error.Stopped;
            const bytes = readPrefix(self.io, dir, file.name, file.bytes, self.allocator) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Gone since it was listed, or not readable: the rest still go.
                else => continue,
            };
            defer self.allocator.free(bytes);
            try zip.add(file.name, bytes);
        }
        return zip.finish();
    }

    fn attachments(self: *Job) ![]feedback.Attachment {
        const result = try self.allocator.alloc(feedback.Attachment, self.files.items.len);
        for (self.files.items, result) |file, *attachment| attachment.* = .{ .name = file.name, .bytes = file.bytes };
        return result;
    }

    fn upload(self: *Job) Result {
        const list = self.attachments() catch return .failure(.upload, .attachments, .internal);
        defer self.allocator.free(list);
        var boundary_bytes: [16]u8 = undefined;
        self.io.random(&boundary_bytes);
        var boundary: [48]u8 = undefined;
        const boundary_text = std.fmt.bufPrint(&boundary, "metawork-{x}", .{&boundary_bytes}) catch unreachable;
        var content_type: [80]u8 = undefined;
        const report_json = self.report_json.?;
        const multipart = list.len != 0;
        const body = if (multipart) feedback.multipart(self.allocator, boundary_text, report_json, list) catch return .failure(.upload, .encoding, .internal) else report_json;
        defer if (multipart) self.allocator.free(body);
        var output: [feedback.Limits.response_bytes]u8 = undefined;
        var http_request: ?u64 = null;
        var request: http.Upload = .{
            .body = body,
            .content_type = if (multipart) std.fmt.bufPrint(&content_type, "multipart/form-data; boundary={s}", .{boundary_text}) catch unreachable else "application/json",
            .key = self.key,
            .authorization = self.authorization,
            .principal = self.principal,
        };
        var attempt = self.transport.perform_fn(self.transport.context, request, &output, &self.cancellation, &http_request);
        // Nobody retries a report MetaWork sends on its own, so a login the
        // service refuses must not cost it: it goes once more without one.
        const refused = if (attempt) |response| response.status == 401 else |_| false;
        if (refused and self.automatic and request.authorization != null and !self.cancellation.isSet()) {
            request.authorization = null;
            request.principal = null;
            attempt = self.transport.perform_fn(self.transport.context, request, &output, &self.cancellation, &http_request);
        }
        const response = attempt catch |err| {
            if (err == error.Cancelled) {
                const stopping = self.cancellation.isSet();
                return .{ .state = .cancelled, .origin = if (stopping) .internal else .user, .reason = if (stopping) .stopped else .transport, .http_request = http_request };
            }
            return .{ .state = .unavailable, .origin = .unknown, .reason = .transport, .http_request = http_request };
        };
        const answer = feedback.classify(self.allocator, response.status, output[0..@min(response.body_len, output.len)]);
        const state: State = switch (answer.outcome) {
            .sent => .sent,
            .too_large => .too_large,
            .rate_limited => .rate_limited,
            .rejected => .rejected,
            .unavailable => .unavailable,
        };
        if (answer.id) |id| self.report_id = id;
        return .{
            .state = state,
            .origin = if (state == .sent) null else .external_service,
            .http_request = http_request,
            .http_status = response.status,
            .body_bytes = response.body_len,
        };
    }

    fn save(self: *Job) Result {
        // Only a successful save dialog starts an archive worker.
        const path = self.path.?;
        const list = self.attachments() catch return .failure(.archive, .attachments, .internal);
        defer self.allocator.free(list);
        const zip = feedback.archive(self.allocator, self.report_json.?, list) catch return .failure(.archive, .archive, .internal);
        defer self.allocator.free(zip);
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = zip }) catch |err|
            return .failure(.archive, .write_file, log.storageFailureOrigin(err));
        return .{ .state = .saved };
    }

    fn destroy(self: *Job) void {
        std.debug.assert(self.thread == null);
        if (self.report_json) |json| self.allocator.free(json);
        for (self.files.items) |file| self.allocator.free(file.bytes);
        self.files.deinit(self.allocator);
        if (self.authorization) |value| {
            std.crypto.secureZero(u8, value);
            self.allocator.free(value);
        }
        if (self.principal) |value| self.allocator.free(value);
        if (self.path) |value| self.allocator.free(value);
        self.arena.deinit();
        self.allocator.free(self.key);
        self.allocator.destroy(self);
    }
};

fn hasDetailLogs(io: std.Io, directory: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, directory, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var iterator = dir.iterate();
    while (iterator.next(io) catch return false) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".detail.log")) return true;
    }
    return false;
}

/// The first `len` bytes of a log file, or fewer when it shrank since it was
/// listed. A file still being written may have grown; what it wrote after
/// the listing is left for a later report.
fn readPrefix(io: std.Io, dir: std.Io.Dir, name: []const u8, len: u64, allocator: std.mem.Allocator) ![]u8 {
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    const buffer = try allocator.alloc(u8, std.math.cast(usize, len) orelse return error.OutOfMemory);
    errdefer allocator.free(buffer);
    const count = try file.readPositionalAll(io, buffer, 0);
    if (count == buffer.len) return buffer;
    const shorter = try allocator.dupe(u8, buffer[0..count]);
    allocator.free(buffer);
    return shorter;
}

/// Whether the user allows automatic reports now (src/app/settings.zig).
/// Asked for every automatic submission, the launch's crash report too.
pub const Consent = struct {
    context: *const anyopaque,
    allowed_fn: *const fn (*const anyopaque) bool,

    fn allowed(self: Consent) bool {
        return self.allowed_fn(self.context);
    }
};

pub const Coordinator = struct {
    log_sink: ?log.Sink = null,
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: http.Transport,
    environment: feedback.Environment,
    credentials: ?account_contract.CredentialSource,
    host: Host,
    consent: Consent,
    /// The log directory; null when this launch has none.
    logs: ?Logs = null,
    /// Only a distribution build sends automatic reports: a development
    /// build stopped from a terminal would report every stop as a crash.
    automatic_reports: bool = true,
    /// The largest request the service takes; smaller in tests.
    upload_limit: u64 = feedback.Limits.upload_bytes,
    /// The previous launch's crash summary, until one report takes it.
    crash: ?[]u8 = null,
    /// Whether that launch ended in a recorded fault rather than ending
    /// without a clean exit and no record.
    crash_fault: bool = false,
    jobs: [max_jobs]?*Job = @splat(null),
    staged: [max_staged]?Staged = @splat(null),
    next_staged: usize = 0,
    dialog_completion: control_ports.NativeDialog.Completion = undefined,
    next_dialog: u64 = 1,
    stopped: bool = false,
    spawn_worker: *const fn (*Job) std.Thread.SpawnError!std.Thread = Job.spawn,

    fn assertMain(self: *const Coordinator) void {
        std.debug.assert(self.host.on_main_thread_fn(self.host.context));
    }

    pub fn setCrash(self: *Coordinator, summary: []const u8, fault: bool) void {
        if (summary.len == 0) return;
        self.crash = self.allocator.dupe(u8, summary[0..@min(summary.len, feedback.Limits.crash_bytes)]) catch null;
        self.crash_fault = fault;
    }

    /// Main thread. It lists the log directory for detailed logs, which
    /// retention bounds to 50 MiB of files, and reads nothing else.
    pub fn describe(self: *const Coordinator) Description {
        return .{
            .crash_bytes = if (self.crash) |summary| summary.len else null,
            .detail_logs = if (self.logs) |logs| hasDetailLogs(self.io, logs.directory) else false,
            .automatic_reports = self.automatic_reports,
        };
    }

    /// Why a part of a transcript was not staged: a key or offset the
    /// Renderer got wrong, a session too large to send, or memory.
    pub const StageError = error{ InvalidFeedbackKey, FeedbackOffsetMismatch, FeedbackTooLarge, OutOfMemory };

    /// Appends one part of a report's transcript at `offset`, which must be
    /// where the staged bytes end; offset 0 starts the transcript over, so a
    /// retry or an export of the same report stages it again whole. A new key
    /// replaces the oldest staging.
    pub fn stage(self: *Coordinator, key: []const u8, offset: u64, text: []const u8) StageError!u64 {
        self.assertMain();
        if (!feedback.validKey(key)) return error.InvalidFeedbackKey;
        const staged = self.staging(key) orelse return error.InvalidFeedbackKey;
        if (offset == 0) staged.bytes.clearRetainingCapacity();
        if (offset != staged.bytes.items.len) return error.FeedbackOffsetMismatch;
        if (text.len > feedback.Limits.transcript_bytes - staged.bytes.items.len) return error.FeedbackTooLarge;
        try staged.bytes.appendSlice(self.allocator, text);
        return staged.bytes.items.len;
    }

    fn staging(self: *Coordinator, key: []const u8) ?*Staged {
        for (&self.staged) |*slot| if (slot.*) |*staged| if (staged.named(key)) return staged;
        const slot = &self.staged[self.next_staged];
        self.next_staged = (self.next_staged + 1) % max_staged;
        if (slot.*) |*old| old.bytes.deinit(self.allocator);
        slot.* = .{ .key = undefined, .key_len = key.len };
        @memcpy(slot.*.?.key[0..key.len], key);
        return &slot.*.?;
    }

    fn stagedTranscript(self: *Coordinator, key: []const u8, len: u64) ?[]const u8 {
        for (&self.staged) |*slot| if (slot.*) |*staged| if (staged.named(key)) {
            const bytes = staged.bytes.items;
            if (bytes.len != len or len == 0 or !std.unicode.utf8ValidateSlice(bytes)) return null;
            return bytes;
        };
        return null;
    }

    /// Returns true once this owner has answered or taken responsibility for the reply.
    pub fn submit(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: feedback.Submission) bool {
        self.assertMain();
        if (bridge_id.len > max_bridge_id_bytes or !feedback.validKey(request.key)) return self.reject(responder, bridge_id, request.delivery);
        var reply: Reply = .{ .responder = responder, .bridge_id = undefined, .bridge_id_len = bridge_id.len, .request_id = request.request_id };
        @memcpy(reply.bridge_id[0..bridge_id.len], bridge_id);
        if (!request.coherent() or (request.automatic and !(self.automatic_reports and self.consent.allowed())))
            return self.reject(responder, bridge_id, request.delivery);
        const transcript = if (request.transcript_bytes) |len| self.stagedTranscript(request.key, len) orelse return self.reject(responder, bridge_id, request.delivery) else null;
        const crash = if (request.crash) self.crash orelse return self.reject(responder, bridge_id, request.delivery) else null;
        const report: feedback.Report = .{
            .kind = request.kind,
            .description = request.description,
            .environment = self.environment,
            .model = request.model,
            .diagnostics = if (crash != null) .{ .source = if (self.crash_fault) .crash else .abnormal_exit } else request.diagnostics,
            .subject = if (request.automatic) .{} else .{
                .log_session = if (self.logs) |logs| logs.session else null,
                .task_id = request.task_id,
                .run_id = request.run_id,
            },
        };
        feedback.validate(report) catch return self.reject(responder, bridge_id, request.delivery);
        const slot = for (&self.jobs) |*slot| {
            if (slot.* == null) break slot;
        } else return self.failNow(reply, request.delivery, .busy);
        if (self.stopped) return self.failNow(reply, request.delivery, .stopped);
        const job = self.prepare(reply, request, report, transcript, crash) catch
            return self.failNow(reply, request.delivery, .preparation);
        // One report carries the summary; it is not offered again.
        if (crash) |summary| {
            self.allocator.free(summary);
            self.crash = null;
        }
        slot.* = job;
        if (job.logs) |logs| logs.note_runs_fn(logs.context);
        switch (request.delivery) {
            .upload => self.start(slot),
            .archive => {
                const operation = self.next_dialog;
                self.next_dialog += 1;
                job.dialog = operation;
                self.dialog_completion = .{ .context = self, .result_fn = dialogResult };
                const handle = self.host.request_dialog_fn(self.host.context, operation, 0, .{ .save = .{ .default_name = "metawork-feedback.zip" } }, &self.dialog_completion) catch |err| {
                    if (slot.* == job and job.dialog == operation)
                        self.finish(slot, .failure(.archive, .dialog, if (err == error.OutOfMemory) .internal else .environment), true);
                    return true;
                };
                if (slot.* == job and job.dialog == operation) job.dialog_handle = handle;
            },
        }
        return true;
    }

    fn reject(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, delivery: feedback.Delivery) bool {
        const result: Result = .{ .state = .rejected, .reason = .invalid_request, .origin = .internal };
        result.record(self.log_sink, delivery);
        responder.fail(bridge_id, .handler_failed, "Feedback was not sent") catch {};
        return true;
    }

    fn failNow(self: *Coordinator, reply: Reply, delivery: feedback.Delivery, reason: Reason) bool {
        const result = Result.failure(delivery, reason, .internal);
        result.record(self.log_sink, delivery);
        reply.send(result.state, null);
        return true;
    }

    fn prepare(self: *Coordinator, reply: Reply, request: feedback.Submission, report: feedback.Report, transcript: ?[]const u8, crash: ?[]const u8) !*Job {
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
            .arena = .init(self.allocator),
            .report = report,
            .automatic = request.automatic,
            .logs = if (request.automatic) null else self.logs,
            .upload_limit = self.upload_limit,
            .wake_context = self.host.context,
            .wake_fn = self.host.wake_fn,
        };
        errdefer job.destroy();
        try job.ownReport();
        if (transcript) |text| try self.attach(job, feedback.transcript_name, text);
        if (crash) |text| try self.attach(job, feedback.crash_name, text);
        // Nobody retries a report MetaWork sends on its own, so it goes
        // without the account when the account cannot be had.
        if (request.delivery == .upload) self.nameAccount(job) catch |err| if (!request.automatic) return err;
        return job;
    }

    /// The signed-in account goes in the request's bearer alone, never in
    /// the report. Without a login the report goes without one.
    fn nameAccount(self: *Coordinator, job: *Job) std.mem.Allocator.Error!void {
        const source = self.credentials orelse return;
        var lease = try source.take() orelse return;
        defer lease.deinit();
        const principal = try self.allocator.dupe(u8, lease.principal_ref);
        errdefer self.allocator.free(principal);
        job.authorization = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{lease.access_token});
        job.principal = principal;
    }

    fn attach(self: *Coordinator, job: *Job, name: []const u8, bytes: []const u8) !void {
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        try job.files.append(self.allocator, .{ .name = name, .bytes = copy });
    }

    fn start(self: *Coordinator, slot: *?*Job) void {
        const job = slot.*.?;
        job.thread = self.spawn_worker(job) catch {
            self.finish(slot, .failure(job.delivery, .worker_start, .internal), true);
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
            job.dialog_handle = null;
            switch (result) {
                .files => |files| {
                    const path = std.mem.sliceTo(files.paths, '\n');
                    if (self.stopped) return self.finish(slot, .failure(.archive, .stopped, .internal), true);
                    if (files.count != 1 or !std.fs.path.isAbsolute(path) or
                        std.mem.indexOfScalar(u8, path, 0) != null or files.paths.len > path.len + 1)
                        return self.finish(slot, .failure(.archive, .invalid_path, .environment), true);
                    job.path = self.allocator.dupe(u8, path) catch return self.finish(slot, .failure(.archive, .preparation, .internal), true);
                    self.start(slot);
                },
                .cancelled => self.finish(slot, .{ .state = .cancelled, .reason = if (self.stopped) .stopped else null, .origin = if (self.stopped) .internal else .user }, true),
                .button, .failed => self.finish(slot, .failure(.archive, .dialog, .environment), true),
            }
            return;
        }
    }

    fn finish(self: *Coordinator, slot: *?*Job, result: Result, answer: bool) void {
        const job = slot.* orelse return;
        slot.* = null;
        defer job.destroy();
        result.record(self.log_sink, job.delivery);
        if (answer) {
            const state = if (job.delivery == .upload and result.state == .cancelled) State.unavailable else result.state;
            job.reply.send(state, if (state == .sent) job.report_id.slice() else null);
        }
    }

    pub fn drain(self: *Coordinator) void {
        self.assertMain();
        for (&self.jobs) |*slot| {
            const job = slot.* orelse continue;
            if (job.thread == null or !job.finished.load(.acquire)) continue;
            job.thread.?.join();
            job.thread = null;
            self.finish(slot, job.result, true);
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
        for (&self.jobs) |*slot| if (slot.*) |job| {
            job.cancellation.set(job.io);
            if (job.dialog_handle) |handle| self.host.cancel_dialog_fn(self.host.context, handle);
        };
        for (&self.jobs) |*slot| if (slot.*) |job| {
            if (job.thread) |thread| thread.join();
            job.thread = null;
            self.finish(slot, if (job.dialog != null) .{ .state = .cancelled, .reason = .stopped, .origin = .internal } else job.result, false);
        };
        if (self.crash) |summary| self.allocator.free(summary);
        self.crash = null;
        for (&self.staged) |*slot| if (slot.*) |*staged| {
            staged.bytes.deinit(self.allocator);
            slot.* = null;
        };
    }
};

const TestHarness = struct {
    automatic_consent: bool = true,
    response: [512]u8 = undefined,
    response_len: usize = 0,
    body: [64 * 1024]u8 = undefined,
    body_len: usize = 0,
    content_type: [128]u8 = undefined,
    content_type_len: usize = 0,
    key: [64]u8 = undefined,
    key_len: usize = 0,
    authorized: bool = false,
    uploads: usize = 0,
    /// The service answers 401 to any bearer, and `upload_status` without one.
    login_refused: bool = false,
    upload_status: u16 = 201,
    upload_error: ?http.Error = null,
    upload_entered: ?*std.Io.Event = null,
    woken: bool = false,
    dialog_error: ?anyerror = null,
    dialog_operation: u64 = 0,
    completion: ?*const control_ports.NativeDialog.Completion = null,
    responses: usize = 0,
    cancel_immediately: bool = false,

    fn responder(self: *TestHarness) native_sdk.bridge.AsyncResponder {
        return .{ .context = self, .source = .{}, .respond_fn = respond };
    }

    fn respond(context: *anyopaque, _: native_sdk.bridge.Source, response: []const u8) anyerror!void {
        const self: *TestHarness = @ptrCast(@alignCast(context));
        @memcpy(self.response[0..response.len], response);
        self.response_len = response.len;
        self.responses += 1;
    }

    fn transport(self: *TestHarness) http.Transport {
        return .{ .context = self, .perform_fn = perform };
    }

    fn perform(context: *anyopaque, upload: http.Upload, output: []u8, cancel: *const std.Io.Event, http_request: *?u64) http.Error!http.Response {
        const self: *TestHarness = @ptrCast(@alignCast(context));
        http_request.* = 71;
        self.uploads += 1;
        const status = if (self.login_refused and upload.authorization != null) 401 else self.upload_status;
        if (self.upload_entered) |entered| {
            entered.set(std.testing.io);
            @constCast(cancel).waitTimeout(std.testing.io, .{ .duration = .{ .clock = .boot, .raw = .fromSeconds(3) } }) catch return error.Timeout;
            self.woken = true;
            return if (status == 401) .{ .status = status } else error.Cancelled;
        }
        if (self.upload_error) |err| return err;
        @memcpy(self.body[0..upload.body.len], upload.body);
        self.body_len = upload.body.len;
        @memcpy(self.content_type[0..upload.content_type.len], upload.content_type);
        self.content_type_len = upload.content_type.len;
        @memcpy(self.key[0..upload.key.len], upload.key);
        self.key_len = upload.key.len;
        self.authorized = upload.authorization != null;
        // The bearer goes over the connections of the account it is of.
        if (upload.authorization) |authorization| {
            std.debug.assert(std.mem.eql(u8, authorization, "Bearer token-1"));
            std.debug.assert(std.mem.eql(u8, upload.principal.?, "principal-1"));
        } else std.debug.assert(upload.principal == null);
        const answer = "{\"id\":\"FB-20261203-TESTTEST\",\"duplicate\":false}";
        @memcpy(output[0..answer.len], answer);
        return .{ .status = status, .body_len = answer.len };
    }

    fn wake(_: ?*anyopaque) anyerror!void {}
    fn timer(_: ?*anyopaque, _: u64, _: u64, _: bool) anyerror!void {}
    fn cancelTimer(_: ?*anyopaque, _: u64) anyerror!void {}
    fn dialog(context: ?*anyopaque, operation: u64, _: u64, _: control_ports.NativeDialog.Options, completion: *const control_ports.NativeDialog.Completion) anyerror!u64 {
        const self: *TestHarness = @ptrCast(@alignCast(context.?));
        if (self.dialog_error) |err| return err;
        self.completion = completion;
        self.dialog_operation = operation;
        return operation + 100;
    }
    fn answerDialog(self: *TestHarness, result: control_ports.NativeDialog.Result) void {
        self.completion.?.result_fn(self.completion.?.context, self.dialog_operation, result);
    }
    fn cancelDialog(context: ?*anyopaque, handle: u64) void {
        const self: *TestHarness = @ptrCast(@alignCast(context.?));
        if (self.cancel_immediately) self.completion.?.result_fn(self.completion.?.context, handle - 100, .cancelled);
    }
    fn mainThread(_: ?*anyopaque) bool {
        return true;
    }
    fn consented(context: *const anyopaque) bool {
        const self: *const TestHarness = @ptrCast(@alignCast(context));
        return self.automatic_consent;
    }

    fn coordinator(self: *TestHarness) Coordinator {
        return .{
            .allocator = std.testing.allocator,
            .io = std.testing.io,
            .transport = self.transport(),
            .environment = .{ .version = "0.3.2", .build = "development", .os = "macos", .os_version = "26.1", .arch = "aarch64", .agentcore_version = "0.20.0", .abi_revision = 31 },
            .credentials = null,
            .host = .{ .context = self, .wake_fn = wake, .start_timer_fn = timer, .cancel_timer_fn = cancelTimer, .request_dialog_fn = dialog, .cancel_dialog_fn = cancelDialog, .on_main_thread_fn = mainThread },
            .consent = .{ .context = self, .allowed_fn = consented },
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

test "feedback upload rejection logs response size and omits private content" {
    var records: log.testing.Records = .{};
    var harness: TestHarness = .{ .upload_status = 429 };
    var coordinator = harness.coordinator();
    coordinator.log_sink = records.sink();
    defer coordinator.shutdown();
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", .{
        .delivery = .upload,
        .request_id = 1,
        .kind = .bug,
        .description = "private-log-sentinel",
        .key = "0f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607",
    }));
    settle(&coordinator);
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"feedback.upload_finished", .warn, .{ .http_request = 71, .http_status = 429, .body_bytes = @as(usize, "{\"id\":\"FB-20261203-TESTTEST\",\"duplicate\":false}".len), .outcome = "rate_limited", .origin = "external_service" });
}

test "feedback uploads a staged transcript as the only session file" {
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    defer coordinator.shutdown();
    const key = "1f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607";
    const first = "{\"role\":\"user\",\"blocks\":[]}\n";
    const second = "{\"role\":\"assistant\",\"blocks\":[]}\n";
    try std.testing.expectEqual(@as(u64, first.len), try coordinator.stage(key, 0, first));
    try std.testing.expectError(error.FeedbackOffsetMismatch, coordinator.stage(key, 1, second));
    try std.testing.expectError(error.InvalidFeedbackKey, coordinator.stage("not a key", 0, second));
    try std.testing.expectEqual(@as(u64, first.len + second.len), try coordinator.stage(key, first.len, second));
    var request: feedback.Submission = .{
        .delivery = .upload,
        .request_id = 8,
        .kind = .bug,
        .description = "edited the wrong file",
        .key = key,
        .transcript_bytes = first.len,
    };
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge-2", request));
    request.key = "9f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607";
    request.transcript_bytes = first.len + second.len;
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge-2", request));
    request.key = key;
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge-2", request));
    settle(&coordinator);
    // The same report staged again for a retry or an export replaces, never
    // appends to, what it staged before.
    try std.testing.expectEqual(@as(u64, first.len), try coordinator.stage(key, 0, first));
    try std.testing.expectEqual(@as(u64, first.len + second.len), try coordinator.stage(key, first.len, second));
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge-2", request));
    settle(&coordinator);
    const body = harness.body[0..harness.body_len];
    try std.testing.expect(std.mem.startsWith(u8, harness.content_type[0..harness.content_type_len], "multipart/form-data; boundary=metawork-"));
    try std.testing.expect(std.mem.indexOf(u8, body, first ++ second) != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, body, "Content-Disposition: form-data;"));
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "\"state\":\"sent\"") != null);
}

test "feedback refuses a crash report when this launch holds no crash record" {
    var harness: TestHarness = .{};
    var records: log.testing.Records = .{};
    var coordinator = harness.coordinator();
    coordinator.log_sink = records.sink();
    defer coordinator.shutdown();
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge-3", .{
        .delivery = .upload,
        .request_id = 9,
        .kind = .@"error",
        .description = "",
        .key = "2f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607",
        .crash = true,
    }));
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"feedback.upload_finished", .@"error", .{ .outcome = "rejected", .reason = "invalid_request", .origin = "internal" });
}

fn submission(delivery: feedback.Delivery) feedback.Submission {
    return .{ .delivery = delivery, .request_id = 7, .kind = .bug, .description = "private-log-sentinel", .key = "0f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607" };
}

test "feedback submit records each direct refusal once for either delivery" {
    const Case = enum { stopped, busy, invalid_report, incoherent, preparation };
    for (std.enums.values(feedback.Delivery)) |delivery| {
        for (std.enums.values(Case)) |case| {
            var harness: TestHarness = .{};
            var records: log.testing.Records = .{};
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            var coordinator = harness.coordinator();
            defer coordinator.shutdown();
            var request = submission(delivery);
            switch (case) {
                .stopped => coordinator.shutdown(),
                .busy => for (0..max_jobs) |_| {
                    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", submission(.archive)));
                },
                .invalid_report => request.description = "",
                // A crash summary goes only in an automatic report.
                .incoherent => request.crash = true,
                .preparation => {
                    failing.fail_index = 0;
                    coordinator.allocator = failing.allocator();
                },
            }
            coordinator.log_sink = records.sink();
            const accepted = coordinator.submit(harness.responder(), "bridge", request);
            coordinator.drain();
            try std.testing.expect(accepted);
            try std.testing.expectEqual(1, harness.responses);
            const refused = case == .invalid_report or case == .incoherent;
            if (refused) try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "handler_failed") != null);
            try std.testing.expectEqual(1, records.count);
            const reason: Reason = if (refused) .invalid_request else std.meta.stringToEnum(Reason, @tagName(case)).?;
            const expected = .{
                .outcome = if (refused) State.rejected else if (delivery == .upload) State.unavailable else State.failed,
                .reason = reason,
                .origin = log.Origin.internal,
            };
            try records.expect(0, if (delivery == .upload) .@"feedback.upload_finished" else .@"feedback.archive_finished", .@"error", expected);
        }
    }
}

test "feedback archives record one result for each dialog, encoding and file outcome" {
    const Case = enum { dialog_request, dialog_failed, button, cancelled, empty_path, relative_path, multiple_paths, copy_path, encoding, attachments, archive, write_file, saved };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "private-log-sentinel.zip" });
    defer std.testing.allocator.free(path);
    const missing = try std.fs.path.join(std.testing.allocator, &.{ directory, "missing", "private-log-sentinel.zip" });
    defer std.testing.allocator.free(missing);
    for (std.enums.values(Case)) |case| {
        var harness: TestHarness = .{ .dialog_error = if (case == .dialog_request) error.UnsupportedService else null };
        var records: log.testing.Records = .{};
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var coordinator = harness.coordinator();
        coordinator.log_sink = records.sink();
        coordinator.allocator = failing.allocator();
        defer coordinator.shutdown();
        var request = submission(.archive);
        const transcript = "private-log-sentinel";
        request.transcript_bytes = try coordinator.stage(request.key, 0, transcript);
        try std.testing.expect(coordinator.submit(harness.responder(), "bridge", request));
        // The worker frames the same report: no logs for a launch without a
        // log directory.
        const framing = framing: {
            var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            const json = try feedback.encodeReport(counter.allocator(), .{ .kind = request.kind, .description = request.description, .environment = coordinator.environment, .logs = .{ .omitted = .unavailable } });
            counter.allocator().free(json);
            break :framing counter.alloc_index;
        };
        if (case != .dialog_request) {
            // The selected path, the report, the attachment list and the ZIP
            // are allocated in order.
            switch (case) {
                .copy_path => failing.fail_index = failing.alloc_index,
                .encoding => failing.fail_index = failing.alloc_index + 1,
                .attachments => failing.fail_index = failing.alloc_index + 1 + framing,
                .archive => failing.fail_index = failing.alloc_index + 2 + framing,
                else => {},
            }
            harness.answerDialog(switch (case) {
                .cancelled => .cancelled,
                .dialog_failed => .failed,
                .button => .{ .button = .primary },
                .empty_path => .{ .files = .{ .count = 1, .paths = "" } },
                .relative_path => .{ .files = .{ .count = 1, .paths = "relative.zip" } },
                .multiple_paths => .{ .files = .{ .count = 2, .paths = path } },
                else => .{ .files = .{ .count = 1, .paths = if (case == .write_file) missing else path } },
            });
            harness.answerDialog(.failed);
            settle(&coordinator);
        }
        coordinator.shutdown();
        try std.testing.expectEqual(1, records.count);
        try std.testing.expectEqual(1, harness.responses);
        const state: State = switch (case) {
            .saved => .saved,
            .cancelled => .cancelled,
            else => .failed,
        };
        const reason: ?Reason = switch (case) {
            .saved, .cancelled => null,
            .dialog_request, .dialog_failed, .button => .dialog,
            .empty_path, .relative_path, .multiple_paths => .invalid_path,
            .copy_path => .preparation,
            .encoding => .encoding,
            .attachments => .attachments,
            .archive => .archive,
            .write_file => .write_file,
        };
        const origin: ?log.Origin = switch (case) {
            .saved => null,
            .cancelled => .user,
            .copy_path, .encoding, .attachments, .archive => .internal,
            else => .environment,
        };
        try records.expect(0, .@"feedback.archive_finished", if (state == .failed) .@"error" else .info, .{ .outcome = state, .reason = reason, .origin = origin });
        if (case == .saved) try tmp.dir.access(std.testing.io, "private-log-sentinel.zip", .{});
    }
}

test "feedback shutdown settles each pending dialog once with or without a synchronous callback" {
    for ([_]bool{ false, true }) |immediate| {
        var records: log.testing.Records = .{};
        var harness: TestHarness = .{ .cancel_immediately = immediate };
        var coordinator = harness.coordinator();
        coordinator.log_sink = records.sink();
        try std.testing.expect(coordinator.submit(harness.responder(), "bridge", submission(.archive)));
        coordinator.shutdown();
        harness.answerDialog(.cancelled);
        coordinator.drain();
        try std.testing.expectEqual(1, records.count);
        try records.expect(0, .@"feedback.archive_finished", .info, .{ .outcome = "cancelled", .origin = "internal", .reason = "stopped" });
    }
}

test "feedback upload records the response or transport outcome once even when shutdown joins the worker" {
    const Case = struct { status: u16 = 201, err: ?http.Error = null, state: State, level: log.Level, origin: ?log.Origin };
    for ([_]Case{
        .{ .state = .sent, .level = .info, .origin = null },
        .{ .status = 503, .state = .unavailable, .level = .warn, .origin = .external_service },
        .{ .status = 400, .state = .rejected, .level = .@"error", .origin = .external_service },
        .{ .err = error.Network, .state = .unavailable, .level = .@"error", .origin = .unknown },
        .{ .err = error.Timeout, .state = .unavailable, .level = .@"error", .origin = .unknown },
        .{ .err = error.Cancelled, .state = .cancelled, .level = .info, .origin = .user },
    }) |case| {
        var records: log.testing.Records = .{};
        var harness: TestHarness = .{ .upload_status = case.status, .upload_error = case.err };
        var coordinator = harness.coordinator();
        coordinator.log_sink = records.sink();
        try std.testing.expect(coordinator.submit(harness.responder(), "bridge", submission(.upload)));
        if (case.state == .cancelled) {
            settle(&coordinator);
            try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "\"state\":\"unavailable\"") != null);
        }
        coordinator.shutdown();
        coordinator.drain();
        try std.testing.expectEqual(1, records.count);
        try records.expect(0, .@"feedback.upload_finished", case.level, .{
            .outcome = case.state,
            .origin = case.origin,
            .reason = @as(?Reason, if (case.err != null) .transport else null),
            .http_status = @as(?u16, if (case.err == null) case.status else null),
            .http_request = 71,
        });
    }
}

test "feedback upload transport failure links to the real HTTP failure" {
    const execution = @import("metawork_http_transport");
    var engine: execution.Engine = undefined;
    engine.init(std.testing.allocator, std.testing.io);
    defer engine.deinit();
    var detail: log.testing.Records = .{ .only = .@"http.request_failed" };
    engine.log_sink = detail.sink();
    // Saturate the regular lane so this request is refused before networking.
    engine.active[0] = execution.Engine.request_limit;
    defer engine.active[0] = 0;
    var adapter: http.Adapter = .{ .http = &engine };
    var records: log.testing.Records = .{};
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    coordinator.transport = adapter.transport();
    coordinator.log_sink = records.sink();
    defer coordinator.shutdown();
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", submission(.upload)));
    settle(&coordinator);
    try std.testing.expectEqual(1, detail.count);
    const diagnostic = try std.json.parseFromSlice(struct { http_request: u64 }, std.testing.allocator, detail.entries[0].fields.json(), .{ .ignore_unknown_fields = true });
    defer diagnostic.deinit();
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"feedback.upload_finished", .@"error", .{ .outcome = "unavailable", .reason = "transport", .origin = "unknown", .http_status = null, .body_bytes = 0, .http_request = diagnostic.value.http_request });
}

test "feedback worker launch failure records one result and releases its slot" {
    const FailingWorker = struct {
        fn spawn(_: *Job) std.Thread.SpawnError!std.Thread {
            return error.SystemResources;
        }
    };
    for (std.enums.values(feedback.Delivery)) |delivery| {
        var records: log.testing.Records = .{};
        var harness: TestHarness = .{};
        var coordinator = harness.coordinator();
        coordinator.log_sink = records.sink();
        coordinator.spawn_worker = FailingWorker.spawn;
        defer coordinator.shutdown();
        try std.testing.expect(coordinator.submit(harness.responder(), "bridge", submission(delivery)));
        if (delivery == .archive) {
            const path = if (@import("builtin").os.tag == .windows) "C:\\feedback.zip" else "/feedback.zip";
            harness.answerDialog(.{ .files = .{ .paths = path, .count = 1 } });
        }
        coordinator.drain();
        try std.testing.expectEqual(1, records.count);
        try std.testing.expectEqual(1, harness.responses);
        try std.testing.expectEqual(null, coordinator.jobs[0]);
        try records.expect(0, if (delivery == .upload) .@"feedback.upload_finished" else .@"feedback.archive_finished", .@"error", .{
            .outcome = if (delivery == .upload) State.unavailable else State.failed,
            .reason = "worker_start",
            .origin = "internal",
        });
    }
}

test "feedback shutdown wakes and joins an in-flight upload" {
    var entered: std.Io.Event = .unset;
    var harness: TestHarness = .{ .upload_entered = &entered };
    var coordinator = harness.coordinator();
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", submission(.upload)));
    try entered.wait(std.testing.io);
    coordinator.shutdown();
    try std.testing.expect(harness.woken);
}

/// A log directory with the window's file, an archive and a secondary
/// launch's file, written in that order from the oldest, and a flush that
/// answers as told.
const LogsFixture = struct {
    tmp: std.testing.TmpDir,
    directory: [:0]u8,
    finished: bool = true,
    /// Hold the flush until its deadline, as a writer that never finishes.
    hold: bool = false,
    calls: usize = 0,
    noted: usize = 0,
    /// What the flush was given to finish by.
    until: ?std.Io.Clock.Timestamp = null,

    const session = "0123456789abcdef0123456789abcdef";
    const current = "{\"event\":\"app.started\"}\n" ** 32;

    fn init() !LogsFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const files = [_][2][]const u8{
            .{ "ui.1765000000000.42.0.log", "{\"event\":\"app.exited\"}\n" },
            .{ "launch.9.log", "{\"event\":\"app.launch_result\"}\n" },
            .{ "ui.log", current },
        };
        const now = std.Io.Timestamp.now(std.testing.io, .real);
        for (files, 0..) |file, age| {
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file[0], .data = file[1] });
            const handle = try tmp.dir.openFile(std.testing.io, file[0], .{ .mode = .read_write });
            defer handle.close(std.testing.io);
            const minutes: i64 = @intCast(files.len - age);
            try handle.setTimestamps(std.testing.io, .{ .modify_timestamp = .{ .new = now.subDuration(.fromSeconds(60 * minutes)) } });
        }
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "notes.txt", .data = "not a log" });
        return .{ .tmp = tmp, .directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator) };
    }

    fn deinit(self: *LogsFixture) void {
        std.testing.allocator.free(self.directory);
        self.tmp.cleanup();
    }

    fn logs(self: *LogsFixture) Logs {
        return .{ .context = self, .directory = self.directory, .session = session, .flush_fn = flush, .note_runs_fn = noteRuns };
    }

    fn noteRuns(context: ?*anyopaque) void {
        const self: *LogsFixture = @ptrCast(@alignCast(context.?));
        self.noted += 1;
    }

    fn flush(context: ?*anyopaque, until: std.Io.Clock.Timestamp) bool {
        const self: *LogsFixture = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        self.until = until;
        if (self.hold) until.wait(std.testing.io) catch {};
        return self.finished;
    }

    /// The flush was asked for after `since` and given `log_flush_ms`.
    fn expectGivenTime(self: *const LogsFixture, since: std.Io.Clock.Timestamp) !void {
        const allowed: std.Io.Clock.Duration = .{ .clock = .awake, .raw = .fromMilliseconds(log_flush_ms) };
        const until = self.until orelse return error.TestUnexpectedResult;
        try std.testing.expect(until.compare(.gte, since.addDuration(allowed)));
        try std.testing.expect(until.compare(.lte, .fromNow(std.testing.io, allowed)));
    }
};

const FakeAccount = struct {
    fn take(_: *anyopaque) std.mem.Allocator.Error!?account_contract.OwnedAuthorizationLease {
        return account_contract.OwnedAuthorizationLease.init(std.testing.allocator, "principal-1", "token-1", 1) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => unreachable,
        };
    }

    fn signedOut(_: *anyopaque) std.mem.Allocator.Error!?account_contract.OwnedAuthorizationLease {
        return null;
    }

    fn failing(_: *anyopaque) std.mem.Allocator.Error!?account_contract.OwnedAuthorizationLease {
        return error.OutOfMemory;
    }
};

fn sentBody(harness: *const TestHarness) []const u8 {
    return harness.body[0..harness.body_len];
}

test "feedback a report the user sends carries this launch's logs, and its export keeps them" {
    var fixture = try LogsFixture.init();
    defer fixture.deinit();
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    coordinator.logs = fixture.logs();
    defer coordinator.shutdown();
    var request = submission(.archive);
    request.task_id = 3;
    request.run_id = 7;
    request.crash = true;
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", request));
    try std.testing.expectEqual(0, fixture.noted);
    request.crash = false;
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", request));
    try std.testing.expectEqual(1, fixture.noted);
    const path = try std.fs.path.join(std.testing.allocator, &.{ fixture.directory, "export.zip" });
    defer std.testing.allocator.free(path);
    const asked: std.Io.Clock.Timestamp = .now(std.testing.io, .awake);
    harness.answerDialog(.{ .files = .{ .count = 1, .paths = path } });
    settle(&coordinator);
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "\"state\":\"saved\"") != null);
    // The report asked the window process to write out its log, for about a second.
    try std.testing.expectEqual(1, fixture.calls);
    try fixture.expectGivenTime(asked);

    const io = std.testing.io;
    try fixture.tmp.dir.createDir(io, "export", .default_dir);
    var exported = try fixture.tmp.dir.openDir(io, "export", .{});
    defer exported.close(io);
    {
        const file = try fixture.tmp.dir.openFile(io, "export.zip", .{});
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(io, &buffer);
        try std.zip.extract(exported, &reader, .{});
    }
    var read_buffer: [4096]u8 = undefined;
    const report = try std.json.parseFromSlice(struct { client: struct { log_session: []const u8, task_id: []const u8, run_id: []const u8, logs: struct { state: []const u8, complete: bool } } }, std.testing.allocator, try exported.readFile(io, "report.json", &read_buffer), .{ .ignore_unknown_fields = true });
    defer report.deinit();
    try std.testing.expectEqualStrings(LogsFixture.session, report.value.client.log_session);
    try std.testing.expectEqualStrings("3", report.value.client.task_id);
    try std.testing.expectEqualStrings("7", report.value.client.run_id);
    try std.testing.expectEqualStrings("attached", report.value.client.logs.state);
    try std.testing.expect(report.value.client.logs.complete);

    try exported.createDir(io, "logs", .default_dir);
    var logs_dir = try exported.openDir(io, "logs", .{});
    defer logs_dir.close(io);
    {
        const file = try exported.openFile(io, "files/logs.zip", .{});
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(io, &buffer);
        try std.zip.extract(logs_dir, &reader, .{});
    }
    try std.testing.expectEqualStrings(LogsFixture.current, try logs_dir.readFile(io, "ui.log", &read_buffer));
    try logs_dir.access(io, "ui.1765000000000.42.0.log", .{});
    try logs_dir.access(io, "launch.9.log", .{});
    try std.testing.expectError(error.FileNotFound, logs_dir.access(io, "notes.txt", .{}));
    // The most recently written first.
    const zipped = try exported.readFileAlloc(io, "files/logs.zip", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(zipped);
    const newest = std.mem.indexOf(u8, zipped, "ui.log").?;
    const middle = std.mem.indexOf(u8, zipped, "launch.9.log").?;
    const oldest = std.mem.indexOf(u8, zipped, "ui.1765000000000.42.0.log").?;
    try std.testing.expect(newest < middle and middle < oldest);
}

test "feedback a log flush that runs out of time still packs the logs and says the last records may be missing" {
    var fixture = try LogsFixture.init();
    defer fixture.deinit();
    fixture.hold = true;
    fixture.finished = false;
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    coordinator.logs = fixture.logs();
    defer coordinator.shutdown();
    const asked: std.Io.Clock.Timestamp = .now(std.testing.io, .awake);
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", submission(.upload)));
    settle(&coordinator);
    // The report goes on once the flush has used up the time it was given.
    try std.testing.expectEqual(1, fixture.calls);
    try fixture.expectGivenTime(asked);
    try std.testing.expect(std.mem.indexOf(u8, sentBody(&harness), "\"logs\":{\"state\":\"attached\",\"complete\":false}") != null);
    try std.testing.expect(std.mem.indexOf(u8, sentBody(&harness), "filename=\"logs.zip\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "\"state\":\"sent\"") != null);
}

test "feedback logs that cannot be read are left out, and the report still goes and says why" {
    var fixture = try LogsFixture.init();
    defer fixture.deinit();
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    var logs = fixture.logs();
    const missing = try std.fs.path.join(std.testing.allocator, &.{ fixture.directory, "missing" });
    defer std.testing.allocator.free(missing);
    logs.directory = missing;
    coordinator.logs = logs;
    defer coordinator.shutdown();
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", submission(.upload)));
    settle(&coordinator);
    try std.testing.expectEqualStrings("application/json", harness.content_type[0..harness.content_type_len]);
    try std.testing.expect(std.mem.indexOf(u8, sentBody(&harness), "\"logs\":{\"state\":\"omitted\",\"reason\":\"unreadable\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "\"state\":\"sent\"") != null);
}

test "feedback a report MetaWork sends on its own names the signed-in account and goes without one, and never carries logs or the launch session" {
    const client = "\"client\":{\"product\":\"metawork\",\"version\":\"0.3.2\",\"build\":\"development\",\"os\":\"macos\",\"os_version\":\"26.1\",\"arch\":\"aarch64\",\"agentcore_version\":\"0.20.0\",\"abi_revision\":31}";
    const Login = enum { signed_in, signed_out, failing, no_account };
    for (std.enums.values(Login)) |login| for ([_]bool{ false, true }) |crash| {
        var fixture = try LogsFixture.init();
        defer fixture.deinit();
        var harness: TestHarness = .{};
        var coordinator = harness.coordinator();
        coordinator.logs = fixture.logs();
        coordinator.credentials = switch (login) {
            .signed_in => .{ .context = &harness, .take_fn = FakeAccount.take },
            .signed_out => .{ .context = &harness, .take_fn = FakeAccount.signedOut },
            .failing => .{ .context = &harness, .take_fn = FakeAccount.failing },
            .no_account => null,
        };
        defer coordinator.shutdown();
        coordinator.setCrash("The previous run did not exit cleanly.\n", false);
        try std.testing.expect(coordinator.submit(harness.responder(), "bridge", .{
            .delivery = .upload,
            .request_id = 2,
            .kind = .@"error",
            .description = "",
            .key = "0f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607",
            .automatic = true,
            .crash = crash,
            .diagnostics = if (crash) null else .{ .source = .run, .category = "server_error" },
        }));
        settle(&coordinator);
        try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "\"state\":\"sent\"") != null);
        try std.testing.expectEqual(login == .signed_in, harness.authorized);
        // The account is in the request alone: the report has no field for it.
        try std.testing.expectEqual(0, fixture.calls);
        try std.testing.expectEqual(0, fixture.noted);
        const body = sentBody(&harness);
        if (crash) {
            try std.testing.expect(std.mem.indexOf(u8, body, "{\"kind\":\"error\",\"description\":\"\"," ++ client ++ ",\"diagnostics\":{\"source\":\"abnormal_exit\"}}\r\n") != null);
            // The report and the crash summary, and no other file.
            try std.testing.expectEqual(2, std.mem.count(u8, body, "Content-Disposition: form-data;"));
            try std.testing.expect(std.mem.indexOf(u8, body, "filename=\"crash.txt\"") != null);
        } else {
            try std.testing.expectEqualStrings("application/json", harness.content_type[0..harness.content_type_len]);
            try std.testing.expectEqualStrings("{\"kind\":\"error\",\"description\":\"\"," ++ client ++ ",\"diagnostics\":{\"source\":\"run\",\"category\":\"server_error\"}}", body);
        }
    };
    // The same account goes with a report the user sends.
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    coordinator.credentials = .{ .context = &harness, .take_fn = FakeAccount.take };
    defer coordinator.shutdown();
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", submission(.upload)));
    settle(&coordinator);
    try std.testing.expect(harness.authorized);
}

test "feedback a report MetaWork sends on its own goes once more without the account when its login is refused, and no other report goes twice" {
    const Case = struct { automatic: bool = true, signed_in: bool = true, refused: bool = false, status: u16 = 201, err: ?http.Error = null, uploads: usize = 1, state: State, answered: ?u16 };
    for ([_]Case{
        .{ .refused = true, .uploads = 2, .state = .sent, .answered = 201 },
        // Whatever becomes of the second, there is no third.
        .{ .refused = true, .status = 401, .uploads = 2, .state = .unavailable, .answered = 401 },
        .{ .refused = true, .status = 503, .uploads = 2, .state = .unavailable, .answered = 503 },
        // The user retries or exports their own.
        .{ .automatic = false, .refused = true, .state = .unavailable, .answered = 401 },
        .{ .signed_in = false, .status = 401, .state = .unavailable, .answered = 401 },
        .{ .status = 400, .state = .rejected, .answered = 400 },
        .{ .status = 403, .state = .unavailable, .answered = 403 },
        .{ .status = 429, .state = .rate_limited, .answered = 429 },
        .{ .status = 503, .state = .unavailable, .answered = 503 },
        .{ .err = error.Network, .state = .unavailable, .answered = null },
        .{ .err = error.Timeout, .state = .unavailable, .answered = null },
    }) |case| {
        var records: log.testing.Records = .{};
        var harness: TestHarness = .{ .login_refused = case.refused, .upload_status = case.status, .upload_error = case.err };
        var coordinator = harness.coordinator();
        coordinator.log_sink = records.sink();
        coordinator.credentials = .{ .context = &harness, .take_fn = if (case.signed_in) FakeAccount.take else FakeAccount.signedOut };
        defer coordinator.shutdown();
        var request = submission(.upload);
        if (case.automatic) {
            request.kind = .@"error";
            request.description = "";
            request.automatic = true;
            request.diagnostics = .{ .source = .run, .category = "authentication" };
        }
        try std.testing.expect(coordinator.submit(harness.responder(), "bridge", request));
        settle(&coordinator);
        try std.testing.expectEqual(case.uploads, harness.uploads);
        if (case.err == null) {
            try std.testing.expectEqual(case.signed_in and case.uploads == 1, harness.authorized);
            // The same report, so that the service takes it once.
            try std.testing.expectEqualStrings(request.key, harness.key[0..harness.key_len]);
        }
        // One answer and one record, of the last request.
        try std.testing.expectEqual(1, harness.responses);
        try std.testing.expectEqual(1, records.count);
        const answer = try std.json.parseFromSlice(struct { result: struct { state: State } }, std.testing.allocator, harness.response[0..harness.response_len], .{ .ignore_unknown_fields = true });
        defer answer.deinit();
        try std.testing.expectEqual(case.state, answer.value.result.state);
        const recorded = try std.json.parseFromSlice(struct { outcome: State, http_status: ?u16 = null }, std.testing.allocator, records.entries[0].fields.json(), .{ .ignore_unknown_fields = true });
        defer recorded.deinit();
        try std.testing.expectEqual(case.state, recorded.value.outcome);
        try std.testing.expectEqual(case.answered, recorded.value.http_status);
    }
}

test "feedback a refused login sends nothing more once MetaWork is closing" {
    var entered: std.Io.Event = .unset;
    var harness: TestHarness = .{ .upload_entered = &entered, .login_refused = true };
    var coordinator = harness.coordinator();
    coordinator.credentials = .{ .context = &harness, .take_fn = FakeAccount.take };
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", .{ .delivery = .upload, .request_id = 4, .kind = .@"error", .description = "", .key = "3f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607", .automatic = true, .diagnostics = .{ .source = .run } }));
    try entered.wait(std.testing.io);
    coordinator.shutdown();
    try std.testing.expect(harness.woken);
    try std.testing.expectEqual(1, harness.uploads);
}

test "feedback the crash summary goes once, as a crash with a fault record and as an abnormal exit without one" {
    for ([_]bool{ true, false }) |fault| {
        var records: log.testing.Records = .{};
        var harness: TestHarness = .{};
        var coordinator = harness.coordinator();
        coordinator.log_sink = records.sink();
        defer coordinator.shutdown();
        coordinator.setCrash("The previous run did not exit cleanly.\n", fault);
        try std.testing.expectEqual(@as(?usize, 39), coordinator.describe().crash_bytes);
        const crash: feedback.Submission = .{ .delivery = .upload, .request_id = 3, .kind = .@"error", .description = "", .key = "2f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607", .automatic = true, .crash = true };
        try std.testing.expect(coordinator.submit(harness.responder(), "bridge", crash));
        settle(&coordinator);
        try std.testing.expect(std.mem.indexOf(u8, sentBody(&harness), if (fault) "\"diagnostics\":{\"source\":\"crash\"}" else "\"diagnostics\":{\"source\":\"abnormal_exit\"}") != null);
        try std.testing.expect(std.mem.indexOf(u8, sentBody(&harness), "filename=\"crash.txt\"") != null);
        // Taken: not offered again, and a second report is refused.
        try std.testing.expectEqual(@as(?usize, null), coordinator.describe().crash_bytes);
        try std.testing.expect(coordinator.submit(harness.responder(), "bridge", crash));
        try std.testing.expectEqual(2, records.count);
        try records.expect(1, .@"feedback.upload_finished", .@"error", .{ .outcome = "rejected", .reason = "invalid_request", .origin = "internal" });
    }
}

test "feedback describes whether the logs a report carries include detailed diagnostics" {
    var fixture = try LogsFixture.init();
    defer fixture.deinit();
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    defer coordinator.shutdown();
    try std.testing.expect(!coordinator.describe().detail_logs);
    coordinator.logs = fixture.logs();
    try std.testing.expect(!coordinator.describe().detail_logs);
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ui.detail.log", .data = "{}\n" });
    try std.testing.expect(coordinator.describe().detail_logs);
}

test "feedback logs that would make the request too large are left out, and the report says why" {
    var fixture = try LogsFixture.init();
    defer fixture.deinit();
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    coordinator.logs = fixture.logs();
    // Room for the report and its framing, and for no more than 64 bytes of logs.
    coordinator.upload_limit = feedback.Limits.upload_reserve + 64;
    defer coordinator.shutdown();
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", submission(.upload)));
    settle(&coordinator);
    try std.testing.expectEqualStrings("application/json", harness.content_type[0..harness.content_type_len]);
    try std.testing.expect(std.mem.indexOf(u8, sentBody(&harness), "\"logs\":{\"state\":\"omitted\",\"reason\":\"too_large\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "\"state\":\"sent\"") != null);
}

test "feedback sends no automatic report the user's settings do not allow, crash or run, and every report the user sends" {
    var records: log.testing.Records = .{};
    var harness: TestHarness = .{ .automatic_consent = false };
    var coordinator = harness.coordinator();
    coordinator.log_sink = records.sink();
    defer coordinator.shutdown();
    coordinator.setCrash("The previous run did not exit cleanly.\n", false);
    try std.testing.expect(coordinator.describe().automatic_reports);
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", .{ .delivery = .upload, .request_id = 3, .kind = .@"error", .description = "", .key = "2f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607", .automatic = true, .crash = true }));
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", .{ .delivery = .upload, .request_id = 4, .kind = .@"error", .description = "", .key = "3f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607", .automatic = true, .diagnostics = .{ .source = .run } }));
    try std.testing.expectEqual(2, records.count);
    try std.testing.expectEqual(0, harness.body_len);
    // The crash summary stays for a report the user sends.
    try std.testing.expect(coordinator.describe().crash_bytes != null);
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", submission(.upload)));
    settle(&coordinator);
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "\"state\":\"sent\"") != null);
}

test "feedback refuses automatic reports once an undecodable settings file was set aside, on this launch and the next" {
    const settings = @import("settings.zig");
    const config_file = @import("config_file");
    const fs_engine = @import("metawork_fs_engine");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A user who had turned automatic reports off, in a damaged file.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = config_file.Config.settings.fileName(), .data = "{\"schema\":1,\"automatic_error_reports\":fal" });
    const directory: config_file.testing.Directory = try .of(tmp.dir);
    var engine: fs_engine.Engine = undefined;
    engine.init(std.testing.io);
    defer engine.deinit();
    const Allows = struct {
        fn allowed(context: *const anyopaque) bool {
            const store: *const settings.Store = @ptrCast(@alignCast(context));
            return store.automaticReportsAllowed();
        }
    };
    for (0..2) |_| {
        var store = settings.openForTest(engine.files(0), directory.path(), null);
        var records: log.testing.Records = .{};
        var harness: TestHarness = .{};
        var coordinator = harness.coordinator();
        coordinator.consent = .{ .context = &store, .allowed_fn = Allows.allowed };
        coordinator.log_sink = records.sink();
        defer coordinator.shutdown();
        coordinator.setCrash("The previous run did not exit cleanly.\n", false);
        try std.testing.expect(coordinator.submit(harness.responder(), "bridge", .{ .delivery = .upload, .request_id = 3, .kind = .@"error", .description = "", .key = "2f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607", .automatic = true, .crash = true }));
        try std.testing.expect(coordinator.submit(harness.responder(), "bridge", .{ .delivery = .upload, .request_id = 4, .kind = .@"error", .description = "", .key = "3f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607", .automatic = true, .diagnostics = .{ .source = .run } }));
        try std.testing.expectEqual(0, harness.body_len);
    }
}

test "feedback a development build sends no automatic reports, and every report the user sends" {
    var records: log.testing.Records = .{};
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    coordinator.log_sink = records.sink();
    coordinator.automatic_reports = false;
    defer coordinator.shutdown();
    coordinator.setCrash("The previous run did not exit cleanly.\n", false);
    try std.testing.expect(!coordinator.describe().automatic_reports);
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", .{ .delivery = .upload, .request_id = 3, .kind = .@"error", .description = "", .key = "2f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607", .automatic = true, .crash = true }));
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", .{ .delivery = .upload, .request_id = 4, .kind = .@"error", .description = "", .key = "3f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607", .automatic = true, .diagnostics = .{ .source = .run } }));
    try std.testing.expectEqual(2, records.count);
    try std.testing.expectEqual(0, harness.body_len);
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", submission(.upload)));
    settle(&coordinator);
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "\"state\":\"sent\"") != null);
}
