//! Update-only lifecycle coordinator. Jobs hold owned requests and a narrow
//! transport, never Product state, Account credentials or a Native Runtime.
const std = @import("std");
const log = @import("metawork_log_contract");
const update = @import("metawork_product_update");
const http = @import("update_http_transport.zig");
const macos_update = @import("macos_update.zig");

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

pub const Launcher = struct {
    context: ?*anyopaque,
    launch_fn: *const fn (?*anyopaque, []const u8) anyerror!void,
    quit_fn: ?*const fn (?*anyopaque) anyerror!void = null,
};

const Work = union(enum) { check: update.CheckPreparation, download: update.DownloadPreparation, install: update.InstallPreparation, cleanup };

fn installerName(buffer: []u8, version: *const update.Version) []const u8 {
    return std.fmt.bufPrint(buffer, "metawork-{s}-setup.exe", .{version.text.slice()}) catch unreachable;
}

const InstallerSink = struct {
    interface: std.Io.Writer,
    file: std.Io.File.Writer,
    verifier: std.crypto.sign.Ed25519.Verifier,
    expected: u64,
    written: u64 = 0,
    oversized: bool = false,
    storage_failed: bool = false,

    fn consume(self: *InstallerSink, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len > self.expected - self.written) {
            self.oversized = true;
            return error.WriteFailed;
        }
        self.verifier.update(bytes);
        self.file.interface.writeAll(bytes) catch {
            self.storage_failed = true;
            return error.WriteFailed;
        };
        self.written += bytes.len;
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *InstallerSink = @alignCast(@fieldParentPtr("interface", writer));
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
const Job = struct {
    started_ms: u64,
    status: ?u16 = null,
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
    install_result: update.InstallResult = .network,
    directory: []const u8,
    macos: ?macos_update.Backend = null,
    progress: macos_update.Progress = .{},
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
            .install => |value| {
                self.install_result = self.prepare(value);
                return;
            },
            .cleanup => {
                std.Io.Dir.cwd().deleteTree(self.cancellation.io, self.directory) catch {};
                if (self.macos) |backend| backend.discard(backend.context);
                return;
            },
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
        self.status = response.status;
        switch (self.work) {
            .check => |input| {
                // A response arrived, so there is no execution evidence: the
                // status or the body is the whole fact.
                if (response.status != 200) return self.checkFailed(.network);
                if (response.body_len > buffer.len) return self.checkFailed(.invalid_manifest);
                const release = update.parseManifest(self.allocator, buffer[0..response.body_len], input.target) catch
                    return self.checkFailed(.invalid_manifest);
                self.check_completion = .{ .release = release };
            },
            .download => self.head_result = update.headResult(response.status),
            .install, .cleanup => unreachable,
        }
    }

    fn prepare(self: *Job, input: update.InstallPreparation) update.InstallResult {
        if (input.artifact == .macos) return macos_update.prepare(self.allocator, self.macos orelse return .unavailable, &input, &self.progress);
        const installer = input.artifact.windows;
        const io = self.cancellation.io;
        const cwd = std.Io.Dir.cwd();
        cwd.deleteTree(io, self.directory) catch return .storage;
        var directory = cwd.createDirPathOpen(io, self.directory, .{}) catch return .storage;
        defer directory.close(io);
        var name_buffer: [update.Limits.version_bytes + 32]u8 = undefined;
        var atomic = directory.createFileAtomic(io, installerName(&name_buffer, &input.version), .{ .replace = true }) catch return .storage;
        defer atomic.deinit(io);
        const Ed25519 = std.crypto.sign.Ed25519;
        const key = Ed25519.PublicKey.fromBytes(input.key) catch return .verification_failed;
        var file_buffer: [64 * 1024]u8 = undefined;
        var sink_buffer: [16 * 1024]u8 = undefined;
        var sink: InstallerSink = .{
            .interface = .{ .vtable = &.{ .drain = InstallerSink.drain }, .buffer = &sink_buffer },
            .file = atomic.file.writer(io, &file_buffer),
            .verifier = Ed25519.Signature.fromBytes(installer.signature).verifier(key) catch return .verification_failed,
            .expected = installer.size,
        };
        const status = self.transport.download_fn(self.transport.context, installer.url, &sink.interface, &self.cancellation) catch |err| {
            if (sink.storage_failed) return .storage;
            if (sink.oversized) return .verification_failed;
            return if (err == error.Timeout) .timeout else .network;
        };
        self.status = status;
        if (status != 200) return .network;
        sink.interface.flush() catch return if (sink.storage_failed) .storage else .verification_failed;
        sink.file.interface.flush() catch return .storage;
        if (sink.written != sink.expected) return .verification_failed;
        sink.verifier.verify() catch return .verification_failed;
        atomic.replace(io) catch return .storage;
        return .ready;
    }

    fn checkFailed(self: *Job, kind: update.CheckError) void {
        self.check_completion = .{ .failed = .{ .kind = kind } };
    }

    fn failureOrigin(self: *const Job, fallback: log.Origin) log.Origin {
        if (self.diagnostic) |d| return log.httpFailureOrigin(d.cause, d.phase) orelse .user;
        if (self.status) |status| if (status != 200) return .external_service;
        return fallback;
    }

    fn join(self: *Job) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    fn cancel(self: *Job) void {
        self.cancellation.cancel();
        self.progress.cancel_requested.store(true, .release);
    }

    fn destroy(self: *Job) void {
        std.debug.assert(self.thread == null);
        self.allocator.destroy(self);
    }
};

