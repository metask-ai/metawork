//! The UI half of the execution link: the `RuntimePort` Product drives, with
//! AgentCore in a process of its own.
//!
//! ## What a call is
//!
//! A request and the response matched to it. The calling thread encodes, the
//! link's writer sends, the reader deposits the answer, and the calling thread
//! decodes it. Nothing is answered for a link that is merely slow; the only
//! failure is the execution process being gone.
//!
//! ## The one failure, and what it answers
//!
//! Whoever notices the link has failed -- the reader at end of stream, a
//! caller whose send was refused, a frame that does not decode -- first sends
//! the process its termination signal, then closes the correlation table.
//! So by the time any caller sees "lost", the process holding its Session is
//! being or has been ended, and every Session, prepared Run and compact in it
//! no longer exists. That is why a lost link answers a close with `.closed`
//! and a release or a cancellation with success: those are the facts, not
//! answers chosen so that Product's never-fails paths keep not failing.
//!
//! An allocation or a thread this half needs for the link, refused for want
//! of room, is waited out first, within the one allowance the window has for
//! a brief shortage (`agent_link.shortage`), apart from the execution
//! process's own. Only a refusal that outlasts it gives the process up.
//!
//! ## Names
//!
//! A Session is a `RemoteSession`: the handle its process gave it, the
//! generation (process) it lives in, and the references Product holds on it.
//! A Run is its Session plus `(run_id, generation)`, as in process, so a
//! `RunPort` and a `RunControl` both point at the `RemoteSession`. A handle is
//! only ever resolved by the process that issued it, because each generation
//! has its own pipe.
//!
//! ## Callbacks
//!
//! The execution half calls back for what stays here: an MCP server's
//! transport, with its connection, OAuth state and credentials. A callback
//! arrives as a request on the reader thread, is served on a thread of its
//! own by the transport the MCP owners built, and its answer goes back the
//! way a call's does. When the process is gone its callbacks are cancelled
//! and the connections it opened are closed here, because nothing there will
//! close them.
//!
//! ## MCP membership
//!
//! The UI half keeps its own copy of the membership the execution process's
//! Runtime holds, in members that own the real transports. A membership is
//! composed here, from that copy, exactly as the Runtime would compose it,
//! and applied there with each member standing in for one here. A new process
//! is given the applied membership before anything else uses it, so what it
//! loses is its catalog, which Product already knows how to refresh.
//!
//! ## Liveness
//!
//! A process can be there and not answer. The UI half pings it on a clock and
//! treats one that has not answered within the deadline as gone, which ends
//! every wait on it. That is the one bound on a UI thread waiting for an
//! answer; no call has a timeout of its own, because some calls legitimately
//! last a whole Run.
//!
//! The main thread is one of those UI threads: Product calls into the Agent
//! synchronously from it -- on every projection and every lifecycle sync, as
//! well as on user actions -- and here each such call waits for room, a
//! correlation slot and its answer. A process that is gone or no longer
//! reading is given up within the deadline; one that is alive and slow is
//! waited for, as the same call is in process. Two things would make such a
//! wait wait on itself, and neither is allowed:
//!
//!   * calling a terminal method -- a Run's `execute` or a compact's -- from
//!     the thread that consumes events: its answer comes only after events
//!     that need that thread's room (see "Events and credit"). Checked in
//!     Debug builds;
//!   * waiting on a thread that is inside a terminal method without
//!     consuming meanwhile, which is what Product's shutdown does when it
//!     joins its executor, and why it consumes while it joins.
//!
//! ## Events and credit
//!
//! Events arrive on the reader thread and go into a pump of the same type the
//! in-process Runtime uses, from which Product takes them. The reader must
//! never wait on that pump: the main thread consumes it and also waits for
//! answers that arrive behind events on the same pipe. So the execution half
//! sends an event only into room this side has granted, and the grant always
//! leaves the pump able to take everything granted. Backpressure therefore
//! lands on the execution half's own pump and its Core callbacks, which is
//! where it lands in process.
//!
//! One consequence has no in-process counterpart. A Run's or compact's
//! terminal is sent after every event its Session queued, so it too waits
//! for the room the consumer makes. Stopping event delivery releases the
//! producers, not that terminal. A thread that waits on a worker inside
//! `run_execute` -- Product's shutdown joining its executor -- must keep
//! consuming while it waits, or it waits on itself.

const std = @import("std");
const builtin = @import("builtin");

const agent = @import("metawork_agent");
const contract = @import("agent_contract");
const event_pump = @import("event_pump");
const checkpoint = @import("agent_checkpoint");
const checkpoint_restore = @import("agent_checkpoint_restore");
const agent_link = @import("metawork_agent_link");
const execution_host = @import("app_execution_host");
const supervision = @import("app_execution_supervision");
const commit_headroom = @import("metawork_commit_headroom");
const thread_start = @import("metawork_thread");

const log = @import("metawork_log_contract");
const rpc = agent_link.rpc;
const shapes = agent_link.shapes;
const payload = agent_link.payload;
const channel = agent_link.channel;
const error_code = agent_link.error_code;
const Shortage = agent_link.shortage.Shortage;
const Site = agent_link.shortage.Site;

const port = contract.port;
const surface = contract.surface;
const control = contract.control;
const mcp_catalog = contract.mcp.catalog;
const mcp_runtime = contract.mcp.runtime;
const mcp_connector = contract.mcp.connector;

const Error = surface.Error;
const Allocating = Error || std.mem.Allocator.Error;

/// Each process's Session ids start at its generation times this, so ids a
/// dead process handed out are never handed out again.
pub const generation_span = execution_host.generation_span;

/// Identify the producer even after its process has been replaced.
pub fn processNumberForSession(session_id: u64) ?u32 {
    if (session_id == 0) return null;
    return std.math.cast(u32, execution_host.processNumber(session_id));
}

/// The UI pump's limits: the in-process defaults, with each Session allowed
/// the whole pump, because the credit is granted for the pump as a whole.
fn pumpLimits(session_slots: usize) event_pump.Limits {
    var limits: event_pump.Limits = .{ .session_slots = session_slots };
    limits.per_session_count = limits.global_count;
    limits.per_session_bytes = limits.global_bytes;
    return limits;
}

/// What the pump can always take, whatever mix of data and control events
/// arrives: its capacity less the room it keeps for control events.
pub const credit_count: u64 = credit: {
    const limits: event_pump.Limits = .{ .session_slots = 1 };
    break :credit limits.global_count - limits.global_control_reserved_count;
};
pub const credit_bytes: u64 = credit: {
    const limits: event_pump.Limits = .{ .session_slots = 1 };
    break :credit limits.global_bytes - limits.global_control_reserved_bytes;
};

/// A credit frame goes out once this much room has been made since the
/// last, or when the pump runs dry.
const credit_batch_count: u64 = 64;
const credit_batch_bytes: u64 = 4 * 1024 * 1024;

/// How often the execution process is asked whether it is alive.
pub const default_heartbeat_interval_ms: u64 = 1_000;
/// How long it may go without answering before it is treated as gone. Long
/// enough that a loaded machine does not cost a user a Run; short enough
/// that a UI thread waiting on a stopped process is released.
pub const default_heartbeat_deadline_ms: u64 = 5_000;

/// How long whoever finds that nothing can be written to a process waits for what
/// it wrote to be read. That is there already, so only a process that cannot be
/// ended, or one that left its end to another, takes all of it. Requests are made
/// on the main thread too, so it is too short for a person to notice.
pub const default_last_words_ms: u64 = 100;

/// Stack for a thread that performs a callback: an MCP exchange over stdio
/// or HTTP, as an AgentCore tool thread performs it in process. Reserved, and
/// committed as the thread uses it.
const callback_stack_bytes: usize = 4 * 1024 * 1024;

pub const RouteRange = struct {
    pub const Cause = supervision.Cause;

    first: u64,
    end: u64,
    /// The latest process lost: its id, and the wall-clock time just before
    /// it was spawned. Its fault record, if it left one, carries the same id
    /// and a later start, which an older record of a reused id does not.
    process_id: u32 = 0,
    spawned_unix_ms: i64 = 0,
    /// Why the processes in the range were lost: their common cause, or
    /// `unexpected` when they differ. It is the cause for every Session whose
    /// route id is in `[first, end)`, and so for every Run those Sessions
    /// carried when the process went.
    cause: supervision.Cause = .unexpected,

    /// The numbers of the first and last process the range covers, as
    /// `processNumberForSession` and the Run logs name them.
    pub fn processes(self: RouteRange) struct { first: u32, last: u32 } {
        return .{
            .first = @intCast(execution_host.processNumber(self.first)),
            .last = @intCast(execution_host.processNumber(self.end - 1)),
        };
    }
};

pub const Spawn = union(enum) {
    /// This executable with its mode flag, as the application starts it.
    self: execution_host.CoreState,
    /// A fixture, for tests.
    explicit: []const []const u8,
};

pub const Options = struct {
    identity: agent_link.Identity,
    message_limits: agent_link.MessageLimits,
    queue_limits: agent_link.QueueLimits,
    spawn: Spawn,
    /// How Product's event consumer is woken; the same notifier an
    /// in-process Runtime would be given.
    wake: control.EventReadyNotifier,
    session_slots: usize = 100,
    pending_slots: usize = 128,
    /// Tests only: a smaller pump budget, so that holding events back is
    /// observable with a handful of them.
    credit_count_override: ?u64 = null,
    heartbeat_interval_ms: u64 = default_heartbeat_interval_ms,
    heartbeat_deadline_ms: u64 = default_heartbeat_deadline_ms,
    last_words_ms: u64 = default_last_words_ms,
    /// The data root, where a process keeps its fault record. Passed on.
    data_root: ?[]const u8 = null,
    /// The sessions shared with MetaCodes, asked for at every start of a
    /// process and the same each time. Null when nothing is shared.
    shared_sessions: ?SharedSessions = null,
    logging: ?@import("app_logging").Launch = null,
    log_sink: ?log.Sink = null,
    /// Tests only: called with a started process's `lost` flag before the
    /// process is published, so a test can hold a start there.
    after_start: ?StartHook = null,
    /// Tests only: called by the reader of a started process before it reads.
    before_reading: ?StartHook = null,
    /// Tests only: the clock the restart policy reads instead of the awake
    /// clock, so a test can end a hold when it chooses rather than count the
    /// asks that fit into one.
    restart_clock: ?RestartClock = null,
    /// Where the restart policy reads the machine's commit headroom, and
    /// its limit, when it judges a loss and while it defers a start: the
    /// system, or a stand-in a test controls.
    headroom: commit_headroom.Source = commit_headroom.system,
    /// The system's commit headroom, which a shortage's summary records at
    /// its start and end. Unread without one.
    commit_headroom: ?agent_link.shortage.Headroom = null,
    /// Tests only: whether starting a callback's or a watch's thread is
    /// refused, as the system refuses one it has no room for.
    refuse_thread: ?*const fn () bool = null,
};

pub const SharedSessions = struct {
    context: *anyopaque,
    /// May wait, within a bound of its own. What it returns stays valid, and
    /// no path in it is longer than `execution_host` passes; null when it
    /// turned out that nothing is shared.
    settle_fn: *const fn (*anyopaque) ?execution_host.SharedSessions,
};

/// The directories a process is started with, as its arguments. A data root too
/// long to pass is left out, and the process then ends. The shared sessions are
/// never left out: the process would keep apart what the window shares.
pub const RootArguments = struct {
    data: [execution_host.max_root_bytes + execution_host.data_root_flag.len]u8 = undefined,
    sessions: [execution_host.max_root_bytes + execution_host.sessions_root_flag.len]u8 = undefined,
    closed: [execution_host.max_sessions_closed][execution_host.max_closed_bytes + execution_host.sessions_closed_flag.len]u8 = undefined,

    pub fn append(self: *RootArguments, arguments: *std.ArrayList([]const u8), data_root: ?[]const u8, shared: ?execution_host.SharedSessions) void {
        if (data_root) |path| if (std.fmt.bufPrint(&self.data, execution_host.data_root_flag ++ "{s}", .{path})) |argument|
            arguments.appendAssumeCapacity(argument)
        else |_| {};
        const sessions = shared orelse return;
        arguments.appendAssumeCapacity(
            std.fmt.bufPrint(&self.sessions, execution_host.sessions_root_flag ++ "{s}", .{sessions.given}) catch unreachable,
        );
        for (sessions.closed, self.closed[0..sessions.closed.len]) |pattern, *storage| arguments.appendAssumeCapacity(
            std.fmt.bufPrint(storage, execution_host.sessions_closed_flag ++ "{s}", .{pattern}) catch unreachable,
        );
    }
};

pub const RestartClock = struct {
    context: ?*anyopaque,
    now_ms_fn: *const fn (?*anyopaque) i64,
};

pub const StartHook = struct {
    context: ?*anyopaque,
    call_fn: *const fn (?*anyopaque, *const std.atomic.Value(bool)) void,
};

// ---------------------------------------------------------------------------
// Owner
// ---------------------------------------------------------------------------

