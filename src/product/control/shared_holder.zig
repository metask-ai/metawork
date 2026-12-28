//! Has the shared Sessions of this MetaWork and gives them up
//! (docs/agentcore-integration.md, "持有和让出共享会话"): asks AgentCore once a second
//! whether somebody waits for one, lets go of an idle one or says why not, lets
//! go when idle for long or when the Session is needed for something else, and
//! lets go of all of them on quitting.
//!
//! AgentCore is asked on one thread of its own, since it may wait for a lock
//! or write the shared copy; the main thread takes the answers. The thread and
//! the timer exist only while a Task has a shared Session.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const executor_impl = @import("product_control_executor");
const product_task = @import("metawork_product_task");
const control_runtime = @import("runtime.zig");
const shared_tasks = @import("shared_tasks.zig");
const Runtime = control_runtime.Runtime;
const sharing = product_task.sharing;
const holding = product_task.holding;
const handoff = agent.handoff;

/// Between two looks at who waits. The seconds a shared conversation counts,
/// two idle minutes among them, come from the watching side's timer, which runs
/// for every one that is open.
pub const poll_interval_ms: u64 = 1_000;
/// All of quitting's own waiting for shared Sessions. What is left after it
/// closes with the execution process, which saves once more.
const quit_limit_ms: i64 = 3_000;
const quit_retry_ms: i64 = 200;

/// All that quitting waits for calls about shared conversations, once no Run
/// or compaction is left. A call blocks on the shared directory's disk and cannot be
/// interrupted, and the window is to close all the same.
const quit_patience_ms: u64 = 6_000;

/// Ends the execution process, whatever it is doing. Every call it has not
/// answered comes back then, failed.
pub const EndExecution = struct {
    context: ?*anyopaque = null,
    end_fn: ?*const fn (?*anyopaque) void = null,
    patience_ms: u64 = quit_patience_ms,
};

/// Runs from the first `start` to `finish`. What is waited for in between is waited for
/// without a limit of its own.
pub const QuitGuard = struct {
    io: std.Io,
    end: EndExecution,
    finished: std.Io.Event = .unset,
    thread: ?std.Thread = null,

    pub fn start(self: *QuitGuard) void {
        if (self.end.end_fn == null or self.thread != null) return;
        self.thread = std.Thread.spawn(.{}, watch, .{self}) catch null;
    }

    fn watch(self: *QuitGuard) void {
        const began = std.Io.Timestamp.now(self.io, .awake);
        // One wait may end before its time.
        while (!self.finished.isSet()) {
            const left = @as(i64, @intCast(self.end.patience_ms)) - began.durationTo(.now(self.io, .awake)).toMilliseconds();
            if (left <= 0) return self.end.end_fn.?(self.end.context);
            self.finished.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake } }) catch {};
        }
    }

    pub fn finish(self: *QuitGuard) void {
        const thread = self.thread orelse return;
        self.thread = null;
        self.finished.set(self.io);
        thread.join();
    }
};

pub const Timer = struct {
    context: ?*anyopaque = null,
    enabled: bool = false,
    arm_after: *const fn (?*anyopaque, u64) bool = noArm,
    cancel: *const fn (?*anyopaque) void = noCancel,

    fn noArm(_: ?*anyopaque, _: u64) bool {
        return false;
    }

    fn noCancel(_: ?*anyopaque) void {}
};

