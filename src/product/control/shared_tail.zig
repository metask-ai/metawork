//! Reads the last message of a shared conversation once MetaWork has saved a turn
//! there and nothing follows for a moment, so that the history knows how much of
//! it is MetaWork's own (docs/product-architecture.md, "共享会话"). When that is,
//! is for the Task to say (`Task.sharedTailDue`).
//!
//! AgentCore reads the whole file for it, may wait for the file's lock, and
//! cannot be interrupted: where the disk does not answer, the call does not
//! come back. So nothing waits for it, neither the next message nor whoever
//! wants the conversation nor the looks at other conversations. It has one
//! thread of its own here and one of its own in the execution process, and the
//! application reads one at a time. The others are not queued behind it: they
//! wait in their Tasks, where the latest version takes the place of the one
//! before, and nothing of theirs waits for the one that is read.
//!
//! AgentCore needs the same lock of the file to write a title. A reading begins
//! in one place only, `takeWantedSharedTail` on the main thread, which looks
//! whether a title is being written there; and a title is asked for on that
//! thread too, where no reading of the Task is under way.
//! What was read late is taken only while it is still true
//! (`task_policy.confirmSharedCopy`). Quitting waits for it last, and no longer
//! than `shared_holder.QuitGuard` allows.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const executor_impl = @import("product_control_executor");
const product_task = @import("metawork_product_task");
const control_runtime = @import("runtime.zig");
const reading = @import("shared_reading.zig");
const Runtime = control_runtime.Runtime;
const WantedTail = product_task.Runtime.WantedTail;

const Job = struct {
    allocator: std.mem.Allocator,
    notifier: control_runtime.ChangeNotifier,
    port: agent.RuntimePort,
    /// Its workspace is the job's own copy.
    wanted: WantedTail,
    digest: ?[32]u8 = null,
    done: std.atomic.Value(bool) = .init(false),

    fn execute(context: *anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(context));
        self.digest = read(self.allocator, self.port, &self.wanted);
        self.finish();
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
        self.allocator.free(self.wanted.workspace_root);
        self.allocator.destroy(self);
    }
};

fn read(allocator: std.mem.Allocator, port: agent.RuntimePort, wanted: *const WantedTail) ?[32]u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const tail = &wanted.tail;
    return reading.lastOf(arena.allocator(), port, wanted.workspace_root, &tail.session_id, tail.content_id.slice(), tail.count) catch null;
}

pub const Tails = struct {
    /// Made for the first reading, joined on quitting.
    lane: ?*executor_impl.Executor = null,
    jobs: std.ArrayList(*Job) = .empty,
    /// Tests only: how long the machine has slept.
    slept_ms: i64 = 0,

    /// Unlike the clock of `shared_tasks.nowMs` this one goes on while the machine
    /// sleeps. Nothing expires by it: what is late is only read at once.
    fn nowMs(self: *const Tails, control: *const Runtime) i64 {
        return @as(i64, @intCast(@divFloor(std.Io.Timestamp.now(control.io, .boot).nanoseconds, std.time.ns_per_ms))) + self.slept_ms;
    }

    /// Takes what was read, and begins the next one. Part of the lifecycle
    /// pass, which every answer wakes; what it takes down goes into the write
    /// that ends the pass.
    pub fn sync(self: *Tails, control: *Runtime) void {
        self.take(control);
        control.task_runtime.passSharedTails(self.nowMs(control));
        while (self.jobs.items.len == 0) {
            const wanted = control.task_runtime.takeWantedSharedTail(false) orelse return;
            self.begin(control, &wanted) catch note(control, wanted.task_id, &wanted, null);
        }
    }

    /// The last thing quitting does before it writes the history for the last
    /// time: every Session was let go of, so ending the execution process
    /// under a reading that does not come back costs nothing but its answer.
    /// What the last turns left is read as well.
    pub fn quit(self: *Tails, control: *Runtime) void {
        std.debug.assert(control.executor_shutdown);
        if (self.lane) |lane| lane.shutdown();
        self.take(control);
        std.debug.assert(self.jobs.items.len == 0);
        while (control.task_runtime.takeWantedSharedTail(true)) |wanted|
            note(control, wanted.task_id, &wanted, read(control.allocator, control.agent_runtime.*, &wanted));
    }

    pub fn deinit(self: *Tails, allocator: std.mem.Allocator) void {
        std.debug.assert(self.jobs.items.len == 0);
        self.jobs.deinit(allocator);
        if (self.lane) |lane| lane.deinit();
        self.* = undefined;
    }

    fn begin(self: *Tails, control: *Runtime, wanted: *const WantedTail) !void {
        const allocator = control.allocator;
        try self.jobs.ensureUnusedCapacity(allocator, 1);
        const lane = self.lane orelse created: {
            const lane = try executor_impl.Executor.create(control.io, allocator, .{ .worker_count = 1, .queue_capacity = 1 });
            self.lane = lane;
            break :created lane;
        };
        const job = try allocator.create(Job);
        errdefer allocator.destroy(job);
        job.* = .{ .allocator = allocator, .notifier = control.change_notifier, .port = control.agent_runtime.*, .wanted = wanted.* };
        job.wanted.workspace_root = try allocator.dupe(u8, wanted.workspace_root);
        errdefer allocator.free(job.wanted.workspace_root);
        try lane.enqueue(.{ .identity = job, .context = job, .execute_fn = Job.execute, .cancel_fn = Job.cancelled });
        self.jobs.appendAssumeCapacity(job);
    }

    /// Takes what was read by now. Quitting does so before it writes the titles
    /// that are owed: one whose reading is over need not wait for the next start.
    pub fn take(self: *Tails, control: *Runtime) void {
        var index: usize = 0;
        while (index < self.jobs.items.len) {
            const job = self.jobs.items[index];
            if (!job.done.load(.acquire)) {
                index += 1;
                continue;
            }
            _ = self.jobs.orderedRemove(index);
            defer job.destroy();
            note(control, job.wanted.task_id, &job.wanted, job.digest);
        }
    }
};

fn note(control: *Runtime, task_id: u64, wanted: *const WantedTail, digest: ?[32]u8) void {
    const found = if (shown(control, task_id)) null else digest;
    if (control.task_runtime.noteSharedTail(task_id, &wanted.tail, found)) control.history_writer.noteDurableChange();
}

/// Whether what others wrote since is on screen, or being read for it, as
/// beginning where MetaWork's own ended as far as was known. Another end would
/// take that for something the history has, and hide it.
fn shown(control: *Runtime, task_id: u64) bool {
    const target = control.task_runtime.sharedTarget(task_id) orelse return false;
    if (target.role == .writer) return false;
    const entry = control.shared_watch.entries.getPtr(task_id) orelse return false;
    return entry.reading or entry.content != null;
}
