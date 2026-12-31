//! The UI half's view of the execution process: start it, agree on identity,
//! and get rid of it again.
//!
//! The child is this same executable, started with `mode_flag`. One binary
//! means the two halves cannot hold different ABI constants, a different
//! AgentCore manifest digest or a different frame protocol by construction,
//! and it leaves the installer and the macOS signature untouched. The identity
//! exchange is still mandatory, because the two skews that happen in practice
//! -- an upgrade that leaves the previous execution process running, and two
//! installs sharing one data directory -- produce a peer built from different
//! sources even though the file on disk is one binary.
//!
//! The link is a pair of anonymous pipes the child inherits. It is deliberately
//! not a socket and not a named pipe: credentials cross this channel, and an
//! inherited pipe has no name for anything else on the machine to connect to.
//! `stderr` is left alone so the child's crash text and logs still go where
//! they go today.
//!
//! What this module does not do: forward port calls. The vtables that do that,
//! and the Runtime that answers them, arrive with the step that moves the
//! Runtime. This is the process and the handshake, which everything else needs
//! first.

const builtin = @import("builtin");
const std = @import("std");

const agent_link = @import("metawork_agent_link");
const process_spawn = @import("app_process_spawn");

pub const mode_flag = "--execution-host";

/// How long a graceful stop waits, counted from the moment it begins, before
/// the child is killed. Closing our write end gives the child end-of-stream,
/// which is its own exit signal, so this bound is only reached by a child
/// that is already wedged.
pub const stop_grace_ms: u64 = 5_000;

pub const CoreState = struct {
    /// AgentCore's own directory, absolute.
    directory: []const u8,

    fn prepare(self: CoreState, io: std.Io) !void {
        if (!std.fs.path.isAbsolute(self.directory)) return error.InvalidStateDirectory;
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, self.directory, .{
            .open_options = .{ .follow_symlinks = false },
            .permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700),
        });
        defer dir.close(io);

        if (builtin.os.tag != .windows) try dir.setPermissions(io, .fromMode(0o700));

        // This file is product configuration. Replace it atomically even on a
        // respawn so a stale or edited Core table cannot override Host limits.
        var table = try dir.createFileAtomic(io, "models.toml", .{
            .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
            .replace = true,
        });
        defer table.deinit(io);
        try table.file.writePositionalAll(io, "# Intentionally empty: use host model declarations and protocol defaults.\n", 0);
        try table.replace(io);
    }
};

pub const StartFailure = union(enum) {
    /// The executable's own path could not be resolved, so there is nothing to
    /// start. Never guessed from `argv[0]`.
    executable_unknown,
    spawn_failed,
    /// The pipes were not created, which only happens if the spawn options and
    /// this code disagree.
    link_unavailable,
    /// The child answered, and its identity is not ours. The link is refused;
    /// nothing is negotiated.
    refused: agent_link.Failure,
    resource_unavailable,
    /// The child did not agree on identity within the deadline, and was
    /// ended.
    unresponsive,
};

pub const Stopped = union(enum) {
    /// The child exited on its own after end-of-stream, with this status.
    exited: u8,
    /// It did not exit within the grace period and was killed.
    killed,
    /// It had already gone when the stop ran.
    gone,
};

/// What ends the child, held apart from the `Child` the reaper owns.
///
/// The reaper's `wait` cleans up after the child: it closes the process
/// handle on Windows and clears `child.id` everywhere. So the thread that
/// ends a child must not read `child.id` -- it may already be gone -- and on
/// Windows must not use the reaper's handle either, because a closed handle
/// value can name another object by the time it is used. A duplicate is an
/// independent reference, and while it is open the process object cannot be
/// reused.
///
/// On POSIX the pid is the only name there is. It is reusable once the child
/// has been reaped, so no signal goes out once the reaper has collected the
/// child, and one window remains: a reap that lands between that check and
/// the signal. Closing it would take a pidfd, which macOS does not have.
const Termination = switch (builtin.os.tag) {
    .windows => std.os.windows.HANDLE,
    else => std.posix.pid_t,
};

extern "kernel32" fn DuplicateHandle(
    source_process: std.os.windows.HANDLE,
    source: std.os.windows.HANDLE,
    target_process: std.os.windows.HANDLE,
    target: *std.os.windows.HANDLE,
    desired_access: std.os.windows.DWORD,
    inherit: std.os.windows.BOOL,
    options: std.os.windows.DWORD,
) callconv(.winapi) std.os.windows.BOOL;