const Job = struct {
    allocator: std.mem.Allocator,
    notifier: control_runtime.ChangeNotifier,
    work: Work,
    done: std.atomic.Value(bool) = .init(false),

    const Work = union(enum) {
        poll: struct {
            port: agent.RuntimePort,
            held: []const holding.Held,
            /// Null when nobody could be asked.
            polled: ?[]handoff.Polled = null,
        },
        answer: struct {
            task_id: u64,
            borrowed: holding.Borrowed,
            answer: handoff.Answer,
            port: agent.RuntimePort,
            /// The Task's workspace, the job's own copy; empty when nothing is
            /// looked at.
            workspace: []const u8 = "",
            result: handoff.Result = .{ .failed = .other },
            hint: ?sharing.facts.Hint = null,
        },
    };

    fn execute(context: *anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(context));
        switch (self.work) {
            .poll => |*poll| poll: {
                const ids = self.allocator.alloc(u64, poll.held.len) catch break :poll;
                defer self.allocator.free(ids);
                for (poll.held, ids) |held, *id| id.* = held.route_id;
                poll.polled = poll.port.pollHandoffs(ids, self.allocator) catch null;
            },
            .answer => |*work| {
                work.result = ask(&work.borrowed, work.answer);
                // Still held, so nobody writes before what is seen now: the
                // Task then knows that what it shows is current.
                if (work.result == .ready) work.hint = self.look(work.port, work.workspace, work.borrowed.session_id);
            },
        }
        self.finish();
    }

    fn look(self: *Job, port: agent.RuntimePort, workspace: []const u8, session_id: ?product_task.SessionId) ?sharing.facts.Hint {
        const id = session_id orelse return null;
        if (workspace.len == 0) return null;
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const looked = (port.lookAtShared(arena.allocator(), .{ .workspace = workspace, .session_ids = &.{&id} }) catch return null) orelse return null;
        if (looked.len != 1 or looked[0] != .present) return null;
        const present = looked[0].present;
        return .{ .messages = present.messages, .modified_ns = present.modified_ns, .bytes = present.bytes, .compact_boundary = present.compact_boundary };
    }

    fn cancelled(context: *anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(context));
        self.finish();
    }

    fn finish(self: *Job) void {
        const notifier = self.notifier;
        self.done.store(true, .release);
        _ = notifier.notify();
    }

    fn destroy(self: *Job) void {
        switch (self.work) {
            .poll => |poll| {
                self.allocator.free(poll.held);
                if (poll.polled) |polled| self.allocator.free(polled);
            },
            .answer => |*work| {
                work.borrowed.deinit();
                self.allocator.free(work.workspace);
            },
        }
        self.allocator.destroy(self);
    }
};

fn ask(borrowed: *holding.Borrowed, answer: handoff.Answer) handoff.Result {
    return borrowed.access.answerHandoff(answer) catch |err| switch (err) {
        // A short operation is in the way.
        error.SessionNotIdle => if (answer == .prepare_yield) .{ .not_ready = .retry_later } else .{ .failed = .other },
        else => .{ .failed = .other },
    };
}

