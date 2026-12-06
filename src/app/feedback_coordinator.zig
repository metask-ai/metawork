//! Feedback lifecycle coordinator. On the main thread it frames the report,
//! copies the session staged for it and moves one Account lease into the
//! request; a worker uploads or writes the archive, and the main thread
//! answers the Renderer. A session is staged by the Renderer, as the
//! transcript it projects, or here, as the files AgentCore exports of a saved
//! session: a worker has them written and reads them, and the main thread
//! masks the credentials Product knows before anything can leave. A report
//! is reproduced the other way round: a worker downloads its bundle with the
//! service's admin token, unpacks the session files in memory and has
//! AgentCore save them as a new session. Jobs never hold Product state.
const std = @import("std");
const agent = @import("metawork_agent");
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
/// Sessions staged at once: the report being prepared and one before it.
const max_staged = 2;
const max_exports = max_staged;

pub const Host = struct {
    context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    start_timer_fn: *const fn (?*anyopaque, u64, u64, bool) anyerror!void,
    cancel_timer_fn: *const fn (?*anyopaque, u64) anyerror!void,
    request_dialog_fn: *const fn (?*anyopaque, u64, u64, control_ports.NativeDialog.Options, *const control_ports.NativeDialog.Completion) anyerror!u64,
    cancel_dialog_fn: *const fn (?*anyopaque, u64) void,
    on_main_thread_fn: *const fn (?*anyopaque) bool,
};

/// AgentCore's saved sessions. Both calls are made on a worker and block on
/// the execution process.
pub const SessionSource = struct {
    context: ?*anyopaque,
    /// Writes the saved session `id` of the Workspace at `workspace_root`
    /// into the empty directory `dest_dir`, masked for leaving the device.
    export_fn: *const fn (?*anyopaque, workspace_root: []const u8, id: agent.SavedSessionId, dest_dir: []const u8) anyerror!agent.SavedSessionExport,
    /// Saves the reported session whose transcript is at `transcript_path`
    /// as a new session of the Workspace at `workspace_root`.
    import_fn: *const fn (?*anyopaque, workspace_root: []const u8, transcript_path: []const u8, report_id: []const u8) anyerror!agent.SavedSessionImport,
};

/// Masks in place the credentials Product knows, on the main thread. False
/// when it could not, and the bytes must then not leave.
pub const Mask = struct {
    context: ?*anyopaque,
    mask_fn: *const fn (?*anyopaque, []u8) bool,
};

/// The session a report may attach, keyed by its report: the transcript the
/// Renderer sends in bounded parts, or the files of an AgentCore export.
const Staged = struct {
    key: [feedback.Limits.key_max_bytes]u8,
    key_len: usize,
    bytes: std.ArrayList(u8) = .empty,
    files: std.ArrayList(OwnedFile) = .empty,
    session_id: ?agent.SavedSessionId = null,

    fn named(self: *const Staged, key: []const u8) bool {
        return std.mem.eql(u8, self.key[0..self.key_len], key);
    }

    fn clearFiles(self: *Staged, allocator: std.mem.Allocator) void {
        for (self.files.items) |file| allocator.free(file.bytes);
        self.files.clearRetainingCapacity();
        self.session_id = null;
    }

    fn deinit(self: *Staged, allocator: std.mem.Allocator) void {
        self.clearFiles(allocator);
        self.files.deinit(allocator);
        self.bytes.deinit(allocator);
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

    fn sendSession(self: *const Reply, state: SessionState, files: []const OwnedFile) void {
        var buffer: [512]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        writer.print("{{\"requestId\":\"{d}\",\"state\":\"{s}\",\"files\":[", .{ self.request_id, @tagName(state) }) catch unreachable;
        for (files, 0..) |file, index|
            writer.print("{s}{{\"name\":\"{s}\",\"bytes\":\"{d}\",\"maskedLines\":\"{d}\"}}", .{ if (index == 0) "" else ",", file.name, file.bytes.len, file.masked_lines }) catch unreachable;
        writer.writeAll("]}") catch unreachable;
        self.responder.success(self.bridge_id[0..self.bridge_id_len], writer.buffered()) catch {};
    }

    /// The answer of a reproduction that saved no session.
    fn sendUnreproduced(self: *const Reply, state: ReproductionState) void {
        var buffer: [256]u8 = undefined;
        const json = std.fmt.bufPrint(&buffer, "{{\"requestId\":\"{d}\",\"state\":\"{s}\",\"sessionId\":null,\"messageCount\":null,\"report\":null}}", .{ self.request_id, @tagName(state) }) catch unreachable;
        self.responder.success(self.bridge_id[0..self.bridge_id_len], json) catch {};
    }
};

const OwnedFile = struct {
    name: []const u8,
    bytes: []u8,
    /// Lines in which AgentCore masked a secret, for an exported file.
    masked_lines: u64 = 0,
};

/// What became of a saved session's export. `none` is a Task that has no
/// saved session, whose transcript the Renderer projects instead; `missing`
/// is a saved session AgentCore holds nothing of yet.
pub const SessionState = enum { ready, none, missing, too_large, unavailable };

pub const SessionRequest = struct {
    request_id: u64,
    key: []const u8,
    session: ?struct {
        workspace_root: []const u8,
        id: agent.SavedSessionId,
    },
};

/// The start of one staged file, borrowed until the staging changes.
pub const Preview = struct {
    text: []const u8,
    truncated: bool,
};

/// One export: AgentCore writes the session into a directory of its own,
/// the worker reads the files into memory, and the directory is removed
/// whatever happened.
const Export = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    source: SessionSource,
    reply: Reply,
    key: []u8,
    workspace_root: []u8,
    session_id: agent.SavedSessionId,
    directory: []u8,
    files: std.ArrayList(OwnedFile) = .empty,
    wake_context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    finished: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    state: SessionState = .unavailable,

    fn spawn(self: *Export) std.Thread.SpawnError!std.Thread {
        return std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Export) void {
        defer {
            self.finished.store(true, .release);
            self.wake_fn(self.wake_context) catch {};
        }
        self.state = self.collect();
    }

    fn collect(self: *Export) SessionState {
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(self.io, self.directory) catch return .unavailable;
        defer cwd.deleteTree(self.io, self.directory) catch {};
        const exported = self.source.export_fn(self.source.context, self.workspace_root, self.session_id, self.directory) catch |err| return switch (err) {
            error.SavedSessionNotFound => .missing,
            else => .unavailable,
        };
        var directory = cwd.openDir(self.io, self.directory, .{}) catch return .unavailable;
        defer directory.close(self.io);
        var total: usize = 0;
        for (std.enums.values(agent.SavedSessionExport.Kind)) |kind| {
            const reported = exported.file(kind) orelse continue;
            const room = feedback.Limits.transcript_bytes - total;
            if (reported.bytes > room) return .too_large;
            const bytes = directory.readFileAlloc(self.io, kind.name(), self.allocator, .limited(room + 1)) catch |err| return switch (err) {
                error.StreamTooLong => .too_large,
                else => .unavailable,
            };
            self.files.append(self.allocator, .{ .name = kind.name(), .bytes = bytes, .masked_lines = reported.masked_lines }) catch {
                self.allocator.free(bytes);
                return .unavailable;
            };
            if (!std.unicode.utf8ValidateSlice(bytes)) return .unavailable;
            total += bytes.len;
        }
        return if (total == 0) .unavailable else .ready;
    }

    fn destroy(self: *Export) void {
        std.debug.assert(self.thread == null);
        for (self.files.items) |file| self.allocator.free(file.bytes);
        self.files.deinit(self.allocator);
        self.allocator.free(self.directory);
        self.allocator.free(self.workspace_root);
        self.allocator.free(self.key);
        self.allocator.destroy(self);
    }
};