pub const Owner = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    options: Options,
    pump: event_pump.EventPump,

    /// Held across a spawn, so two callers do not start two processes.
    spawn_mutex: std.Io.Mutex = .init,
    /// Everything below.
    mutex: std.Io.Mutex = .init,
    current: ?*Generation = null,
    /// Started beside `current`, to take its place: `prepare`.
    prepared: ?*Generation = null,
    generations: std.ArrayList(*Generation) = .empty,
    started: u32 = 0,
    /// What holds the next start back: a hold after quick losses, a deferral
    /// after a loss judged the machine's, a pause after a loop of losses.
    /// Whatever asks for a process -- a catalog refresh after a loss, a
    /// schedule, an apply, a message -- asks here, so this is where a process
    /// that dies on every start stops being started on every ask.
    policy: supervision.Policy = .{},
    /// Why the latest process was lost, if one was.
    last_cause: ?supervision.Cause = null,
    /// Why the latest process would not run as it was started, until a restart.
    refusal: ?rpc.StartRefusal = null,
    loss: ?RouteRange = null,
    shutting_down: bool = false,
    /// Every event the reader has put in the pump, for tests.
    events_received: std.atomic.Value(u64) = .init(0),
    /// Names for transports and connections, unique across processes.
    next_name: std.atomic.Value(u64) = .init(0),

    /// The applied MCP membership, in members that own the transports; held
    /// under `mcp_mutex`, which also orders applies.
    mcp_mutex: std.Io.Mutex = .init,
    mcp_applied: mcp_runtime.Servers,
    /// Its registry generation; zero until one is applied.
    mcp_generation: u64 = 0,

    /// The window's allowance for a brief shortage, shared by every site on
    /// this side of every process's link. Its summary goes to whatever log
    /// the Owner records to when it ends.
    shortage: Shortage,

    pub fn init(self: *Owner, io: std.Io, allocator: std.mem.Allocator, options: Options) !void {
        var applied = try mcp_runtime.Servers.init(allocator, &.{});
        errdefer applied.deinit();
        self.* = .{
            .io = io,
            .allocator = allocator,
            .options = options,
            .pump = try event_pump.EventPump.init(io, allocator, pumpLimits(options.session_slots)),
            .mcp_applied = applied,
            .shortage = .init(io, .{
                .log_sink = &self.options.log_sink,
                .headroom = options.commit_headroom,
            }),
        };
    }

    /// Starts `function(args)` on a thread whose stack is reserved and
    /// committed as it grows, waiting out a start refused for want of room.
    /// The last refusal when the allowance is spent, or any other.
    fn startThread(self: *Owner, site: Site, stack_size: usize, comptime function: anytype, args: anytype) thread_start.SpawnError!std.Thread {
        while (true) {
            const refused = if (self.options.refuse_thread) |refuse| refuse() else false;
            return (if (refused)
                error.SystemResources
            else
                thread_start.spawn(.{ .stack_size = stack_size }, function, args)) catch |err| {
                if (agent_link.shortage.recoverable(err) and self.shortage.wait(site)) continue;
                return err;
            };
        }
    }

    pub fn runtimePort(self: *Owner) port.RuntimePort {
        return .{ .context = self, .vtable = &runtime_vtable };
    }

    /// The route ids of a process that died since the last call, once.
    pub fn takeLoss(self: *Owner) ?RouteRange {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const loss = self.loss;
        self.loss = null;
        return loss;
    }

    /// The process currently running, by the number of the start that made
    /// it, if there is one. Unique for this Owner's lifetime, which an OS
    /// process id or handle is not: Windows hands a new process the handle
    /// value of one just closed, so two processes in a row can share one.
    /// For tests and logs.
    pub fn currentProcess(self: *Owner) ?u32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const generation = self.current orelse return null;
        if (generation.lost.load(.acquire)) return null;
        return generation.number;
    }

    /// Frees every dead process's bookkeeping that nothing refers to any
    /// more, and sends any credit still owed. Main thread.
    pub fn sweep(self: *Owner) void {
        var finished: std.ArrayList(*Generation) = .empty;
        defer finished.deinit(self.allocator);
        self.mutex.lockUncancelable(self.io);
        var index: usize = 0;
        while (index < self.generations.items.len) {
            const generation = self.generations.items[index];
            if (generation != self.current and generation != self.prepared and generation.collectable()) {
                finished.append(self.allocator, generation) catch break;
                _ = self.generations.swapRemove(index);
                continue;
            }
            index += 1;
        }
        if (self.current) |generation| self.sendCreditLocked(generation, true);
        self.mutex.unlock(self.io);
        for (finished.items) |generation| generation.destroy();
    }

    /// Ends the current process, if any, and starts no other. The link's own
    /// end is the process's signal to shut its Runtime down, and the host's
    /// grace period bounds a process that does not.
    pub fn shutdown(self: *Owner) void {
        self.spawn_mutex.lockUncancelable(self.io);
        defer self.spawn_mutex.unlock(self.io);
        self.mutex.lockUncancelable(self.io);
        self.shutting_down = true;
        const generation = self.current;
        self.current = null;
        const beside = self.prepared;
        self.prepared = null;
        self.mutex.unlock(self.io);
        if (generation) |value| value.stop();
        if (beside) |value| value.stop();
    }

    /// After `shutdown` and after Product has let go of every Session.
    pub fn deinit(self: *Owner) void {
        self.shutdown();
        for (self.generations.items) |generation| {
            generation.stop();
            generation.destroy();
        }
        self.generations.deinit(self.allocator);
        self.mcp_applied.deinit();
        self.pump.deinit();
        self.* = undefined;
    }

    fn nextName(self: *Owner) u64 {
        return self.next_name.fetchAdd(1, .monotonic) + 1;
    }

    /// The running process, started if there is none. `null` when one could
    /// not be started; the caller's answer is then the link's lost answer.
    fn ensure(self: *Owner) ?*Generation {
        self.spawn_mutex.lockUncancelable(self.io);
        defer self.spawn_mutex.unlock(self.io);
        self.mutex.lockUncancelable(self.io);
        if (self.shutting_down) {
            self.mutex.unlock(self.io);
            return null;
        }
        if (self.current) |generation| {
            if (!generation.lost.load(.acquire)) {
                _ = generation.in_flight.fetchAdd(1, .acq_rel);
                self.mutex.unlock(self.io);
                return generation;
            }
            // Lost, with its `lose` not yet past this lock: no longer the
            // one to hand out, and `lose` unpublishes only itself.
            self.current = null;
        }
        // Held back: the answer is the one a process that died would give,
        // and it is given now. A pause, a deferral or a hold is a state and a
        // time, never a wait under this lock.
        if (!self.admitLocked()) {
            self.mutex.unlock(self.io);
            return null;
        }
        self.started += 1;
        const number = self.started;
        self.mutex.unlock(self.io);

        const shared = if (self.options.shared_sessions) |sessions| sessions.settle_fn(sessions.context) else null;
        const generation = Generation.start(self, number, shared, false) orelse {
            // A process that never started is lost as soon as it is asked for.
            self.mutex.lockUncancelable(self.io);
            self.noteLossLocked(0, .unexpected);
            self.mutex.unlock(self.io);
            return null;
        };
        if (builtin.is_test) if (self.options.after_start) |hook| hook.call_fn(hook.context, &generation.lost);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.generations.append(self.allocator, generation) catch {
            self.mutex.unlock(self.io);
            generation.stop();
            generation.destroy();
            self.mutex.lockUncancelable(self.io);
            return null;
        };
        // A process already lost -- its watch could not start, or it ended
        // right after agreeing on identity and its reader got here first --
        // is left for the sweep and never handed out. `lose` clears only the
        // process that is current when it runs, so this one, once published,
        // would be current until the application restarts. Checked under the
        // lock `lose` takes after setting the flag, so one of the two always
        // sees the other.
        if (generation.lost.load(.acquire)) return null;
        self.publishLocked(generation);
        _ = generation.in_flight.fetchAdd(1, .acq_rel);
        self.mutex.unlock(self.io);
        // Still under the spawn lock, so whatever opens a Session in this
        // process finds the membership already there.
        self.replayMcp(generation);
        self.mutex.lockUncancelable(self.io);
        return generation;
    }

    /// Makes `generation` the one every ask is given. Under `mutex`.
    fn publishLocked(self: *Owner, generation: *Generation) void {
        self.current = generation;
        // Room for what the pump can take now: events a dead process left
        // behind are still in it, and consuming them grants this one more.
        const stats = self.pump.stats();
        generation.granted = .{
            .count = (self.options.credit_count_override orelse credit_count) -| stats.count,
            .bytes = credit_bytes -| stats.bytes,
        };
        self.sendCreditLocked(generation, true);
    }

    /// Starts a process with `shared` beside the one in use, and waits until
    /// it runs so or is known not to. Nothing is given it yet: `takePrepared`
    /// puts it in the other's place. A failure is this call's alone: it holds
    /// no later start back, and the process in use is not touched.
    ///
    /// Waits for as long as a process takes to start, so never on the main
    /// thread. One caller at a time.
    pub fn prepare(self: *Owner, shared: execution_host.SharedSessions) bool {
        self.mutex.lockUncancelable(self.io);
        std.debug.assert(self.prepared == null);
        if (self.shutting_down or self.policy.availability(now(self)) != .available) {
            self.mutex.unlock(self.io);
            return false;
        }
        self.started += 1;
        const number = self.started;
        self.mutex.unlock(self.io);
        const generation = Generation.start(self, number, shared, true) orelse return false;
        self.mutex.lockUncancelable(self.io);
        const kept = !self.shutting_down and if (self.generations.append(self.allocator, generation)) |_| true else |_| false;
        if (kept) {
            self.prepared = generation;
            _ = generation.in_flight.fetchAdd(1, .acq_rel);
        }
        self.mutex.unlock(self.io);
        if (!kept) {
            generation.stop();
            generation.destroy();
            return false;
        }
        defer generation.release();
        if (generation.accepted()) {
            self.replayMcp(generation);
            if (generation.membership != null and !generation.lost.load(.acquire)) return true;
        }
        self.discardPrepared();
        return false;
    }

    pub fn discardPrepared(self: *Owner) void {
        self.mutex.lockUncancelable(self.io);
        const generation = self.prepared;
        self.prepared = null;
        self.mutex.unlock(self.io);
        // The sweep frees it.
        if (generation) |value| value.lose(.replaced);
    }

    pub const Taken = enum {
        /// It is the one in use now, and `then` was called.
        taken,
        /// Sessions live in the one in use.
        occupied,
        /// A call or a start is under way.
        underway,
        /// The MCP membership changed since it was prepared.
        stale,
        /// There is none, or it went.
        gone,
    };

    /// Whether a Session lives in the process in use.
    pub fn occupied(self: *Owner) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const generation = self.current orelse return false;
        return !generation.lost.load(.acquire) and generation.sessions.items.len != 0;
    }

    /// Puts the prepared process in the place of the one in use, if no Session
    /// lives there and nothing is asked of it. Looking, replacing and `then`
    /// are one step under the lock every ask takes: whoever asks before gets
    /// the old process and is seen here, whoever asks after gets the new one.
    /// So a Session is never opened in a process about to go. Never waits.
    ///
    /// `then` is called under that lock and must take none of the owner's.
    pub fn takePrepared(self: *Owner, context: *anyopaque, then: *const fn (*anyopaque) void) Taken {
        // A start under way would publish a process of its own after this.
        if (!self.spawn_mutex.tryLock()) return .underway;
        defer self.spawn_mutex.unlock(self.io);
        self.mutex.lockUncancelable(self.io);
        const answer = self.mayTakeLocked();
        if (answer != .taken) {
            self.mutex.unlock(self.io);
            return answer;
        }
        const next = self.prepared.?;
        const previous = self.current;
        self.prepared = null;
        next.trial.store(false, .release);
        self.publishLocked(next);
        then(context);
        self.mutex.unlock(self.io);
        if (previous) |generation| generation.lose(.replaced);
        return .taken;
    }

    fn mayTakeLocked(self: *Owner) Taken {
        const next = self.prepared orelse return .gone;
        if (self.shutting_down or next.lost.load(.acquire)) return .gone;
        if (self.current) |generation| if (!generation.lost.load(.acquire)) {
            if (generation.sessions.items.len != 0) return .occupied;
            if (generation.in_flight.load(.acquire) != 0) return .underway;
        };
        // Its `prepare` still holds it.
        if (next.in_flight.load(.acquire) != 0) return .underway;
        // Read with no call under way, so no apply is about to change it.
        if (!self.mcp_mutex.tryLock()) return .underway;
        defer self.mcp_mutex.unlock(self.io);
        return if (next.membership.? == self.mcp_generation) .taken else .stale;
    }

    /// Gives a new process the MCP membership the last one held. A failure
    /// leaves it without one, which the next apply repairs: it composes from
    /// the same members and the process treats each one as new.
    fn replayMcp(self: *Owner, generation: *Generation) void {
        var members: std.ArrayList(*mcp_runtime.Member) = .empty;
        defer {
            for (members.items) |member| member.release();
            members.deinit(self.allocator);
        }
        self.mcp_mutex.lockUncancelable(self.io);
        const registry_generation = self.mcp_generation;
        // Held for the call, which is made without the lock: an apply that
        // replaces the membership meanwhile does not free these.
        for (self.mcp_applied.memberList()) |member| {
            members.append(self.allocator, member) catch break;
            member.retain();
        }
        const complete = members.items.len == self.mcp_applied.memberList().len;
        self.mcp_mutex.unlock(self.io);
        if (registry_generation == 0) {
            generation.membership = registry_generation;
            return;
        }
        if (!complete) {
            generation.recordMcpReplayFailure(error.OutOfMemory);
            return;
        }
        if (members.items.len == 0) {
            generation.membership = registry_generation;
            return;
        }
        const outcome = applyMembership(generation, registry_generation, members.items) catch |err| {
            generation.recordMcpReplayFailure(err);
            return;
        };
        if (outcome == .applied)
            generation.membership = registry_generation
        else
            generation.recordMcpReplayFailure(outcome);
    }

    /// The running process, without starting one.
    fn live(self: *Owner) ?*Generation {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const generation = self.current orelse return null;
        if (generation.lost.load(.acquire)) return null;
        _ = generation.in_flight.fetchAdd(1, .acq_rel);
        return generation;
    }

    /// Counts a process lost `lived_ms` after it started, or a start that
    /// failed, and says what that holds back.
    fn noteLossLocked(self: *Owner, lived_ms: i64, cause: supervision.Cause) void {
        const change = self.policy.noteLoss(now(self), lived_ms, cause);
        self.last_cause = cause;
        const sink = self.options.log_sink orelse return;
        if (change.hold_ms) |hold_ms| sink.record(.warn, .@"execution.start_held", .{
            .origin = .unknown,
            .quick_losses = self.policy.quick_losses,
            .hold_ms = hold_ms,
        });
        if (change.deferred) sink.record(.warn, .@"execution.start_deferred", .{
            .origin = .environment,
            .cap_ms = supervision.deferral_cap_ms,
        });
        if (change.paused) sink.record(.@"error", .@"execution.starts_paused", .{
            .origin = .unknown,
            .losses = change.losses,
            .window_ms = supervision.loop_window_ms,
        });
    }

    /// Whether a start may happen now. Called and returns under `mutex`; a
    /// reading of the machine, which a deferral needs, is taken without it.
    /// Never waits for anything to change.
    fn admitLocked(self: *Owner) bool {
        var at = now(self);
        var reading: ?commit_headroom.Headroom = null;
        if (self.policy.wantsReading(at)) {
            self.mutex.unlock(self.io);
            reading = self.options.headroom.read();
            self.mutex.lockUncancelable(self.io);
            at = now(self);
        }
        const decision = self.policy.admit(at, reading);
        if (decision.resumed) |resumed| if (self.options.log_sink) |sink| {
            const recovered: ?commit_headroom.Headroom = if (resumed == .recovered) resumed.recovered else null;
            sink.record(.info, .@"execution.start_resumed", .{
                .reason = std.meta.activeTag(resumed),
                .commit_available_mib = if (recovered) |value| @as(?u64, value.available_bytes >> 20) else null,
                .commit_limit_mib = if (recovered) |value| @as(?u64, value.limit_bytes >> 20) else null,
            });
        };
        return decision.admission == .start;
    }

    pub const Status = struct {
        /// What an ask for a process meets now: `available` starts one when
        /// none is running; `held`, `deferred` and `paused` are answered as
        /// a process that died would answer, at once.
        availability: supervision.Availability,
        /// Whether `restart` would let an ask start a process that it would
        /// not start now: something holds starts back, and the owner is not
        /// shutting down.
        restart_available: bool,
        /// Why the latest process was lost, if one was.
        last_loss: ?supervision.Cause,
        /// Why starts are paused, when it is that a process will not run as
        /// this window starts it. A restart tries once more.
        refusal: ?rpc.StartRefusal = null,
    };

    /// Whether starts are held back now, and why the latest process went.
    ///
    /// Any thread, the main thread included. Takes only the owner's short
    /// lock, never the spawn lock, so a start under way -- which can hold
    /// that for as long as a process takes to agree on identity -- does not
    /// hold this up; nor does it read the machine.
    pub fn status(self: *Owner) Status {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const availability = self.policy.availability(now(self));
        return .{
            .availability = availability,
            .restart_available = !self.shutting_down and availability != .available,
            .last_loss = self.last_cause,
            .refusal = self.refusal,
        };
    }

    pub const RestartOutcome = enum {
        /// Something held starts back -- a pause, a deferral or a hold --
        /// and nothing does now.
        resumed,
        /// Nothing held starts back. The counts were cleared all the same.
        not_held,
        /// The owner is shutting down and starts nothing any more.
        shutting_down,
    };

    /// Someone asked, in so many words, for the process to be started
    /// again: every count that holds a start back starts over -- the pause,
    /// the deferral, the hold and the losses counted towards them.
    ///
    /// Starts nothing itself: the next ask starts a process, as every start
    /// is made on demand. Any thread, the main thread included, and never
    /// waits, for the same reason as `status`.
    pub fn restart(self: *Owner) RestartOutcome {
        self.mutex.lockUncancelable(self.io);
        if (self.shutting_down) {
            self.mutex.unlock(self.io);
            return .shutting_down;
        }
        const previous = self.policy.availability(now(self));
        self.policy.restart();
        self.refusal = null;
        self.mutex.unlock(self.io);
        if (self.options.log_sink) |sink| sink.record(.info, .@"execution.restart_requested", .{
            .previous = previous,
        });
        return if (previous == .available) .not_held else .resumed;
    }

    fn sendCreditLocked(self: *Owner, generation: *Generation, force: bool) void {
        _ = self;
        if (generation.lost.load(.acquire)) return;
        const owed_count = generation.granted.count - generation.announced.count;
        const owed_bytes = generation.granted.bytes - generation.announced.bytes;
        if (owed_count == 0 and owed_bytes == 0) return;
        if (!force and owed_count < credit_batch_count and owed_bytes < credit_batch_bytes) return;
        var bytes: [channel.max_control_payload_bytes]u8 = undefined;
        const written = payload.encode(rpc.Control, .{ .credit = generation.granted }, &bytes);
        // Never waits and never allocates: this runs on the main thread. A
        // frame that does not fit now is made up by the next one, because it
        // carries totals.
        if (generation.host.outbound.submitControl(0, bytes[0..written]) == .queued)
            generation.announced = generation.granted;
    }
};

// ---------------------------------------------------------------------------
// One execution process
// ---------------------------------------------------------------------------

const Loss = union(enum) {
    heartbeat_timeout: i64,
    /// Another process takes its place, or it was not to be used after all.
    replaced,
    link_closed,
    protocol_violation,
    call_failed,

    fn decoding(err: anyerror) Loss {
        return if (err == error.OutOfMemory) .call_failed else .protocol_violation;
    }
};