fn takeTermination(child: *const std.process.Child) ?Termination {
    const id = child.id orelse return null;
    if (builtin.os.tag != .windows) return id;
    var duplicate: std.os.windows.HANDLE = undefined;
    if (DuplicateHandle(
        std.os.windows.GetCurrentProcess(),
        id,
        std.os.windows.GetCurrentProcess(),
        &duplicate,
        0,
        .FALSE,
        std.os.windows.DUPLICATE_SAME_ACCESS,
    ) == .FALSE) return null;
    return duplicate;
}

fn releaseTermination(value: Termination) void {
    if (builtin.os.tag == .windows) std.os.windows.CloseHandle(value);
}

pub const Host = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    child: std.process.Child,
    /// Taken at spawn, released once on the way out, so it outlives the reap.
    termination: Termination,
    termination_released: bool = false,
    /// The child's process id, as the child itself would report it. Taken at
    /// spawn, so it is still known once the reap has cleared `child.id`.
    pid: u32 = 0,
    /// Our write end of the child's stdin.
    to_child: std.Io.File,
    /// Our read end of the child's stdout.
    from_child: std.Io.File,
    read_buffer: []u8,
    reader: std.Io.File.Reader,
    peer: agent_link.handshake.Record,
    outbound: agent_link.channel.Outbound,
    reaper: ?std.Thread = null,
    reaped: std.Io.Event = .unset,
    term: ?std.process.Child.Term = null,
    // Windows Child.wait narrows the native DWORD exit status to u8.
    windows_exit_status: ?u32 = null,
    termination_sent: std.atomic.Value(bool) = .init(false),
    stopped: bool = false,
    settle: ?Settle = null,

    pub const StartError = std.mem.Allocator.Error;

    /// What to start. Production always starts this same executable, so the
    /// two halves cannot disagree about anything compiled in. A test needs a
    /// stand-in, because the application executable carries the Renderer
    /// bundle and a fixture does not.
    pub const Spawn = union(enum) {
        self: struct {
            arguments: []const []const u8,
            state: CoreState,
        },
        explicit: []const []const u8,
    };

    /// The Session id floor, the data root, the log directory and session, and
    /// the shared sessions' directory with what closes it.
    pub const max_extra_arguments = 5 + max_sessions_closed;

    /// Run once the child has been reaped and before the read end closes.
    ///
    /// A thread reading the child's output ends when that output closes,
    /// which is when the child exits -- so joining it before the reap would
    /// wait for a child the grace period may still have to end, and closing
    /// the handle under a read that has not returned is a race. Between the
    /// two, neither can happen.
    pub const Settle = struct {
        context: ?*anyopaque,
        settle_fn: *const fn (?*anyopaque) void,
    };

    /// Starts the execution process and completes the identity exchange.
    /// Returns a failure rather than a half-built host: a refused identity is
    /// a final answer for this attempt. A child that has not agreed on
    /// identity within `handshake_deadline_ms` is ended, so a start never
    /// waits longer than that on a process stuck before it speaks.
    pub fn start(
        self: *Host,
        io: std.Io,
        allocator: std.mem.Allocator,
        identity: agent_link.Identity,
        queue_limits: agent_link.QueueLimits,
        spawn: Spawn,
        handshake_deadline_ms: u64,
    ) StartError!?StartFailure {
        var path_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var self_argv: [2 + max_extra_arguments][]const u8 = undefined;
        const argv: []const []const u8 = switch (spawn) {
            .self => |options| blk: {
                options.state.prepare(io) catch return .spawn_failed;
                const extra = options.arguments;
                std.debug.assert(extra.len <= max_extra_arguments);
                const path_len = std.process.executablePath(io, &path_storage) catch
                    return .executable_unknown;
                self_argv[0] = path_storage[0..path_len];
                self_argv[1] = mode_flag;
                @memcpy(self_argv[2..][0..extra.len], extra);
                break :blk self_argv[0 .. 2 + extra.len];
            },
            .explicit => |values| values,
        };

        // Through the window's one spawn boundary: an MCP server started at
        // the same moment would otherwise take this child's pipe ends with it
        // -- inherited on Windows, forked before close-on-exec is set on
        // Darwin -- and keep the link open after the child is gone.
        var child = process_spawn.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .create_no_window = true,
        }) catch return .spawn_failed;
        errdefer child.kill(io);

        // A host that could not end its child is not handed out: its stop
        // could not promise the child is gone. On Windows the only way to
        // fail here is to be out of handles.
        const termination = takeTermination(&child) orelse {
            child.kill(io);
            return .resource_unavailable;
        };
        errdefer releaseTermination(termination);

        const to_child = child.stdin orelse {
            releaseTermination(termination);
            child.kill(io);
            return .link_unavailable;
        };
        const from_child = child.stdout orelse {
            releaseTermination(termination);
            child.kill(io);
            return .link_unavailable;
        };
        child.stdin = null;
        child.stdout = null;
        // Ours from here, so no longer closed by `child.kill`. A failure
        // returned as a value releases them through `abandon`; one returned
        // as an error releases them here.
        errdefer to_child.close(io);
        errdefer from_child.close(io);

        const read_buffer = try allocator.alloc(u8, 64 * 1024);
        // A returned failure is not an error return, so `errdefer` would not
        // fire for it. Every failure below therefore releases through
        // `abandon`: a refused start must leave no running child, no open pipe
        // and nothing allocated, because the caller will try again.
        errdefer allocator.free(read_buffer);

        self.* = .{
            .io = io,
            .allocator = allocator,
            .child = child,
            .termination = termination,
            .pid = processIdOf(&child),
            .to_child = to_child,
            .from_child = from_child,
            .read_buffer = read_buffer,
            .reader = undefined,
            .peer = undefined,
            .outbound = undefined,
        };
        self.reader = self.from_child.readerStreaming(io, self.read_buffer);

        // Ending the child is what bounds the exchange: its end of the
        // stream ends the read the exchange is waiting in.
        var watch: Watch = .{ .host = self, .deadline_ms = handshake_deadline_ms };
        const watcher = std.Thread.spawn(
            .{ .stack_size = Watch.stack_bytes },
            Watch.run,
            .{&watch},
        ) catch {
            self.abandon();
            return .resource_unavailable;
        };
        const exchanged = agent_link.exchangeIdentityDetailed(
            io,
            self.to_child,
            &self.reader.interface,
            .ui,
            identity,
        );
        watch.finished.set(io);
        watcher.join();
        if (watch.expired.load(.acquire)) {
            self.abandon();
            return .unresponsive;
        }
        const outcome = exchanged catch {
            self.abandon();
            return .{ .refused = .malformed_identity };
        };
        switch (outcome) {
            .failure => |failure| {
                self.abandon();
                return .{ .refused = failure };
            },
            .accepted => |record| self.peer = record,
        }

        self.outbound.start(io, allocator, self.to_child, queue_limits) catch {
            self.abandon();
            return .resource_unavailable;
        };
        self.reaper = std.Thread.spawn(
            .{ .stack_size = agent_link.channel.io_thread_stack_bytes },
            reaperMain,
            .{self},
        ) catch {
            self.outbound.stop();
            self.abandon();
            return .resource_unavailable;
        };
        return null;
    }

    /// Releases everything a failed start took: the child is killed and
    /// reaped, both pipe ends close, and the read buffer goes back. The host
    /// is left unusable on purpose, so a caller that ignores the failure
    /// trips an assertion rather than driving a dead link.
    fn abandon(self: *Host) void {
        // The one place `Child.kill` belongs once a child exists: it kills,
        // waits and cleans up, which is only safe while this thread is the
        // child's sole owner -- before any reaper is waiting on it.
        std.debug.assert(self.reaper == null);
        self.child.kill(self.io);
        self.releaseTerminationOnce();
        self.to_child.close(self.io);
        self.from_child.close(self.io);
        self.allocator.free(self.read_buffer);
        self.read_buffer = &.{};
        self.stopped = true;
    }

    /// Asks the operating system to end the child, and does nothing else.
    ///
    /// Not `std.process.Child.kill`: that terminates, then waits for the
    /// child, then closes its handles -- and the reaper is inside `wait` for
    /// the whole life of the child. Two waits on one POSIX child make the
    /// loser's `wait4` fail with `ECHILD`, which `std.Io.Threaded` treats as a
    /// programmer bug and panics on in Debug; two cleanups on Windows close
    /// one handle twice. So waiting and cleaning up are the reaper's alone,
    /// and this only sends the signal. `SIGKILL` rather than `SIGTERM`,
    /// because a child that gets here is one that is not cooperating.
    ///
    /// Safe from any thread and any number of times while the host lives.
    /// Returns whether a signal went out. On POSIX none does once the reaper
    /// has collected the child: a crash is usually reaped before the reader
    /// sees the end of the stream and the loss asks for this, and by then
    /// the pid may name another process.
    pub fn terminate(self: *Host) bool {
        if (!self.signalTermination()) return false;
        self.termination_sent.store(true, .release);
        return true;
    }

    extern "c" fn metawork_execution_child_exiting(pid: std.posix.pid_t) bool;

    fn signalTermination(self: *Host) bool {
        if (self.reaped.isSet()) return false;
        if (builtin.os.tag == .windows) {
            const windows = std.os.windows;
            const zero: windows.LARGE_INTEGER = 0;
            if (windows.ntdll.NtWaitForSingleObject(self.termination, .FALSE, &zero) == windows.NTSTATUS.WAIT_0) return false;
            return windows.ntdll.NtTerminateProcess(self.termination, @enumFromInt(@as(u32, 1))) == .SUCCESS;
        }
        if (builtin.os.tag == .macos and metawork_execution_child_exiting(self.termination)) return false;
        std.posix.kill(self.termination, .KILL) catch return false;
        return true;
    }

    pub fn simulateExternalKill(self: *Host) void {
        if (!builtin.is_test) @compileError("test fixture only");
        _ = self.signalTermination();
    }

    pub fn terminatedByUs(self: *Host) bool {
        if (!self.termination_sent.load(.acquire)) return false;
        if (builtin.os.tag == .windows) return self.windows_exit_status == 1;
        const term = self.term orelse return false;
        return term == .signal and term.signal == .KILL;
    }

    pub fn exitStatus(self: *Host) ?u32 {
        if (builtin.os.tag == .windows) return self.windows_exit_status;
        return switch (self.term orelse return null) {
            .exited => |code| code,
            .signal, .stopped => |sig| @intFromEnum(sig),
            .unknown => |raw| raw,
        };
    }

    /// A deadline on a stretch of waiting: at the deadline the child is
    /// ended, and ending it is what makes every wait on it return -- its end
    /// of the stream ends a read, its exit fails a write, the reaper collects
    /// it. The identity exchange and a stop are each bounded by one.
    const Watch = struct {
        host: *Host,
        deadline_ms: u64,
        finished: std.Io.Event = .unset,
        expired: std.atomic.Value(bool) = .init(false),

        const stack_bytes: usize = 64 * 1024;

        fn run(self: *Watch) void {
            if (setWithin(self.host.io, &self.finished, self.deadline_ms)) return;
            self.expired.store(true, .release);
            _ = self.host.terminate();
        }
    };

    fn reaperMain(self: *Host) void {
        self.term = self.child.wait(self.io) catch null;
        if (builtin.os.tag == .windows and self.term != null) {
            const windows = std.os.windows;
            var info: windows.PROCESS.BASIC_INFORMATION = undefined;
            if (windows.ntdll.NtQueryInformationProcess(self.termination, .BasicInformation, &info, @sizeOf(@TypeOf(info)), null) == .SUCCESS)
                self.windows_exit_status = @intFromEnum(info.ExitStatus);
        }
        self.reaped.set(self.io);
    }

    /// Stops accepting, lets the child see end-of-stream, and waits for it to
    /// leave. The grace period runs from here and covers every wait below --
    /// the writer finishing what is queued, the child exiting, the reader
    /// seeing the end of the stream -- because a child that has stopped
    /// reading leaves the writer blocked on a full pipe before any of the
    /// others begin. At the deadline the child is ended, which is the bound,
    /// not the plan: a forced exit is what the design reserves for a wedged
    /// child.
    pub fn stop(self: *Host) Stopped {
        if (self.stopped) return .gone;
        self.stopped = true;
        var watch: Watch = .{ .host = self, .deadline_ms = stop_grace_ms };
        const watcher: ?std.Thread = std.Thread.spawn(
            .{ .stack_size = Watch.stack_bytes },
            Watch.run,
            .{&watch},
        ) catch nothing: {
            // No thread to keep the deadline means no deadline: end the child
            // now rather than wait on it unbounded.
            watch.expired.store(true, .release);
            _ = self.terminate();
            break :nothing null;
        };
        // Best effort: a child that has already gone makes this fail, and that
        // is not a reason to skip the reap below.
        _ = self.outbound.trySubmit(.goodbye, 0, &.{}) catch {};
        self.outbound.stop();
        self.to_child.close(self.io);

        // A started host always has a reaper: a start that could not spawn
        // one abandoned the child and set `stopped`, which returned above.
        // The watch bounds this wait: ending the child is what the reaper
        // waits for.
        std.debug.assert(self.reaper != null);
        self.reaped.waitUncancelable(self.io);
        // Whether the child was ended is decided here, as it is collected.
        // The deadline can still pass during the waits below; by then the
        // child has gone by itself, and what it exited with is the answer.
        const ended = watch.expired.load(.acquire);
        if (self.reaper) |thread| thread.join();
        self.reaper = null;
        if (self.settle) |settle| settle.settle_fn(settle.context);
        self.from_child.close(self.io);
        watch.finished.set(self.io);
        if (watcher) |thread| thread.join();
        if (ended) return .killed;
        const term = self.term orelse return .gone;
        return switch (term) {
            .exited => |code| .{ .exited = code },
            else => .killed,
        };
    }

    fn releaseTerminationOnce(self: *Host) void {
        if (self.termination_released) return;
        self.termination_released = true;
        releaseTermination(self.termination);
    }

    pub fn deinit(self: *Host) void {
        if (!self.stopped) _ = self.stop();
        // After the stop, which joined the reaper: the reference has to stay
        // valid for as long as anything could still need to end the child.
        self.releaseTerminationOnce();
        self.allocator.free(self.read_buffer);
        self.* = undefined;
    }
};