/// What became of reproducing a report. `no_token` is a launch that was
/// given no admin token; `no_session` is a report that attached none;
/// `invalid` is a bundle or a session that is not one, which the same report
/// will be again.
pub const ReproductionState = enum { imported, no_token, workspace_unavailable, token_refused, not_found, no_session, invalid, too_large, unavailable };

pub const ReproductionRequest = struct {
    request_id: u64,
    report_id: []const u8,
    /// The service's admin token, borrowed for the call; null when this
    /// launch has none.
    token: ?[]const u8,
    /// Where the session is saved; null when the Workspace asked for is not
    /// one a session can be saved in now.
    workspace_root: ?[]const u8,
};

/// The bundle as it arrives, held in memory up to the size a bundle may have.
const BundleSink = struct {
    interface: std.Io.Writer,
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    oversized: bool = false,

    fn consume(self: *BundleSink, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len > feedback.Limits.bundle_bytes - self.bytes.items.len) {
            self.oversized = true;
            return error.WriteFailed;
        }
        self.bytes.appendSlice(self.allocator, bytes) catch return error.WriteFailed;
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *BundleSink = @alignCast(@fieldParentPtr("interface", writer));
        try self.consume(writer.buffered());
        writer.end = 0;
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.consume(bytes);
            total += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try self.consume(last);
            total += last.len;
        }
        return total;
    }
};

/// One reproduction: the bundle is downloaded and unpacked in memory, its
/// session files are written under fixed names into a directory of this
/// job's own, AgentCore saves them as a new session, and the directory is
/// removed whatever happened.
const Reproduction = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: http.Transport,
    source: SessionSource,
    reply: Reply,
    report_id: []u8,
    authorization: []u8,
    workspace_root: []u8,
    directory: []u8,
    cancellation: std.atomic.Value(u32) = .init(0),
    wake_context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    finished: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    state: ReproductionState = .unavailable,
    imported: ?agent.SavedSessionImport = null,
    origin: ?feedback.Origin = null,

    fn spawn(self: *Reproduction) std.Thread.SpawnError!std.Thread {
        return std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Reproduction) void {
        defer {
            self.finished.store(true, .release);
            self.wake_fn(self.wake_context) catch {};
        }
        self.state = self.reproduce();
    }

    fn reproduce(self: *Reproduction) ReproductionState {
        var buffer: [16 * 1024]u8 = undefined;
        var sink: BundleSink = .{ .interface = .{ .vtable = &.{ .drain = BundleSink.drain }, .buffer = &buffer }, .allocator = self.allocator };
        defer sink.bytes.deinit(self.allocator);
        const status = self.transport.download_fn(self.transport.context, .{ .report_id = self.report_id, .authorization = self.authorization }, &sink.interface, &self.cancellation) catch
            return if (sink.oversized) .too_large else .unavailable;
        switch (status) {
            200 => {},
            401, 403 => return .token_refused,
            404 => return .not_found,
            else => return .unavailable,
        }
        sink.interface.flush() catch return if (sink.oversized) .too_large else .unavailable;

        var bundle = feedback.readBundle(self.allocator, sink.bytes.items) catch |err| return switch (err) {
            error.InvalidBundle => .invalid,
            error.BundleTooLarge => .too_large,
            error.OutOfMemory => .unavailable,
        };
        defer bundle.deinit(self.allocator);
        self.origin = feedback.readOrigin(self.allocator, bundle.report_json, self.report_id) catch |err| return switch (err) {
            error.InvalidBundle => .invalid,
            error.OutOfMemory => .unavailable,
        };
        const transcript = bundle.transcript orelse return .no_session;

        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(self.io, self.directory) catch return .unavailable;
        defer cwd.deleteTree(self.io, self.directory) catch {};
        var directory = cwd.openDir(self.io, self.directory, .{}) catch return .unavailable;
        defer directory.close(self.io);
        directory.writeFile(self.io, .{ .sub_path = feedback.transcript_name, .data = transcript }) catch return .unavailable;
        if (bundle.meta) |meta| directory.writeFile(self.io, .{ .sub_path = feedback.meta_name, .data = meta }) catch return .unavailable;
        const path = std.fs.path.join(self.allocator, &.{ self.directory, feedback.transcript_name }) catch return .unavailable;
        defer self.allocator.free(path);
        self.imported = self.source.import_fn(self.source.context, self.workspace_root, path, self.report_id) catch |err| return switch (err) {
            error.SavedSessionSourceRejected => .invalid,
            else => .unavailable,
        };
        return .imported;
    }

    /// Answers with the session AgentCore saved and what the report says of
    /// where it came from; anything but `imported` carries neither.
    fn answer(self: *const Reproduction) void {
        if (self.state != .imported) return self.reply.sendUnreproduced(self.state);
        var output: std.Io.Writer.Allocating = .init(self.allocator);
        defer output.deinit();
        self.write(&output.writer) catch return self.reply.sendUnreproduced(.unavailable);
        self.reply.responder.success(self.reply.bridge_id[0..self.reply.bridge_id_len], output.written()) catch {};
    }

    fn write(self: *const Reproduction, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const imported = self.imported.?;
        try writer.print("{{\"requestId\":\"{d}\",\"state\":\"imported\",\"sessionId\":\"{s}\",\"messageCount\":\"{d}\",\"report\":", .{ self.reply.request_id, imported.session_id.slice(), imported.message_count });
        try self.origin.?.writeJson(writer);
        try writer.writeByte('}');
    }

    fn destroy(self: *Reproduction) void {
        std.debug.assert(self.thread == null);
        if (self.origin) |*origin| origin.deinit();
        std.crypto.secureZero(u8, self.authorization);
        self.allocator.free(self.authorization);
        self.allocator.free(self.directory);
        self.allocator.free(self.workspace_root);
        self.allocator.free(self.report_id);
        self.allocator.destroy(self);
    }
};

