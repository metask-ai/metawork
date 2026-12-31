//! What becomes of an answer about the shared directory that comes after the
//! window had to go on without one (`shared_sessions.Decision`).
//!
//! An execution process that was started without the directory cannot be given
//! it. So another one is started with it beside the first and takes its place
//! once no Session lives there; only then does the answer count, for all of
//! MetaWork at once (docs/agentcore-integration.md, "结果晚到"). Until then,
//! and when that comes to nothing, everything stays as it was without an
//! answer, and work that is not shared goes on. It happens at most once in a
//! run of the window.

const std = @import("std");
const agent = @import("metawork_agent");
const product_control = @import("metawork_product_control");
const execution_client = @import("app_execution_client");
const execution_host = @import("app_execution_host");
const shared_sessions = @import("shared_sessions.zig");
const thread_start = @import("metawork_thread");

/// The execution client, or a test's.
pub const Execution = struct {
    context: *anyopaque,
    /// Waits for as long as a process takes to start; never on the main thread.
    prepare_fn: *const fn (*anyopaque, execution_host.SharedSessions) bool,
    take_fn: *const fn (*anyopaque, *anyopaque, *const fn (*anyopaque) void) execution_client.Owner.Taken,
    discard_fn: *const fn (*anyopaque) void,
    occupied_fn: *const fn (*anyopaque) bool,

    pub fn of(owner: *execution_client.Owner) Execution {
        const Client = struct {
            fn from(context: *anyopaque) *execution_client.Owner {
                return @ptrCast(@alignCast(context));
            }
            fn prepare(context: *anyopaque, shared: execution_host.SharedSessions) bool {
                return from(context).prepare(shared);
            }
            fn take(context: *anyopaque, argument: *anyopaque, then: *const fn (*anyopaque) void) execution_client.Owner.Taken {
                return from(context).takePrepared(argument, then);
            }
            fn discard(context: *anyopaque) void {
                from(context).discardPrepared();
            }
            fn occupied(context: *anyopaque) bool {
                return from(context).occupied();
            }
        };
        return .{ .context = owner, .prepare_fn = Client.prepare, .take_fn = Client.take, .discard_fn = Client.discard, .occupied_fn = Client.occupied };
    }
};

/// How long the user is told that the answer is on its way.
const answer_limit_ms: u64 = 30_000;
/// How soon to look again whether the process in use is idle. Everything that
/// happens there wakes the main thread as well; this is for what does not.
const retry_ms: u64 = 200;
/// A process may be prepared and then find a Session open, or another MCP
/// membership, more than once.
const max_attempts: u8 = 3;
const stack_bytes: usize = 2 * 1024 * 1024;

