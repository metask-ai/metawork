//! Watching the conversations Tasks share: who has each, what was written
//! there, and asking a holder to let go (docs/product-architecture.md,
//! "共享会话"). Only Tasks somebody can see are watched.
//!
//! Every call goes to the execution process and can wait for a disk, so all
//! of them are made on one thread of their own, one after another. What they
//! find comes back to the main thread, which checks that the Task is still
//! the same before it believes it. The thread starts with the first shared
//! Task; without one there is no thread, and no timer.

const std = @import("std");
const Runtime = @import("runtime.zig").Runtime;
const ReadbackTimer = @import("history_writer.zig").ReadbackTimer;
const executor_impl = @import("product_control_executor");
const agent = @import("metawork_agent_contract");
const product_task = @import("metawork_product_task");
const shared_tasks = @import("shared_tasks.zig");
const reading = @import("shared_reading.zig");

const access = agent.shared_access;
const sharing = product_task.sharing;
const facts = sharing.facts;
const Allocator = std.mem.Allocator;
const SharedTarget = product_task.Runtime.SharedTarget;

/// Rows of the list looked at together. AgentCore takes this many at once.
pub const max_rows = access.max_looked;
/// A look or a reading that takes longer than this is recorded, its wait for
/// the thread included.
const slow_call_ms = 2_000;
/// So is a view that goes on saying "checking" for longer than this.
const long_checking_ms = 5_000;
/// How often at most one of each kind is recorded.
const slow_interval_ms = std.time.ms_per_min;
/// Calls waiting for the thread. One Task has at most one of each kind.
const queue_capacity = 256;
/// How long after a failure what the history names is read again.
const adopted_retry_ms = 10_000;

pub const Configuration = struct {
    timer: ReadbackTimer = .{},
    /// The shared folder in use, or null when there is none. Called on the
    /// watching thread: it may wait. What it returns stays valid.
    root_context: ?*anyopaque = null,
    root_fn: *const fn (?*anyopaque) ?[]const u8 = noRoot,
    /// How long an opening waits for a look to say whether the Task's folder
    /// is the one in use.
    place_wait_ms: i64 = 10_000,

    fn noRoot(_: ?*anyopaque) ?[]const u8 {
        return null;
    }
};

pub const Pace = enum {
    /// On screen while somebody was asked to let go.
    asking,
    on_screen,
    /// On screen, and MetaWork is behind another application.
    behind,
    row,

    pub fn ms(self: Pace) i64 {
        return switch (self) {
            .asking => 500,
            .on_screen => 2_000,
            .behind => 10_000,
            .row => 5_000,
        };
    }
};

/// Reading takes as long as the conversation is long. However often it
/// changes, at most a tenth of the time goes into it.
pub fn readAgainAt(started_ms: i64, took_ms: i64) i64 {
    return started_ms + 10 * took_ms;
}

const Entry = struct {
    looking: bool = false,
    /// A look result is being applied before its possible follow-up is queued.
    settling_look: bool = false,
    /// Asked for while one was under way: that one may have come too early.
    look_again: bool = false,
    looked_at: ?i64 = null,
    /// The last look fell into a change of MetaWork's own and was not taken in.
    missed: bool = false,
    reading: bool = false,
    /// The opening in which the one in-flight read was queued.
    reading_generation: u64 = 0,
    /// Invalidates reads queued before this Task last closed.
    opening_generation: u64 = 0,
    read_wanted: bool = false,
    read_not_before: i64 = 0,
    /// The hint of the last look, which a reading started now belongs to.
    hint: facts.Hint = .{},
    writer: ?sharing.shown.Product = null,
    /// What the last look that could tell said of the Task's folder.
    place: ?Place = null,
    /// An opening that waits for that.
    waiting: ?struct { from_copy: bool, until_ms: i64 } = null,
    content: ?Content = null,
    loaded: u64 = 0,
    adopted: Adopted = .{},
    /// The view says "checking" since then. `judged` once that was long, and
    /// `told` when it was recorded.
    checking: ?struct { since_ms: i64, judged: bool = false, told: bool = false } = null,

    fn deinit(self: *Entry, allocator: Allocator) void {
        if (self.content) |*content| content.deinit(allocator);
        self.adopted.clear(allocator);
        self.* = undefined;
    }
};

/// What was written elsewhere, as it was read last.
pub const Content = struct {
    version: u64,
    content_id: facts.ContentId,
    total: u64,
    begins: u64,
    rewritten: bool,
    compact_boundary: u64,
    tail: ?[32]u8,
    /// What MetaWork had confirmed when it was read.
    own: ?reading.Known,
    after_run: ?u64,
    /// Readings that follow one another. Each owns its messages.
    pieces: std.ArrayList(Piece) = .empty,
    bytes: usize = 0,

    /// Whether the history has taken it in, now that MetaWork confirmed `own`.
    /// After somebody went back it is the whole conversation and begins before
    /// anything of MetaWork's, so there only another confirmation says so.
    fn takenIn(self: *const Content, own: ?reading.Known) bool {
        if (self.rewritten) {
            const before = self.own orelse return own != null;
            return !before.eql(own orelse return true);
        }
        return self.begins < if (own) |known| known.count else 0;
    }

    fn deinit(self: *Content, allocator: Allocator) void {
        freePieces(&self.pieces, allocator);
        self.* = undefined;
    }
};

const Piece = struct { arena: std.heap.ArenaAllocator.State, messages: []const access.Message, bytes: usize };

fn freePieces(pieces: *std.ArrayList(Piece), allocator: Allocator) void {
    for (pieces.items) |piece| {
        var arena = piece.arena.promote(allocator);
        arena.deinit();
    }
    pieces.deinit(allocator);
    pieces.* = .empty;
}

const Segment = std.meta.Child(@FieldType(SharedTarget, "segments"));

/// The parts of the conversation the history has taken in, read back for the
/// Task on screen.
const Adopted = struct {
    /// What is held, or asked for, is of these. Null: of none.
    places: ?Places = null,
    state: @FieldType(sharing.shown.Adopted, "state") = .loading,
    version: ?u64 = null,
    pieces: std.ArrayList(Piece) = .empty,
    wanted: bool = false,
    reading: bool = false,
    not_before: i64 = 0,

    fn clear(self: *Adopted, allocator: Allocator) void {
        freePieces(&self.pieces, allocator);
        // One under way still answers, and is told from what is wanted then.
        self.* = .{ .reading = self.reading };
    }
};

/// Tells one list of segments from another. The history only adds to it, or
/// begins it anew.
const Places = struct {
    count: usize,
    first: u64,
    last: u64,

    fn of(segments: []const Segment) ?Places {
        if (segments.len == 0) return null;
        return .{ .count = segments.len, .first = segments[0].first_message, .last = segments[segments.len - 1].last_message };
    }

    /// Whether `segments` are these and maybe more.
    fn goesOn(self: Places, segments: []const Segment) bool {
        return segments.len >= self.count and std.meta.eql(of(segments[0..self.count]), self);
    }
};

/// What the log calls slow. `checking` is recorded while it lasts, and
/// `checking_over` when one that was recorded ends.
const Slow = enum { look, read, checking, checking_over };

/// When the next one of a kind may be recorded, and how many were left out
/// since the last one.
const SlowLimit = struct {
    next_ms: ?i64 = null,
    suppressed: u64 = 0,

    /// How many were left out before this one. Null when it is left out too.
    fn take(self: *SlowLimit, now_ms: i64) ?u64 {
        if (self.next_ms) |next| if (now_ms < next) {
            self.suppressed +|= 1;
            return null;
        };
        const left_out = self.suppressed;
        self.* = .{ .next_ms = now_ms + slow_interval_ms };
        return left_out;
    }
};