const Job = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: http.Transport,
    delivery: feedback.Delivery,
    reply: Reply,
    key: []u8,
    report_json: []u8,
    files: std.ArrayList(OwnedFile) = .empty,
    authorization: ?[]u8 = null,
    principal: ?[]u8 = null,
    path: ?[]u8 = null,
    dialog: ?u64 = null,
    dialog_handle: ?u64 = null,
    cancellation: std.atomic.Value(u32) = .init(0),
    wake_context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    finished: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    result: Result = undefined,
    report_id: feedback.ReportId = .{},

    fn spawn(self: *Job) std.Thread.SpawnError!std.Thread {
        return std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Job) void {
        defer {
            self.finished.store(true, .release);
            self.wake_fn(self.wake_context) catch {};
        }
        self.result = switch (self.delivery) {
            .upload => self.upload(),
            .archive => self.save(),
        };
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
        const multipart = list.len != 0;
        const body = if (multipart) feedback.multipart(self.allocator, boundary_text, self.report_json, list) catch return .failure(.upload, .encoding, .internal) else self.report_json;
        defer if (multipart) self.allocator.free(body);
        var output: [feedback.Limits.response_bytes]u8 = undefined;
        var http_request: ?u64 = null;
        const response = self.transport.perform_fn(self.transport.context, .{
            .body = body,
            .content_type = if (multipart) std.fmt.bufPrint(&content_type, "multipart/form-data; boundary={s}", .{boundary_text}) catch unreachable else "application/json",
            .key = self.key,
            .authorization = self.authorization,
            .principal = self.principal,
        }, &output, &self.cancellation, &http_request) catch |err| {
            if (err == error.Cancelled) {
                const stopping = self.cancellation.load(.acquire) != 0;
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
        const zip = feedback.archive(self.allocator, self.report_json, list) catch return .failure(.archive, .archive, .internal);
        defer self.allocator.free(zip);
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = zip }) catch |err|
            return .failure(.archive, .write_file, log.storageFailureOrigin(err));
        return .{ .state = .saved };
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
    log_sink: ?log.Sink = null,
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: http.Transport,
    environment: feedback.Environment,
    credentials: ?account_contract.CredentialSource,
    host: Host,
    /// The previous launch's crash summary, offered once to this launch.
    crash: ?[]u8 = null,
    /// AgentCore's saved sessions; without it no session is exported.
    sessions: ?SessionSource = null,
    mask: ?Mask = null,
    /// The absolute directory session files are written under on their way
    /// out or in, each job in a directory of its own that it removes.
    session_root: []const u8 = "",
    jobs: [max_jobs]?*Job = @splat(null),
    exports: [max_exports]?*Export = @splat(null),
    /// One report is reproduced at a time.
    reproduction: ?*Reproduction = null,
    staged: [max_staged]?Staged = @splat(null),
    next_staged: usize = 0,
    dialog_completion: control_ports.NativeDialog.Completion = undefined,
    next_dialog: u64 = 1,
    stopped: bool = false,
    spawn_worker: *const fn (*Job) std.Thread.SpawnError!std.Thread = Job.spawn,
    spawn_export: *const fn (*Export) std.Thread.SpawnError!std.Thread = Export.spawn,
    spawn_reproduction: *const fn (*Reproduction) std.Thread.SpawnError!std.Thread = Reproduction.spawn,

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

    /// Appends one part of a report's transcript at `offset`, which must be
    /// where the staged bytes end; offset 0 starts the transcript over, so a
    /// retry or an export of the same report stages it again whole. A new key
    /// replaces the oldest staging. Null when the part does not continue it
    /// or the session is too large.
    pub fn stage(self: *Coordinator, key: []const u8, offset: u64, text: []const u8) ?u64 {
        self.assertMain();
        if (!feedback.validKey(key)) return null;
        const staged = self.staging(key) orelse return null;
        if (offset == 0) staged.bytes.clearRetainingCapacity();
        if (offset != staged.bytes.items.len or text.len > feedback.Limits.transcript_bytes - staged.bytes.items.len) return null;
        staged.bytes.appendSlice(self.allocator, text) catch return null;
        return staged.bytes.items.len;
    }

    fn staging(self: *Coordinator, key: []const u8) ?*Staged {
        for (&self.staged) |*slot| if (slot.*) |*staged| if (staged.named(key)) return staged;
        const slot = &self.staged[self.next_staged];
        self.next_staged = (self.next_staged + 1) % max_staged;
        if (slot.*) |*old| old.deinit(self.allocator);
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

    fn stagedSession(self: *Coordinator, key: []const u8) ?*const Staged {
        for (&self.staged) |*slot| if (slot.*) |*staged| if (staged.named(key)) {
            return if (staged.files.items.len == 0) null else staged;
        };
        return null;
    }

    /// Removes the session files an earlier launch left of a job it did not
    /// finish.
    pub fn discardLeftoverSessions(self: *Coordinator) void {
        if (self.session_root.len != 0) std.Io.Dir.cwd().deleteTree(self.io, self.session_root) catch {};
    }

    /// A directory of its own for one job, under the session root.
    fn sessionDirectory(self: *Coordinator) ![]u8 {
        var name_bytes: [8]u8 = undefined;
        self.io.random(&name_bytes);
        var name: [16]u8 = undefined;
        return std.fs.path.join(self.allocator, &.{ self.session_root, std.fmt.bufPrint(&name, "{x}", .{&name_bytes}) catch unreachable });
    }

    /// Downloads a report's bundle and has AgentCore save the session it
    /// carries as a new session of the Workspace at `workspace_root`. False
    /// means the request was not taken.
    pub fn reproduce(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: ReproductionRequest) bool {
        self.assertMain();
        if (bridge_id.len > max_bridge_id_bytes or !feedback.validReportId(request.report_id)) return false;
        var reply: Reply = .{ .responder = responder, .bridge_id = undefined, .bridge_id_len = bridge_id.len, .request_id = request.request_id };
        @memcpy(reply.bridge_id[0..bridge_id.len], bridge_id);
        const token = request.token orelse "";
        const workspace_root = request.workspace_root orelse "";
        if (token.len == 0 or !std.fs.path.isAbsolute(workspace_root)) {
            reply.sendUnreproduced(if (token.len == 0) .no_token else .workspace_unavailable);
            return true;
        }
        const source = self.sessions orelse {
            reply.sendUnreproduced(.unavailable);
            return true;
        };
        if (self.stopped or self.session_root.len == 0 or self.reproduction != null) {
            reply.sendUnreproduced(.unavailable);
            return true;
        }
        const work = self.prepareReproduction(reply, source, request.report_id, token, workspace_root) catch {
            reply.sendUnreproduced(.unavailable);
            return true;
        };
        work.thread = self.spawn_reproduction(work) catch {
            work.destroy();
            reply.sendUnreproduced(.unavailable);
            return true;
        };
        self.reproduction = work;
        self.reconcileTimer();
        return true;
    }

    fn prepareReproduction(self: *Coordinator, reply: Reply, source: SessionSource, id: []const u8, token: []const u8, root: []const u8) !*Reproduction {
        const directory = try self.sessionDirectory();
        errdefer self.allocator.free(directory);
        const workspace_root = try self.allocator.dupe(u8, root);
        errdefer self.allocator.free(workspace_root);
        const report_id = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(report_id);
        const authorization = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{token});
        errdefer {
            std.crypto.secureZero(u8, authorization);
            self.allocator.free(authorization);
        }
        const work = try self.allocator.create(Reproduction);
        work.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .transport = self.transport,
            .source = source,
            .reply = reply,
            .report_id = report_id,
            .authorization = authorization,
            .workspace_root = workspace_root,
            .directory = directory,
            .wake_context = self.host.context,
            .wake_fn = self.host.wake_fn,
        };
        return work;
    }

    fn finishReproduction(self: *Coordinator, answer: bool) void {
        const work = self.reproduction orelse return;
        self.reproduction = null;
        defer work.destroy();
        if (answer) work.answer();
    }

    /// Stages AgentCore's export of a saved session under the report's key
    /// and answers with its files. False means the request was not taken.
    pub fn exportSession(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: SessionRequest) bool {
        self.assertMain();
        if (bridge_id.len > max_bridge_id_bytes or !feedback.validKey(request.key)) return false;
        var reply: Reply = .{ .responder = responder, .bridge_id = undefined, .bridge_id_len = bridge_id.len, .request_id = request.request_id };
        @memcpy(reply.bridge_id[0..bridge_id.len], bridge_id);
        const session = request.session orelse {
            reply.sendSession(.none, &.{});
            return true;
        };
        const source = self.sessions orelse return self.sessionUnavailable(reply);
        if (self.stopped or self.session_root.len == 0) return self.sessionUnavailable(reply);
        const slot = for (&self.exports) |*slot| {
            if (slot.* == null) break slot;
        } else return self.sessionUnavailable(reply);
        const work = self.prepareExport(reply, source, request.key, session.workspace_root, session.id) catch return self.sessionUnavailable(reply);
        work.thread = self.spawn_export(work) catch {
            work.destroy();
            return self.sessionUnavailable(reply);
        };
        slot.* = work;
        self.reconcileTimer();
        return true;
    }

    fn sessionUnavailable(_: *Coordinator, reply: Reply) bool {
        reply.sendSession(.unavailable, &.{});
        return true;
    }

    fn prepareExport(self: *Coordinator, reply: Reply, source: SessionSource, key: []const u8, workspace_root: []const u8, id: agent.SavedSessionId) !*Export {
        const directory = try self.sessionDirectory();
        errdefer self.allocator.free(directory);
        const owned_root = try self.allocator.dupe(u8, workspace_root);
        errdefer self.allocator.free(owned_root);
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        const work = try self.allocator.create(Export);
        work.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .source = source,
            .reply = reply,
            .key = owned_key,
            .workspace_root = owned_root,
            .session_id = id,
            .directory = directory,
            .wake_context = self.host.context,
            .wake_fn = self.host.wake_fn,
        };
        return work;
    }

    /// Moves a finished export into its report's staging, once every
    /// credential Product knows is masked in it.
    fn finishExport(self: *Coordinator, slot: *?*Export, answer: bool) void {
        const work = slot.* orelse return;
        slot.* = null;
        defer work.destroy();
        if (!answer) return;
        var state = work.state;
        if (state == .ready) state = self.stageExport(work);
        if (state != .ready) return work.reply.sendSession(state, &.{});
        work.reply.sendSession(.ready, self.stagedSession(work.key).?.files.items);
    }

    fn stageExport(self: *Coordinator, work: *Export) SessionState {
        const mask = self.mask orelse return .unavailable;
        for (work.files.items) |file| if (!mask.mask_fn(mask.context, file.bytes)) return .unavailable;
        const staged = self.staging(work.key) orelse return .unavailable;
        staged.clearFiles(self.allocator);
        staged.files.ensureTotalCapacity(self.allocator, work.files.items.len) catch return .unavailable;
        staged.files.appendSliceAssumeCapacity(work.files.items);
        work.files.clearRetainingCapacity();
        staged.session_id = work.session_id;
        return .ready;
    }

    /// The start of one file of the export staged under `key`, cut where a
    /// character ends. Null when nothing of that name is staged.
    pub fn previewSession(self: *Coordinator, key: []const u8, name: []const u8) ?Preview {
        self.assertMain();
        const staged = self.stagedSession(key) orelse return null;
        for (staged.files.items) |file| {
            if (!std.mem.eql(u8, file.name, name)) continue;
            if (file.bytes.len <= feedback.Limits.preview_bytes) return .{ .text = file.bytes, .truncated = false };
            var end: usize = feedback.Limits.preview_bytes;
            while (end > 0 and file.bytes[end] & 0xc0 == 0x80) end -= 1;
            return .{ .text = file.bytes[0..end], .truncated = true };
        }
        return null;
    }

    /// Returns true once this owner has answered or taken responsibility for the reply.
    pub fn submit(self: *Coordinator, responder: native_sdk.bridge.AsyncResponder, bridge_id: []const u8, request: feedback.Submission) bool {
        self.assertMain();
        if (bridge_id.len > max_bridge_id_bytes or !feedback.validKey(request.key)) return self.reject(responder, bridge_id, request.delivery);
        var reply: Reply = .{ .responder = responder, .bridge_id = undefined, .bridge_id_len = bridge_id.len, .request_id = request.request_id };
        @memcpy(reply.bridge_id[0..bridge_id.len], bridge_id);
        if (request.session and request.transcript_bytes != null) return self.reject(responder, bridge_id, request.delivery);
        const transcript = if (request.transcript_bytes) |len| self.stagedTranscript(request.key, len) orelse return self.reject(responder, bridge_id, request.delivery) else null;
        const session = if (request.session) self.stagedSession(request.key) orelse return self.reject(responder, bridge_id, request.delivery) else null;
        const crash = if (request.crash) self.crash orelse return self.reject(responder, bridge_id, request.delivery) else null;
        const slot = for (&self.jobs) |*slot| {
            if (slot.* == null) break slot;
        } else return self.failNow(reply, request.delivery, .busy);
        if (self.stopped) return self.failNow(reply, request.delivery, .stopped);
        const report_json = feedback.encodeReport(self.allocator, .{
            .kind = request.kind,
            .description = request.description,
            .environment = self.environment,
            .model = request.model,
            .diagnostics = if (crash != null) .{ .source = .crash } else request.diagnostics,
            .session_id = if (session) |staged| staged.session_id.?.slice() else null,
        }) catch |err| return switch (err) {
            error.OutOfMemory => self.failNow(reply, request.delivery, .encoding),
            error.InvalidReport => self.reject(responder, bridge_id, request.delivery),
        };
        const job = self.prepare(reply, request, report_json, transcript, session, crash) catch {
            self.allocator.free(report_json);
            return self.failNow(reply, request.delivery, .preparation);
        };
        slot.* = job;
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

    fn prepare(self: *Coordinator, reply: Reply, request: feedback.Submission, report_json: []u8, transcript: ?[]const u8, session: ?*const Staged, crash: ?[]const u8) !*Job {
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
        if (transcript) |text| try self.attach(job, feedback.transcript_name, text);
        if (session) |staged| for (staged.files.items) |file| try self.attach(job, file.name, file.bytes);
        if (crash) |text| try self.attach(job, feedback.crash_name, text);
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
        for (&self.exports) |*slot| {
            const work = slot.* orelse continue;
            if (!work.finished.load(.acquire)) continue;
            work.thread.?.join();
            work.thread = null;
            self.finishExport(slot, true);
        }
        if (self.reproduction) |work| if (work.finished.load(.acquire)) {
            work.thread.?.join();
            work.thread = null;
            self.finishReproduction(true);
        };
        self.reconcileTimer();
    }

    pub fn onTimer(self: *Coordinator) void {
        self.drain();
    }

    fn reconcileTimer(self: *Coordinator) void {
        if (self.stopped) return;
        if (self.working())
            self.host.start_timer_fn(self.host.context, timer_id, busy_timer_ms * std.time.ns_per_ms, false) catch {}
        else
            self.host.cancel_timer_fn(self.host.context, timer_id) catch {};
    }

    fn working(self: *const Coordinator) bool {
        if (self.reproduction != null) return true;
        for (self.exports) |slot| if (slot != null) return true;
        for (self.jobs) |slot| if (slot) |job| if (job.thread != null) return true;
        return false;
    }

    pub fn shutdown(self: *Coordinator) void {
        self.assertMain();
        if (self.stopped) return;
        self.stopped = true;
        self.host.cancel_timer_fn(self.host.context, timer_id) catch {};
        for (&self.jobs) |*slot| if (slot.*) |job| {
            job.cancellation.store(1, .release);
            if (job.dialog_handle) |handle| self.host.cancel_dialog_fn(self.host.context, handle);
        };
        for (&self.jobs) |*slot| if (slot.*) |job| {
            if (job.thread) |thread| thread.join();
            job.thread = null;
            self.finish(slot, if (job.dialog != null) .{ .state = .cancelled, .reason = .stopped, .origin = .internal } else job.result, false);
        };
        for (&self.exports) |*slot| if (slot.*) |work| {
            work.thread.?.join();
            work.thread = null;
            self.finishExport(slot, false);
        };
        if (self.reproduction) |work| {
            work.cancellation.store(1, .release);
            work.thread.?.join();
            work.thread = null;
            self.finishReproduction(false);
        }
        if (self.crash) |summary| self.allocator.free(summary);
        self.crash = null;
        for (&self.staged) |*slot| if (slot.*) |*staged| {
            staged.deinit(self.allocator);
            slot.* = null;
        };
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
    upload_status: u16 = 201,
    upload_error: ?http.Error = null,
    dialog_error: ?anyerror = null,
    dialog_operation: u64 = 0,
    completion: ?*const control_ports.NativeDialog.Completion = null,
    responses: usize = 0,
    cancel_immediately: bool = false,
    export_error: ?anyerror = null,
    export_reported_bytes: ?u64 = null,
    export_directory: [std.Io.Dir.max_path_bytes]u8 = undefined,
    export_directory_len: usize = 0,
    mask_refuses: bool = false,
    bundle: []const u8 = "",
    bundle_repeats: usize = 1,
    download_status: u16 = 200,
    download_error: ?http.Error = null,
    download_authorization: [64]u8 = undefined,
    download_authorization_len: usize = 0,
    import_error: ?anyerror = null,
    imported_transcript: [256]u8 = undefined,
    imported_transcript_len: usize = 0,
    imported_meta: bool = false,
    imported_root: [64]u8 = undefined,
    imported_root_len: usize = 0,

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
        return .{ .context = self, .perform_fn = perform, .download_fn = download };
    }

    fn download(context: *anyopaque, request: http.Download, sink: *std.Io.Writer, _: *const std.atomic.Value(u32)) http.Error!u16 {
        const self: *TestHarness = @ptrCast(@alignCast(context));
        @memcpy(self.download_authorization[0..request.authorization.len], request.authorization);
        self.download_authorization_len = request.authorization.len;
        if (self.download_error) |err| return err;
        if (self.download_status != 200) return self.download_status;
        for (0..self.bundle_repeats) |_| sink.writeAll(self.bundle) catch return error.InvalidResponse;
        sink.flush() catch return error.InvalidResponse;
        return 200;
    }

    /// Reads what it was given the way AgentCore would, while the files are
    /// still there.
    fn importSession(context: ?*anyopaque, workspace_root: []const u8, transcript_path: []const u8, _: []const u8) anyerror!agent.SavedSessionImport {
        const self: *TestHarness = @ptrCast(@alignCast(context.?));
        const directory = std.fs.path.dirname(transcript_path).?;
        @memcpy(self.export_directory[0..directory.len], directory);
        self.export_directory_len = directory.len;
        @memcpy(self.imported_root[0..workspace_root.len], workspace_root);
        self.imported_root_len = workspace_root.len;
        var opened = try std.Io.Dir.cwd().openDir(std.testing.io, directory, .{});
        defer opened.close(std.testing.io);
        self.imported_transcript_len = (try opened.readFile(std.testing.io, std.fs.path.basename(transcript_path), &self.imported_transcript)).len;
        self.imported_meta = if (opened.access(std.testing.io, "meta.json", .{})) |_| true else |_| false;
        if (self.import_error) |err| return err;
        return .{ .session_id = .{ .bytes = "000001a2431a8119c7b05379".* }, .message_count = 2 };
    }

    fn perform(context: *anyopaque, upload: http.Upload, output: []u8, _: *const std.atomic.Value(u32), http_request: *?u64) http.Error!http.Response {
        const self: *TestHarness = @ptrCast(@alignCast(context));
        http_request.* = 71;
        if (self.upload_error) |err| return err;
        @memcpy(self.body[0..upload.body.len], upload.body);
        self.body_len = upload.body.len;
        @memcpy(self.content_type[0..upload.content_type.len], upload.content_type);
        self.content_type_len = upload.content_type.len;
        @memcpy(self.key[0..upload.key.len], upload.key);
        self.key_len = upload.key.len;
        self.authorized = upload.authorization != null;
        const answer = "{\"id\":\"FB-20261203-TESTTEST\",\"duplicate\":false}";
        @memcpy(output[0..answer.len], answer);
        return .{ .status = self.upload_status, .body_len = answer.len };
    }

    const session_transcript = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"key known-secret\"}]}\n";
    const session_meta = "{\"model\":\"glm-5.3\"}";

    fn sessions(self: *TestHarness) SessionSource {
        return .{ .context = self, .export_fn = exportSession, .import_fn = importSession };
    }

    fn exportSession(context: ?*anyopaque, _: []const u8, _: agent.SavedSessionId, dest_dir: []const u8) anyerror!agent.SavedSessionExport {
        const self: *TestHarness = @ptrCast(@alignCast(context.?));
        @memcpy(self.export_directory[0..dest_dir.len], dest_dir);
        self.export_directory_len = dest_dir.len;
        if (self.export_error) |err| return err;
        var directory = try std.Io.Dir.cwd().openDir(std.testing.io, dest_dir, .{});
        defer directory.close(std.testing.io);
        try directory.writeFile(std.testing.io, .{ .sub_path = "transcript.jsonl", .data = session_transcript });
        try directory.writeFile(std.testing.io, .{ .sub_path = "meta.json", .data = session_meta });
        return .{
            .transcript = .{ .bytes = self.export_reported_bytes orelse session_transcript.len, .masked_lines = 2 },
            .meta = .{ .bytes = session_meta.len, .masked_lines = 0 },
        };
    }

    fn mask(self: *TestHarness) Mask {
        return .{ .context = self, .mask_fn = maskKnown };
    }

    fn maskKnown(context: ?*anyopaque, bytes: []u8) bool {
        const self: *TestHarness = @ptrCast(@alignCast(context.?));
        if (self.mask_refuses) return false;
        const secret = "known-secret";
        var start: usize = 0;
        while (std.mem.indexOfPos(u8, bytes, start, secret)) |position| : (start = position + secret.len)
            @memset(bytes[position..][0..secret.len], '*');
        return true;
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

    fn coordinator(self: *TestHarness) Coordinator {
        return .{
            .allocator = std.testing.allocator,
            .io = std.testing.io,
            .transport = self.transport(),
            .environment = .{ .version = "0.3.2", .build = "development", .os = "macos", .os_version = "26.1", .arch = "aarch64", .agentcore_version = "0.18.0", .abi_revision = 30 },
            .credentials = null,
            .host = .{ .context = self, .wake_fn = wake, .start_timer_fn = timer, .cancel_timer_fn = cancelTimer, .request_dialog_fn = dialog, .cancel_dialog_fn = cancelDialog, .on_main_thread_fn = mainThread },
        };
    }
};

fn settle(self: *Coordinator) void {
    for (self.jobs) |slot| if (slot) |job| {
        while (!job.finished.load(.acquire)) std.Thread.yield() catch {};
    };
    for (self.exports) |slot| if (slot) |work| {
        while (!work.finished.load(.acquire)) std.Thread.yield() catch {};
    };
    if (self.reproduction) |work| {
        while (!work.finished.load(.acquire)) std.Thread.yield() catch {};
    }
    self.drain();
}

const test_session: agent.SavedSessionId = .{ .bytes = "000001a2431a8119c7b05378".* };

fn sessionRequest(key: []const u8) SessionRequest {
    return .{ .request_id = 5, .key = key, .session = .{ .workspace_root = "/workspace", .id = test_session } };
}

test "feedback stages a saved session's export masked, previews it and sends every file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const export_root = try std.fs.path.join(std.testing.allocator, &.{ root, "feedback-exports" });
    defer std.testing.allocator.free(export_root);
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    coordinator.sessions = harness.sessions();
    coordinator.mask = harness.mask();
    coordinator.session_root = export_root;
    defer coordinator.shutdown();
    const key = "3f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607";

    var request: feedback.Submission = .{ .delivery = .upload, .request_id = 8, .kind = .bug, .description = "edited the wrong file", .key = key, .session = true };
    // Nothing is staged under the key yet.
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", request));
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "handler_failed") != null);

    try std.testing.expect(coordinator.exportSession(harness.responder(), "bridge", sessionRequest(key)));
    settle(&coordinator);
    const masked = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"key ************\"}]}\n";
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "{\"requestId\":\"5\",\"state\":\"ready\",\"files\":[" ++
        std.fmt.comptimePrint("{{\"name\":\"transcript.jsonl\",\"bytes\":\"{d}\",\"maskedLines\":\"2\"}},{{\"name\":\"meta.json\",\"bytes\":\"{d}\",\"maskedLines\":\"0\"}}]}}", .{ TestHarness.session_transcript.len, TestHarness.session_meta.len })) != null);
    // The directory AgentCore wrote into is gone once its files are read.
    const directory = harness.export_directory[0..harness.export_directory_len];
    try std.testing.expect(std.mem.startsWith(u8, directory, export_root));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, directory, .{}));

    try std.testing.expectEqualStrings(masked, coordinator.previewSession(key, "transcript.jsonl").?.text);
    try std.testing.expect(!coordinator.previewSession(key, "transcript.jsonl").?.truncated);
    try std.testing.expect(coordinator.previewSession(key, "spans.jsonl") == null);
    try std.testing.expect(coordinator.previewSession("4f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607", "transcript.jsonl") == null);

    // A report names one session, staged one way.
    request.transcript_bytes = 1;
    try std.testing.expect(coordinator.submit(harness.responder(), "bridge", request));
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "handler_failed") != null);
    request.transcript_bytes = null;
    // The staged export serves the upload and a later archive or retry alike.
    for (0..2) |_| {
        try std.testing.expect(coordinator.submit(harness.responder(), "bridge", request));
        settle(&coordinator);
        const body = harness.body[0..harness.body_len];
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, body, "Content-Disposition: form-data;"));
        try std.testing.expect(std.mem.indexOf(u8, body, "\"session_id\":\"000001a2431a8119c7b05378\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "filename=\"transcript.jsonl\"\r\nContent-Type: application/octet-stream\r\n\r\n" ++ masked) != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "filename=\"meta.json\"\r\nContent-Type: application/octet-stream\r\n\r\n" ++ TestHarness.session_meta) != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "known-secret") == null);
        try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "\"state\":\"sent\"") != null);
    }
}

