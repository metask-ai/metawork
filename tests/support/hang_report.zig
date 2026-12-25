//! Says where a test hangs, before the build's test timeout ends its process.
//!
//! A test that hangs is killed after five minutes (`--test-timeout 5m`) and
//! leaves nothing but its name. The build prints what the process wrote to
//! stderr beside that name, so a report written earlier reaches the CI log:
//! the steps the case went through, when each began, and on Windows the
//! stack of every thread. It changes nothing about how the case ends.

const std = @import("std");
const builtin = @import("builtin");

pub const HangReport = struct {
    io: std.Io,
    /// What hangs: the case, or the process that serves it.
    name: []const u8,
    /// When to report, counted from `start`. The second report tells a wait
    /// that never ends from work that is only slow.
    after: []const std.Io.Duration = &.{ .fromSeconds(100), .fromSeconds(240) },
    /// Where the reports go instead of stderr.
    capture: ?*Capture = null,

    /// AgentCore's entry point. Its functions have no line information, but how
    /// far each is from this one is the same in the library, which names them.
    engine: usize = 0,

    started: std.Io.Timestamp = .zero,
    mutex: std.Io.Mutex = .init,
    steps: [16]Step = undefined,
    step_count: usize = 0,
    finished: std.Io.Event = .unset,
    thread: ?std.Thread = null,

    pub const Capture = struct {
        writer: *std.Io.Writer,
        written: std.Io.Event = .unset,
    };

    const Step = struct { name: []const u8, began: std.Io.Timestamp };

    /// Call it first in the case and `stop` in the defer right after, so the
    /// case's whole teardown is still watched.
    pub fn start(self: *HangReport) std.Thread.SpawnError!void {
        self.started = .now(self.io, .awake);
        self.thread = try std.Thread.spawn(.{}, watch, .{self});
    }

    pub fn stop(self: *HangReport) void {
        self.finished.set(self.io);
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    /// The case is about to do `name`, a string that outlives the report.
    pub fn step(self: *HangReport, name: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Past the last place, only the newest step matters.
        const index = @min(self.step_count, self.steps.len - 1);
        self.steps[index] = .{ .name = name, .began = .now(self.io, .awake) };
        self.step_count = index + 1;
    }

    fn stepCount(self: *HangReport) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.step_count;
    }

    fn watch(self: *HangReport) void {
        for (self.after) |delay| {
            const due = self.started.addDuration(delay).withClock(.awake);
            while (true) {
                if (self.finished.waitTimeout(self.io, .{ .deadline = due })) |_| return else |err| switch (err) {
                    // Also what a wait that merely woke up returns.
                    error.Timeout => if (std.Io.Clock.Timestamp.now(self.io, .awake).compare(.gte, due)) break,
                    error.Canceled => return,
                }
            }
            self.report();
        }
    }

    /// At once, from the calling thread, whose own stack is left out.
    pub fn atOnce(self: *HangReport) void {
        self.report();
    }

    fn report(self: *HangReport) void {
        // Taken before anything is printed: printing takes locks and memory
        // that a stopped thread may hold.
        const stacks = std.heap.page_allocator.create(Stacks) catch null;
        defer if (stacks) |value| std.heap.page_allocator.destroy(value);
        if (stacks) |value| {
            value.engine = self.engine;
            value.take(self.name);
        }
        // The steps go out first: naming the stacks reads the debug
        // information, which takes seconds for a large test.
        self.put(writeSteps, self);
        if (stacks) |value| self.put(Stacks.write, value);
        if (self.capture) |capture| capture.written.set(self.io);
    }

    /// Puts one part of the report out whole, so the reports of two processes
    /// that share a stderr do not mix.
    fn put(self: *HangReport, comptime write: anytype, value: anytype) void {
        var text: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
        defer text.deinit();
        write(value, .{ .writer = &text.writer, .mode = .no_color }) catch {};
        if (self.capture) |capture| return capture.writer.writeAll(text.written()) catch {};
        const most = 256 * 1024;
        const kept = text.written()[0..@min(text.written().len, most)];
        std.debug.print("{s}{s}", .{ kept, if (kept.len == most) "\n(cut off)\n" else "" });
    }

    fn writeSteps(self: *HangReport, terminal: std.Io.Terminal) std.Io.Writer.Error!void {
        const writer = terminal.writer;
        const now: std.Io.Timestamp = .now(self.io, .awake);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try writer.print("hang report: {s} still runs after {d} ms\n", .{ self.name, self.started.durationTo(now).toMilliseconds() });
        for (self.steps[0..self.step_count], 1..) |entry, position| try writer.print("  {d} ms: {s}{s}\n", .{
            self.started.durationTo(entry.began).toMilliseconds(),
            entry.name,
            if (position == self.step_count) "  <- here" else "",
        });
    }
};