const Job = struct {
    arena: std.heap.ArenaAllocator,
    watch: *Watch,
    io: std.Io,
    port: agent.RuntimePort,
    notify: @import("runtime.zig").ChangeNotifier,
    work: Work,
    /// When it was queued.
    started_ms: i64,
    /// Null when it never ran.
    ran: ?struct { began_ms: i64, ended_ms: i64 } = null,
    cancelled: bool = false,

    const Work = union(enum) {
        look: struct {
            tasks: []const Target,
            /// Every folder some Task has something saved in.
            used: []const []const u8,
            workspace: []const u8,
            seen: ?[]const Seen = null,
        },
        read: struct {
            target: Target,
            opening_generation: u64,
            plan: reading.Plan,
            hint: facts.Hint,
            took_ms: i64 = 0,
            content: ?reading.Content = null,
        },
        adopted: struct {
            target: Target,
            opening_generation: u64,
            places: Places,
            plan: reading.RangePlan,
            messages: reading.RangeError![]const access.Message = error.SessionUnreadable,
        },
        handoff: struct {
            target: Target,
            workspace: []const u8,
            withdraw: ?facts.RequestId,
            answer: access.HandoffAnswer = .{ .refused = .failed },
        },
    };

    fn execute(context: *anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(context));
        const began_ms = nowOf(self.io);
        self.run() catch {};
        self.ran = .{ .began_ms = began_ms, .ended_ms = nowOf(self.io) };
        self.finish();
    }

    fn cancel(context: *anyopaque) void {
        const self: *Job = @ptrCast(@alignCast(context));
        self.cancelled = true;
        self.finish();
    }

    fn finish(self: *Job) void {
        const watch = self.watch;
        const io = self.io;
        const notify = self.notify;
        watch.mutex.lockUncancelable(io);
        // Room was made when the job was queued.
        watch.done.appendAssumeCapacity(self);
        watch.mutex.unlock(io);
        _ = notify.notify();
    }

    fn run(self: *Job) !void {
        const arena = self.arena.allocator();
        switch (self.work) {
            .look => |*work| work.seen = try lookAt(arena, self.io, self.port, self.watch.configuration, work.workspace, work.tasks, work.used),
            .read => |*work| {
                const started = nowOf(self.io);
                defer work.took_ms = nowOf(self.io) - started;
                work.content = try reading.load(arena, self.port, work.plan);
            },
            .adopted => |*work| work.messages = reading.loadRanges(self.arena.child_allocator, arena, self.port, work.plan),
            .handoff => |*work| work.answer = try self.port.requestSharedHandoff(arena, .{
                .workspace = work.workspace,
                .session_id = &work.target.session_id,
                .withdraw = work.withdraw,
            }),
        }
    }
};

const Target = struct {
    task_id: u64,
    session_id: [24]u8,
    root: []const u8 = "",
    published: bool = false,
    /// Something was said in it, saved or not: a new conversation would lack that.
    begun: bool = true,
    /// As they were when the look began.
    own_changes: ?@FieldType(SharedTarget, "own_changes") = null,
};

/// Whether the folder a Task was saved in is the one in use, `root`, which
/// stays valid.
const Place = struct { root: []const u8, elsewhere: bool };

/// The shared folder in use, by one look or one opening.
const Folder = union(enum) {
    /// Not looked at, or not made yet.
    unsaid,
    there,
    /// It was used and is not there, or cannot be read: a Task created now
    /// cannot be shared. Its path, which stays valid.
    gone: []const u8,
};

/// Null: nothing can be said, not even that the folder is missing.
const Seen = ?struct {
    observation: facts.Observation,
    folder: Folder = .unsaid,
    place: ?Place = null,
    writer: ?sharing.shown.Product = null,
    /// Of a session that is there: its title, when somebody chose one, and
    /// whether it is archived.
    named: ?struct { title: ?[]const u8, title_by_user: bool, archived: bool } = null,
};

/// How to open the Task's conversation. Null while a look has to say first
/// whether it lies in the folder in use, as when that was moved and a link was
/// left in its place: `open_planned` follows. On the main thread, which never
/// looks at the disk for it.
pub fn planOpening(self: *Runtime, task_id: u64, from_copy: bool) ?sharing.opening.Plan {
    const watch = &self.shared_watch;
    const target = self.task_runtime.sharedTarget(task_id) orelse return .not_shared;
    const entry = watch.entryOf(self.allocator, task_id) catch return .{ .root = .unavailable };
    entry.waiting = null;
    if (watch.configuration.root_fn(watch.configuration.root_context)) |root| {
        if (!agent.saved_change.spelledAlike(root, target.root)) {
            const place = if (entry.place) |known| (if (agent.saved_change.spelledAlike(known.root, root)) known else null) else null;
            if (place == null) {
                entry.waiting = .{ .from_copy = from_copy, .until_ms = shared_tasks.nowMs(self) + watch.configuration.place_wait_ms };
                look(self, task_id);
                return null;
            }
            if (place.?.elsewhere) return .{ .root = .moved };
        }
    }
    return self.task_runtime.planSharedOpening(task_id, from_copy);
}

/// Goes on with an opening that waited for a look, now that one came back.
fn goOnOpening(self: *Runtime, task_id: u64) void {
    const entry = self.shared_watch.entries.getPtr(task_id) orelse return;
    const waiting = entry.waiting orelse return;
    if (entry.place == null) return;
    const plan = planOpening(self, task_id, waiting.from_copy) orelse return;
    _ = shared_tasks.send(self, task_id, .{ .open_planned = plan });
}

/// Openings whose look does not come, or said nothing. One is looked for again
/// until its time is over; then the message goes back, with the folder said to
/// be out of reach.
fn endWaiting(self: *Runtime) void {
    var after: u64 = 0;
    while (self.task_runtime.nextSharedTask(after)) |task_id| : (after = task_id) {
        const entry = self.shared_watch.entries.getPtr(task_id) orelse continue;
        const waiting = entry.waiting orelse continue;
        if (shared_tasks.nowMs(self) >= waiting.until_ms) {
            entry.waiting = null;
            _ = shared_tasks.send(self, task_id, .{ .open_planned = .{ .root = .unavailable } });
        } else if (!entry.looking) look(self, task_id);
    }
}

/// One look at sessions of one workspace, on the watching thread.
fn lookAt(
    arena: Allocator,
    io: std.Io,
    port: anytype,
    configuration: Configuration,
    workspace: []const u8,
    targets: []const Target,
    used: []const []const u8,
) ![]const Seen {
    const seen = try arena.alloc(Seen, targets.len);
    @memset(seen, null);
    const root = configuration.root_fn(configuration.root_context);
    const usable = if (root) |path| opened: {
        var directory = std.Io.Dir.openDirAbsolute(io, path, .{}) catch break :opened false;
        directory.close(io);
        break :opened true;
    } else false;
    const folder: Folder = if (usable) .there else if (root) |path| gone: {
        if (!agent.saved_session.isUnmade(io, path)) break :gone .{ .gone = path };
        for (used) |saved| if (try agent.saved_change.sameDirectory(arena, io, path, saved) != .no) break :gone .{ .gone = path };
        break :gone .unsaid;
    } else .unsaid;
    const ids = try arena.alloc([]const u8, targets.len);
    for (ids, targets) |*id, *target| id.* = &target.session_id;
    const looked: []const access.Looked = if (usable)
        (try port.lookAtShared(arena, .{ .workspace = workspace, .session_ids = ids })) orelse return seen
    else
        &.{};
    for (seen, targets, 0..) |*target_seen, target, index| {
        const same: agent.saved_change.Same = if (root == null or target.root.len == 0) .yes else try agent.saved_change.sameDirectory(arena, io, root.?, target.root);
        const place: ?Place = if (root) |path| .{ .root = path, .elsewhere = same == .no } else null;
        if (usable and same == .yes) switch (looked[index]) {
            .present => |*present| {
                target_seen.* = .{
                    .observation = .{ .present = presentOf(present) },
                    .folder = folder,
                    .place = place,
                    .writer = if (present.writer) |writer| productOf(writer) else null,
                    .named = .{ .title = present.title, .title_by_user = present.title_by_user, .archived = present.archived },
                };
                continue;
            },
            .absent => {},
        };
        // Only AgentCore knows of a deletion. Whatever else is missing may
        // come back with the folder, and nothing is let go of for it.
        target_seen.* = .{
            .folder = folder,
            .place = place,
            .observation = sharing.opening.judgeAbsence(.{
                // A Task that never ran needs no folder yet. Its first message
                // makes one where none was, and where one is gone the Task goes
                // on without sharing.
                .root = if ((!usable or same == .unsaid) and (root == null or target.begun)) .unavailable else if (same == .no) .moved else .usable,
                .published = target.published,
                .deleted = usable and same == .yes and looked[index].absent.deleted,
            }),
        };
    }
    return seen;
}