/// Continuous observation of a local process. If the observer itself was
/// away for longer than the deadline, give the peer a fresh window.
pub const ObservationWindow = struct {
    bound_ms: i64,
    start_ms: i64,
    last_check_ms: i64,

    pub fn init(start_ms: i64, bound_ms: u64) ObservationWindow {
        return .{ .bound_ms = @intCast(bound_ms), .start_ms = start_ms, .last_check_ms = start_ms };
    }

    pub fn observe(self: *ObservationWindow, now_ms: i64) struct { elapsed_ms: i64, gap_ms: ?i64 } {
        const interval = now_ms - self.last_check_ms;
        const gap = interval > self.bound_ms;
        if (gap) self.start_ms = now_ms;
        self.last_check_ms = now_ms;
        return .{ .elapsed_ms = now_ms - self.start_ms, .gap_ms = if (gap) interval else null };
    }
};

/// Whether `event` is set within `bound_ms` on the awake clock.
///
/// Not one call of `Event.waitTimeout`: that waits once and answers `Timeout`
/// whenever the event is still unset afterwards, and the wait can end before
/// its time -- on Darwin a signal ends it, which is what a child's exit
/// brings. A deadline read off that answer passes early, and a watch that
/// acts on it ends a child that still had time. So this waits again for what
/// is left until the clock says the bound has passed.
pub fn setWithin(io: std.Io, event: *std.Io.Event, bound_ms: u64) bool {
    const started = std.Io.Timestamp.now(io, .awake);
    var window = ObservationWindow.init(0, bound_ms);
    // Sample before the full bound so ordinary timer overshoot cannot
    // turn every wait into an apparent suspension.
    const interval_ms = @max(1, @divTrunc(window.bound_ms, 2));
    while (!event.isSet()) {
        const elapsed = window.observe(started.durationTo(.now(io, .awake)).toMilliseconds()).elapsed_ms;
        if (elapsed >= window.bound_ms) return event.isSet();
        event.waitTimeout(io, .{ .duration = .{
            .raw = .fromMilliseconds(@min(interval_ms, window.bound_ms - elapsed)),
            .clock = .awake,
        } }) catch {};
    }
    return true;
}