pub const LateSharing = struct {
    io: std.Io,
    decision: *shared_sessions.Decision,
    execution: Execution,
    wake: agent.EventReadyNotifier,
    limits: struct { answer_ms: u64 = answer_limit_ms, retry_ms: u64 = retry_ms } = .{},
    stop: std.Io.Event = .unset,
    thread: ?std.Thread = null,
    /// What the thread does. `done` once it has.
    job: enum { wait, prepare } = .wait,
    done: std.atomic.Value(bool) = .init(false),
    /// Whether the last preparation gave a process. Read once `done`.
    prepared: bool = false,
    attempts: u8 = 0,
    waited: bool = false,
    finished: bool = false,

    pub const Step = enum {
        nothing,
        /// Another execution process is in use: what the last one answered
        /// about its catalogs is no longer so.
        replaced,
    };

    /// Main thread, at every wake. `opening`: a Task is being opened or worked
    /// on, whether or not its Session is there yet.
    pub fn step(self: *LateSharing, opening: bool) Step {
        if (self.finished or !self.decision.isProvisional()) return .nothing;
        const late = self.decision.lateAnswer();
        if (self.thread != null) {
            if (!self.done.load(.acquire)) {
                // Waiting is over as soon as there is something to do.
                if (self.job == .prepare or late == null) return .nothing;
            } else switch (self.job) {
                .wait => self.waited = true,
                .prepare => if (!self.prepared) {
                    self.join();
                    return self.giveUp();
                },
            }
            self.join();
        }
        const answer = late orelse {
            if (self.waited) self.decision.expect(false) else self.begin(.wait, self.limits.answer_ms, null);
            return .nothing;
        };
        // Without a directory the process in use is the right one.
        const shared = answer.forExecution() orelse {
            self.decision.adopt();
            self.finished = true;
            return .nothing;
        };
        if (self.execution.occupied_fn(self.execution.context)) return self.keepOut();
        self.decision.expect(true);
        if (opening) return self.again();
        if (!self.prepared) {
            if (self.attempts == max_attempts) return self.giveUp();
            self.attempts += 1;
            self.begin(.prepare, 0, shared);
            return .nothing;
        }
        switch (self.execution.take_fn(self.execution.context, self.decision, adopt)) {
            .taken => {
                self.prepared = false;
                self.finished = true;
                return .replaced;
            },
            .occupied => return self.keepOut(),
            .underway => return self.again(),
            .stale, .gone => {
                self.discard();
                return self.again();
            },
        }
    }

    /// Starts nothing more and waits for the thread. After the execution client
    /// was shut down, so that a preparation does not take its whole time; before
    /// the client and the decision go.
    pub fn shutdown(self: *LateSharing) void {
        self.finished = true;
        self.join();
    }

    fn adopt(context: *anyopaque) void {
        const decision: *shared_sessions.Decision = @ptrCast(@alignCast(context));
        decision.adopt();
    }

    /// A Session lives in the process in use. Most stay open until the window
    /// closes, so the user is told; should they all go, it goes on.
    fn keepOut(self: *LateSharing) Step {
        self.discard();
        self.decision.expect(false);
        return .nothing;
    }

    fn giveUp(self: *LateSharing) Step {
        self.discard();
        self.decision.expect(false);
        self.finished = true;
        return .nothing;
    }

    fn again(self: *LateSharing) Step {
        self.begin(.wait, self.limits.retry_ms, null);
        return .nothing;
    }

    fn discard(self: *LateSharing) void {
        if (self.prepared) self.execution.discard_fn(self.execution.context);
        self.prepared = false;
    }

    /// Without a thread the next wake tries again.
    fn begin(self: *LateSharing, job: @FieldType(LateSharing, "job"), wait_ms: u64, shared: ?execution_host.SharedSessions) void {
        self.stop = .unset;
        self.done.store(false, .release);
        self.job = job;
        self.thread = thread_start.spawn(.{ .stack_size = stack_bytes }, run, .{ self, wait_ms, shared }) catch null;
    }

    fn run(self: *LateSharing, wait_ms: u64, shared: ?execution_host.SharedSessions) void {
        if (shared) |value|
            self.prepared = self.execution.prepare_fn(self.execution.context, value)
        else if (execution_host.setWithin(self.io, &self.stop, wait_ms))
            return;
        self.done.store(true, .release);
        _ = self.wake.notify_fn(self.wake.context);
    }

    fn join(self: *LateSharing) void {
        self.stop.set(self.io);
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};

const testing = std.testing;

const FakeExecution = struct {
    prepares: std.atomic.Value(u32) = .init(0),
    discards: u32 = 0,
    prepares_well: bool = true,
    occupied: bool = false,
    /// What taking answers; `.taken` when there are no more.
    takes: []const execution_client.Owner.Taken = &.{},
    given: ?execution_host.SharedSessions = null,

    fn port(self: *FakeExecution) Execution {
        return .{ .context = self, .prepare_fn = prepare, .take_fn = take, .discard_fn = discard, .occupied_fn = isOccupied };
    }
    fn from(context: *anyopaque) *FakeExecution {
        return @ptrCast(@alignCast(context));
    }
    fn prepare(context: *anyopaque, shared: execution_host.SharedSessions) bool {
        const self = from(context);
        self.given = shared;
        _ = self.prepares.fetchAdd(1, .acq_rel);
        return self.prepares_well;
    }
    fn take(context: *anyopaque, argument: *anyopaque, then: *const fn (*anyopaque) void) execution_client.Owner.Taken {
        const self = from(context);
        if (self.takes.len != 0) {
            defer self.takes = self.takes[1..];
            if (self.takes[0] != .taken) return self.takes[0];
        }
        then(argument);
        return .taken;
    }
    fn discard(context: *anyopaque) void {
        from(context).discards += 1;
    }
    fn isOccupied(context: *anyopaque) bool {
        return from(context).occupied;
    }
};

const Wakes = struct {
    event: std.Io.Event = .unset,

    fn notifier(self: *Wakes) agent.EventReadyNotifier {
        return .{ .context = self, .notify_fn = notify };
    }
    fn notify(context: ?*anyopaque) agent.EventReadyNotification {
        const self: *Wakes = @ptrCast(@alignCast(context.?));
        self.event.set(testing.io);
        return .scheduled;
    }
};

/// A window that went on without an answer, which then comes, or does not.
const Window = struct {
    environment: std.process.Environ.Map,
    decision: *shared_sessions.Decision,
    execution: FakeExecution = .{},
    wakes: Wakes = .{},
    late: LateSharing,

    fn init(self: *Window) !void {
        self.* = .{ .environment = .init(testing.allocator), .decision = undefined, .late = undefined };
        self.decision = shared_sessions.HeldDisk.begin(&self.environment);
        self.decision.notify(self.wakes.notifier());
        self.late = .{
            .io = testing.io,
            .decision = self.decision,
            .execution = self.execution.port(),
            .wake = self.wakes.notifier(),
            .limits = .{ .answer_ms = 60_000, .retry_ms = 1 },
        };
        // Nothing is made of a disk that merely has not answered yet.
        try testing.expectEqual(.usable, self.decision.folder());
        try testing.expect(self.decision.shownReason() == null);
        try testing.expectEqual(LateSharing.Step.nothing, self.late.step(false));
        try testing.expect(self.late.thread == null);
        // The first execution process is started without the directory.
        try testing.expect(shared_sessions.Decision.settleShared(self.decision) == null);
        try self.expectNoAnswer(.confirming);
    }

    fn deinit(self: *Window) void {
        self.late.shutdown();
        self.answer(true);
        self.decision.release();
        self.environment.deinit();
    }

    fn answer(self: *Window, shared: bool) void {
        shared_sessions.HeldDisk.tell(self.decision, shared);
    }

    /// Steps at every wake until it has nothing more to wait for.
    fn settle(self: *Window) LateSharing.Step {
        while (true) {
            self.wakes.event.reset();
            if (self.late.step(false) == .replaced) return .replaced;
            if (self.late.thread == null) return .nothing;
            self.wakes.event.waitUncancelable(testing.io);
        }
    }

    /// Everything the window tells of the directory is what it was without one.
    fn expectNoAnswer(self: *Window, shown: product_control.NewTasksNotShared.Reason) !void {
        try testing.expect(shared_sessions.Decision.newTaskRoot(self.decision) == null);
        try testing.expect(shared_sessions.Decision.watchedRoot(self.decision) == null);
        try testing.expect(shared_sessions.Decision.settleShared(self.decision) == null);
        try testing.expectEqual(shown, self.decision.shownReason().?.reason);
        const folder: product_control.SharedFolder = if (shown == .confirming) .confirming else .not_this_run;
        try testing.expectEqual(folder, self.decision.folder());
    }

    fn expectShared(self: *Window) !void {
        const handed = shared_sessions.Decision.settleShared(self.decision).?;
        try testing.expectEqualStrings(handed.given, self.execution.given.?.given);
        try testing.expectEqualStrings(shared_sessions.Decision.newTaskRoot(self.decision).?, shared_sessions.Decision.watchedRoot(self.decision).?);
        try testing.expect(self.decision.shownReason() == null);
        try testing.expectEqual(.usable, self.decision.folder());
    }
};

test "late sharing: an answer that comes late is used, in another process, once" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    window.answer(true);
    // Known, and not in use yet.
    try window.expectNoAnswer(.confirming);
    try testing.expectEqual(LateSharing.Step.replaced, window.settle());
    try window.expectShared();
    for (0..5) |_| try testing.expectEqual(LateSharing.Step.nothing, window.late.step(false));
    try testing.expectEqual(@as(u32, 1), window.execution.prepares.load(.acquire));
}

