//! Where the files of outputs went that are gone from their paths when a Run
//! ends. Only a worker's reading of the Workspace: the records follow on the
//! main thread (`events.zig`, `adoptMissingOutputs`).

const std = @import("std");
const agent = @import("metawork_agent_contract");
const state = @import("product_task_state");

const Cancelled = std.atomic.Value(bool);

pub const search_limit_ns: u64 = 2 * std.time.ns_per_s;
pub const search_stop_check_ms: u64 = 10;
pub const max_inflight_rename_scans: usize = 4;

pub const Budget = struct {
    io: std.Io,
    deadline_ns: u64,
    /// Deterministic time only in tests; production always uses the Io clock.
    test_now_ns: ?*const u64 = null,

    fn expired(self: Budget) bool {
        if (@import("builtin").is_test) {
            if (self.test_now_ns) |now| return now.* >= self.deadline_ns;
        }
        return clockNs(self.io) >= self.deadline_ns;
    }
};

pub const Result = struct {
    items: []const state.MissingOutputs.Entry = &.{},
    /// Earlier outputs for which a complete search proved absence. This is
    /// process-local; no history or file format changes.
    settled_ids: []const [32]u8 = &.{},
    /// A previously settled output is back at its original path.
    recovered_ids: []const [32]u8 = &.{},
};

const SlotToken = struct { index: usize, generation: u64 };
const Slot = struct { workspace_id: u64, generation: u64, abandoned: bool = false };
const Waiter = struct { event: std.Io.Event = .unset, next: ?*@This() = null };

/// The fixed number of in-flight scan threads, including calls that may
/// remain blocked after their Run gives up. Workspace ids are already in Product's admitted Task;
/// neither admission nor a capacity wait needs to read the disk.
const ScanRegistry = struct {
    mutex: std.Io.Mutex = .init,
    slots: [max_inflight_rename_scans]?Slot = @splat(null),
    next_generation: u64 = 1,
    waiters: ?*Waiter = null,

    const Admission = union(enum) { slot: SlotToken, abandoned, full };
    const Wait = enum { retry, abandoned, capacity_timeout, cancelled };

    fn tryAcquire(self: *@This(), io: std.Io, workspace_id: u64) Admission {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.slots) |slot| if (slot) |active| {
            if (active.workspace_id == workspace_id and active.abandoned) return .abandoned;
        };
        for (&self.slots, 0..) |*slot, index| if (slot.* == null) {
            const generation = self.next_generation;
            self.next_generation +%= 1;
            slot.* = .{ .workspace_id = workspace_id, .generation = generation };
            return .{ .slot = .{ .index = index, .generation = generation } };
        };
        return .full;
    }

    fn removeWaiter(self: *@This(), target: *Waiter) void {
        var link = &self.waiters;
        while (link.*) |waiter| {
            if (waiter == target) {
                link.* = waiter.next;
                return;
            }
            link = &waiter.next;
        }
    }

    fn waitForRoom(self: *@This(), io: std.Io, workspace_id: u64, deadline_ns: u64, pending: *const std.atomic.Value(state.PendingInterruption), exiting: *const Cancelled) Wait {
        var waiter: Waiter = .{};
        self.mutex.lockUncancelable(io);
        for (self.slots) |slot| if (slot) |active| {
            if (active.workspace_id == workspace_id and active.abandoned) {
                self.mutex.unlock(io);
                return .abandoned;
            }
        };
        for (self.slots) |slot| if (slot == null) {
            self.mutex.unlock(io);
            return .retry;
        };
        if (clockNs(io) >= deadline_ns) {
            self.mutex.unlock(io);
            return .capacity_timeout;
        }
        waiter.next = self.waiters;
        self.waiters = &waiter;
        self.mutex.unlock(io);

        var io_cancelled = false;
        while (!waiter.event.isSet() and !exiting.load(.acquire) and pending.load(.acquire) == .none) {
            const remaining = deadline_ns -| clockNs(io);
            if (remaining == 0) break;
            waiter.event.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromNanoseconds(@intCast(@min(remaining, search_stop_check_ms * std.time.ns_per_ms))) } }) catch |err| switch (err) {
                error.Timeout => {},
                else => {
                    io_cancelled = true;
                    break;
                },
            };
        }
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.removeWaiter(&waiter);
        if (io_cancelled) return .cancelled;
        if (exiting.load(.acquire) or pending.load(.acquire) != .none) return .retry;
        for (self.slots) |slot| if (slot) |active| {
            if (active.workspace_id == workspace_id and active.abandoned) return .abandoned;
        };
        for (self.slots) |slot| if (slot == null) return .retry;
        return if (clockNs(io) >= deadline_ns) .capacity_timeout else .retry;
    }

    fn markAbandoned(self: *@This(), io: std.Io, token: SlotToken, done: *const std.atomic.Value(bool)) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // Completion publishes done and returns the slot under this lock.
        // Stop may discard that result, but must not label it a stuck scan.
        if (done.load(.acquire)) return;
        if (self.slots[token.index]) |*slot| {
            if (slot.generation != token.generation) return;
            slot.abandoned = true;
            var waiter = self.waiters;
            while (waiter) |pending_waiter| : (waiter = pending_waiter.next) pending_waiter.event.set(io);
        }
    }

    fn complete(self: *@This(), io: std.Io, token: SlotToken, done: *std.atomic.Value(bool), finished: *std.Io.Event) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const slot = self.slots[token.index] orelse unreachable;
        std.debug.assert(slot.generation == token.generation);
        done.store(true, .release);
        self.slots[token.index] = null;
        finished.set(io);
        var waiter = self.waiters;
        while (waiter) |pending_waiter| : (waiter = pending_waiter.next) pending_waiter.event.set(io);
    }

    fn release(self: *@This(), io: std.Io, token: SlotToken) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const slot = self.slots[token.index] orelse return;
        if (slot.generation != token.generation) return;
        self.slots[token.index] = null;
        var waiter = self.waiters;
        while (waiter) |pending_waiter| : (waiter = pending_waiter.next) pending_waiter.event.set(io);
    }

    fn hasActive(self: *@This(), io: std.Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.slots) |slot| if (slot != null) return true;
        return false;
    }
};

