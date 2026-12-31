//! Threads whose stacks are committed as they are used: an engine, composed
//! by Application.
//!
//! `std.Thread.spawn` on Windows (Zig 0.16) hands its `stack_size` to
//! `NtCreateThreadEx` as the stack's initial commit. Every thread started
//! that way is charged its whole stack against the system commit limit when
//! it starts, and the start fails when the system cannot cover the charge --
//! the moment a machine runs short of commit is the moment a 4 MiB or 16 MiB
//! stack stops being startable. A thread started here reserves `stack_size`
//! of address space instead and commits pages as its stack reaches them,
//! which is what every POSIX target does already.
//!
//! `stack_size` is the ceiling on every target: Windows grows the stack into
//! the reservation and no further, as POSIX grows it into its mapping.
//!
//! Growth itself is not made infallible. A stack that reaches a page the
//! system cannot commit raises a stack overflow, which no caller can retry;
//! what moves off the commit limit is the start.
//!
//! The result is an ordinary `std.Thread`, joined or detached as one.

const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;

pub const SpawnConfig = struct {
    /// The stack's size, and the most it can grow to.
    stack_size: usize,
};

/// `SystemResources` and `OutOfMemory` are the system lacking room for the
/// thread now -- commit for its first pages, or a kernel structure -- which
/// may pass. Every other error is not that.
pub const SpawnError = std.Thread.SpawnError;

/// The smallest reservation Windows grants a thread stack: its allocation
/// granularity. Smaller requests are rounded up to it.
const min_windows_reserve: usize = 64 * 1024;

/// Starts `function(args)` on a thread of its own. `function` returns void.
pub fn spawn(config: SpawnConfig, comptime function: anytype, args: anytype) SpawnError!std.Thread {
    comptime {
        const returned = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
        if (returned != void) @compileError("a thread started here returns void");
    }
    if (builtin.os.tag != .windows)
        return std.Thread.spawn(.{ .stack_size = config.stack_size }, function, args);
    return spawnReserved(@max(min_windows_reserve, config.stack_size), function, args);
}

/// The std thread's own Windows start, with the stack's size passed as its
/// reservation and the commit left to the executable header's default. The
/// thread it returns keeps std's bookkeeping -- the instance on the process
/// heap, the completion flag a join or detach reads -- so `std.Thread`'s own
/// `join` and `detach` finish it exactly as they finish one std started.
fn spawnReserved(reserve: usize, comptime function: anytype, args: anytype) SpawnError!std.Thread {
    const Impl = @FieldType(std.Thread, "impl");
    const Completion = @typeInfo(@FieldType(Impl, "thread")).pointer.child;
    const Args = @TypeOf(args);
    const Instance = struct {
        fn_args: Args,
        thread: Completion,

        fn entry(raw: windows.PVOID) callconv(.winapi) windows.NTSTATUS {
            const self: *@This() = @ptrCast(@alignCast(raw));
            defer switch (self.thread.completion.swap(.completed, .seq_cst)) {
                .running => {},
                .completed => unreachable,
                // Detached while it ran: nobody else will free it.
                .detached => freeInstance(self.thread.heap_handle, self.thread.heap_ptr),
            };
            @call(.auto, function, self.fn_args);
            return .SUCCESS;
        }
    };

    const heap_handle = windows.GetProcessHeap() orelse return error.OutOfMemory;
    const alloc_bytes = @alignOf(Instance) + @sizeOf(Instance);
    const alloc_ptr = windows.ntdll.RtlAllocateHeap(heap_handle, .{}, alloc_bytes) orelse return error.OutOfMemory;
    errdefer freeInstance(heap_handle, alloc_ptr);

    const instance_bytes = @as([*]u8, @ptrCast(alloc_ptr))[0..alloc_bytes];
    var fba = std.heap.FixedBufferAllocator.init(instance_bytes);
    const instance = fba.allocator().create(Instance) catch unreachable;
    instance.* = .{
        .fn_args = args,
        .thread = .{
            .completion = @FieldType(Completion, "completion").init(.running),
            .heap_ptr = alloc_ptr,
            .heap_handle = heap_handle,
        },
    };

    var active_ctx: ?windows.HANDLE = undefined;
    // Can return null on SUCCESS.
    switch (windows.ntdll.RtlGetActiveActivationContext(&active_ctx)) {
        .SUCCESS => {},
        else => |status| return startFailure(status),
    }
    defer if (active_ctx) |ctx| windows.ntdll.RtlReleaseActivationContext(ctx);

    var teb: *windows.TEB = undefined;
    var attr_list = windows.PS.ATTRIBUTE.LIST{
        .TotalLength = @sizeOf(windows.PS.ATTRIBUTE.LIST),
        .Attributes = .{.{
            .Attribute = .TEB_ADDRESS,
            .Size = @sizeOf(*windows.TEB),
            .u = .{ .ValuePtr = @ptrCast(&teb) },
            .ReturnLength = null,
        }},
    };

    var thread_handle: windows.HANDLE = undefined;
    switch (windows.ntdll.NtCreateThreadEx(
        &thread_handle,
        .{ .MAXIMUM_ALLOWED = true },
        &.{},
        windows.GetCurrentProcess(),
        Instance.entry,
        instance,
        .{ .CREATE_SUSPENDED = true },
        0,
        // The header's commit, a page or so; the rest as the stack grows.
        .default,
        @enumFromInt(reserve),
        &attr_list,
    )) {
        .SUCCESS => {},
        else => |status| return startFailure(status),
    }
    // From here the thread exists, suspended. Any failure ends it before it
    // runs a line of `function`, and the instance goes with it.
    errdefer {
        _ = Nt.NtTerminateThread(thread_handle, .UNSUCCESSFUL);
        windows.CloseHandle(thread_handle);
    }

    if (active_ctx) |ctx| {
        var cookie: windows.ULONG = 0;
        switch (windows.ntdll.RtlActivateActivationContextEx(0, teb, ctx, &cookie)) {
            .SUCCESS => {},
            else => |status| return startFailure(status),
        }
    }

    switch (windows.ntdll.NtResumeThread(thread_handle, null)) {
        .SUCCESS => {},
        else => |status| return startFailure(status),
    }
    instance.thread.thread_handle = thread_handle;
    return .{ .impl = .{ .thread = &instance.thread } };
}