const Generation = struct {
    owner: *Owner,
    number: u32,
    floor: u64,
    host: execution_host.Host,
    pending: agent_link.pending.Table,
    reader: ?std.Thread = null,
    reader_done: std.atomic.Value(bool) = .init(false),
    /// The reader has come to the end of what the process wrote, and what that
    /// says of it is noted.
    read_out: std.Io.Event = .unset,
    lost: std.atomic.Value(bool) = .init(false),
    /// Started beside the process in use and not in its place yet: whatever
    /// becomes of it holds no start back and takes no Session with it.
    trial: std.atomic.Value(bool),
    /// The registry generation of the MCP membership it was given at its
    /// start; null until then, and when it did not take it.
    membership: ?u64 = null,
    stopping: std.atomic.Value(bool) = .init(false),
    stopped: bool = false,
    /// Runtime calls still using this generation.
    in_flight: std.atomic.Value(u32) = .init(0),
    /// Sessions Product still holds, under `owner.mutex`.
    sessions: std.ArrayList(*RemoteSession) = .empty,
    /// Credit totals, under `owner.mutex`.
    granted: rpc.Credit = .{ .count = 0, .bytes = 0 },
    announced: rpc.Credit = .{ .count = 0, .bytes = 0 },

    /// What this process reaches through callbacks, under `calls_mutex`.
    calls_mutex: std.Io.Mutex = .init,
    calls_idle: std.Io.Condition = .init,
    transports: std.AutoHashMapUnmanaged(u64, *Transport) = .empty,
    connections: std.AutoHashMapUnmanaged(u64, *Connection) = .empty,
    callbacks: std.AutoHashMapUnmanaged(u64, *Callback) = .empty,
    callback_threads: u32 = 0,

    watch: ?std.Thread = null,
    watch_stop: std.Io.Event = .unset,
    /// When the process last answered a ping, on the boot clock (includes suspend).
    answered_ms: std.atomic.Value(i64) = .init(0),
    /// Set by its first answer, and when it is lost. It answers once its
    /// Runtime stands, with everything it was started with.
    answered: std.Io.Event = .unset,
    /// When it started, on the awake clock used by the restart policy.
    started_ms: i64 = 0,
    /// Just before it was spawned, on the wall clock a fault record uses.
    spawned_unix_ms: i64 = 0,
    /// The process's own report that it is ending for want of memory or a
    /// thread: written once by the reader, then `reported` is set.
    report: supervision.Report = .{ .headroom = null },
    reported: std.atomic.Value(bool) = .init(false),
    /// Why the process will not run as it was started: its last frame, read
    /// by the reader before it reads the end of the stream.
    refusal: ?rpc.StartRefusal = null,

    fn start(owner: *Owner, number: u32, shared: ?execution_host.SharedSessions, trial: bool) ?*Generation {
        var failure: execution_host.StartFailure = .resource_unavailable;
        return startProcess(owner, number, shared, trial, &failure) orelse {
            if (owner.options.log_sink) |sink| {
                const origin: log.Origin = switch (failure) {
                    .link_unavailable, .resource_unavailable => .internal,
                    .executable_unknown, .spawn_failed, .unresponsive => .unknown,
                    .refused => |why| switch (why) {
                        .refused => |mismatch| switch (mismatch) {
                            .role => .internal,
                            .product_version, .link_revision, .core_manifest, .core_abi_revision => .environment,
                        },
                        .malformed_identity, .not_a_link, .violation => .internal,
                        .peer_closed_during_handshake, .transport_failed => .unknown,
                    },
                };
                sink.record(.@"error", .@"execution.start_failed", .{
                    .process_number = number,
                    .kind = std.meta.activeTag(failure),
                    .refused_reason = if (failure == .refused and failure.refused == .refused) @as(?agent_link.handshake.Refusal, failure.refused.refused) else null,
                    .link_failure = if (failure == .refused) @as(?std.meta.Tag(agent_link.Failure), std.meta.activeTag(failure.refused)) else null,
                    .origin = origin,
                });
            }
            return null;
        };
    }

    fn startProcess(owner: *Owner, number: u32, shared: ?execution_host.SharedSessions, trial: bool, start_failure: *execution_host.StartFailure) ?*Generation {
        const start_ms = now(owner);
        const self = owner.allocator.create(Generation) catch return null;
        self.* = .{
            .owner = owner,
            .number = number,
            .trial = .init(trial),
            .floor = @as(u64, number - 1) * generation_span,
            .host = undefined,
            .pending = undefined,
        };
        self.pending.init(owner.io, owner.allocator, owner.options.pending_slots) catch {
            owner.allocator.destroy(self);
            return null;
        };

        var floor_text: [64]u8 = undefined;
        const floor_argument = std.fmt.bufPrint(&floor_text, "{s}{d}", .{
            execution_host.session_floor_flag,
            self.floor,
        }) catch unreachable;
        var roots_storage: RootArguments = .{};
        var arguments_storage: [execution_host.Host.max_extra_arguments][]const u8 = undefined;
        var arguments: std.ArrayList([]const u8) = .initBuffer(&arguments_storage);
        arguments.appendAssumeCapacity(floor_argument);
        roots_storage.append(&arguments, owner.options.data_root, shared);
        const logging = @import("app_logging");
        var directory_text: [4096 + logging.directory_flag.len]u8 = undefined;
        var session_text: [32 + logging.session_flag.len]u8 = undefined;
        if (owner.options.logging) |launch| {
            if (std.fmt.bufPrint(&directory_text, logging.directory_flag ++ "{s}", .{launch.directory})) |arg| {
                arguments.appendAssumeCapacity(arg);
                arguments.appendAssumeCapacity(std.fmt.bufPrint(&session_text, logging.session_flag ++ "{x}", .{&launch.session}) catch unreachable);
            } else |_| {}
        }
        var argv_storage: [24][]const u8 = undefined;
        const spawn: execution_host.Host.Spawn = switch (owner.options.spawn) {
            .self => |state| .{ .self = .{ .arguments = arguments.items, .state = state } },
            .explicit => |prefix| explicit: {
                std.debug.assert(prefix.len + arguments.items.len <= argv_storage.len);
                @memcpy(argv_storage[0..prefix.len], prefix);
                @memcpy(argv_storage[prefix.len..][0..arguments.items.len], arguments.items);
                break :explicit .{ .explicit = argv_storage[0 .. prefix.len + arguments.items.len] };
            },
        };
        self.spawned_unix_ms = @intCast(@divTrunc(std.Io.Timestamp.now(owner.io, .real).nanoseconds, std.time.ns_per_ms));
        const failure = self.host.start(
            owner.io,
            owner.allocator,
            owner.options.identity,
            owner.options.queue_limits,
            spawn,
            // The same bound as an answer to a ping: until it says hello, a
            // process is starting under the spawn lock, and nothing else can
            // start one or shut the Owner down.
            owner.options.heartbeat_deadline_ms,
        ) catch {
            self.pending.deinit();
            owner.allocator.destroy(self);
            return null;
        };
        if (failure) |value| {
            start_failure.* = value;
            self.pending.deinit();
            owner.allocator.destroy(self);
            return null;
        }
        self.host.settle = .{ .context = self, .settle_fn = settleReader };
        self.host.outbound.shortage = &owner.shortage;
        self.started_ms = now(owner);
        if (owner.options.log_sink) |sink| sink.record(.info, .@"execution.started", .{
            .process_number = number,
            .pid = self.host.pid,
            .startup_ms = self.started_ms - start_ms,
        });
        self.reader = std.Thread.spawn(
            .{ .stack_size = channel.io_thread_stack_bytes },
            readerMain,
            .{self},
        ) catch {
            self.stopping.store(true, .release);
            _ = self.host.stop();
            self.host.deinit();
            self.pending.deinit();
            owner.allocator.destroy(self);
            return null;
        };
        self.answered_ms.store(heartbeatNow(owner.io), .release);
        // A process nobody can watch is one nobody can give up on.
        self.watch = owner.startThread(.watch_thread, channel.io_thread_stack_bytes, watchMain, .{self}) catch {
            self.lose(.call_failed);
            return self;
        };
        return self;
    }

    fn recordMcpReplayFailure(self: *Generation, reason: anytype) void {
        if (self.owner.options.log_sink) |sink| sink.record(.warn, .@"execution.mcp_replay_failed", .{
            .origin = .unknown,
            .process_number = self.number,
            .reason = reason,
        });
    }

    /// The process says it is ending for want of memory or a thread. The
    /// first report is the one kept; it is the last frame a process sends.
    fn noteReport(self: *Generation, failure: rpc.ResourceFailure) void {
        if (self.reported.load(.acquire)) return;
        const headroom: ?commit_headroom.Headroom = if (failure.available_bytes != null and failure.limit_bytes != null)
            .{ .available_bytes = failure.available_bytes.?, .limit_bytes = failure.limit_bytes.? }
        else
            null;
        self.report = .{ .headroom = headroom };
        self.reported.store(true, .release);
        if (self.owner.options.log_sink) |sink| sink.record(.warn, .@"execution.resource_failure_reported", .{
            .origin = .internal,
            .process_number = self.number,
            .commit_available_mib = if (failure.available_bytes) |value| @as(?u64, value >> 20) else null,
            .commit_limit_mib = if (failure.limit_bytes) |value| @as(?u64, value >> 20) else null,
        });
    }

    /// Asks the process for its first answer and waits for it. False when it
    /// went instead, or did not answer within the time any answer has.
    fn accepted(self: *Generation) bool {
        const io = self.owner.io;
        var bytes: [channel.max_control_payload_bytes]u8 = undefined;
        const written = payload.encode(rpc.Control, .{ .ping = 0 }, &bytes);
        _ = self.host.outbound.submitHeartbeat(bytes[0..written]);
        return execution_host.setWithin(io, &self.answered, self.owner.options.heartbeat_deadline_ms) and !self.lost.load(.acquire);
    }

    /// The process says it will not run as it was started. The next one would
    /// be started the same way, so none is until someone asks for it. One that
    /// was only prepared changes nothing: the next is started as before.
    fn noteRefusal(self: *Generation, why: rpc.StartRefusal) void {
        const owner = self.owner;
        owner.mutex.lockUncancelable(owner.io);
        if (!self.trial.load(.acquire)) {
            owner.refusal = why;
            owner.policy.pause();
        }
        owner.mutex.unlock(owner.io);
        if (owner.options.log_sink) |sink| sink.record(.@"error", .@"execution.start_refused", .{
            .origin = .environment,
            .process_number = self.number,
            .reason = why,
        });
    }

    /// Nothing can be written to the process any more: it has gone, or closed its
    /// end. What it wrote before is still to be read and may say why it went, so
    /// the reader comes first. Ending it ends what there is to read; one whose
    /// end stays open all the same is given up after `Options.last_words_ms`.
    fn loseUnwritable(self: *Generation) void {
        if (!self.stopping.load(.acquire) and !self.lost.load(.acquire)) {
            _ = self.host.terminate();
            _ = execution_host.setWithin(self.owner.io, &self.read_out, self.owner.options.last_words_ms);
        }
        self.lose(.link_closed);
    }

    /// The process is gone, or is about to be: say so once.
    fn lose(self: *Generation, reason: Loss) void {
        if (self.lost.swap(true, .acq_rel)) return;
        const stopping = self.stopping.load(.acquire);
        // Nothing that was in use is lost with it.
        const expected = stopping or reason == .replaced or self.trial.load(.acquire);
        // The signal before anything else answers, so that every answer
        // given for this process is true of a process that is ending.
        if (!stopping) _ = self.host.terminate();
        const owner = self.owner;
        // Why, from the facts this half has, each kept as it was had: the
        // process's own report, if it arrived, and the machine as this half
        // reads it now. An orderly stop is not a loss to judge.
        const reported: ?supervision.Report = if (self.reported.load(.acquire)) self.report else null;
        const sampled: ?commit_headroom.Headroom = if (expected) null else owner.options.headroom.read();
        const cause: ?supervision.Cause = if (expected) null else supervision.judge(.{ .reported = reported, .sampled = sampled });
        if (owner.options.log_sink) |sink| sink.record(if (expected) .info else .@"error", .@"execution.lost", .{
            .process_number = self.number,
            .pid = self.host.pid,
            .lived_ms = now(owner) - self.started_ms,
            .reason = std.meta.activeTag(reason),
            .silent_ms = if (reason == .heartbeat_timeout) @as(?i64, reason.heartbeat_timeout) else null,
            .self_reported = reported != null,
            .commit_available_mib = if (sampled) |value| @as(?u64, value.available_bytes >> 20) else null,
            .commit_limit_mib = if (sampled) |value| @as(?u64, value.limit_bytes >> 20) else null,
            .cause = cause,
            .origin = if (cause) |value| @as(?log.Origin, if (value == .resource_exhaustion) .environment else .unknown) else null,
        });
        self.pending.close();
        self.watch_stop.set(self.owner.io);
        self.answered.set(self.owner.io);
        // Whatever this process asked for is no longer wanted.
        self.calls_mutex.lockUncancelable(self.owner.io);
        var callbacks = self.callbacks.valueIterator();
        while (callbacks.next()) |callback| callback.*.withdraw();
        self.calls_mutex.unlock(self.owner.io);
        owner.mutex.lockUncancelable(owner.io);
        if (owner.current == self) owner.current = null;
        if (cause) |value| {
            owner.noteLossLocked(now(owner) - self.started_ms, value);
            const range: RouteRange = .{
                .first = self.floor,
                .end = self.floor + generation_span,
                .process_id = self.host.pid,
                .spawned_unix_ms = self.spawned_unix_ms,
                .cause = value,
            };
            owner.loss = if (owner.loss) |earlier| .{
                .first = @min(earlier.first, range.first),
                .end = @max(earlier.end, range.end),
                .process_id = range.process_id,
                .spawned_unix_ms = range.spawned_unix_ms,
                .cause = if (earlier.cause == range.cause) range.cause else .unexpected,
            } else range;
        }
        owner.mutex.unlock(owner.io);
        _ = owner.options.wake.notify();
    }

    fn stop(self: *Generation) void {
        if (self.stopped) return;
        self.stopped = true;
        self.stopping.store(true, .release);
        _ = self.host.stop();
        // The settle hook joined the reader; anything left waiting is told
        // the link is gone.
        self.lose(.link_closed);
        if (self.owner.options.log_sink) |sink| sink.record(.info, .@"execution.reaped", .{
            .process_number = self.number,
            .exit_kind = if (self.host.term) |term| @as(?std.meta.Tag(std.process.Child.Term), std.meta.activeTag(term)) else null,
            .exit_status = self.host.exitStatus(),
            .terminated_by_us = self.host.terminatedByUs(),
        });
    }

    fn collectable(self: *Generation) bool {
        if (!(self.lost.load(.acquire) and
            self.reader_done.load(.acquire) and
            self.in_flight.load(.acquire) == 0 and
            self.sessions.items.len == 0)) return false;
        self.calls_mutex.lockUncancelable(self.owner.io);
        defer self.calls_mutex.unlock(self.owner.io);
        return self.callback_threads == 0;
    }

    fn destroy(self: *Generation) void {
        const allocator = self.owner.allocator;
        const io = self.owner.io;
        if (!self.stopped) self.stop();
        if (self.reader) |thread| thread.join();
        self.reader = null;
        if (self.watch) |thread| thread.join();
        self.watch = null;
        // Callbacks were cancelled when the process went; each still finishes
        // the exchange it is in and closes what it was the last user of.
        self.calls_mutex.lockUncancelable(io);
        while (self.callback_threads != 0) self.calls_idle.waitUncancelable(io, &self.calls_mutex);
        self.calls_mutex.unlock(io);
        self.releaseCallees();
        std.debug.assert(self.connections.count() == 0 and self.transports.count() == 0);
        self.connections.deinit(allocator);
        self.transports.deinit(allocator);
        self.callbacks.deinit(allocator);
        self.host.deinit();
        self.pending.deinit();
        for (self.sessions.items) |remote| remote.destroy(allocator);
        self.sessions.deinit(allocator);
        allocator.destroy(self);
    }

    /// Closes what the process opened and lets go of what it stood in for,
    /// once it is gone: nothing there will. A connection still in an exchange
    /// is closed by the exchange's own thread when it ends.
    fn releaseCallees(self: *Generation) void {
        const io = self.owner.io;
        var closing: std.ArrayList(*Connection) = .empty;
        defer closing.deinit(self.owner.allocator);
        var releasing: std.ArrayList(*Transport) = .empty;
        defer releasing.deinit(self.owner.allocator);
        self.calls_mutex.lockUncancelable(io);
        var connections = self.connections.iterator();
        while (connections.next()) |entry| {
            const connection = entry.value_ptr.*;
            if (connection.closing) continue;
            connection.closing = true;
            if (connection.calls != 0) continue;
            closing.append(self.owner.allocator, connection) catch {};
        }
        for (closing.items) |connection| _ = self.connections.remove(connection.id);
        var transports = self.transports.iterator();
        while (transports.next()) |entry| entry.value_ptr.*.released = true;
        self.calls_mutex.unlock(io);
        for (closing.items) |connection| self.closeConnection(connection);
        self.calls_mutex.lockUncancelable(io);
        transports = self.transports.iterator();
        while (transports.next()) |entry| {
            if (entry.value_ptr.*.connections == 0)
                releasing.append(self.owner.allocator, entry.value_ptr.*) catch {};
        }
        for (releasing.items) |transport| _ = self.transports.remove(transport.id);
        self.calls_mutex.unlock(io);
        for (releasing.items) |transport| transport.destroy(self.owner.allocator);
    }

    /// Ends a connection taken out of the table, and the transport with it
    /// if that was the transport's last connection and it is released.
    fn closeConnection(self: *Generation, connection: *Connection) void {
        const transport = connection.transport;
        transport.member.transport().close_fn(connection.backend);
        self.owner.allocator.destroy(connection);
        self.calls_mutex.lockUncancelable(self.owner.io);
        transport.connections -= 1;
        const done = transport.released and transport.connections == 0;
        if (done) _ = self.transports.remove(transport.id);
        self.calls_mutex.unlock(self.owner.io);
        if (done) transport.destroy(self.owner.allocator);
    }

    /// The name this process knows `member` by, registering it if it has
    /// none yet. Callers hold the MCP lock, so one member is never named
    /// twice.
    fn nameMember(self: *Generation, member: *mcp_runtime.Member) std.mem.Allocator.Error!u64 {
        const io = self.owner.io;
        self.calls_mutex.lockUncancelable(io);
        defer self.calls_mutex.unlock(io);
        var existing = self.transports.valueIterator();
        while (existing.next()) |transport| {
            if (transport.*.member == member and !transport.*.released) return transport.*.id;
        }
        try self.transports.ensureUnusedCapacity(self.owner.allocator, 1);
        const transport = try self.owner.allocator.create(Transport);
        member.retain();
        transport.* = .{ .id = self.owner.nextName(), .member = member };
        self.transports.putAssumeCapacity(transport.id, transport);
        return transport.id;
    }

    fn settleReader(context: ?*anyopaque) void {
        const self: *Generation = @ptrCast(@alignCast(context.?));
        if (self.reader) |thread| thread.join();
        self.reader = null;
    }

    fn release(self: *Generation) void {
        _ = self.in_flight.fetchSub(1, .acq_rel);
    }
};

fn readerMain(self: *Generation) void {
    defer {
        self.reader_done.store(true, .release);
        _ = self.owner.options.wake.notify();
    }
    if (builtin.is_test) if (self.owner.options.before_reading) |hook| hook.call_fn(hook.context, &self.lost);
    var inbound: channel.Inbound = undefined;
    while (true) {
        inbound.init(
            self.owner.io,
            self.owner.allocator,
            &self.host.reader.interface,
            self.owner.options.message_limits,
            .{ .context = self, .deliver_fn = deliverFrame },
        ) catch {
            if (self.owner.shortage.wait(.read_buffer)) continue;
            self.lose(.call_failed);
            return self.read_out.set(self.owner.io);
        };
        break;
    }
    inbound.shortage = &self.owner.shortage;
    const end = inbound.run();
    inbound.deinit();
    switch (end) {
        .peer_closed, .read_failed => self.lose(.link_closed),
        .out_of_memory => self.lose(.call_failed),
        .violation => self.lose(.protocol_violation),
        .consumer_stopped => {}, // deliverFrame has already recorded the cause.
    }
    // All it wrote is noted. Ending what served its MCP calls can take a while,
    // and nobody has to wait for that.
    self.read_out.set(self.owner.io);
    self.releaseCallees();
}

/// The restart policy's clock: how long a process lived, and until when
/// starts are held.
fn now(owner: *const Owner) i64 {
    if (builtin.is_test) if (owner.options.restart_clock) |clock| return clock.now_ms_fn(clock.context);
    return std.Io.Timestamp.now(owner.io, .awake).toMilliseconds();
}

// This clock advances during system sleep. Keep the restart policy and wait
// deadlines on their original awake clock.
fn heartbeatNow(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .boot).toMilliseconds();
}

const Heartbeat = struct {
    window: execution_host.ObservationWindow,
    number: u64 = 0,

    const Action = union(enum) { ping: u64, lost: i64 };

    fn check(self: *Heartbeat, now_ms: i64, answered_ms: i64, log_sink: ?log.Sink) Action {
        const observation = self.window.observe(now_ms);
        if (observation.gap_ms) |gap| if (log_sink) |sink| sink.record(.info, .@"app.timer_gap", .{
            .observer = .execution_heartbeat,
            .gap_ms = gap,
        });
        const observed_ms = observation.elapsed_ms;
        const silent_ms = @min(observed_ms, now_ms - answered_ms);
        if (silent_ms > self.window.bound_ms) return .{ .lost = silent_ms };
        self.number += 1;
        return .{ .ping = self.number };
    }
};

/// Pings the process on a clock, and gives it up when it has not answered
/// within the deadline.
fn watchMain(self: *Generation) void {
    const io = self.owner.io;
    const options = self.owner.options;
    var heartbeat: Heartbeat = .{ .window = .init(self.answered_ms.load(.acquire), options.heartbeat_deadline_ms) };
    while (!self.lost.load(.acquire)) {
        self.watch_stop.waitTimeout(io, .{ .duration = .{
            .raw = .fromMilliseconds(@intCast(options.heartbeat_interval_ms)),
            .clock = .awake,
        } }) catch {};
        if (self.lost.load(.acquire)) return;
        switch (heartbeat.check(heartbeatNow(io), self.answered_ms.load(.acquire), options.log_sink)) {
            .lost => |silent_ms| return self.lose(.{ .heartbeat_timeout = silent_ms }),
            .ping => |number| {
                // The heartbeat's own slot: never refused for room, never an
                // allocation, so a shortage cannot cost the ping.
                var bytes: [channel.max_control_payload_bytes]u8 = undefined;
                const written = payload.encode(rpc.Control, .{ .ping = number }, &bytes);
                _ = self.host.outbound.submitHeartbeat(bytes[0..written]);
            },
        }
        // The window's clock for a shortage that has gone quiet.
        self.owner.shortage.poll();
    }
}

fn deliverFrame(context: ?*anyopaque, kind: agent_link.Kind, correlation: u64, bytes: []const u8) channel.Flow {
    const self: *Generation = @ptrCast(@alignCast(context.?));
    receiveFrame(self, kind, correlation, bytes) catch |err| {
        self.lose(if (err == error.DispatchFailed) .call_failed else Loss.decoding(err));
        return .stop;
    };
    return .ok;
}

/// `function(args)`, which has no effect when it fails, until it returns
/// anything but a refusal for want of memory, or the allowance is spent.
fn waitingOut(owner: *Owner, site: Site, comptime function: anytype, args: anytype) @TypeOf(@call(.auto, function, args)) {
    while (true) return @call(.auto, function, args) catch |err| {
        if (err == error.OutOfMemory and owner.shortage.wait(site)) continue;
        return err;
    };
}