var scan_registry: ScanRegistry = .{};

pub fn hasDetachedScans(io: std.Io) bool {
    return scan_registry.hasActive(io);
}

pub const BoundedResult = struct {
    arena: std.heap.ArenaAllocator,
    result: Result,
};

const Background = struct {
    io: std.Io,
    delivery: state.OwnedFileDelivery,
    arena: std.heap.ArenaAllocator,
    shown: []const agent.OutputReceipt,
    tracked: []const state.TrackedOutput,
    deadline_ns: u64,
    slot: SlotToken,
    cancelled: Cancelled = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    finished: std.Io.Event = .unset,
    refs: std.atomic.Value(u8) = .init(2),
    taken: bool = false,
    result: Result = .{},

    fn run(self: *Background) void {
        defer self.release();
        self.result = findWithBudget(self.arena.allocator(), &self.delivery, self.shown, self.tracked, &self.cancelled, .{
            .io = self.io,
            .deadline_ns = self.deadline_ns,
        }) catch .{};
        self.delivery.deinit();
        scan_registry.complete(self.io, self.slot, &self.done, &self.finished);
    }

    fn release(self: *Background) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (!self.taken) self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }
};

fn clockNs(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds));
}

/// The Run worker waits at most one shared two-second interval. Stop and exit
/// are observed on that worker even if the scanning thread is stuck in an OS
/// call. `null` means that no result, including an apparent absence, is safe
/// to apply. The successful arena moves to the Run's terminal receipt.
pub fn findBounded(io: std.Io, workspace_id: u64, delivery: *const state.OwnedFileDelivery, shown: []const agent.OutputReceipt, tracked: []const state.TrackedOutput, pending: *const std.atomic.Value(state.PendingInterruption), exiting: *const Cancelled, capacity_waited_ms: *?u64) ?BoundedResult {
    return findBoundedFor(io, workspace_id, delivery, shown, tracked, pending, exiting, search_limit_ns, capacity_waited_ms);
}

fn findBoundedFor(io: std.Io, workspace_id: u64, delivery: *const state.OwnedFileDelivery, shown: []const agent.OutputReceipt, tracked: []const state.TrackedOutput, pending: *const std.atomic.Value(state.PendingInterruption), exiting: *const Cancelled, limit_ns: u64, capacity_waited_ms: *?u64) ?BoundedResult {
    capacity_waited_ms.* = null;
    if (shown.len == 0 and tracked.len == 0) return null;
    if (delivery.stamp_fn == null or delivery.retain_fn == null) return null;
    if (exiting.load(.acquire) or pending.load(.acquire) != .none) return null;
    const deadline_ns = clockNs(io) +| limit_ns;
    var capacity_wait_started_ns: ?u64 = null;
    const token = while (true) {
        if (exiting.load(.acquire) or pending.load(.acquire) != .none or clockNs(io) >= deadline_ns) return null;
        switch (scan_registry.tryAcquire(io, workspace_id)) {
            .slot => |slot| break slot,
            .abandoned => return null,
            .full => {
                if (capacity_wait_started_ns == null) capacity_wait_started_ns = clockNs(io);
                switch (scan_registry.waitForRoom(io, workspace_id, deadline_ns, pending, exiting)) {
                    .retry => continue,
                    .abandoned => return null,
                    .cancelled => return null,
                    .capacity_timeout => {
                        if (exiting.load(.acquire) or pending.load(.acquire) != .none) return null;
                        capacity_waited_ms.* = (clockNs(io) -| capacity_wait_started_ns.?) / std.time.ns_per_ms;
                        return null;
                    },
                }
            },
        }
    };
    var slot_owned = true;
    defer if (slot_owned) scan_registry.release(io, token);
    const work = std.heap.page_allocator.create(Background) catch return null;
    work.* = .{
        .io = io,
        .delivery = delivery.*,
        .arena = .init(std.heap.page_allocator),
        .shown = &.{},
        .tracked = &.{},
        .deadline_ns = deadline_ns,
        .slot = token,
    };
    work.shown = work.arena.allocator().dupe(agent.OutputReceipt, shown) catch {
        work.arena.deinit();
        std.heap.page_allocator.destroy(work);
        return null;
    };
    const copies = work.arena.allocator().alloc(state.TrackedOutput, tracked.len) catch {
        work.arena.deinit();
        std.heap.page_allocator.destroy(work);
        return null;
    };
    for (tracked, copies) |source, *copy| {
        if (exiting.load(.acquire) or pending.load(.acquire) != .none or clockNs(io) >= deadline_ns) {
            work.arena.deinit();
            std.heap.page_allocator.destroy(work);
            return null;
        }
        copy.* = source;
        copy.locator = work.arena.allocator().dupe(u8, source.locator) catch {
            work.arena.deinit();
            std.heap.page_allocator.destroy(work);
            return null;
        };
    }
    work.tracked = copies;
    if (exiting.load(.acquire) or pending.load(.acquire) != .none or clockNs(io) >= deadline_ns) {
        work.arena.deinit();
        std.heap.page_allocator.destroy(work);
        return null;
    }
    work.delivery.retain_fn.?(delivery.input.context);
    const thread = std.Thread.spawn(.{}, Background.run, .{work}) catch {
        work.delivery.deinit();
        work.arena.deinit();
        std.heap.page_allocator.destroy(work);
        return null;
    };
    slot_owned = false;
    thread.detach();
    defer work.release();
    while (true) {
        if (exiting.load(.acquire) or pending.load(.acquire) != .none or clockNs(io) >= deadline_ns) {
            work.cancelled.store(true, .release);
            scan_registry.markAbandoned(io, token, &work.done);
            return null;
        }
        if (work.done.load(.acquire)) {
            work.taken = true;
            return .{ .arena = work.arena, .result = work.result };
        }
        const remaining = deadline_ns -| clockNs(io);
        work.finished.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromNanoseconds(@intCast(@min(remaining, search_stop_check_ms * std.time.ns_per_ms))) } }) catch |err| switch (err) {
            error.Timeout => {},
            else => {
                work.cancelled.store(true, .release);
                scan_registry.markAbandoned(io, token, &work.done);
                return null;
            },
        };
    }
}

