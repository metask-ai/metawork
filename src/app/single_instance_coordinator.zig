//! Application lifecycle owner for process-wide single-instance coordination.

const std = @import("std");
const no_follow_file = @import("no_follow_file");
const protocol = @import("single_instance.zig");
const compat = @import("metawork_app_single_instance_compat");

const builtin = @import("builtin");
const product = @import("metawork_app_identity");

pub const Request = protocol.DecodedRequest;
pub const Status = protocol.Status;

pub const Target = struct {
    path_bytes: [protocol.max_path]u8 = undefined,
    path_len: usize,
    version_bytes: [protocol.max_version]u8 = undefined,
    version_len: usize,
    commit: [40]u8,
    stat: std.Io.File.Stat,

    pub fn init(io: std.Io, launch: protocol.LaunchIdentity) !Target {
        if (launch.build.kind != .distribution or launch.build.commit.len != 40 or
            launch.path.len > protocol.max_path or launch.build.version.len > protocol.max_version) return error.InvalidTarget;
        var target = Target{ .path_len = launch.path.len, .version_len = launch.build.version.len, .commit = launch.build.commit[0..40].*, .stat = try inspect(io, launch.path) };
        @memcpy(target.path_bytes[0..target.path_len], launch.path);
        @memcpy(target.version_bytes[0..target.version_len], launch.build.version);
        return target;
    }

    pub fn path(self: *const Target) []const u8 {
        return self.path_bytes[0..self.path_len];
    }
    pub fn version(self: *const Target) []const u8 {
        return self.version_bytes[0..self.version_len];
    }

    pub fn matches(self: *const Target, other: *const Target) bool {
        return std.mem.eql(u8, self.path(), other.path()) and std.mem.eql(u8, &self.commit, &other.commit) and
            std.mem.eql(u8, self.version(), other.version()) and sameFile(self.stat, other.stat);
    }

    pub fn recheck(self: *const Target, io: std.Io) !void {
        if (!sameFile(self.stat, try inspect(io, self.path()))) return error.TargetReplaced;
    }

    fn sameFile(a: std.Io.File.Stat, b: std.Io.File.Stat) bool {
        return a.inode == b.inode and a.size == b.size and a.mtime.nanoseconds == b.mtime.nanoseconds and a.ctime.nanoseconds == b.ctime.nanoseconds;
    }

    pub fn bundlePath(pathname: []const u8) ![]const u8 {
        return bundleUnder("/Applications", pathname);
    }

    fn bundleUnder(root: []const u8, pathname: []const u8) ![]const u8 {
        const suffix = "/Contents/MacOS/metawork";
        if (!std.mem.startsWith(u8, pathname, root) or pathname.len <= root.len or pathname[root.len] != '/' or !std.mem.endsWith(u8, pathname, suffix)) return error.InvalidTarget;
        const bundle = pathname[0 .. pathname.len - suffix.len];
        if (!std.mem.endsWith(u8, bundle, ".app")) return error.InvalidTarget;
        return bundle;
    }

    fn inspect(io: std.Io, pathname: []const u8) !std.Io.File.Stat {
        var root_buf: [protocol.max_path]u8 = undefined;
        const root = switch (builtin.os.tag) {
            .windows => try compat.platform.installRoot(product.bundle_id, &root_buf),
            .macos => "/Applications",
            else => return error.Unsupported,
        };
        return inspectUnder(io, root, pathname);
    }

    fn inspectUnder(io: std.Io, root: []const u8, pathname: []const u8) !std.Io.File.Stat {
        var buffer: [protocol.max_path]u8 = undefined;
        const bundle = switch (builtin.os.tag) {
            .macos => try bundleUnder(root, pathname),
            .windows => blk: {
                const expected = try std.fmt.bufPrint(&buffer, "{s}\\app\\bin\\metawork.exe", .{root});
                if (!std.ascii.eqlIgnoreCase(pathname, expected)) return error.InvalidTarget;
                break :blk "";
            },
            else => return error.Unsupported,
        };
        const file = try std.Io.Dir.openFileAbsolute(io, pathname, .{ .follow_symlinks = false });
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file) return error.InvalidTarget;
        const final = buffer[0..try file.realPath(io, &buffer)];
        if (builtin.os.tag == .windows) {
            if (!std.ascii.eqlIgnoreCase(final, pathname)) return error.InvalidTarget;
        } else {
            if (!std.mem.eql(u8, final, pathname) or stat.permissions.toMode() & 0o111 == 0) return error.InvalidTarget;
            if (!compat.platform.bundleMatches(bundle, product.bundle_id, "metawork")) return error.InvalidTarget;
        }
        return stat;
    }
};

pub fn currentPid() u32 {
    return if (builtin.os.tag == .windows) std.os.windows.GetCurrentProcessId() else @intCast(std.c.getpid());
}

// One bounded slot in the data root. Only its lease owner writes it. The
// nonce binds a waiting launch to the particular quit the user confirmed.
pub const SwitchTicket = [16]u8;
const ticket_name = ".metawork-instance.switch";

