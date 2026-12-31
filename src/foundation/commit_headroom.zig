//! How much more the whole machine can commit: an engine, composed by
//! Application.
//!
//! On Windows every committed page, whichever process holds it, is charged
//! against one system-wide limit -- physical memory plus the page files --
//! and once the charge reaches it an allocation fails in every process that
//! asks. That is the room a process refused memory or a thread needs to know
//! about, and it is `(CommitLimit - CommitTotal) * PageSize` from
//! `GetPerformanceInfo`. Not `GlobalMemoryStatusEx`'s `ullAvailPageFile`:
//! that is what the calling process may still commit, which a job limit can
//! narrow below what the machine has.
//!
//! macOS keeps no such limit. It overcommits, compresses and swaps to files
//! it grows on demand, and a process the machine cannot hold is ended by the
//! system rather than refused an allocation, so no counter says how far the
//! machine is from refusing one. There is no reading there, and a caller
//! takes the answer as unknown, never as plenty.
//!
//! A reading is a fact. What counts as low is the caller's to say.

const std = @import("std");
const builtin = @import("builtin");

/// The counters a reading is computed from, as the system reports them.
pub const Counters = struct {
    /// Pages the machine can commit in all.
    limit_pages: u64,
    /// Pages committed now, across every process.
    total_pages: u64,
    page_bytes: u64,
};

pub const Headroom = struct {
    /// Bytes the machine can still commit.
    available_bytes: u64,
    /// The machine's commit limit, in bytes.
    limit_bytes: u64,
};

/// A reading from `counters`, or null when they do not describe a machine:
/// no limit, or no page size. A charge past the limit reads as no room left.
pub fn fromCounters(counters: Counters) ?Headroom {
    if (counters.limit_pages == 0 or counters.page_bytes == 0) return null;
    return .{
        .available_bytes = std.math.mul(u64, counters.limit_pages -| counters.total_pages, counters.page_bytes) catch std.math.maxInt(u64),
        .limit_bytes = std.math.mul(u64, counters.limit_pages, counters.page_bytes) catch std.math.maxInt(u64),
    };
}

/// Where readings come from: the system, or a stand-in a test controls.
pub const Source = struct {
    context: ?*anyopaque,
    read_fn: *const fn (?*anyopaque) ?Counters,

    /// The machine's room now, or null where there is no reading.
    pub fn read(self: Source) ?Headroom {
        return fromCounters(self.read_fn(self.context) orelse return null);
    }
};

/// This machine. Takes no lock and allocates nothing of the caller's; the
/// system call may still find no memory for its own work when the machine
/// has none, and that reads as null.
pub const system: Source = .{ .context = null, .read_fn = readSystem };

fn readSystem(_: ?*anyopaque) ?Counters {
    if (builtin.os.tag != .windows) return null;
    var information: Windows.PerformanceInformation = std.mem.zeroes(Windows.PerformanceInformation);
    information.cb = @sizeOf(Windows.PerformanceInformation);
    if (Windows.K32GetPerformanceInfo(&information, @sizeOf(Windows.PerformanceInformation)) == .FALSE) return null;
    return .{
        .limit_pages = information.CommitLimit,
        .total_pages = information.CommitTotal,
        .page_bytes = information.PageSize,
    };
}

const Windows = struct {
    /// `PERFORMANCE_INFORMATION`, whose commit fields count pages.
    const PerformanceInformation = extern struct {
        cb: u32,
        CommitTotal: usize,
        CommitLimit: usize,
        CommitPeak: usize,
        PhysicalTotal: usize,
        PhysicalAvailable: usize,
        SystemCache: usize,
        KernelTotal: usize,
        KernelPaged: usize,
        KernelNonpaged: usize,
        PageSize: usize,
        HandleCount: u32,
        ProcessCount: u32,
        ThreadCount: u32,
    };

    extern "kernel32" fn K32GetPerformanceInfo(information: *PerformanceInformation, size: u32) callconv(.winapi) std.os.windows.BOOL;
};

test "headroom is the uncommitted part of the limit, in bytes" {
    const reading = fromCounters(.{ .limit_pages = 12_000_000, .total_pages = 11_970_000, .page_bytes = 4096 }).?;
    try std.testing.expectEqual(@as(u64, 30_000 * 4096), reading.available_bytes);
    try std.testing.expectEqual(@as(u64, 12_000_000 * 4096), reading.limit_bytes);
}

test "a charge at or past the limit leaves no room, and counters that describe no machine are no reading" {
    try std.testing.expectEqual(@as(u64, 0), fromCounters(.{ .limit_pages = 10, .total_pages = 10, .page_bytes = 4096 }).?.available_bytes);
    try std.testing.expectEqual(@as(u64, 0), fromCounters(.{ .limit_pages = 10, .total_pages = 11, .page_bytes = 4096 }).?.available_bytes);
    try std.testing.expect(fromCounters(.{ .limit_pages = 0, .total_pages = 0, .page_bytes = 4096 }) == null);
    try std.testing.expect(fromCounters(.{ .limit_pages = 10, .total_pages = 1, .page_bytes = 0 }) == null);
    const huge = fromCounters(.{ .limit_pages = std.math.maxInt(u64), .total_pages = 0, .page_bytes = 4096 }).?;
    try std.testing.expectEqual(std.math.maxInt(u64), huge.limit_bytes);
}

test "a source reads through whatever stands in for the system" {
    const Fixed = struct {
        counters: ?Counters,
        fn read(context: ?*anyopaque) ?Counters {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return self.counters;
        }
    };
    var fixed: Fixed = .{ .counters = .{ .limit_pages = 100, .total_pages = 40, .page_bytes = 4096 } };
    const source: Source = .{ .context = &fixed, .read_fn = Fixed.read };
    try std.testing.expectEqual(@as(u64, 60 * 4096), source.read().?.available_bytes);
    fixed.counters = null;
    try std.testing.expect(source.read() == null);
}

test "this machine reads as a commit limit on Windows and as no reading elsewhere" {
    const reading = system.read();
    if (builtin.os.tag != .windows) return std.testing.expect(reading == null);
    const value = reading orelse return error.NoReading;
    try std.testing.expect(value.limit_bytes > 0);
    try std.testing.expect(value.available_bytes <= value.limit_bytes);
}