const Gone = struct {
    path: []const u8,
    content: state.OutputRecord.Digest,
    /// Shown by the Run that ends.
    own: bool,
    id: ?[32]u8 = null,
    now: ?[]const u8 = null,
    folder: enum { unread, searched, unsure } = .unread,

    fn wants(self: *const Gone, size_bytes: u64, sha256: *const [32]u8) bool {
        return self.now == null and self.content.size_bytes == size_bytes and std.mem.eql(u8, &self.content.sha256, sha256);
    }

    fn isIn(self: *const Gone, folder: []const u8) bool {
        return std.mem.eql(u8, folderOf(self.path), folder);
    }
};

/// Looks for the content each missing file was last known with: among the
/// files the Run showed, then right in the folder the file was in. A file is
/// missing only when the Workspace says so for certain, and an output is given
/// up only when every place was looked at. No two outputs come to one file.
/// Everything is the arena's.
pub fn find(arena: std.mem.Allocator, delivery: *const state.OwnedFileDelivery, shown: []const agent.OutputReceipt, tracked: []const state.TrackedOutput, cancelled: *const Cancelled) std.mem.Allocator.Error![]const state.MissingOutputs.Entry {
    return (try findWithBudget(arena, delivery, shown, tracked, cancelled, null)).items;
}

pub fn findWithBudget(arena: std.mem.Allocator, delivery: *const state.OwnedFileDelivery, shown: []const agent.OutputReceipt, tracked: []const state.TrackedOutput, cancelled: *const Cancelled, budget: ?Budget) std.mem.Allocator.Error!Result {
    const stamp = delivery.stamp_fn orelse return .{};
    var search: Search = .{ .arena = arena, .delivery = delivery, .cancelled = cancelled, .budget = budget };
    var recovered: std.ArrayList([32]u8) = .empty;
    for (shown) |*receipt| {
        if (search.cut()) return .{};
        const path = try arena.dupe(u8, receipt.pathView());
        const location = stamp(delivery.input.context, path, cancelled);
        if (search.cut()) return .{};
        if (location == .gone)
            try search.gone.append(arena, .{ .path = path, .content = .{ .size_bytes = receipt.size_bytes, .sha256 = receipt.sha256 }, .own = true })
        else
            try search.here.append(arena, path);
    }
    const own = search.gone.items.len;
    for (tracked) |*output| {
        if (search.cut()) return .{};
        if (for (search.gone.items[0..own]) |*entry| {
            if (std.mem.eql(u8, entry.path, output.locator)) break true;
        } else false) continue;
        const path = try arena.dupe(u8, output.locator);
        const location = stamp(delivery.input.context, path, cancelled);
        if (search.cut()) return .{};
        if (location != .gone) {
            try search.earlier.append(arena, path);
            if (output.rename_settled and location == .file) try recovered.append(arena, output.id);
        } else if (output.rename_settled and output.before == null) {
            // A complete negative search stays settled while the original
            // path has never been seen again. Do not enumerate its folder.
            continue;
        } else if (if (output.before) |facts| state.OutputRecord.Digest{ .size_bytes = facts.size_bytes, .sha256 = facts.sha256 } else output.recorded) |content|
            try search.gone.append(arena, .{ .path = path, .content = content, .own = false, .id = output.id });
    }

    for (search.gone.items) |*entry| for (shown) |*receipt| {
        const path = receipt.pathView();
        if (entry.wants(receipt.size_bytes, &receipt.sha256) and has(search.here.items, path) and !search.isTaken(path))
            entry.now = try arena.dupe(u8, path);
    };
    var missing: std.ArrayList(state.MissingOutputs.Entry) = .empty;
    var settled: std.ArrayList([32]u8) = .empty;
    for (search.gone.items) |*entry| {
        if (search.cut()) return .{};
        if (entry.now == null and entry.folder == .unread) try search.lookThrough(folderOf(entry.path));
        if (search.cut()) return .{};
        if (entry.now != null or (entry.own and entry.folder == .searched))
            try missing.append(arena, .{ .path = entry.path, .now = entry.now });
        if (!entry.own and entry.now == null and entry.folder == .searched)
            try settled.append(arena, entry.id.?);
    }
    return .{ .items = missing.items, .settled_ids = settled.items, .recovered_ids = recovered.items };
}