pub const Coordinator = struct {
    log_sink: ?log.Sink = null,
    allocator: std.mem.Allocator,
    io: std.Io,
    management: update.Management,
    transport: http.Transport,
    host: Host,
    launcher: Launcher,
    check: ?*Job = null,
    download: ?*Job = null,
    install: ?*Job = null,
    stopped: bool = true,
    installer_directory: []const u8,
    receipt_directory: ?[]const u8 = null,
    running_release: ?[]const u8 = null,
    macos: ?macos_update.Backend = null,
    restarting: bool = false,

    fn now(self: *const Coordinator) u64 {
        return self.host.now_ns_fn(self.host.context) / std.time.ns_per_ms;
    }

    fn assertMain(self: *const Coordinator) void {
        std.debug.assert(self.host.on_main_thread_fn(self.host.context));
    }

    pub fn start(self: *Coordinator, automatic: bool) void {
        self.assertMain();
        self.stopped = false;
        self.recordLastInstall();
        self.management.start_fn(self.management.context, self.now(), automatic);
        if (self.installer_directory.len > 0) self.install = self.startJob(.cleanup) catch null;
        self.reconcileTimer();
    }

    fn recordLastInstall(self: *Coordinator) void {
        const sink = self.log_sink orelse return;
        const backend = self.macos orelse return;
        const running = self.running_release orelse return;
        const directory_path = self.receipt_directory orelse return;
        var directory = std.Io.Dir.openDirAbsolute(self.io, directory_path, .{}) catch return;
        defer directory.close(self.io);
        // Serialize SDK reads without creating a file on ordinary launches.
        const lock: ?std.Io.File = if (@import("builtin").os.tag == .macos)
            directory.openFile(self.io, ".", .{ .allow_directory = true, .lock = .exclusive, .lock_nonblocking = true }) catch return
        else
            null;
        defer if (lock) |file| file.close(self.io);
        const name = "last-install-receipt";
        const prefix = "retained ";
        var buffers: [2][2 * update.Limits.version_bytes + 1]u8 = undefined;
        var saved: [prefix.len + buffers[0].len]u8 = undefined;
        var previous: []const u8 = directory.readFile(self.io, name, &saved) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return,
        };
        const had_mark = previous.len > 0;
        var i: usize = 0;
        var current = backend.take_last_update(backend.context, &buffers[i]);
        while (current) |receipt| {
            const separator = std.mem.indexOfScalar(u8, receipt, ' ') orelse return;
            const from_version = update.Version.parse(receipt[0..separator]) catch return;
            const version = update.Version.parse(receipt[separator + 1 ..]) catch return;

            // take_last_update also returns a value when the SDK's unlink failed.
            // Confirm consumption now, while no new install can be started by this app.
            i ^= 1;
            current = backend.take_last_update(backend.context, &buffers[i]);
            const retained = if (current) |next| std.mem.eql(u8, next, receipt) else false;
            const confirmed = std.mem.startsWith(u8, previous, prefix) and std.mem.eql(u8, previous[prefix.len..], receipt);
            if (retained and !confirmed) {
                const value = std.fmt.bufPrint(&saved, "{s}{s}", .{ prefix, receipt }) catch unreachable;
                const mark = directory.createFile(self.io, name, .{ .resolve_beneath = true }) catch return;
                defer mark.close(self.io);
                mark.writePositionalAll(self.io, value, 0) catch return;
                mark.sync(self.io) catch return;
            }
            if (!confirmed) {
                if (std.mem.eql(u8, running, version.text.slice())) {
                    sink.record(.info, .@"update.install_finished", .{
                        .stage = .install,
                        .result = .installed,
                        .version = log.Version.init(version.text.slice()),
                        .origin = @as(?log.Origin, null),
                        .http_status = @as(?u16, null),
                    });
                } else {
                    sink.record(.info, .@"update.receipt_version_mismatch", .{
                        .from_version = log.Version.init(from_version.text.slice()),
                        .to_version = log.Version.init(version.text.slice()),
                        .running_version = log.Version.init(running),
                    });
                }
            }
            if (retained) return;
            previous = saved[0..0];
            // A different value returned by the confirming read is itself a receipt.
        }
        if (had_mark) directory.deleteFile(self.io, name) catch {};
    }

    fn startJob(self: *Coordinator, work: Work) !*Job {
        const job = try self.allocator.create(Job);
        errdefer self.allocator.destroy(job);
        job.* = .{ .started_ms = self.now(), .allocator = self.allocator, .transport = self.transport, .work = work, .cancellation = .{ .io = self.io }, .wake_context = self.host.context, .wake_fn = self.host.wake_fn, .directory = self.installer_directory, .macos = self.macos };
        job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
        return job;
    }

    fn recordCheck(self: *Coordinator, completion: update.CheckCompletion, origin: ?log.Origin, status: ?u16, request_id: ?u64, elapsed_ms: u64) void {
        const sink = self.log_sink orelse return;
        const failure = completion == .failed;
        const kind: ?update.CheckError = if (failure) completion.failed.kind else null;
        sink.record(if (failure) .warn else .info, .@"update.check_finished", .{
            .outcome = @as(enum { succeeded, failed }, if (failure) .failed else .succeeded),
            .@"error" = kind,
            .origin = origin,
            .http_status = status,
            .http_request = request_id,
            .elapsed_ms = elapsed_ms,
            .latest_version = if (failure) null else log.Version.init(completion.release.version.text.slice()),
        });
    }

    pub fn requestCheck(self: *Coordinator) Outcome {
        self.assertMain();
        if (self.stopped) return .unavailable;
        if (self.check != null) return .accepted;
        const input = self.management.begin_check_fn(self.management.context) orelse return .unavailable;
        self.check = self.startJob(.{ .check = input }) catch {
            const failure: update.CheckCompletion = .{ .failed = .{ .kind = .unavailable } };
            self.management.complete_check_fn(self.management.context, self.now(), input.id, failure);
            self.recordCheck(failure, .internal, null, null, 0);
            return .unavailable;
        };
        self.reconcileTimer();
        return if (self.stopped) .unavailable else .accepted;
    }

    fn recordDownload(self: *Coordinator, result: update.HeadResult, status: ?u16, request_id: ?u64, origin: ?log.Origin) void {
        if (self.log_sink) |sink| sink.record(if (result == .accessible or result == .unsupported) .info else .@"error", .@"update.download_checked", .{
            .result = result,
            .http_status = status,
            .http_request = request_id,
            .origin = origin,
        });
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
            self.recordDownload(.network, null, null, .internal);
            return .unavailable;
        };
        self.reconcileTimer();
        return if (self.stopped) .unavailable else .accepted;
    }

    fn recordPreparation(self: *Coordinator, version: update.Version, result: update.InstallResult, status: ?u16, origin: ?log.Origin) void {
        if (self.log_sink) |sink| sink.record(if (result == .ready) .info else .@"error", .@"update.install_finished", .{
            .stage = .prepare,
            .result = result,
            .version = log.Version.init(version.text.slice()),
            .origin = origin,
            .http_status = status,
        });
    }

    pub fn requestInstall(self: *Coordinator, expected_version: []const u8) Outcome {
        self.assertMain();
        if (self.stopped or self.restarting) return .unavailable;
        if (self.install) |job| {
            if (job.work != .cleanup)
                return if (std.mem.eql(u8, expected_version, job.work.install.version.text.slice())) .accepted else .rejected;
            job.join();
            job.destroy();
            self.install = null;
        }
        const input = self.management.begin_install_fn(self.management.context, expected_version) orelse return .rejected;
        self.install = self.startJob(.{ .install = input }) catch {
            self.management.complete_install_fn(self.management.context, input.id, .storage);
            self.recordPreparation(input.version, .storage, null, .internal);
            return .unavailable;
        };
        self.reconcileTimer();
        return if (self.stopped) .unavailable else .accepted;
    }

    pub fn requestRestart(self: *Coordinator, expected_version: []const u8) Outcome {
        self.assertMain();
        if (self.stopped) return .unavailable;
        const version = self.management.begin_launch_fn(self.management.context, expected_version) orelse return .rejected;
        var result: enum { handed_off, launch_failed, quit_failed } = .launch_failed;
        defer if (self.log_sink) |sink| sink.record(if (result == .handed_off) .info else .@"error", .@"update.install_finished", .{
            .stage = .launch,
            .result = result,
            .version = log.Version.init(version.text.slice()),
            .origin = @as(?log.Origin, if (result == .handed_off) null else .environment),
            .http_status = @as(?u16, null),
        });
        if (self.macos) |backend| {
            var staged_buffer: [64]u8 = undefined;
            const staged = backend.staged_version(backend.context, &staged_buffer);
            const quit = self.launcher.quit_fn;
            if (staged == null or !std.mem.eql(u8, staged.?, version.text.slice()) or quit == null or !backend.prepare_restart(backend.context)) {
                self.management.launch_result_fn(self.management.context, false);
                return .unavailable;
            }
            self.restarting = true;
            quit.?(self.launcher.context) catch {
                result = .quit_failed;
                self.management.launch_result_fn(self.management.context, false);
                return .unavailable;
            };
            result = .handed_off;
            self.management.launch_result_fn(self.management.context, true);
            return .accepted;
        }
        var name_buffer: [update.Limits.version_bytes + 32]u8 = undefined;
        const path = std.fs.path.join(self.allocator, &.{ self.installer_directory, installerName(&name_buffer, &version) }) catch {
            self.management.launch_result_fn(self.management.context, false);
            return .unavailable;
        };
        defer self.allocator.free(path);
        const launched = if (self.launcher.launch_fn(self.launcher.context, path)) |_| true else |_| false;
        if (launched) {
            if (self.launcher.quit_fn) |quit| quit(self.launcher.context) catch {
                result = .quit_failed;
                self.management.launch_result_fn(self.management.context, false);
                return .unavailable;
            };
            result = .handed_off;
        }
        self.management.launch_result_fn(self.management.context, launched);
        return if (launched) .accepted else .unavailable;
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
            const now_ms = self.now();
            self.management.complete_check_fn(self.management.context, now_ms, job.work.check.id, job.check_completion);
            const origin: ?log.Origin = switch (job.check_completion) {
                .release => null,
                .failed => |failure| job.failureOrigin(switch (failure.kind) {
                    .timeout, .network => .environment,
                    .invalid_manifest, .unavailable => .external_service,
                    .none => unreachable,
                }),
            };
            self.recordCheck(job.check_completion, origin, job.status, job.cancellation.http_request, now_ms -| job.started_ms);
            job.destroy();
            self.check = null;
        };
        if (self.download) |job| if (job.finished.load(.acquire)) {
            job.join();
            if (job.cancellation.state.load(.acquire) == 0) self.recordDownload(job.head_result, job.status, job.cancellation.http_request, switch (job.head_result) {
                .accessible => null,
                .unsupported, .invalid_link => .external_service,
                .network, .timeout => job.failureOrigin(.environment),
            });
            if (self.management.complete_download_fn(self.management.context, job.work.download.id, job.head_result)) |url| {
                const opened = if (self.host.open_fn(self.host.context, url.slice())) |_| true else |_| false;
                self.management.browser_result_fn(self.management.context, opened);
                if (self.log_sink) |sink| sink.record(if (opened) .info else .@"error", .@"update.handed_off", .{
                    .version = log.Version.init(job.work.download.version.text.slice()),
                    .outcome = @as(enum { opened, failed }, if (opened) .opened else .failed),
                    .origin = @as(?log.Origin, if (opened) null else .environment),
                });
            }
            job.destroy();
            self.download = null;
        };
        if (self.install) |job| if (job.finished.load(.acquire)) {
            job.join();
            if (job.work == .install) {
                self.management.complete_install_fn(self.management.context, job.work.install.id, job.install_result);
                self.recordPreparation(job.work.install.version, job.install_result, job.status, switch (job.install_result) {
                    .ready => null,
                    .verification_failed => .external_service,
                    .storage, .unavailable => .environment,
                    .network, .timeout => job.failureOrigin(.environment),
                });
            }
            job.destroy();
            self.install = null;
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
        const busy = self.check != null or self.download != null or self.install != null;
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
        if (self.check) |job| job.cancel();
        if (self.download) |job| job.cancel();
        if (self.install) |job| job.cancel();
        inline for (.{ &self.check, &self.download, &self.install }) |slot| if (slot.*) |job| {
            job.join();
            job.destroy();
            slot.* = null;
        };
        if (!self.restarting) if (self.macos) |backend| backend.discard(backend.context);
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
    installer_body: []const u8 = "installer",
    launched: usize = 0,
    launch_fails: bool = false,
    last_launch: [512]u8 = undefined,
    last_launch_len: usize = 0,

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
    fn beginInstall(context: *anyopaque, version: []const u8) ?update.InstallPreparation {
        return owner(context).state.beginInstall(version);
    }
    fn completeInstall(context: *anyopaque, id: u64, result: update.InstallResult) void {
        owner(context).state.completeInstall(id, result);
    }
    fn beginLaunch(context: *anyopaque, version: []const u8) ?update.Version {
        return owner(context).state.beginLaunch(version);
    }
    fn launchResult(context: *anyopaque, started: bool) void {
        owner(context).state.launchResult(started);
    }
    fn launch(context: ?*anyopaque, path: []const u8) !void {
        const self = owner(context.?);
        if (self.launch_fails) return error.InjectedLaunchFailure;
        self.launched += 1;
        @memcpy(self.last_launch[0..path.len], path);
        self.last_launch_len = path.len;
    }
    fn download(context: *anyopaque, url: update.Url, sink: *std.Io.Writer, cancellation: *http.Cancellation) http.Error!u16 {
        _ = url;
        _ = cancellation;
        const self = owner(context);
        _ = self.requests.fetchAdd(1, .release);
        sink.writeAll(self.installer_body) catch return error.InvalidResponse;
        sink.flush() catch return error.InvalidResponse;
        return 200;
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
    fn perform(context: *anyopaque, request: http.Request, output: []u8, cancellation: *http.Cancellation, diagnostic: *?update.CheckDiagnostic) http.Error!http.Response {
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
        return self.coordinatorAt("");
    }
    fn coordinatorAt(self: *TestHost, directory: []const u8) Coordinator {
        return .{ .allocator = std.testing.allocator, .io = std.testing.io, .installer_directory = directory, .management = .{ .context = self, .start_fn = start, .next_check_fn = next, .begin_check_fn = beginCheck, .complete_check_fn = completeCheck, .begin_download_fn = beginDownload, .complete_download_fn = completeDownload, .browser_result_fn = browserResult, .cancel_download_fn = cancel, .begin_install_fn = beginInstall, .complete_install_fn = completeInstall, .begin_launch_fn = beginLaunch, .launch_result_fn = launchResult, .stop_fn = stop }, .transport = .{ .context = self, .perform_fn = perform, .download_fn = download }, .host = .{ .context = self, .now_ns_fn = now, .wake_fn = wake, .start_timer_fn = arm, .cancel_timer_fn = disarm, .open_fn = open, .on_main_thread_fn = onMain }, .launcher = .{ .context = self, .launch_fn = launch } };
    }
    fn settle(coordinator_value: *Coordinator) !void {
        for (0..1000) |_| {
            coordinator_value.drain();
            if (coordinator_value.check == null and coordinator_value.download == null and coordinator_value.install == null) return;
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
    var records: log.testing.Records = .{};
    coordinator.log_sink = records.sink();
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
    host.head_status = 405;
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestDownload("0.2.8"));
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(@as(usize, 2), host.opened);
    try std.testing.expectEqualStrings("https://downloads.metask-ai.com/metawork/new.dmg?release=0.2.8", host.last_url[0..host.last_url_len]);
    try std.testing.expectEqual(update.DownloadState.opened, host.state.view().downloadState);
    try std.testing.expect(host.state.view().updateAvailable);
    host.head_status = 501;
    host.browser_fails = true;
    _ = coordinator.requestDownload("0.2.8");
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(update.DownloadError.browser_unavailable, host.state.view().downloadError);
    try records.expect(1, .@"update.download_checked", .@"error", .{ .result = "invalid_link", .http_status = 404, .origin = "external_service" });
    try records.expect(2, .@"update.download_checked", .info, .{ .result = "unsupported", .http_status = 405, .origin = "external_service" });
    try records.expect(3, .@"update.handed_off", .info, .{ .version = "0.2.8", .outcome = "opened", .origin = null });
    try records.expect(4, .@"update.download_checked", .info, .{ .result = "unsupported", .http_status = 501, .origin = "external_service" });
    try records.expect(5, .@"update.handed_off", .@"error", .{ .version = "0.2.8", .outcome = "failed", .origin = "environment" });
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
        var records: log.testing.Records = .{};
        var coordinator = host.coordinator();
        coordinator.log_sink = records.sink();
        coordinator.start(false);
        defer coordinator.shutdown();
        try std.testing.expectEqual(Outcome.accepted, coordinator.requestCheck());
        try TestHost.settle(&coordinator);
        try std.testing.expectEqual(case.kind, host.state.view().checkError);
        try records.expect(0, .@"update.check_finished", .warn, .{ .outcome = "failed", .@"error" = @tagName(case.kind), .origin = "external_service", .http_status = case.status });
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

fn signedWindowsHost(installer: []const u8, signed: []const u8, size: usize) !TestHost {
    const Ed25519 = std.crypto.sign.Ed25519;
    const pair = try Ed25519.KeyPair.generateDeterministic([_]u8{3} ** 32);
    var signature: [update.Limits.installer_signature_text]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&signature, &(try pair.sign(signed, null)).toBytes());
    var host: TestHost = .{ .state = try update.Runtime.init("0.2.7", .{ .os = .windows, .arch = .x64 }), .main_thread = std.Thread.getCurrentId(), .installer_body = installer };
    host.state.installer_key = pair.public_key.toBytes();
    var manifest: [1024]u8 = undefined;
    host.body = try std.fmt.bufPrint(&manifest, "{{\"version\":\"0.2.8\",\"downloads\":{{}},\"installers\":{{\"windows\":{{\"x64\":{{\"url\":\"https://downloads.metask-ai.com/metawork/setup.exe\",\"size\":{d},\"signature\":\"{s}\"}}}}}}}}", .{ size, signature });
    host.state.start(0, false);
    const id = host.state.beginCheck().?;
    _ = host.state.completeCheck(0, id, .{ .release = try update.parseManifest(std.testing.allocator, host.body, host.state.target) });
    return host;
}

test "updates keep only a fully verified installer and launch it for the confirmed version" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const directory = try std.fs.path.join(std.testing.allocator, &.{ root, "updates" });
    defer std.testing.allocator.free(directory);

    var host = try signedWindowsHost("installer", "installer", 9);
    var coordinator = host.coordinatorAt(directory);
    coordinator.start(false);
    defer coordinator.shutdown();
    try TestHost.settle(&coordinator);
    try tmp.dir.createDirPath(std.testing.io, "updates");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/metawork-0.2.6-setup.exe", .data = "old" });
    try std.testing.expectEqual(Outcome.rejected, coordinator.requestRestart("0.2.8"));
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestInstall("0.2.8"));
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(update.InstallState.ready, host.state.view().installState);
    var saved: [16]u8 = undefined;
    try std.testing.expectEqualStrings("installer", try tmp.dir.readFile(std.testing.io, "updates/metawork-0.2.8-setup.exe", &saved));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "updates/metawork-0.2.6-setup.exe", .{}));
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestRestart("0.2.8"));
    try std.testing.expectEqual(@as(usize, 1), host.launched);
    try std.testing.expect(std.mem.endsWith(u8, host.last_launch[0..host.last_launch_len], "metawork-0.2.8-setup.exe"));
    try std.testing.expectEqual(update.InstallState.launching, host.state.view().installState);
}