/// What std's ntdll bindings lack: ending a thread that never ran.
const Nt = struct {
    extern "ntdll" fn NtTerminateThread(thread: windows.HANDLE, status: windows.NTSTATUS) callconv(.winapi) windows.NTSTATUS;
};

fn freeInstance(heap_handle: *windows.HEAP, heap_ptr: windows.PVOID) void {
    const status = windows.ntdll.RtlFreeHeap(heap_handle, .{}, heap_ptr);
    std.debug.assert(status != 0);
}

/// What a refused start means to the caller. The system out of commit or
/// of a kernel structure is `SystemResources`, which std reports as
/// `Unexpected`; it is the one a caller may wait out.
fn startFailure(status: windows.NTSTATUS) SpawnError {
    return switch (status) {
        .NO_MEMORY, .COMMITMENT_LIMIT, .INSUFFICIENT_RESOURCES => error.SystemResources,
        else => windows.unexpectedStatus(status),
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const Probe = struct {
    /// What the thread saw of its own stack.
    reserved: usize = 0,
    committed_at_start: usize = 0,
    committed_after_growth: usize = 0,
    ran: std.atomic.Value(bool) = .init(false),

    const Win = struct {
        extern "kernel32" fn GetCurrentThreadStackLimits(low: *usize, high: *usize) callconv(.winapi) void;
    };

    fn committed() usize {
        const tib = &windows.teb().NtTib;
        return @intFromPtr(tib.StackBase) - @intFromPtr(tib.StackLimit);
    }

    fn run(self: *Probe, depth_bytes: usize) void {
        if (builtin.os.tag == .windows) {
            var low: usize = 0;
            var high: usize = 0;
            Win.GetCurrentThreadStackLimits(&low, &high);
            self.reserved = high - low;
            self.committed_at_start = committed();
            descend(depth_bytes);
            self.committed_after_growth = committed();
        } else descend(depth_bytes);
        self.ran.store(true, .release);
    }

    /// Uses `remaining` bytes of stack in 64 KiB frames.
    fn descend(remaining: usize) void {
        var frame: [64 * 1024]u8 = undefined;
        // Written, so the pages are touched and the frame is not elided.
        @memset(&frame, @truncate(remaining));
        std.mem.doNotOptimizeAway(&frame);
        if (remaining > frame.len) descend(remaining - frame.len);
        std.mem.doNotOptimizeAway(frame[frame.len / 2]);
    }
};

test "a thread reserves its stack, commits it as it grows, and joins as a std thread" {
    const stack_size: usize = 4 * 1024 * 1024;
    var probe: Probe = .{};
    // Most of the reservation, well past the first commit.
    const thread = try spawn(.{ .stack_size = stack_size }, Probe.run, .{ &probe, 2 * 1024 * 1024 });
    thread.join();
    try testing.expect(probe.ran.load(.acquire));
    if (builtin.os.tag != .windows) return;
    // The reservation is the size asked for, not the executable's 16 MiB.
    try testing.expectEqual(stack_size, probe.reserved);
    // Only the header's commit at start: nowhere near the stack's size.
    try testing.expect(probe.committed_at_start < 256 * 1024);
    // And the stack grew into the reservation as it was used.
    try testing.expect(probe.committed_after_growth >= 2 * 1024 * 1024);
    try testing.expect(probe.committed_after_growth <= stack_size);
}

test "a detached thread finishes and frees itself" {
    const Done = struct {
        event: std.Io.Event = .unset,
        fn run(self: *@This()) void {
            self.event.set(testing.io);
        }
    };
    var done: Done = .{};
    const thread = try spawn(.{ .stack_size = 256 * 1024 }, Done.run, .{&done});
    thread.detach();
    try done.event.wait(testing.io);
}

test "a refused start is SystemResources only when the system lacked room" {
    if (builtin.os.tag != .windows) return;
    try testing.expectEqual(error.SystemResources, startFailure(.COMMITMENT_LIMIT));
    try testing.expectEqual(error.SystemResources, startFailure(.NO_MEMORY));
    try testing.expectEqual(error.SystemResources, startFailure(.INSUFFICIENT_RESOURCES));
}