pub fn prepareTicket(io: std.Io, dir: std.Io.Dir) !SwitchTicket {
    var ticket: SwitchTicket = undefined;
    io.random(&ticket);
    var file = try dir.createFileAtomic(io, ticket_name, .{ .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600), .replace = true });
    defer file.deinit(io);
    try file.file.writePositionalAll(io, &ticket, 0);
    try file.replace(io);
    return ticket;
}

pub fn clearTicket(io: std.Io, dir: std.Io.Dir) void {
    dir.deleteFile(io, ticket_name) catch {};
}

pub fn commitTicket(io: std.Io, dir: std.Io.Dir) !void {
    const file = try no_follow_file.open(dir, io, ticket_name, .{ .mode = .write_only, .follow_symlinks = false });
    defer file.close(io);
    try file.writePositionalAll(io, "1", 16);
}

fn checkTicket(io: std.Io, dir: std.Io.Dir, ticket: SwitchTicket, committed: bool) !void {
    const file = no_follow_file.open(dir, io, ticket_name, .{ .follow_symlinks = false }) catch return error.SwitchCancelled;
    defer file.close(io);
    var bytes: [17]u8 = undefined;
    const n = try file.readPositionalAll(io, &bytes, 0);
    if (n < 16 or !std.mem.eql(u8, bytes[0..16], &ticket)) return error.SwitchCancelled;
    if (committed and (n != 17 or bytes[16] != '1')) return error.QuitNotCommitted;
}

const AfterExit = struct { pid: u32, ticket: ?SwitchTicket = null };

fn parseAfterExit(args: std.process.Args, allocator: std.mem.Allocator) !?AfterExit {
    var it = try args.iterateAllocator(allocator);
    defer it.deinit();
    _ = it.next();
    var previous: ?AfterExit = null;
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--after-exit")) {
            if (previous != null) return error.InvalidPreviousPid;
            const pid = try std.fmt.parseUnsigned(u32, it.next() orelse return error.InvalidPreviousPid, 10);
            if (pid == 0 or pid == currentPid() or pid > std.math.maxInt(i32)) return error.InvalidPreviousPid;
            previous = .{ .pid = pid };
        } else if (std.mem.eql(u8, arg, "--switch-ticket")) {
            if (previous == null or previous.?.ticket != null) return error.InvalidSwitchTicket;
            var ticket: SwitchTicket = undefined;
            const hex = it.next() orelse return error.InvalidSwitchTicket;
            if (hex.len != 2 * ticket.len) return error.InvalidSwitchTicket;
            _ = try std.fmt.hexToBytes(&ticket, hex);
            previous.?.ticket = ticket;
        }
    }
    return previous;
}

pub fn awaitPrevious(io: std.Io, allocator: std.mem.Allocator, args: std.process.Args, root: []const u8) !bool {
    const previous = try parseAfterExit(args, allocator) orelse return false;
    const dir = try std.Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    defer dir.close(io);
    try waitUntilExit(io, dir, previous, 15_000);
    return true;
}

fn waitUntilExit(io: std.Io, dir: std.Io.Dir, previous: AfterExit, timeout_ms: u32) !void {
    const end = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(timeout_ms) });
    const handle = if (builtin.os.tag == .windows) try compat.platform.previousProcess(previous.pid) else {};
    defer if (builtin.os.tag == .windows) compat.platform.closePrevious(handle);
    while (true) {
        if (previous.ticket) |ticket| try checkTicket(io, dir, ticket, false);
        const gone = if (builtin.os.tag == .windows) try compat.platform.hasExited(handle) else gone: {
            std.posix.kill(@intCast(previous.pid), @enumFromInt(0)) catch |err| switch (err) {
                error.ProcessNotFound => break :gone true,
                else => return error.CannotObservePreviousProcess,
            };
            break :gone false;
        };
        if (gone) break;
        if (std.Io.Clock.Timestamp.now(io, .awake).compare(.gte, end)) return error.PreviousInstanceStillRunning;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    if (previous.ticket) |ticket| try checkTicket(io, dir, ticket, true);
}

const handoff_attempts = 60;
const handoff_retry_interval_ms = 50;

/// A launch's whole budget for winning the lease or handing off: one
/// monotonic deadline shared by competition, connection and reply.
pub const Deadline = struct {
    io: std.Io,
    end: std.Io.Clock.Timestamp,

    pub fn init(io: std.Io) Deadline {
        return .{ .io = io, .end = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(3000) }) };
    }
    pub fn remaining(self: Deadline) u32 {
        return @intCast(std.math.clamp(self.end.durationFromNow(self.io).raw.toMilliseconds(), 0, 3000));
    }
    fn transport(self: Deadline) compat.Until {
        return .{ .io = self.io, .end = self.end };
    }
};

/// Why a launch did not run as the primary, as the person who started it
/// is told before the Native runtime exists.
pub const Failure = enum {
    startup_failed,
    older_version_running,
    development_occupied,
    after_exit_timeout,
    interaction_required,
    invalid_target,
    incompatible,
    primary_unresponsive,
    rejected,
    data_move_failed,
};