test "updates refuse a tampered, truncated or oversized installer and never name it" {
    const cases = [_]struct { body: []const u8, signed: []const u8, size: usize }{
        .{ .body = "tampered!", .signed = "installer", .size = 9 },
        .{ .body = "install", .signed = "installer", .size = 9 },
        .{ .body = "installer+", .signed = "installer", .size = 9 },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(root);
        const directory = try std.fs.path.join(std.testing.allocator, &.{ root, "updates" });
        defer std.testing.allocator.free(directory);
        var host = try signedWindowsHost(case.body, case.signed, case.size);
        var coordinator = host.coordinatorAt(directory);
        coordinator.start(false);
        defer coordinator.shutdown();
        try std.testing.expectEqual(Outcome.accepted, coordinator.requestInstall("0.2.8"));
        try TestHost.settle(&coordinator);
        try std.testing.expectEqual(update.InstallError.verification_failed, host.state.view().installError);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "updates/metawork-0.2.8-setup.exe", .{}));
        try std.testing.expectEqual(Outcome.rejected, coordinator.requestRestart("0.2.8"));
        try std.testing.expectEqual(@as(usize, 0), host.launched);
    }
}

test "updates distinguish a Windows installer spawn failure from failure to quit after spawn" {
    const Quit = struct {
        fn fail(_: ?*anyopaque) !void {
            return error.InjectedQuitFailure;
        }
    };
    for ([_]bool{ true, false }) |spawn_fails| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(root);
        var host = try signedWindowsHost("installer", "installer", 9);
        host.launch_fails = spawn_fails;
        var coordinator = host.coordinatorAt(root);
        var records: log.testing.Records = .{};
        coordinator.log_sink = records.sink();
        coordinator.launcher.quit_fn = Quit.fail;
        coordinator.start(false);
        defer coordinator.shutdown();
        try std.testing.expectEqual(Outcome.accepted, coordinator.requestInstall("0.2.8"));
        try TestHost.settle(&coordinator);
        try std.testing.expectEqual(Outcome.unavailable, coordinator.requestRestart("0.2.8"));
        try std.testing.expectEqual(update.InstallError.launch_failed, host.state.view().installError);
        try std.testing.expectEqual(@intFromBool(!spawn_fails), host.launched);
        try records.expect(1, .@"update.install_finished", .@"error", .{ .stage = "launch", .version = "0.2.8", .result = @as([]const u8, if (spawn_fails) "launch_failed" else "quit_failed"), .origin = "environment" });
    }
}