/// The stack of every other thread of this process.
const Stacks = struct {
    owner: []const u8,
    engine: usize,
    threads: [64]Thread,
    count: usize,
    /// Threads past the last place.
    omitted: usize,

    const Thread = struct {
        id: u32,
        addresses: [64]usize,
        depth: usize,

        fn frames(self: *const Thread) []const usize {
            return self.addresses[0..self.depth];
        }
    };

    const windows = std.os.windows;
    const supported = builtin.os.tag == .windows and switch (builtin.cpu.arch) {
        .x86_64, .aarch64 => true,
        else => false,
    };

    fn take(self: *Stacks, owner: []const u8) void {
        self.owner = owner;
        self.count = 0;
        self.omitted = 0;
        if (comptime !supported) return;
        const access = native.thread_suspend_resume | native.thread_get_context | native.thread_query_information;
        var previous: ?windows.HANDLE = null;
        while (true) {
            var next: windows.HANDLE = undefined;
            const status = native.NtGetNextThread(native.GetCurrentProcess(), previous, access, 0, 0, &next);
            if (previous) |handle| windows.CloseHandle(handle);
            if (status != .SUCCESS) return;
            previous = next;
            const id = native.GetThreadId(next);
            if (id == std.Thread.getCurrentId()) continue;
            if (self.count == self.threads.len) {
                self.omitted += 1;
                continue;
            }
            const thread = &self.threads[self.count];
            thread.id = id;
            if (capture(next, thread)) self.count += 1;
        }
    }

    /// Stops the thread only while its stack is read. Nothing in between
    /// allocates, prints or waits for a lock of this process's own code.
    /// `std.debug` unwinds only a context whose stack is the calling
    /// thread's, so the frames are walked here.
    fn capture(handle: windows.HANDLE, thread: *Thread) bool {
        var information: windows.THREAD.BASIC_INFORMATION = undefined;
        if (windows.ntdll.NtQueryInformationThread(handle, .BasicInformation, &information, @sizeOf(windows.THREAD.BASIC_INFORMATION), null) != .SUCCESS) return false;
        const teb: *const windows.TEB = @ptrCast(@alignCast(information.TebBaseAddress));
        var context: windows.CONTEXT align(16) = std.mem.zeroes(windows.CONTEXT);
        var history: windows.UNWIND_HISTORY_TABLE = std.mem.zeroes(windows.UNWIND_HISTORY_TABLE);
        if (native.SuspendThread(handle) == std.math.maxInt(u32)) return false;
        defer _ = native.ResumeThread(handle);
        context.ContextFlags = native.context_control_and_integer;
        if (native.GetThreadContext(handle, &context) == 0) return false;
        const lowest = @intFromPtr(teb.NtTib.StackLimit);
        const highest = @intFromPtr(teb.NtTib.StackBase);
        thread.depth = 0;
        while (thread.depth < thread.addresses.len) {
            const registers = context.getRegs();
            if (registers.ip == 0 or registers.sp < lowest or registers.sp >= highest) break;
            // Printing looks up the call before a return address; where the
            // thread stopped is no return address.
            thread.addresses[thread.depth] = registers.ip + @intFromBool(thread.depth == 0);
            thread.depth += 1;
            var image_base: usize = undefined;
            if (windows.ntdll.RtlLookupFunctionEntry(registers.ip, &image_base, &history)) |function| {
                var handler_data: ?windows.PVOID = null;
                var establisher_frame: usize = undefined;
                _ = windows.ntdll.RtlVirtualUnwind(windows.UNW_FLAG_NHANDLER, image_base, registers.ip, function, &context, &handler_data, &establisher_frame, null);
            } else {
                // A function without unwind data calls nothing and keeps its
                // return address on top of the stack.
                context.setIp(@as(*const usize, @ptrFromInt(registers.sp)).*);
                context.setSp(registers.sp + @sizeOf(usize));
            }
        }
        return true;
    }

    /// Threads waiting in the same place, such as idle pool workers, are
    /// printed once.
    fn write(self: *const Stacks, terminal: std.Io.Terminal) std.Io.Writer.Error!void {
        const writer = terminal.writer;
        if (comptime !supported) return;
        try writer.print("hang report: the threads of {s}\n", .{self.owner});
        for (self.threads[0..self.count], 0..) |*thread, index| {
            const printed = for (self.threads[0..index]) |*earlier| {
                if (std.mem.eql(usize, earlier.frames(), thread.frames())) break true;
            } else false;
            if (printed) continue;
            try writer.print("thread {d}", .{thread.id});
            for (self.threads[index + 1 .. self.count]) |*later| {
                if (std.mem.eql(usize, later.frames(), thread.frames())) try writer.print(", {d}", .{later.id});
            }
            try writer.writeAll(":\n");
            if (self.engine != 0) {
                try writer.writeAll("in AgentCore:");
                for (thread.frames()) |address| if (address >= self.engine and address - self.engine < 32 << 20) try writer.print(" +{x}", .{address - self.engine});
                try writer.writeAll("\n");
            }
            try std.debug.writeStackTrace(&.{
                .return_addresses = @constCast(thread.frames()),
                .skipped = if (thread.depth == thread.addresses.len) .unknown else .none,
            }, terminal);
        }
        if (self.omitted != 0) try writer.print("({d} more threads)\n", .{self.omitted});
    }

    const native = struct {
        const thread_suspend_resume = 0x0002;
        const thread_get_context = 0x0008;
        const thread_query_information = 0x0040;
        /// CONTEXT_CONTROL | CONTEXT_INTEGER, with the architecture's bit.
        const context_control_and_integer: windows.DWORD = switch (builtin.cpu.arch) {
            .aarch64 => 0x0040_0003,
            else => 0x0010_0003,
        };
        extern "ntdll" fn NtGetNextThread(windows.HANDLE, ?windows.HANDLE, windows.DWORD, windows.ULONG, windows.ULONG, *windows.HANDLE) callconv(.winapi) windows.NTSTATUS;
        extern "kernel32" fn GetCurrentProcess() callconv(.winapi) windows.HANDLE;
        extern "kernel32" fn GetThreadId(windows.HANDLE) callconv(.winapi) windows.DWORD;
        extern "kernel32" fn SuspendThread(windows.HANDLE) callconv(.winapi) windows.DWORD;
        extern "kernel32" fn ResumeThread(windows.HANDLE) callconv(.winapi) windows.DWORD;
        extern "kernel32" fn GetThreadContext(windows.HANDLE, *windows.CONTEXT) callconv(.winapi) c_int;
    };
};