pub const failure_messages = struct {
    pub const startup_failed =
        "MetaWork could not start. Try again. If the problem continues, check the application log.";
    pub const incompatible =
        "Another MetaWork version is already running. Quit it before opening this version.";
    pub const primary_unresponsive =
        "MetaWork is already running but could not be activated. Return to the running app or quit it and try again.";
    pub const rejected =
        "MetaWork is already running and rejected this launch request.";
};

pub fn failureMessage(failure: Failure, chinese: bool) [:0]const u8 {
    if (chinese) return switch (failure) {
        .invalid_target => "只能切换到已安装的 MetaWork。请先退出正在运行的版本，再打开此版本。",
        .interaction_required => "切换版本需要在主窗口中确认。",
        .older_version_running => "另一个较旧版本的 MetaWork 正在运行。请先从托盘退出它，再打开这个版本。",
        .after_exit_timeout => "旧版本还没有退出。请退出旧版本，再打开 MetaWork。",
        .development_occupied => "请先退出正在运行的 MetaWork，再启动开发版。",
        .startup_failed => "MetaWork 启动失败。请重试，或查看应用日志。",
        .primary_unresponsive => "正在运行的 MetaWork 没有响应。请返回该窗口，或退出后重试。",
        .rejected => "正在运行的 MetaWork 拒绝了此次启动。请先退出该版本，再重试。",
        .incompatible => "正在运行的 MetaWork 协议不兼容。请先退出该版本。",
        .data_move_failed => "MetaWork 没能把旧版本的数据移到新位置，数据仍在原处。请确认 ~/Library/Application Support 下的 MetaWork 文件夹可以访问，然后重新打开 MetaWork。",
    };
    return switch (failure) {
        .invalid_target => "Only an installed MetaWork can be a switch target. Quit the running app before opening this build.",
        .interaction_required => "Switching versions requires confirmation in the main window.",
        .older_version_running => "An older version of MetaWork is running. Quit it from the tray before opening this version.",
        .after_exit_timeout => "The previous version has not exited. Quit it before opening MetaWork again.",
        .development_occupied => "Quit the running MetaWork before starting the development build.",
        .startup_failed => failure_messages.startup_failed,
        .incompatible => failure_messages.incompatible,
        .primary_unresponsive => failure_messages.primary_unresponsive,
        .rejected => failure_messages.rejected,
        .data_move_failed => "MetaWork could not move the earlier version's data to its new location; the data is where it was. Check that the MetaWork folder in ~/Library/Application Support can be opened, then open MetaWork again.",
    };
}

pub const LaunchReport = struct {
    stage: enum { startup, startup_migration, lease, encode, connect, reply, after_exit } = .startup,
    result: enum { activated, switch_prompted, primary_unresponsive, failed } = .failed,
    attempts: usize = 0,
    failure: ?Failure = null,
    detail: ?anyerror = null,
    reply_storage: [compat.max_transport_response_bytes]u8 = undefined,
    reply_len: usize = 0,

    pub fn peer(self: *const LaunchReport) ?protocol.Reply {
        return protocol.decodeResponse(self.reply_storage[0..self.reply_len]) catch null;
    }

    fn fail(self: *LaunchReport, reason: Failure) CoordinateError {
        self.failure = reason;
        self.result = if (reason == .primary_unresponsive) .primary_unresponsive else .failed;
        return error.ActivationFailed;
    }

    pub fn showFailure(self: *const LaunchReport, chinese: bool) void {
        compat.showLaunchFailure(failureMessage(self.failure orelse .startup_failed, chinese));
    }
};

pub const Disposition = enum { primary, secondary };

/// The lock file in the canonical data root. Whoever holds it exclusively is
/// the primary; the OS releases it with the process, so a crash leaves
/// nothing to clean up. Endpoints, PID files and process names grant nothing.
pub const lock_file_name = ".metawork-instance.lock";

pub const LeaseResult = union(enum) {
    acquired: Lease,
    occupied,
};

pub const Lease = struct {
    io: std.Io,
    dir: std.Io.Dir,
    file: std.Io.File,

    pub fn deinit(self: *Lease) void {
        self.file.close(self.io);
        self.dir.close(self.io);
        self.* = undefined;
    }
};

pub fn tryAcquireLease(io: std.Io, canonical_data_root: []const u8) !LeaseResult {
    if (!std.fs.path.isAbsolute(canonical_data_root)) return error.InvalidDataRoot;
    const dir = std.Io.Dir.openDirAbsolute(io, canonical_data_root, .{
        .follow_symlinks = false,
    }) catch return error.DataRootUnavailable;
    errdefer dir.close(io);
    const file = openOrCreateLock(io, dir) catch |err| switch (err) {
        error.WouldBlock => return .occupied,
        else => return error.LeaseUnavailable,
    };
    return .{ .acquired = .{ .io = io, .dir = dir, .file = file } };
}