/// Whether this process was started as the execution half. Read from the real
/// argument vector: the mode is never inferred from an environment variable,
/// so a stray environment cannot turn a user's launch into a headless process.
pub fn requested(args: std.process.Args, gpa: std.mem.Allocator) bool {
    var iterator = std.process.Args.Iterator.initAllocator(args, gpa) catch return false;
    defer iterator.deinit();
    _ = iterator.next(); // argv[0]
    while (iterator.next()) |argument| {
        if (std.mem.eql(u8, argument, mode_flag)) return true;
    }
    return false;
}

pub const generation_span: u64 = 1 << 32;

pub fn processNumber(route_id: u64) u64 {
    return route_id / generation_span + 1;
}

/// The Session id floor a later execution process is started with, as
/// `--session-id-floor=<decimal>`. A number, so it cannot redirect anything.
pub const session_floor_flag = "--session-id-floor=";

/// The window's data root, from which the execution process finds its fault
/// record and AgentCore's state, and closes the rest to the Agent.
pub const data_root_flag = "--data-root=";

/// The directory of the sessions shared with MetaCodes, as the window decided
/// it (`shared_sessions.zig`). Absent when they are not shared.
pub const sessions_root_flag = "--sessions-root=";

/// What closes that directory to the model: a write pattern, once for each
/// name the directory has. With `--sessions-root=` and never without.
pub const sessions_closed_flag = "--sessions-closed=";
pub const max_sessions_closed = 2;