fn copyBytes(allocator: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error![]u8 {
    return allocator.dupe(u8, bytes);
}

fn receiveFrame(self: *Generation, kind: agent_link.Kind, correlation: u64, bytes: []const u8) !void {
    const owner = self.owner;
    switch (kind) {
        .response => {
            const owned = try waitingOut(owner, .receive_copy, copyBytes, .{ owner.allocator, bytes });
            self.pending.deposit(correlation, owned);
        },
        .request => {
            _ = try rpc.decodeHeader(rpc.Callback, bytes);
            const callback = try waitingOut(owner, .bookkeeping, std.mem.Allocator.create, .{ owner.allocator, Callback });
            callback.* = .{ .generation = self, .correlation = correlation, .bytes = undefined };
            callback.bytes = waitingOut(owner, .receive_copy, copyBytes, .{ owner.allocator, bytes }) catch {
                owner.allocator.destroy(callback);
                return error.OutOfMemory;
            };
            self.calls_mutex.lockUncancelable(owner.io);
            while (true) {
                self.callbacks.put(owner.allocator, correlation, callback) catch {
                    self.calls_mutex.unlock(owner.io);
                    if (owner.shortage.wait(.bookkeeping)) {
                        self.calls_mutex.lockUncancelable(owner.io);
                        continue;
                    }
                    callback.destroy(owner.allocator);
                    return error.OutOfMemory;
                };
                break;
            }
            self.callback_threads += 1;
            self.calls_mutex.unlock(owner.io);
            const thread = owner.startThread(.call_thread, callback_stack_bytes, serveCallback, .{callback}) catch {
                callback.finish();
                return error.DispatchFailed;
            };
            thread.detach();
        },
        .control => {
            var storage: [64]u8 = undefined;
            var fixed = std.heap.FixedBufferAllocator.init(&storage);
            const value = try payload.decodeExact(rpc.Control, fixed.allocator(), bytes);
            switch (value) {
                .pong => {
                    self.answered_ms.store(heartbeatNow(owner.io), .release);
                    self.answered.set(owner.io);
                },
                .cancel => |target| {
                    self.calls_mutex.lockUncancelable(owner.io);
                    if (self.callbacks.get(target)) |callback| callback.withdraw();
                    self.calls_mutex.unlock(owner.io);
                },
                .resource_failure => |failure| self.noteReport(failure),
                .start_refused => |why| self.noteRefusal(why),
                .credit, .ping => return error.InvalidControl,
            }
        },
        .event_ready => {
            _ = owner.options.wake.notify();
        },
        .event => {
            // Text borrows the frame; only the receipts are decoded apart,
            // and buildEvent copies them into the event it owns.
            var arena = std.heap.ArenaAllocator.init(owner.allocator);
            defer arena.deinit();
            const value = try waitingOut(owner, .event, payload.decodeExact, .{ rpc.Event, arena.allocator(), bytes });
            var event = try waitingOut(owner, .event, buildEvent, .{ owner.allocator, value });
            // Never waits: the grant guarantees room. A refusal means the far
            // side sent past its grant, which ends the link.
            errdefer event.deinit();
            try owner.pump.enqueue(event);
            _ = owner.events_received.fetchAdd(1, .acq_rel);
            _ = owner.options.wake.notify();
        },
        else => return error.UnexpectedFrame,
    }
}

fn buildEvent(allocator: std.mem.Allocator, value: rpc.Event) !contract.OwnedCoreEvent {
    if (value.sequence == 0) return error.InvalidEventSequence;
    const json = try allocator.dupe(u8, value.json);
    errdefer allocator.free(json);
    const receipts = try allocator.dupe(contract.OutputReceipt, value.output_receipts);
    errdefer allocator.free(receipts);
    for (receipts) |*receipt| receipt.validate() catch return error.InvalidOutputReceipt;
    return .{
        .sequence = value.sequence,
        .output_receipts = receipts,
        .session_id = value.session_id,
        .run_id = value.run_id,
        .encoded_bytes = @intCast(value.encoded_bytes),
        .json = json,
        // The Agent's own decoder, which is also the check that these are
        // the bytes they claim to be.
        .event = try agent.decodeCoreEvent(allocator, json),
        .allocator = allocator,
    };
}

// ---------------------------------------------------------------------------
// Callbacks
// ---------------------------------------------------------------------------

/// A transport the process stands in for: one member of a membership this
/// half composed, kept alive here for as long as the process may use it.
const Transport = struct {
    id: u64,
    member: *mcp_runtime.Member,
    connections: u32 = 0,
    /// The process let go of it, or is gone.
    released: bool = false,

    fn destroy(self: *Transport, allocator: std.mem.Allocator) void {
        self.member.release();
        allocator.destroy(self);
    }
};

const Connection = struct {
    id: u64,
    transport: *Transport,
    backend: *anyopaque,
    /// Exchanges in progress on it.
    calls: u32 = 0,
    closing: bool = false,
};

/// One callback being served.
const Callback = struct {
    generation: *Generation,
    correlation: u64,
    bytes: []u8,
    cancelled: std.atomic.Value(bool) = .init(false),
    /// An HTTP effect's cancellation while one runs, under `calls_mutex`:
    /// a withdrawal requests it, which also signals its transport.
    http_cancellation: ?*contract.http_transport.Cancellation = null,

    fn withdraw(self: *Callback) void {
        self.cancelled.store(true, .release);
        if (self.http_cancellation) |value| value.request();
    }

    fn watchHttp(self: *Callback, value: *contract.http_transport.Cancellation) void {
        const generation = self.generation;
        generation.calls_mutex.lockUncancelable(generation.owner.io);
        defer generation.calls_mutex.unlock(generation.owner.io);
        self.http_cancellation = value;
        if (self.cancelled.load(.acquire)) value.request();
    }

    fn unwatchHttp(self: *Callback) void {
        const generation = self.generation;
        generation.calls_mutex.lockUncancelable(generation.owner.io);
        defer generation.calls_mutex.unlock(generation.owner.io);
        self.http_cancellation = null;
    }

    fn cancellation(self: *Callback) mcp_connector.Cancellation {
        return .{ .context = self, .is_cancelled_fn = isCancelled };
    }

    fn isCancelled(context: ?*const anyopaque) bool {
        const self: *const Callback = @ptrCast(@alignCast(context.?));
        return self.cancelled.load(.acquire);
    }

    fn destroy(self: *Callback, allocator: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.bytes);
        allocator.free(self.bytes);
        allocator.destroy(self);
    }

    /// Off the table, and this thread no longer counted. Once the count is
    /// down the next sweep may destroy the generation, and an exit the Owner
    /// with it, so what is needed afterwards is taken before.
    fn finish(self: *Callback) void {
        const generation = self.generation;
        const allocator = generation.owner.allocator;
        const io = generation.owner.io;
        const wake = generation.owner.options.wake;
        generation.calls_mutex.lockUncancelable(io);
        _ = generation.callbacks.remove(self.correlation);
        generation.callback_threads -= 1;
        if (generation.callback_threads == 0) generation.calls_idle.broadcast(io);
        generation.calls_mutex.unlock(io);
        if (builtin.is_test) if (TestSupport.after_callback_counted_down) |hook| hook.call_fn(hook.context);
        self.destroy(allocator);
        _ = wake.notify();
    }
};

fn serveCallback(callback: *Callback) void {
    defer callback.finish();
    const generation = callback.generation;
    const allocator = generation.owner.allocator;
    const header = rpc.decodeHeader(rpc.Callback, callback.bytes) catch unreachable;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answer = switch (header.method) {
        inline else => |method| answer: {
            const request = waitingOut(generation.owner, .decode, rpc.decodeRequest, .{ method, arena, header.body }) catch |err|
                return generation.lose(Loss.decoding(err));
            break :answer performCallback(callback, method, header.handle, request) catch |err| return generation.lose(Loss.decoding(err));
        },
    };
    defer {
        std.crypto.secureZero(u8, answer);
        allocator.free(answer);
    }
    // `.closed` is the process already gone; nobody waits for this answer.
    _ = generation.host.outbound.submitWaiting(.response, callback.correlation, answer) catch {};
}

/// A callback's answer, encoded after its effect: a refusal is waited out
/// here, never by performing the effect again.
fn encodeAnswer(generation: *Generation, comptime method: rpc.Callback, value: rpc.Response(method)) std.mem.Allocator.Error![]u8 {
    return waitingOut(generation.owner, .encode, rpc.encodeOk, .{ method, generation.owner.allocator, value });
}

/// The encoded answer, or InvalidHandle when the request names nothing this process
/// was given.
fn performCallback(
    callback: *Callback,
    comptime method: rpc.Callback,
    handle: u64,
    request: rpc.Request(method),
) (std.mem.Allocator.Error || error{InvalidHandle})![]u8 {
    const generation = callback.generation;
    const owner = generation.owner;
    const allocator = owner.allocator;
    const io = owner.io;
    switch (method) {
        .mcp_open => {
            generation.calls_mutex.lockUncancelable(io);
            const transport = generation.transports.get(handle) orelse {
                generation.calls_mutex.unlock(io);
                return error.InvalidHandle;
            };
            if (transport.released) {
                generation.calls_mutex.unlock(io);
                return error.InvalidHandle;
            }
            // Counted before the open, so the transport outlives it.
            transport.connections += 1;
            generation.calls_mutex.unlock(io);
            const outcome = transport.member.transport().open_fn(
                transport.member.transport().context,
                request.purpose,
                request.era,
                request.timeout_ms,
            );
            // Whether the count taken above still has to be given back here.
            var counted = true;
            const opened: rpc.McpOpened = switch (outcome) {
                .failure => |failure| .{ .failure = failure },
                .connection => |backend| opened: {
                    const connection = allocator.create(Connection) catch {
                        transport.member.transport().close_fn(backend);
                        break :opened .{ .failure = .fatal };
                    };
                    connection.* = .{ .id = owner.nextName(), .transport = transport, .backend = backend };
                    generation.calls_mutex.lockUncancelable(io);
                    // A process that went while this opened will never close
                    // it, so it is not registered for one.
                    const registered = !generation.lost.load(.acquire) and
                        if (generation.connections.put(allocator, connection.id, connection)) true else |_| false;
                    generation.calls_mutex.unlock(io);
                    if (!registered) {
                        // Gives the count back itself.
                        generation.closeConnection(connection);
                        counted = false;
                        break :opened .{ .failure = .fatal };
                    }
                    break :opened .{ .connection = connection.id };
                },
            };
            if (opened == .failure and counted) {
                generation.calls_mutex.lockUncancelable(io);
                transport.connections -= 1;
                const done = transport.released and transport.connections == 0;
                if (done) _ = generation.transports.remove(transport.id);
                generation.calls_mutex.unlock(io);
                if (done) transport.destroy(allocator);
            }
            return encodeAnswer(generation, method, opened);
        },
        .mcp_request, .mcp_notify => {
            const connection = beginExchange(generation, handle) orelse return error.InvalidHandle;
            defer endExchange(generation, connection);
            const member = connection.transport.member;
            const transport = member.transport();
            const encoded = switch (method) {
                .mcp_request => encoded: {
                    // The same fail-closed scan the in-process connector
                    // applies, here where the secrets are.
                    if (member.containsSecret(request.bytes))
                        break :encoded encodeAnswer(generation, method, .{ .failure = .fatal });
                    const exchange = if (request.tool) transport.tool_request_fn orelse transport.request_fn else transport.request_fn;
                    const outcome = exchange(connection.backend, allocator, request.bytes, request.timeout_ms, callback.cancellation());
                    break :encoded switch (outcome) {
                        .failure => |failure| encodeAnswer(generation, method, .{ .failure = failure }),
                        .response => |response| response: {
                            defer if (response.body.len != 0) {
                                std.crypto.secureZero(u8, response.body);
                                allocator.free(response.body);
                            };
                            if (member.containsSecret(response.body))
                                break :response encodeAnswer(generation, method, .{ .failure = .fatal });
                            break :response encodeAnswer(generation, method, .{ .response = .{
                                .http_status = response.http_status,
                                .body = response.body,
                            } });
                        },
                    };
                },
                .mcp_notify => encoded: {
                    if (member.containsSecret(request.bytes))
                        break :encoded encodeAnswer(generation, method, .fatal);
                    break :encoded encodeAnswer(generation, method, transport.notify_fn(
                        connection.backend,
                        request.bytes,
                        request.timeout_ms,
                        callback.cancellation(),
                    ));
                },
                else => comptime unreachable,
            };
            return encoded;
        },
        .mcp_close => {
            generation.calls_mutex.lockUncancelable(io);
            const connection = generation.connections.get(handle) orelse {
                generation.calls_mutex.unlock(io);
                return error.InvalidHandle;
            };
            connection.closing = true;
            const now_closing = connection.calls == 0;
            if (now_closing) _ = generation.connections.remove(handle);
            generation.calls_mutex.unlock(io);
            if (now_closing) generation.closeConnection(connection);
            return encodeAnswer(generation, method, {});
        },
        .mcp_manage => {
            const capability = mcpManageOf(generation, handle) orelse return encodeAnswer(generation, method, switch (request) {
                .list => .{ .list = null },
                .add, .remove => .{ .answer = .{ .refused = .unavailable } },
            });
            switch (request) {
                .list => {
                    const list = capability.list_fn(capability.context, allocator);
                    defer if (list) |bytes| allocator.free(bytes);
                    return encodeAnswer(generation, method, .{ .list = list });
                },
                .add, .remove => {
                    var run: contract.McpManageRunIdentity = undefined;
                    var bytes: []const u8 = undefined;
                    switch (request) {
                        .add => |add| {
                            run = .{ .task_id = add.task_id, .run_id = add.run_id, .generation = add.generation };
                            bytes = add.json;
                        },
                        .remove => |remove| {
                            run = .{ .task_id = remove.task_id, .run_id = remove.run_id, .generation = remove.generation };
                            bytes = remove.name;
                        },
                        .list => unreachable,
                    }
                    // The Host's own copy, in the allocator its capability names.
                    const copy = capability.allocator.dupe(u8, bytes) catch
                        return encodeAnswer(generation, method, .{ .answer = .{ .refused = .unavailable } });
                    const owned: contract.mcp_manage.OwnedBytes = .{ .allocator = capability.allocator, .bytes = copy };
                    const submission: contract.McpManageSubmission = if (request == .add) .{ .add = owned } else .{ .remove = owned };
                    const answer = capability.submit_fn(capability.context, run, submission);
                    if (answer != .accepted) {
                        var refused = submission;
                        refused.deinit();
                    }
                    return encodeAnswer(generation, method, .{ .answer = answer });
                },
            }
        },
        .scheduled_tasks => {
            const capability = scheduledTasksOf(generation, handle) orelse
                return encodeAnswer(generation, method, contract.scheduled_tasks.Submitted.unavailable);
            // The Host's own copy, in the allocator its capability names.
            const copy = capability.allocator.dupe(u8, request.arguments) catch
                return encodeAnswer(generation, method, contract.scheduled_tasks.Submitted.unavailable);
            var submission: contract.scheduled_tasks.Submission = .{
                .request_id = request.request_id,
                .arguments = .{ .allocator = capability.allocator, .bytes = copy },
            };
            const answer = capability.submit_fn(capability.context, .{
                .task_id = request.task_id,
                .run_id = request.run_id,
                .generation = request.generation,
            }, submission);
            if (answer != .queued) submission.arguments.deinit();
            return encodeAnswer(generation, method, answer);
        },
        .memory => {
            const capability = memoryOf(generation, handle) orelse
                return encodeAnswer(generation, method, contract.manage_memory.Submitted.unavailable);
            // The Host's own copy, in the allocator its capability names.
            const copy = capability.allocator.dupe(u8, request.arguments) catch
                return encodeAnswer(generation, method, contract.manage_memory.Submitted.unavailable);
            var submission: contract.manage_memory.Submission = .{
                .request_id = request.request_id,
                .arguments = .{ .allocator = capability.allocator, .bytes = copy },
            };
            const answer = capability.submit_fn(capability.context, .{
                .task_id = request.task_id,
                .run_id = request.run_id,
                .generation = request.generation,
            }, submission);
            if (answer != .queued) submission.arguments.deinit();
            return encodeAnswer(generation, method, answer);
        },
        .mcp_connection_lost => {
            generation.calls_mutex.lockUncancelable(io);
            const transport = generation.transports.get(handle) orelse {
                generation.calls_mutex.unlock(io);
                return error.InvalidHandle;
            };
            // Reported only during an exchange, but the connection's own call
            // has already returned: a stopping generation may close it and
            // release the transport now. The member, whose transport owner
            // keeps the notifier alive, stays for the notification.
            const member = transport.member;
            member.retain();
            generation.calls_mutex.unlock(io);
            defer member.release();
            if (member.transport().connection_lost) |lost| lost.notify();
            return encodeAnswer(generation, method, {});
        },
        .mcp_manage_wake => {
            if (mcpManageOf(generation, handle)) |capability| capability.wake_fn(capability.context);
            return encodeAnswer(generation, method, {});
        },
        .office_read => {
            const loan = EffectsLoan.take(generation, handle, request.run_id) orelse
                return encodeAnswer(generation, method, .{ .failed = .unavailable });
            defer loan.giveBack();
            const input = loan.effects.office orelse return encodeAnswer(generation, method, .{ .failed = .unavailable });
            if (!request.args.valid()) return encodeAnswer(generation, method, .{ .failed = .invalid_arguments });
            const result = input.read_fn(input.context, allocator, request.args, &callback.cancelled);
            defer if (result == .page) allocator.free(result.page);
            return encodeAnswer(generation, method, result);
        },
        .knowledge_search => {
            const loan = EffectsLoan.take(generation, handle, request.run_id) orelse
                return encodeAnswer(generation, method, .{ .failed = .unavailable });
            defer loan.giveBack();
            const input = loan.effects.knowledge orelse return encodeAnswer(generation, method, .{ .failed = .unavailable });
            if (!request.args.valid()) return encodeAnswer(generation, method, .{ .failed = .invalid_arguments });
            var cancel: contract.CompletionCancellation = .{};
            callback.watchHttp(&cancel);
            defer callback.unwatchHttp();
            const result = input.search_fn(input.context, allocator, request.args, &cancel);
            defer if (result == .found) allocator.free(result.found);
            return encodeAnswer(generation, method, result);
        },
        .vision_read, .image_read => {
            const loan = EffectsLoan.take(generation, handle, request.run_id);
            defer if (loan) |value| value.giveBack();
            const reader: ?contract.view_image.Reader = if (loan) |value| switch (method) {
                .vision_read => if (value.effects.vision) |vision| .{ .context = vision.context, .read_fn = vision.read_fn } else null,
                else => if (value.effects.image) |image| image.images else null,
            } else null;
            const input = reader orelse return encodeAnswer(generation, method, .{ .failed = .vision_unavailable });
            var cancel: contract.CompletionCancellation = .{};
            callback.watchHttp(&cancel);
            defer callback.unwatchHttp();
            const result = input.read_fn(input.context, allocator, request.path, &cancel);
            defer if (result == .image) allocator.free(result.image.bytes);
            return encodeAnswer(generation, method, result);
        },
        .delivery_inspect => {
            const loan = EffectsLoan.take(generation, handle, request.run_id);
            defer if (loan) |value| value.giveBack();
            const input = (if (loan) |value| value.effects.delivery else null) orelse
                return encodeAnswer(generation, method, .{ .failed = .unavailable });
            return encodeAnswer(generation, method, input.inspect_fn(input.context, request.path, &callback.cancelled));
        },
        .media_credential_read => {
            const loan = EffectsLoan.take(generation, handle, request.run_id);
            defer if (loan) |value| value.giveBack();
            const reader: ?contract.ImageGenerationCredentialReader = if (loan) |value| switch (request.tool) {
                .image => if (value.effects.image) |image| image.binding.credential_reader else null,
                .vision => if (value.effects.vision) |vision| vision.credential else null,
                .video => if (value.effects.video) |video| video.credential else null,
                .audio => if (value.effects.audio) |audio| audio.credential else null,
            } else null;
            const source = reader orelse return encodeAnswer(generation, method, null);
            const buffer = allocator.alloc(u8, request.capacity) catch return encodeAnswer(generation, method, null);
            defer {
                std.crypto.secureZero(u8, buffer);
                allocator.free(buffer);
            }
            const count = source.read_fn(source.context, buffer) orelse return encodeAnswer(generation, method, null);
            if (count > buffer.len) return encodeAnswer(generation, method, null);
            return encodeAnswer(generation, method, buffer[0..count]);
        },
        .media_perform => return performMedia(callback, handle, request),
        .image_commit => {
            const loan = EffectsLoan.take(generation, handle, request.run_id);
            defer if (loan) |value| value.giveBack();
            const image = (if (loan) |value| value.effects.image else null) orelse
                return encodeAnswer(generation, method, .{ .failed = .{ .code = .unavailable } });
            var cancellation: contract.http_transport.Cancellation = .{};
            callback.watchHttp(&cancellation);
            defer callback.unwatchHttp();
            const output = image.binding.output;
            return encodeAnswer(generation, method, output.commit_fn(output.context, request.bytes, request.format, &cancellation));
        },
        .media_job_commit => {
            const loan = EffectsLoan.take(generation, handle, request.run_id);
            defer if (loan) |value| value.giveBack();
            const job = (if (loan) |value| switch (request.tool) {
                .video => value.effects.video,
                .audio => value.effects.audio,
            } else null) orelse
                return encodeAnswer(generation, method, .{ .failed = .{ .output_failed = .resource } });
            var cancellation: contract.http_transport.Cancellation = .{};
            callback.watchHttp(&cancellation);
            defer callback.unwatchHttp();
            const id = contract.MediaJobId.init(request.job_id) catch
                return encodeAnswer(generation, method, .{ .failed = .{ .output_failed = .resource } });
            var reader = std.Io.Reader.fixed(request.bytes orelse "");
            const output = job.output;
            if (request.left) |left| {
                if (output.leave_fn) |leave| leave(output.context, &id, left);
                return encodeAnswer(generation, method, .{ .failed = .unavailable });
            }
            return encodeAnswer(generation, method, output.commit_fn(output.context, &id, if (request.bytes != null) &reader else null, request.length, &cancellation));
        },
        .mcp_release => {
            generation.calls_mutex.lockUncancelable(io);
            const transport = generation.transports.get(handle) orelse {
                generation.calls_mutex.unlock(io);
                return error.InvalidHandle;
            };
            transport.released = true;
            const done = transport.connections == 0;
            if (done) _ = generation.transports.remove(handle);
            generation.calls_mutex.unlock(io);
            if (done) transport.destroy(allocator);
            return encodeAnswer(generation, method, {});
        },
    }
}

