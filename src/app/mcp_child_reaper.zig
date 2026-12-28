//! A bounded monitor exists before each STDIO spawn. It keeps an unreaped
//! macOS child PID or a Windows process handle after the caller stops waiting.
//! Its own state uses the C allocator and no Connection or Io pointer.
const std = @import("std");
const builtin = @import("builtin");
const log = @import("metawork_log_contract");
const observation = @import("mcp_process_observation.zig");
const windows = std.os.windows;
const Pid = if (builtin.os.tag == .windows) i32 else std.posix.pid_t;
const PosixWait = struct { waited: c_int, err: @TypeOf(std.c.errno(@as(c_int, -1))) };

pub const max_children = 64;
var children: std.atomic.Value(usize) = .init(0);
var report_lock: std.atomic.Value(bool) = .init(false);
var reports_open = true;

pub fn reportsEnabled() bool {
    lockReports();
    defer unlockReports();
    return reports_open;
}

fn lockReports() void {
    while (report_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) pause();
}

fn unlockReports() void {
    report_lock.store(false, .release);
}

pub fn stopReports() void {
    lockReports();
    defer unlockReports();
    reports_open = false;
}

pub fn resetReportsForTest() void {
    if (!builtin.is_test) return;
    lockReports();
    defer unlockReports();
    reports_open = true;
}

pub const Report = struct {
    slot: ?*observation.Slot = null,
    sink: ?log.Sink = null,
    limit_ms: u32 = 5_000,
    suppress: bool = false,

    fn opaqueId(self: Report) ?log.OpaqueId {
        return if (self.slot) |slot| log.OpaqueId.mcpServer(slot.server_id) else null;
    }

    fn timeout(self: Report, elapsed_ms: u32) void {
        lockReports();
        defer unlockReports();
        if (!reports_open or self.suppress) return;
        if (self.slot) |slot| slot.record(.close_timed_out);
        if (self.sink) |sink| sink.record(.warn, .@"mcp.process_close_timed_out", .{
            .mcp_server_id = self.opaqueId(),
            .waited_ms = elapsed_ms,
            .wait_limit_ms = self.limit_ms,
            .origin = log.Origin.environment,
        });
    }

    pub fn waitFailed(self: Report, elapsed_ms: u32, code: u32) void {
        lockReports();
        defer unlockReports();
        if (!reports_open or self.suppress) return;
        if (self.sink) |sink| sink.record(.@"error", .@"mcp.process_close_wait_failed", .{
            .mcp_server_id = self.opaqueId(),
            .waited_ms = elapsed_ms,
            .wait_error_code = code,
            .origin = log.Origin.environment,
        });
    }
};

const State = struct {
    refs: std.atomic.Value(usize) = .init(2),
    identity: std.atomic.Value(usize) = .init(0),
    armed: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    wait_failed_logged: std.atomic.Value(bool) = .init(false),
    status: std.atomic.Value(c_int) = .init(-1),
    started_ms: i64 = 0,
    report: Report = .{},
    test_wait_windows: if (builtin.is_test) ?*const fn (windows.HANDLE, u32) u32 else void = if (builtin.is_test) null else {},
    test_wait_posix: if (builtin.is_test) ?*const fn (Pid, *c_int, c_int) PosixWait else void = if (builtin.is_test) null else {},

    fn release(self: *State) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.report.slot) |slot| slot.release();
        std.heap.c_allocator.destroy(self);
    }
};