test "updates remove an installer left by an earlier update when they start" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "updates");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "updates/metawork-0.2.7-setup.exe", .data = "old" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const directory = try std.fs.path.join(std.testing.allocator, &.{ root, "updates" });
    defer std.testing.allocator.free(directory);
    var host = try signedWindowsHost("installer", "installer", 9);
    var coordinator = host.coordinatorAt(directory);
    coordinator.start(false);
    defer coordinator.shutdown();
    try TestHost.settle(&coordinator);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "updates", .{}));
    try std.testing.expectEqual(update.InstallState.idle, host.state.view().installState);
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestInstall("0.2.8"));
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(update.InstallState.ready, host.state.view().installState);
}

const TestMacos = struct {
    staged: bool = false,
    stages: usize = 0,
    restarts: usize = 0,
    discards: usize = 0,
    restart_fails: bool = false,
    receipt: ?[]const u8 = null,
    receipt_reads: usize = 0,
    keep_receipt: bool = false,
    block: bool = false,
    entered: std.atomic.Value(bool) = .init(false),

    fn get(context: *anyopaque) *TestMacos {
        return @ptrCast(@alignCast(context));
    }
    fn eligibility(_: *anyopaque) ?@import("native_sdk").updater.engine.Unsupported {
        return null;
    }
    fn stagedVersion(context: *anyopaque, output: []u8) ?[]const u8 {
        if (!get(context).staged) return null;
        @memcpy(output[0..5], "0.2.8");
        return output[0..5];
    }
    fn last(context: *anyopaque, output: []u8) ?[]const u8 {
        const self = get(context);
        self.receipt_reads += 1;
        const receipt = self.receipt orelse return null;
        if (!self.keep_receipt) self.receipt = null;
        if (receipt.len > output.len) return null;
        @memcpy(output[0..receipt.len], receipt);
        return output[0..receipt.len];
    }
    fn fetch(_: *anyopaque, _: []const u8, _: @import("native_sdk").updater.feed.UrlPolicy, _: []u8) @import("native_sdk").updater.engine.FetchError![]const u8 {
        return error.Network;
    }
    fn stage(context: *anyopaque, release: *const @import("native_sdk").updater.engine.Release, _: @import("native_sdk").updater.feed.UrlPolicy, progress: *macos_update.Progress) @import("native_sdk").updater.engine.StageError!void {
        const self = get(context);
        self.stages += 1;
        self.entered.store(true, .release);
        if (self.block) {
            while (!progress.cancelled()) std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
            return error.Cancelled;
        }
        std.testing.expectEqualStrings("0.2.8", release.version()) catch return error.ArchiveInvalid;
        std.testing.expectEqualStrings("https://downloads.metask-ai.com/metawork/app.zip", release.url()) catch return error.ArchiveInvalid;
        self.staged = true;
    }
    fn discard(context: *anyopaque) void {
        const self = get(context);
        self.discards += 1;
        self.staged = false;
    }
    fn restart(context: *anyopaque) bool {
        const self = get(context);
        self.restarts += 1;
        return !self.restart_fails;
    }
    fn quit(context: ?*anyopaque) !void {
        const host_value = TestHost.owner(context.?);
        if (host_value.launch_fails) return error.InjectedQuitFailure;
        host_value.launched += 1;
    }
    fn backend(self: *TestMacos) macos_update.Backend {
        return .{ .context = self, .eligibility = eligibility, .staged_version = stagedVersion, .take_last_update = last, .fetch = fetch, .stage = stage, .discard = discard, .prepare_restart = restart };
    }
    fn host(version: []const u8, target: []const u8, bundle: []const u8, url: []const u8) !TestHost {
        var result = try TestHost.init();
        const pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic([_]u8{3} ** 32);
        result.state.installer_key = pair.public_key.toBytes();
        const payload = try std.fmt.allocPrint(std.testing.allocator, "{{\"bundle_id\":\"{s}\",\"version\":\"{s}\",\"target\":\"{s}\",\"archive_url\":\"{s}\",\"archive_bytes\":100,\"sha256\":\"{s}\"}}", .{ bundle, version, target, url, "a" ** 64 });
        defer std.testing.allocator.free(payload);
        const signature = try pair.sign(payload, null);
        const payload64 = try std.testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(payload.len));
        defer std.testing.allocator.free(payload64);
        var signature64: [88]u8 = undefined;
        const manifest = try std.fmt.allocPrint(std.testing.allocator, "{{\"version\":\"0.2.8\",\"downloads\":{{}},\"installers\":{{\"macos\":{{\"arm64\":{{\"payload\":\"{s}\",\"signature\":\"{s}\"}}}}}}}}", .{ std.base64.standard.Encoder.encode(payload64, payload), std.base64.standard.Encoder.encode(&signature64, &signature.toBytes()) });
        defer std.testing.allocator.free(manifest);
        result.state.release = try update.parseManifest(std.testing.allocator, manifest, result.state.target);
        return result;
    }
    fn validHost() !TestHost {
        return host("0.2.8", "macos-aarch64", @import("metawork_product_identity").bundle_id, "https://downloads.metask-ai.com/metawork/app.zip");
    }
};