fn productOf(product: access.Product) sharing.shown.Product {
    return switch (product) {
        .metacodes => .metacodes,
        .metawork => .metawork,
        .other => .other,
    };
}

fn nameOf(product: access.Product) ?facts.ProductName {
    return if (product == .other) null else facts.ProductName.of(@tagName(product));
}

fn presentOf(present: *const access.Present) facts.Present {
    return .{
        .holder = if (present.holder) |holder| .{
            .product = nameOf(holder.product),
            .pid = holder.pid,
            .phase = switch (holder.phase) {
                .syncing => .syncing,
                .idle => .idle,
                .run => .{ .busy = .run },
                .compact => .{ .busy = .compact },
                .awaiting_user => .{ .busy = .awaiting_user },
                .background_job => .{ .busy = .background_job },
                .migrating => .{ .busy = .migrating },
                .yielding => .yielding,
                .unknown => .unknown,
            },
            .phase_since_ms = holder.phase_since_ms,
            .wakeups = holder.wakeups,
            // One of this window's own is on its way out: it is not asked.
            .can_hand_over = holder.can_hand_over and !holder.self,
        } else null,
        .request = if (present.request) |request| .{ .id = request.id, .product = nameOf(request.product), .mine = request.mine } else null,
        .reply = if (present.reply) |answer| .{ .id = answer.id, .reason = refusalOf(answer.reason) } else null,
        .hint = .{
            .messages = present.messages,
            .modified_ns = present.modified_ns,
            .bytes = present.bytes,
            .compact_boundary = present.compact_boundary,
        },
        .format_supported = present.format_supported,
    };
}

fn refusalOf(refusal: access.Refusal) facts.Refusal {
    return switch (refusal) {
        .run => .run,
        .compact => .compact,
        .awaiting_user => .awaiting_user,
        .background_job => .background_job,
        .migrating => .migrating,
        .syncing => .syncing,
        .host_queue => .host_queue,
        .host_busy => .host_busy,
        .share_copy_unsaved => .share_copy_unsaved,
        .unsupported => .unsupported,
        .request_pending => .request_pending,
        // The next look says it is a newer format.
        .newer_format, .failed => .failed,
    };
}

pub const Watch = struct {
    configuration: Configuration = .{},
    executor: ?*executor_impl.Executor = null,
    mutex: std.Io.Mutex = .init,
    done: std.ArrayList(*Job) = .empty,
    /// Queued or running, on the main thread's account.
    in_flight: usize = 0,
    entries: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    screen: ?u64 = null,
    rows: std.ArrayList(u64) = .empty,
    in_front: bool = true,
    next_version: u64 = 1,
    /// The shared folder, while it was used before and is not there.
    folder_gone: ?[]const u8 = null,
    armed: bool = false,
    stopped: bool = false,
    slow: std.EnumArray(Slow, SlowLimit) = .initFill(.{}),

    /// After this nothing is asked. A request under way is waited for, so
    /// one that was written can still be taken back by whoever quits.
    pub fn shutdown(self: *Watch, io: std.Io, allocator: Allocator) void {
        if (self.stopped) return;
        self.stopped = true;
        if (self.configuration.timer.enabled) self.configuration.timer.cancel(self.configuration.timer.context);
        const executor = self.executor orelse return;
        executor.shutdown();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.done.items) |job| destroy(job, allocator);
        self.done.clearRetainingCapacity();
        self.in_flight = 0;
    }

    /// After `shutdown`.
    pub fn deinit(self: *Watch, allocator: Allocator) void {
        if (self.executor) |executor| executor.deinit();
        self.done.deinit(allocator);
        var entries = self.entries.valueIterator();
        while (entries.next()) |entry| entry.deinit(allocator);
        self.entries.deinit(allocator);
        self.rows.deinit(allocator);
        self.* = undefined;
    }

    fn entryOf(self: *Watch, allocator: Allocator, task_id: u64) Allocator.Error!*Entry {
        const found = try self.entries.getOrPut(allocator, task_id);
        if (!found.found_existing) found.value_ptr.* = .{};
        return found.value_ptr;
    }

    /// A callback during look settlement may insert another entry and move
    /// the hash table. Never keep an Entry pointer across that callback.
    fn endSettlingLook(self: *Watch, task_id: u64) void {
        if (self.entries.getPtr(task_id)) |entry| entry.settling_look = false;
    }

    /// The messages of a version a view names. Null once it is another one.
    pub fn piecesOf(self: *const Watch, task_id: u64, version: u64) ?[]const Piece {
        const entry = self.entries.getPtr(task_id) orelse return null;
        if (entry.content) |*content| if (content.version == version) return content.pieces.items;
        return if (entry.adopted.version == version) entry.adopted.pieces.items else null;
    }
};

fn destroy(job: *Job, allocator: Allocator) void {
    job.arena.deinit();
    allocator.destroy(job);
}

fn nowOf(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

/// Queues `work`, whose memory is `arena`'s. False when it was not taken, and
/// then the arena is gone.
fn queue(self: *Runtime, arena: std.heap.ArenaAllocator, work: Job.Work) bool {
    return tryQueue(self, arena, work) catch {
        var owned = arena;
        owned.deinit();
        return false;
    };
}

fn tryQueue(self: *Runtime, arena: std.heap.ArenaAllocator, work: Job.Work) !bool {
    const watch = &self.shared_watch;
    if (watch.stopped or self.shutting_down) return error.Stopped;
    if (watch.executor == null) watch.executor = try .create(self.io, self.allocator, .{ .worker_count = 1, .queue_capacity = queue_capacity });
    {
        watch.mutex.lockUncancelable(self.io);
        defer watch.mutex.unlock(self.io);
        try watch.done.ensureTotalCapacity(self.allocator, watch.in_flight + 1);
    }
    const job = try self.allocator.create(Job);
    errdefer self.allocator.destroy(job);
    job.* = .{
        .arena = arena,
        .watch = watch,
        .io = self.io,
        .port = self.agent_runtime.*,
        .notify = self.change_notifier,
        .work = work,
        .started_ms = shared_tasks.nowMs(self),
    };
    try watch.executor.?.enqueue(.{ .identity = job, .context = job, .execute_fn = Job.execute, .cancel_fn = Job.cancel });
    watch.in_flight += 1;
    return true;
}

/// Looks at the Task now, or right after the look under way.
pub fn look(self: *Runtime, task_id: u64) void {
    const entry = self.shared_watch.entryOf(self.allocator, task_id) catch return;
    if (entry.looking) {
        entry.look_again = true;
        return;
    }
    startLook(self, &.{task_id}) catch {};
}

/// A change of MetaWork's own is over, whatever came of it. No look was taken
/// in since it began, so the next one is at once. An opening under way tells by
/// itself what it finds, unless it waits for a look too; and a row is looked at
/// again where a look was missed.
pub fn changeOver(self: *Runtime, task_id: u64) void {
    const target = self.task_runtime.sharedTarget(task_id) orelse return;
    const entry = self.shared_watch.entries.getPtr(task_id);
    switch (target.state.*) {
        .viewer => |viewer| if (viewer.opening == null or (entry != null and entry.?.waiting != null)) look(self, task_id),
        .closed => if (entry) |row| if (row.missed) look(self, task_id),
        .writer => {},
    }
}

/// One look at Tasks of one workspace. Those that share nothing are left out.
fn startLook(self: *Runtime, task_ids: []const u64) !void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    var queued = false;
    defer if (!queued) arena.deinit();
    const memory = arena.allocator();
    var targets: std.ArrayList(Target) = .empty;
    var workspace: []const u8 = "";
    for (task_ids) |task_id| {
        const target = self.task_runtime.sharedTarget(task_id) orelse continue;
        if (target.deleting) continue;
        if (targets.items.len == 0) workspace = try memory.dupe(u8, target.workspace);
        try targets.append(memory, .{ .task_id = task_id, .session_id = target.session_id.*, .root = try memory.dupe(u8, target.root), .published = target.published, .begun = target.published or target.anything_said, .own_changes = target.own_changes });
        _ = try self.shared_watch.entryOf(self.allocator, task_id);
    }
    if (targets.items.len == 0) return;
    const used = try self.task_runtime.sharedFoldersUsed(memory);
    const now = shared_tasks.nowMs(self);
    // From here `queue` disposes of the memory.
    queued = true;
    if (!queue(self, arena, .{ .look = .{ .tasks = targets.items, .used = used, .workspace = workspace } })) return;
    for (targets.items) |target| {
        const entry = self.shared_watch.entries.getPtr(target.task_id).?;
        entry.looking = true;
        entry.looked_at = now;
    }
}