test "feedback answers what became of a session export and stages nothing that is not ready" {
    const Case = struct { state: SessionState, err: ?anyerror = null, reported: ?u64 = null, mask_refuses: bool = false, no_session: bool = false, no_source: bool = false };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    for ([_]Case{
        .{ .state = .none, .no_session = true },
        .{ .state = .missing, .err = error.SavedSessionNotFound },
        .{ .state = .unavailable, .err = error.SavedSessionCallFailed },
        .{ .state = .unavailable, .err = error.DependencyUnreachable },
        .{ .state = .too_large, .reported = feedback.Limits.transcript_bytes + 1 },
        .{ .state = .unavailable, .mask_refuses = true },
        .{ .state = .unavailable, .no_source = true },
    }) |case| {
        var harness: TestHarness = .{ .export_error = case.err, .export_reported_bytes = case.reported, .mask_refuses = case.mask_refuses };
        var coordinator = harness.coordinator();
        if (!case.no_source) coordinator.sessions = harness.sessions();
        coordinator.mask = harness.mask();
        coordinator.session_root = root;
        defer coordinator.shutdown();
        const key = "5f3a5c1e-7b2d-4e8f-9a10-b2c3d4e5f607";
        var request = sessionRequest(key);
        if (case.no_session) request.session = null;
        try std.testing.expect(coordinator.exportSession(harness.responder(), "bridge", request));
        settle(&coordinator);
        var expected: [96]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], try std.fmt.bufPrint(&expected, "{{\"requestId\":\"5\",\"state\":\"{s}\",\"files\":[]}}", .{@tagName(case.state)})) != null);
        try std.testing.expectEqual(1, harness.responses);
        try std.testing.expect(coordinator.previewSession(key, "transcript.jsonl") == null);
        if (harness.export_directory_len != 0)
            try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, harness.export_directory[0..harness.export_directory_len], .{}));
    }
    var harness: TestHarness = .{};
    var coordinator = harness.coordinator();
    defer coordinator.shutdown();
    try std.testing.expect(!coordinator.exportSession(harness.responder(), "bridge", sessionRequest("short")));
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
    try std.testing.expectEqual(@as(?u64, first.len), coordinator.stage(key, 0, first));
    try std.testing.expectEqual(@as(?u64, null), coordinator.stage(key, 1, second));
    try std.testing.expectEqual(@as(?u64, first.len + second.len), coordinator.stage(key, first.len, second));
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
    try std.testing.expectEqual(@as(?u64, first.len), coordinator.stage(key, 0, first));
    try std.testing.expectEqual(@as(?u64, first.len + second.len), coordinator.stage(key, first.len, second));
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
    const Case = enum { stopped, busy, invalid_report, encoding, preparation };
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
                .encoding => {
                    failing.fail_index = 0;
                    coordinator.allocator = failing.allocator();
                },
                .preparation => {
                    // Fail the first allocation after the report has been encoded.
                    const report = try feedback.encodeReport(failing.allocator(), .{ .kind = request.kind, .description = request.description, .environment = coordinator.environment });
                    failing.allocator().free(report);
                    failing.fail_index = failing.alloc_index * 2;
                    coordinator.allocator = failing.allocator();
                },
            }
            coordinator.log_sink = records.sink();
            const accepted = coordinator.submit(harness.responder(), "bridge", request);
            coordinator.drain();
            try std.testing.expect(accepted);
            try std.testing.expectEqual(1, harness.responses);
            if (case == .invalid_report) try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "handler_failed") != null);
            try std.testing.expectEqual(1, records.count);
            const reason: Reason = if (case == .invalid_report) .invalid_request else std.meta.stringToEnum(Reason, @tagName(case)).?;
            const expected = .{
                .outcome = if (case == .invalid_report) State.rejected else if (delivery == .upload) State.unavailable else State.failed,
                .reason = reason,
                .origin = log.Origin.internal,
            };
            try records.expect(0, if (delivery == .upload) .@"feedback.upload_finished" else .@"feedback.archive_finished", .@"error", expected);
        }
    }
}