test "a hang is reported with the step it is in and the stack it waits on" {
    const Hung = struct {
        release: std.Io.Event = .unset,

        noinline fn waitForReleaseThatNeverCame(self: *@This(), report: *HangReport) void {
            report.step("wait for an answer");
            self.release.waitUncancelable(std.testing.io);
        }
    };
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    var capture: HangReport.Capture = .{ .writer = &text.writer };
    var hung: Hung = .{};
    var report: HangReport = .{ .io = std.testing.io, .name = "the case", .after = &.{.fromMilliseconds(1)}, .capture = &capture };
    report.step("ask");
    const thread = try std.Thread.spawn(.{}, Hung.waitForReleaseThatNeverCame, .{ &hung, &report });
    defer thread.join();
    defer hung.release.set(std.testing.io);
    // The report must find the thread in its last step.
    while (report.stepCount() != 2) try std.Thread.yield();
    try report.start();
    defer report.stop();
    capture.written.waitUncancelable(std.testing.io);

    try std.testing.expect(std.mem.indexOf(u8, text.written(), "hang report: the case still runs after ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.written(), " ms: ask\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.written(), " ms: wait for an answer  <- here\n") != null);
    if (comptime Stacks.supported)
        try std.testing.expect(std.mem.indexOf(u8, text.written(), "waitForReleaseThatNeverCame") != null);
}

test "a case that ends in time reports nothing" {
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    var capture: HangReport.Capture = .{ .writer = &text.writer };
    var report: HangReport = .{ .io = std.testing.io, .name = "the case", .capture = &capture };
    try report.start();
    report.step("work");
    report.stop();
    try std.testing.expectEqualStrings("", text.written());
}