/// Reads what is new, at once or when it is due. False when it cannot be
/// asked for.
pub fn read(self: *Runtime, task_id: u64) bool {
    const entry = self.shared_watch.entryOf(self.allocator, task_id) catch return false;
    if (readAlreadyUnderway(entry)) return true;
    // Opening waits for what it reads, and has a time limit.
    const opening = if (self.task_runtime.sharedTarget(task_id)) |target| target.state.* == .writer else false;
    if (!opening and shared_tasks.nowMs(self) < entry.read_not_before) {
        entry.read_wanted = true;
        return true;
    }
    entry.read_wanted = false;
    const target = self.task_runtime.sharedTarget(task_id) orelse return false;
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    const copied = copy: {
        const memory = arena.allocator();
        const workspace = memory.dupe(u8, target.workspace) catch break :copy null;
        const session_id = memory.dupe(u8, target.session_id) catch break :copy null;
        break :copy .{ workspace, session_id };
    } orelse {
        arena.deinit();
        return false;
    };
    const queued = queue(self, arena, .{ .read = .{
        .target = .{ .task_id = task_id, .session_id = target.session_id.* },
        .opening_generation = entry.opening_generation,
        .hint = entry.hint,
        .plan = .{
            .workspace = copied[0],
            .session_id = copied[1],
            .shown = if (entry.content) |*content| (if (content.rewritten or content.total == 0) null else .{ .count = content.total, .tail = content.tail, .version = content.content_id, .compact_boundary = content.compact_boundary }) else null,
            .own = knownOf(self, &target),
            .messages = entry.hint.messages,
        },
    } });
    if (queued) {
        entry.reading = true;
        entry.reading_generation = entry.opening_generation;
    }
    return queued;
}

fn readAlreadyUnderway(entry: *Entry) bool {
    if (!entry.reading) return false;
    if (entry.reading_generation != entry.opening_generation) entry.read_wanted = true;
    return true;
}

/// What MetaWork has of the conversation itself. It reads through the Runs, so
/// it is not for every pass.
fn knownOf(self: *const Runtime, target: *const SharedTarget) ?reading.Known {
    return .{
        .count = target.own_count orelse return null,
        .tail = target.own_tail,
        .last_turn = self.task_runtime.sharedLastTurn(target.task_id),
        .version = facts.ContentId.of(target.own_version.?),
        .least = self.task_runtime.sharedLeast(target.task_id),
        .compact_boundary = target.own_boundary,
    };
}

/// The user asks again after a look or a reading that failed.
pub fn retry(self: *Runtime, task_id: u64) bool {
    if (self.task_runtime.sharedTarget(task_id) == null) return false;
    if (self.shared_watch.entries.getPtr(task_id)) |entry| {
        entry.read_not_before = 0;
        entry.adopted.not_before = 0;
        if (entry.adopted.state == .failed) entry.adopted.wanted = true;
    }
    look(self, task_id);
    return true;
}

/// Asks the holder to let go, or takes that back.
pub fn handoff(self: *Runtime, task_id: u64, withdraw: ?facts.RequestId) bool {
    const target = self.task_runtime.sharedTarget(task_id) orelse return false;
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    const workspace = arena.allocator().dupe(u8, target.workspace) catch {
        arena.deinit();
        return false;
    };
    return queue(self, arena, .{ .handoff = .{
        .target = .{ .task_id = task_id, .session_id = target.session_id.* },
        .workspace = workspace,
        .withdraw = withdraw,
    } });
}

/// Nothing is asked any more, and what MetaWork still waits with is taken back:
/// nobody is to let go for an application that has quit.
pub fn quit(self: *Runtime) void {
    const watch = &self.shared_watch;
    if (!watch.stopped) if (watch.executor) |executor| {
        executor.shutdown();
        // Asked, or to be taken back, when the thread ended.
        for (watch.done.items) |job| if (job.work == .handoff) {
            const asked = &job.work.handoff;
            const id = asked.withdraw orelse switch (asked.answer) {
                .requested => |id| id,
                else => continue,
            };
            if (asked.withdraw == null or job.cancelled) takeBack(self, asked.workspace, &asked.target.session_id, id);
        };
        var after: u64 = 0;
        while (self.task_runtime.nextSharedTask(after)) |task_id| : (after = task_id) {
            const target = self.task_runtime.sharedTarget(task_id).?;
            if (sharing.machine.requestOf(target.state)) |id| takeBack(self, target.workspace, target.session_id, id);
        }
    };
    watch.shutdown(self.io, self.allocator);
}

fn takeBack(self: *Runtime, workspace: []const u8, session_id: *const [24]u8, id: facts.RequestId) void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    // A request nobody takes back runs out by itself.
    _ = self.agent_runtime.requestSharedHandoff(arena.allocator(), .{ .workspace = workspace, .session_id = session_id, .withdraw = id }) catch {};
}

/// Takes in what the watching thread found. True when a view tells something
/// else than before.
pub fn serve(self: *Runtime) bool {
    const watch = &self.shared_watch;
    if (watch.executor == null or watch.stopped) return false;
    const revision = self.revision;
    while (true) {
        const job = taken: {
            watch.mutex.lockUncancelable(self.io);
            defer watch.mutex.unlock(self.io);
            break :taken if (watch.done.items.len == 0) null else watch.done.orderedRemove(0);
        } orelse break;
        watch.in_flight -= 1;
        noteCall(self, job);
        // A reading's messages stay in its memory when they are kept.
        if (!settle(self, job)) job.arena.deinit();
        self.allocator.destroy(job);
    }
    arm(self);
    return self.revision != revision;
}

/// Records a look or a reading that took long. Looks at rows are made
/// together, and the first of them stands for all.
fn noteCall(self: *Runtime, job: *const Job) void {
    const ran = job.ran orelse return;
    const call: struct { kind: Slow, task_id: u64 } = switch (job.work) {
        .look => |*looked| .{ .kind = .look, .task_id = looked.tasks[0].task_id },
        .read => |*done| .{ .kind = .read, .task_id = done.target.task_id },
        .adopted => |*done| .{ .kind = .read, .task_id = done.target.task_id },
        .handoff => return,
    };
    if (ran.ended_ms - job.started_ms <= slow_call_ms) return;
    _ = recordSlow(self, call.kind, call.task_id, ran.began_ms - job.started_ms, ran.ended_ms - ran.began_ms);
}

/// Records a view that has said "checking" for long, and how long it did in
/// the end.
fn noteChecking(self: *Runtime, task_id: u64, entry: *Entry, checking: bool) void {
    const now = shared_tasks.nowMs(self);
    if (!checking) {
        if (entry.checking) |stretch| if (stretch.told) {
            _ = recordSlow(self, .checking_over, task_id, 0, now - stretch.since_ms);
        };
        entry.checking = null;
        return;
    }
    const stretch = if (entry.checking) |*value| value else {
        entry.checking = .{ .since_ms = now };
        return;
    };
    if (stretch.judged or now - stretch.since_ms <= long_checking_ms) return;
    stretch.judged = true;
    stretch.told = recordSlow(self, .checking, task_id, 0, now - stretch.since_ms);
}

