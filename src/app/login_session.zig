//! When the user signed in to the system this time, by the system's own
//! account. A process that started before then belonged to an earlier login,
//! which ended by signing out, shutting down or restarting. Nothing says
//! whether that is what ended the process.
//!
//! Windows answers for the login session itself, and its answer does not
//! come from the boot: with fast startup, on by default, a shutdown keeps
//! the boot time. macOS answers with the boot, so signing out and in again
//! without a restart goes unnoticed there.
const std = @import("std");
const builtin = @import("builtin");

/// Wall clock, in Unix milliseconds. Null when the system does not say.
pub fn startedUnixMs() ?i64 {
    return switch (builtin.os.tag) {
        .windows => windows.logonUnixMs(),
        .macos => macos.bootUnixMs(),
        else => null,
    };
}

const windows = struct {
    const session_info = 24; // WTSSessionInfo
    const current_session = std.math.maxInt(u32); // WTS_CURRENT_SESSION

    /// WTSINFOW.
    const Info = extern struct {
        state: c_int,
        session_id: u32,
        bytes_and_frames: [6]u32,
        station_name: [32]u16,
        domain: [17]u16,
        user_name: [21]u16,
        connected: i64,
        disconnected: i64,
        last_input: i64,
        logged_on: i64,
        current: i64,
    };

    comptime {
        std.debug.assert(@sizeOf(Info) == 216 and @offsetOf(Info, "logged_on") == 200);
    }

    extern "wtsapi32" fn WTSQuerySessionInformationW(server: ?*anyopaque, session: u32, class: c_int, buffer: *?*align(1) Info, bytes: *u32) callconv(.winapi) c_int;
    extern "wtsapi32" fn WTSFreeMemory(memory: ?*anyopaque) callconv(.winapi) void;

    fn logonUnixMs() ?i64 {
        var info: ?*align(1) Info = null;
        var bytes: u32 = 0;
        if (WTSQuerySessionInformationW(null, current_session, session_info, &info, &bytes) == 0) return null;
        defer WTSFreeMemory(info);
        const found = info orelse return null;
        if (bytes < @sizeOf(Info)) return null;
        return unixMs(found.logged_on);
    }

    /// From 100 ns ticks since 1601, where 0 is no answer.
    fn unixMs(ticks: i64) ?i64 {
        if (ticks <= 0) return null;
        return @divFloor(ticks - 116_444_736_000_000_000, 10_000);
    }
};

const macos = struct {
    fn bootUnixMs() ?i64 {
        var booted: std.c.timeval = undefined;
        var size: usize = @sizeOf(std.c.timeval);
        if (std.c.sysctlbyname("kern.boottime", &booted, &size, null, 0) != 0 or size != @sizeOf(std.c.timeval)) return null;
        if (booted.sec <= 0) return null;
        return @as(i64, booted.sec) * 1000 + @divFloor(@as(i64, booted.usec), 1000);
    }
};

test "the login session answers with a moment in the past" {
    if (builtin.os.tag != .windows and builtin.os.tag != .macos) return error.SkipZigTest;
    // A Windows service has no login session of its own.
    const started = startedUnixMs() orelse return if (builtin.os.tag == .windows) error.SkipZigTest else error.NoBootTime;
    const now = std.Io.Timestamp.now(std.testing.io, .real).toMilliseconds();
    try std.testing.expect(started > 1_500_000_000_000 and started <= now);
}

test "the login session's moment on Windows counts from 1601, and none is not a moment" {
    try std.testing.expectEqual(@as(?i64, null), windows.unixMs(0));
    try std.testing.expectEqual(@as(?i64, 0), windows.unixMs(116_444_736_000_000_000));
    try std.testing.expectEqual(@as(?i64, 1_798_077_828_000), windows.unixMs(116_444_736_000_000_000 + 1_798_077_828_000 * 10_000));
}