fn openOrCreateLock(io: std.Io, dir: std.Io.Dir) !std.Io.File {
    const existing = dir.openFile(io, lock_file_name, .{
        .mode = .read_write,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (existing) |file| return file;
    return dir.createFile(io, lock_file_name, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = privateFilePermissions(),
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.PathAlreadyExists => return dir.openFile(io, lock_file_name, .{
            .mode = .read_write,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .follow_symlinks = false,
            .resolve_beneath = true,
        }),
        else => return err,
    };
}

fn privateFilePermissions() std.Io.File.Permissions {
    return if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
}

/// The data-root lease on a directory that is not the data root yet, for a
/// startup step that must exclude every other instance while it makes the
/// directory the data root. The lock file moves with the directory, so the
/// step releases this lease before the Coordinator takes the data root's.
pub const DirectoryLease = struct {
    inner: Lease,

    pub fn release(self: *DirectoryLease) void {
        self.inner.deinit();
        self.* = undefined;
    }
};

/// Null when another process holds the lease on `canonical_root`.
pub fn tryLeaseDirectory(io: std.Io, canonical_root: []const u8) !?DirectoryLease {
    return switch (try tryAcquireLease(io, canonical_root)) {
        .acquired => |lease| .{ .inner = lease },
        .occupied => null,
    };
}

/// Why a launch stopped before single-instance arbitration.
pub const EarlyFailure = enum { older_version_running, data_move_failed };

/// Records a launch a startup migration stopped, for its log line and its
/// prompt (`LaunchReport.showFailure`).
pub fn stopBeforeArbitration(report: *LaunchReport, failure: EarlyFailure, detail: ?anyerror) void {
    report.stage = .startup_migration;
    report.failure = switch (failure) {
        .older_version_running => .older_version_running,
        .data_move_failed => .data_move_failed,
    };
    report.detail = detail;
}

pub const CoordinateError = error{
    ActivationFailed,
    ArgumentsUnavailable,
    DevelopmentInstanceAlreadyRunning,
} || protocol.EncodeError || std.mem.Allocator.Error ||
    std.process.CurrentPathError || std.process.Args.Iterator.InitError;

/// `init` must run on the final stable address because the listener retains a
/// pointer to the Application-owned activation queue.
pub const Coordinator = struct {
    queue: protocol.ActivationQueue,
    lease: Lease,
    server: compat.Server,
    started: bool = false,

    pub fn init(
        self: *Coordinator,
        io: std.Io,
        allocator: std.mem.Allocator,
        args: std.process.Args,
        canonical_data_root: []const u8,
        artifact_identity: []const u8,
        interactive: bool,
        require_primary: bool,
        report: *LaunchReport,
    ) CoordinateError!Disposition {
        report.stage = .lease;
        const identity = protocol.Identity.init(artifact_identity, canonical_data_root);
        var lease = switch (tryAcquireLease(io, canonical_data_root) catch {
            return report.fail(.startup_failed);
        }) {
            .acquired => |value| value,
            .occupied => if (require_primary) {
                report.failure = .development_occupied;
                return error.DevelopmentInstanceAlreadyRunning;
            } else switch (try forwardOrFail(
                io,
                allocator,
                args,
                canonical_data_root,
                identity,
                interactive,
                report,
            )) {
                .secondary => return .secondary,
                .acquired => |value| value,
            },
        };
        errdefer lease.deinit();

        self.* = .{
            .queue = protocol.ActivationQueue.init(io, identity),
            .lease = lease,
            .server = undefined,
        };
        self.server = compat.Server.init(allocator, canonical_data_root, .{
            .state = &self.queue,
            .handle_fn = handleActivation,
        }) catch return report.fail(.startup_failed);
        self.started = true;
        return .primary;
    }

    /// The lease file itself, for the Application-owned startup and exit
    /// marker. Valid only while this Coordinator is started: `deinit` closes
    /// it with the lease.
    pub fn leaseFile(self: *const Coordinator) std.Io.File {
        std.debug.assert(self.started);
        return self.lease.file;
    }

    pub fn bindWakeAndDrain(self: *Coordinator, notifier: protocol.Notifier) bool {
        if (!self.started) return false;
        return self.queue.bindWakeAndDrain(notifier);
    }

    pub fn stopIngress(self: *Coordinator) void {
        if (!self.started) return;
        self.queue.stop();
        self.server.stop();
    }

    pub fn deinit(self: *Coordinator) void {
        if (!self.started) return;
        self.stopIngress();
        self.server.deinit();
        self.lease.deinit();
        self.started = false;
    }
};

fn handleActivation(state: *anyopaque, request: []const u8, response: []u8) usize {
    const queue: *protocol.ActivationQueue = @ptrCast(@alignCast(state));
    if (response.len < protocol.response_frame_bytes) return 0;
    const output: *[protocol.response_frame_bytes]u8 =
        response[0..protocol.response_frame_bytes];
    return protocol.encodeResponse(output, queue.accept(request)).len;
}

const ExistingResult = union(enum) {
    secondary,
    acquired: Lease,
};

fn forwardOrFail(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: std.process.Args,
    canonical_data_root: []const u8,
    identity: protocol.Identity,
    interactive: bool,
    report: *LaunchReport,
) CoordinateError!ExistingResult {
    report.stage = .encode;
    var iterator = try args.iterateAllocator(allocator);
    defer iterator.deinit();
    var argument_storage: [protocol.max_args][]const u8 = undefined;
    var argument_count: usize = 0;
    while (iterator.next()) |argument| {
        if (argument_count == argument_storage.len) return error.TooManyArguments;
        argument_storage[argument_count] = argument;
        argument_count += 1;
    }
    var cwd_storage: [protocol.max_cwd_bytes]u8 = undefined;
    const cwd_len = std.process.currentPath(io, &cwd_storage) catch
        return error.ArgumentsUnavailable;
    var request_storage: [protocol.max_frame_bytes]u8 = undefined;
    var exe_storage: [protocol.max_path]u8 = undefined;
    const exe_len = std.process.executablePath(io, &exe_storage) catch return error.ArgumentsUnavailable;
    const request = try protocol.encodeRequest(
        &request_storage,
        identity,
        cwd_storage[0..cwd_len],
        argument_storage[0..argument_count],
        .{ .path = exe_storage[0..exe_len], .interactive = interactive, .expires_at_ns = @intCast(Deadline.init(io).end.raw.nanoseconds) },
    );
    return competeForOwnership(
        io,
        allocator,
        canonical_data_root,
        request,
        report,
    );
}

fn competeForOwnership(
    io: std.Io,
    allocator: std.mem.Allocator,
    canonical_data_root: []const u8,
    request: []const u8,
    report: *LaunchReport,
) CoordinateError!ExistingResult {
    const deadline = Deadline.init(io);
    competition: for (0..handoff_attempts) |attempt| {
        if (deadline.remaining() == 0) break :competition;
        report.stage = .connect;
        report.reply_len = 0;
        report.attempts += 1;
        switch (tryAcquireLease(io, canonical_data_root) catch {
            return report.fail(.startup_failed);
        }) {
            .occupied => {},
            .acquired => |lease| return .{ .acquired = lease },
        }

        const response_len = compat.forward(
            allocator,
            canonical_data_root,
            request,
            &report.reply_storage,
            deadline.transport(),
        ) catch |err| {
            report.detail = err;
            switch (err) {
                error.EndpointUnavailable => {
                    if (attempt + 1 == handoff_attempts) break :competition;
                    io.sleep(.fromMilliseconds(handoff_retry_interval_ms), .awake) catch
                        return report.fail(.primary_unresponsive);
                    continue :competition;
                },
                error.InvalidFrame => {
                    report.stage = .reply;
                    return report.fail(.incompatible);
                },
                error.ResponseTimeout => {
                    report.stage = .reply;
                    return report.fail(.primary_unresponsive);
                },
                else => return report.fail(.startup_failed),
            }
        };
        report.detail = null;
        report.stage = .reply;
        report.reply_len = response_len;
        const status = protocol.decodeResponse(report.reply_storage[0..report.reply_len]) catch |err| {
            report.detail = err;
            return report.fail(.incompatible);
        };
        switch (status.status) {
            .accepted, .switch_prompted => {
                report.result = if (status.status == .accepted) .activated else .switch_prompted;
                return .secondary;
            },
            .unresponsive => return report.fail(.primary_unresponsive),
            .incompatible, .unsupported_revision, .identity_mismatch => return report.fail(.incompatible),
            .interaction_required => return report.fail(.interaction_required),
            .invalid_target => return report.fail(.invalid_target),
            .busy, .rejected, .invalid_request => return report.fail(.rejected),
            .stopping => {
                if (attempt + 1 == handoff_attempts) break :competition;
                io.sleep(.fromMilliseconds(handoff_retry_interval_ms), .awake) catch
                    return report.fail(.primary_unresponsive);
            },
        }
    }
    return report.fail(.primary_unresponsive);
}

const DelayedLeaseRelease = struct {
    io: std.Io,
    lease: *Lease,

    fn run(self: *@This()) void {
        self.io.sleep(.fromMilliseconds(100), .awake) catch return;
        self.lease.deinit();
    }
};

const DelayedEndpoint = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    queue: *protocol.ActivationQueue,
    server: ?compat.Server = null,

    fn run(self: *@This()) void {
        self.io.sleep(.fromMilliseconds(100), .awake) catch return;
        self.server = compat.Server.init(self.allocator, self.root, .{
            .state = self.queue,
            .handle_fn = handleActivation,
        }) catch null;
    }
};

test "single-instance coordinator reacquires a lease after ingress closes" {
    var report: LaunchReport = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);
    var held = switch (try tryAcquireLease(std.testing.io, root)) {
        .acquired => |lease| lease,
        .occupied => return error.UnexpectedOccupiedLease,
    };
    var delayed = DelayedLeaseRelease{ .io = std.testing.io, .lease = &held };
    const thread = try std.Thread.spawn(.{}, DelayedLeaseRelease.run, .{&delayed});
    defer thread.join();

    const identity = protocol.Identity.init("development", root);
    var request_storage: [protocol.max_frame_bytes]u8 = undefined;
    const request = try protocol.encodeRequest(&request_storage, identity, root, &.{"metawork"}, .{ .path = test_executable });
    var acquired = switch (try competeForOwnership(
        std.testing.io,
        std.testing.allocator,
        root,
        request,
        &report,
    )) {
        .acquired => |lease| lease,
        .secondary => return error.UnexpectedSecondary,
    };
    acquired.deinit();
}