test "feedback archives record one result for each dialog, encoding and file outcome" {
    const Case = enum { dialog_request, dialog_failed, button, cancelled, empty_path, relative_path, multiple_paths, copy_path, attachments, archive, write_file, saved };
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
        request.transcript_bytes = coordinator.stage(request.key, 0, transcript).?;
        try std.testing.expect(coordinator.submit(harness.responder(), "bridge", request));
        if (case != .dialog_request) {
            // The selected path, attachment list and ZIP are allocated in order.
            switch (case) {
                .copy_path => failing.fail_index = failing.alloc_index,
                .attachments => failing.fail_index = failing.alloc_index + 1,
                .archive => failing.fail_index = failing.alloc_index + 2,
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
            .attachments => .attachments,
            .archive => .archive,
            .write_file => .write_file,
        };
        const origin: ?log.Origin = switch (case) {
            .saved => null,
            .cancelled => .user,
            .copy_path, .attachments, .archive => .internal,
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

const reported_id = "FB-20261206-TESTTEST";
const reported_report = "{\"id\":\"" ++ reported_id ++ "\",\"created_at\":\"2026-12-06T05:00:00Z\",\"kind\":\"bug\",\"client\":{\"product\":\"metawork\",\"version\":\"0.3.4\",\"model\":\"glm-5.3\"},\"diagnostics\":{\"http_status\":429}}";
const reported_transcript = "{\"role\":\"user\",\"blocks\":[]}\n{\"role\":\"assistant\",\"blocks\":[]}\n";

fn reproduction(workspace_root: []const u8) ReproductionRequest {
    return .{ .request_id = 4, .report_id = reported_id, .token = "admin-token", .workspace_root = workspace_root };
}

test "feedback reproduces a report from its bundle and leaves no session file behind" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const bundle = try feedback.archive(std.testing.allocator, reported_report, &.{
        .{ .name = feedback.transcript_name, .bytes = reported_transcript },
        .{ .name = feedback.meta_name, .bytes = "{\"model\":\"glm-5.3\"}" },
        .{ .name = feedback.crash_name, .bytes = "ignored" },
    });
    defer std.testing.allocator.free(bundle);
    var harness: TestHarness = .{ .bundle = bundle };
    var coordinator = harness.coordinator();
    coordinator.sessions = harness.sessions();
    coordinator.session_root = root;
    defer coordinator.shutdown();

    try std.testing.expect(coordinator.reproduce(harness.responder(), "bridge", reproduction("/workspace")));
    settle(&coordinator);
    try std.testing.expectEqualStrings("Bearer admin-token", harness.download_authorization[0..harness.download_authorization_len]);
    // AgentCore was given the session files as the report carried them, in
    // the Workspace that was asked for.
    try std.testing.expectEqualStrings(reported_transcript, harness.imported_transcript[0..harness.imported_transcript_len]);
    try std.testing.expect(harness.imported_meta);
    try std.testing.expectEqualStrings("/workspace", harness.imported_root[0..harness.imported_root_len]);
    const directory = harness.export_directory[0..harness.export_directory_len];
    try std.testing.expect(std.mem.startsWith(u8, directory, root));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, directory, .{}));
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "{\"requestId\":\"4\",\"state\":\"imported\",\"sessionId\":\"000001a2431a8119c7b05379\",\"messageCount\":\"2\"," ++
        "\"report\":{\"reportId\":\"" ++ reported_id ++ "\",\"kind\":\"bug\",\"createdAt\":\"2026-12-06T05:00:00Z\",\"version\":\"0.3.4\",\"model\":\"glm-5.3\"," ++
        "\"client\":[{\"name\":\"product\",\"value\":\"metawork\"},{\"name\":\"version\",\"value\":\"0.3.4\"},{\"name\":\"model\",\"value\":\"glm-5.3\"}]," ++
        "\"diagnostics\":[{\"name\":\"http_status\",\"value\":\"429\"}]}}") != null);
    try std.testing.expectEqual(1, harness.responses);

    // A request that names no report is not taken. One without a token or a
    // Workspace is answered as that, before anything is downloaded.
    var request = reproduction("/workspace");
    request.report_id = "FB-2026/../x";
    try std.testing.expect(!coordinator.reproduce(harness.responder(), "bridge", request));
    try std.testing.expectEqual(1, harness.responses);
    harness.download_authorization_len = 0;
    for ([_]struct { token: ?[]const u8, root: ?[]const u8, state: []const u8 }{
        .{ .token = null, .root = "/workspace", .state = "no_token" },
        .{ .token = "", .root = "/workspace", .state = "no_token" },
        .{ .token = "admin-token", .root = null, .state = "workspace_unavailable" },
        .{ .token = "admin-token", .root = "workspace", .state = "workspace_unavailable" },
    }) |case| {
        request = reproduction("/workspace");
        request.token = case.token;
        request.workspace_root = case.root;
        try std.testing.expect(coordinator.reproduce(harness.responder(), "bridge", request));
        var expected: [128]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], try std.fmt.bufPrint(&expected, "\"state\":\"{s}\",\"sessionId\":null", .{case.state})) != null);
    }
    try std.testing.expectEqual(0, harness.download_authorization_len);
}