test "updates macOS verifies signature app target version and official URL before SDK staging" {
    const bundle = @import("metawork_product_identity").bundle_id;
    const url = "https://downloads.metask-ai.com/metawork/app.zip";
    for (0..6) |case| {
        var host = try TestMacos.host(if (case == 1) "0.2.9" else "0.2.8", if (case == 2) "macos-x86_64" else "macos-aarch64", if (case == 3) "other.app" else bundle, if (case == 4) "https://evil.test/app.zip" else url);
        var records: log.testing.Records = .{};
        if (case == 5) host.state.installer_key = [_]u8{1} ** 32;
        var backend: TestMacos = .{};
        var coordinator = host.coordinator();
        coordinator.macos = backend.backend();
        coordinator.log_sink = records.sink();
        coordinator.start(false);
        defer coordinator.shutdown();
        try std.testing.expect(host.state.view().installAvailable);
        try std.testing.expectEqual(Outcome.accepted, coordinator.requestInstall("0.2.8"));
        try TestHost.settle(&coordinator);
        try std.testing.expectEqual(@as(usize, if (case == 0) 1 else 0), backend.stages);
        try std.testing.expectEqual(if (case == 0) update.InstallState.ready else .failed, host.state.view().installState);
        if (case != 0) {
            try std.testing.expectEqual(update.InstallError.verification_failed, host.state.view().installError);
            try records.expect(0, .@"update.install_finished", .@"error", .{ .version = "0.2.8", .stage = "prepare", .result = "verification_failed", .origin = "external_service" });
        } else try records.expect(0, .@"update.install_finished", .info, .{ .version = "0.2.8", .stage = "prepare", .result = "ready", .origin = null });
        try std.testing.expectEqual(@as(usize, 0), backend.restarts);
    }
}