/// The longest directory passed as an argument.
pub const max_root_bytes = 4096;
/// The longest write pattern: such a directory, and `/**`.
pub const max_closed_bytes = max_root_bytes + "/**".len;

comptime {
    // Windows takes a command line of 32767 UTF-16 units. Every argument at
    // its longest, one unit a byte, and an executable's path as long as a
    // directory fit, with room for quotes.
    const executable, const data_root, const log_directory, const sessions_root = .{max_root_bytes} ** 4;
    const longest = executable + data_root + log_directory + sessions_root + max_sessions_closed * max_closed_bytes + 1024;
    if (longest > 32_767) @compileError("the execution process's arguments do not fit a Windows command line");
}

/// The data root the window passed, if it passed one. The caller owns it.
pub fn dataRoot(args: std.process.Args, gpa: std.mem.Allocator) ?[]u8 {
    var iterator = std.process.Args.Iterator.initAllocator(args, gpa) catch return null;
    defer iterator.deinit();
    _ = iterator.next(); // argv[0]
    while (iterator.next()) |argument| {
        if (!std.mem.startsWith(u8, argument, data_root_flag)) continue;
        const value = argument[data_root_flag.len..];
        if (!std.fs.path.isAbsolute(value)) return null;
        return gpa.dupe(u8, value) catch null;
    }
    return null;
}