/// The effects the Run `run_id` of the Session named by `handle` was given,
/// lent to one callback while its effect runs. They point into what Product
/// prepared for the Run, which Product releases as soon as the Run is over,
/// so the Run's end waits for every loan to come back. In process the same
/// holds by construction: a Run's execute returns only after its tools have.
const EffectsLoan = struct {
    remote: *RemoteSession,
    run_id: u64,
    effects: RunEffects,

    /// `null` once the Run is over, or for a Run with no effects.
    fn take(generation: *Generation, handle: u64, run_id: u64) ?EffectsLoan {
        const owner = generation.owner;
        owner.mutex.lockUncancelable(owner.io);
        defer owner.mutex.unlock(owner.io);
        for (generation.sessions.items) |remote| {
            if (remote.handle != handle) continue;
            remote.mutex.lockUncancelable(owner.io);
            defer remote.mutex.unlock(owner.io);
            const held = remote.effects.getPtr(run_id) orelse return null;
            if (held.ending) return null;
            held.loans += 1;
            return .{ .remote = remote, .run_id = run_id, .effects = held.effects };
        }
        return null;
    }

    fn giveBack(self: EffectsLoan) void {
        const remote = self.remote;
        remote.mutex.lockUncancelable(remote.io());
        defer remote.mutex.unlock(remote.io());
        const held = remote.effects.getPtr(self.run_id).?;
        held.loans -= 1;
        if (held.loans == 0) remote.condition.broadcast(remote.io());
    }
};

/// A streamed response, read whole for the Run's receiver.
const StreamCapture = struct {
    allocator: std.mem.Allocator,
    limit: usize,
    received: bool = false,
    content_type: ?[]u8 = null,
    content_length: ?u64 = null,
    bytes: []u8 = &.{},
    failed: bool = false,

    fn receive(context: *anyopaque, content_type: ?[]const u8, content_length: ?u64, reader: *std.Io.Reader) void {
        const self: *StreamCapture = @ptrCast(@alignCast(context));
        self.received = true;
        self.content_length = content_length;
        self.content_type = if (content_type) |value| self.allocator.dupe(u8, value) catch {
            self.failed = true;
            return;
        } else null;
        // One that says it is longer than an answer carries is not read.
        if (content_length != null and content_length.? >= self.limit) {
            self.failed = true;
            return;
        }
        self.bytes = reader.allocRemaining(self.allocator, .limited(self.limit)) catch {
            self.failed = true;
            return;
        };
    }

    fn deinit(self: *StreamCapture) void {
        if (self.content_type) |value| self.allocator.free(value);
        self.allocator.free(self.bytes);
    }
};

fn allocBytes(allocator: std.mem.Allocator, count: usize) std.mem.Allocator.Error![]u8 {
    return allocator.alloc(u8, count);
}

/// One media HTTP request, performed by the transport Product prepared, with
/// what it streamed read whole so the answer can carry it.
fn performMedia(callback: *Callback, handle: u64, request: rpc.Request(rpc.Callback.media_perform)) std.mem.Allocator.Error![]u8 {
    const generation = callback.generation;
    const owner = generation.owner;
    const allocator = owner.allocator;
    const method = rpc.Callback.media_perform;
    const loan = EffectsLoan.take(generation, handle, request.run_id);
    defer if (loan) |value| value.giveBack();
    const transport: contract.http_transport.Transport = (if (loan) |value| switch (request.tool) {
        .image => if (value.effects.image) |image| image.transport else null,
        .vision => if (value.effects.vision) |vision| vision.transport else null,
        .video => if (value.effects.video) |video| video.transport else null,
        .audio => if (value.effects.audio) |audio| audio.transport else null,
    } else null) orelse return encodeAnswer(generation, method, .{ .evidence = .{ .send = .not_sent }, .outcome = .{ .failure = .Unexpected } });
    // What one answer can carry, less room for the rest of it.
    const limit = owner.options.message_limits.response -| 64 * 1024;
    var capture: StreamCapture = .{ .allocator = allocator, .limit = limit };
    defer capture.deinit();
    const buffer = try waitingOut(owner, .bookkeeping, allocBytes, .{ allocator, @min(request.response_capacity, limit) });
    defer allocator.free(buffer);
    var cancellation = contract.http_transport.Cancellation.init(transport);
    callback.watchHttp(&cancellation);
    defer callback.unwatchHttp();
    const wire = request.request;
    const result = transport.performWithEvidence(.{
        .url = wire.url,
        .headers = wire.headers,
        .body = wire.body,
        .method = wire.method,
        .require_identity_encoding = wire.require_identity_encoding,
        .stream = if (wire.streams) .{ .context = &capture, .receive_fn = StreamCapture.receive } else null,
        .connect_timeout_ms = wire.connect_timeout_ms,
        .idle_timeout_ms = wire.idle_timeout_ms,
        .total_timeout_ms = wire.total_timeout_ms,
        .source = wire.source,
    }, &cancellation, buffer);
    const response = result.outcome catch |err| {
        const failure: rpc.HttpFailure = switch (err) {
            inline else => |tag| @field(rpc.HttpFailure, @errorName(tag)),
        };
        return encodeAnswer(generation, method, .{ .evidence = result.evidence, .outcome = .{ .failure = failure } });
    };
    if (capture.failed or capture.bytes.len >= limit and capture.received)
        return encodeAnswer(generation, method, .{ .evidence = result.evidence, .outcome = .{ .failure = .ResponseTooLarge } });
    return encodeAnswer(generation, method, .{ .evidence = result.evidence, .outcome = .{ .response = .{
        .status = response.status,
        .body = response.body,
        .stream = if (capture.received) .{
            .content_type = capture.content_type,
            .content_length = capture.content_length,
            .bytes = capture.bytes,
        } else null,
    } } });
}

/// The ManageScheduledTasks capability the Session named by `handle` last
/// gave a Run. Only Runs someone is there to answer carry the call; Product
/// checks the Run again when its main thread takes the call.
fn scheduledTasksOf(generation: *Generation, handle: u64) ?contract.ScheduledTasksInput {
    const owner = generation.owner;
    owner.mutex.lockUncancelable(owner.io);
    defer owner.mutex.unlock(owner.io);
    for (generation.sessions.items) |remote| {
        if (remote.handle == handle) return remote.scheduled_tasks;
    }
    return null;
}

/// The ManageMemory capability the Session named by `handle` last gave a
/// Run. Only Runs that use memory carry the call; Product checks the Run
/// again when its main thread takes the call.
fn memoryOf(generation: *Generation, handle: u64) ?contract.ManageMemoryInput {
    const owner = generation.owner;
    owner.mutex.lockUncancelable(owner.io);
    defer owner.mutex.unlock(owner.io);
    for (generation.sessions.items) |remote| {
        if (remote.handle == handle) return remote.memory;
    }
    return null;
}

/// The ManageMcp capability the Session named by `handle` gave its Runs.
/// A Session released meanwhile has none, and its Run is told the Host is
/// unavailable, as the capability itself says once it is closed.
fn mcpManageOf(generation: *Generation, handle: u64) ?contract.McpManageInput {
    const owner = generation.owner;
    owner.mutex.lockUncancelable(owner.io);
    defer owner.mutex.unlock(owner.io);
    for (generation.sessions.items) |remote| {
        if (remote.handle == handle) return remote.mcp_manage;
    }
    return null;
}

fn beginExchange(generation: *Generation, id: u64) ?*Connection {
    const io = generation.owner.io;
    generation.calls_mutex.lockUncancelable(io);
    defer generation.calls_mutex.unlock(io);
    const connection = generation.connections.get(id) orelse return null;
    if (connection.closing) return null;
    connection.calls += 1;
    return connection;
}

fn endExchange(generation: *Generation, connection: *Connection) void {
    const io = generation.owner.io;
    generation.calls_mutex.lockUncancelable(io);
    connection.calls -= 1;
    const close = connection.closing and connection.calls == 0;
    if (close) _ = generation.connections.remove(connection.id);
    generation.calls_mutex.unlock(io);
    if (close) generation.closeConnection(connection);
}

// ---------------------------------------------------------------------------
// Calls
// ---------------------------------------------------------------------------

fn Reply(comptime method: rpc.Method) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        bytes: []u8,
        answer: rpc.Answer(method),
        allocator: std.mem.Allocator,

        fn deinit(self: *@This()) void {
            self.arena.deinit();
            std.crypto.secureZero(u8, self.bytes);
            self.allocator.free(self.bytes);
        }
    };
}

/// One call, answered or lost. `null` is lost.
fn call(
    generation: *Generation,
    comptime method: rpc.Method,
    handle: u64,
    request: rpc.Request(method),
) ?Reply(method) {
    if (generation.lost.load(.acquire)) return null;
    const allocator = generation.owner.allocator;
    const bytes = waitingOut(generation.owner, .encode, rpc.encodeRequest, .{ method, allocator, handle, request }) catch {
        generation.lose(.call_failed);
        return null;
    };
    defer {
        std.crypto.secureZero(u8, bytes);
        allocator.free(bytes);
    }
    const correlation = generation.pending.openWaiting() catch {
        generation.lose(.call_failed);
        return null;
    };
    const submitted = generation.host.outbound.submitWaiting(.request, correlation, bytes) catch {
        generation.pending.discardUnsent(correlation);
        generation.lose(.call_failed);
        return null;
    };
    if (submitted != .queued) {
        generation.pending.discardUnsent(correlation);
        if (submitted == .closed) generation.loseUnwritable() else generation.lose(.call_failed);
        return null;
    }
    switch (generation.pending.claim(correlation)) {
        .link_closed => return null,
        .response => |response| {
            var reply: Reply(method) = .{
                .arena = .init(allocator),
                .bytes = response,
                .answer = undefined,
                .allocator = allocator,
            };
            reply.answer = waitingOut(generation.owner, .decode, rpc.decodeResponse, .{ method, reply.arena.allocator(), response }) catch |err| {
                reply.deinit();
                generation.lose(Loss.decoding(err));
                return null;
            };
            return reply;
        },
    }
}

/// The far side's error, in the caller's own set. A number outside it is a
/// peer that is not this build, which the gone answer covers.
fn narrow(comptime Set: type, err: error_code.LinkError) Set {
    inline for (@typeInfo(Set).error_set.?) |member| {
        if (err == @field(anyerror, member.name)) return @field(Set, member.name);
    }
    return error.DependencyUnreachable;
}

// ---------------------------------------------------------------------------
// Sessions
// ---------------------------------------------------------------------------

const RemoteSession = struct {
    generation: *Generation,
    handle: u64,
    route_id: u64,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    /// Product's Access references and Run control leases together: in
    /// process a close waits for both before it returns.
    refs: u32 = 0,
    closing: bool = false,
    workspace_root: ?[]u8 = null,
    /// The ManageMcp capability its Runs were last given, which a Run's call
    /// reaches by calling back. Under `owner.mutex`.
    mcp_manage: ?contract.McpManageInput = null,
    scheduled_tasks: ?contract.ScheduledTasksInput = null,
    memory: ?contract.ManageMemoryInput = null,
    /// The skill catalog it is bound with, held for as long as it is: in
    /// process the Session holds its lease the same way.
    skill_lease: ?*RemoteLease = null,
    /// Each prepared Run's file delivery and media effects, which its
    /// callbacks borrow, until the Run is over. Under `mutex`.
    effects: std.AutoHashMapUnmanaged(u64, HeldEffects) = .empty,

    fn io(self: *RemoteSession) std.Io {
        return self.generation.owner.io;
    }

    fn retain(self: *RemoteSession) bool {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        if (self.closing) return false;
        self.refs += 1;
        return true;
    }

    fn release(self: *RemoteSession) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        self.condition.broadcast(self.io());
    }

    fn sessionPort(self: *RemoteSession) port.SessionPort {
        return .{ .context = self, .vtable = &session_vtable };
    }

    fn runControl(self: *RemoteSession, run_id: u64, generation: u64) port.RunControl {
        return .{ .context = self, .vtable = &control_vtable, .run_id = run_id, .generation = generation };
    }

    fn lost(self: *RemoteSession) bool {
        return self.generation.lost.load(.acquire);
    }

    fn destroy(self: *RemoteSession, allocator: std.mem.Allocator) void {
        if (self.workspace_root) |value| allocator.free(value);
        if (self.skill_lease) |lease| lease.release();
        self.effects.deinit(allocator);
        allocator.destroy(self);
    }

    /// The Run is over, or will never start; Product releases its effects
    /// as soon as this returns, so it returns once no callback still uses
    /// them. The wait is bounded: a process that is gone had its callbacks
    /// withdrawn, which requests each effect's cancellation, and a live one
    /// withdraws its own before its Run ends.
    fn dropEffects(self: *RemoteSession, run_id: u64) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        while (self.effects.getPtr(run_id)) |held| {
            held.ending = true;
            if (held.loans == 0) break;
            self.condition.waitUncancelable(self.io(), &self.mutex);
        }
        _ = self.effects.remove(run_id);
    }

    /// Now bound with `lease`, or with none; the reference moves in.
    fn rebindSkills(self: *RemoteSession, lease: ?*RemoteLease) void {
        self.mutex.lockUncancelable(self.io());
        const previous = self.skill_lease;
        self.skill_lease = lease;
        self.mutex.unlock(self.io());
        if (previous) |value| value.release();
    }
};

fn remoteOf(context: ?*anyopaque) *RemoteSession {
    return @ptrCast(@alignCast(context.?));
}

fn ownerOf(context: ?*anyopaque) *Owner {
    return @ptrCast(@alignCast(context.?));
}

fn adopt(generation: *Generation, route_id: u64, handle: u64) ?*RemoteSession {
    const owner = generation.owner;
    const remote = owner.allocator.create(RemoteSession) catch return null;
    remote.* = .{ .generation = generation, .handle = handle, .route_id = route_id };
    owner.mutex.lockUncancelable(owner.io);
    defer owner.mutex.unlock(owner.io);
    generation.sessions.append(owner.allocator, remote) catch {
        owner.allocator.destroy(remote);
        return null;
    };
    return remote;
}

/// A Session this half cannot name is closed and released on the far side,
/// best effort; if the link is gone, so is the Session.
fn discardUnnamed(generation: *Generation, handle: u64) void {
    if (call(generation, .close, handle, .{ .interruption = .session_close })) |reply| {
        var value = reply;
        value.deinit();
    }
    if (call(generation, .release_closed_session, handle, .{})) |reply| {
        var value = reply;
        value.deinit();
    }
}

fn forget(remote: *RemoteSession) void {
    const generation = remote.generation;
    const owner = generation.owner;
    owner.mutex.lockUncancelable(owner.io);
    for (generation.sessions.items, 0..) |item, index| if (item == remote) {
        _ = generation.sessions.swapRemove(index);
        break;
    };
    owner.mutex.unlock(owner.io);
    remote.destroy(owner.allocator);
    _ = owner.options.wake.notify();
}

// ---------------------------------------------------------------------------
// RuntimePort
// ---------------------------------------------------------------------------

fn runtimeCreateSessionRoute(context: ?*anyopaque, options: surface.SessionOpenOptions) Allocating!port.SessionRoute {
    const owner = ownerOf(context);
    var scratch = std.heap.ArenaAllocator.init(owner.allocator);
    defer scratch.deinit();
    const generation = owner.ensure() orelse return error.DependencyUnreachable;
    defer generation.release();
    const skill_lease: ?*RemoteLease = if (options.skill_catalog) |lease| leaseOf(lease) else null;
    const skill_name: ?u64 = if (skill_lease) |lease| try lease.bind(generation) else null;
    const wire_options = try rpc.openOptionsToWire(options, skill_name, scratch.allocator());
    var reply = call(generation, .create_session, 0, wire_options) orelse return error.DependencyUnreachable;
    defer reply.deinit();
    const route = switch (reply.answer) {
        .err => |err| return narrow(Allocating, err),
        .ok => |value| value,
    };
    const remote = adopt(generation, route.route_id, route.handle) orelse {
        discardUnnamed(generation, route.handle);
        return error.OutOfMemory;
    };
    if (skill_lease) |lease| remote.rebindSkills(lease.retain());
    return .{ .id = route.route_id, .session = remote.sessionPort() };
}

/// Reads the caller's checkpoint through its own source, on its own thread,
/// up to one byte past the limit: a restore sees what was there, and one
/// past the limit is enough for it to refuse.
fn readSource(
    allocator: std.mem.Allocator,
    source: checkpoint_restore.Source,
    hard_bytes: u64,
    out: *std.ArrayList(u8),
) std.mem.Allocator.Error!checkpoint_restore.SourceReadResult {
    const ceiling: usize = @intCast(@min(hard_bytes + 1, std.math.maxInt(usize)));
    while (out.items.len < ceiling) {
        try out.ensureUnusedCapacity(allocator, @min(64 * 1024, ceiling - out.items.len));
        const room = out.unusedCapacitySlice();
        const target = room[0..@min(room.len, ceiling - out.items.len)];
        const result = source.read_fn(source.context, target);
        switch (result) {
            .bytes => |count| {
                if (count == 0 or count > target.len) return result;
                out.items.len += count;
            },
            else => return result,
        }
    }
    return .eof;
}

fn runtimeRestoreSessionRoute(context: ?*anyopaque, options: surface.SessionRestoreOptions) Allocating!port.SessionRestoreRoute {
    const owner = ownerOf(context);
    var scratch = std.heap.ArenaAllocator.init(owner.allocator);
    defer scratch.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    defer {
        std.crypto.secureZero(u8, bytes.items);
        bytes.deinit(owner.allocator);
    }
    const end = try readSource(owner.allocator, options.source, options.checkpoint_limits.hard_bytes, &bytes);
    const generation = owner.ensure() orelse return error.DependencyUnreachable;
    defer generation.release();
    const skill_lease: ?*RemoteLease = if (options.session.skill_catalog) |lease| leaseOf(lease) else null;
    const skill_name: ?u64 = if (skill_lease) |lease| try lease.bind(generation) else null;
    const wire_session = try rpc.openOptionsToWire(options.session, skill_name, scratch.allocator());
    var reply = call(generation, .restore_session, 0, .{
        .session = wire_session,
        .checkpoint_limits = options.checkpoint_limits,
        .expectation = .from(options.expectation),
        .source = .{ .bytes = bytes.items, .end = end },
    }) orelse return error.DependencyUnreachable;
    defer reply.deinit();
    const route = switch (reply.answer) {
        .err => |err| return narrow(Allocating, err),
        .ok => |value| value,
    };
    const remote = adopt(generation, route.route_id, route.handle) orelse {
        discardUnnamed(generation, route.handle);
        return error.OutOfMemory;
    };
    if (skill_lease) |lease| remote.rebindSkills(lease.retain());
    return .{ .id = route.route_id, .session = remote.sessionPort(), .report = route.report };
}

fn runtimeReleaseClosedSession(_: ?*anyopaque, session: port.SessionPort) Error!void {
    const remote = remoteOf(session.context);
    if (!remote.lost()) if (call(remote.generation, .release_closed_session, remote.handle, .{})) |reply| {
        var value = reply;
        defer value.deinit();
        switch (value.answer) {
            .err => |err| return narrow(Error, err),
            .ok => {},
        }
    };
    // Released, or its process is gone and the Session with it.
    forget(remote);
}

/// Whether this thread has taken events. Per thread rather than by thread
/// id, because Windows hands a new thread the id of one that has exited.
threadlocal var consumes_events: bool = false;

/// Whether the calling thread takes events. A terminal method called there
/// would wait for room only this thread can make.
fn onConsumerThread() bool {
    return consumes_events;
}

/// Debug builds only: a shipped build is ReleaseSafe, where an assertion is
/// a crash, and a crash is worse than the wait it would have caught.
fn assertNotOnConsumerThread() void {
    if (builtin.mode == .Debug) std.debug.assert(!onConsumerThread());
}

fn runtimeTakeEvent(context: ?*anyopaque) ?contract.OwnedCoreEvent {
    const owner = ownerOf(context);
    consumes_events = true;
    owner.mutex.lockUncancelable(owner.io);
    defer owner.mutex.unlock(owner.io);
    // Taken and granted under one lock, so a process started meanwhile is
    // granted from a count that already includes this one.
    const event = owner.pump.takeFair();
    if (owner.current) |generation| {
        if (event) |value| {
            generation.granted.count += 1;
            generation.granted.bytes += value.encoded_bytes;
        }
        owner.sendCreditLocked(generation, event == null);
    }
    return event;
}

