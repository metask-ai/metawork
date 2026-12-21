//! A window in which every allocation and every thread start made through it
//! is refused, as a machine out of commit refuses them for a moment.
//!
//! Nothing runs short for real: the refusals are this allocator's and this
//! gate's, so a test can hold a process in a shortage for a second without
//! costing the machine a byte. Frees always pass.

const std = @import("std");

pub const Starvation = struct {
    child: std.mem.Allocator,
    refusing: std.atomic.Value(bool) = .init(false),
    /// What the window refused: allocations and thread starts.
    refused: std.atomic.Value(u64) = .init(0),
    /// What a window opened by `openForRefusals` has still to refuse;
    /// `timed` while a timer, not a count, closes the window.
    left: std.atomic.Value(u64) = .init(timed),
    closer: ?std.Thread = null,

    const timed = std.math.maxInt(u64);

    pub fn allocator(self: *Starvation) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Whether a request made now is refused, counting it if so.
    pub fn refusesNow(self: *Starvation) bool {
        if (!self.refusing.load(.acquire)) return false;
        var left = self.left.load(.acquire);
        while (left != timed) {
            if (left == 0) return false;
            left = self.left.cmpxchgWeak(left, left - 1, .acq_rel, .acquire) orelse {
                // The last refusal it had closes the window.
                if (left == 1) self.refusing.store(false, .release);
                break;
            };
        }
        _ = self.refused.fetchAdd(1, .monotonic);
        return true;
    }

    /// Opens the window now; it closes itself once it has refused `count`
    /// requests. No clock decides how long it lasts: a process that asks for
    /// nothing stays short until it asks, so whatever it is asked for first
    /// is refused, however late that comes.
    pub fn openForRefusals(self: *Starvation, count: u64) void {
        std.debug.assert(count != 0 and count != timed);
        std.debug.assert(self.closer == null);
        self.left.store(count, .release);
        self.refusing.store(true, .release);
    }

    /// Opens the window now and closes it `duration_ms` later.
    pub fn openFor(self: *Starvation, io: std.Io, duration_ms: u64) !void {
        std.debug.assert(self.closer == null);
        self.refusing.store(true, .release);
        errdefer self.refusing.store(false, .release);
        // Not through the gate: the closer is the test's, not the process's.
        self.closer = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, close, .{ self, io, duration_ms });
    }

    /// Waits for an opened window to close.
    pub fn finish(self: *Starvation) void {
        if (self.closer) |thread| thread.join();
        self.closer = null;
    }

    fn close(self: *Starvation, io: std.Io, duration_ms: u64) void {
        std.Io.sleep(io, .fromMilliseconds(@intCast(duration_ms)), .awake) catch {};
        self.refusing.store(false, .release);
    }

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Starvation = @ptrCast(@alignCast(context));
        if (self.refusesNow()) return null;
        return self.child.rawAlloc(len, alignment, ret);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const self: *Starvation = @ptrCast(@alignCast(context));
        if (new_len > memory.len and self.refusesNow()) return false;
        return self.child.rawResize(memory, alignment, new_len, ret);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const self: *Starvation = @ptrCast(@alignCast(context));
        if (new_len > memory.len and self.refusesNow()) return null;
        return self.child.rawRemap(memory, alignment, new_len, ret);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Starvation = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret);
    }
};

/// The process's window, for a thread gate that takes no context.
pub var process: ?*Starvation = null;

/// Whether a thread start now is refused.
pub fn refuseThread() bool {
    const window = process orelse return false;
    return window.refusesNow();
}