const Search = struct {
    arena: std.mem.Allocator,
    delivery: *const state.OwnedFileDelivery,
    cancelled: *const Cancelled,
    budget: ?Budget,
    gone: std.ArrayList(Gone) = .empty,
    /// Outputs that are where they were: what the Run showed, and earlier ones.
    here: std.ArrayList([]const u8) = .empty,
    earlier: std.ArrayList([]const u8) = .empty,

    fn cut(self: *const Search) bool {
        return self.cancelled.load(.acquire) or (if (self.budget) |budget| budget.expired() else false);
    }

    /// Looks through one folder once for every missing file that was in it.
    fn lookThrough(self: *Search, folder: []const u8) std.mem.Allocator.Error!void {
        if (self.cut()) return;
        const context = self.delivery.input.context;
        var sizes: std.ArrayList(u64) = .empty;
        for (self.gone.items) |*entry| if (entry.now == null and entry.isIn(folder)) try sizes.append(self.arena, entry.content.size_bytes);
        const names = if (self.delivery.files_of_size_fn) |list| list(context, self.arena, folder, sizes.items, self.cancelled) else null;
        if (self.cut()) return;
        var complete = names != null;
        for (names orelse &.{}) |name| {
            if (self.cut()) return;
            const path = if (folder.len == 0) name else try std.mem.concat(self.arena, u8, &.{ folder, "/", name });
            agent.validateOutputPath(path) catch continue;
            if (has(self.here.items, path) or self.isTaken(path)) continue;
            const inspection = self.delivery.input.inspect_fn(context, path, self.cancelled);
            if (self.cut()) return;
            switch (inspection) {
                .verified => |facts| for (self.gone.items) |*entry| {
                    if (!entry.isIn(folder) or !entry.wants(facts.size_bytes, &facts.sha256)) continue;
                    entry.now = path;
                    break;
                },
                // What cannot be read may be the file.
                .failed => |failure| if (failure != .missing) {
                    complete = false;
                },
            }
        }
        for (self.gone.items) |*entry| if (entry.isIn(folder)) {
            entry.folder = if (complete) .searched else .unsure;
        };
    }

    /// Whether a path is an earlier output, or where a missing one is now.
    fn isTaken(self: *const Search, path: []const u8) bool {
        for (self.gone.items) |*entry| if (entry.now) |now| if (std.ascii.eqlIgnoreCase(now, path)) return true;
        return has(self.earlier.items, path);
    }
};

fn folderOf(path: []const u8) []const u8 {
    return path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse 0];
}

/// Without regard to case: a disk may have one file under both.
fn has(paths: []const []const u8, path: []const u8) bool {
    for (paths) |known| if (std.ascii.eqlIgnoreCase(known, path)) return true;
    return false;
}

const Disk = struct {
    const File = struct { path: []const u8, byte: u8, size: u64 = 4, locked: bool = false };

    files: []const File,
    away: bool = false,
    listable: bool = true,
    case_sensitive: bool = false,
    lists: usize = 0,

    fn delivery(self: *Disk) state.OwnedFileDelivery {
        return .{ .input = .{ .context = self, .inspect_fn = inspect }, .release_fn = release, .stamp_fn = stamp, .files_of_size_fn = filesOfSize };
    }
    fn at(self: *const Disk, path: []const u8) ?*const File {
        return for (self.files) |*file| {
            if (if (self.case_sensitive) std.mem.eql(u8, file.path, path) else std.ascii.eqlIgnoreCase(file.path, path)) break file;
        } else null;
    }
    fn stamp(context: *anyopaque, path: []const u8, cancelled: *const Cancelled) state.OwnedFileDelivery.OutputStamp {
        const self: *Disk = @ptrCast(@alignCast(context));
        if (self.away or cancelled.load(.acquire)) return .unknown;
        const file = self.at(path) orelse return .gone;
        return if (file.locked) .unknown else .{ .file = .{ .size_bytes = file.size, .modified_ns = 1 } };
    }
    fn inspect(context: *anyopaque, path: []const u8, _: *const Cancelled) agent.FileDeliveryInspection {
        const self: *Disk = @ptrCast(@alignCast(context));
        const file = self.at(path) orelse return .{ .failed = .missing };
        if (file.locked) return .{ .failed = .restricted };
        return .{ .verified = .{ .size_bytes = file.size, .sha256 = @splat(file.byte), .kind = .file, .modified_ns = 1 } };
    }
    fn filesOfSize(context: *anyopaque, arena: std.mem.Allocator, folder: []const u8, sizes: []const u64, _: *const Cancelled) ?[]const []const u8 {
        const self: *Disk = @ptrCast(@alignCast(context));
        self.lists += 1;
        if (!self.listable) return null;
        const names = arena.alloc([]const u8, self.files.len) catch return null;
        var count: usize = 0;
        for (self.files) |file| {
            const name = std.fs.path.basenamePosix(file.path);
            if (!std.mem.eql(u8, std.fs.path.dirnamePosix(file.path) orelse "", folder) or std.mem.indexOfScalar(u64, sizes, file.size) == null) continue;
            names[count] = name;
            count += 1;
        }
        return names[0..count];
    }
    fn release(_: *anyopaque) void {}
};

/// One output as it was last known: the Run that ends showed it, or an
/// earlier one did.
const Known = struct { path: []const u8, byte: u8 = 1, earlier: bool = false, recorded: bool = true, before: ?u8 = null };