/// False when it was left out.
fn recordSlow(self: *Runtime, kind: Slow, task_id: u64, waited_ms: i64, took_ms: i64) bool {
    const sink = self.log_sink orelse return false;
    const watch = &self.shared_watch;
    const suppressed: u64 = if (kind == .checking_over) 0 else watch.slow.getPtr(kind).take(shared_tasks.nowMs(self)) orelse return false;
    sink.record(.info, .@"task.shared_look_slow", .{
        .task_id = task_id,
        .kind = kind,
        .waited_ms = waited_ms,
        .took_ms = took_ms,
        .in_front = watch.in_front,
        .suppressed = suppressed,
    });
    return true;
}

/// The Task the answer was for, if it is still that conversation.
fn current(self: *Runtime, target: Target) ?SharedTarget {
    const now = self.task_runtime.sharedTarget(target.task_id) orelse return null;
    return if (std.mem.eql(u8, now.session_id, &target.session_id)) now else null;
}

/// True when the job's memory was kept.
fn settle(self: *Runtime, job: *Job) bool {
    const watch = &self.shared_watch;
    switch (job.work) {
        .look => |looked| {
            for (looked.tasks, 0..) |target, index| {
                const entry = watch.entries.getPtr(target.task_id) orelse continue;
                entry.settling_look = true;
                defer watch.endSettlingLook(target.task_id);
                entry.looking = false;
                const again = entry.look_again;
                entry.look_again = false;
                const now = current(self, target) orelse continue;
                // Whoever seemed to have it may be MetaWork, and its title and
                // archive mark those from before: it is looked at again once
                // no change is going on.
                const missed = target.own_changes.?.anyUntil(now.own_changes);
                entry.missed = missed;
                if (!missed) if (looked.seen) |seen| if (seen[index]) |found| {
                    noteFolder(self, found.folder);
                    if (found.place) |place| entry.place = place;
                    if (found.observation == .present) entry.hint = found.observation.present.hint;
                    entry.writer = found.writer orelse holderOf(found.observation) orelse entry.writer;
                    if (now.role == .closed) {
                        publishRow(self, target.task_id, sharing.machine.remoteOf(found.observation));
                    } else _ = shared_tasks.send(self, target.task_id, .{ .observed = found.observation });
                    goOnOpening(self, target.task_id);
                    if (found.named) |named| self.followShared(target.task_id, .{ .title = named.title, .title_by_user = named.title_by_user, .archived = named.archived });
                };
                if (again or (missed and !now.own_changes.going)) look(self, target.task_id);
            }
            return false;
        },
        .read => |*done| {
            const entry = watch.entries.getPtr(done.target.task_id) orelse return false;
            entry.reading = false;
            if (entry.opening_generation != done.opening_generation) {
                const now = current(self, done.target) orelse return false;
                if (now.role != .closed and entry.read_wanted) {
                    if (!read(self, done.target.task_id)) _ = shared_tasks.send(self, done.target.task_id, .read_failed);
                }
                return false;
            }
            const now = current(self, done.target) orelse return false;
            entry.read_not_before = readAgainAt(job.started_ms, done.took_ms);
            const content = if (done.content) |*value| value else null;
            const shown = if (content) |value| facts.ContentId.of(value.content_id) else null;
            if (shown == null) {
                _ = shared_tasks.send(self, done.target.task_id, .read_failed);
                return false;
            }
            var after_run = now.last_run;
            placeReadContent(self, done.target.task_id, &now, content.?, &after_run);
            if (content.?.tail) |tail_digest| {
                if (self.task_runtime.confirmUnconfirmedShared(done.target.task_id, content.?.content_id, content.?.total, tail_digest))
                    self.history_writer.noteDurableChange();
            }
            const kept = keep(self, entry, job.arena.state, content.?, shown.?, done.plan.own, after_run) catch {
                _ = shared_tasks.send(self, done.target.task_id, .read_failed);
                return false;
            };
            _ = shared_tasks.send(self, done.target.task_id, .{ .read = .{
                .shown = shown.?,
                .hint = done.hint,
                .unseen = content.?.messages.len > 0,
            } });
            return kept;
        },
        .adopted => |*done| {
            const entry = watch.entries.getPtr(done.target.task_id) orelse return false;
            entry.adopted.reading = false;
            const now = current(self, done.target);
            const kept = entry.opening_generation == done.opening_generation and now != null and
                std.meta.eql(entry.adopted.places, @as(?Places, done.places)) and
                keepAdopted(self, &entry.adopted, job.arena.state, done.messages);
            publish(self, done.target.task_id);
            return kept;
        },
        .handoff => |asked| {
            if (asked.withdraw != null or current(self, asked.target) == null) return false;
            _ = shared_tasks.send(self, asked.target.task_id, .{ .takeover_answered = switch (asked.answer) {
                .free => .free,
                .requested => |id| .{ .requested = id },
                .withdrawn => .{ .refused = .failed },
                .refused => |reason| .{ .refused = refusalOf(reason) },
            } });
            return false;
        },
    }
}

/// What is known now of the shared folder: why a Task created next would not
/// be shared, or that nothing keeps it from being.
fn noteFolder(self: *Runtime, folder: Folder) void {
    const gone = switch (folder) {
        .unsaid => return,
        .there => null,
        .gone => |path| path,
    };
    const before = self.shared_watch.folder_gone;
    if (if (before) |path| gone != null and std.mem.eql(u8, path, gone.?) else gone == null) return;
    self.shared_watch.folder_gone = gone;
    self.bumpRevision();
}

/// A session was opened in the folder, or a Task had to go on without it.
pub fn noteOpened(self: *Runtime, opened: bool) void {
    if (opened) return noteFolder(self, .there);
    const configuration = &self.shared_watch.configuration;
    noteFolder(self, .{ .gone = configuration.root_fn(configuration.root_context) orelse return });
}

/// Who wrote the conversation last, as far as a look said.
pub fn writerOf(self: *const Runtime, task_id: u64) sharing.adoption.Writer {
    const entry = self.shared_watch.entries.getPtr(task_id) orelse return .other;
    return switch (entry.writer orelse return .other) {
        .metacodes => .metacodes,
        .metawork => .metawork,
        .other => .other,
    };
}

fn holderOf(observation: facts.Observation) ?sharing.shown.Product {
    const holder = if (observation == .present) observation.present.holder orelse return null else return null;
    return if (holder.product == null) null else .of(holder.product);
}

/// Trims messages that `adoption.adopt` already recognizes as MetaWork's own
/// saved Runs, as when a turn was saved before its last message was read.
/// Leaves `content` as it was read when it cannot be placed without guessing.
fn placeReadContent(self: *Runtime, task_id: u64, now: *const SharedTarget, content: *reading.Content, after_run: *?u64) void {
    if (content.continues or content.rewritten or content.messages.len == 0) return;
    if (now.own_count != null and !now.has_unconfirmed) return;
    const own_count = now.own_count orelse 0;
    if (content.first > own_count) return;
    var turns: std.ArrayList(sharing.adoption.Turn) = .empty;
    defer turns.deinit(self.allocator);
    for (content.messages) |message| if (message.starts_turn) {
        turns.append(self.allocator, .{ .at = message.index, .input = if (message.input_unclear) null else message.input }) catch return;
    };
    const placement = (self.task_runtime.placeSharedRead(
        self.allocator,
        task_id,
        content.content_id,
        content.total,
        content.first,
        content.checked_digest,
        turns.items,
    ) catch return) orelse return;
    if (placement.begins < content.first) return;
    var skip: usize = 0;
    while (skip < content.messages.len and content.messages[skip].index < placement.begins) skip += 1;
    content.messages = content.messages[skip..];
    content.begins = placement.begins;
    content.first = if (content.messages.len > 0) content.messages[0].index else content.total;
    if (placement.begins < content.total) after_run.* = placement.after_run;
}