test "late sharing: an answer that nothing is to be shared needs no other process" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    window.answer(false);
    window.execution.occupied = true;
    try testing.expectEqual(LateSharing.Step.nothing, window.settle());
    try testing.expectEqual(@as(u32, 0), window.execution.prepares.load(.acquire));
    try testing.expectEqual(.network_path, window.decision.shownReason().?.reason);
    try testing.expectEqual(.not_this_run, window.decision.folder());
    try testing.expect(shared_sessions.Decision.settleShared(window.decision) == null);
}

test "late sharing: without an answer the user is told to come back, and an answer still counts" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    window.late.limits.answer_ms = 1;
    try testing.expectEqual(LateSharing.Step.nothing, window.settle());
    try window.expectNoAnswer(.unconfirmed);
    try testing.expectEqual(@as(u32, 0), window.execution.prepares.load(.acquire));
    window.answer(true);
    try testing.expectEqual(LateSharing.Step.replaced, window.settle());
    try window.expectShared();
}

test "late sharing: an open Session keeps its process, and the answer waits for it to go" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    window.execution.occupied = true;
    window.answer(true);
    try testing.expectEqual(LateSharing.Step.nothing, window.settle());
    try window.expectNoAnswer(.unconfirmed);
    try testing.expectEqual(@as(u32, 0), window.execution.prepares.load(.acquire));
    window.execution.occupied = false;
    try testing.expectEqual(LateSharing.Step.replaced, window.settle());
    try window.expectShared();
}