fn runtimeHasPendingEvents(context: ?*anyopaque) bool {
    return ownerOf(context).pump.stats().count != 0;
}

fn runtimePendingEventCount(context: ?*anyopaque, session_id: u64, through: ?u64) usize {
    return ownerOf(context).pump.pendingForSessionThrough(session_id, through);
}

fn runtimeNotifyEventConsumer(context: ?*anyopaque) control.EventReadyNotification {
    return ownerOf(context).options.wake.notify();
}

fn runtimeRequestRunTermination(context: ?*anyopaque, session_id: u64, run_id: u64, signal: control.TerminationSignal) Error!void {
    const owner = ownerOf(context);
    const generation = owner.live() orelse return error.DependencyUnreachable;
    defer generation.release();
    if (session_id < generation.floor or session_id >= generation.floor + generation_span)
        return error.DependencyUnreachable;
    var reply = call(generation, .request_run_termination, 0, .{
        .session_id = session_id,
        .run_id = run_id,
        .signal = signal,
    }) orelse return error.DependencyUnreachable;
    defer reply.deinit();
    switch (reply.answer) {
        .err => |err| return narrow(Error, err),
        .ok => {},
    }
}

fn runtimeRestoreAdmission(context: ?*anyopaque, releasing_route_id: ?u64) port.RuntimePort.RestoreAdmission {
    const owner = ownerOf(context);
    // With no process running, the answer is the one a new process would
    // give: it holds nothing yet.
    const generation = owner.live() orelse return .available;
    defer generation.release();
    const releasing: ?u64 = if (releasing_route_id) |id|
        (if (id >= generation.floor and id < generation.floor + generation_span) id else null)
    else
        null;
    var reply = call(generation, .restore_admission, 0, .{ .releasing_route_id = releasing }) orelse
        return .available;
    defer reply.deinit();
    return switch (reply.answer) {
        .ok => |value| value,
        .err => .unavailable,
    };
}

/// No process is started to ask: one that is gone holds no Session, and
/// nobody can be waiting for it.
fn runtimePollHandoffs(context: ?*anyopaque, route_ids: []const u64, allocator: std.mem.Allocator) Allocating![]contract.handoff.Polled {
    const generation = ownerOf(context).live() orelse return error.DependencyUnreachable;
    defer generation.release();
    var reply = call(generation, .shared_poll_handoff, 0, .{ .route_ids = route_ids }) orelse return error.DependencyUnreachable;
    defer reply.deinit();
    return switch (reply.answer) {
        .err => |err| narrow(Allocating, err),
        .ok => |polled| allocator.dupe(contract.handoff.Polled, polled),
    };
}

// ---------------------------------------------------------------------------
// MCP
// ---------------------------------------------------------------------------
//
// Every MCP object that crosses is plain data and crosses as a copy: an
// activation, a selection and a restore selection are each rebuilt in the
// receiver's allocator, and the Runtime that later sees one checks its owner
// and generation exactly as it checks a value of its own.

fn runtimeActivateMcp(context: ?*anyopaque) Allocating!surface.McpActivationOutcome {
    const owner = ownerOf(context);
    // The process holds exactly the membership applied here, and a Runtime
    // with no servers activates nothing; no process is started to say so.
    owner.mcp_mutex.lockUncancelable(owner.io);
    const empty = owner.mcp_applied.memberList().len == 0;
    owner.mcp_mutex.unlock(owner.io);
    if (empty) return .empty;
    const generation = owner.ensure() orelse return error.DependencyUnreachable;
    defer generation.release();
    var reply = call(generation, .activate_mcp, 0, .{}) orelse return error.DependencyUnreachable;
    defer reply.deinit();
    return switch (reply.answer) {
        .err => |err| narrow(Allocating, err),
        .ok => |value| try rpc.activationOutcomeFromWire(value, owner.allocator, owner.io),
    };
}

fn runtimeCreateMcpAdmissionSelection(
    context: ?*anyopaque,
    activation: *const contract.McpActivation,
    allowlists: []const contract.McpServerAllowlist,
) Allocating!?*contract.McpSelection {
    const owner = ownerOf(context);
    var scratch = std.heap.ArenaAllocator.init(owner.allocator);
    defer scratch.deinit();
    const wire_activation = try mcp_catalog.activationToWire(activation, scratch.allocator());
    const generation = owner.ensure() orelse return error.DependencyUnreachable;
    defer generation.release();
    var reply = call(generation, .create_mcp_admission_selection, 0, .{
        .activation = wire_activation,
        .allowlists = allowlists,
    }) orelse return error.DependencyUnreachable;
    defer reply.deinit();
    return switch (reply.answer) {
        .err => |err| narrow(Allocating, err),
        .ok => |value| if (value) |selection| try mcp_catalog.selectionFromWire(owner.allocator, selection) else null,
    };
}

/// Composed here, from this half's copy of the applied membership, by the
/// Runtime's own composition, so a membership the process would refuse for
/// its shape is refused here first.
fn runtimePrepareMcpMembership(
    context: ?*anyopaque,
    generation: u64,
    additions: ?*const mcp_runtime.Input,
    server_ids: []const []const u8,
) Allocating!mcp_runtime.Input {
    const owner = ownerOf(context);
    owner.mcp_mutex.lockUncancelable(owner.io);
    defer owner.mcp_mutex.unlock(owner.io);
    return mcp_runtime.Input.compose(owner.allocator, generation, &owner.mcp_applied, additions, server_ids) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidConfig => error.McpConfigurationApplyFailed,
    };
}

/// Sends `members` to the process as its membership. A lost answer is a
/// failure: the process that might have applied it is gone, and the next one
/// is given the membership applied before.
fn applyMembership(
    generation: *Generation,
    registry_generation: u64,
    members: []const *mcp_runtime.Member,
) Allocating!surface.McpConfigurationApplyOutcome {
    const allocator = generation.owner.allocator;
    const wire_members = try allocator.alloc(rpc.McpMember, members.len);
    defer allocator.free(wire_members);
    {
        // Named under the MCP lock, so one member is never named twice in a
        // process.
        const owner = generation.owner;
        owner.mcp_mutex.lockUncancelable(owner.io);
        defer owner.mcp_mutex.unlock(owner.io);
        for (members, wire_members) |member, *target| target.* = .{
            .transport = try generation.nameMember(member),
            .descriptor = member.describe(),
        };
    }
    var reply = call(generation, .apply_mcp_configuration, 0, .{
        .generation = registry_generation,
        .members = wire_members,
    }) orelse return error.McpConfigurationApplyFailed;
    defer reply.deinit();
    return switch (reply.answer) {
        .err => |err| narrow(Allocating, err),
        .ok => |value| value,
    };
}

fn runtimeApplyMcpConfiguration(context: ?*anyopaque, input: *mcp_runtime.Input) Allocating!surface.McpConfigurationApplyOutcome {
    const owner = ownerOf(context);
    var candidate = input.take() catch return error.McpConfigurationApplyFailed;
    var candidate_owned = true;
    defer if (candidate_owned) candidate.deinit();
    const generation = owner.ensure() orelse return error.DependencyUnreachable;
    defer generation.release();
    // The candidate is this call's alone, so the process is asked without
    // the lock; only the swap takes it.
    const outcome = try applyMembership(generation, input.generation, candidate.memberList());
    if (outcome == .applied) {
        owner.mcp_mutex.lockUncancelable(owner.io);
        var previous = owner.mcp_applied;
        owner.mcp_applied = candidate;
        candidate_owned = false;
        owner.mcp_generation = input.generation;
        owner.mcp_mutex.unlock(owner.io);
        previous.deinit();
    }
    return outcome;
}

fn runtimeProbeMcp(context: ?*anyopaque, input: *mcp_runtime.Input) Allocating!surface.McpActivationOutcome {
    const owner = ownerOf(context);
    var servers = input.take() catch return error.McpConfigurationApplyFailed;
    defer servers.deinit();
    const generation = owner.ensure() orelse return error.DependencyUnreachable;
    defer generation.release();
    const wire_members = try owner.allocator.alloc(rpc.McpMember, servers.memberList().len);
    defer owner.allocator.free(wire_members);
    {
        owner.mcp_mutex.lockUncancelable(owner.io);
        defer owner.mcp_mutex.unlock(owner.io);
        // A probe's members are its own, so they are named afresh.
        for (servers.memberList(), wire_members) |member, *target| target.* = .{
            .transport = try generation.nameMember(member),
            .descriptor = member.describe(),
        };
    }
    var reply = call(generation, .probe_mcp, 0, .{
        .generation = input.generation,
        .members = wire_members,
    }) orelse return error.DependencyUnreachable;
    defer reply.deinit();
    return switch (reply.answer) {
        .err => |err| narrow(Allocating, err),
        .ok => |value| try rpc.activationOutcomeFromWire(value, owner.allocator, owner.io),
    };
}

// ---------------------------------------------------------------------------
// Shared Sessions
// ---------------------------------------------------------------------------

/// One call about a saved Session no handle here names. The answer is
/// `arena`'s: it is read a second time from bytes kept there, because what a
/// reply decodes to borrows from the reply.
fn sharedCall(
    context: ?*anyopaque,
    comptime method: rpc.Method,
    arena: std.mem.Allocator,
    request: rpc.Request(method),
) Allocating!rpc.Response(method) {
    const generation = ownerOf(context).ensure() orelse return error.DependencyUnreachable;
    defer generation.release();
    var reply = call(generation, method, 0, request) orelse return error.DependencyUnreachable;
    defer reply.deinit();
    if (reply.answer == .err) return narrow(Allocating, reply.answer.err);
    const kept = try arena.dupe(u8, reply.bytes);
    const answer = rpc.decodeResponse(method, arena, kept) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.DependencyUnreachable;
    return answer.ok;
}

fn runtimeLookAtShared(context: ?*anyopaque, arena: std.mem.Allocator, request: contract.shared_access.LookRequest) Allocating!contract.shared_access.LookAnswer {
    return sharedCall(context, .shared_occupancy, arena, request);
}

fn runtimeReadShared(context: ?*anyopaque, arena: std.mem.Allocator, request: contract.shared_access.ReadRequest) Allocating!contract.shared_access.ReadAnswer {
    return sharedCall(context, .shared_read_messages, arena, request);
}

fn runtimeRequestSharedHandoff(context: ?*anyopaque, arena: std.mem.Allocator, request: contract.shared_access.HandoffRequest) Allocating!contract.shared_access.HandoffAnswer {
    return sharedCall(context, .shared_request_handoff, arena, request);
}

// ---------------------------------------------------------------------------
// Skills
// ---------------------------------------------------------------------------
//
// A skill catalog lease is a Core handle, so it stays in the execution
// process and this half holds a stand-in that names it. The stand-in keeps
// the query that acquired it and the catalog revision Product was shown, and
// keeps the query's source lifetime pinned for as long as anything here
// refers to it. That is as long as anything there does: Product's
// acquisition, the Sessions bound with it and the restore captures made from
// them each hold a reference here and release it when theirs there is
// released. So the source lifetime never has to cross.
//
// A process that is gone took its leases with it. A stand-in used again is
// acquired anew, by the same query, in the process there is now, and is that
// catalog only if its revision is the one Product was shown; otherwise it is
// refused as a lease of another Runtime is.
//
// Restore inputs are a lease and a list of grants, so they live here whole.

const RemoteLease = struct {
    owner: *Owner,
    arena: std.heap.ArenaAllocator,
    query: rpc.SkillQuery,
    revision: []const u8 = "",
    source_lifetime: ?contract.CatalogSourceLifetime,
    mutex: std.Io.Mutex = .init,
    references: u32 = 1,
    /// The process it is acquired in, by number, and its name there.
    bound: u32 = 0,
    name: u64 = 0,

    fn retain(self: *RemoteLease) *RemoteLease {
        const io = self.owner.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        std.debug.assert(self.references != 0);
        self.references += 1;
        return self;
    }

    /// The last reference lets go of the lease where it lives, if that
    /// process is still there, and of the source lifetime.
    fn release(self: *RemoteLease) void {
        const io = self.owner.io;
        self.mutex.lockUncancelable(io);
        self.references -= 1;
        const last = self.references == 0;
        self.mutex.unlock(io);
        if (!last) return;
        if (self.bound != 0) releaseNamed(self.owner, self.bound, self.name);
        if (self.source_lifetime) |lifetime| lifetime.release();
        const allocator = self.owner.allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }

    /// Its name in `generation`'s process, acquiring it there first if it
    /// was acquired in a process that is gone.
    fn bind(self: *RemoteLease, generation: *Generation) Allocating!u64 {
        const io = self.owner.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.bound == generation.number) return self.name;
        var reply = call(generation, .query_skill_catalog, 0, self.query) orelse return error.DependencyUnreachable;
        defer reply.deinit();
        const acquired = switch (reply.answer) {
            .err => |err| return narrow(Allocating, err),
            .ok => |value| value,
        };
        if (!std.mem.eql(u8, acquired.revision, self.revision)) {
            releaseNamed(self.owner, generation.number, acquired.lease);
            return error.CatalogBindingMismatch;
        }
        self.bound = generation.number;
        self.name = acquired.lease;
        return self.name;
    }
};

fn leaseOf(lease: *const contract.CatalogLease) *RemoteLease {
    return @ptrCast(@alignCast(@constCast(lease)));
}

/// Lets go of the lease named `name` in process `number`, if that is the
/// process there is now. One that is gone took the lease with it.
fn releaseNamed(owner: *Owner, number: u32, name: u64) void {
    const generation = owner.live() orelse return;
    defer generation.release();
    if (generation.number != number) return;
    if (call(generation, .release_skill_catalog, name, .{})) |reply| {
        var value = reply;
        defer value.deinit();
        if (value.answer == .err)
            if (owner.options.log_sink) |sink| sink.record(.warn, .@"execution.catalog_release_failed", .{ .process_number = number, .origin = .internal, .reason = value.answer.err });
    }
}

/// The query, without its source lifetime, in `arena`.
fn copySkillQuery(arena: std.mem.Allocator, query: contract.CatalogQuery) std.mem.Allocator.Error!rpc.SkillQuery {
    const sources = try arena.alloc(contract.CatalogSource, query.additional_sources.len);
    for (query.additional_sources, sources) |source, *target| target.* = .{
        .canonical_root = try arena.dupe(u8, source.canonical_root),
        .scope = source.scope,
        .source_instance_id = try arena.dupe(u8, source.source_instance_id),
        .priority = source.priority,
    };
    return .{
        .canonical_user_home = try arena.dupe(u8, query.canonical_user_home),
        .target = switch (query.target) {
            .management => .management,
            .workspace => |workspace| .{ .workspace = .{
                .canonical_root = try arena.dupe(u8, workspace.canonical_root),
                .epoch = try arena.dupe(u8, workspace.epoch),
            } },
        },
        .additional_sources = sources,
        .default_source_priority = query.default_source_priority,
    };
}

fn runtimeQuerySkillCatalog(context: ?*anyopaque, query: contract.CatalogQuery) Allocating!contract.CatalogAcquisition {
    const owner = ownerOf(context);
    if (query.source_lifetime) |lifetime| try lifetime.retain();
    const lease = owner.allocator.create(RemoteLease) catch |err| {
        if (query.source_lifetime) |lifetime| lifetime.release();
        return err;
    };
    lease.* = .{
        .owner = owner,
        .arena = .init(owner.allocator),
        .query = undefined,
        .source_lifetime = query.source_lifetime,
    };
    // From here the stand-in owns the pin, and its release lets go of it.
    errdefer lease.release();
    lease.query = try copySkillQuery(lease.arena.allocator(), query);
    const generation = owner.ensure() orelse return error.DependencyUnreachable;
    defer generation.release();
    var reply = call(generation, .query_skill_catalog, 0, lease.query) orelse return error.DependencyUnreachable;
    defer reply.deinit();
    const acquired = switch (reply.answer) {
        .err => |err| return narrow(Allocating, err),
        .ok => |value| value,
    };
    lease.bound = generation.number;
    lease.name = acquired.lease;
    lease.revision = try lease.arena.allocator().dupe(u8, acquired.revision);
    const projection = try contract.CatalogProjection.own(
        owner.allocator,
        acquired.revision,
        acquired.health,
        acquired.skills,
        acquired.issues,
    );
    return .{ .lease = @ptrCast(lease), .projection = projection };
}

/// Never refused: a lease of a process that is gone went with it.
fn runtimeReleaseSkillCatalog(_: ?*anyopaque, lease: *contract.CatalogLease) Error!void {
    leaseOf(lease).release();
}

const RemoteSkillInputs = struct {
    lease: *RemoteLease,
    arena: std.heap.ArenaAllocator,
    grants: []const []const u8,

    /// Takes the reference to `lease` in.
    fn create(owner: *Owner, lease: *RemoteLease, grants: []const []const u8) Allocating!*port.SkillRestoreInputs {
        errdefer lease.release();
        const self = try owner.allocator.create(RemoteSkillInputs);
        errdefer owner.allocator.destroy(self);
        self.* = .{ .lease = lease, .arena = .init(owner.allocator), .grants = &.{} };
        errdefer self.arena.deinit();
        const copied = try self.arena.allocator().alloc([]const u8, grants.len);
        for (grants, copied) |grant, *target| target.* = try self.arena.allocator().dupe(u8, grant);
        self.grants = copied;
        return @ptrCast(self);
    }

    fn of(inputs: *const port.SkillRestoreInputs) *RemoteSkillInputs {
        return @ptrCast(@alignCast(@constCast(inputs)));
    }

    fn destroy(self: *RemoteSkillInputs) void {
        const lease = self.lease;
        const allocator = lease.owner.allocator;
        self.arena.deinit();
        allocator.destroy(self);
        lease.release();
    }
};

/// A current Host policy may revoke original grants, never add one.
fn runtimeNarrowSkillRestoreInputs(context: ?*anyopaque, inputs: *port.SkillRestoreInputs, ceiling: surface.SkillPolicyInput) Allocating!*port.SkillRestoreInputs {
    const owner = ownerOf(context);
    const original = RemoteSkillInputs.of(inputs);
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(owner.allocator);
    for (original.grants) |grant| {
        for (ceiling.granted_skill_ids) |allowed| if (std.mem.eql(u8, grant, allowed)) {
            try kept.append(owner.allocator, grant);
            break;
        };
    }
    return RemoteSkillInputs.create(owner, original.lease.retain(), kept.items);
}

fn runtimeCloneSkillRestoreInputs(context: ?*anyopaque, inputs: *port.SkillRestoreInputs) Allocating!*port.SkillRestoreInputs {
    const original = RemoteSkillInputs.of(inputs);
    return RemoteSkillInputs.create(ownerOf(context), original.lease.retain(), original.grants);
}

/// Always made: the inputs are here.
fn runtimeBorrowSkillRestoreInputs(_: ?*anyopaque, inputs: *const port.SkillRestoreInputs) ?port.SkillRestoreBorrow {
    const value = RemoteSkillInputs.of(inputs);
    return .{ .catalog = @ptrCast(value.lease), .policy = .{ .granted_skill_ids = value.grants } };
}

fn runtimeReleaseSkillRestoreInputs(_: ?*anyopaque, inputs: *port.SkillRestoreInputs) Error!void {
    RemoteSkillInputs.of(inputs).destroy();
}

fn runtimeReleaseRestoreInputs(context: ?*anyopaque, inputs: *port.SessionRestoreInputs) Error!void {
    if (inputs.skill) |skill| try runtimeReleaseSkillRestoreInputs(context, skill);
    inputs.* = undefined;
}