test "single-instance coordinator development startup rejects an existing owner without activation" {
    var report: LaunchReport = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var held = switch (try tryAcquireLease(std.testing.io, root)) {
        .acquired => |lease| lease,
        .occupied => return error.UnexpectedOccupiedLease,
    };
    defer held.deinit();
    var coordinator: Coordinator = undefined;
    try std.testing.expectError(error.DevelopmentInstanceAlreadyRunning, coordinator.init(
        std.testing.io,
        std.testing.allocator,
        .{ .vector = &.{} },
        root,
        "development",
        false,
        true,
        &report,
    ));
}

test "single-instance coordinator forwards after a cold-start endpoint appears" {
    var report: LaunchReport = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);
    var held = switch (try tryAcquireLease(std.testing.io, root)) {
        .acquired => |lease| lease,
        .occupied => return error.UnexpectedOccupiedLease,
    };
    defer held.deinit();
    const identity = protocol.Identity.init("development", root);
    var queue = protocol.ActivationQueue.init(std.testing.io, identity);
    try std.testing.expect(!queue.bindWakeAndDrain(.{
        .context = &queue,
        .notify_fn = protocol.TestConsumer.wake,
    }));
    var delayed = DelayedEndpoint{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .root = root,
        .queue = &queue,
    };
    const thread = try std.Thread.spawn(.{}, DelayedEndpoint.run, .{&delayed});
    defer {
        thread.join();
        if (delayed.server) |*server| server.deinit();
    }

    var request_storage: [protocol.max_frame_bytes]u8 = undefined;
    const request = try protocol.encodeRequest(&request_storage, identity, root, &.{"metawork"}, .{ .path = test_executable });
    try std.testing.expect((try competeForOwnership(
        std.testing.io,
        std.testing.allocator,
        root,
        request,
        &report,
    )) == .secondary);
}

