//! Whether the directories the person chose in earlier launches are still
//! there, asked away from the main thread. A disconnected disk can hold one
//! answer for tens of seconds: the window does not wait for it, each disk has
//! its own thread so that none waits for another, and nothing joins them.

const std = @import("std");
const builtin = @import("builtin");
const product_workspace = @import("metawork_product_workspace");
const Runtime = @import("runtime.zig").Runtime;
const ChangeNotifier = @import("runtime.zig").ChangeNotifier;
const Timer = @import("history_writer.zig").ReadbackTimer;

/// How long whoever needs a directory waits for its check.
const patience_ms: u64 = 10 * std.time.ms_per_s;
/// The disks past this many share the last thread.
const max_threads = 8;
/// Opening a directory takes about half a megabyte of stack on Windows.
const stack_bytes: usize = 2 * 1024 * 1024;

pub const Configuration = struct {
    /// Whether threads ask. Without, each check is made where it is wanted.
    background: bool = false,
    find_fn: *const fn (std.Io, []const u8) anyerror!void = product_workspace.findChosenDirectory,
    /// Ends the wait, not the check.
    timer: Timer = .{},
};

pub const Lane = struct {
    configuration: Configuration = .{},
    disks: std.ArrayList(*Disk) = .empty,
};

/// One disk's checks, in turn. The main thread and the thread asking each hold
/// a reference; the thread touches nothing of Runtime's.
const Disk = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    name: []const u8,
    checks: std.ArrayList(struct { subject: product_workspace.CheckSubject, path: []const u8, failure: ?anyerror = null }) = .empty,
    find_fn: *const fn (std.Io, []const u8) anyerror!void,
    /// How many are answered, and how many of those the main thread took.
    answered: std.atomic.Value(usize) = .init(0),
    taken: usize = 0,
    refs: std.atomic.Value(u8) = .init(2),
    mutex: std.Io.Mutex = .init,
    wake: ?ChangeNotifier,

    fn run(self: *Disk) void {
        var threaded: std.Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        const io = threaded.io();
        for (self.checks.items, 1..) |*check, answered| {
            if (self.find_fn(io, check.path)) |_| {} else |err| check.failure = err;
            self.answered.store(answered, .release);
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            _ = (self.wake orelse break).notify();
        }
        self.release();
    }

    fn abandon(self: *Disk, io: std.Io) void {
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.wake = null;
        }
        self.release();
    }

    fn release(self: *Disk) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }
};

/// The disk a path is on, as far as its name says.
fn diskName(path: []const u8) []const u8 {
    if (builtin.os.tag == .windows) return std.fs.path.parsePathWindows(u8, path).root;
    const volumes = "/Volumes/";
    if (!std.mem.startsWith(u8, path, volumes)) return "/";
    return path[0 .. std.mem.indexOfScalarPos(u8, path, volumes.len, '/') orelse path.len];
}

/// Asks about every directory nobody has asked about. What there was no memory
/// or thread for is asked about by a later pass.
pub fn begin(self: *Runtime) void {
    const lane = &self.workspace_checks;
    var cursor: usize = 0;
    if (!lane.configuration.background) {
        while (self.workspace.nextWantedCheck(&cursor)) |wanted|
            settle(self, wanted.subject, if (lane.configuration.find_fn(self.io, wanted.path)) |_| null else |err| err);
        return;
    }
    var disks: [max_threads]*Disk = undefined;
    var count: usize = 0;
    while (self.workspace.nextWantedCheck(&cursor)) |wanted| {
        const name = diskName(wanted.path);
        const disk = for (disks[0..count]) |disk| {
            if (std.ascii.eqlIgnoreCase(disk.name, name)) break disk;
        } else if (count == max_threads) disks[count - 1] else added: {
            const disk = std.heap.page_allocator.create(Disk) catch break;
            disk.* = .{ .name = "", .find_fn = lane.configuration.find_fn, .wake = self.media_probe_notifier };
            disks[count] = disk;
            count += 1;
            break :added disk;
        };
        const arena = disk.arena.allocator();
        const path = arena.dupe(u8, wanted.path) catch break;
        if (disk.name.len == 0) disk.name = path[0..name.len];
        disk.checks.append(arena, .{ .subject = wanted.subject, .path = path }) catch break;
    }
    // Also when no thread starts: the end of the wait asks again.
    const timer = lane.configuration.timer;
    if (count != 0 and timer.enabled and !timer.arm_after(timer.context, patience_ms)) self.workspace.stopWaitingForChecks();
    for (disks[0..count]) |disk| {
        lane.disks.append(self.allocator, disk) catch {
            disk.refs.store(1, .monotonic);
            disk.release();
            continue;
        };
        const thread = std.Thread.spawn(.{ .stack_size = stack_bytes }, Disk.run, .{disk}) catch {
            _ = lane.disks.pop();
            disk.refs.store(1, .monotonic);
            disk.release();
            continue;
        };
        for (disk.checks.items) |*check| self.workspace.noteCheckAsked(check.subject);
        thread.detach();
    }
}

/// Takes the answers there are and asks what is wanted since. Whether anything
/// changed.
pub fn sync(self: *Runtime) bool {
    if (self.shutting_down) return false;
    const lane = &self.workspace_checks;
    var changed = false;
    var index = lane.disks.items.len;
    while (index > 0) {
        index -= 1;
        const disk = lane.disks.items[index];
        const answered = disk.answered.load(.acquire);
        for (disk.checks.items[disk.taken..answered]) |*check| settle(self, check.subject, check.failure);
        changed = changed or answered != disk.taken;
        disk.taken = answered;
        if (answered != disk.checks.items.len) continue;
        _ = lane.disks.swapRemove(index);
        // Its thread may be about to wake the main thread for the last answer.
        disk.abandon(self.io);
        if (lane.disks.items.len == 0) lane.configuration.timer.cancel(lane.configuration.timer.context);
    }
    begin(self);
    return changed;
}

fn settle(self: *Runtime, subject: product_workspace.CheckSubject, failure: ?anyerror) void {
    if (!self.workspace.settleCheck(subject, failure, self.workspaceStorage())) return;
    switch (subject) {
        .workspace => |workspace| self.updateBoundSkillWorkspace(self.workspace.facts(workspace.id).?),
        .automatic_root => self.recordAutomaticRootFailure(),
    }
}

/// The wait is over: who needs a directory still looked for is told that it is
/// not available, as when it is not there.
pub fn onTimer(self: *Runtime) void {
    if (self.shutting_down) return;
    self.workspace.stopWaitingForChecks();
    self.bumpRevision();
    self.syncLifecycle();
}

pub fn shutdown(self: *Runtime) void {
    const lane = &self.workspace_checks;
    lane.configuration.timer.cancel(lane.configuration.timer.context);
    for (lane.disks.items) |disk| disk.abandon(self.io);
    lane.disks.deinit(self.allocator);
    lane.disks = .empty;
}