/// Adds a reading to what is held of the Task. False when nothing of it had
/// to be kept.
fn keep(self: *Runtime, entry: *Entry, arena: std.heap.ArenaAllocator.State, new: *const reading.Content, id: facts.ContentId, own: ?reading.Known, last_run: ?u64) Allocator.Error!bool {
    const watch = &self.shared_watch;
    var bytes: usize = 0;
    for (new.messages) |message| bytes += reading.weight(message);
    const continues = new.continues and entry.content != null;
    var next: Content = .{
        .version = watch.next_version,
        .content_id = id,
        .total = new.total,
        .begins = if (continues) entry.content.?.begins else new.begins,
        .rewritten = new.rewritten,
        .compact_boundary = new.compact_boundary,
        .own = own,
        .after_run = if (continues) entry.content.?.after_run else last_run,
        .tail = new.tail orelse if (continues) entry.content.?.tail else null,
    };
    if (continues) {
        next.pieces = entry.content.?.pieces;
        next.bytes = entry.content.?.bytes;
    }
    if (new.messages.len > 0) {
        next.pieces.append(self.allocator, .{ .arena = arena, .messages = new.messages, .bytes = bytes }) catch |err| {
            if (continues) entry.content.?.pieces = next.pieces;
            return err;
        };
        next.bytes += bytes;
    }
    if (!continues) if (entry.content) |*old| old.deinit(self.allocator);
    while (next.pieces.items.len > 1 and next.bytes > reading.max_content_bytes) {
        const oldest = next.pieces.orderedRemove(0);
        next.bytes -= oldest.bytes;
        var memory = oldest.arena.promote(self.allocator);
        memory.deinit();
    }
    entry.content = next;
    entry.loaded = new.messages.len;
    watch.next_version += 1;
    return new.messages.len > 0;
}

/// True when the messages were kept.
fn keepAdopted(self: *Runtime, adopted: *Adopted, arena: std.heap.ArenaAllocator.State, read_back: reading.RangeError![]const access.Message) bool {
    var pieces: std.ArrayList(Piece) = .empty;
    const failure = failed: {
        const messages = read_back catch |err| break :failed err;
        pieces.append(self.allocator, .{ .arena = arena, .messages = messages, .bytes = 0 }) catch |err| break :failed err;
        freePieces(&adopted.pieces, self.allocator);
        adopted.pieces = pieces;
        adopted.version = self.shared_watch.next_version;
        self.shared_watch.next_version += 1;
        adopted.state = .ready;
        return true;
    };
    if (failure == error.Rewound) {
        // The places name other messages now, and will not name these again.
        freePieces(&adopted.pieces, self.allocator);
        adopted.version = null;
        adopted.state = .failed;
        return false;
    }
    if (adopted.version == null) adopted.state = .failed;
    adopted.wanted = true;
    adopted.not_before = shared_tasks.nowMs(self) + adopted_retry_ms;
    return false;
}

/// Makes what is held of the history's segments follow the history: what was
/// read as new is among them once MetaWork has taken it in, and the rest is
/// read back while the Task is on screen.
fn followAdopted(self: *Runtime, entry: *Entry, target: *const SharedTarget) void {
    const watch = &self.shared_watch;
    const adopted = &entry.adopted;
    const taken_in = if (entry.content) |*content| content.takenIn(if (content.rewritten)
        knownOf(self, target)
    else if (target.own_count) |count| .{ .count = count, .tail = target.own_tail } else null) else false;
    // Somebody went back: what was held is of another conversation, even when
    // its places are the same.
    const anew = if (adopted.places) |places| !places.goesOn(target.segments) or (taken_in and entry.content.?.rewritten) else false;
    if (anew) adopted.clear(self.allocator);
    if (taken_in) {
        const content = &entry.content.?;
        // It stays on screen until all of it is read in one version.
        if (content.pieces.items.len > 0 and target.segments.len > 0) if (adopted.pieces.appendSlice(self.allocator, content.pieces.items)) |_| {
            content.pieces.clearRetainingCapacity();
            if (adopted.places == null) adopted.state = .ready;
            adopted.version = watch.next_version;
            watch.next_version += 1;
        } else |_| {};
        content.deinit(self.allocator);
        entry.content = null;
    }
    const places = Places.of(target.segments) orelse return;
    if (!std.meta.eql(adopted.places, @as(?Places, places))) {
        adopted.places = places;
        adopted.wanted = true;
        adopted.not_before = 0;
    }
    if (!adopted.wanted or adopted.reading or watch.screen != target.task_id or shared_tasks.nowMs(self) < adopted.not_before) return;
    if (readAdopted(self, target, places, entry.opening_generation)) {
        adopted.wanted = false;
        adopted.reading = true;
    } else {
        if (adopted.version == null) adopted.state = .failed;
        adopted.not_before = shared_tasks.nowMs(self) + adopted_retry_ms;
    }
}

fn readAdopted(self: *Runtime, target: *const SharedTarget, places: Places, opening_generation: u64) bool {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    const plan = planAdopted(arena.allocator(), target) catch {
        arena.deinit();
        return false;
    };
    return queue(self, arena, .{ .adopted = .{
        .target = .{ .task_id = target.task_id, .session_id = target.session_id.* },
        .opening_generation = opening_generation,
        .places = places,
        .plan = plan,
    } });
}

fn planAdopted(arena: Allocator, target: *const SharedTarget) Allocator.Error!reading.RangePlan {
    // A view names no more than these.
    const segments = target.segments[target.segments.len -| sharing.shown.max_segments..];
    const ranges = try arena.alloc(reading.Range, segments.len);
    for (ranges, segments) |*range, segment| range.* = .{ .first = segment.first_message, .last = segment.last_message };
    return .{
        .workspace = try arena.dupe(u8, target.workspace),
        .session_id = try arena.dupe(u8, target.session_id),
        .ranges = ranges,
        .own = if (target.own_count) |count| .{ .count = count, .tail = target.own_tail } else null,
    };
}

fn publishRow(self: *Runtime, task_id: u64, remote: sharing.machine.Remote) void {
    if (self.task_runtime.setSharedShown(task_id, sharing.shown.ofRow(remote))) self.bumpRevision();
}

/// Makes what the Task's view tells follow its state.
pub fn publish(self: *Runtime, task_id: u64) void {
    const target = self.task_runtime.sharedTarget(task_id) orelse {
        if (self.task_runtime.setSharedShown(task_id, null)) self.bumpRevision();
        return;
    };
    const entry = self.shared_watch.entries.getPtr(task_id);
    // A row that is only listed goes on telling its last look.
    if (target.role == .closed) {
        if (entry) |value| value.checking = null;
        return;
    }
    if (entry) |value| followAdopted(self, value, &target);
    const content: ?sharing.shown.Content = if (entry) |value| (if (value.content) |held| .{
        .version = held.version,
        .total = held.total,
        .begins = held.begins,
        .rewritten = held.rewritten,
        .compact_boundary = held.compact_boundary,
        .writer = value.writer orelse .other,
        .after_run = held.after_run,
    } else null) else null;
    const now = shared_tasks.nowMs(self);
    const loaded = if (entry) |value| value.loaded else 0;
    var shown = if (self.shared_watch.in_front)
        sharing.shown.of(target.state.*, now, content, loaded)
    else
        sharing.shown.behind(target.state.*, now, content, loaded);
    // What is sent now would wait for the close, and may come back for what is
    // there then. Past its time a close holds nothing back: the message says why.
    if (target.role == .writer and target.closing) {
        shown.controls.send = false;
        shown.controls.change = false;
    }
    if (entry) |value| {
        shown.adopted = .{ .state = value.adopted.state, .version = value.adopted.version };
        noteChecking(self, task_id, value, shown.checking);
    }
    if (self.task_runtime.setSharedShown(task_id, shown)) self.bumpRevision();
}

/// What the window shows now: the open Task and the rows in sight.
pub fn attend(self: *Runtime, screen: ?u64, rows: []const u64) Allocator.Error!void {
    const watch = &self.shared_watch;
    if (watch.stopped or self.shutting_down) return;
    const seen = rows[0..@min(rows.len, max_rows)];
    try watch.rows.ensureTotalCapacity(self.allocator, seen.len);
    watch.rows.clearRetainingCapacity();
    watch.rows.appendSliceAssumeCapacity(seen);
    if (watch.screen != screen) {
        const left = watch.screen;
        watch.screen = screen;
        if (left) |task_id| leave(self, task_id);
        if (screen) |task_id| _ = shared_tasks.send(self, task_id, .viewed);
    }
    advance(self);
}