test "single-instance coordinator fails closed while an owner stays unreachable" {
    var report: LaunchReport = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);
    var held = switch (try tryAcquireLease(std.testing.io, root)) {
        .acquired => |lease| lease,
        .occupied => return error.UnexpectedOccupiedLease,
    };
    defer held.deinit();
    const identity = protocol.Identity.init("development", root);
    var request_storage: [protocol.max_frame_bytes]u8 = undefined;
    const request = try protocol.encodeRequest(&request_storage, identity, root, &.{"metawork"}, .{ .path = test_executable });
    try std.testing.expectError(
        error.ActivationFailed,
        competeForOwnership(
            std.testing.io,
            std.testing.allocator,
            root,
            request,
            &report,
        ),
    );
}

const WakeTransportTest = struct {
    var calls: std.atomic.Value(usize) = .init(0);
    var fail: std.atomic.Value(bool) = .init(true);
    var hold: std.atomic.Value(bool) = .init(false);
    var entered: std.atomic.Value(bool) = .init(false);

    fn wake(_: ?*anyopaque) anyerror!void {
        _ = calls.fetchAdd(1, .monotonic);
        entered.store(true, .release);
        while (hold.load(.acquire)) std.Thread.yield() catch {};
        if (fail.load(.acquire)) return error.InjectedWakeFailure;
    }

    fn forward(root: []const u8, request: []const u8) !protocol.Status {
        var response: [compat.max_transport_response_bytes]u8 = undefined;
        // Like the real handoff caller, wait only for an unconnected endpoint.
        // A previous response can arrive before the listener has rearmed its
        // next accept. Connected transport or protocol failures are final.
        for (0..handoff_attempts) |attempt| {
            const length = compat.forward(std.heap.c_allocator, root, request, &response, Deadline.init(std.testing.io).transport()) catch |err| {
                if (err != error.EndpointUnavailable or attempt + 1 == handoff_attempts) return err;
                try std.testing.io.sleep(.fromMilliseconds(handoff_retry_interval_ms), .awake);
                continue;
            };
            return (try protocol.decodeResponse(response[0..length])).status;
        }
        unreachable;
    }

    const Forward = struct {
        root: []const u8,
        request: []const u8,
        result: anyerror!protocol.Status = error.NotRun,
        fn run(self: *@This()) void {
            self.result = forward(self.root, self.request);
        }
    };
    const Stop = struct {
        coordinator: *Coordinator,
        completed: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            self.coordinator.stopIngress();
            self.completed.store(true, .release);
        }
    };
};