test "feedback answers why a report was not reproduced and saves nothing then" {
    const Case = struct {
        state: ReproductionState,
        status: u16 = 200,
        download_error: ?http.Error = null,
        import_error: ?anyerror = null,
        bundle: enum { whole, no_session, other_report, garbage, oversized } = .whole,
        imports: bool = false,
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const whole = try feedback.archive(std.testing.allocator, reported_report, &.{.{ .name = feedback.transcript_name, .bytes = reported_transcript }});
    defer std.testing.allocator.free(whole);
    const no_session = try feedback.archive(std.testing.allocator, reported_report, &.{.{ .name = feedback.crash_name, .bytes = "x" }});
    defer std.testing.allocator.free(no_session);
    const other_report = try feedback.archive(std.testing.allocator, "{\"id\":\"FB-20261206-OTHERONE\",\"kind\":\"bug\",\"client\":{\"version\":\"1\"}}", &.{.{ .name = feedback.transcript_name, .bytes = reported_transcript }});
    defer std.testing.allocator.free(other_report);
    const megabyte = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(megabyte);
    @memset(megabyte, 0);
    for ([_]Case{
        .{ .state = .token_refused, .status = 401 },
        .{ .state = .token_refused, .status = 403 },
        .{ .state = .not_found, .status = 404 },
        .{ .state = .unavailable, .status = 302 },
        .{ .state = .unavailable, .status = 500 },
        .{ .state = .unavailable, .download_error = error.Network },
        .{ .state = .unavailable, .download_error = error.Timeout },
        .{ .state = .no_session, .bundle = .no_session },
        .{ .state = .invalid, .bundle = .other_report },
        .{ .state = .invalid, .bundle = .garbage },
        .{ .state = .too_large, .bundle = .oversized },
        .{ .state = .invalid, .import_error = error.SavedSessionSourceRejected, .imports = true },
        .{ .state = .unavailable, .import_error = error.SavedSessionSourceUnreadable, .imports = true },
        .{ .state = .unavailable, .import_error = error.SavedSessionCallFailed, .imports = true },
        .{ .state = .unavailable, .import_error = error.DependencyUnreachable, .imports = true },
    }) |case| {
        var harness: TestHarness = .{
            .download_status = case.status,
            .download_error = case.download_error,
            .import_error = case.import_error,
            .bundle = switch (case.bundle) {
                .whole => whole,
                .no_session => no_session,
                .other_report => other_report,
                .garbage => "not a zip, long enough to hold an end record",
                .oversized => megabyte,
            },
            .bundle_repeats = if (case.bundle == .oversized) feedback.Limits.bundle_bytes / megabyte.len + 1 else 1,
        };
        var coordinator = harness.coordinator();
        coordinator.sessions = harness.sessions();
        coordinator.session_root = root;
        defer coordinator.shutdown();
        try std.testing.expect(coordinator.reproduce(harness.responder(), "bridge", reproduction("/workspace")));
        settle(&coordinator);
        var expected: [128]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], try std.fmt.bufPrint(&expected, "{{\"requestId\":\"4\",\"state\":\"{s}\",\"sessionId\":null,\"messageCount\":null,\"report\":null}}", .{@tagName(case.state)})) != null);
        try std.testing.expectEqual(1, harness.responses);
        // AgentCore is asked only once a whole session was unpacked, and the
        // files it was given are gone afterwards either way.
        try std.testing.expectEqual(case.imports, harness.imported_transcript_len != 0);
        if (harness.export_directory_len != 0)
            try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, harness.export_directory[0..harness.export_directory_len], .{}));
    }
    // Without AgentCore's saved sessions there is nothing to save into.
    var harness: TestHarness = .{ .bundle = whole };
    var coordinator = harness.coordinator();
    coordinator.session_root = root;
    defer coordinator.shutdown();
    try std.testing.expect(coordinator.reproduce(harness.responder(), "bridge", reproduction("/workspace")));
    try std.testing.expect(std.mem.indexOf(u8, harness.response[0..harness.response_len], "\"state\":\"unavailable\"") != null);
    try std.testing.expectEqual(0, harness.download_authorization_len);
}