/// The shared sessions a process is started with.
pub const SharedSessions = struct {
    /// The directory as it was named. A link may be on the way, so nothing is
    /// looked for or judged by it: that is what `place` is for.
    given: []const u8,
    /// One pattern or two: for the name, and last for the place.
    closed: []const []const u8,

    /// Where the directory really is, with every link on the way followed. Both
    /// processes know it by this path alone, and AgentCore is given it.
    pub fn place(self: SharedSessions) []const u8 {
        const last = self.closed[self.closed.len - 1];
        return std.mem.cutSuffix(u8, last, "/**") orelse last;
    }
};

pub const SharedSessionsError = error{InvalidSharedSessions} || std.mem.Allocator.Error;

/// The shared sessions the window passed, or null when it passed nothing of
/// them. Anything in between is an error, never "not shared": the window has
/// decided that they are. Everything returned is `arena`'s.
pub fn sharedSessions(args: std.process.Args, arena: std.mem.Allocator) SharedSessionsError!?SharedSessions {
    var iterator = try std.process.Args.Iterator.initAllocator(args, arena);
    defer iterator.deinit();
    _ = iterator.next(); // argv[0]
    return readSharedSessions(&iterator, arena);
}

/// `sharedSessions` over any iterator of the arguments after the first.
pub fn readSharedSessions(arguments: anytype, arena: std.mem.Allocator) SharedSessionsError!?SharedSessions {
    var directory: ?[]const u8 = null;
    var closed: std.ArrayList([]const u8) = .empty;
    while (arguments.next()) |argument| {
        if (std.mem.startsWith(u8, argument, sessions_root_flag)) {
            const value = argument[sessions_root_flag.len..];
            if (directory != null or value.len > max_root_bytes or !std.fs.path.isAbsolute(value)) return error.InvalidSharedSessions;
            directory = try arena.dupe(u8, value);
        } else if (std.mem.startsWith(u8, argument, sessions_closed_flag)) {
            const value = argument[sessions_closed_flag.len..];
            if (closed.items.len == max_sessions_closed or value.len == 0 or value.len > max_closed_bytes) return error.InvalidSharedSessions;
            try closed.append(arena, try arena.dupe(u8, value));
        }
    }
    if (directory == null and closed.items.len == 0) return null;
    if (directory == null or closed.items.len == 0) return error.InvalidSharedSessions;
    return .{ .given = directory.?, .closed = closed.items };
}