/// `old>new` where a file went, `old>` for an output given up.
fn expectMissing(expected: []const []const u8, disk: *Disk, outputs: []const Known) !void {
    const allocator = std.testing.allocator;
    var shown: std.ArrayList(agent.OutputReceipt) = .empty;
    defer shown.deinit(allocator);
    var tracked: std.ArrayList(state.TrackedOutput) = .empty;
    defer tracked.deinit(allocator);
    for (outputs) |known| if (known.earlier) try tracked.append(allocator, .{
        .id = ("01" ** 16).*,
        .locator = @constCast(known.path),
        .recorded = if (known.recorded) .{ .size_bytes = 4, .sha256 = @splat(known.byte) } else null,
        .before = if (known.before) |byte| .{ .size_bytes = 4, .sha256 = @splat(byte), .kind = .file, .modified_ns = 1 } else null,
    }) else try shown.append(allocator, try .init(@splat(1), known.path, .{ .size_bytes = 4, .sha256 = @splat(known.byte), .kind = .file, .modified_ns = 1 }));
    const delivery = disk.delivery();
    const never: Cancelled = .init(false);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const missing = try find(arena.allocator(), &delivery, shown.items, tracked.items, &never);
    errdefer for (missing) |entry| std.debug.print("{s}>{s}\n", .{ entry.path, entry.now orelse "" });
    try std.testing.expectEqual(expected.len, missing.len);
    for (expected, missing) |text, entry| {
        const split = std.mem.indexOfScalar(u8, text, '>').?;
        try std.testing.expectEqualStrings(text[0..split], entry.path);
        try std.testing.expectEqualStrings(text[split + 1 ..], entry.now orelse "");
    }
}

test "a file renamed in the turn is found where the turn showed it, or in its folder" {
    var disk: Disk = .{ .files = &.{ .{ .path = "images/menu.png", .byte = 1 }, .{ .path = "images/other.png", .byte = 2 }, .{ .path = "report.docx", .byte = 3 } } };
    try expectMissing(&.{"images/a.png>images/menu.png"}, &disk, &.{ .{ .path = "images/a.png" }, .{ .path = "images/menu.png" } });
    try expectMissing(&.{"images/a.png>images/menu.png"}, &disk, &.{.{ .path = "images/a.png" }});
    try expectMissing(&.{"draft.docx>report.docx"}, &disk, &.{.{ .path = "draft.docx", .byte = 3 }});
    // Shown again elsewhere, it is followed there too.
    try expectMissing(&.{"draft.docx>images/other.png"}, &disk, &.{ .{ .path = "draft.docx", .byte = 2 }, .{ .path = "images/other.png", .byte = 2 } });
    // Only the case of its name changed, on a disk that tells them apart.
    var apart: Disk = .{ .files = &.{.{ .path = "Menu.png", .byte = 1 }}, .case_sensitive = true };
    try expectMissing(&.{"menu.png>Menu.png"}, &apart, &.{.{ .path = "menu.png" }});
    try expectMissing(&.{"menu.png>Menu.png"}, &apart, &.{.{ .path = "menu.png", .earlier = true }});
    // Renamed twice and shown each time: one output is left, the last names.
    try expectMissing(&.{ "images/a.png>images/menu.png", "images/b.png>" }, &disk, &.{ .{ .path = "images/a.png" }, .{ .path = "images/b.png" }, .{ .path = "images/menu.png" } });
}

test "an output of the turn is given up only when its content is nowhere it was looked for" {
    var disk: Disk = .{ .files = &.{ .{ .path = "site/a.png", .byte = 1 }, .{ .path = "images/edited.png", .byte = 2 } } };
    // Moved, deleted, and changed after it was renamed.
    try expectMissing(&.{ "images/a.png>", "images/b.png>" }, &disk, &.{ .{ .path = "images/a.png" }, .{ .path = "images/b.png", .byte = 3 } });
    // What an earlier turn left stays as it is.
    try expectMissing(&.{}, &disk, &.{ .{ .path = "images/a.png", .earlier = true }, .{ .path = "images/b.png", .byte = 3, .earlier = true } });
}

test "an earlier output is found by its record, whoever renamed the file and whenever" {
    var disk: Disk = .{ .files = &.{ .{ .path = "images/menu.png", .byte = 1 }, .{ .path = "report.docx", .byte = 3 } } };
    // Renamed between the turns, in the turn, and shown again by it.
    try expectMissing(&.{"images/a.png>images/menu.png"}, &disk, &.{.{ .path = "images/a.png", .earlier = true }});
    try expectMissing(&.{"images/a.png>images/menu.png"}, &disk, &.{.{ .path = "images/a.png", .earlier = true, .before = 1 }});
    try expectMissing(&.{"images/a.png>images/menu.png"}, &disk, &.{ .{ .path = "images/a.png", .earlier = true }, .{ .path = "images/menu.png" } });
    // The user edited it before the turn renamed it: what it was then counts.
    try expectMissing(&.{"draft.docx>report.docx"}, &disk, &.{.{ .path = "draft.docx", .byte = 2, .earlier = true, .before = 3 }});
    // Older history without a content has nothing to look for.
    try expectMissing(&.{}, &disk, &.{.{ .path = "images/a.png", .earlier = true, .recorded = false }});
}