test "updates macOS only restarts the confirmed staged version once and retains it for the helper" {
    var host = try TestMacos.validHost();
    var backend: TestMacos = .{};
    var coordinator = host.coordinator();
    var records: log.testing.Records = .{};
    coordinator.macos = backend.backend();
    coordinator.log_sink = records.sink();
    coordinator.launcher.quit_fn = TestMacos.quit;
    coordinator.start(false);
    defer coordinator.shutdown();
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestInstall("0.2.8"));
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(Outcome.rejected, coordinator.requestRestart("0.2.9"));
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestRestart("0.2.8"));
    try std.testing.expectEqual(Outcome.rejected, coordinator.requestRestart("0.2.8"));
    try std.testing.expectEqual(2, records.count);
    try records.expect(1, .@"update.install_finished", .info, .{ .stage = "launch", .result = "handed_off", .version = "0.2.8", .origin = null });
    coordinator.shutdown();
    try std.testing.expectEqual(@as(usize, 1), backend.restarts);
    try std.testing.expectEqual(@as(usize, 1), host.launched);
    try std.testing.expect(backend.staged);
}

pub fn testInstallReceiptStartup(backend: macos_update.Backend, directory: []const u8, running: ?[]const u8) !log.testing.Records {
    var host = try TestMacos.validHost();
    var records: log.testing.Records = .{};
    var coordinator = host.coordinator();
    coordinator.macos = backend;
    coordinator.receipt_directory = directory;
    coordinator.running_release = running;
    coordinator.log_sink = records.sink();
    coordinator.start(false);
    // This fixture exercises startup only. Discarding a staged bundle is a separate SDK effect.
    coordinator.macos = null;
    defer coordinator.shutdown();
    return records;
}

