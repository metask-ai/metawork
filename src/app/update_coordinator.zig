//! Update-only lifecycle coordinator. Jobs hold owned requests and a narrow
//! transport, never Product state, Account credentials or a Native Runtime.
const std = @import("std");
const log = @import("metawork_log_contract");
const update = @import("metawork_product_update");
const http = @import("update_http_transport.zig");
const macos_update = @import("macos_update.zig");
const engine = @import("native_sdk").updater.engine;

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
        const installer = input.artifact;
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
    }

    fn destroy(self: *Job) void {
        std.debug.assert(self.thread == null);
        self.allocator.destroy(self);
    }
};

pub fn recordLastInstall(io: std.Io, backend: engine.Backend, directory_path: []const u8, running: []const u8, sink: log.Sink) void {
    var directory = std.Io.Dir.openDirAbsolute(io, directory_path, .{}) catch return;
    defer directory.close(io);
    // Serialize SDK reads without creating a file on ordinary launches.
    const lock: ?std.Io.File = if (@import("builtin").os.tag == .macos)
        directory.openFile(io, ".", .{ .allow_directory = true, .lock = .exclusive, .lock_nonblocking = true }) catch return
    else
        null;
    defer if (lock) |file| file.close(io);
    const name = "last-install-receipt";
    const prefix = "retained ";
    var buffers: [2][2 * update.Limits.version_bytes + 1]u8 = undefined;
    var saved: [prefix.len + buffers[0].len]u8 = undefined;
    var previous: []const u8 = directory.readFile(io, name, &saved) catch |err| switch (err) {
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
            const mark = directory.createFile(io, name, .{ .resolve_beneath = true }) catch return;
            defer mark.close(io);
            mark.writePositionalAll(io, value, 0) catch return;
            mark.sync(io) catch return;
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
    if (had_mark) directory.deleteFile(io, name) catch {};
}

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
    sdk_updates: bool = false,
    channel: ?[]const u8 = null,
    engine_check: ?update.CheckPreparation = null,
    engine_check_start: u64 = 0,
    engine_download_pending: bool = false,
    engine_status: macos_update.Status = .{},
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
        self.management.start_fn(self.management.context, self.now(), automatic);
        if (self.sdk_updates) {
            if (self.channel) |name| {
                if (std.meta.stringToEnum(macos_update.Channel, name)) |selected| {
                    if (!macos_update.selectChannel(selected)) {
                        self.useBrowserManifest();
                        return;
                    }
                }
            }
            macos_update.attach(self.host.context, self.host.wake_fn) catch {
                self.management.stop_fn(self.management.context);
                return;
            };
            self.drainEngine();
        } else if (self.installer_directory.len > 0) self.install = self.startJob(.cleanup) catch null;
        self.reconcileTimer();
    }

    fn startJob(self: *Coordinator, work: Work) !*Job {
        const job = try self.allocator.create(Job);
        errdefer self.allocator.destroy(job);
        job.* = .{ .started_ms = self.now(), .allocator = self.allocator, .transport = self.transport, .work = work, .cancellation = .{ .io = self.io }, .wake_context = self.host.context, .wake_fn = self.host.wake_fn, .directory = self.installer_directory };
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
        if (self.check != null or self.engine_check != null) return .accepted;
        if (self.sdk_updates) {
            if (self.engine_status.state == .unsupported) return .unavailable;
            if (self.engine_status.state == .downloading) return .accepted;
            const input = self.management.begin_check_fn(self.management.context) orelse return .unavailable;
            self.engine_check = input;
            self.engine_check_start = self.now();
            if (self.engine_status.state == .ready) {
                self.finishEngineCheck(self.engine_status);
                return .accepted;
            }
            if (!macos_update.request("check", "").ok) {
                self.finishEngineCheck(.{ .state = .failed });
                return .unavailable;
            }
            self.reconcileTimer();
            return .accepted;
        }
        const input = self.management.begin_check_fn(self.management.context) orelse return .unavailable;
        return self.startManifestCheck(input);
    }

    fn startManifestCheck(self: *Coordinator, input: update.CheckPreparation) Outcome {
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
            if (job.cancellation.state.isSet()) return .unavailable;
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
        if (self.log_sink) |sink| sink.record(if (result == .ready or result == .cancelled) .info else .@"error", .@"update.install_finished", .{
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
        if (self.sdk_updates) {
            if (!self.engine_status.matches(expected_version)) return .rejected;
            return self.startEngineDownload();
        }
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

    fn startEngineDownload(self: *Coordinator) Outcome {
        if (!macos_update.request("download", "").ok) return .unavailable;
        self.engine_download_pending = true;
        self.reconcileTimer();
        return .accepted;
    }

    pub fn cancelInstall(self: *Coordinator, expected_version: []const u8) Outcome {
        self.assertMain();
        if (self.stopped) return .rejected;
        if (self.sdk_updates) {
            if (!self.engine_status.matches(expected_version)) return .rejected;
            return if (macos_update.request("cancel", "").ok) .accepted else .unavailable;
        }
        const job = self.install orelse return .rejected;
        if (job.work != .install or !std.mem.eql(u8, expected_version, job.work.install.version.text.slice())) return .rejected;
        job.cancel();
        return .accepted;
    }

    pub fn requestRestart(self: *Coordinator, expected_version: []const u8) Outcome {
        self.assertMain();
        if (self.stopped) return .unavailable;
        if (self.sdk_updates) {
            if (self.restarting or self.engine_status.state != .ready or !self.engine_status.matches(expected_version)) return .rejected;
            // A previous helper or host-quit failure can leave the SDK ready.
            self.management.engine_install_fn(self.management.context, self.engine_status.install());
        }
        const version = self.management.begin_launch_fn(self.management.context, expected_version) orelse return .rejected;
        var result: enum { handed_off, launch_failed, quit_failed } = .launch_failed;
        defer if (self.log_sink) |sink| sink.record(if (result == .handed_off) .info else .@"error", .@"update.install_finished", .{
            .stage = .launch,
            .result = result,
            .version = log.Version.init(version.text.slice()),
            .origin = @as(?log.Origin, if (result == .handed_off) null else .environment),
            .http_status = @as(?u16, null),
        });
        if (self.sdk_updates) {
            const response = macos_update.request("restart", "");
            if (response.ok and response.quit) {
                self.restarting = true;
                if (self.launcher.quit_fn) |quit| {
                    if (quit(self.launcher.context)) |_| {
                        result = .handed_off;
                        return .accepted;
                    } else |_| result = .quit_failed;
                }
            }
            self.restarting = false;
            self.management.launch_result_fn(self.management.context, false);
            return .unavailable;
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
        return self.openBrowser(update.website_url, null);
    }

    fn openBrowser(self: *Coordinator, url: []const u8, release_version: ?update.Version) bool {
        const opened = if (self.host.open_fn(self.host.context, url)) |_| true else |_| false;
        if (self.log_sink) |sink| sink.record(if (opened) .info else .@"error", .@"update.handed_off", .{
            .version = if (release_version) |version| log.Version.init(version.text.slice()) else null,
            .outcome = @as(enum { opened, failed }, if (opened) .opened else .failed),
            .origin = @as(?log.Origin, if (opened) null else .environment),
        });
        return opened;
    }

    pub fn cancelDownload(self: *Coordinator) void {
        self.assertMain();
        if (self.download) |job| job.cancellation.cancel();
        self.management.cancel_download_fn(self.management.context);
    }

    fn finishEngineCheck(self: *Coordinator, status: macos_update.Status) void {
        const input = self.engine_check orelse return;
        self.engine_check = null;
        const version = status.version orelse status.installed;
        const completion: update.CheckCompletion = if (status.state == .failed or version == null)
            .{ .failed = .{ .kind = if (status.failure == .network) .network else .invalid_manifest } }
        else
            .{ .release = .{ .version = version.?, .download = null } };
        self.management.complete_check_fn(self.management.context, self.now(), input.id, completion);
        self.recordCheck(completion, if (completion == .failed) .external_service else null, null, null, self.now() -| self.engine_check_start);
    }

    fn useBrowserManifest(self: *Coordinator) void {
        const was_active = self.engine_status.state != .unsupported;
        self.sdk_updates = false;
        macos_update.close();
        _ = macos_update.request("discard", "");
        self.engine_status = .{};
        self.engine_download_pending = false;
        self.management.engine_install_fn(self.management.context, .{});

        if (self.engine_check) |input| {
            // Complete the check Product already admitted, using the manifest transport.
            self.engine_check = null;
            _ = self.startManifestCheck(input);
        } else if (was_active) {
            _ = self.requestCheck();
        } else {
            // At startup the manifest follows the ordinary automatic/manual schedule.
            self.reconcileTimer();
        }
    }

    fn drainEngine(self: *Coordinator) void {
        const status = macos_update.take() orelse return;
        if (status.state == .unsupported) {
            self.useBrowserManifest();
            return;
        }
        const previous = self.engine_status;
        // The mailbox may coalesce the downloading snapshot with its final result.
        const was_downloading = self.engine_download_pending or previous.state == .downloading;
        self.engine_status = status;
        self.engine_download_pending = false;
        if (status.state == .checking) return;
        const checked = self.engine_check != null;
        // The runner can restore a verified staged bundle before App.start.
        if (!checked and previous.state == .unsupported and status.state == .ready) {
            if (self.management.begin_check_fn(self.management.context)) |input| self.engine_check = input;
            self.engine_check_start = self.now();
        }
        if (self.engine_check != null) self.finishEngineCheck(status);
        const install = status.install();
        if (!self.restarting and (previous.state != status.state or checked))
            self.management.engine_install_fn(self.management.context, install);
        // Only a cancelled stage returns from downloading to available in the SDK.
        if (was_downloading and !checked and status.state == .available) {
            if (self.log_sink) |sink| if (install.version) |version| sink.record(.info, .@"update.install_finished", .{
                .stage = .prepare,
                .result = .cancelled,
                .version = log.Version.init(version.text.slice()),
                .origin = @as(?log.Origin, null),
                .http_status = @as(?u16, null),
            });
        }
        if (previous.state != status.state and (status.state == .ready or status.state == .failed)) {
            if (install.version) |version| self.recordPreparation(version, switch (install.failure) {
                .network => .network,
                .storage => .storage,
                .none => .ready,
                else => .verification_failed,
            }, null, if (status.state == .ready) null else .external_service);
        }
        if (checked and status.state == .available and install.version != null)
            _ = self.startEngineDownload();
    }

    pub fn drain(self: *Coordinator) void {
        self.assertMain();
        if (self.stopped) return;
        if (self.sdk_updates) self.drainEngine();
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
            if (!job.cancellation.state.isSet()) self.recordDownload(job.head_result, job.status, job.cancellation.http_request, switch (job.head_result) {
                .accessible => null,
                .unsupported, .invalid_link => .external_service,
                .network, .timeout => job.failureOrigin(.environment),
            });
            if (self.management.complete_download_fn(self.management.context, job.work.download.id, job.head_result)) |url| {
                const opened = self.openBrowser(url.slice(), job.work.download.version);
                self.management.browser_result_fn(self.management.context, opened);
            }
            job.destroy();
            self.download = null;
        };
        if (self.install) |job| if (job.finished.load(.acquire)) {
            job.join();
            if (job.work == .install) {
                const result: update.InstallResult = if (!job.cancellation.state.isSet()) job.install_result else .cancelled;
                self.management.complete_install_fn(self.management.context, job.work.install.id, result);
                self.recordPreparation(job.work.install.version, result, job.status, switch (result) {
                    .ready, .cancelled => null,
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
        const busy = self.engine_download_pending or self.engine_check != null or self.engine_status.state == .downloading or self.check != null or self.download != null or self.install != null;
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
        if (self.sdk_updates) macos_update.close();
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
    block_install: bool = false,
    block_check: bool = false,
    body: []const u8 = "{\"version\":\"0.2.8\",\"downloads\":{\"macos\":{\"arm64\":\"https://downloads.metask-ai.com/metawork/new.dmg?release=0.2.8\"}}}",
    installer_body: []const u8 = "installer",
    launched: usize = 0,
    launch_fails: bool = false,
    /// Below a test's temporary directory, so as long as the checkout path
    /// makes it.
    last_launch: [std.Io.Dir.max_path_bytes]u8 = undefined,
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
    fn engineInstall(context: *anyopaque, status: update.EngineInstall) void {
        owner(context).state.engineInstall(status);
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
        const self = owner(context);
        _ = self.requests.fetchAdd(1, .release);
        if (self.block_install) {
            while (!cancellation.state.isSet()) std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch return error.Cancelled;
            return error.Cancelled;
        }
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
            while (!cancellation.state.isSet()) std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch return error.Cancelled;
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
        return .{ .allocator = std.testing.allocator, .io = std.testing.io, .installer_directory = directory, .management = .{ .context = self, .start_fn = start, .next_check_fn = next, .begin_check_fn = beginCheck, .complete_check_fn = completeCheck, .begin_download_fn = beginDownload, .complete_download_fn = completeDownload, .browser_result_fn = browserResult, .cancel_download_fn = cancel, .engine_install_fn = engineInstall, .begin_install_fn = beginInstall, .complete_install_fn = completeInstall, .begin_launch_fn = beginLaunch, .launch_result_fn = launchResult, .stop_fn = stop }, .transport = .{ .context = self, .perform_fn = perform, .download_fn = download }, .host = .{ .context = self, .now_ns_fn = now, .wake_fn = wake, .start_timer_fn = arm, .cancel_timer_fn = disarm, .open_fn = open, .on_main_thread_fn = onMain }, .launcher = .{ .context = self, .launch_fn = launch } };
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

pub fn testDistributionBrowserDownload(start: fn (*Coordinator) void) !void {
    // A configured engine with a missing feed fails the check. An unconfigured
    // engine reports unsupported and would mask the regression via fallback.
    var backend: TestMacos = .{ .envelope = "<html>Not found</html>" };
    engine.configure(.{
        .feed_url = "https://example.com/{channel}/{target}",
        .public_keys = "11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=",
        .channels = &.{"stable"},
        .bundle_id = "dev.test",
        .version = "0.2.7",
        .target = "macos-aarch64",
        .backend = backend.backend(),
    });
    defer engine.configure(.{});
    var host = try TestHost.init();
    const windows = @import("builtin").os.tag == .windows;
    host.state.target = if (windows) .{ .os = .windows, .arch = .x64 } else .{ .os = .macos, .arch = .arm64 };
    host.body =
        \\{"version":"0.2.8","downloads":{
        \\"macos":{"arm64":"https://downloads.metask-ai.com/metawork/new.dmg"},
        \\"windows":{"x64":"https://downloads.metask-ai.com/metawork/new.exe"}}}
    ;
    var coordinator = host.coordinator();
    start(&coordinator);
    defer coordinator.shutdown();
    host.now_ms = update.Limits.initial_delay_ms;
    coordinator.onTimer();
    engine.join();
    try TestHost.settle(&coordinator);
    const view = host.state.view();
    try std.testing.expect(view.updateAvailable and view.downloadAvailable and !view.installAvailable);
    try std.testing.expectEqualStrings("0.2.8", view.latestVersion.?);
    try std.testing.expectEqual(1, host.requests.load(.acquire));
    try std.testing.expectEqual(0, host.opened);
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestDownload("0.2.8"));
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(2, host.requests.load(.acquire));
    try std.testing.expectEqual(1, host.opened);
    const expected_url = "https://downloads.metask-ai.com/metawork/" ++ (if (windows) "new.exe" else "new.dmg");
    try std.testing.expectEqualStrings(expected_url, host.last_url[0..host.last_url_len]);
}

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
    try records.expect(2, .@"update.handed_off", .info, .{ .version = null, .outcome = "opened", .origin = null });
    try records.expect(3, .@"update.download_checked", .info, .{ .result = "unsupported", .http_status = 405, .origin = "external_service" });
    try records.expect(4, .@"update.handed_off", .info, .{ .version = "0.2.8", .outcome = "opened", .origin = null });
    try records.expect(5, .@"update.download_checked", .info, .{ .result = "unsupported", .http_status = 501, .origin = "external_service" });
    try records.expect(6, .@"update.handed_off", .@"error", .{ .version = "0.2.8", .outcome = "failed", .origin = "environment" });
    try std.testing.expect(!coordinator.openWebsite());
    try records.expect(7, .@"update.handed_off", .@"error", .{ .version = null, .outcome = "failed", .origin = "environment" });
    coordinator.shutdown();
    try std.testing.expect(!coordinator.openWebsite());
    try std.testing.expectEqual(8, records.count);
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

test "updates cancel a Windows installer download and allow a later one" {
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
    try std.testing.expectEqual(Outcome.rejected, coordinator.cancelInstall("0.2.8"));
    host.block_install = true;
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestInstall("0.2.8"));
    try host.awaitRequests(1);
    try std.testing.expectEqual(update.InstallState.downloading, host.state.view().installState);
    try std.testing.expectEqual(Outcome.rejected, coordinator.cancelInstall("0.2.9"));
    try std.testing.expectEqual(Outcome.accepted, coordinator.cancelInstall("0.2.8"));
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(update.InstallState.idle, host.state.view().installState);
    try std.testing.expectEqual(update.InstallError.none, host.state.view().installError);
    try std.testing.expect(host.state.view().installAvailable);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "updates/metawork-0.2.8-setup.exe", .{}));

    host.block_install = false;
    try std.testing.expectEqual(Outcome.accepted, coordinator.requestInstall("0.2.8"));
    try TestHost.settle(&coordinator);
    try std.testing.expectEqual(update.InstallState.ready, host.state.view().installState);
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
    unsupported: ?engine.Unsupported = null,
    staged: bool = false,
    envelope: []const u8 = "",
    on_exit: usize = 0,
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
    fn eligibility(context: *anyopaque) ?engine.Unsupported {
        return get(context).unsupported;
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
    fn fetch(context: *anyopaque, _: []const u8, _: @import("native_sdk").updater.feed.UrlPolicy, buffer: []u8) engine.FetchError![]const u8 {
        const envelope = get(context).envelope;
        @memcpy(buffer[0..envelope.len], envelope);
        return buffer[0..envelope.len];
    }
    fn onExit(context: *anyopaque) void {
        get(context).on_exit += 1;
    }
    fn stage(context: *anyopaque, release: *const @import("native_sdk").updater.engine.Release, _: @import("native_sdk").updater.feed.UrlPolicy, progress: *engine.Progress) @import("native_sdk").updater.engine.StageError!void {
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
    fn backend(self: *TestMacos) engine.Backend {
        return .{ .context = self, .eligibility = eligibility, .staged_version = stagedVersion, .take_last_update = last, .fetch = fetch, .stage = stage, .discard = discard, .prepare_restart = restart, .install_on_exit = onExit };
    }
};

pub fn testInstallReceiptStartup(backend: engine.Backend, directory: []const u8, running: ?[]const u8) !log.testing.Records {
    var records: log.testing.Records = .{};
    if (running) |version| recordLastInstall(std.testing.io, backend, directory, version, records.sink());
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
            recordLastInstall(std.testing.io, backend.backend(), directory, "0.2.8", records.sink());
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
        var backend: TestMacos = .{ .receipt = receipt };
        var records: log.testing.Records = .{};
        recordLastInstall(std.testing.io, backend.backend(), directory, "0.2.8", records.sink());
        try std.testing.expectEqual(1, backend.receipt_reads);
        try std.testing.expectEqual(0, records.count);
    }
}

test "updates macOS engine checks a signed release, cancels automatic staging, retries and hands off once" {
    const sdk = @import("native_sdk");
    const pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic([_]u8{13} ** 32);
    var public_key: [44]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&public_key, &pair.public_key.toBytes());
    const payload =
        "{\"bundle_id\":\"dev.test\",\"version\":\"0.2.8\",\"channel\":\"stable\"," ++
        "\"target\":\"macos-aarch64\",\"archive_bytes\":100,\"sha256\":\"" ++ "a" ** 64 ++
        "\",\"archive_url\":\"https://downloads.metask-ai.com/metawork/app.zip\"}";
    const envelope = try sdk.updater.feed.testEnvelopeAlloc(std.testing.allocator, pair, payload);
    defer std.testing.allocator.free(envelope);
    for ([_]bool{ false, true }) |restart| {
        var backend: TestMacos = .{ .envelope = envelope, .block = true };
        engine.configure(.{ .feed_url = "https://example.com/{channel}/{target}", .public_keys = &public_key, .channels = &.{ "stable", "beta" }, .bundle_id = "dev.test", .version = "0.2.7", .target = "macos-aarch64", .backend = backend.backend() });
        defer engine.configure(.{});
        var host = try TestHost.init();
        var coordinator = host.coordinator();
        coordinator.sdk_updates = true;
        var records: log.testing.Records = .{ .only = .@"update.install_finished" };
        coordinator.log_sink = records.sink();
        coordinator.launcher.quit_fn = TestMacos.quit;
        coordinator.start(false);
        defer coordinator.shutdown();
        try std.testing.expectEqual(Outcome.accepted, coordinator.requestCheck());
        engine.join();
        coordinator.drain();
        // Exercise cancellation both before and after draining the downloading snapshot.
        if (restart) {
            coordinator.drain();
            try std.testing.expectEqual(update.InstallState.downloading, host.state.view().installState);
        }
        try std.testing.expectEqual(Outcome.rejected, coordinator.cancelInstall("0.2.9"));
        try std.testing.expectEqual(Outcome.accepted, coordinator.cancelInstall("0.2.8"));
        try std.testing.expectEqual(0, records.count);
        engine.join();
        coordinator.drain();
        try records.expect(0, .@"update.install_finished", .info, .{ .stage = "prepare", .result = "cancelled", .version = "0.2.8", .origin = null, .http_status = null });
        try std.testing.expectEqual(Outcome.unavailable, coordinator.cancelInstall("0.2.8"));
        coordinator.drain();
        try std.testing.expectEqual(1, records.count);
        try std.testing.expectEqual(update.InstallState.idle, host.state.view().installState);
        try std.testing.expect(host.state.view().installAvailable);
        backend.block = false;
        try std.testing.expectEqual(Outcome.accepted, coordinator.requestInstall("0.2.8"));
        engine.join();
        coordinator.drain();
        try std.testing.expectEqual(update.InstallState.ready, host.state.view().installState);
        try records.expect(1, .@"update.install_finished", .info, .{ .stage = "prepare", .result = "ready", .version = "0.2.8", .origin = null, .http_status = null });
        try std.testing.expectEqual(2, records.count);
        if (restart) {
            try std.testing.expectEqual(Outcome.rejected, coordinator.requestRestart("0.2.9"));
            try std.testing.expectEqual(Outcome.accepted, coordinator.requestRestart("0.2.8"));
            try std.testing.expectEqual(1, host.launched);
        }
        engine.finish();
        coordinator.shutdown();
        try std.testing.expectEqual(@intFromBool(restart), backend.restarts);
        try std.testing.expectEqual(@intFromBool(!restart), backend.on_exit);
        try std.testing.expectEqual(2, backend.stages);
    }
}

test "updates macOS falls back to the current architecture DMG on channel selection or an unsupported SDK callback" {
    const arm_dmg = "https://downloads.metask-ai.com/metawork/v0.2.13/metawork-0.2.13-macos-arm64.dmg";
    const intel_dmg = "https://downloads.metask-ai.com/metawork/v0.2.13/metawork-0.2.13-macos-x64.dmg";
    const manifest = "{\"version\":\"0.2.13\",\"downloads\":{\"macos\":{\"arm64\":\"" ++ arm_dmg ++ "\",\"x64\":\"" ++ intel_dmg ++ "\"}}}";
    const authorization = "state ready\ninstalled 0.2.7\nversion 0.2.8\nauthorization required\n";
    const unsupported = "state unsupported\nreason read_only\n";
    for ([_]enum { channel, initial_status, during_check, after_ready }{ .channel, .initial_status, .during_check, .after_ready }) |scenario| {
        var backend: TestMacos = .{
            .unsupported = if (scenario == .channel or scenario == .initial_status) .read_only else null,
            .staged = scenario == .after_ready,
        };
        engine.configure(.{
            .feed_url = "https://example.com/{channel}/{target}",
            .channels = &.{ "stable", "beta" },
            .public_keys = "11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=",
            .bundle_id = "dev.test",
            .version = "0.2.7",
            .target = "macos-aarch64",
            .backend = backend.backend(),
        });
        defer engine.configure(.{});
        var host = try TestHost.init();
        host.body = manifest;
        if (scenario == .initial_status) host.state.target.arch = .x64;
        var coordinator = host.coordinator();
        coordinator.sdk_updates = true;
        if (scenario == .channel) coordinator.channel = "beta";
        coordinator.start(true);
        defer coordinator.shutdown();
        switch (scenario) {
            .channel, .initial_status => {
                try std.testing.expectEqual(update.CheckState.unchecked, host.state.view().checkState);
                host.now_ms = update.Limits.initial_delay_ms;
                coordinator.onTimer();
            },
            .during_check => {
                try std.testing.expectEqual(Outcome.accepted, coordinator.requestCheck());
                engine.join();
                const id = host.state.check_id.?;
                try std.testing.expectEqual(engine.Posted.delivered, macos_update.testPostStatus(unsupported));
                coordinator.drain();
                try std.testing.expectEqual(id, host.state.sequence);
            },
            .after_ready => {
                try std.testing.expect(host.state.view().installAvailable);
                try std.testing.expectEqual(engine.Posted.delivered, macos_update.testPostStatus(authorization));
                coordinator.drain();
                try std.testing.expect(!backend.staged);
            },
        }
        try std.testing.expectEqual(engine.Posted.closed, macos_update.testPostStatus(unsupported));
        coordinator.drain();
        try TestHost.settle(&coordinator);
        try std.testing.expectEqual(engine.Posted.closed, macos_update.testPostStatus(authorization));
        coordinator.onTimer();
        try std.testing.expectEqual(1, host.requests.load(.acquire));
        const view = host.state.view();
        try std.testing.expect(view.updateAvailable and view.downloadAvailable and !view.installAvailable);
        try std.testing.expectEqualStrings("0.2.13", view.latestVersion.?);
        try std.testing.expectEqual(Outcome.rejected, coordinator.requestInstall("0.2.13"));
        try std.testing.expectEqual(Outcome.accepted, coordinator.requestDownload("0.2.13"));
        try TestHost.settle(&coordinator);
        try std.testing.expectEqual(2, host.requests.load(.acquire));
        try std.testing.expectEqual(1, host.opened);
        try std.testing.expectEqualStrings(if (host.state.target.arch == .arm64) arm_dmg else intel_dmg, host.last_url[0..host.last_url_len]);
    }
}

test "updates macOS keeps same-channel readiness and removes staged releases when selecting beta" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var backend: TestMacos = .{ .staged = true };
    engine.configure(.{
        .feed_url = "https://example.com/{channel}/{target}",
        .channels = &.{ "stable", "beta" },
        .state_dir = path,
        .public_keys = "11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=",
        .bundle_id = "dev.test",
        .version = "0.2.7",
        .target = "macos-aarch64",
        .backend = backend.backend(),
    });
    defer engine.configure(.{});
    try std.testing.expect(macos_update.selectChannel(.stable));
    try std.testing.expect(backend.staged);
    try std.testing.expect(macos_update.selectChannel(.beta));
    try std.testing.expect(!backend.staged);
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("beta", try tmp.dir.readFile(std.testing.io, "update-channel", &buffer));
    try std.testing.expectEqual(@as(usize, 1), backend.discards);
}