test "a copy is an output of its own, and no two outputs come to one file" {
    var copies: Disk = .{ .files = &.{ .{ .path = "a.png", .byte = 1 }, .{ .path = "copy.png", .byte = 1 } } };
    try expectMissing(&.{}, &copies, &.{ .{ .path = "a.png" }, .{ .path = "copy.png" } });
    try expectMissing(&.{}, &copies, &.{.{ .path = "a.png" }});
    var one: Disk = .{ .files = &.{.{ .path = "Copy.png", .byte = 1 }} };
    // The same file is another output already, under either case of its name.
    try expectMissing(&.{}, &one, &.{ .{ .path = "a.png", .earlier = true }, .{ .path = "copy.png", .earlier = true } });
    try expectMissing(&.{"a.png>"}, &one, &.{ .{ .path = "a.png" }, .{ .path = "copy.png", .earlier = true } });
    // Two pictures of one content, both renamed, each get a file.
    var two: Disk = .{ .files = &.{ .{ .path = "x.png", .byte = 1 }, .{ .path = "y.png", .byte = 1 } } };
    try expectMissing(&.{ "a.png>x.png", "b.png>y.png" }, &two, &.{ .{ .path = "a.png" }, .{ .path = "b.png" } });
    try expectMissing(&.{ "a.png>x.png", "b.png>y.png" }, &two, &.{ .{ .path = "a.png", .earlier = true }, .{ .path = "b.png", .earlier = true } });
}

test "what cannot be read is not taken for missing, and may be what is looked for" {
    var locked: Disk = .{ .files = &.{ .{ .path = "a.png", .byte = 1, .locked = true }, .{ .path = "menu.png", .byte = 1 } } };
    try expectMissing(&.{}, &locked, &.{.{ .path = "a.png" }});
    var away: Disk = .{ .files = &.{}, .away = true };
    try expectMissing(&.{}, &away, &.{ .{ .path = "a.png" }, .{ .path = "b.png", .earlier = true } });
    var unlisted: Disk = .{ .files = &.{}, .listable = false };
    try expectMissing(&.{}, &unlisted, &.{.{ .path = "a.png" }});
    var unreadable: Disk = .{ .files = &.{.{ .path = "menu.png", .byte = 1, .locked = true }} };
    try expectMissing(&.{}, &unreadable, &.{.{ .path = "a.png" }});
}

test "one deadline covers every missing output and leaves uncertain records alone" {
    const Clock = struct {
        now: u64 = 0,
    };
    const Source = struct {
        clock: *Clock,
        lists: usize = 0,
        advance: bool = true,
        fn stamp(_: *anyopaque, _: []const u8, _: *const Cancelled) state.OwnedFileDelivery.OutputStamp {
            return .gone;
        }
        fn inspect(_: *anyopaque, path: []const u8, _: *const Cancelled) agent.FileDeliveryInspection {
            return if (std.mem.eql(u8, path, "one/new.png"))
                .{ .verified = .{ .size_bytes = 4, .sha256 = @splat(1), .kind = .file, .modified_ns = 1 } }
            else
                .{ .failed = .missing };
        }
        fn list(context: *anyopaque, _: std.mem.Allocator, folder: []const u8, _: []const u64, _: *const Cancelled) ?[]const []const u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.lists += 1;
            if (std.mem.eql(u8, folder, "one")) return &.{"new.png"};
            if (self.advance) self.clock.now = 2_000_000_000;
            return &.{};
        }
        fn release(_: *anyopaque) void {}
    };
    var clock: Clock = .{};
    var source: Source = .{ .clock = &clock };
    const delivery: state.OwnedFileDelivery = .{ .input = .{ .context = &source, .inspect_fn = Source.inspect }, .release_fn = Source.release, .stamp_fn = Source.stamp, .files_of_size_fn = Source.list };
    const receipts = [_]agent.OutputReceipt{
        try .init(@splat(1), "one/a.png", .{ .size_bytes = 4, .sha256 = @splat(1), .kind = .file, .modified_ns = 1 }),
        try .init(@splat(2), "two/b.png", .{ .size_bytes = 4, .sha256 = @splat(2), .kind = .file, .modified_ns = 1 }),
    };
    const cancelled: Cancelled = .init(false);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try findWithBudget(arena.allocator(), &delivery, &receipts, &.{}, &cancelled, .{ .io = std.testing.io, .test_now_ns = &clock.now, .deadline_ns = 2_000_000_000 });
    try std.testing.expectEqual(@as(usize, 2), source.lists);
    try std.testing.expectEqual(@as(usize, 0), result.items.len);
    // A later Run starts from the beginning; both folders can then be proved
    // empty, with the same shared clock for the two outputs.
    clock.now = 0;
    source.advance = false;
    const retry = try findWithBudget(arena.allocator(), &delivery, &receipts, &.{}, &cancelled, .{ .io = std.testing.io, .test_now_ns = &clock.now, .deadline_ns = 2_000_000_000 });
    try std.testing.expectEqual(@as(usize, 4), source.lists);
    try std.testing.expectEqual(@as(usize, 2), retry.items.len);
    try std.testing.expectEqualStrings("one/new.png", retry.items[0].now.?);
}

test "only a complete negative search settles an earlier output" {
    var disk: Disk = .{ .files = &.{} };
    const tracked = [_]state.TrackedOutput{.{ .id = @splat('a'), .locator = @constCast("gone.txt"), .recorded = .{ .size_bytes = 4, .sha256 = @splat(1) } }};
    const cancelled: Cancelled = .init(false);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const delivery = disk.delivery();
    const complete = try findWithBudget(arena.allocator(), &delivery, &.{}, &tracked, &cancelled, null);
    try std.testing.expectEqual(@as(usize, 0), complete.items.len);
    try std.testing.expectEqual(@as(usize, 1), complete.settled_ids.len);
    try std.testing.expectEqualSlices(u8, &tracked[0].id, &complete.settled_ids[0]);
    disk.listable = false;
    const incomplete = try findWithBudget(arena.allocator(), &delivery, &.{}, &tracked, &cancelled, null);
    try std.testing.expectEqual(@as(usize, 0), incomplete.settled_ids.len);
}