test "updates macOS records the SDK install receipt once across launches" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    for ([_]bool{ false, true }) |retained| {
        var backend: TestMacos = .{ .receipt = "0.2.7 0.2.8", .keep_receipt = retained };
        var records: log.testing.Records = .{};
        for (0..4) |i| {
            if (i == 2) backend.receipt = null;
            if (i == 3) backend.receipt = "0.2.7 0.2.8";
            var host = try TestMacos.validHost();
            var coordinator = host.coordinator();
            coordinator.receipt_directory = directory;
            coordinator.running_release = "0.2.8";
            coordinator.macos = backend.backend();
            coordinator.log_sink = records.sink();
            coordinator.start(false);
            defer coordinator.shutdown();
            try std.testing.expectEqual(@as(usize, if (i == 3) 2 else 1), records.count);
            try records.expect(0, .@"update.install_finished", .info, .{ .stage = "install", .result = "installed", .version = "0.2.8", .origin = null, .http_status = null });
        }
        if (retained) try tmp.dir.deleteFile(std.testing.io, "last-install-receipt");
    }
}

test "updates macOS leaves an empty startup free of receipt files and skips development launches" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    var backend: TestMacos = .{};
    try std.testing.expectEqual(0, (try testInstallReceiptStartup(backend.backend(), directory, "0.2.8")).count);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "last-install-receipt", .{}));
    backend.receipt = "0.2.7 0.2.8";
    try std.testing.expectEqual(0, (try testInstallReceiptStartup(backend.backend(), directory, null)).count);
    try std.testing.expectEqual(1, backend.receipt_reads);
    try std.testing.expectEqualStrings("0.2.7 0.2.8", backend.receipt.?);
    try std.testing.expectEqual(1, (try testInstallReceiptStartup(backend.backend(), directory, "0.2.8")).count);
}