test "late sharing: a Task being opened is let through first" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    window.answer(true);
    for (0..3) |_| try testing.expectEqual(LateSharing.Step.nothing, window.late.step(true));
    try testing.expectEqual(@as(u32, 0), window.execution.prepares.load(.acquire));
    try window.expectNoAnswer(.confirming);
    // One that came while the other process was prepared as well.
    try testing.expectEqual(LateSharing.Step.nothing, window.late.step(false));
    while (!window.late.done.load(.acquire)) std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch {};
    try testing.expectEqual(LateSharing.Step.nothing, window.late.step(true));
    try window.expectNoAnswer(.confirming);
    try testing.expectEqual(LateSharing.Step.replaced, window.settle());
    try testing.expectEqual(@as(u32, 1), window.execution.prepares.load(.acquire));
}

test "late sharing: a process that will not run with the directory leaves everything as it was" {
    var window: Window = undefined;
    try window.init();
    defer window.deinit();
    window.execution.prepares_well = false;
    window.answer(true);
    try testing.expectEqual(LateSharing.Step.nothing, window.settle());
    try window.expectNoAnswer(.unconfirmed);
    for (0..5) |_| try testing.expectEqual(LateSharing.Step.nothing, window.late.step(false));
    try testing.expectEqual(@as(u32, 1), window.execution.prepares.load(.acquire));
}

test "late sharing: what comes between is waited out or prepared for again, not for ever" {
    for ([_]struct { takes: []const execution_client.Owner.Taken, prepares: u32, discards: u32, step: LateSharing.Step }{
        .{ .takes = &.{ .underway, .underway, .taken }, .prepares = 1, .discards = 0, .step = .replaced },
        .{ .takes = &.{ .stale, .gone, .taken }, .prepares = 3, .discards = 2, .step = .replaced },
        .{ .takes = &.{ .stale, .stale, .stale }, .prepares = 3, .discards = 3, .step = .nothing },
    }) |case| {
        var window: Window = undefined;
        try window.init();
        defer window.deinit();
        window.execution.takes = case.takes;
        window.answer(true);
        try testing.expectEqual(case.step, window.settle());
        try testing.expectEqual(case.prepares, window.execution.prepares.load(.acquire));
        try testing.expectEqual(case.discards, window.execution.discards);
        if (case.step == .replaced) try window.expectShared() else try window.expectNoAnswer(.unconfirmed);
    }
}