test "settled absence still stamps the original path and a restored file can be searched again" {
    var disk: Disk = .{ .files = &.{} };
    var tracked = [_]state.TrackedOutput{.{ .id = @splat('a'), .locator = @constCast("old.txt"), .recorded = .{ .size_bytes = 4, .sha256 = @splat(1) } }};
    const cancelled: Cancelled = .init(false);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const delivery = disk.delivery();
    const first = try findWithBudget(arena.allocator(), &delivery, &.{}, &tracked, &cancelled, null);
    try std.testing.expectEqual(@as(usize, 1), first.settled_ids.len);
    tracked[0].rename_settled = true;
    const second = try findWithBudget(arena.allocator(), &delivery, &.{}, &tracked, &cancelled, null);
    try std.testing.expectEqual(@as(usize, 1), disk.lists);
    try std.testing.expectEqual(@as(usize, 0), second.settled_ids.len);
    disk.files = &.{.{ .path = "old.txt", .byte = 1 }};
    const restored = try findWithBudget(arena.allocator(), &delivery, &.{}, &tracked, &cancelled, null);
    try std.testing.expectEqual(@as(usize, 1), restored.recovered_ids.len);
    try std.testing.expectEqual(@as(usize, 1), disk.lists);
    // It can be present at Run start and gone again when this search begins.
    tracked[0].before = .{ .size_bytes = 4, .sha256 = @splat(1), .kind = .file, .modified_ns = 1 };
    disk.files = &.{};
    const removed_in_run = try findWithBudget(arena.allocator(), &delivery, &.{}, &tracked, &cancelled, null);
    try std.testing.expectEqual(@as(usize, 2), disk.lists);
    try std.testing.expectEqual(@as(usize, 1), removed_in_run.settled_ids.len);
    tracked[0].rename_settled = false;
    tracked[0].before = null;
    const deleted_again = try findWithBudget(arena.allocator(), &delivery, &.{}, &tracked, &cancelled, null);
    try std.testing.expectEqual(@as(usize, 3), disk.lists);
    try std.testing.expectEqual(@as(usize, 1), deleted_again.settled_ids.len);
}

test "a renamed output is still found within the shared deadline" {
    const now_ns: u64 = 0;
    var disk: Disk = .{ .files = &.{.{ .path = "images/new.png", .byte = 1 }} };
    const delivery = disk.delivery();
    const shown = [_]agent.OutputReceipt{try .init(@splat(1), "images/old.png", .{ .size_bytes = 4, .sha256 = @splat(1), .kind = .file, .modified_ns = 1 })};
    const cancelled: Cancelled = .init(false);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const found = try findWithBudget(arena.allocator(), &delivery, &shown, &.{}, &cancelled, .{ .io = std.testing.io, .test_now_ns = &now_ns, .deadline_ns = search_limit_ns });
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
    try std.testing.expectEqualStrings("images/new.png", found.items[0].now.?);
}

test "a retained file source finds a renamed output through the bounded worker" {
    const Retain = struct {
        fn keep(_: *anyopaque) void {}
    };
    var disk: Disk = .{ .files = &.{.{ .path = "images/new.png", .byte = 1 }} };
    var delivery = disk.delivery();
    delivery.retain_fn = Retain.keep;
    const shown = [_]agent.OutputReceipt{try .init(@splat(1), "images/old.png", .{ .size_bytes = 4, .sha256 = @splat(1), .kind = .file, .modified_ns = 1 })};
    const pending: std.atomic.Value(state.PendingInterruption) = .init(.none);
    const exiting: Cancelled = .init(false);
    var capacity_waited_ms: ?u64 = null;
    var found = findBoundedFor(std.testing.io, 91, &delivery, &shown, &.{}, &pending, &exiting, std.math.maxInt(u64), &capacity_waited_ms) orelse return error.TestUnexpectedResult;
    defer found.arena.deinit();
    try std.testing.expectEqual(@as(usize, 1), found.result.items.len);
    try std.testing.expectEqualStrings("images/new.png", found.result.items[0].now.?);
    try std.testing.expectEqual(@as(?u64, null), capacity_waited_ms);
}