test "updates macOS records a mismatched receipt once at info without reporting an install" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    for ([_]bool{ false, true }) |retained| {
        var backend: TestMacos = .{ .receipt = "0.2.7 0.2.8", .keep_receipt = retained };
        const first = try testInstallReceiptStartup(backend.backend(), directory, "0.2.9");
        try std.testing.expectEqual(1, first.count);
        try first.expect(0, .@"update.receipt_version_mismatch", .info, .{ .from_version = "0.2.7", .to_version = "0.2.8", .running_version = "0.2.9" });
        const second = try testInstallReceiptStartup(backend.backend(), directory, "0.2.9");
        try std.testing.expectEqual(0, second.count);
    }
}

test "updates macOS ignores malformed SDK receipts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    for ([_][]const u8{ "0.2.8", "private-log-sentinel 0.2.8", "0.2.7 0.2.8 extra" }) |receipt| {
        var host = try TestMacos.validHost();
        var backend: TestMacos = .{ .receipt = receipt };
        var records: log.testing.Records = .{};
        var coordinator = host.coordinator();
        coordinator.receipt_directory = directory;
        coordinator.running_release = "0.2.8";
        coordinator.macos = backend.backend();
        coordinator.log_sink = records.sink();
        coordinator.start(false);
        defer coordinator.shutdown();
        try std.testing.expectEqual(1, backend.receipt_reads);
        try std.testing.expectEqual(0, records.count);
    }
}

test "updates macOS ordinary quit discards a ready update and shutdown cancels and joins SDK staging" {
    for ([_]bool{ false, true }) |block| {
        var host = try TestMacos.validHost();
        var backend: TestMacos = .{ .block = block };
        var coordinator = host.coordinator();
        coordinator.macos = backend.backend();
        coordinator.start(false);
        defer coordinator.shutdown();
        try std.testing.expectEqual(Outcome.accepted, coordinator.requestInstall("0.2.8"));
        if (block) {
            for (0..1000) |_| {
                if (backend.entered.load(.acquire)) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.UpdateDidNotStart;
        } else try TestHost.settle(&coordinator);
        coordinator.shutdown();
        try std.testing.expect(coordinator.install == null);
        try std.testing.expect(!backend.staged);
        try std.testing.expect(backend.discards > 0);
        try std.testing.expectEqual(@as(usize, 0), backend.restarts);
    }
}

test "updates macOS does not quit when the staged bundle disappears or the helper cannot start" {
    for ([_]bool{ false, true }) |missing| {
        var host = try TestMacos.validHost();
        var backend: TestMacos = .{};
        var coordinator = host.coordinator();
        var records: log.testing.Records = .{};
        coordinator.macos = backend.backend();
        coordinator.log_sink = records.sink();
        coordinator.launcher.quit_fn = TestMacos.quit;
        coordinator.start(false);
        defer coordinator.shutdown();
        try std.testing.expectEqual(Outcome.accepted, coordinator.requestInstall("0.2.8"));
        try TestHost.settle(&coordinator);
        backend.staged = !missing;
        backend.restart_fails = true;
        try std.testing.expectEqual(Outcome.unavailable, coordinator.requestRestart("0.2.8"));
        try std.testing.expectEqual(2, records.count);
        try records.expect(1, .@"update.install_finished", .@"error", .{ .stage = "launch", .result = "launch_failed", .version = "0.2.8", .origin = "environment" });
        try std.testing.expectEqual(update.InstallError.launch_failed, host.state.view().installError);
        try std.testing.expectEqual(@as(usize, 0), host.launched);
    }
}

test "updates macOS preserves the authorized helper package when quitting fails" {
    var host = try TestMacos.validHost();
    host.launch_fails = true;
    var backend: TestMacos = .{};
    var coordinator = host.coordinator();
    var records: log.testing.Records = .{};
    coordinator.macos = backend.backend();
    coordinator.log_sink = records.sink();
    coordinator.launcher.quit_fn = TestMacos.quit;
    coordinator.start(false);
    defer coordinator.shutdown();
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestInstall("0.2.8"));
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(Outcome.unavailable, coordinator.requestRestart("0.2.8"));
    try std.testing.expectEqual(2, records.count);
    try records.expect(1, .@"update.install_finished", .@"error", .{ .stage = "launch", .result = "quit_failed", .version = "0.2.8", .origin = "environment" });
    try std.testing.expectEqual(update.InstallError.launch_failed, host.state.view().installError);
    try std.testing.expectEqual(Outcome.unavailable, coordinator.requestInstall("0.2.8"));
    try std.testing.expectEqual(@as(usize, 1), backend.restarts);
    coordinator.shutdown();
    try std.testing.expect(backend.staged);
}