pub const Holder = struct {
    timer: Timer = .{},
    end_execution: EndExecution = .{},
    armed: bool = false,
    /// Made for the first Session, joined on quitting.
    lane: ?*executor_impl.Executor = null,
    jobs: std.ArrayList(*Job) = .empty,
    polling: bool = false,
    stopped: bool = false,

    /// One pass: what AgentCore answered, then what happened to each Session.
    /// Part of the lifecycle pass, so it costs a Task that shares nothing one
    /// look at its state.
    pub fn sync(self: *Holder, control: *Runtime) void {
        self.take(control);
        var held: std.ArrayList(holding.Held) = .empty;
        defer held.deinit(control.allocator);
        // Without memory the next pass looks again.
        control.task_runtime.appendSharedHeld(control.allocator, &held) catch return;
        if (held.items.len == 0) return self.disarm();
        for (held.items) |entry| tell(control, entry.task_id);
        self.arm();
    }

    pub fn onTimer(self: *Holder, control: *Runtime) void {
        self.armed = false;
        if (self.stopped) return;
        var held: std.ArrayList(holding.Held) = .empty;
        defer held.deinit(control.allocator);
        control.task_runtime.appendSharedHeld(control.allocator, &held) catch return self.arm();
        if (held.items.len == 0) return;
        self.askWhoWaits(control, held.items);
        self.arm();
    }

    /// Says at once that the Session can be handed over, not a second later.
    pub fn announce(self: *Holder, control: *Runtime, task_id: u64) void {
        var held: std.ArrayList(holding.Held) = .empty;
        defer held.deinit(control.allocator);
        control.task_runtime.appendSharedHeld(control.allocator, &held) catch return;
        for (held.items) |entry| if (entry.task_id == task_id) self.enqueuePoll(control, &.{entry}) catch {};
        self.arm();
    }

    /// Null while the answer is awaited; for `prepare_yield` alone it is one.
    pub fn answer(self: *Holder, control: *Runtime, task_id: u64, what: handoff.Answer) ?sharing.Event {
        var borrowed = control.task_runtime.borrowShared(task_id) orelse return failure(what);
        // The lane is gone, and nothing else runs any more.
        if (control.executor_shutdown) {
            defer borrowed.deinit();
            return eventOf(what, ask(&borrowed, what), null);
        }
        // Without memory for it the shared copy is only read once more later.
        const workspace: []const u8 = if (what == .prepare_yield) control.allocator.dupe(u8, borrowed.workspace_root) catch "" else "";
        self.enqueue(control, .{ .answer = .{ .task_id = task_id, .borrowed = borrowed, .answer = what, .port = control.agent_runtime.*, .workspace = workspace } }) catch {
            control.allocator.free(workspace);
            borrowed.deinit();
            return failure(what);
        };
        return null;
    }

    pub fn close(_: *Holder, control: *Runtime, task_id: u64, content_id: ?[]const u8) ?sharing.Event {
        if (control.executor_shutdown) {
            // It closes with the execution process, right after this.
            if (content_id) |id| if (control.task_runtime.keepSharedVersion(task_id, id)) control.history_writer.noteDurableChange();
            return .released;
        }
        const closed = control.task_runtime.closeShared(task_id, content_id, .{
            .context = control.change_notifier.context,
            .notify_fn = control.change_notifier.wake,
        });
        if (closed.durable_changed) control.history_writer.noteDurableChange();
        return closed.event;
    }

    /// Joins the lane and takes what it still answered: a Session half let go
    /// is not asked for the same again. A job that never ran answers failed.
    pub fn stop(self: *Holder, control: *Runtime) void {
        std.debug.assert(control.executor_shutdown);
        self.stopped = true;
        self.disarm();
        if (self.lane) |lane| lane.shutdown();
        self.take(control);
        std.debug.assert(self.jobs.items.len == 0);
    }

    /// Lets go of every shared Session, once nothing runs any more and before
    /// the history is written for the last time. It never waits for the shared
    /// copy: what cannot be saved is said, and the program quits.
    pub fn quit(_: *Holder, control: *Runtime) void {
        std.debug.assert(control.executor_shutdown);
        var held: std.ArrayList(holding.Held) = .empty;
        defer held.deinit(control.allocator);
        control.task_runtime.appendSharedHeld(control.allocator, &held) catch return;
        const until = shared_tasks.nowMs(control) + quit_limit_ms;
        for (held.items) |entry| {
            if (shared_tasks.nowMs(control) >= until) return;
            control.writeLastSharedTitle(entry.task_id);
            // Its time is up as well, once the title took all there was: nothing
            // more is asked, and the Session closes with the execution process.
            if (shared_tasks.nowMs(control) >= until) return;
            _ = shared_tasks.send(control, entry.task_id, .quit);
        }
        // Whatever was too short to wait for a moment ago.
        while (shared_tasks.nowMs(control) < until) {
            held.clearRetainingCapacity();
            control.task_runtime.appendSharedHeld(control.allocator, &held) catch return;
            if (held.items.len == 0) return;
            std.Io.sleep(control.io, .fromMilliseconds(quit_retry_ms), .awake) catch return;
            for (held.items) |entry| _ = shared_tasks.send(control, entry.task_id, .tick);
        }
    }

    pub fn deinit(self: *Holder, allocator: std.mem.Allocator) void {
        std.debug.assert(self.jobs.items.len == 0);
        self.jobs.deinit(allocator);
        if (self.lane) |lane| lane.deinit();
        self.* = undefined;
    }

    fn take(self: *Holder, control: *Runtime) void {
        var index: usize = 0;
        while (index < self.jobs.items.len) {
            const job = self.jobs.items[index];
            if (!job.done.load(.acquire)) {
                index += 1;
                continue;
            }
            _ = self.jobs.orderedRemove(index);
            switch (job.work) {
                .poll => |poll| {
                    self.polling = false;
                    const polled: []const handoff.Polled = poll.polled orelse &.{};
                    for (poll.held[0..polled.len], polled) |held, found| {
                        if (found.poll != .request) continue;
                        const request = found.poll.request;
                        if (control.task_runtime.sharedTailGoesFirst(held.task_id, request.id)) continue;
                        _ = shared_tasks.send(control, held.task_id, .{
                            .requested = .{
                                .id = request.id,
                                // Its own name for itself stays out of Product.
                                .product = switch (request.product) {
                                    .metacodes, .metawork => |known| sharing.facts.ProductName.of(@tagName(known)),
                                    .other => null,
                                },
                            },
                        });
                    }
                    job.destroy();
                },
                .answer => |work| {
                    const task_id = work.task_id;
                    const event = eventOf(work.answer, work.result, work.hint);
                    // The lease ends first: what follows may close the Session.
                    job.destroy();
                    if (event) |value| _ = shared_tasks.send(control, task_id, value);
                },
            }
        }
    }

    fn askWhoWaits(self: *Holder, control: *Runtime, held: []const holding.Held) void {
        // One that takes long is waited for, not asked again behind it.
        if (self.polling) return;
        self.enqueuePoll(control, held) catch {};
    }

    fn enqueuePoll(self: *Holder, control: *Runtime, held: []const holding.Held) !void {
        var asked: std.ArrayList(holding.Held) = .empty;
        errdefer asked.deinit(control.allocator);
        for (held) |entry| if (entry.asked) try asked.append(control.allocator, entry);
        if (asked.items.len == 0) return;
        const owned = try asked.toOwnedSlice(control.allocator);
        errdefer control.allocator.free(owned);
        try self.enqueue(control, .{ .poll = .{ .port = control.agent_runtime.*, .held = owned } });
        self.polling = true;
    }

    /// Takes `work` only when it succeeds.
    fn enqueue(self: *Holder, control: *Runtime, work: Job.Work) !void {
        if (self.stopped) return error.ExecutorShuttingDown;
        try self.jobs.ensureUnusedCapacity(control.allocator, 1);
        const lane = self.lane orelse created: {
            const lane = try executor_impl.Executor.create(control.io, control.allocator, .{ .worker_count = 1, .queue_capacity = @max(control.limits.max_tasks, 1) + 2 });
            self.lane = lane;
            break :created lane;
        };
        const job = try control.allocator.create(Job);
        errdefer control.allocator.destroy(job);
        job.* = .{ .allocator = control.allocator, .notifier = control.change_notifier, .work = work };
        try lane.enqueue(.{ .identity = job, .context = job, .execute_fn = Job.execute, .cancel_fn = Job.cancelled });
        self.jobs.appendAssumeCapacity(job);
    }

    fn arm(self: *Holder) void {
        if (self.armed or self.stopped or !self.timer.enabled) return;
        // One the platform refused is tried again on the next pass.
        self.armed = self.timer.arm_after(self.timer.context, poll_interval_ms);
    }

    fn disarm(self: *Holder) void {
        if (!self.armed) return;
        self.armed = false;
        self.timer.cancel(self.timer.context);
    }
};