/// A process that is gone may have died after the change: only a new question
/// says.
fn runtimeChangeSaved(context: ?*anyopaque, target: contract.saved_change.Target, change: contract.saved_change.Change) contract.saved_change.Outcome {
    const unreached: contract.saved_change.Outcome = @unionInit(contract.saved_change.Outcome, @tagName(contract.saved_change.Outcome.link_unreachable), {});
    const generation = ownerOf(context).ensure() orelse return unreached;
    defer generation.release();
    return switch (change) {
        .rename => |rename| answered: {
            var reply = call(generation, .shared_rename, 0, .{ .target = target, .rename = rename }) orelse break :answered unreached;
            defer reply.deinit();
            break :answered if (reply.answer == .ok) reply.answer.ok else unreached;
        },
        .set_archived => |archived| answered: {
            var reply = call(generation, .shared_set_archived, 0, .{ .target = target, .archived = archived }) orelse break :answered unreached;
            defer reply.deinit();
            break :answered if (reply.answer == .ok) reply.answer.ok else unreached;
        },
        .delete => |expected| answered: {
            var reply = call(generation, .shared_delete, 0, .{ .target = target, .expected = expected }) orelse break :answered unreached;
            defer reply.deinit();
            break :answered if (reply.answer == .ok) reply.answer.ok else unreached;
        },
    };
}

const runtime_vtable: port.RuntimePort.VTable = .{
    .create_session_route = runtimeCreateSessionRoute,
    .restore_session_route = runtimeRestoreSessionRoute,
    .release_closed_session = runtimeReleaseClosedSession,
    .take_event = runtimeTakeEvent,
    .has_pending_events = runtimeHasPendingEvents,
    .pending_event_count = runtimePendingEventCount,
    .notify_event_consumer = runtimeNotifyEventConsumer,
    .request_run_termination = runtimeRequestRunTermination,
    .restore_admission = runtimeRestoreAdmission,
    .poll_handoffs = runtimePollHandoffs,
    .activate_mcp = runtimeActivateMcp,
    .create_mcp_admission_selection = runtimeCreateMcpAdmissionSelection,
    .prepare_mcp_membership = runtimePrepareMcpMembership,
    .apply_mcp_configuration = runtimeApplyMcpConfiguration,
    .probe_mcp = runtimeProbeMcp,
    .look_at_shared = runtimeLookAtShared,
    .read_shared = runtimeReadShared,
    .request_shared_handoff = runtimeRequestSharedHandoff,
    .query_skill_catalog = runtimeQuerySkillCatalog,
    .release_skill_catalog = runtimeReleaseSkillCatalog,
    .narrow_skill_restore_inputs = runtimeNarrowSkillRestoreInputs,
    .clone_skill_restore_inputs = runtimeCloneSkillRestoreInputs,
    .borrow_skill_restore_inputs = runtimeBorrowSkillRestoreInputs,
    .release_skill_restore_inputs = runtimeReleaseSkillRestoreInputs,
    .release_restore_inputs = runtimeReleaseRestoreInputs,
    .change_saved = runtimeChangeSaved,
};

// ---------------------------------------------------------------------------
// SessionPort
// ---------------------------------------------------------------------------

/// The common shape of a Session call whose result is `Set!T` and needs no
/// conversion: the answer, the far side's error, or the gone answer.
fn sessionCall(
    remote: *RemoteSession,
    comptime method: rpc.Method,
    comptime Set: type,
    request: rpc.Request(method),
) Set!rpc.Response(method) {
    var reply = call(remote.generation, method, remote.handle, request) orelse return error.DependencyUnreachable;
    defer reply.deinit();
    return switch (reply.answer) {
        .err => |err| narrow(Set, err),
        .ok => |value| value,
    };
}

fn sessionRetainReference(context: ?*anyopaque) bool {
    return remoteOf(context).retain();
}

fn sessionReleaseReference(context: ?*anyopaque) void {
    remoteOf(context).release();
}

fn sessionStopEventDelivery(context: ?*anyopaque) void {
    const remote = remoteOf(context);
    if (call(remote.generation, .stop_event_delivery, remote.handle, .{})) |reply| {
        var value = reply;
        value.deinit();
    }
}

fn sessionCloseOutcome(context: ?*anyopaque, interruption: control.ExternalInterruption) surface.CloseOutcome {
    const remote = remoteOf(context);
    {
        remote.mutex.lockUncancelable(remote.io());
        defer remote.mutex.unlock(remote.io());
        remote.closing = true;
    }
    // The close goes first, because it is what ends a Run that may still be
    // holding a reference; then, as in process, this returns only once every
    // reference has been given back.
    var outcome: surface.CloseOutcome = .closed;
    if (call(remote.generation, .close, remote.handle, .{ .interruption = interruption })) |reply| {
        var value = reply;
        defer value.deinit();
        outcome = value.answer.ok.into() orelse .closed;
    }
    remote.mutex.lockUncancelable(remote.io());
    defer remote.mutex.unlock(remote.io());
    while (remote.refs != 0) remote.condition.waitUncancelable(remote.io(), &remote.mutex);
    // A process that went while this waited took the Session with it.
    if (remote.lost()) return .closed;
    return outcome;
}

fn sessionRefreshSkillCatalog(context: ?*anyopaque, lease: *contract.CatalogLease, policy: surface.SkillPolicyInput) Allocating!void {
    const remote = remoteOf(context);
    const stand_in = leaseOf(lease);
    const name = try stand_in.bind(remote.generation);
    try sessionCall(remote, .refresh_skill_catalog, Allocating, .{ .lease = name, .policy = policy });
    remote.rebindSkills(stand_in.retain());
}

fn sessionAnswerHandoff(context: ?*anyopaque, answer: contract.handoff.Answer) Error!contract.handoff.Result {
    return sessionCall(remoteOf(context), .shared_answer_handoff, Error, .{ .answer = answer });
}

fn sessionSetModel(context: ?*anyopaque, model: []const u8) Error!void {
    return sessionCall(remoteOf(context), .set_model, Error, .{ .model = model });
}

fn sessionSetReasoningEffort(context: ?*anyopaque, effort: ?surface.ReasoningEffort) Error!void {
    return sessionCall(remoteOf(context), .set_reasoning_effort, Error, .{ .effort = effort });
}

fn sessionClearSkillPolicy(context: ?*anyopaque) Allocating!void {
    const remote = remoteOf(context);
    try sessionCall(remote, .clear_skill_policy, Allocating, .{});
    remote.rebindSkills(null);
}

/// A lease that cannot be bound, or a Session that cannot be asked, does
/// not match: the caller then refreshes, which says why.
fn sessionSkillPolicyMatches(context: ?*anyopaque, lease: *contract.CatalogLease, policy: surface.SkillPolicyInput) bool {
    const remote = remoteOf(context);
    const name = leaseOf(lease).bind(remote.generation) catch return false;
    return sessionCall(remote, .skill_policy_matches, Error, .{ .lease = name, .policy = policy }) catch false;
}

fn sessionUpdateMcpSelection(context: ?*anyopaque, selection: ?*const mcp_catalog.Selection) Allocating!void {
    const remote = remoteOf(context);
    var scratch = std.heap.ArenaAllocator.init(remote.generation.owner.allocator);
    defer scratch.deinit();
    const wire_selection = if (selection) |value|
        try mcp_catalog.selectionToWire(value, scratch.allocator())
    else
        null;
    return sessionCall(remote, .update_mcp_selection, Allocating, .{ .selection = wire_selection });
}

fn sessionCaptureRestoreInputs(context: ?*anyopaque) Allocating!port.SessionRestoreInputs {
    const remote = remoteOf(context);
    const owner = remote.generation.owner;
    var reply = call(remote.generation, .capture_restore_inputs, remote.handle, .{}) orelse
        return error.DependencyUnreachable;
    defer reply.deinit();
    const captured = switch (reply.answer) {
        .err => |err| return narrow(Allocating, err),
        .ok => |value| value,
    };
    const skill: ?*port.SkillRestoreInputs = if (captured.skill) |grants| skill: {
        remote.mutex.lockUncancelable(remote.io());
        const lease = if (remote.skill_lease) |value| value.retain() else null;
        remote.mutex.unlock(remote.io());
        // Grants without the lease they were made against are not a
        // capture this half can make.
        break :skill try RemoteSkillInputs.create(owner, lease orelse return error.DependencyUnreachable, grants);
    } else null;
    errdefer if (skill) |value| RemoteSkillInputs.of(value).destroy();
    return .{
        .agent = owner.runtimePort(),
        .skill = skill,
        .permission_mode = captured.permission_mode,
        .shell_policy = captured.shell_policy,
    };
}

const gone_snapshot: surface.SessionSnapshot = .{
    .session_id = 0,
    .state = .poisoned,
    .workspace_root = "",
    .active_run_id = 0,
    .active_compact_id = 0,
    .pending_ui_request_id = null,
};

fn sessionSnapshot(context: ?*anyopaque) surface.SessionSnapshot {
    const remote = remoteOf(context);
    var reply = call(remote.generation, .snapshot, remote.handle, .{}) orelse return gone_snapshot;
    defer reply.deinit();
    var snapshot = reply.answer.ok;
    // The root is borrowed from the answer, which is about to go. A
    // Session's workspace is fixed when it opens, so one copy serves.
    remote.mutex.lockUncancelable(remote.io());
    defer remote.mutex.unlock(remote.io());
    if (remote.workspace_root == null)
        remote.workspace_root = remote.generation.owner.allocator.dupe(u8, snapshot.workspace_root) catch null;
    snapshot.workspace_root = remote.workspace_root orelse "";
    return snapshot;
}

fn sessionUpdatePermissionMode(context: ?*anyopaque, expected: control.PermissionMode, target: control.PermissionMode) Error!surface.PermissionModeUpdate {
    return sessionCall(remoteOf(context), .update_permission_mode, Error, .{ .expected = expected, .target = target });
}

fn sessionConversationBounds(context: ?*anyopaque) Error!surface.ConversationBounds {
    return sessionCall(remoteOf(context), .conversation_bounds, Error, .{});
}

fn sessionConfirmSynced(context: ?*anyopaque, content_id: []const u8) Allocating!surface.SyncConfirmation {
    return sessionCall(remoteOf(context), .confirm_synced, Allocating, .{ .content_id = content_id });
}

fn sessionSavedTurns(context: ?*anyopaque, allocator: std.mem.Allocator, session_id: []const u8, from: u64) Allocating!?surface.SavedTurns {
    const remote = remoteOf(context);
    var reply = call(remote.generation, .saved_turns, remote.handle, .{ .session_id = session_id, .from = from }) orelse return error.DependencyUnreachable;
    defer reply.deinit();
    switch (reply.answer) {
        .err => |err| return narrow(Allocating, err),
        .ok => |value| {
            var turns = value orelse return null;
            turns.turns = try allocator.dupe(surface.SavedTurns.Turn, turns.turns);
            return turns;
        },
    }
}

fn sessionRewindToUserMessage(context: ?*anyopaque, position: u64, prepared: u64) Error!surface.RewindOutcome {
    return sessionCall(remoteOf(context), .rewind_to_user_message, Error, .{ .position = position, .prepared_run_id = prepared });
}

fn sessionSetInstructions(context: ?*anyopaque, instructions: surface.Instructions) Error!surface.InstructionsApplied {
    return sessionCall(remoteOf(context), .set_instructions, Error, instructions);
}

fn sessionUpdateCredential(context: ?*anyopaque, credential: []const u8) Error!void {
    return sessionCall(remoteOf(context), .update_credential, Error, .{ .credential = credential });
}

fn sessionRequestTermination(context: ?*anyopaque, run_id: u64, signal: control.TerminationSignal) Error!void {
    return sessionCall(remoteOf(context), .request_termination, Error, .{ .run_id = run_id, .signal = signal });
}

fn sessionPrepareRun(context: ?*anyopaque, input: surface.RunInput) Allocating!u64 {
    return sessionCall(remoteOf(context), .prepare_run, Allocating, .{
        .input = input,
        .mcp_manage = null,
        .image = null,
        .video = null,
        .delivery = false,
    });
}

/// A Run's effects that stay with the Host, by what Product prepared.
const RunEffects = struct {
    office: ?contract.read_office.Input = null,
    knowledge: ?contract.search_knowledge.Input = null,
    vision: ?contract.view_image.Input = null,
    image: ?surface.ImageGenerationRunInput,
    video: ?contract.MediaJobInput,
    audio: ?contract.MediaJobInput,
    delivery: ?contract.FileDeliveryInput,
};

/// A Run's effects with the callbacks still using them; see `EffectsLoan`.
const HeldEffects = struct {
    effects: RunEffects,
    loans: u32 = 0,
    /// The Run is over: nothing new borrows them.
    ending: bool = false,
};

fn sessionPrepareRunWithTools(
    context: ?*anyopaque,
    input: surface.RunInput,
    image: ?surface.ImageGenerationRunInput,
    delivery: ?contract.FileDeliveryInput,
    mcp: ?contract.McpManageInput,
    video: ?contract.MediaJobInput,
    audio: ?contract.MediaJobInput,
    vision: ?contract.view_image.Input,
    office: ?contract.read_office.Input,
    scheduled: ?contract.ScheduledTasksInput,
    memory: ?contract.ManageMemoryInput,
    knowledge: ?contract.search_knowledge.Input,
) Allocating!u64 {
    const remote = remoteOf(context);
    const owner = remote.generation.owner;
    if (mcp != null or scheduled != null or memory != null) {
        owner.mutex.lockUncancelable(owner.io);
        defer owner.mutex.unlock(owner.io);
        if (mcp) |capability| remote.mcp_manage = capability;
        if (scheduled) |capability| remote.scheduled_tasks = capability;
        if (memory) |capability| remote.memory = capability;
    }
    const has_effects = image != null or video != null or audio != null or delivery != null or vision != null or office != null or knowledge != null;
    if (has_effects) {
        remote.mutex.lockUncancelable(remote.io());
        defer remote.mutex.unlock(remote.io());
        try remote.effects.ensureUnusedCapacity(owner.allocator, 1);
    }
    const run_id = try sessionCall(remote, .prepare_run, Allocating, .{
        .input = input,
        .mcp_manage = if (mcp) |capability| .{ .task_id = capability.task_id } else null,
        .scheduled_tasks = if (scheduled) |capability| .{ .task_id = capability.task_id } else null,
        .memory = if (memory) |capability| .{ .task_id = capability.task_id } else null,
        .image = if (image) |value| .{
            .endpoint = value.binding.endpoint,
            .source = value.binding.source,
            .model = value.binding.model,
            .credential = value.binding.credential,
            .renews_credential = value.binding.credential_reader != null,
        } else null,
        .video = if (video) |value| .{ .endpoint = value.endpoint, .source = value.source, .model = value.model, .lengths = value.lengths } else null,
        .audio = if (audio) |value| .{ .endpoint = value.endpoint, .source = value.source, .model = value.model, .lengths = value.lengths } else null,
        .delivery = delivery != null,
        .office = office != null,
        .knowledge = knowledge != null,
        .vision = if (vision) |v| .{ .target = v.target, .can_disable_reasoning = v.can_disable_reasoning } else null,
    });
    if (has_effects) {
        remote.mutex.lockUncancelable(remote.io());
        defer remote.mutex.unlock(remote.io());
        remote.effects.putAssumeCapacity(run_id, .{ .effects = .{ .image = image, .vision = vision, .office = office, .knowledge = knowledge, .video = video, .audio = audio, .delivery = delivery } });
    }
    return run_id;
}

const gone_begin_run: port.BeginRunOutcome = .{ .failure = .{
    .err = error.DependencyUnreachable,
    .session_disposition = .poisoned,
} };

fn sessionBeginRunOutcome(context: ?*anyopaque, run_id: u64) port.BeginRunOutcome {
    const remote = remoteOf(context);
    var reply = call(remote.generation, .begin_run, remote.handle, .{ .run_id = run_id }) orelse return gone_begin_run;
    defer reply.deinit();
    switch (reply.answer.ok) {
        .failure => |failure| return .{ .failure = failure.into() orelse return gone_begin_run },
        .run => |run| {
            // The base lease, which in process is taken inside the begin.
            // The caller holds a reference across this call, so the Session
            // cannot be closing.
            remote.mutex.lockUncancelable(remote.io());
            remote.refs += 1;
            remote.mutex.unlock(remote.io());
            return .{ .run = .{
                .context = remote,
                .vtable = &run_vtable,
                .run_id = run.run_id,
                .generation = run.generation,
                .base_lease = .{ .control = remote.runControl(run.run_id, run.generation) },
            } };
        },
    }
}

fn sessionCancelPreparedRun(context: ?*anyopaque, run_id: u64) Error!void {
    const remote = remoteOf(context);
    defer remote.dropEffects(run_id);
    // A Run prepared in a process that is gone is cancelled with it.
    if (remote.lost()) return;
    sessionCall(remote, .cancel_prepared_run, Error, .{ .run_id = run_id }) catch |err| {
        if (remote.lost()) return;
        return err;
    };
}

fn sessionPrepareCompact(context: ?*anyopaque) Allocating!u64 {
    return sessionCall(remoteOf(context), .prepare_compact, Allocating, .{});
}

fn sessionCancelPreparedCompact(context: ?*anyopaque, operation_id: u64) Error!void {
    const remote = remoteOf(context);
    if (remote.lost()) return;
    sessionCall(remote, .cancel_prepared_compact, Error, .{ .operation_id = operation_id }) catch |err| {
        if (remote.lost()) return;
        return err;
    };
}

fn sessionExecutePreparedCompact(context: ?*anyopaque, operation_id: u64) Error!control.CompactTerminalResult {
    const remote = remoteOf(context);
    assertNotOnConsumerThread();
    const value = try sessionCall(remote, .execute_prepared_compact, Error, .{ .operation_id = operation_id });
    return value.into(remote.generation.owner.allocator) catch error.DependencyUnreachable;
}

fn sessionRequestCompactCancellation(context: ?*anyopaque, operation_id: u64, interruption: control.ExternalInterruption) port.CompactCancellation!void {
    return sessionCall(remoteOf(context), .request_compact_cancellation, port.CompactCancellation, .{
        .operation_id = operation_id,
        .interruption = interruption,
    });
}

fn sessionRespondPermission(context: ?*anyopaque, run_id: u64, request_id: u64, choice: contract.PermissionChoice) Allocating!void {
    return sessionCall(remoteOf(context), .respond_permission, Allocating, .{
        .run_id = run_id,
        .request_id = request_id,
        .choice = choice,
    });
}

fn sessionReleaseUiUnanswered(context: ?*anyopaque, run_id: u64, request_id: u64) Error!void {
    return sessionCall(remoteOf(context), .release_ui_unanswered, Error, .{
        .run_id = run_id,
        .request_id = request_id,
    });
}

fn sessionCancelUiRequest(context: ?*anyopaque, run_id: u64, request_id: u64) Error!void {
    return sessionCall(remoteOf(context), .cancel_ui_request, Error, .{
        .run_id = run_id,
        .request_id = request_id,
    });
}

fn sessionAnswerMemory(context: ?*anyopaque, run_id: u64, request_id: u64, succeeded: bool, bytes: []const u8) Allocating!void {
    return sessionCall(remoteOf(context), .answer_memory, Allocating, .{
        .run_id = run_id,
        .request_id = request_id,
        .succeeded = succeeded,
        .bytes = bytes,
    });
}

fn sessionAnswerScheduledTasks(context: ?*anyopaque, run_id: u64, request_id: u64, succeeded: bool, bytes: []const u8) Allocating!void {
    return sessionCall(remoteOf(context), .answer_scheduled_tasks, Allocating, .{
        .run_id = run_id,
        .request_id = request_id,
        .succeeded = succeeded,
        .bytes = bytes,
    });
}

fn sessionFailUiRequestIdentityContract(context: ?*anyopaque, run_id: u64) Error!void {
    return sessionCall(remoteOf(context), .fail_ui_request_identity_contract, Error, .{ .run_id = run_id });
}