test "single-instance coordinator reports SDK wake failure over real transport and joins before teardown" {
    var report: LaunchReport = .{};
    const T = WakeTransportTest;
    const native_sdk = @import("native_sdk");
    const platform = @import("platform.zig");
    T.calls.store(0, .monotonic);
    T.fail.store(true, .release);
    T.hold.store(false, .release);
    T.entered.store(false, .release);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const harness = try native_sdk.TestHarness().create(std.testing.allocator, .{});
    defer harness.destroy(std.testing.allocator);
    harness.runtime.options.platform.services.wake_fn = T.wake;
    var adapter = platform.Adapter.init(std.testing.io, std.Thread.getCurrentId());
    var coordinator: Coordinator = undefined;
    try std.testing.expectEqual(Disposition.primary, try coordinator.init(std.testing.io, std.testing.allocator, .{ .vector = &.{} }, root, "wake-test", false, false, &report));
    // Declare platform cleanup first: ingress must join before services clear.
    defer adapter.stop(&harness.runtime);
    defer coordinator.deinit();
    const identity = protocol.Identity.init("wake-test", root);
    var storage: [protocol.max_frame_bytes]u8 = undefined;
    const request = try protocol.encodeRequest(&storage, identity, root, &.{"metawork"}, .{ .path = test_executable });
    var cold: T.Forward = .{ .root = root, .request = request };
    const cold_thread = try std.Thread.spawn(.{}, T.Forward.run, .{&cold});
    while (true) {
        coordinator.queue.mutex.lockUncancelable(std.testing.io);
        const pending = coordinator.queue.pending != null;
        coordinator.queue.mutex.unlock(std.testing.io);
        if (pending) break;
        std.Thread.yield() catch {};
    }
    try std.testing.expectEqual(@as(usize, 0), T.calls.load(.monotonic));
    try adapter.start(&harness.runtime);
    try std.testing.expect(coordinator.bindWakeAndDrain(.{ .context = &adapter, .notify_fn = platform.Adapter.notifyMainLoop }));
    coordinator.queue.dispatch({}, protocol.TestConsumer.accept);
    cold_thread.join();
    try std.testing.expectEqual(protocol.Status.accepted, try cold.result);
    try std.testing.expectEqual(protocol.Status.rejected, try T.forward(root, request));
    try std.testing.expectEqual(@as(usize, 1), T.calls.load(.monotonic));

    T.fail.store(true, .release);
    T.hold.store(true, .release);
    T.entered.store(false, .release);
    var forward: T.Forward = .{ .root = root, .request = request };
    {
        const forward_thread = try std.Thread.spawn(.{}, T.Forward.run, .{&forward});
        defer forward_thread.join();
        defer T.hold.store(false, .release);
        while (!T.entered.load(.acquire)) std.Thread.yield() catch {};
        var stop: T.Stop = .{ .coordinator = &coordinator };
        {
            const stop_thread = try std.Thread.spawn(.{}, T.Stop.run, .{&stop});
            defer stop_thread.join();
            defer T.hold.store(false, .release);
            while (true) {
                coordinator.queue.mutex.lockUncancelable(std.testing.io);
                const stopping = coordinator.queue.stopping;
                coordinator.queue.mutex.unlock(std.testing.io);
                if (stopping) break;
                std.Thread.yield() catch {};
            }
            // Queue.stop precedes transport cancellation. Keep the callback
            // held until stop has reached join, so this test observes callback
            // lifetime rather than racing cancellation against response I/O.
            if (@import("builtin").os.tag == .windows) {
                while (!coordinator.server.joiningForTest()) std.Thread.yield() catch {};
            }
            try std.testing.expect(!stop.completed.load(.acquire));
            try std.testing.expect(adapter.services() != null);
        }
    }
    // stopIngress has joined the callback; the transport response is now fixed.
    try std.testing.expectEqual(protocol.Status.stopping, try forward.result);
    try std.testing.expect(coordinator.queue.pending == null);
}

const test_executable = if (@import("builtin").os.tag == .windows) "C:/MetaWork/metawork.exe" else "/Applications/MetaWork.app/Contents/MacOS/metawork";

test "single-instance coordinator answers a peer of another protocol revision as incompatible" {
    const Other = struct {
        fn answer(_: *anyopaque, request: []const u8, output: []u8) usize {
            if (!std.mem.startsWith(u8, request, "MWACTV01\x02\x00")) return 0;
            // A well-formed reply header from a revision this build does not speak.
            const bytes = "MWACK001\x03\x00\x03\x00";
            @memcpy(output[0..bytes.len], bytes);
            return bytes.len;
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var lease = (try tryAcquireLease(io, root)).acquired;
    defer lease.deinit();
    var unused: u8 = 0;
    var server = try compat.Server.init(std.testing.allocator, root, .{ .state = &unused, .handle_fn = Other.answer });
    defer server.deinit();
    var buffer: [protocol.max_frame_bytes]u8 = undefined;
    const request = try protocol.encodeRequest(&buffer, .init("bundle", root), "/", &.{}, .{ .path = test_executable });
    var report: LaunchReport = .{};
    try std.testing.expectError(error.ActivationFailed, competeForOwnership(io, std.testing.allocator, root, request, &report));
    try std.testing.expectEqual(.failed, report.result);
    try std.testing.expectEqual(Failure.incompatible, report.failure.?);
    try std.testing.expect(report.peer() == null);
    try std.testing.expectEqual(1, report.attempts);
    try std.testing.expect((try tryAcquireLease(io, root)) == .occupied);
}

test "single-instance failure text keeps startup apart from an existing primary" {
    try std.testing.expectEqualStrings(failure_messages.startup_failed, failureMessage(.startup_failed, false));
    try std.testing.expectEqualStrings(failure_messages.primary_unresponsive, failureMessage(.primary_unresponsive, false));
    try std.testing.expect(std.mem.indexOf(u8, failureMessage(.startup_failed, false), "already running") == null);
    var report: LaunchReport = .{};
    stopBeforeArbitration(&report, .older_version_running, null);
    try std.testing.expectEqual(Failure.older_version_running, report.failure.?);
    try std.testing.expectEqual(.failed, report.result);
}

test "single-instance data-root lease rejects a second writer and recovers after close" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var first = switch (try tryAcquireLease(std.testing.io, root)) {
        .acquired => |lease| lease,
        .occupied => return error.UnexpectedOccupiedLease,
    };
    try std.testing.expect((try tryAcquireLease(std.testing.io, root)) == .occupied);
    first.deinit();
    var second = switch (try tryAcquireLease(std.testing.io, root)) {
        .acquired => |lease| lease,
        .occupied => return error.UnexpectedOccupiedLease,
    };
    second.deinit();
}

test "single-instance coordinator binds a relaunch to a committed quit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try prepareTicket(io, tmp.dir);
    try checkTicket(io, tmp.dir, first, false);
    try std.testing.expectError(error.QuitNotCommitted, checkTicket(io, tmp.dir, first, true));
    clearTicket(io, tmp.dir);
    try std.testing.expectError(error.SwitchCancelled, checkTicket(io, tmp.dir, first, false));
    const second = try prepareTicket(io, tmp.dir);
    try commitTicket(io, tmp.dir);
    try checkTicket(io, tmp.dir, second, true);
    try std.testing.expectError(error.SwitchCancelled, checkTicket(io, tmp.dir, first, true));
}