pub const Lease = struct {
    state: *State,
    thread: std.Thread,

    pub fn start() error{ Capacity, OutOfMemory, ThreadUnavailable }!Lease {
        var current = children.load(.acquire);
        while (true) {
            if (current >= max_children) return error.Capacity;
            if (children.cmpxchgWeak(current, current + 1, .acq_rel, .acquire)) |observed| {
                current = observed;
                continue;
            }
            break;
        }
        errdefer _ = children.fetchSub(1, .acq_rel);
        const state = std.heap.c_allocator.create(State) catch return error.OutOfMemory;
        errdefer std.heap.c_allocator.destroy(state);
        state.* = .{};
        const thread = std.Thread.spawn(.{}, monitor, .{state}) catch return error.ThreadUnavailable;
        return .{ .state = state, .thread = thread };
    }

    fn prepare(self: *Lease, identity: usize, report: Report) void {
        self.state.report = report;
        if (report.slot) |slot| slot.retain();
        self.state.started_ms = monotonicMs();
        self.state.identity.store(identity, .release);
        self.state.armed.store(true, .release);
    }

    /// The direct PID remains reserved until this worker's waitpid completes.
    pub fn armPosix(self: *Lease, pid: Pid, report: Report) void {
        self.prepare(@intCast(pid), report);
    }

    /// The monitor owns a duplicate handle. If duplication fails it takes the
    /// original handle, and the caller must leave without waiting on it.
    pub fn armWindows(self: *Lease, handle: windows.HANDLE, report: Report) bool {
        var duplicate: windows.HANDLE = undefined;
        const process = windows.GetCurrentProcess();
        const copied = DuplicateHandle(process, handle, process, &duplicate, 0, .FALSE, 0x00000002) != .FALSE;
        self.prepare(@intFromPtr(if (copied) duplicate else handle), report);
        return copied;
    }

    /// No child was spawned.  The worker still releases its capacity permit.
    pub fn abort(self: *Lease) void {
        self.prepare(0, .{});
        self.finish(false);
    }

    /// The caller may leave at the deadline.  The worker remains responsible
    /// for waitpid and frees its own state when the child finally exits.
    pub fn finish(self: *Lease, reaped: bool) void {
        if (reaped) self.thread.join() else self.thread.detach();
        self.state.release();
        self.* = undefined;
    }

    pub fn done(self: *const Lease) bool {
        return self.state.done.load(.acquire);
    }

    pub fn status(self: *const Lease) ?c_int {
        if (!self.done()) return null;
        const value = self.state.status.load(.acquire);
        return if (value == -1) null else value;
    }

    pub fn setTestWindowsWait(self: *Lease, wait: ?*const fn (windows.HANDLE, u32) u32) void {
        if (builtin.is_test) self.state.test_wait_windows = wait;
    }

    pub fn noteWaitFailure(self: *Lease, elapsed_ms: u32, code: u32) void {
        if (!self.state.wait_failed_logged.swap(true, .acq_rel)) self.state.report.waitFailed(elapsed_ms, code);
    }

    pub fn elapsed(self: *const Lease) u32 {
        return elapsedMs(self.state.started_ms);
    }
};

extern "kernel32" fn DuplicateHandle(windows.HANDLE, windows.HANDLE, windows.HANDLE, *windows.HANDLE, u32, windows.BOOL, u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn WaitForSingleObject(windows.HANDLE, u32) callconv(.winapi) u32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;

fn monotonicMs() i64 {
    if (builtin.os.tag == .windows) return @intCast(GetTickCount64());
    var now: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &now) != 0) return 0;
    return now.sec * 1000 + @divTrunc(now.nsec, std.time.ns_per_ms);
}

pub fn pause() void {
    if (builtin.os.tag == .windows) return Sleep(10);
    const delay: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
    _ = std.c.nanosleep(&delay, null);
}

fn elapsedMs(start: i64) u32 {
    return @intCast(@min(@max(monotonicMs() - start, 0), std.math.maxInt(u32)));
}

fn monitor(state: *State) void {
    defer state.release();
    defer _ = children.fetchSub(1, .acq_rel);
    while (!state.armed.load(.acquire)) pause();
    const identity = state.identity.load(.acquire);
    if (identity != 0) {
        if (builtin.os.tag == .windows) monitorWindows(state, @ptrFromInt(identity)) else monitorPosix(state, @intCast(identity));
    }
    state.done.store(true, .release);
}