/// The Task left the screen. Its row goes on telling who had it, and what was
/// read of it is given back.
pub fn leave(self: *Runtime, task_id: u64) void {
    const target = self.task_runtime.sharedTarget(task_id) orelse return;
    const remote = target.remote orelse .free;
    _ = shared_tasks.send(self, task_id, .unviewed);
    if (self.task_runtime.sharedTarget(task_id).?.role != .closed) return;
    publishRow(self, task_id, remote);
    const entry = self.shared_watch.entries.getPtr(task_id) orelse return;
    entry.opening_generation +%= 1;
    entry.read_not_before = 0;
    entry.read_wanted = false;
    if (entry.content) |*content| content.deinit(self.allocator);
    entry.content = null;
    entry.loaded = 0;
    entry.adopted.clear(self.allocator);
}

/// MetaWork came to the front, or went behind another application.
pub fn setInFront(self: *Runtime, in_front: bool) void {
    const watch = &self.shared_watch;
    if (watch.in_front == in_front) return;
    watch.in_front = in_front;
    if (watch.stopped or self.shutting_down) return;
    if (in_front) {
        // Whatever happened meanwhile is wanted now.
        var entries = watch.entries.valueIterator();
        while (entries.next()) |entry| entry.looked_at = null;
        advance(self);
    }
    // How old a look may be on screen has changed.
    var after: u64 = 0;
    while (self.task_runtime.nextSharedTask(after)) |task_id| : (after = task_id) publish(self, task_id);
}

pub fn onTimer(self: *Runtime) void {
    self.shared_watch.armed = false;
    if (self.shutting_down) return;
    _ = serve(self);
    endWaiting(self);
    shared_tasks.advance(self);
    var after: u64 = 0;
    while (self.task_runtime.nextSharedTask(after)) |task_id| : (after = task_id) {
        if (self.task_runtime.sharedTarget(task_id).?.role != .closed) _ = shared_tasks.send(self, task_id, .tick);
    }
    advance(self);
}

fn paceOf(self: *const Runtime, target: SharedTarget) ?Pace {
    const watch = &self.shared_watch;
    switch (target.role) {
        .viewer => {
            if (target.asking) return .asking;
            if (watch.screen == target.task_id) return if (watch.in_front) .on_screen else .behind;
        },
        // MetaWork has it itself.
        .writer => return null,
        .closed => {},
    }
    return if (watch.in_front and std.mem.indexOfScalar(u64, watch.rows.items, target.task_id) != null) .row else null;
}

/// Starts what is due, and the timer for what follows.
fn advance(self: *Runtime) void {
    const watch = &self.shared_watch;
    if (watch.stopped or self.shutting_down) return;
    const now = shared_tasks.nowMs(self);
    var due_rows: std.ArrayList(u64) = .empty;
    defer due_rows.deinit(self.allocator);
    var after: u64 = 0;
    while (self.task_runtime.nextSharedTask(after)) |task_id| : (after = task_id) {
        const target = self.task_runtime.sharedTarget(task_id).?;
        const pace = paceOf(self, target) orelse continue;
        const entry = watch.entryOf(self.allocator, task_id) catch continue;
        if (entry.read_wanted and now >= entry.read_not_before and target.role != .closed)
            if (!read(self, task_id)) {
                _ = shared_tasks.send(self, task_id, .read_failed);
            };
        if (entry.looking) continue;
        if (entry.looked_at) |at| if (now - at < pace.ms()) continue;
        if (pace == .row) due_rows.append(self.allocator, task_id) catch continue else look(self, task_id);
    }
    // One look for each workspace.
    while (due_rows.items.len > 0) {
        const workspace = self.task_runtime.sharedTarget(due_rows.items[0]).?.workspace;
        var together: [max_rows]u64 = undefined;
        var count: usize = 0;
        var index: usize = 0;
        while (index < due_rows.items.len and count < together.len) {
            if (std.mem.eql(u8, self.task_runtime.sharedTarget(due_rows.items[index]).?.workspace, workspace)) {
                together[count] = due_rows.orderedRemove(index);
                count += 1;
            } else index += 1;
        }
        startLook(self, together[0..count]) catch {};
    }
    arm(self);
}

/// The timer runs while a shared Task is open or in sight, and at no other
/// time. A second is short enough for every deadline but a request's.
pub fn arm(self: *Runtime) void {
    const watch = &self.shared_watch;
    const timer = watch.configuration.timer;
    if (watch.stopped or self.shutting_down or !timer.enabled) return;
    var wanted: ?u64 = null;
    var after: u64 = 0;
    while (self.task_runtime.nextSharedTask(after)) |task_id| : (after = task_id) {
        const target = self.task_runtime.sharedTarget(task_id).?;
        const pace = paceOf(self, target);
        if (pace == null and target.role == .closed) continue;
        wanted = @min(wanted orelse 1_000, if (pace == .asking) @as(u64, 500) else 1_000);
    }
    if (wanted) |delay| {
        if (!watch.armed) watch.armed = timer.arm_after(timer.context, delay);
    } else if (watch.armed) {
        timer.cancel(timer.context);
        watch.armed = false;
    }
}

const testing = std.testing;

test "a look can finish and its viewer can close after another task grows the watch table" {
    var watch: Watch = .{};
    defer watch.entries.deinit(testing.allocator);
    {
        (try watch.entryOf(testing.allocator, 1)).settling_look = true;
        defer watch.endSettlingLook(1);
        const capacity_before = watch.entries.capacity();
        var other: u64 = 2;
        while (watch.entries.capacity() == capacity_before) : (other += 1)
            _ = try watch.entryOf(testing.allocator, other);
        try testing.expect(watch.entries.capacity() > capacity_before);
    }
    try testing.expect(!watch.entries.getPtr(1).?.settling_look);
    var state: sharing.machine.State = .{ .viewer = .{} };
    _ = sharing.machine.step(&state, .unviewed, 0);
    try testing.expect(state == .closed);
}

const FakePort = struct {
    /// What every session asked for is.
    is: enum { held, missing, deleted, unanswered },

    pub fn lookAtShared(self: FakePort, arena: Allocator, request: access.LookRequest) (agent.Error || Allocator.Error)!access.LookAnswer {
        const looked = try arena.alloc(access.Looked, request.session_ids.len);
        for (looked) |*target| target.* = switch (self.is) {
            .unanswered => return null,
            .missing => .{ .absent = .{ .deleted = false } },
            .deleted => .{ .absent = .{ .deleted = true } },
            .held => .{ .present = .{
                .holder = .{ .self = false, .product = .metacodes, .pid = 7, .phase = .run, .phase_since_ms = 5, .wakeups = 0, .can_hand_over = true },
                .request = null,
                .reply = null,
                .messages = 4,
                .modified_ns = 9,
                .bytes = 400,
                .compact_boundary = 0,
                .format_supported = true,
                .archived = false,
                .title = null,
                .title_by_user = false,
                .writer = .metacodes,
            } },
        };
        return looked;
    }
};