/// Tells the Task everything new about its Session. Each answer changes what
/// is new, and a few settle it.
fn tell(control: *Runtime, task_id: u64) void {
    for (0..8) |_| {
        const event = control.task_runtime.sharedNews(task_id) orelse return;
        _ = shared_tasks.send(control, task_id, event);
    }
}

fn failure(what: handoff.Answer) ?sharing.Event {
    return eventOf(what, .{ .failed = .other }, null);
}

/// Only letting go is waited for.
fn eventOf(what: handoff.Answer, result: handoff.Result, hint: ?sharing.facts.Hint) ?sharing.Event {
    if (what != .prepare_yield) return null;
    return .{ .yield_answered = switch (result) {
        .ready => |ready| .{ .ready = .{ .content_id = sharing.ContentId.of(ready.content_id.slice()).?, .wakeups = ready.wakeups, .hint = hint } },
        .not_ready => |reason| .{ .refused = switch (reason) {
            inline else => |tag| @field(@FieldType(sharing.machine.YieldAnswer, "refused"), @tagName(tag)),
        } },
        .failed => |refusal| .{ .failed = switch (refusal) {
            .in_use => .in_use,
            .handing_over => .handing_over,
            .superseded => .superseded,
            .newer_format => .newer_format,
            .other => .failed,
        } },
        .done => .{ .failed = .failed },
    } };
}

test "only letting go answers, and each reason keeps its name" {
    const id: handoff.RequestId = "0123456789abcdef".*;
    try std.testing.expectEqual(null, eventOf(.abort_yield, .done, null));
    try std.testing.expectEqual(null, eventOf(.{ .decline = .{ .id = id, .reason = .host_busy } }, .{ .failed = .other }, null));
    const ready = eventOf(.{ .prepare_yield = id }, .{ .ready = .{ .content_id = handoff.ContentId.of("1:a:b").?, .wakeups = 2 } }, .{ .messages = 4 }).?.yield_answered.ready;
    try std.testing.expectEqualStrings("1:a:b", ready.content_id.slice());
    try std.testing.expectEqual(2, ready.wakeups);
    try std.testing.expectEqual(4, ready.hint.?.messages);
    for (std.enums.values(handoff.NotReady)) |reason| {
        const event = eventOf(.{ .prepare_yield = null }, .{ .not_ready = reason }, null).?;
        try std.testing.expectEqualStrings(@tagName(reason), @tagName(event.yield_answered.refused));
    }
    try std.testing.expectEqual(sharing.Answer.failed, eventOf(.{ .prepare_yield = null }, .done, null).?.yield_answered.failed);
}