fn monitorPosix(state: *State, pid: Pid) void {
    var status: c_int = undefined;
    while (true) {
        const result = posixWait(state, pid, &status, std.c.W.NOHANG);
        if (result.waited == pid) {
            state.status.store(status, .release);
            return;
        }
        if (result.waited < 0 and result.err != .INTR) {
            state.report.waitFailed(elapsedMs(state.started_ms), @intFromEnum(result.err));
            return;
        }
        if (result.waited == 0 and elapsedMs(state.started_ms) >= state.report.limit_ms) {
            state.report.timeout(elapsedMs(state.started_ms));
            break;
        }
        pause();
    }
    while (true) {
        const result = posixWait(state, pid, &status, 0);
        if (result.waited == pid) {
            state.status.store(status, .release);
            return;
        }
        if (result.waited < 0 and result.err != .INTR) {
            state.report.waitFailed(elapsedMs(state.started_ms), @intFromEnum(result.err));
            return;
        }
    }
}

fn posixWait(state: *State, pid: Pid, status: *c_int, options: c_int) PosixWait {
    if (builtin.is_test) if (state.test_wait_posix) |wait| return wait(pid, status, options);
    const waited = std.c.waitpid(pid, status, options);
    return .{ .waited = waited, .err = if (waited < 0) std.c.errno(waited) else @enumFromInt(0) };
}

fn monitorWindows(state: *State, handle: windows.HANDLE) void {
    defer windows.CloseHandle(handle);
    while (true) {
        const waited = if (builtin.is_test) if (state.test_wait_windows) |wait| wait(handle, 10) else WaitForSingleObject(handle, 10) else WaitForSingleObject(handle, 10);
        if (waited == 0) return;
        if (waited != 0x102) {
            if (!state.wait_failed_logged.swap(true, .acq_rel)) state.report.waitFailed(elapsedMs(state.started_ms), GetLastError());
            return;
        }
        if (elapsedMs(state.started_ms) < state.report.limit_ms) continue;
        const final_wait = if (builtin.is_test) if (state.test_wait_windows) |wait| wait(handle, 0) else WaitForSingleObject(handle, 0) else WaitForSingleObject(handle, 0);
        if (final_wait == 0) return;
        if (final_wait != 0x102) {
            if (!state.wait_failed_logged.swap(true, .acq_rel)) state.report.waitFailed(elapsedMs(state.started_ms), GetLastError());
            return;
        }
        state.report.timeout(elapsedMs(state.started_ms));
        _ = WaitForSingleObject(handle, 0xffffffff);
        return;
    }
}

pub fn activeCount() usize {
    return children.load(.acquire);
}

test "macOS child reaper records waitpid errors before and after the deadline" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const Probe = struct {
        var calls: usize = 0;
        fn first(_: Pid, _: *c_int, _: c_int) PosixWait {
            return .{ .waited = -1, .err = .CHILD };
        }
        fn afterDeadline(_: Pid, _: *c_int, _: c_int) PosixWait {
            calls += 1;
            return if (calls == 1) .{ .waited = 0, .err = @enumFromInt(0) } else .{ .waited = -1, .err = .CHILD };
        }
    };
    inline for (.{ Probe.first, Probe.afterDeadline }) |wait| {
        Probe.calls = 0;
        var records: log.testing.Records = .{ .only = .@"mcp.process_close_wait_failed" };
        var state: State = .{
            .started_ms = monotonicMs() - 2,
            .report = .{ .sink = records.sink(), .limit_ms = 1 },
            .test_wait_posix = wait,
        };
        monitorPosix(&state, 123);
        try std.testing.expectEqual(@as(usize, 1), records.count);
        try records.expect(0, .@"mcp.process_close_wait_failed", .@"error", .{ .origin = "environment", .wait_error_code = @intFromEnum(@as(@TypeOf(std.c.errno(@as(c_int, -1))), .CHILD)) });
        const fields = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, records.entries[0].fields.json(), .{});
        defer fields.deinit();
        try std.testing.expect(fields.value.object.get("waited_ms").?.integer >= 2);
    }
}