test "single-instance coordinator rejects an executable outside the installation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const name = if (builtin.os.tag == .windows) "metawork.exe" else "metawork";
    const file = try tmp.dir.createFile(io, name, .{});
    file.close(io);
    const path = try tmp.dir.realPathFileAlloc(io, name, std.testing.allocator);
    defer std.testing.allocator.free(path);
    const launch: protocol.LaunchIdentity = .{ .build = .{ .kind = .distribution, .commit = "2" ** 40 }, .path = path };
    if (Target.init(io, launch)) |_| return error.AcceptedOutsideInstallation else |_| {}
    try std.testing.expectError(error.InvalidTarget, Target.init(io, .{ .path = path }));
    try std.testing.expectError(error.InvalidTarget, Target.bundlePath("/Applications-copy/MetaWork.app/Contents/MacOS/metawork"));
    try std.testing.expectError(error.InvalidTarget, Target.bundlePath("/Applications/MetaWork.app/Contents/MacOS/other"));
}

test "single-instance coordinator times out on a live PID and honors cancellation before lease competition" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const previous: AfterExit = .{ .pid = currentPid() };
    try std.testing.expectError(error.PreviousInstanceStillRunning, waitUntilExit(io, tmp.dir, previous, 5));
    const ticket = try prepareTicket(io, tmp.dir);
    clearTicket(io, tmp.dir);
    try std.testing.expectError(error.SwitchCancelled, waitUntilExit(io, tmp.dir, .{ .pid = previous.pid, .ticket = ticket }, 3000));
}

test "single-instance installation rechecks the file and bundle the user confirmed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const mac = builtin.os.tag == .macos;
    const directory = if (mac) "MetaWork.app/Contents/MacOS" else "app/bin";
    try tmp.dir.createDirPath(io, directory);
    const name = if (mac) "MetaWork.app/Contents/MacOS/metawork" else "app/bin/metawork.exe";
    const file = try tmp.dir.createFile(io, name, .{ .permissions = if (mac) .fromMode(0o700) else .default_file });
    file.close(io);
    const plist = "MetaWork.app/Contents/Info.plist";
    if (mac) {
        const info = "<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>" ++ product.bundle_id ++ "</string><key>CFBundleExecutable</key><string>metawork</string></dict></plist>";
        try tmp.dir.writeFile(io, .{ .sub_path = plist, .data = info });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try tmp.dir.realPathFileAlloc(io, name, std.testing.allocator);
    defer std.testing.allocator.free(path);
    const confirmed = try Target.inspectUnder(io, root, path);
    try std.testing.expect(Target.sameFile(confirmed, try Target.inspectUnder(io, root, path)));
    const updated = try tmp.dir.openFile(io, name, .{ .mode = .write_only });
    try updated.writePositionalAll(io, "updated", 0);
    updated.close(io);
    try std.testing.expect(!Target.sameFile(confirmed, try Target.inspectUnder(io, root, path)));
    if (mac) {
        try tmp.dir.createDir(io, "install", .default_dir);
        try tmp.dir.symLink(io, "../MetaWork.app", "install/MetaWork.app", .{ .is_directory = true });
        const install = try std.fs.path.join(std.testing.allocator, &.{ root, "install" });
        defer std.testing.allocator.free(install);
        const linked = try std.fs.path.join(std.testing.allocator, &.{ install, name });
        defer std.testing.allocator.free(linked);
        try std.testing.expectError(error.InvalidTarget, Target.inspectUnder(io, install, linked));
        try tmp.dir.writeFile(io, .{ .sub_path = plist, .data = "<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>other.app</string></dict></plist>" });
        try std.testing.expectError(error.InvalidTarget, Target.inspectUnder(io, root, path));
    }
}