test "stop and exit abandon an OS-stuck scan without accumulating threads" {
    const Source = struct {
        pending: *std.atomic.Value(state.PendingInterruption),
        exiting: *Cancelled,
        stop: bool,
        released: Cancelled = .init(false),
        calls: std.atomic.Value(usize) = .init(0),
        fn stamp(context: *anyopaque, _: []const u8, _: *const Cancelled) state.OwnedFileDelivery.OutputStamp {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.calls.fetchAdd(1, .acq_rel);
            if (self.stop) self.pending.store(.user_cancel, .release) else self.exiting.store(true, .release);
            while (!self.released.load(.acquire)) std.atomic.spinLoopHint();
            return .gone;
        }
        fn inspect(_: *anyopaque, _: []const u8, _: *const Cancelled) agent.FileDeliveryInspection {
            return .{ .failed = .missing };
        }
        fn retain(_: *anyopaque) void {}
        fn release(_: *anyopaque) void {}
    };
    for ([_]bool{ true, false }) |stop| {
        var pending: std.atomic.Value(state.PendingInterruption) = .init(.none);
        var exiting: Cancelled = .init(false);
        var source: Source = .{ .pending = &pending, .exiting = &exiting, .stop = stop };
        defer {
            source.released.store(true, .release);
            while (hasDetachedScans(std.testing.io)) std.atomic.spinLoopHint();
        }
        const delivery: state.OwnedFileDelivery = .{ .input = .{ .context = &source, .inspect_fn = Source.inspect }, .release_fn = Source.release, .retain_fn = Source.retain, .stamp_fn = Source.stamp };
        const shown = [_]agent.OutputReceipt{try .init(@splat(1), "gone.txt", .{ .size_bytes = 4, .sha256 = @splat(1), .kind = .file, .modified_ns = 1 })};
        var capacity_waited_ms: ?u64 = null;
        try std.testing.expect(findBoundedFor(std.testing.io, 1, &delivery, &shown, &.{}, &pending, &exiting, std.math.maxInt(u64), &capacity_waited_ms) == null);
        try std.testing.expectEqual(@as(usize, 1), source.calls.load(.acquire));
        try std.testing.expect(hasDetachedScans(std.testing.io));
        const not_stopped: std.atomic.Value(state.PendingInterruption) = .init(.none);
        const not_exiting: Cancelled = .init(false);
        try std.testing.expect(findBounded(std.testing.io, 1, &delivery, &shown, &.{}, &not_stopped, &not_exiting, &capacity_waited_ms) == null);
        try std.testing.expectEqual(@as(usize, 1), source.calls.load(.acquire));
        source.released.store(true, .release);
        while (hasDetachedScans(std.testing.io)) std.atomic.spinLoopHint();
    }
}

test "four in-flight scans are a hard cap; another workspace waits for a released slot" {
    var registry: ScanRegistry = .{};
    var tokens: [max_inflight_rename_scans]SlotToken = undefined;
    for (&tokens, 0..) |*token, index| {
        token.* = switch (registry.tryAcquire(std.testing.io, @intCast(index + 1))) {
            .slot => |slot| slot,
            else => return error.TestUnexpectedResult,
        };
    }
    try std.testing.expect(switch (registry.tryAcquire(std.testing.io, 5)) {
        .full => true,
        else => false,
    });
    const pending: std.atomic.Value(state.PendingInterruption) = .init(.none);
    const exiting: Cancelled = .init(false);
    try std.testing.expectEqual(ScanRegistry.Wait.capacity_timeout, registry.waitForRoom(std.testing.io, 5, 0, &pending, &exiting));
    const unfinished: std.atomic.Value(bool) = .init(false);
    registry.markAbandoned(std.testing.io, tokens[0], &unfinished);
    try std.testing.expect(switch (registry.tryAcquire(std.testing.io, 1)) {
        .abandoned => true,
        else => false,
    });

    const WaitJob = struct {
        registry: *ScanRegistry,
        pending: *const std.atomic.Value(state.PendingInterruption),
        exiting: *const Cancelled,
        result: ScanRegistry.Wait = .capacity_timeout,
        finished: Cancelled = .init(false),
        fn run(self: *@This()) void {
            self.result = self.registry.waitForRoom(std.testing.io, 5, std.math.maxInt(u64), self.pending, self.exiting);
            self.finished.store(true, .release);
        }
    };
    var job: WaitJob = .{ .registry = &registry, .pending = &pending, .exiting = &exiting };
    const thread = try std.Thread.spawn(.{}, WaitJob.run, .{&job});
    while (true) {
        registry.mutex.lockUncancelable(std.testing.io);
        const registered = registry.waiters != null;
        registry.mutex.unlock(std.testing.io);
        if (registered or job.finished.load(.acquire)) break;
        std.atomic.spinLoopHint();
    }
    registry.release(std.testing.io, tokens[0]);
    thread.join();
    try std.testing.expectEqual(ScanRegistry.Wait.retry, job.result);
    const fifth = switch (registry.tryAcquire(std.testing.io, 5)) {
        .slot => |slot| slot,
        else => return error.TestUnexpectedResult,
    };
    registry.release(std.testing.io, fifth);
    for (tokens[1..]) |token| registry.release(std.testing.io, token);
    try std.testing.expect(!registry.hasActive(std.testing.io));
}

test "stop between scan completion and slot release does not abandon the workspace" {
    var registry: ScanRegistry = .{};
    const first = switch (registry.tryAcquire(std.testing.io, 31)) {
        .slot => |slot| slot,
        else => return error.TestUnexpectedResult,
    };
    // Force the old exposed interval: the scan has finished, but its slot
    // has not yet been returned. Stop must not classify it as stuck.
    var done: std.atomic.Value(bool) = .init(true);
    registry.markAbandoned(std.testing.io, first, &done);
    const next = switch (registry.tryAcquire(std.testing.io, 31)) {
        .slot => |slot| slot,
        else => return error.TestUnexpectedResult,
    };
    registry.release(std.testing.io, next);
    registry.release(std.testing.io, first);
    try std.testing.expect(!registry.hasActive(std.testing.io));

    const blocked = switch (registry.tryAcquire(std.testing.io, 32)) {
        .slot => |slot| slot,
        else => return error.TestUnexpectedResult,
    };
    done.store(false, .release);
    registry.markAbandoned(std.testing.io, blocked, &done);
    try std.testing.expect(switch (registry.tryAcquire(std.testing.io, 32)) {
        .abandoned => true,
        else => false,
    });
    var finished: std.Io.Event = .unset;
    registry.complete(std.testing.io, blocked, &done, &finished);
    try std.testing.expect(done.load(.acquire) and finished.isSet());
    const retried = switch (registry.tryAcquire(std.testing.io, 32)) {
        .slot => |slot| slot,
        else => return error.TestUnexpectedResult,
    };
    registry.release(std.testing.io, retried);
}