extern "kernel32" fn GetProcessId(process: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.DWORD;

fn processIdOf(child: *const std.process.Child) u32 {
    const id = child.id orelse return 0;
    return switch (builtin.os.tag) {
        .windows => GetProcessId(id),
        else => @intCast(id),
    };
}

pub fn sessionFloor(args: std.process.Args, gpa: std.mem.Allocator) u64 {
    var iterator = std.process.Args.Iterator.initAllocator(args, gpa) catch return 0;
    defer iterator.deinit();
    _ = iterator.next(); // argv[0]
    while (iterator.next()) |argument| {
        if (!std.mem.startsWith(u8, argument, session_floor_flag)) continue;
        return std.fmt.parseInt(u64, argument[session_floor_flag.len..], 10) catch 0;
    }
    return 0;
}

test "execution host prepares an absolute Core state directory and replaces stale model overrides" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(data);
    const directory = try std.fs.path.join(allocator, &.{ data, "agentcore" });
    defer allocator.free(directory);
    const relative: CoreState = .{ .directory = "relative" };
    try std.testing.expectError(error.InvalidStateDirectory, relative.prepare(io));
    const state: CoreState = .{ .directory = directory };
    try state.prepare(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "agentcore/models.toml", .data = "[models]\ngpt-5 = 1\n" });
    try state.prepare(io);
    const table = try tmp.dir.readFileAlloc(io, "agentcore/models.toml", allocator, .limited(1024));
    defer allocator.free(table);
    try std.testing.expectEqualStrings("# Intentionally empty: use host model declarations and protocol defaults.\n", table);
}

const TestArguments = struct {
    items: []const []const u8,

    fn next(self: *TestArguments) ?[]const u8 {
        if (self.items.len == 0) return null;
        defer self.items = self.items[1..];
        return self.items[0];
    }
};

test "the shared sessions arrive whole or not at all" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = "--sessions-root=/home/u/.metask/sessions";
    const one = "--sessions-closed=/home/u/.metask/sessions/**";
    const two = "--sessions-closed=/moved/sessions/**";
    // Nothing of them is "not shared"; other arguments do not matter.
    for ([_][]const []const u8{ &.{}, &.{ "--execution-host", "--data-root=/data" } }) |items| {
        var arguments: TestArguments = .{ .items = items };
        try std.testing.expect(try readSharedSessions(&arguments, arena.allocator()) == null);
    }
    for ([_][]const []const u8{ &.{ root, one }, &.{ "--data-root=/data", root, one, two } }, [_]usize{ 1, 2 }) |items, count| {
        var arguments: TestArguments = .{ .items = items };
        const shared = (try readSharedSessions(&arguments, arena.allocator())).?;
        try std.testing.expectEqualStrings("/home/u/.metask/sessions", shared.given);
        // Two patterns are a link: the last says where it leads.
        try std.testing.expectEqualStrings(if (count == 2) "/moved/sessions" else "/home/u/.metask/sessions", shared.place());
        try std.testing.expectEqual(count, shared.closed.len);
        try std.testing.expectEqualStrings("/home/u/.metask/sessions/**", shared.closed[0]);
    }
    for ([_][]const []const u8{
        // One without the other.
        &.{root},
        &.{one},
        // Too many of either.
        &.{ root, root, one },
        &.{ root, one, two, two },
        // Empty or no path.
        &.{ "--sessions-root=", one },
        &.{ "--sessions-root=relative", one },
        &.{ root, "--sessions-closed=" },
        &.{ root, one, "--sessions-closed=" },
        // Longer than the window ever passes.
        &.{ "--sessions-root=/" ++ "x" ** max_root_bytes, one },
        &.{ root, "--sessions-closed=/" ++ "x" ** max_closed_bytes },
    }, 0..) |items, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var arguments: TestArguments = .{ .items = items };
        try std.testing.expectError(error.InvalidSharedSessions, readSharedSessions(&arguments, arena.allocator()));
    }
}

test "the mode flag is the only thing that selects the execution half" {
    try std.testing.expectEqualStrings("--execution-host", mode_flag);
}

test "a graceful stop is bounded rather than open-ended" {
    // The bound exists so a wedged child cannot hold the UI's exit. It is a
    // product choice with no frequency data behind it, which is why it is one
    // named constant rather than a number spread through the code.
    try std.testing.expect(stop_grace_ms > 0);
    try std.testing.expect(stop_grace_ms <= 30_000);
}