fn sessionAnswerPythonRuntime(context: ?*anyopaque, run_id: u64, request_id: u64, outcome: contract.load_python_runtime.Outcome) Allocating!void {
    return sessionCall(remoteOf(context), .answer_python_runtime, Allocating, .{
        .run_id = run_id,
        .request_id = request_id,
        .outcome = outcome,
    });
}

fn sessionPendingObservation(context: ?*anyopaque) port.SessionPort.PendingObservation {
    const remote = remoteOf(context);
    var reply = call(remote.generation, .pending_observation, remote.handle, .{}) orelse return .{};
    defer reply.deinit();
    return reply.answer.ok;
}

fn sessionCopyPendingUiRequest(context: ?*anyopaque, allocator: std.mem.Allocator) Allocating!surface.PendingUiRequest {
    const remote = remoteOf(context);
    var reply = call(remote.generation, .copy_pending_ui_request, remote.handle, .{}) orelse return error.DependencyUnreachable;
    defer reply.deinit();
    return switch (reply.answer) {
        .err => |err| narrow(Allocating, err),
        .ok => |value| try value.into(allocator),
    };
}

fn sessionExportCheckpoint(
    context: ?*anyopaque,
    limits: checkpoint.Limits,
    sink: checkpoint.Sink,
    expected_last_run_id: u64,
    expected_last_compact_id: u64,
    expected_model: []const u8,
) Error!checkpoint.Outcome {
    const remote = remoteOf(context);
    var reply = call(remote.generation, .export_checkpoint, remote.handle, .{
        .limits = limits,
        .expected_last_run_id = expected_last_run_id,
        .expected_last_compact_id = expected_last_compact_id,
        .expected_model = expected_model,
    }) orelse return error.DependencyUnreachable;
    defer reply.deinit();
    const exported = switch (reply.answer) {
        .err => |err| return narrow(Error, err),
        .ok => |value| value,
    };
    switch (exported.outcome) {
        .failure => |failure| return .{ .failure = failure },
        .success => {},
    }
    // The bytes go into the caller's own sink on the caller's own thread,
    // in the chunks Core would have used.
    var offset: usize = 0;
    while (offset < exported.bytes.len) {
        const count = @min(@as(usize, limits.chunk_bytes), exported.bytes.len - offset);
        const written = sink.write_fn(sink.context, exported.bytes[offset..][0..count]);
        if (written != .ok) {
            // The other half has told what is saved, with the checkpoint that
            // is not stored here.
            const description = &exported.outcome.success.description;
            var failure = checkpoint.sinkWriteFailure(written);
            if (failure.disposition == .reusable and failure.reason != .cancelled) failure.saved_version = .of(description.content_id, description.message_count);
            return .{ .failure = failure };
        }
        offset += count;
    }
    return exported.outcome.into(remote.generation.owner.allocator) catch .{ .failure = .{
        .stage = .describe,
        .reason = .host_out_of_memory,
        .disposition = .reusable,
    } };
}

const session_vtable: port.SessionPort.VTable = .{
    .retain_reference = sessionRetainReference,
    .release_reference = sessionReleaseReference,
    .stop_event_delivery = sessionStopEventDelivery,
    .close_outcome = sessionCloseOutcome,
    .refresh_skill_catalog = sessionRefreshSkillCatalog,
    .set_model = sessionSetModel,
    .set_reasoning_effort = sessionSetReasoningEffort,
    .clear_skill_policy = sessionClearSkillPolicy,
    .skill_policy_matches = sessionSkillPolicyMatches,
    .update_mcp_selection = sessionUpdateMcpSelection,
    .capture_restore_inputs = sessionCaptureRestoreInputs,
    .snapshot = sessionSnapshot,
    .update_permission_mode = sessionUpdatePermissionMode,
    .conversation_bounds = sessionConversationBounds,
    .confirm_synced = sessionConfirmSynced,
    .saved_turns = sessionSavedTurns,
    .rewind_to_user_message = sessionRewindToUserMessage,
    .set_instructions = sessionSetInstructions,
    .update_credential = sessionUpdateCredential,
    .request_termination = sessionRequestTermination,
    .prepare_run = sessionPrepareRun,
    .prepare_run_with_tools = sessionPrepareRunWithTools,
    .begin_run_outcome = sessionBeginRunOutcome,
    .cancel_prepared_run = sessionCancelPreparedRun,
    .prepare_compact = sessionPrepareCompact,
    .cancel_prepared_compact = sessionCancelPreparedCompact,
    .execute_prepared_compact = sessionExecutePreparedCompact,
    .request_compact_cancellation = sessionRequestCompactCancellation,
    .respond_permission = sessionRespondPermission,
    .release_ui_unanswered = sessionReleaseUiUnanswered,
    .cancel_ui_request = sessionCancelUiRequest,
    .answer_scheduled_tasks = sessionAnswerScheduledTasks,
    .answer_memory = sessionAnswerMemory,
    .fail_ui_request_identity_contract = sessionFailUiRequestIdentityContract,
    .answer_python_runtime = sessionAnswerPythonRuntime,
    .pending_observation = sessionPendingObservation,
    .copy_pending_ui_request = sessionCopyPendingUiRequest,
    .answer_handoff = sessionAnswerHandoff,
    .export_checkpoint = sessionExportCheckpoint,
};

// ---------------------------------------------------------------------------
// RunPort and RunControl
// ---------------------------------------------------------------------------

/// A Run whose process is gone: interrupted because its Session closed with
/// the process. `raw_status_code` stays null -- Core was not reached for this
/// answer -- which is what routes it to the signal rather than to a failure,
/// and `event_delivery_lost` says the events before it may be missing, so
/// the Run is not sealed as a complete one.
fn goneTerminal(allocator: std.mem.Allocator) control.TerminalResult {
    return .{
        .allocator = allocator,
        .diagnostic_storage = &.{},
        .diagnostic_len = 0,
        .diagnostic_truncated = false,
        .abi_status = null,
        .raw_status_code = null,
        .stop_reason = null,
        .raw_stop_reason_code = null,
        .abort_status = null,
        .raw_abort_status_code = null,
        .termination_signal = .{ .interrupted = .session_close },
        .file_changes_lost = false,
        .event_delivery_lost = true,
        .receipts = .{},
        .failure = null,
        .session_disposition_at_completion = .poisoned,
        .durable_budget = null,
        .input_counts = null,
        .first_callback_rejection = null,
        .first_host_failure = null,
        .controlled_callback_close = null,
        .model_error = null,
    };
}

fn runExecute(context: ?*anyopaque, run_id: u64, generation: u64) control.TerminalResult {
    const remote = remoteOf(context);
    assertNotOnConsumerThread();
    const allocator = remote.generation.owner.allocator;
    // Whatever the outcome, the Run is over when this returns, and Product
    // releases the effects it was given.
    defer remote.dropEffects(run_id);
    var reply = call(remote.generation, .run_execute, remote.handle, .{
        .run_id = run_id,
        .generation = generation,
    }) orelse return goneTerminal(allocator);
    defer reply.deinit();
    return reply.answer.ok.into(allocator) catch goneTerminal(allocator);
}

const run_vtable: port.RunPort.VTable = .{ .execute = runExecute };

fn controlTryRetain(context: ?*anyopaque) bool {
    return remoteOf(context).retain();
}

fn controlRelease(context: ?*anyopaque) void {
    remoteOf(context).release();
}

fn controlSubmitInput(context: ?*anyopaque, run_id: u64, generation: u64, input_id: u64, text: []const u8) control.InputSubmission {
    const remote = remoteOf(context);
    var reply = call(remote.generation, .run_submit_input, remote.handle, .{
        .run_id = run_id,
        .generation = generation,
        .input_id = input_id,
        .text = text,
    }) orelse return @unionInit(control.InputSubmission, @tagName(control.InputSubmission.link_unreachable), {});
    defer reply.deinit();
    return reply.answer.ok;
}

fn controlUpdatePermissionMode(context: ?*anyopaque, run_id: u64, generation: u64, target: control.PermissionMode) control.LivePermissionUpdate {
    const remote = remoteOf(context);
    var reply = call(remote.generation, .run_update_permission_mode, remote.handle, .{ .run_id = run_id, .generation = generation, .target = target }) orelse return .unavailable;
    defer reply.deinit();
    return reply.answer.ok;
}

fn controlInputObservation(context: ?*anyopaque, run_id: u64, generation: u64) ?control.InputObservation {
    const remote = remoteOf(context);
    var reply = call(remote.generation, .run_input_observation, remote.handle, .{
        .run_id = run_id,
        .generation = generation,
    }) orelse return null;
    defer reply.deinit();
    return reply.answer.ok;
}

fn controlRequestTermination(context: ?*anyopaque, run_id: u64, generation: u64, signal: control.TerminationSignal) control.TerminationRequestResult {
    const remote = remoteOf(context);
    var reply = call(remote.generation, .run_request_termination, remote.handle, .{
        .run_id = run_id,
        .generation = generation,
        .signal = signal,
    }) orelse return control.TerminationRequestResult.link_unreachable;
    defer reply.deinit();
    return reply.answer.ok;
}

const control_vtable: port.RunControl.VTable = .{
    .try_retain = controlTryRetain,
    .release = controlRelease,
    .submit_input = controlSubmitInput,
    .input_observation = controlInputObservation,
    .update_permission_mode = controlUpdatePermissionMode,
    .request_termination = controlRequestTermination,
};

pub const TestSupport = struct {
    pub const Hook = struct {
        context: ?*anyopaque,
        call_fn: *const fn (?*anyopaque) void,
    };

    /// Called by a finishing callback once it is no longer counted, which is
    /// when a sweep may free its generation.
    pub var after_callback_counted_down: ?Hook = null;

    /// The current process's OS handle (Windows) or pid (POSIX), for a test
    /// that acts on the process itself. Not an identity: see `currentProcess`.
    pub fn currentChild(owner: *Owner) ?std.process.Child.Id {
        owner.mutex.lockUncancelable(owner.io);
        defer owner.mutex.unlock(owner.io);
        const generation = owner.current orelse return null;
        return generation.host.child.id;
    }

    /// For `after_start`: waits until the process has gone by itself and a write
    /// to it has failed, for `limit_ms` at most.
    pub fn untilUnwritable(lost: *const std.atomic.Value(bool), limit_ms: u64) error{StillWritable}!void {
        const started: *const Generation = @alignCast(@fieldParentPtr("lost", lost));
        const generation = @constCast(started);
        const io = generation.owner.io;
        const outbound = &generation.host.outbound;
        if (!execution_host.setWithin(io, &generation.host.reaped, limit_ms)) return error.StillWritable;
        var bytes: [channel.max_control_payload_bytes]u8 = undefined;
        const written = payload.encode(rpc.Control, .{ .ping = 0 }, &bytes);
        for (0..limit_ms) |_| {
            if (outbound.submitHeartbeat(bytes[0..written]) == .closed) return;
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
        return error.StillWritable;
    }

    /// Ends the running execution process the way a crash would: the UI
    /// half learns it from the end of the stream.
    pub fn killCurrent(owner: *Owner) void {
        owner.mutex.lockUncancelable(owner.io);
        defer owner.mutex.unlock(owner.io);
        if (owner.current) |generation| generation.host.simulateExternalKill();
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "a process is told of the shared sessions only when the window shares them" {
    const longest_root = "x" ** execution_host.max_root_bytes;
    const longest_pattern = "y" ** execution_host.max_closed_bytes;
    var storage: [2 + execution_host.max_sessions_closed][]const u8 = undefined;
    for ([_]struct { ?[]const u8, ?execution_host.SharedSessions, []const []const u8 }{
        .{ "/data", null, &.{"--data-root=/data"} },
        .{ null, null, &.{} },
        .{ "/data", .{ .given = "/home/u/.metask/sessions", .closed = &.{"/home/u/.metask/sessions/**"} }, &.{ "--data-root=/data", "--sessions-root=/home/u/.metask/sessions", "--sessions-closed=/home/u/.metask/sessions/**" } },
        // The longest shared_sessions.zig calls shared still fits.
        .{ "/data", .{ .given = longest_root, .closed = &.{ longest_pattern, longest_pattern } }, &.{ "--data-root=/data", "--sessions-root=" ++ longest_root, "--sessions-closed=" ++ longest_pattern, "--sessions-closed=" ++ longest_pattern } },
    }) |case| {
        var roots: RootArguments = .{};
        var arguments: std.ArrayList([]const u8) = .initBuffer(&storage);
        roots.append(&arguments, case[0], case[1]);
        try std.testing.expectEqual(case[2].len, arguments.items.len);
        for (case[2], arguments.items) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    }
}

test "the first heartbeat after suspension pings and a subsequent pong renews the deadline" {
    var heartbeat: Heartbeat = .{ .window = .init(0, 5_000) };
    try std.testing.expectEqual(Heartbeat.Action{ .ping = 1 }, heartbeat.check(1_000, 0, null));
    const resumed_ms = 1_000 + 2 * std.time.ms_per_hour;
    try std.testing.expectEqual(Heartbeat.Action{ .ping = 2 }, heartbeat.check(resumed_ms, 0, null));
    const pong_ms = resumed_ms + 2_000;
    try std.testing.expectEqual(Heartbeat.Action{ .ping = 3 }, heartbeat.check(pong_ms, pong_ms, null));
    try std.testing.expectEqual(Heartbeat.Action{ .ping = 4 }, heartbeat.check(pong_ms + 5_000, pong_ms, null));
}

test "an unanswered heartbeat after suspension costs the process one fresh deadline" {
    var heartbeat: Heartbeat = .{ .window = .init(0, 5_000) };
    const resumed_ms = 2 * std.time.ms_per_hour;
    try std.testing.expectEqual(Heartbeat.Action{ .ping = 1 }, heartbeat.check(resumed_ms, 0, null));
    try std.testing.expectEqual(Heartbeat.Action{ .ping = 2 }, heartbeat.check(resumed_ms + 5_000, 0, null));
    try std.testing.expectEqual(Heartbeat.Action{ .lost = 5_001 }, heartbeat.check(resumed_ms + 5_001, 0, null));
}

test "continuous observation gives up an unanswered heartbeat just past the deadline" {
    var heartbeat: Heartbeat = .{ .window = .init(0, 5_000) };
    try std.testing.expectEqual(Heartbeat.Action{ .ping = 1 }, heartbeat.check(5_000, 0, null));
    try std.testing.expectEqual(Heartbeat.Action{ .lost = 5_001 }, heartbeat.check(5_001, 0, null));
}

test "the thread that takes events is the one a terminal method may not run on" {
    // Run on threads of their own: the mark is per thread, and the test
    // runner's thread runs every other test too.
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const Quiet = struct {
        fn notify(_: ?*anyopaque) control.EventReadyNotification {
            return .scheduled;
        }
    };
    var owner: Owner = undefined;
    try owner.init(io, allocator, .{
        .identity = .{ .version = "unit", .core_manifest_sha256 = @splat(0), .core_abi_revision = 1 },
        .message_limits = .{ .event = 1024, .request = 1024, .response = 1024, .ui_request = 1024, .ui_response = 1024 },
        .queue_limits = .{},
        .spawn = .{ .explicit = &.{"never-started"} },
        .wake = .{ .context = null, .notify_fn = Quiet.notify },
    });
    defer owner.deinit();

    const Probe = struct {
        before: bool = true,
        after: bool = false,

        fn consume(self: *@This(), consuming: *Owner) void {
            self.before = onConsumerThread();
            if (consuming.runtimePort().takeEvent()) |value| {
                var event = value;
                event.deinit();
            }
            self.after = onConsumerThread();
        }

        fn look(self: *@This()) void {
            self.after = onConsumerThread();
        }
    };
    var consumer: Probe = .{};
    const consuming = try std.Thread.spawn(.{}, Probe.consume, .{ &consumer, &owner });
    consuming.join();
    try std.testing.expect(!consumer.before);
    try std.testing.expect(consumer.after);

    // Another thread, never having taken an event -- a worker -- is not it,
    // even if the system gives it the id the consumer had.
    var worker: Probe = .{};
    const working = try std.Thread.spawn(.{}, Probe.look, .{&worker});
    working.join();
    try std.testing.expect(!worker.after);
}

test "a finishing callback reads nothing of a generation a sweep may already have freed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const Woken = struct {
        count: std.atomic.Value(u32) = .init(0),
        fn notify(context: ?*anyopaque) control.EventReadyNotification {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.count.fetchAdd(1, .monotonic);
            return .scheduled;
        }
    };
    var woken: Woken = .{};
    var owner: Owner = undefined;
    try owner.init(io, allocator, .{
        .identity = .{ .version = "unit", .core_manifest_sha256 = @splat(0), .core_abi_revision = 1 },
        .message_limits = .{ .event = 1024, .request = 1024, .response = 1024, .ui_request = 1024, .ui_response = 1024 },
        .queue_limits = .{},
        .spawn = .{ .explicit = &.{"never-started"} },
        .wake = .{ .context = &woken, .notify_fn = Woken.notify },
    });
    defer owner.deinit();
    // A generation with one callback in it, as the reader leaves it.
    const generation = try allocator.create(Generation);
    generation.* = .{ .owner = &owner, .number = 1, .trial = .init(false), .floor = 0, .host = undefined, .pending = undefined };
    const callback = try allocator.create(Callback);
    callback.* = .{ .generation = generation, .correlation = 7, .bytes = try allocator.dupe(u8, "request") };
    try generation.callbacks.put(allocator, 7, callback);
    generation.callback_threads = 1;

    const Pause = struct {
        counted_down: std.Io.Event = .unset,
        go_on: std.Io.Event = .unset,
        fn call(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.counted_down.set(std.testing.io);
            self.go_on.waitUncancelable(std.testing.io);
        }
    };
    var pause: Pause = .{};
    TestSupport.after_callback_counted_down = .{ .context = &pause, .call_fn = Pause.call };
    defer TestSupport.after_callback_counted_down = null;
    const thread = try std.Thread.spawn(.{}, Callback.finish, .{callback});
    pause.counted_down.waitUncancelable(io);
    // What a sweep does once nothing counts against the generation: it goes,
    // and the allocator fills what it held.
    try std.testing.expectEqual(@as(u32, 0), generation.callback_threads);
    generation.callbacks.deinit(allocator);
    allocator.destroy(generation);
    pause.go_on.set(io);
    thread.join();
    try std.testing.expectEqual(@as(u32, 1), woken.count.load(.acquire));
}

test "the credit never grants more than the pump can take" {
    // Every mix of data and control events within the credit fits the pump,
    // which is what lets the reader enqueue without ever waiting.
    const limits = pumpLimits(100);
    try std.testing.expect(credit_count <= limits.global_count - limits.global_control_reserved_count);
    try std.testing.expect(credit_bytes <= limits.global_bytes - limits.global_control_reserved_bytes);
    try std.testing.expect(credit_count <= limits.per_session_count - limits.per_session_control_reserved_count);
    try std.testing.expect(credit_bytes <= limits.per_session_bytes - limits.per_session_control_reserved_bytes);
    // And one event of the largest legal size fits in it.
    try std.testing.expect(credit_bytes >= limits.max_event_bytes);
}

test "a gone Run is interrupted by its Session closing, with its events possibly lost" {
    var terminal = goneTerminal(std.testing.allocator);
    defer terminal.deinit();
    try std.testing.expectEqual(control.ExternalInterruption.session_close, terminal.termination_signal.?.interrupted);
    try std.testing.expectEqual(@as(?control.TerminalFailure, null), terminal.failure);
    try std.testing.expect(terminal.event_delivery_lost);
    try std.testing.expect(!terminal.coreWasInvoked());
    try std.testing.expectEqual(control.SessionDisposition.poisoned, terminal.session_disposition_at_completion);
}

test "a far side's error outside the caller's set is the gone answer" {
    try std.testing.expectEqual(error.SessionClosing, narrow(Error, error.SessionClosing));
    try std.testing.expectEqual(error.DependencyUnreachable, narrow(Error, error.OutOfMemory));
}