test "a missing session is deleted only when AgentCore says so, in the folder that is in use" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root: []const u8 = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const gone: []const u8 = try std.fs.path.join(arena, &.{ root, "gone" });
    const deeper: []const u8 = try std.fs.path.join(arena, &.{ root, "gone", "sessions" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
    const file: []const u8 = try std.fs.path.join(arena, &.{ root, "file" });
    const in_file: []const u8 = try std.fs.path.join(arena, &.{ file, "sessions" });
    // Windows needs a privilege for a link; without one the file stands in.
    const links = if (tmp.dir.symLink(testing.io, gone, "link", .{ .is_directory = true })) |_| true else |err| if (@import("builtin").os.tag == .windows) false else return err;
    const link: []const u8 = if (links) try std.fs.path.join(arena, &.{ root, "link" }) else file;
    if (links) try tmp.dir.symLink(testing.io, root, "left", .{ .is_directory = true });
    const left: []const u8 = try std.fs.path.join(arena, &.{ root, "left" });
    const behind_link: []const u8 = try std.fs.path.join(arena, &.{ link, "sessions" });
    const Root = struct {
        fn of(context: ?*anyopaque) ?[]const u8 {
            const path: *const []const u8 = @ptrCast(@alignCast(context.?));
            return path.*;
        }
    };
    const Case = struct { root: *const []const u8, saved: []const u8, published: bool = true, begun: bool = false, used: bool = false, is: @FieldType(FakePort, "is"), expected: ?facts.Observation, folder: enum { unsaid, there, gone } = .there };
    for ([_]Case{
        .{ .root = &root, .saved = root, .is = .deleted, .expected = .deleted },
        .{ .root = &root, .saved = root, .is = .missing, .expected = .{ .root = .emptied } },
        .{ .root = &root, .saved = root, .published = false, .is = .missing, .expected = .not_created },
        .{ .root = &root, .saved = "/elsewhere", .is = .deleted, .expected = .{ .root = .moved } },
        .{ .root = &gone, .saved = gone, .is = .deleted, .expected = .{ .root = .unavailable }, .folder = .gone },
        // Nobody has made the folder yet: AgentCore does, with its first
        // session. Then what was never saved is not missing either.
        .{ .root = &gone, .saved = gone, .published = false, .is = .missing, .expected = .not_created, .folder = .unsaid },
        .{ .root = &deeper, .saved = deeper, .published = false, .is = .missing, .expected = .not_created, .folder = .unsaid },
        .{ .root = &deeper, .saved = deeper, .is = .missing, .expected = .{ .root = .unavailable }, .folder = .gone },
        .{ .root = &gone, .saved = root, .published = false, .is = .missing, .expected = .{ .root = .moved }, .folder = .unsaid },
        // Something was in it, though not this session. A Task that never ran
        // goes on all the same, and is not shared then; one that did does not.
        .{ .root = &gone, .saved = gone, .published = false, .used = true, .is = .missing, .expected = .not_created, .folder = .gone },
        .{ .root = &gone, .saved = gone, .published = false, .begun = true, .used = true, .is = .missing, .expected = .{ .root = .unavailable }, .folder = .gone },
        .{ .root = &gone, .saved = gone, .published = false, .begun = true, .is = .missing, .expected = .{ .root = .unavailable }, .folder = .unsaid },
        .{ .root = &root, .saved = root, .published = false, .used = true, .is = .missing, .expected = .not_created },
        // In a file, or behind a link to what is not there, it cannot be told.
        .{ .root = &in_file, .saved = in_file, .published = false, .begun = true, .is = .missing, .expected = .{ .root = .unavailable }, .folder = .gone },
        .{ .root = &file, .saved = file, .published = false, .begun = true, .is = .missing, .expected = .{ .root = .unavailable }, .folder = .gone },
        .{ .root = &behind_link, .saved = behind_link, .published = false, .begun = true, .is = .missing, .expected = .{ .root = .unavailable }, .folder = .gone },
        .{ .root = &link, .saved = link, .published = false, .begun = true, .is = .missing, .expected = .{ .root = .unavailable }, .folder = .gone },
        .{ .root = &behind_link, .saved = behind_link, .published = false, .is = .missing, .expected = .not_created, .folder = .gone },
        // Moved, with a link left where it was: what was saved by the old name
        // is there by the new one. A link to elsewhere is not.
        .{ .root = &root, .saved = left, .is = .deleted, .expected = if (links) .deleted else .{ .root = .moved } },
        .{ .root = &root, .saved = left, .published = false, .is = .missing, .expected = if (links) .not_created else .{ .root = .moved } },
        .{ .root = &root, .saved = link, .is = .deleted, .expected = .{ .root = .moved } },
        // AgentCore did not answer: nothing is said, least of all "deleted".
        .{ .root = &root, .saved = root, .is = .unanswered, .expected = null },
    }) |case| {
        const seen = try lookAt(arena, testing.io, FakePort{ .is = case.is }, .{ .root_context = @ptrCast(@constCast(case.root)), .root_fn = Root.of }, "/work", &.{.{ .task_id = 1, .session_id = @splat('a'), .root = case.saved, .published = case.published, .begun = case.published or case.begun }}, if (case.published or case.used) &.{case.saved} else &.{});
        try testing.expectEqualDeep(case.expected, if (seen[0]) |found| found.observation else null);
        if (seen[0]) |found| try testing.expectEqualStrings(@tagName(case.folder), @tagName(found.folder));
    }
    const held = try lookAt(arena, testing.io, FakePort{ .is = .held }, .{ .root_context = @ptrCast(@constCast(&root)), .root_fn = Root.of }, "/work", &.{.{ .task_id = 1, .session_id = @splat('a'), .root = root, .published = true }}, &.{root});
    try testing.expectEqual(facts.BusyReason.run, held[0].?.observation.present.holder.?.phase.busy);
}

test "what was read stays on screen until the history has taken it in" {
    const before: reading.Known = .{ .count = 4, .tail = @splat(1) };
    const Case = struct { begins: u64, rewritten: bool = false, own: ?reading.Known = before, now: ?reading.Known, taken_in: bool };
    for ([_]Case{
        .{ .begins = 4, .now = before, .taken_in = false },
        .{ .begins = 4, .now = .{ .count = 6, .tail = @splat(2) }, .taken_in = true },
        .{ .begins = 0, .own = null, .now = null, .taken_in = false },
        .{ .begins = 0, .own = null, .now = .{ .count = 2, .tail = @splat(2) }, .taken_in = true },
        // Somebody went back in it, and to as many messages as before, too.
        .{ .begins = 0, .rewritten = true, .now = before, .taken_in = false },
        .{ .begins = 0, .rewritten = true, .now = .{ .count = 2, .tail = @splat(2) }, .taken_in = true },
        .{ .begins = 0, .rewritten = true, .now = .{ .count = 4, .tail = @splat(2) }, .taken_in = true },
        // Only another version, or a turn that is known to be gone.
        .{ .begins = 0, .rewritten = true, .now = .{ .count = 4, .tail = @splat(1), .version = facts.never_saved }, .taken_in = true },
        .{ .begins = 0, .rewritten = true, .now = .{ .count = 4, .tail = @splat(1), .least = 3 }, .taken_in = true },
    }) |case| {
        const content: Content = .{
            .version = 1,
            .content_id = facts.never_saved,
            .total = 6,
            .begins = case.begins,
            .rewritten = case.rewritten,
            .compact_boundary = 0,
            .tail = null,
            .own = case.own,
            .after_run = null,
        };
        try testing.expectEqual(case.taken_in, content.takenIn(case.now));
    }
}

test "a list of segments that grew is told from one that began anew" {
    const list = [_]Segment{
        .{ .after_run_id = null, .first_message = 0, .last_message = 3, .kind = .metacodes },
        .{ .after_run_id = 2, .first_message = 8, .last_message = 9, .kind = .metacodes },
    };
    const first = Places.of(list[0..1]).?;
    try testing.expectEqual(null, Places.of(&.{}));
    try testing.expect(first.goesOn(list[0..1]) and first.goesOn(&list));
    try testing.expect(!first.goesOn(&.{}) and !Places.of(&list).?.goesOn(list[0..1]));
    try testing.expect(!first.goesOn(&.{.{ .after_run_id = 2, .first_message = 0, .last_message = 11, .kind = .metacodes }}));
}

test "what is slow is recorded once a minute, with how many were left out" {
    var limit: SlowLimit = .{};
    try testing.expectEqual(0, limit.take(7).?);
    try testing.expectEqual(null, limit.take(8));
    try testing.expectEqual(null, limit.take(6 + slow_interval_ms));
    try testing.expectEqual(2, limit.take(7 + slow_interval_ms).?);
    try testing.expectEqual(0, limit.take(7 + 2 * slow_interval_ms).?);
}

test "a long conversation is not read more than a tenth of the time" {
    try testing.expectEqual(1_000, readAgainAt(1_000, 0));
    try testing.expectEqual(4_000, readAgainAt(1_000, 300));
    var entry: Entry = .{ .reading = true, .opening_generation = 1, .reading_generation = 1 };
    try testing.expect(readAlreadyUnderway(&entry));
    try testing.expect(readAlreadyUnderway(&entry));
    entry.reading = false;
    try testing.expect(!readAlreadyUnderway(&entry));
    try testing.expect(!entry.read_wanted);
    entry.reading = true;
    entry.reading_generation = 0;
    try testing.expect(readAlreadyUnderway(&entry));
    try testing.expect(entry.read_wanted);
}
