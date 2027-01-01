//! The execution half's server: one Agent Runtime, answering the calls the
//! UI half sends over the link.
//!
//! ## One failure model
//!
//! Anything this half cannot carry on from -- a frame it cannot read, a
//! handle it never issued, an allocation it cannot make -- ends the process.
//! The UI half reads that as the process being gone, which is the one
//! failure it handles, and nothing here has to answer "busy" or "half done".
//!
//! An allocation or a thread the system refuses for want of room is first
//! waited out, within the one allowance the process has for a brief shortage
//! (`agent_link.shortage`): a machine short of commit for a second refuses
//! every process at once and then recovers. Only a refusal that outlasts the
//! allowance ends the process. The waits never change what is answered: a
//! site that waited does exactly what it would have done had it not.
//!
//! ## Threads
//!
//! The reader is the process's main thread and never runs a method: it
//! decodes, starts a thread for the request, and goes back to the pipe. Each
//! request gets its own thread, so a Run executing for minutes holds one
//! thread and a Stop sent meanwhile gets another. The UI half has a bounded
//! number of threads and each waits for its own answer, so the number of
//! request threads is bounded by the UI's.
//!
//! The forwarder is the only thread that takes events from the Runtime. It
//! sends one only when the UI half has made room for it (`Credit`), and it
//! sends a Run's or compact's terminal only once every event of that Session
//! is out, so the UI half receives the terminal after the events before it.
//! The terminal therefore waits for the UI half's consumer too, including
//! after event delivery is stopped: whoever waits there for a Run keeps
//! consuming.
//!
//! ## Calling back
//!
//! What stays with the UI half -- an MCP server's transport, with its
//! connection and credentials -- is reached by a callback: the same request
//! frame and correlation table, the other way. The thread that needs the
//! effect waits for its answer, as it would have waited for the effect in
//! process. When the link is gone so is every answer, and the stand-in reports
//! the failure the in-process effect reports for a peer that went away.
//!
//! ## Being alive
//!
//! The reader answers the UI half's pings itself, between requests. A process
//! that stops answering them is one the UI half gives up on, whatever it is
//! doing, which is what keeps a UI thread waiting on this process from waiting
//! for ever.
//!
//! ## Lifetime
//!
//! When the link ends, a watchdog bounds cleanup. The server returns the
//! peer's catalog leases after their last in-flight use, shuts down the
//! Runtime and exits without running the C runtime's exit handlers
//! (`hardExit`). The server itself outlives all detached request threads.

const std = @import("std");
const builtin = @import("builtin");

const contract = @import("agent_contract");
const thread_start = @import("metawork_thread");
const checkpoint = @import("agent_checkpoint");
const checkpoint_restore = @import("agent_checkpoint_restore");
const agent_link = @import("metawork_agent_link");
const execution_mode = @import("app_execution_mode");
const logging = @import("app_logging");
const commit_headroom = @import("metawork_commit_headroom");

const rpc = agent_link.rpc;
const shapes = agent_link.shapes;
const payload = agent_link.payload;
const channel = agent_link.channel;
const Shortage = agent_link.shortage.Shortage;
const Site = agent_link.shortage.Site;
const mcp_catalog = contract.mcp.catalog;
const mcp_runtime = contract.mcp.runtime;
const mcp_connector = contract.mcp.connector;

const Exit = execution_mode.Exit;

/// Stack for a thread that calls into the Agent Runtime. The same size the
/// Product executor gives its workers, which make the same calls in process;
/// reserved, and committed as the thread uses it.
pub const call_stack_bytes: usize = 4 * 1024 * 1024;

/// How long tidying up may take once the link has ended.
pub const default_exit_deadline_ms: u64 = 3_000;

/// How long a process ending for a fault of its own gives its last log
/// lines to leave.
const exit_log_ms: u64 = 50;

/// The most such a process waits for its last frame to be written. It goes as
/// soon as that is written, or cannot be: this bounds only a link whose other
/// end takes nothing, for as long as the UI half may stop reading to wait out a
/// shortage of its own. With what both halves may wait one out, it stays inside
/// the UI half's heartbeat deadline.
pub const default_last_frame_ms: u64 = (agent_link.shortage.Policy{}).budget_ms;

/// How often a callback whose caller can withdraw it looks at whether it
/// has. The answer itself wakes it at once; this only bounds how late a Stop
/// reaches an MCP exchange in flight.
pub const cancellation_poll_ms: i64 = 50;

/// Callbacks waiting at once. Each waits on the thread that needs its answer,
/// so this bounds those threads' concurrency, never the link.
const callback_slots: usize = 64;

/// What the composition root hands over: a Runtime made with the notifier
/// this server supplies, and how to shut it down.
pub const Runtime = struct {
    port: contract.port.RuntimePort,
    context: ?*anyopaque,
    shutdown_fn: *const fn (?*anyopaque) void,
};

pub const Factory = struct {
    context: ?*anyopaque,
    create_fn: *const fn (?*anyopaque, contract.control.EventReadyNotifier) ?Runtime,
    /// Asked after `create_fn` made none: why this process will not run as it
    /// was started, or null when what failed may work the next time.
    refusal_fn: ?*const fn (?*anyopaque) ?rpc.StartRefusal = null,
};

pub const Options = struct {
    factory: Factory,
    log_sink: ?@import("metawork_log_contract").Sink = null,
    exit_deadline_ms: u64 = default_exit_deadline_ms,
    last_frame_ms: u64 = default_last_frame_ms,
    /// Tests only: wait this long before sending each event, so that a
    /// terminal not held behind its events would observably overtake them.
    event_delay_ms: u64 = 0,
    /// Names each executing Run in the fault record, as the window's own
    /// workers do, so a fault here says which Tasks it interrupted.
    run_breadcrumbs: ?RunBreadcrumbs = null,
    /// The system's commit headroom, which a shortage's summary records at
    /// its start and end. Unread without one.
    commit_headroom: ?agent_link.shortage.Headroom = null,
    /// Tests only: whether starting a request's thread is refused, as the
    /// system refuses one it has no room for.
    refuse_call_thread: ?*const fn () bool = null,
};

pub const RunBreadcrumbs = struct {
    begin_fn: *const fn (task_id: u64, run_id: u64) u32,
    finish_fn: *const fn (claim: u32, task_id: u64, run_id: u64) void,
};

/// Ends this process now, running nothing on the way out.
///
/// Not `std.process.exit`: with libc linked that is `exit()`, which runs
/// every registered exit handler, and a handler that waits on a thread still
/// inside the Runtime would hang the process the deadline exists to end.
pub fn hardExit(code: u8) noreturn {
    switch (builtin.os.tag) {
        .windows => {
            _ = std.os.windows.ntdll.NtTerminateProcess(
                std.os.windows.GetCurrentProcess(),
                @enumFromInt(@as(u32, code)),
            );
            unreachable;
        },
        else => if (builtin.link_libc) std.c._exit(code) else std.os.linux.exit_group(code),
    }
}

/// The execution-mode server for `options`. `options` must outlive the
/// process, which in practice means a value in the caller's `main`.
pub fn server(options: *const Options) execution_mode.Server {
    return .{ .context = @constCast(options), .serve_fn = serve };
}

/// Fixture access during Factory.create, before the server begins accepting calls.
pub fn callbackTableForTesting(notifier: contract.control.EventReadyNotifier) *agent_link.pending.Table {
    const self: *Server = @ptrCast(@alignCast(notifier.context.?));
    return &self.callbacks;
}

/// Fixture access during Factory.create, before anything else is sent.
pub fn outboundForTesting(notifier: contract.control.EventReadyNotifier) *channel.Outbound {
    const self: *Server = @ptrCast(@alignCast(notifier.context.?));
    return &self.outbound;
}

fn serve(context: ?*anyopaque, link: execution_mode.Link) Exit {
    const options: *const Options = @ptrCast(@alignCast(context.?));
    const self = link.allocator.create(Server) catch return .resource_unavailable;
    self.* = .{
        .io = link.io,
        .allocator = link.allocator,
        .outbound = undefined,
        .callbacks = undefined,
        .log_sink = options.log_sink,
        .registry = .{ .allocator = link.allocator, .io = link.io },
        .runtime = undefined,
        .last_frame_ms = options.last_frame_ms,
        .event_delay_ms = options.event_delay_ms,
        .run_breadcrumbs = options.run_breadcrumbs,
        .shortage = .init(link.io, .{ .log_sink = &self.log_sink, .headroom = options.commit_headroom }),
        .refuse_call_thread = options.refuse_call_thread,
    };
    self.callbacks.init(link.io, link.allocator, callback_slots) catch return .resource_unavailable;
    self.outbound.start(link.io, link.allocator, link.output, link.queue_limits) catch
        return .resource_unavailable;
    self.outbound.shortage = &self.shortage;
    self.runtime = options.factory.create_fn(options.factory.context, .{
        .context = self,
        .notify_fn = notifyEvents,
    }) orelse {
        if (options.factory.refusal_fn) |refusal| if (refusal(options.factory.context)) |why| self.refuse(why);
        return .resource_unavailable;
    };
    if (self.log_sink) |sink| sink.record(.info, .@"execution.serving", .{});

    const forwarder = std.Thread.spawn(
        .{ .stack_size = channel.io_thread_stack_bytes },
        forwarderMain,
        .{self},
    ) catch return .resource_unavailable;
    forwarder.detach();

    var inbound: channel.Inbound = undefined;
    inbound.init(link.io, link.allocator, link.reader, link.message_limits, .{
        .context = self,
        .deliver_fn = deliver,
    }) catch return .resource_unavailable;
    inbound.shortage = &self.shortage;
    const ended = inbound.run();
    // Room to reassemble a message, refused past the shortage's allowance:
    // this side cannot carry on, and ends as every other site whose
    // allowance is spent ends, telling the UI half why on the way out.
    if (ended == .out_of_memory) self.fail(.resource_unavailable);

    // The link is over. From here every path ends the process, and the
    // watchdog is what bounds the one that does not end by itself. Nothing
    // will answer a callback now, so none waits for one.
    armWatchdog(self, options.exit_deadline_ms);
    self.callbacks.close();
    self.leases.close(self);
    self.runtime.shutdown_fn(self.runtime.context);
    return switch (ended) {
        .peer_closed, .consumer_stopped => if (self.violated.load(.acquire)) .protocol_violation else .link_closed,
        .read_failed => .transport_failed,
        .out_of_memory => unreachable, // Ended above.
        .violation => .protocol_violation,
    };
}

fn armWatchdog(server_state: *Server, deadline_ms: u64) void {
    const Watchdog = struct {
        fn run(half: *Server, milliseconds: u64) void {
            std.Io.sleep(half.io, .fromMilliseconds(@intCast(milliseconds)), .awake) catch {};
            half.fail(.exit_deadline);
        }
    };
    const thread = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Watchdog.run, .{ server_state, deadline_ms }) catch
        server_state.fail(.exit_deadline);
    thread.detach();
}

const Server = struct {
    log_sink: ?@import("metawork_log_contract").Sink = null,
    exiting: std.atomic.Value(bool) = .init(false),
    io: std.Io,
    allocator: std.mem.Allocator,
    outbound: channel.Outbound,
    /// The calls this half makes of the UI half.
    callbacks: agent_link.pending.Table,
    registry: Registry,
    runtime: Runtime,
    violated: std.atomic.Value(bool) = .init(false),
    last_frame_ms: u64 = default_last_frame_ms,
    event_delay_ms: u64 = 0,
    run_breadcrumbs: ?RunBreadcrumbs = null,
    /// The process's allowance for a brief shortage, shared by every site.
    shortage: Shortage,
    refuse_call_thread: ?*const fn () bool = null,

    /// The transport each MCP server in the Runtime's applied configuration
    /// reaches its server through, by server id. A member whose server and
    /// transport are both here is the Runtime's already; any other is new.
    mcp_mutex: std.Io.Mutex = .init,
    mcp_members: std.StringHashMapUnmanaged(u64) = .empty,

    /// Skill catalog leases the UI half names, each holding the reference
    /// its acquisition took until the UI half lets go or the link ends.
    leases: Leases = .{},

    forward_mutex: std.Io.Mutex = .init,
    forward_condition: std.Io.Condition = .init,
    /// Set by anything the forwarder has to look at again.
    forward_signal: bool = false,
    runtime_wake: bool = false,
    granted: rpc.Credit = .{ .count = 0, .bytes = 0 },
    deferred: std.ArrayList(Deferred) = .empty,

    /// Ends the process for a fault on this side. The UI half reads the end
    /// of the stream, which is the one failure it handles.
    ///
    /// For want of memory or a thread it is told so first, with the
    /// machine's commit headroom read here, in a last frame that needs
    /// neither: what the UI half may tell the user rests on that report.
    ///
    /// A machine out of memory fails several threads at once. Only the first
    /// to get here reports, logs and ends the process; the others would end it
    /// under its report, so they do only when it has long had the time it may
    /// take.
    fn fail(self: *Server, exit: Exit) noreturn {
        if (self.exiting.swap(true, .acq_rel)) {
            std.Io.sleep(self.io, .fromMilliseconds(@intCast(exit_log_ms + 2 * self.last_frame_ms)), .awake) catch {};
            hardExit(@intFromEnum(exit));
        }
        const headroom = if (exit == .resource_unavailable) commit_headroom.system.read() else null;
        const reported = exit == .resource_unavailable and reportResourceFailure(&self.outbound, headroom);
        if (self.log_sink) |sink| sink.record(.@"error", .@"execution.exiting", .{
            .origin = .internal,
            .reason = exit,
            .commit_available_mib = if (headroom) |value| @as(?u64, value.available_bytes >> 20) else null,
            .commit_limit_mib = if (headroom) |value| @as(?u64, value.limit_bytes >> 20) else null,
        });
        self.leave(exit, reported);
    }

    /// Ends the process because it will not run as it was started, telling the
    /// UI half so in a last frame: it starts none after this one on its own.
    fn refuse(self: *Server, why: rpc.StartRefusal) noreturn {
        var bytes: [channel.max_control_payload_bytes]u8 = undefined;
        const written = payload.encode(rpc.Control, .{ .start_refused = why }, &bytes);
        const reported = self.outbound.queueFinal(bytes[0..written]);
        if (self.log_sink) |sink|
            sink.record(.@"error", .@"execution.start_refused", .{ .origin = .environment, .reason = why });
        self.leave(.start_refused, reported);
    }

    /// Ends the process once its last log lines and its last frame, if it put
    /// one, have left. Each has a bound of its own, so neither a slow log nor a
    /// writer slow to get its turn costs the frame, and a link that cannot take
    /// it costs the frame, never the exit.
    fn leave(self: *Server, exit: Exit, framed: bool) noreturn {
        if (self.log_sink != null) _ = logging.flush(logging.deadline(self.io, exit_log_ms));
        if (framed) _ = self.outbound.awaitFinal(logging.deadline(self.io, self.last_frame_ms));
        hardExit(@intFromEnum(exit));
    }

    /// After a refusal at `site` that may pass: returns once it is worth
    /// trying again. A refusal past the allowance is one this side cannot
    /// carry on from.
    fn waitOrExit(self: *Server, site: Site) void {
        if (!self.shortage.wait(site)) self.fail(.resource_unavailable);
    }

    /// A copy of `bytes`, waiting out a refusal.
    fn copy(self: *Server, site: Site, bytes: []const u8) []u8 {
        while (true) return self.allocator.dupe(u8, bytes) catch {
            self.waitOrExit(site);
            continue;
        };
    }

    /// `function(args)`, waiting out a refusal for want of memory; any other
    /// error is returned. For a call with no effect when it fails.
    fn retry(self: *Server, site: Site, comptime function: anytype, args: anytype) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
        while (true) return @call(.auto, function, args) catch |err| {
            if (err != error.OutOfMemory) return err;
            self.waitOrExit(site);
            continue;
        };
    }

    /// `function(args)`, which fails only for want of memory and has no
    /// effect when it does, waiting out a refusal.
    fn need(self: *Server, site: Site, comptime function: anytype, args: anytype) Needed(function) {
        while (true) return @call(.auto, function, args) catch {
            self.waitOrExit(site);
            continue;
        };
    }

    fn signalRuntimeWake(self: *Server) void {
        self.forward_mutex.lockUncancelable(self.io);
        self.runtime_wake = true;
        self.forward_signal = true;
        self.forward_condition.signal(self.io);
        self.forward_mutex.unlock(self.io);
    }
};

/// What `function` returns when it succeeds. It may fail only for want of
/// memory: any other error is not one to wait out.
fn Needed(comptime function: anytype) type {
    const returned = @typeInfo(@typeInfo(@TypeOf(function)).@"fn".return_type.?).error_union;
    for (@typeInfo(returned.error_set).error_set.?) |err|
        if (!std.mem.eql(u8, err.name, "OutOfMemory")) @compileError("not only a refusal for want of memory: " ++ err.name);
    return returned.payload;
}

/// Replies whose ordering depends on the forwarder's held event.
const Deferred = struct {
    route_id: u64,
    correlation: u64,
    result: union(enum) {
        terminal: []u8,
        /// With a UI request, whose events go before it.
        pending: contract.port.SessionPort.PendingObservation,
    },
};

// ---------------------------------------------------------------------------
// Sessions, named by the handle this half gave them
// ---------------------------------------------------------------------------

const Entry = struct {
    route_id: u64,
    /// Product's Task, which a fault record names.
    task_id: u64,
    session: contract.port.SessionPort,
    /// Begun Runs, until their `execute` returns.
    runs: std.AutoHashMapUnmanaged(u64, contract.port.RunPort) = .empty,
    /// The Session's control, taken from its first begun Run. A Run's
    /// control is the Session's control block plus the Run's identity, so
    /// one value serves every Run of the Session.
    control: ?contract.port.RunControl = null,
    /// What a Run of this Session reaches the Host's MCP settings through,
    /// by calling back. Lives as long as the Session.
    mcp_manage: McpManage = undefined,
    /// What a Run someone is there to answer reaches the Host's scheduled
    /// tasks through, by calling back. Lives as long as the Session.
    scheduled_tasks: ScheduledTasks = undefined,
    /// What a Run that uses memory reaches the Host's memory through, by
    /// calling back. Lives as long as the Session.
    memory: Memory = undefined,
    /// The file delivery and media stand-ins of prepared Runs, until the Run
    /// is over. Under the registry's lock.
    effects: std.AutoHashMapUnmanaged(u64, *RunEffects) = .empty,
    uses: u32 = 0,
    removed: bool = false,
};

/// The ManageMcp capability a Run is given, standing in for the Host's: each
/// call goes to the UI half, which owns the capability.
const McpManage = struct {
    server: *Server,
    handle: u64,

    fn input(self: *McpManage, task_id: u64) contract.McpManageInput {
        return .{
            .context = self,
            .allocator = self.server.allocator,
            .task_id = task_id,
            .submit_fn = submit,
            .list_fn = list,
            .wake_fn = wake,
        };
    }

    fn submit(
        context: *anyopaque,
        run: contract.McpManageRunIdentity,
        submission: contract.McpManageSubmission,
    ) contract.McpManageAnswer {
        const self: *McpManage = @ptrCast(@alignCast(context));
        const call: rpc.McpManageCall = switch (submission) {
            .add => |owned| .{ .add = .{ .task_id = run.task_id, .run_id = run.run_id, .generation = run.generation, .json = owned.bytes } },
            .remove => |owned| .{ .remove = .{ .task_id = run.task_id, .run_id = run.run_id, .generation = run.generation, .name = owned.bytes } },
        };
        var answer = callBack(self.server, .mcp_manage, self.handle, call, null) orelse return .{ .refused = .unavailable };
        defer answer.deinit();
        const value: contract.McpManageAnswer = switch (answer.value) {
            .answer => |value| value,
            .list => .{ .refused = .unavailable },
        };
        // Accepted, the request is the Host's now, as its own copy; this one
        // is released here, since the caller no longer holds it.
        if (value == .accepted) {
            var sent = submission;
            sent.deinit();
        }
        return value;
    }

    fn list(context: *anyopaque, allocator: std.mem.Allocator) ?[]u8 {
        const self: *McpManage = @ptrCast(@alignCast(context));
        var answer = callBack(self.server, .mcp_manage, self.handle, rpc.McpManageCall{ .list = .{} }, null) orelse return null;
        defer answer.deinit();
        const bytes = switch (answer.value) {
            .list => |value| value orelse return null,
            .answer => return null,
        };
        return allocator.dupe(u8, bytes) catch null;
    }

    fn wake(context: *anyopaque) void {
        const self: *McpManage = @ptrCast(@alignCast(context));
        if (callBack(self.server, .mcp_manage_wake, self.handle, .{}, null)) |answer| {
            var value = answer;
            value.deinit();
        }
    }
};

/// The ManageScheduledTasks capability a Run is given, standing in for the
/// Host's: each call goes to the UI half, which queues it for its main
/// thread; the answer comes back as `answer_scheduled_tasks`.
const ScheduledTasks = struct {
    server: *Server,
    handle: u64,

    fn input(self: *ScheduledTasks, task_id: u64) contract.ScheduledTasksInput {
        return .{
            .context = self,
            .allocator = self.server.allocator,
            .task_id = task_id,
            .submit_fn = submit,
        };
    }

    fn submit(
        context: *anyopaque,
        run: contract.scheduled_tasks.RunIdentity,
        submission: contract.scheduled_tasks.Submission,
    ) contract.scheduled_tasks.Submitted {
        const self: *ScheduledTasks = @ptrCast(@alignCast(context));
        const answer = callBack(self.server, .scheduled_tasks, self.handle, .{
            .task_id = run.task_id,
            .run_id = run.run_id,
            .generation = run.generation,
            .request_id = submission.request_id,
            .arguments = submission.arguments.bytes,
        }, null) orelse return .unavailable;
        var value = answer;
        defer value.deinit();
        // Queued, the call is the Host's now, as its own copy; this one is
        // released here, since the caller no longer holds it.
        if (value.value == .queued) {
            var sent = submission.arguments;
            sent.deinit();
        }
        return value.value;
    }
};

/// The ManageMemory capability a Run is given, standing in for the Host's:
/// each call goes to the UI half, which queues it for its main thread; the
/// answer comes back as `answer_memory`.
const Memory = struct {
    server: *Server,
    handle: u64,

    fn input(self: *Memory, task_id: u64) contract.ManageMemoryInput {
        return .{
            .context = self,
            .allocator = self.server.allocator,
            .task_id = task_id,
            .submit_fn = submit,
        };
    }

    fn submit(
        context: *anyopaque,
        run: contract.manage_memory.RunIdentity,
        submission: contract.manage_memory.Submission,
    ) contract.manage_memory.Submitted {
        const self: *Memory = @ptrCast(@alignCast(context));
        const answer = callBack(self.server, .memory, self.handle, .{
            .task_id = run.task_id,
            .run_id = run.run_id,
            .generation = run.generation,
            .request_id = submission.request_id,
            .arguments = submission.arguments.bytes,
        }, null) orelse return .unavailable;
        var value = answer;
        defer value.deinit();
        // Queued, the call is the Host's now, as its own copy; this one is
        // released here, since the caller no longer holds it.
        if (value.value == .queued) {
            var sent = submission.arguments;
            sent.deinit();
        }
        return value.value;
    }
};

/// Every Session this half has opened.
///
/// Request threads use it concurrently, so it has one lock, and nothing
/// outside this struct sees the map. An entry is freed only when it has been
/// removed and no thread is still using it.
const Registry = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    entries: std.AutoHashMapUnmanaged(u64, *Entry) = .empty,
    next: u64 = 0,

    fn add(self: *Registry, half: *Server, route_id: u64, task_id: u64, session: contract.port.SessionPort) std.mem.Allocator.Error!u64 {
        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        entry.* = .{ .route_id = route_id, .task_id = task_id, .session = session };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        self.next += 1;
        entry.mcp_manage = .{ .server = half, .handle = self.next };
        entry.scheduled_tasks = .{ .server = half, .handle = self.next };
        entry.memory = .{ .server = half, .handle = self.next };
        self.entries.putAssumeCapacity(self.next, entry);
        return self.next;
    }

    fn acquire(self: *Registry, handle: u64) ?*Entry {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = self.entries.get(handle) orelse return null;
        entry.uses += 1;
        return entry;
    }

    fn release(self: *Registry, entry: *Entry) void {
        self.mutex.lockUncancelable(self.io);
        std.debug.assert(entry.uses > 0);
        entry.uses -= 1;
        const free = entry.removed and entry.uses == 0;
        self.mutex.unlock(self.io);
        if (free) self.destroy(entry);
    }

    /// Takes the handle out of use. The entry lives until its last user is
    /// done, so a thread still inside a call on it never reads freed memory.
    fn remove(self: *Registry, handle: u64) void {
        self.mutex.lockUncancelable(self.io);
        const entry = self.entries.fetchRemove(handle) orelse {
            self.mutex.unlock(self.io);
            return;
        };
        entry.value.removed = true;
        const free = entry.value.uses == 0;
        self.mutex.unlock(self.io);
        if (free) self.destroy(entry.value);
    }

    fn destroy(self: *Registry, entry: *Entry) void {
        entry.runs.deinit(self.allocator);
        var effects = entry.effects.valueIterator();
        while (effects.next()) |value| value.*.destroy();
        entry.effects.deinit(self.allocator);
        self.allocator.destroy(entry);
    }

    fn putEffects(self: *Registry, entry: *Entry, run_id: u64, effects: *RunEffects) std.mem.Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try entry.effects.put(self.allocator, run_id, effects);
    }

    /// The Run is over, or will never start: its stand-ins go.
    fn dropEffects(self: *Registry, entry: *Entry, run_id: u64) void {
        self.mutex.lockUncancelable(self.io);
        const removed = entry.effects.fetchRemove(run_id);
        self.mutex.unlock(self.io);
        if (removed) |value| value.value.destroy();
    }

    fn reserveRun(self: *Registry, entry: *Entry) std.mem.Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try entry.runs.ensureUnusedCapacity(self.allocator, 1);
    }

    fn putRun(self: *Registry, entry: *Entry, run: contract.port.RunPort) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        entry.runs.putAssumeCapacity(run.run_id, run);
        if (entry.control == null) entry.control = run.control();
    }

    fn takeRun(self: *Registry, entry: *Entry, run_id: u64) ?contract.port.RunPort {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const removed = entry.runs.fetchRemove(run_id) orelse return null;
        return removed.value;
    }

    fn controlOf(self: *Registry, entry: *Entry) ?contract.port.RunControl {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return entry.control;
    }
};

/// Leases by the name this half gave them. Names are never reused, so a name
/// the UI half still holds after letting go of it resolves to nothing.
const Leases = struct {
    // A request can still be borrowing a lease, or about to register one,
    // after the reader sees EOF. Hold shared access across the Runtime call.
    calls: std.Io.RwLock = .init,
    closed: bool = false,
    mutex: std.Io.Mutex = .init,
    entries: std.AutoHashMapUnmanaged(u64, *contract.CatalogLease) = .empty,
    next: u64 = 0,

    fn beginCall(self: *Leases, io: std.Io) bool {
        self.calls.lockSharedUncancelable(io);
        if (!self.closed) return true;
        self.calls.unlockShared(io);
        return false;
    }

    fn close(self: *Leases, half: *Server) void {
        self.calls.lockUncancelable(half.io);
        self.closed = true;
        self.calls.unlock(half.io);

        var leases = self.entries.valueIterator();
        while (leases.next()) |lease| {
            half.runtime.port.releaseSkillCatalog(lease.*) catch |err| {
                if (half.log_sink) |sink| sink.record(.warn, .@"execution.catalog_release_failed", .{ .reason = err, .origin = .internal });
            };
        }
        self.entries.deinit(half.allocator);
    }

    fn add(self: *Leases, half: *Server, lease: *contract.CatalogLease) std.mem.Allocator.Error!u64 {
        self.mutex.lockUncancelable(half.io);
        defer self.mutex.unlock(half.io);
        try self.entries.ensureUnusedCapacity(half.allocator, 1);
        self.next += 1;
        self.entries.putAssumeCapacity(self.next, lease);
        return self.next;
    }

    fn get(self: *Leases, half: *Server, id: u64) ?*contract.CatalogLease {
        self.mutex.lockUncancelable(half.io);
        defer self.mutex.unlock(half.io);
        return self.entries.get(id);
    }

    fn take(self: *Leases, half: *Server, id: u64) ?*contract.CatalogLease {
        self.mutex.lockUncancelable(half.io);
        defer self.mutex.unlock(half.io);
        const removed = self.entries.fetchRemove(id) orelse return null;
        return removed.value;
    }
};

/// The lease a request names, which the UI half was given by this half. A
/// name it never gave is a peer that is not the UI half it serves.
fn resolveLease(self: *Server, id: ?u64) ?*contract.CatalogLease {
    const name = id orelse return null;
    return self.leases.get(self, name) orelse self.fail(.protocol_violation);
}

// ---------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------

fn deliver(context: ?*anyopaque, kind: agent_link.Kind, correlation: u64, bytes: []const u8) channel.Flow {
    const self: *Server = @ptrCast(@alignCast(context.?));
    switch (kind) {
        .request => {
            const owned = self.copy(.receive_copy, bytes);
            startCall(self, correlation, owned).detach();
            return .ok;
        },
        .response => {
            self.callbacks.deposit(correlation, self.copy(.receive_copy, bytes));
            return .ok;
        },
        .control => {
            var arena_storage: [64]u8 = undefined;
            var fixed = std.heap.FixedBufferAllocator.init(&arena_storage);
            const value = payload.decodeExact(rpc.Control, fixed.allocator(), bytes) catch {
                self.violated.store(true, .release);
                return .stop;
            };
            switch (value) {
                .credit => |credit| {
                    self.forward_mutex.lockUncancelable(self.io);
                    // Totals only grow; an older frame arriving late changes
                    // nothing.
                    self.granted.count = @max(self.granted.count, credit.count);
                    self.granted.bytes = @max(self.granted.bytes, credit.bytes);
                    self.forward_signal = true;
                    self.forward_condition.signal(self.io);
                    self.forward_mutex.unlock(self.io);
                },
                .ping => |number| {
                    sendControl(self, .{ .pong = number });
                    // The pings are this half's clock: a shortage that has
                    // gone quiet is summed up here.
                    self.shortage.poll();
                },
                .pong, .cancel, .resource_failure, .start_refused => {
                    self.violated.store(true, .release);
                    return .stop;
                },
            }
            return .ok;
        },
        else => {
            self.violated.store(true, .release);
            return .stop;
        },
    }
}

/// The request's own thread. Its stack is reserved, not committed, so the
/// start costs the system a page or so; a start refused for want of room is
/// waited out.
fn startCall(self: *Server, correlation: u64, bytes: []u8) std.Thread {
    while (true) {
        const refused = if (self.refuse_call_thread) |refuse| refuse() else false;
        return (if (refused)
            error.SystemResources
        else
            thread_start.spawn(.{ .stack_size = call_stack_bytes }, answerRequest, .{ self, correlation, bytes })) catch |err| {
            if (!agent_link.shortage.recoverable(err)) self.fail(.resource_unavailable);
            self.waitOrExit(.call_thread);
            continue;
        };
    }
}

fn answerRequest(self: *Server, correlation: u64, bytes: []u8) void {
    defer {
        std.crypto.secureZero(u8, bytes);
        self.allocator.free(bytes);
    }
    const received = rpc.decodeRequestHeader(bytes) catch self.fail(.protocol_violation);
    switch (received.method) {
        inline else => |method| dispatch(self, method, correlation, received.handle, received.body),
    }
}

// ---------------------------------------------------------------------------
// Answering
// ---------------------------------------------------------------------------

/// A Session's own failure travels as its number; anything else is this
/// side unable to go on.
fn reply(self: *Server, comptime method: rpc.Method, result: anytype) []u8 {
    const R = rpc.Response(method);
    while (true) {
        const bytes = if (@typeInfo(@TypeOf(result)) == .error_union)
            (if (result) |value| rpc.encodeOk(method, self.allocator, value) else |err| rpc.encodeError(self.allocator, err))
        else
            rpc.encodeOk(method, self.allocator, @as(R, result));
        return bytes catch {
            self.waitOrExit(.encode);
            continue;
        };
    }
}

fn replyError(self: *Server, err: agent_link.error_code.LinkError) []u8 {
    while (true) return rpc.encodeError(self.allocator, err) catch {
        self.waitOrExit(.encode);
        continue;
    };
}

fn send(self: *Server, correlation: u64, bytes: []u8) void {
    defer {
        std.crypto.secureZero(u8, bytes);
        self.allocator.free(bytes);
    }
    const submitted = self.outbound.submitWaiting(.response, correlation, bytes) catch self.fail(.resource_unavailable);
    // `.closed` is the link already ending; the process ends with it.
    _ = submitted;
}

fn deferReply(self: *Server, item: Deferred) void {
    self.forward_mutex.lockUncancelable(self.io);
    defer self.forward_mutex.unlock(self.io);
    while (true) {
        self.deferred.append(self.allocator, item) catch {
            // Not holding the forwarder up while this waits.
            self.forward_mutex.unlock(self.io);
            self.waitOrExit(.bookkeeping);
            self.forward_mutex.lockUncancelable(self.io);
            continue;
        };
        break;
    }
    self.forward_signal = true;
    self.forward_condition.signal(self.io);
}

fn dispatch(
    self: *Server,
    comptime method: rpc.Method,
    correlation: u64,
    handle: u64,
    body: []const u8,
) void {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = decoded: while (true) {
        break :decoded rpc.decodeRequest(method, arena, body) catch |err| switch (err) {
            error.OutOfMemory => {
                self.waitOrExit(.decode);
                continue :decoded;
            },
            else => self.fail(.protocol_violation),
        };
    };

    if (comptime !method.namesSession()) {
        const bytes = answerRuntime(self, method, handle, request, arena);
        return send(self, correlation, bytes);
    }

    // A handle this half never issued, or one already released, is a peer
    // that is not the UI half this process was started by.
    const entry = self.registry.acquire(handle) orelse self.fail(.protocol_violation);
    defer self.registry.release(entry);
    if (comptime method == .pending_observation) {
        const observation = entry.session.pendingObservation();
        if (observation.ui == null) return send(self, correlation, reply(self, method, observation));
        return deferReply(self, .{ .route_id = entry.route_id, .correlation = correlation, .result = .{ .pending = observation } });
    }
    const bytes = answerSession(self, method, handle, entry, request, arena);
    if (comptime method.isTerminal())
        deferReply(self, .{ .route_id = entry.route_id, .correlation = correlation, .result = .{ .terminal = bytes } })
    else
        send(self, correlation, bytes);
}

fn answerRuntime(self: *Server, comptime method: rpc.Method, handle: u64, request: rpc.Request(method), arena: std.mem.Allocator) []u8 {
    const uses_lease = switch (method) {
        .query_skill_catalog, .release_skill_catalog => true,
        .create_session => request.skill_catalog != null,
        .restore_session => request.session.skill_catalog != null,
        else => false,
    };
    if (uses_lease and !self.leases.beginCall(self.io)) return replyError(self, error.RuntimeShuttingDown);
    defer if (uses_lease) self.leases.calls.unlockShared(self.io);
    const runtime = self.runtime.port;
    switch (method) {
        .release_skill_catalog => {
            const lease = self.leases.take(self, handle) orelse self.fail(.protocol_violation);
            runtime.releaseSkillCatalog(lease) catch |err| return replyError(self, err);
            return reply(self, method, {});
        },
        .create_session => {
            var opened = self.need(.bookkeeping, rpc.openOptionsFromWire, .{ request, resolveLease(self, request.skill_catalog), self.allocator });
            defer opened.deinit();
            const route = runtime.createSessionRoute(opened.options) catch |err| return replyError(self, err);
            const id = self.need(.bookkeeping, Registry.add, .{ &self.registry, self, route.id, request.task_id, route.session });
            return reply(self, method, rpc.SessionRoute{ .route_id = route.id, .handle = id });
        },
        .restore_session => {
            var source: MemorySource = .{ .bytes = request.source.bytes, .end = request.source.end };
            var opened = self.need(.bookkeeping, rpc.openOptionsFromWire, .{ request.session, resolveLease(self, request.session.skill_catalog), self.allocator });
            defer opened.deinit();
            const options: contract.surface.SessionRestoreOptions = .{
                .session = opened.options,
                .checkpoint_limits = request.checkpoint_limits,
                .source = source.source(),
                .expectation = request.expectation.into(),
            };
            const route = runtime.restoreSessionRoute(options) catch |err| return replyError(self, err);
            const id = self.need(.bookkeeping, Registry.add, .{ &self.registry, self, route.id, request.session.task_id, route.session });
            return reply(self, method, rpc.SessionRestoreRoute{ .route_id = route.id, .handle = id, .report = route.report });
        },
        .request_run_termination => return reply(self, method, runtime.requestRunTermination(request.session_id, request.run_id, request.signal)),
        .restore_admission => return reply(self, method, runtime.restoreAdmission(request.releasing_route_id)),
        .shared_rename => return reply(self, method, runtime.changeSaved(request.target, .{ .rename = request.rename })),
        .shared_set_archived => return reply(self, method, runtime.changeSaved(request.target, .{ .set_archived = request.archived })),
        .shared_delete => return reply(self, method, runtime.changeSaved(request.target, .{ .delete = request.expected })),
        .shared_poll_handoff => {
            const polled = runtime.pollHandoffs(request.route_ids, arena) catch |err| return replyError(self, err);
            return reply(self, method, polled);
        },
        .activate_mcp => {
            const outcome = runtime.activateMcp() catch |err| return replyError(self, err);
            return replyActivation(self, method, outcome, arena);
        },
        .create_mcp_admission_selection => {
            const activation = self.need(.bookkeeping, mcp_catalog.activationFromWire, .{ self.allocator, self.io, request.activation });
            defer activation.deinit();
            const selection = runtime.createMcpAdmissionSelection(activation, request.allowlists) catch |err|
                return replyError(self, err);
            defer if (selection) |value| value.deinit();
            const wire_selection = if (selection) |value|
                self.need(.encode, mcp_catalog.selectionToWire, .{ value, arena })
            else
                null;
            return reply(self, method, wire_selection);
        },
        .apply_mcp_configuration => return applyMcp(self, request, arena),
        .query_skill_catalog => {
            var acquisition = runtime.querySkillCatalog(.{
                .canonical_user_home = request.canonical_user_home,
                .target = request.target,
                .additional_sources = request.additional_sources,
                .default_source_priority = request.default_source_priority,
            }) catch |err| return replyError(self, err);
            defer acquisition.deinitProjection();
            const id = self.need(.bookkeeping, Leases.add, .{ &self.leases, self, acquisition.lease });
            const projection = acquisition.projection;
            return reply(self, method, rpc.SkillAcquisition{
                .lease = id,
                .revision = projection.revision,
                .health = projection.health,
                .skills = projection.skills,
                .issues = projection.issues,
            });
        },
        .shared_occupancy => return reply(self, method, runtime.lookAtShared(arena, request)),
        .shared_read_messages => return reply(self, method, runtime.readShared(arena, request)),
        .shared_request_handoff => return reply(self, method, runtime.requestSharedHandoff(arena, request)),
        .probe_mcp => {
            var input = self.retry(.bookkeeping, standInMembership, .{ self, request, true }) catch |err| switch (err) {
                error.OutOfMemory => unreachable, // waited out, or the process is gone
                error.InvalidConfig => return replyError(self, error.McpConfigurationApplyFailed),
            };
            defer input.deinit();
            const outcome = runtime.probeMcp(&input) catch |err| return replyError(self, err);
            return replyActivation(self, method, outcome, arena);
        },
        else => comptime unreachable,
    }
}

fn replyActivation(
    self: *Server,
    comptime method: rpc.Method,
    outcome: contract.surface.McpActivationOutcome,
    arena: std.mem.Allocator,
) []u8 {
    defer if (outcome == .activated) outcome.activated.deinit();
    const value = self.need(.encode, rpc.activationOutcomeToWire, .{ outcome, arena });
    return reply(self, method, value);
}

/// An input whose members reach their servers through the UI half. With
/// `all`, every member is new; otherwise only those the Runtime's applied
/// configuration does not already hold with the same transport.
fn standInMembership(self: *Server, request: rpc.McpMembership, all: bool) (std.mem.Allocator.Error || mcp_runtime.Error)!mcp_runtime.Input {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var inputs: std.ArrayList(mcp_runtime.ServerInput) = .empty;
    var owners: std.ArrayList(*mcp_connector.TransportOwner) = .empty;
    errdefer for (owners.items) |owner| owner.deinit();
    for (request.members) |member| {
        if (!all) {
            self.mcp_mutex.lockUncancelable(self.io);
            const held = self.mcp_members.get(member.descriptor.id);
            self.mcp_mutex.unlock(self.io);
            if (held == member.transport) continue;
        }
        const owner = try arena.create(mcp_connector.TransportOwner);
        owner.* = try RemoteTransport.create(self, member.transport);
        try owners.append(arena, owner);
        try inputs.append(arena, member.descriptor.input(owner));
    }
    // Input construction takes every owner or none.
    const input = try mcp_runtime.Input.init(self.allocator, request.generation, inputs.items);
    owners.clearRetainingCapacity();
    return input;
}

fn allocIds(arena: std.mem.Allocator, count: usize) std.mem.Allocator.Error![][]const u8 {
    return arena.alloc([]const u8, count);
}

fn applyMcp(self: *Server, request: rpc.McpMembership, arena: std.mem.Allocator) []u8 {
    const runtime = self.runtime.port;
    var additions = self.retry(.bookkeeping, standInMembership, .{ self, request, false }) catch |err| switch (err) {
        error.OutOfMemory => unreachable, // waited out, or the process is gone
        error.InvalidConfig => return replyError(self, error.McpConfigurationApplyFailed),
    };
    defer additions.deinit();
    const ids = self.need(.bookkeeping, allocIds, .{ arena, request.members.len });
    for (request.members, ids) |member, *id| id.* = member.descriptor.id;
    var input = runtime.prepareMcpMembership(request.generation, &additions, ids) catch |err|
        return replyError(self, err);
    defer input.deinit();
    const outcome = runtime.applyMcpConfiguration(&input) catch |err| return replyError(self, err);
    if (outcome == .applied) {
        // What the Runtime now holds, by server.
        var next: std.StringHashMapUnmanaged(u64) = .empty;
        for (request.members) |member| {
            const id = self.copy(.bookkeeping, member.descriptor.id);
            while (true) {
                next.put(self.allocator, id, member.transport) catch {
                    self.waitOrExit(.bookkeeping);
                    continue;
                };
                break;
            }
        }
        self.mcp_mutex.lockUncancelable(self.io);
        var previous = self.mcp_members;
        self.mcp_members = next;
        self.mcp_mutex.unlock(self.io);
        var keys = previous.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        previous.deinit(self.allocator);
    }
    return reply(self, .apply_mcp_configuration, outcome);
}

fn answerSession(
    self: *Server,
    comptime method: rpc.Method,
    handle: u64,
    entry: *Entry,
    request: rpc.Request(method),
    arena: std.mem.Allocator,
) []u8 {
    const uses_lease = method == .refresh_skill_catalog or method == .skill_policy_matches;
    if (uses_lease and !self.leases.beginCall(self.io)) return replyError(self, error.RuntimeShuttingDown);
    defer if (uses_lease) self.leases.calls.unlockShared(self.io);
    const session = entry.session;
    return switch (method) {
        .release_closed_session => released: {
            self.runtime.port.releaseClosedSession(session) catch |err|
                break :released replyError(self, err);
            self.registry.remove(handle);
            break :released reply(self, method, {});
        },
        .stop_event_delivery => stopped: {
            session.stopEventDelivery();
            break :stopped reply(self, method, {});
        },
        .close => reply(self, method, shapes.CloseOutcome.from(session.closeOutcome(request.interruption))),
        .clear_skill_policy => reply(self, method, session.clearSkillPolicy()),
        .set_model => reply(self, method, session.setModel(request.model)),
        .set_reasoning_effort => reply(self, method, session.setReasoningEffort(request.effort)),
        .shared_answer_handoff => reply(self, method, session.answerHandoff(request.answer)),
        .snapshot => reply(self, method, session.snapshot()),
        .update_permission_mode => reply(self, method, session.updatePermissionMode(request.expected, request.target)),
        .conversation_bounds => reply(self, method, session.conversationBounds()),
        .rewind_to_user_message => reply(self, method, if (request.prepared_run_id != 0) session.rewindForPreparedRun(request.prepared_run_id, request.position) else session.rewindToUserMessage(request.position)),
        .confirm_synced => reply(self, method, session.confirmSynced(request.content_id)),
        .saved_turns => reply(self, method, session.savedTurns(arena, request.session_id, request.from)),
        .set_instructions => reply(self, method, session.setInstructions(request)),
        .update_credential => reply(self, method, session.updateCredential(request.credential)),
        .request_termination => reply(self, method, session.requestTermination(request.run_id, request.signal)),
        .prepare_run => prepared: {
            const mcp_manage: ?contract.McpManageInput = if (request.mcp_manage) |value|
                entry.mcp_manage.input(value.task_id)
            else
                null;
            const scheduled_tasks: ?contract.ScheduledTasksInput = if (request.scheduled_tasks) |value|
                entry.scheduled_tasks.input(value.task_id)
            else
                null;
            const memory: ?contract.ManageMemoryInput = if (request.memory) |value|
                entry.memory.input(value.task_id)
            else
                null;
            if (request.image == null and request.video == null and request.audio == null and !request.delivery and request.vision == null and !request.office and !request.knowledge) {
                break :prepared reply(self, method, if (mcp_manage != null or scheduled_tasks != null or memory != null)
                    session.prepareRunWithSchedule(request.input, null, null, mcp_manage, null, null, null, null, scheduled_tasks, memory, null)
                else
                    session.prepareRun(request.input));
            }
            const effects = self.need(.bookkeeping, RunEffects.create, .{ self, entry, request.image, request.video, request.audio, request.vision });
            const run_id = session.prepareRunWithSchedule(
                request.input,
                if (request.image != null) effects.imageInput() else null,
                if (request.delivery) effects.deliveryInput() else null,
                mcp_manage,
                if (request.video != null) effects.jobInput(.video) else null,
                if (request.audio != null) effects.jobInput(.audio) else null,
                if (request.vision != null) effects.visionInput() else null,
                if (request.office) .{ .context = effects, .read_fn = RunEffects.readOffice } else null,
                scheduled_tasks,
                memory,
                if (request.knowledge) .{ .context = effects, .search_fn = RunEffects.searchKnowledge } else null,
            ) catch |err| {
                effects.destroy();
                break :prepared replyError(self, err);
            };
            effects.run_id = run_id;
            self.need(.bookkeeping, Registry.putEffects, .{ &self.registry, entry, run_id, effects });
            break :prepared reply(self, method, run_id);
        },
        .cancel_prepared_run => cancelled: {
            session.cancelPreparedRun(request.run_id) catch |err| break :cancelled replyError(self, err);
            self.registry.dropEffects(entry, request.run_id);
            break :cancelled reply(self, method, {});
        },
        .prepare_compact => reply(self, method, session.prepareCompact()),
        .cancel_prepared_compact => reply(self, method, session.cancelPreparedCompact(request.operation_id)),
        .request_compact_cancellation => reply(self, method, session.requestCompactCancellation(request.operation_id, request.interruption)),
        .respond_permission => reply(self, method, session.respondPermission(request.run_id, request.request_id, request.choice)),
        .release_ui_unanswered => reply(self, method, session.releaseUiUnanswered(request.run_id, request.request_id)),
        .cancel_ui_request => reply(self, method, session.cancelUiRequest(request.run_id, request.request_id)),
        .answer_scheduled_tasks => reply(self, method, session.answerScheduledTasks(request.run_id, request.request_id, request.succeeded, request.bytes)),
        .answer_memory => reply(self, method, session.answerMemory(request.run_id, request.request_id, request.succeeded, request.bytes)),
        .fail_ui_request_identity_contract => reply(self, method, session.failUiRequestIdentityContract(request.run_id)),
        .answer_python_runtime => reply(self, method, session.answerPythonRuntime(request.run_id, request.request_id, request.outcome)),
        .pending_observation => unreachable, // answered on the forwarder
        .capture_restore_inputs => captured: {
            var inputs = session.captureRestoreInputs() catch |err| break :captured replyError(self, err);
            defer inputs.release() catch {};
            break :captured reply(self, method, rpc.RestoreInputs{
                .skill = if (inputs.skill) |skill|
                    (inputs.agent.borrowSkillRestoreInputs(skill) orelse self.fail(.resource_unavailable)).policy.granted_skill_ids
                else
                    null,
                .permission_mode = inputs.permission_mode,
                .shell_policy = inputs.shell_policy,
            });
        },
        .refresh_skill_catalog => reply(self, method, session.refreshSkillCatalog(
            resolveLease(self, request.lease).?,
            request.policy,
        )),
        .skill_policy_matches => reply(self, method, session.skillPolicyMatches(
            resolveLease(self, request.lease).?,
            request.policy,
        )),
        .update_mcp_selection => updated: {
            // The copy carries the owner and generation the UI half was
            // given; the Runtime checks both before AgentCore sees it.
            const selection = if (request.selection) |wire_selection|
                self.need(.bookkeeping, mcp_catalog.selectionFromWire, .{ self.allocator, wire_selection })
            else
                null;
            defer if (selection) |value| value.deinit();
            break :updated reply(self, method, session.updateMcpSelection(selection));
        },
        .copy_pending_ui_request => copied: {
            const value = session.copyPendingUiRequest(arena) catch |err|
                break :copied replyError(self, err);
            break :copied reply(self, method, shapes.PendingUiRequest.from(&value));
        },
        .begin_run => begun: {
            // Room first: a begun Run must be kept until it is executed, and
            // it cannot be handed back.
            self.need(.bookkeeping, Registry.reserveRun, .{ &self.registry, entry });
            switch (session.beginRunOutcome(request.run_id)) {
                .run => |run| {
                    self.registry.putRun(entry, run);
                    break :begun reply(self, method, rpc.BeginRun{ .run = .{
                        .run_id = run.run_id,
                        .generation = run.generation,
                    } });
                },
                .failure => |failure| break :begun reply(self, method, rpc.BeginRun{
                    .failure = shapes.BeginRunFailure.from(failure),
                }),
            }
        },
        .execute_prepared_compact => compacted: {
            var result = session.executePreparedCompact(request.operation_id) catch |err|
                break :compacted replyError(self, err);
            defer result.deinit();
            break :compacted reply(self, method, shapes.CompactTerminalResult.from(&result));
        },
        .export_checkpoint => exported: {
            var sink: MemorySink = .{ .allocator = self.allocator, .shortage = &self.shortage };
            defer sink.deinit();
            var outcome = session.exportCheckpoint(
                request.limits,
                sink.sink(),
                request.expected_last_run_id,
                request.expected_last_compact_id,
                request.expected_model,
            ) catch |err| break :exported replyError(self, err);
            defer outcome.deinit();
            if (sink.failed) self.fail(.resource_unavailable);
            break :exported reply(self, method, rpc.ExportResponse{
                .outcome = rpc.outcomeToWire(&outcome),
                .bytes = if (outcome == .success) sink.bytes.items else "",
            });
        },
        .run_execute => executed: {
            var run = self.registry.takeRun(entry, request.run_id) orelse self.fail(.protocol_violation);
            if (run.generation != request.generation) self.fail(.protocol_violation);
            const claim = if (self.run_breadcrumbs) |crumbs| crumbs.begin_fn(entry.task_id, request.run_id) else 0;
            var result = run.execute();
            if (self.run_breadcrumbs) |crumbs| crumbs.finish_fn(claim, entry.task_id, request.run_id);
            run.deinit();
            defer result.deinit();
            self.registry.dropEffects(entry, request.run_id);
            break :executed reply(self, method, shapes.TerminalResult.from(&result));
        },
        .run_submit_input => submitted: {
            const control = self.registry.controlOf(entry) orelse self.fail(.protocol_violation);
            break :submitted reply(self, method, control.vtable.?.submit_input(
                control.context,
                request.run_id,
                request.generation,
                request.input_id,
                request.text,
            ));
        },
        .run_update_permission_mode => updated: {
            const control = self.registry.controlOf(entry) orelse break :updated reply(self, method, .busy);
            break :updated reply(self, method, control.vtable.?.update_permission_mode(control.context, request.run_id, request.generation, request.target));
        },
        .run_input_observation => observed: {
            const control = self.registry.controlOf(entry) orelse self.fail(.protocol_violation);
            break :observed reply(self, method, control.vtable.?.input_observation(
                control.context,
                request.run_id,
                request.generation,
            ));
        },
        .run_request_termination => terminated: {
            const control = self.registry.controlOf(entry) orelse self.fail(.protocol_violation);
            break :terminated reply(self, method, control.vtable.?.request_termination(
                control.context,
                request.run_id,
                request.generation,
                request.signal,
            ));
        },
        .create_session,
        .restore_session,
        .request_run_termination,
        .restore_admission,
        .shared_poll_handoff,
        .activate_mcp,
        .create_mcp_admission_selection,
        .apply_mcp_configuration,
        .probe_mcp,
        .query_skill_catalog,
        .release_skill_catalog,
        .shared_rename,
        .shared_set_archived,
        .shared_delete,
        .shared_occupancy,
        .shared_read_messages,
        .shared_request_handoff,
        => comptime unreachable,
    };
}

/// An export's bytes, kept here until the response carries them. Room
/// refused for a chunk is waited out where the chunk is written, so an
/// export is never run twice.
const MemorySink = struct {
    allocator: std.mem.Allocator,
    shortage: ?*Shortage = null,
    bytes: std.ArrayList(u8) = .empty,
    failed: bool = false,

    fn sink(self: *MemorySink) checkpoint.Sink {
        return .{ .context = self, .write_fn = write };
    }

    fn write(context: ?*anyopaque, chunk: []const u8) checkpoint.SinkWriteResult {
        const self: *MemorySink = @ptrCast(@alignCast(context.?));
        while (true) {
            self.bytes.appendSlice(self.allocator, chunk) catch {
                if (agent_link.shortage.waitOut(self.shortage, .bookkeeping)) continue;
                self.failed = true;
                return .io_failed;
            };
            return .ok;
        }
    }

    fn deinit(self: *MemorySink) void {
        std.crypto.secureZero(u8, self.bytes.items);
        self.bytes.deinit(self.allocator);
    }
};

/// A restore's bytes, replayed as the caller's source returned them: the
/// bytes, then whatever its last read said.
const MemorySource = struct {
    bytes: []const u8,
    end: checkpoint_restore.SourceReadResult,
    offset: usize = 0,

    fn source(self: *MemorySource) checkpoint_restore.Source {
        return .{ .context = self, .read_fn = read };
    }

    fn read(context: ?*anyopaque, buffer: []u8) checkpoint_restore.SourceReadResult {
        const self: *MemorySource = @ptrCast(@alignCast(context.?));
        if (self.offset < self.bytes.len) {
            const count = @min(buffer.len, self.bytes.len - self.offset);
            @memcpy(buffer[0..count], self.bytes[self.offset..][0..count]);
            self.offset += count;
            return .{ .bytes = count };
        }
        return self.end;
    }
};

// ---------------------------------------------------------------------------
// Calling back
// ---------------------------------------------------------------------------

/// Puts a resource failure on the link as its last frame: encoded on the
/// stack and kept by value in the slot the queue keeps for it, so it
/// allocates nothing and waits for nothing. False when the link can no
/// longer take it.
fn reportResourceFailure(outbound: *channel.Outbound, headroom: ?commit_headroom.Headroom) bool {
    var bytes: [channel.max_control_payload_bytes]u8 = undefined;
    const written = payload.encode(rpc.Control, .{ .resource_failure = .{
        .available_bytes = if (headroom) |value| value.available_bytes else null,
        .limit_bytes = if (headroom) |value| value.limit_bytes else null,
    } }, &bytes);
    return outbound.queueFinal(bytes[0..written]);
}

comptime {
    const largest: rpc.Control = .{ .resource_failure = .{
        .available_bytes = std.math.maxInt(u64),
        .limit_bytes = std.math.maxInt(u64),
    } };
    if (payload.encodedSize(rpc.Control, largest) > channel.max_control_payload_bytes)
        @compileError("a resource failure must fit the link's last frame");
}

/// Never waits and never allocates. A pong goes in the heartbeat's own
/// slot, so it is never refused for room. A cancellation that does not fit
/// now is lost, which costs only time: the callback's answer still comes.
fn sendControl(self: *Server, value: rpc.Control) void {
    var bytes: [channel.max_control_payload_bytes]u8 = undefined;
    const written = payload.encode(rpc.Control, value, &bytes);
    _ = switch (value) {
        .pong => self.outbound.submitHeartbeat(bytes[0..written]),
        else => self.outbound.submitControl(0, bytes[0..written]),
    };
}

fn CallbackReply(comptime callback: rpc.Callback) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        bytes: []u8,
        value: rpc.Response(callback),
        allocator: std.mem.Allocator,

        fn deinit(self: *@This()) void {
            self.arena.deinit();
            std.crypto.secureZero(u8, self.bytes);
            self.allocator.free(self.bytes);
        }
    };
}

/// Tells the UI half once that the callback it is serving is no longer
/// wanted, when the thread waiting for it is told so by its own caller.
const Withdrawal = struct {
    server: *Server,
    correlation: u64,
    signal: Withdrawn,

    fn poll(context: ?*anyopaque) bool {
        const self: *Withdrawal = @ptrCast(@alignCast(context.?));
        if (!self.signal.poll_fn(self.signal.context)) return false;
        sendControl(self.server, .{ .cancel = self.correlation });
        return true;
    }
};

/// What says the caller of a callback no longer wants it: an MCP
/// cancellation, an HTTP one, or a delivery's flag, each read as it is.
const Withdrawn = struct {
    context: ?*const anyopaque,
    poll_fn: *const fn (?*const anyopaque) bool,

    fn mcp(cancellation: mcp_connector.Cancellation) Withdrawn {
        return .{ .context = cancellation.context, .poll_fn = cancellation.is_cancelled_fn };
    }

    fn http(cancellation: *const contract.http_transport.Cancellation) Withdrawn {
        return .{ .context = cancellation, .poll_fn = struct {
            fn poll(context: ?*const anyopaque) bool {
                const value: *const contract.http_transport.Cancellation = @ptrCast(@alignCast(context.?));
                return value.isRequested();
            }
        }.poll };
    }

    fn flag(value: *const std.atomic.Value(bool)) Withdrawn {
        return .{ .context = value, .poll_fn = struct {
            fn poll(context: ?*const anyopaque) bool {
                const set: *const std.atomic.Value(bool) = @ptrCast(@alignCast(context.?));
                return set.load(.acquire);
            }
        }.poll };
    }
};

/// Callback consumers that only need an answer or their existing fallback.
fn callBack(
    self: *Server,
    comptime callback: rpc.Callback,
    handle: u64,
    request: rpc.Request(callback),
    withdrawn: ?Withdrawn,
) ?CallbackReply(callback) {
    return callBackChecked(self, callback, handle, request, withdrawn) catch null;
}

fn callBackChecked(
    self: *Server,
    comptime callback: rpc.Callback,
    handle: u64,
    request: rpc.Request(callback),
    withdrawn: ?Withdrawn,
) error{ CallbackUnavailable, LinkClosed }!CallbackReply(callback) {
    return callBackTracked(self, callback, handle, request, withdrawn, null);
}

fn callBackTracked(
    self: *Server,
    comptime callback: rpc.Callback,
    handle: u64,
    request: rpc.Request(callback),
    withdrawn: ?Withdrawn,
    queued: ?*bool,
) error{ CallbackUnavailable, LinkClosed }!CallbackReply(callback) {
    const bytes = encoded: while (true) {
        break :encoded rpc.encodeRequest(callback, self.allocator, handle, request) catch {
            self.waitOrExit(.encode);
            continue :encoded;
        };
    };
    defer {
        std.crypto.secureZero(u8, bytes);
        self.allocator.free(bytes);
    }
    const correlation = self.callbacks.openWaiting() catch |err| return switch (err) {
        error.Closed => error.LinkClosed,
        error.CorrelationExhausted => error.CallbackUnavailable,
    };
    const submitted = self.outbound.submitWaiting(.request, correlation, bytes) catch self.fail(.resource_unavailable);
    if (submitted != .queued) {
        self.callbacks.discardUnsent(correlation);
        return if (submitted == .closed) error.LinkClosed else error.CallbackUnavailable;
    }
    if (queued) |sent| sent.* = true;
    var withdrawal: Withdrawal = undefined;
    const claimed = if (withdrawn) |value| watched: {
        withdrawal = .{ .server = self, .correlation = correlation, .signal = value };
        break :watched self.callbacks.claimWatching(correlation, .fromMilliseconds(cancellation_poll_ms), .{
            .context = &withdrawal,
            .poll_fn = Withdrawal.poll,
        });
    } else self.callbacks.claim(correlation);
    const response = switch (claimed) {
        .link_closed => return error.LinkClosed,
        .response => |value| value,
    };
    var result: CallbackReply(callback) = .{
        .arena = .init(self.allocator),
        .bytes = response,
        .value = undefined,
        .allocator = self.allocator,
    };
    const answer = decoded: while (true) {
        break :decoded rpc.decodeResponse(callback, result.arena.allocator(), response) catch |err| switch (err) {
            error.OutOfMemory => {
                self.waitOrExit(.decode);
                continue :decoded;
            },
            else => self.fail(.protocol_violation),
        };
    };
    result.value = switch (answer) {
        .ok => |value| value,
        // The UI half answers callbacks with data, never with an error.
        .err => self.fail(.protocol_violation),
    };
    return result;
}

/// An MCP transport whose exchanges the UI half performs, on the transport it
/// kept. AgentCore's connector drives this exactly as it drives the concrete
/// one; the UI half applies the secret scan, because that is where the
/// secrets are.
const RemoteTransport = struct {
    server: *Server,
    id: u64,

    const Connection = struct {
        transport: *RemoteTransport,
        id: u64,
    };

    fn create(half: *Server, id: u64) std.mem.Allocator.Error!mcp_connector.TransportOwner {
        const self = try half.allocator.create(RemoteTransport);
        self.* = .{ .server = half, .id = id };
        return .init(.{
            .context = self,
            .open_fn = open,
            .request_fn = request,
            .tool_request_fn = toolRequest,
            .notify_fn = notify,
            .close_fn = close,
            .connection_lost = .{ .context = self, .notify_fn = connectionLost },
        }, deinit);
    }

    /// The UI half holds the transport and the facts it keeps about it.
    fn connectionLost(context: *anyopaque) void {
        const self: *RemoteTransport = @ptrCast(@alignCast(context));
        if (callBack(self.server, .mcp_connection_lost, self.id, .{}, null)) |answer| {
            var value = answer;
            value.deinit();
        }
    }

    fn open(context: *anyopaque, purpose: mcp_connector.Purpose, era: mcp_connector.Era, timeout_ms: u32) mcp_connector.OpenOutcome {
        const self: *RemoteTransport = @ptrCast(@alignCast(context));
        var answer = callBack(self.server, .mcp_open, self.id, .{
            .purpose = purpose,
            .era = era,
            .timeout_ms = timeout_ms,
        }, null) orelse return .{ .failure = .child_exit };
        defer answer.deinit();
        return switch (answer.value) {
            .failure => |failure| .{ .failure = failure },
            .connection => |id| connection: {
                const connection = self.server.allocator.create(Connection) catch {
                    closeRemote(self.server, id);
                    break :connection .{ .failure = .fatal };
                };
                connection.* = .{ .transport = self, .id = id };
                break :connection .{ .connection = connection };
            },
        };
    }

    fn exchange(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        bytes: []const u8,
        timeout_ms: u32,
        cancellation: mcp_connector.Cancellation,
        tool: bool,
    ) mcp_connector.ExchangeOutcome {
        const connection: *Connection = @ptrCast(@alignCast(context));
        var answer = callBack(connection.transport.server, .mcp_request, connection.id, .{
            .bytes = bytes,
            .timeout_ms = timeout_ms,
            .tool = tool,
        }, .mcp(cancellation)) orelse return .{ .failure = .child_exit };
        defer answer.deinit();
        return switch (answer.value) {
            .failure => |failure| .{ .failure = failure },
            .response => |response| .{ .response = .{
                .http_status = response.http_status,
                .body = if (response.body.len == 0)
                    &.{}
                else
                    allocator.dupe(u8, response.body) catch return .{ .failure = .fatal },
            } },
        };
    }

    fn request(context: *anyopaque, allocator: std.mem.Allocator, bytes: []const u8, timeout_ms: u32, cancellation: mcp_connector.Cancellation) mcp_connector.ExchangeOutcome {
        return exchange(context, allocator, bytes, timeout_ms, cancellation, false);
    }

    fn toolRequest(context: *anyopaque, allocator: std.mem.Allocator, bytes: []const u8, timeout_ms: u32, cancellation: mcp_connector.Cancellation) mcp_connector.ExchangeOutcome {
        return exchange(context, allocator, bytes, timeout_ms, cancellation, true);
    }

    fn notify(context: *anyopaque, bytes: []const u8, timeout_ms: u32, cancellation: mcp_connector.Cancellation) ?mcp_connector.Failure {
        const connection: *Connection = @ptrCast(@alignCast(context));
        var answer = callBack(connection.transport.server, .mcp_notify, connection.id, .{
            .bytes = bytes,
            .timeout_ms = timeout_ms,
        }, .mcp(cancellation)) orelse return .child_exit;
        defer answer.deinit();
        return answer.value;
    }

    fn close(context: *anyopaque) void {
        const connection: *Connection = @ptrCast(@alignCast(context));
        const half = connection.transport.server;
        closeRemote(half, connection.id);
        half.allocator.destroy(connection);
    }

    fn closeRemote(half: *Server, id: u64) void {
        if (callBack(half, .mcp_close, id, .{}, null)) |answer| {
            var value = answer;
            value.deinit();
        }
    }

    fn deinit(context: *anyopaque) void {
        const self: *RemoteTransport = @ptrCast(@alignCast(context));
        const half = self.server;
        if (callBack(half, .mcp_release, self.id, .{}, null)) |answer| {
            var value = answer;
            value.deinit();
        }
        half.allocator.destroy(self);
    }
};

/// A prepared Run's file delivery and media effects, standing in for the
/// Host's: each call goes to the UI half, which holds the real ones for the
/// Run. The strings the Run borrows live here until it is over.
const RunEffects = struct {
    server: *Server,
    handle: u64,
    run_id: u64 = 0,
    arena: std.heap.ArenaAllocator,
    image: ?rpc.ImageRun = null,
    video: ?rpc.MediaJobRun = null,
    audio: ?rpc.MediaJobRun = null,
    vision: ?rpc.VisionRun = null,
    vision_side: Side = .{ .tool = .vision },
    image_side: Side = .{ .tool = .image },
    video_side: Side = .{ .tool = .video },
    audio_side: Side = .{ .tool = .audio },

    /// One tool's view, so a callback knows which tool's effect it is.
    const Side = struct {
        tool: rpc.MediaTool,
        effects: *RunEffects = undefined,
    };

    fn create(half: *Server, entry: *Entry, image: ?rpc.ImageRun, video: ?rpc.MediaJobRun, audio: ?rpc.MediaJobRun, vision: ?rpc.VisionRun) std.mem.Allocator.Error!*RunEffects {
        const self = try half.allocator.create(RunEffects);
        errdefer half.allocator.destroy(self);
        self.* = .{ .server = half, .handle = entry.mcp_manage.handle, .arena = .init(half.allocator) };
        errdefer self.arena.deinit();
        self.image_side.effects = self;
        self.video_side.effects = self;
        self.audio_side.effects = self;
        const arena = self.arena.allocator();
        self.vision_side.effects = self;
        if (vision) |v| self.vision = .{
            .target = .{
                .provider_id = try arena.dupe(u8, v.target.provider_id),
                .base_url = try arena.dupe(u8, v.target.base_url),
                .model = try arena.dupe(u8, v.target.model),
                .protocol = v.target.protocol,
            },
            .can_disable_reasoning = v.can_disable_reasoning,
        };
        if (image) |value| self.image = .{
            .endpoint = try arena.dupe(u8, value.endpoint),
            .source = try arena.dupe(u8, value.source),
            .model = try arena.dupe(u8, value.model),
            .credential = try arena.dupe(u8, value.credential),
            .renews_credential = value.renews_credential,
        };
        self.video = try copyJob(arena, video);
        self.audio = try copyJob(arena, audio);
        return self;
    }

    fn copyJob(arena: std.mem.Allocator, job: ?rpc.MediaJobRun) std.mem.Allocator.Error!?rpc.MediaJobRun {
        const value = job orelse return null;
        return .{
            .endpoint = try arena.dupe(u8, value.endpoint),
            .source = try arena.dupe(u8, value.source),
            .model = try arena.dupe(u8, value.model),
            .lengths = value.lengths,
        };
    }

    fn destroy(self: *RunEffects) void {
        if (self.image) |value| std.crypto.secureZero(u8, @constCast(value.credential));
        const allocator = self.server.allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn imageInput(self: *RunEffects) contract.surface.ImageGenerationRunInput {
        const value = self.image.?;
        return .{
            .binding = .{
                .endpoint = value.endpoint,
                .source = value.source,
                .model = value.model,
                .credential = value.credential,
                .credential_reader = if (value.renews_credential)
                    .{ .context = &self.image_side, .read_fn = readCredential }
                else
                    null,
                .output = .{ .context = self, .commit_fn = commitImage },
            },
            .transport = .{ .context = &self.image_side, .perform_fn = perform },
            .images = .{ .context = self, .read_fn = ReadImage(.image_read).read },
        };
    }

    fn jobInput(self: *RunEffects, tool: rpc.MediaJobTool) contract.MediaJobInput {
        const value, const side = switch (tool) {
            .video => .{ self.video.?, &self.video_side },
            .audio => .{ self.audio.?, &self.audio_side },
        };
        return .{
            .endpoint = value.endpoint,
            .source = value.source,
            .model = value.model,
            .lengths = value.lengths,
            .credential = .{ .context = side, .read_fn = readCredential },
            .transport = .{ .context = side, .perform_fn = perform },
            .output = switch (tool) {
                inline else => |known| .{ .context = side, .commit_fn = CommitJob(known).commit, .leave_fn = CommitJob(known).leave },
            },
        };
    }

    fn readOffice(ctx: *anyopaque, allocator: std.mem.Allocator, args: contract.read_office.Arguments, cancel: *const std.atomic.Value(bool)) contract.read_office.Outcome {
        const self: *RunEffects = @ptrCast(@alignCast(ctx));
        var answer = callBack(self.server, .office_read, self.handle, .{ .run_id = self.run_id, .args = args }, .flag(cancel)) orelse return .{ .failed = if (cancel.load(.acquire)) .cancelled else .unavailable };
        defer answer.deinit();
        return switch (answer.value) {
            .failed => answer.value,
            .page => |page| if (page.len <= 32768) .{ .page = allocator.dupe(u8, page) catch return .{ .failed = .out_of_memory } } else .{ .failed = .size_limit },
        };
    }

    fn searchKnowledge(ctx: *anyopaque, allocator: std.mem.Allocator, args: contract.search_knowledge.Arguments, cancellation: *contract.CompletionCancellation) contract.search_knowledge.Outcome {
        const self: *RunEffects = @ptrCast(@alignCast(ctx));
        var answer = callBack(self.server, .knowledge_search, self.handle, .{ .run_id = self.run_id, .args = args }, .http(cancellation)) orelse return .{ .failed = .unavailable };
        defer answer.deinit();
        const found = switch (answer.value) {
            .failed => return answer.value,
            .found => |bytes| bytes,
        };
        if (found.len > contract.search_knowledge.max_answer_bytes) return .{ .failed = .unavailable };
        return .{ .found = allocator.dupe(u8, found) catch return .{ .failed = .unavailable } };
    }

    fn visionInput(self: *RunEffects) contract.view_image.Input {
        const vision = self.vision.?;
        return .{
            .target = vision.target,
            .can_disable_reasoning = vision.can_disable_reasoning,
            .credential = .{ .context = &self.vision_side, .read_fn = readCredential },
            .transport = .{ .context = &self.vision_side, .perform_fn = perform },
            .context = self,
            .read_fn = ReadImage(.vision_read).read,
        };
    }

    fn ReadImage(comptime callback: rpc.Callback) type {
        return struct {
            fn read(ctx: *anyopaque, allocator: std.mem.Allocator, path: []const u8, cancellation: *const contract.CompletionCancellation) contract.view_image.Read {
                const self: *RunEffects = @ptrCast(@alignCast(ctx));
                var answer = callBackChecked(self.server, callback, self.handle, .{ .run_id = self.run_id, .path = path }, .http(cancellation)) catch |err| return .{
                    .failed = if (cancellation.isRequested()) .cancelled else .{ .service_failed = switch (err) {
                        error.CallbackUnavailable => .callback_unavailable,
                        error.LinkClosed => .link_closed,
                    } },
                };
                defer answer.deinit();
                const image = switch (answer.value) {
                    .failed => return answer.value,
                    .image => |img| img,
                };
                return .{ .image = .{ .format = image.format, .bytes = allocator.dupe(u8, image.bytes) catch return .{ .failed = .{ .size_limit = .resource } } } };
            }
        };
    }

    fn deliveryInput(self: *RunEffects) contract.FileDeliveryInput {
        return .{ .context = self, .inspect_fn = inspect };
    }

    fn sideOf(context: ?*anyopaque) *Side {
        return @ptrCast(@alignCast(context.?));
    }

    fn readCredential(context: *anyopaque, buffer: []u8) ?usize {
        const side = sideOf(context);
        const self = side.effects;
        var answer = callBack(self.server, .media_credential_read, self.handle, .{
            .run_id = self.run_id,
            .tool = side.tool,
            .capacity = std.math.cast(u32, buffer.len) orelse std.math.maxInt(u32),
        }, null) orelse return null;
        defer answer.deinit();
        const bytes = answer.value orelse return null;
        if (bytes.len > buffer.len) return null;
        @memcpy(buffer[0..bytes.len], bytes);
        return bytes.len;
    }

    fn perform(
        context: ?*anyopaque,
        request: contract.http_transport.HttpRequest,
        cancellation: *const contract.http_transport.Cancellation,
        response_buffer: []u8,
    ) contract.http_transport.Error!contract.http_transport.Response {
        const side = sideOf(context);
        const self = side.effects;
        var queued = false;
        var answer = callBackTracked(self.server, .media_perform, self.handle, .{
            .run_id = self.run_id,
            .tool = side.tool,
            .request = .{
                .url = request.url,
                .headers = request.headers,
                .body = request.body,
                .method = request.method,
                .require_identity_encoding = request.require_identity_encoding,
                .streams = request.stream != null,
                .connect_timeout_ms = request.connect_timeout_ms,
                .idle_timeout_ms = request.idle_timeout_ms,
                .total_timeout_ms = request.total_timeout_ms,
                .source = request.source,
            },
            .response_capacity = response_buffer.len,
        }, .http(cancellation), &queued) catch {
            if (request.evidence) |facts| facts.* = .{ .send = if (queued) .may_have_been_sent else .not_sent };
            return error.Unexpected;
        };
        defer answer.deinit();
        if (request.evidence) |facts| facts.* = answer.value.evidence;
        const response = switch (answer.value.outcome) {
            .failure => |failure| return httpError(failure),
            .response => |value| value,
        };
        if (response.body.len > response_buffer.len) return error.ResponseTooLarge;
        @memcpy(response_buffer[0..response.body.len], response.body);
        // The Host read the stream whole; the Run's receiver reads it now,
        // as it would have while the request was in flight.
        if (response.stream) |stream| if (request.stream) |receiver| {
            var reader = std.Io.Reader.fixed(stream.bytes);
            receiver.receive_fn(receiver.context, stream.content_type, stream.content_length, &reader);
        };
        return .{ .status = response.status, .body = response_buffer[0..response.body.len] };
    }

    fn httpError(failure: rpc.HttpFailure) contract.http_transport.Error {
        return switch (failure) {
            inline else => |tag| @field(contract.http_transport.Error, @tagName(tag)),
        };
    }

    fn commitImage(
        context: *anyopaque,
        bytes: []const u8,
        format: contract.image_generation.Format,
        cancellation: *const contract.http_transport.Cancellation,
    ) contract.image_generation.OutputResult {
        const self: *RunEffects = @ptrCast(@alignCast(context));
        var answer = callBack(self.server, .image_commit, self.handle, .{
            .run_id = self.run_id,
            .bytes = bytes,
            .format = format,
        }, .http(cancellation)) orelse return .{ .failed = .{ .code = .unavailable } };
        defer answer.deinit();
        return answer.value;
    }

    fn CommitJob(comptime tool: rpc.MediaJobTool) type {
        return struct {
            fn commit(
                context: *anyopaque,
                id: *const contract.MediaJobId,
                file: ?*std.Io.Reader,
                length: ?u64,
                cancellation: *const contract.http_transport.Cancellation,
            ) contract.MediaJobOutcome {
                const self = sideOf(context).effects;
                // Read whole, within the tool's own bound, and committed by the Host.
                const bytes: ?[]const u8 = if (file) |reader| reader.allocRemaining(self.server.allocator, .limited(contract.max_media_job_file_bytes + 1)) catch |err|
                    return .{ .failed = if (err == error.StreamTooLong) .invalid_response else .download_failed } else null;
                defer if (bytes) |read| self.server.allocator.free(read);
                var answer = callBackChecked(self.server, .media_job_commit, self.handle, .{
                    .run_id = self.run_id,
                    .tool = tool,
                    .job_id = id.view(),
                    .bytes = bytes,
                    .length = length,
                }, .http(cancellation)) catch |err| return .{ .failed = .{ .output_failed = switch (err) {
                    error.CallbackUnavailable => .resource,
                    error.LinkClosed => .link_closed,
                } } };
                defer answer.deinit();
                return answer.value;
            }

            fn leave(context: *anyopaque, id: *const contract.MediaJobId, left: contract.MediaJobLeft) void {
                const self = sideOf(context).effects;
                var answer = callBack(self.server, .media_job_commit, self.handle, .{
                    .run_id = self.run_id,
                    .tool = tool,
                    .job_id = id.view(),
                    .bytes = null,
                    .length = null,
                    .left = left,
                }, null) orelse return;
                answer.deinit();
            }
        };
    }

    fn inspect(context: *anyopaque, path: []const u8, cancelled: *const std.atomic.Value(bool)) contract.FileDeliveryInspection {
        const self: *RunEffects = @ptrCast(@alignCast(context));
        var answer = callBack(self.server, .delivery_inspect, self.handle, .{
            .run_id = self.run_id,
            .path = path,
        }, .flag(cancelled)) orelse return .{ .failed = .unavailable };
        defer answer.deinit();
        return answer.value;
    }
};

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

fn notifyEvents(context: ?*anyopaque) contract.control.EventReadyNotification {
    const self: *Server = @ptrCast(@alignCast(context.?));
    self.signalRuntimeWake();
    return .scheduled;
}

/// What only the forwarder thread touches.
const Forwarding = struct {
    sent: rpc.Credit = .{ .count = 0, .bytes = 0 },
    held: ?contract.OwnedCoreEvent = null,
};

fn forwarderMain(self: *Server) void {
    var forwarding: Forwarding = .{};
    while (true) {
        self.forward_mutex.lockUncancelable(self.io);
        while (!self.forward_signal)
            self.forward_condition.waitUncancelable(self.io, &self.forward_mutex);
        self.forward_signal = false;
        const wake = self.runtime_wake;
        self.runtime_wake = false;
        self.forward_mutex.unlock(self.io);
        const sent = forwarding.sent.count;
        forward(self, &forwarding);
        // A parked UI callback also wakes Product when no event accompanies it.
        if (wake and sent == forwarding.sent.count)
            _ = self.outbound.submitWaiting(.event_ready, 0, &.{}) catch self.fail(.resource_unavailable);
    }
}

/// Sends as far as the credit and the Runtime allow. Nothing here holds the
/// forwarder's lock while it calls the Runtime or sends, so a Core callback
/// raising the notifier never waits on this thread.
fn forward(self: *Server, forwarding: *Forwarding) void {
    while (true) {
        self.forward_mutex.lockUncancelable(self.io);
        const granted = self.granted;
        self.forward_mutex.unlock(self.io);

        var progressed = false;
        if (forwarding.held == null and forwarding.sent.count < granted.count) {
            forwarding.held = self.runtime.port.takeEvent();
            if (forwarding.held != null) progressed = true;
        }
        if (forwarding.held) |*event| {
            const size: u64 = event.encoded_bytes;
            if (forwarding.sent.count < granted.count and forwarding.sent.bytes + size <= granted.bytes) {
                sendEvent(self, event);
                forwarding.held = null;
                forwarding.sent.count += 1;
                forwarding.sent.bytes += size;
                progressed = true;
            }
        }
        if (flushOrderedReplies(self, forwarding.held)) progressed = true;
        if (!progressed) return;
    }
}

fn sendEvent(self: *Server, event: *contract.OwnedCoreEvent) void {
    if (self.event_delay_ms != 0)
        std.Io.sleep(self.io, .fromMilliseconds(@intCast(self.event_delay_ms)), .awake) catch {};
    const bytes = encoded: while (true) {
        break :encoded payload.encodeAlloc(rpc.Event, self.allocator, .{
            .sequence = event.sequence,
            .session_id = event.session_id,
            .run_id = event.run_id,
            .encoded_bytes = event.encoded_bytes,
            .json = event.json,
            .output_receipts = event.output_receipts,
        }) catch {
            self.waitOrExit(.encode);
            continue :encoded;
        };
    };
    event.deinit();
    defer self.allocator.free(bytes);
    _ = self.outbound.submitWaiting(.event, 0, bytes) catch self.fail(.resource_unavailable);
}

/// A terminal can wait for credit; a UI observation is queried by the credit
/// producer itself. Report immediately whether its fixed prefix has been sent,
/// including the event the forwarder may have taken while waiting for credit.
fn flushOrderedReplies(self: *Server, held: ?contract.OwnedCoreEvent) bool {
    self.forward_mutex.lockUncancelable(self.io);
    var waiting = self.deferred;
    self.deferred = .empty;
    self.forward_mutex.unlock(self.io);
    if (waiting.items.len == 0) {
        waiting.deinit(self.allocator);
        return false;
    }
    var sent_any = false;
    var index: usize = 0;
    while (index < waiting.items.len) {
        const item = waiting.items[index];
        const through: ?u64 = switch (item.result) {
            .terminal => null,
            .pending => |observed| observed.ui.?.preceding_event_sequence,
        };
        const held_for_it = if (held) |event|
            event.session_id == item.route_id and event.sequence <= (through orelse std.math.maxInt(u64))
        else
            false;
        const forwarded = !held_for_it and self.runtime.port.pendingEventCountThrough(item.route_id, through) == 0;
        const bytes = switch (item.result) {
            .terminal => |bytes| if (forwarded) bytes else {
                index += 1;
                continue;
            },
            .pending => |value| observation: {
                var observed = value;
                observed.ui.?.events_forwarded = forwarded;
                break :observation reply(self, .pending_observation, observed);
            },
        };
        send(self, item.correlation, bytes);
        _ = waiting.orderedRemove(index);
        sent_any = true;
    }
    self.forward_mutex.lockUncancelable(self.io);
    defer self.forward_mutex.unlock(self.io);
    // Anything deferred meanwhile goes after what was already waiting.
    while (true) {
        waiting.appendSlice(self.allocator, self.deferred.items) catch {
            // Not holding up a request thread deferring its reply meanwhile.
            self.forward_mutex.unlock(self.io);
            self.waitOrExit(.bookkeeping);
            self.forward_mutex.lockUncancelable(self.io);
            continue;
        };
        break;
    }
    self.deferred.deinit(self.allocator);
    self.deferred = waiting;
    return sent_any;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "an entry removed while a call is inside it lives until that call is done" {
    const allocator = std.testing.allocator;
    var registry: Registry = .{ .allocator = allocator, .io = std.testing.io };
    defer {
        var iterator = registry.entries.valueIterator();
        while (iterator.next()) |entry| registry.destroy(entry.*);
        registry.entries.deinit(allocator);
    }
    const session: contract.port.SessionPort = .{ .context = null, .vtable = undefined };
    const handle = try registry.add(undefined, 7, 1, session);
    const entry = registry.acquire(handle).?;
    registry.remove(handle);
    // Gone from the map, so no new call can reach it ...
    try std.testing.expectEqual(@as(?*Entry, null), registry.acquire(handle));
    // ... and still readable by the call already inside it. Freed memory in
    // a Debug build reads as 0xaa, so this would not see the route id.
    try std.testing.expectEqual(@as(u64, 7), entry.route_id);
    registry.release(entry);
}

test "handles are issued once and never reused" {
    const allocator = std.testing.allocator;
    var registry: Registry = .{ .allocator = allocator, .io = std.testing.io };
    defer registry.entries.deinit(allocator);
    const session: contract.port.SessionPort = .{ .context = null, .vtable = undefined };
    const first = try registry.add(undefined, 1, 1, session);
    registry.remove(first);
    const second = try registry.add(undefined, 2, 1, session);
    try std.testing.expect(second != first);
    registry.remove(second);
}

/// A Runtime whose only content is a queue of ready events, for the
/// forwarder's tests.
const FakeEvents = struct {
    last_sequence: u64 = 0,
    events: std.ArrayList(contract.OwnedCoreEvent) = .empty,

    const vtable: contract.port.RuntimePort.VTable = vtable: {
        var copy = contract.port.RuntimePort.quiet.vtable.*;
        copy.take_event = take;
        copy.pending_event_count = pending;
        break :vtable copy;
    };

    fn take(context: ?*anyopaque) ?contract.OwnedCoreEvent {
        const self: *FakeEvents = @ptrCast(@alignCast(context.?));
        if (self.events.items.len == 0) return null;
        return self.events.orderedRemove(0);
    }

    fn pending(context: ?*anyopaque, session_id: u64, through: ?u64) usize {
        const self: *FakeEvents = @ptrCast(@alignCast(context.?));
        var count: usize = 0;
        for (self.events.items) |event| {
            if (event.session_id == session_id and event.sequence <= (through orelse std.math.maxInt(u64))) count += 1;
        }
        return count;
    }

    fn add(self: *FakeEvents, session_id: u64) !void {
        const allocator = std.testing.allocator;
        const json = try allocator.dupe(u8, "{\"text_chunk\":\"x\"}");
        errdefer allocator.free(json);
        self.last_sequence += 1;
        try self.events.append(allocator, .{
            .sequence = self.last_sequence,
            .session_id = session_id,
            .run_id = 1,
            .encoded_bytes = json.len,
            .json = json,
            .event = try contract.wire.decodeCoreEvent(allocator, json),
            .allocator = allocator,
        });
    }

    fn deinit(self: *FakeEvents) void {
        for (self.events.items) |*event| event.deinit();
        self.events.deinit(std.testing.allocator);
    }
};

fn noShutdown(_: ?*anyopaque) void {}

fn testServer(self: *Server, fake: *FakeEvents, file: std.Io.File) !void {
    self.* = .{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .outbound = undefined,
        .callbacks = undefined,
        .registry = .{ .allocator = std.testing.allocator, .io = std.testing.io },
        .runtime = .{
            .port = .{ .context = fake, .vtable = &FakeEvents.vtable },
            .context = null,
            .shutdown_fn = noShutdown,
        },
        .shortage = .init(std.testing.io, .{}),
    };
    try self.outbound.start(std.testing.io, std.testing.allocator, file, .{});
    self.outbound.shortage = &self.shortage;
}

/// The kinds of the frames written to `file`, in order.
fn writtenKinds(file: std.Io.File, out: []agent_link.Kind) ![]agent_link.Kind {
    const io = std.testing.io;
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var count: usize = 0;
    while (true) {
        var header_bytes: [agent_link.frame.header_bytes]u8 = undefined;
        reader.interface.readSliceAll(&header_bytes) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        const header = try agent_link.frame.decode(&header_bytes);
        try reader.interface.discardAll(header.payload_len);
        out[count] = header.kind;
        count += 1;
    }
    return out[0..count];
}

test "a generated file's output callback reports exhausted IDs and a closed link separately" {
    var server_state: Server = undefined;
    server_state.allocator = std.testing.allocator;
    try server_state.callbacks.init(std.testing.io, std.testing.allocator, 1);
    defer server_state.callbacks.deinit();
    var effects: RunEffects = .{ .server = &server_state, .handle = 1, .run_id = 2, .arena = .init(std.testing.allocator) };
    defer effects.arena.deinit();
    effects.audio_side.effects = &effects;
    var cancel: contract.http_transport.Cancellation = .{};
    server_state.callbacks.next = std.math.maxInt(u64);
    for ([_]bool{ false, true }) |closed| {
        if (closed) server_state.callbacks.close();
        var bytes = std.Io.Reader.fixed("audio");
        const failure = RunEffects.CommitJob(.audio).commit(&effects.audio_side, &(try .init("aud_1")), &bytes, 5, &cancel).failed;
        try std.testing.expect(failure == .output_failed);
        const Origin = @import("metawork_log_contract").Origin;
        try std.testing.expectEqual(if (closed) Origin.unknown else Origin.internal, failure.origin());
    }
}

test "a resource failure leaves as the last frame while nothing can be allocated" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "link", .{ .read = true, .truncate = true });
    defer file.close(io);

    // The queue gets its two slot arrays; after that the process is out of
    // memory, as it is when this frame is sent, and a message that needs a
    // copy cannot be sent.
    var refusing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 2 });
    var outbound: channel.Outbound = undefined;
    try outbound.start(io, refusing.allocator(), file, .{});
    var running = true;
    defer if (running) outbound.stop();
    try std.testing.expectError(error.OutOfMemory, outbound.trySubmit(.response, 1, "answer"));

    const reading: commit_headroom.Headroom = .{ .available_bytes = 110 << 20, .limit_bytes = 74 << 30 };
    try std.testing.expect(reportResourceFailure(&outbound, reading));
    try std.testing.expect(outbound.awaitFinal(.fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(30) })));
    outbound.stop();
    running = false;
    // Once the link can take nothing, there is nothing to wait for.
    try std.testing.expect(!reportResourceFailure(&outbound, null));

    var read_buffer: [256]u8 = undefined;
    const replay = try tmp.dir.openFile(io, "link", .{});
    defer replay.close(io);
    var reader = replay.readerStreaming(io, &read_buffer);
    var header_bytes: [agent_link.frame.header_bytes]u8 = undefined;
    try reader.interface.readSliceAll(&header_bytes);
    const header = try agent_link.frame.decode(&header_bytes);
    try std.testing.expectEqual(agent_link.Kind.control, header.kind);
    var frame_payload: [channel.max_control_payload_bytes]u8 = undefined;
    try reader.interface.readSliceAll(frame_payload[0..header.payload_len]);
    var storage: [64]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const value = try payload.decodeExact(rpc.Control, fixed.allocator(), frame_payload[0..header.payload_len]);
    try std.testing.expectEqual(@as(?u64, reading.available_bytes), value.resource_failure.available_bytes);
    try std.testing.expectEqual(@as(?u64, reading.limit_bytes), value.resource_failure.limit_bytes);
}

test "an event goes out only into room the caller has granted" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "link", .{ .read = true, .truncate = true });
    defer file.close(std.testing.io);
    var fake: FakeEvents = .{};
    defer fake.deinit();
    for (0..3) |_| try fake.add(5);

    var under_test: Server = undefined;
    try testServer(&under_test, &fake, file);
    defer under_test.deferred.deinit(std.testing.allocator);
    var forwarding: Forwarding = .{};

    under_test.granted = .{ .count = 1, .bytes = 1 << 20 };
    forward(&under_test, &forwarding);
    // One out; the other two still in the Runtime, which is where the
    // backpressure belongs.
    try std.testing.expectEqual(@as(usize, 2), fake.events.items.len);

    under_test.granted = .{ .count = 3, .bytes = 1 << 20 };
    forward(&under_test, &forwarding);
    try std.testing.expectEqual(@as(usize, 0), fake.events.items.len);
    under_test.outbound.stop();
    try std.testing.expectEqual(@as(?contract.OwnedCoreEvent, null), forwarding.held);
}

test "a terminal goes out only after every event of its Session" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "link", .{ .read = true, .truncate = true });
    defer file.close(std.testing.io);
    var fake: FakeEvents = .{};
    defer fake.deinit();
    try fake.add(5);
    try fake.add(5);

    var under_test: Server = undefined;
    try testServer(&under_test, &fake, file);
    defer under_test.deferred.deinit(std.testing.allocator);
    var forwarding: Forwarding = .{};

    // No room yet, so the events stay put -- and so must the terminal.
    deferReply(&under_test, .{ .route_id = 5, .correlation = 9, .result = .{ .terminal = try std.testing.allocator.dupe(u8, "terminal") } });
    forward(&under_test, &forwarding);
    try std.testing.expectEqual(@as(usize, 1), under_test.deferred.items.len);

    under_test.granted = .{ .count = 2, .bytes = 1 << 20 };
    forward(&under_test, &forwarding);
    try std.testing.expectEqual(@as(usize, 0), under_test.deferred.items.len);
    under_test.outbound.stop();

    var kinds: [8]agent_link.Kind = undefined;
    const written = try writtenKinds(file, &kinds);
    try std.testing.expectEqualSlices(agent_link.Kind, &.{ .event, .event, .response }, written);
}

test "UI observation reports queued and held events of its Session without waiting for credit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "link", .{ .read = true });
    defer file.close(std.testing.io);
    var fake: FakeEvents = .{};
    defer fake.deinit();
    try fake.add(5);

    var server_state: Server = undefined;
    try testServer(&server_state, &fake, file);
    defer server_state.deferred.deinit(std.testing.allocator);
    var forwarding: Forwarding = .{};
    const query: Deferred = .{ .route_id = 5, .correlation = 1, .result = .{ .pending = .{ .ui = .{ .run_id = 1, .request_id = 2, .preceding_event_sequence = fake.last_sequence } } } };

    try fake.add(5); // A later event of the same Session stays queued after the prefix is sent.
    deferReply(&server_state, query);
    forward(&server_state, &forwarding); // queued in the Runtime
    server_state.granted.count = 1;
    deferReply(&server_state, query);
    var other = query;
    other.route_id = 8;
    deferReply(&server_state, other);
    forward(&server_state, &forwarding); // held for byte credit
    server_state.granted.bytes = forwarding.held.?.encoded_bytes;
    deferReply(&server_state, query);
    forward(&server_state, &forwarding);
    server_state.granted.count = 2;
    deferReply(&server_state, query);
    forward(&server_state, &forwarding); // later event held for byte credit
    defer forwarding.held.?.deinit();
    server_state.outbound.stop();

    var buffer: [1024]u8 = undefined;
    var reader = file.reader(std.testing.io, &buffer);
    for ([_]?bool{ false, false, true, null, true, true }) |ready| {
        const header = try agent_link.frame.decode(try reader.interface.takeArray(agent_link.frame.header_bytes));
        const body = try reader.interface.take(header.payload_len);
        if (ready) |expected| {
            try std.testing.expectEqual(agent_link.Kind.response, header.kind);
            const response = try rpc.decodeResponse(rpc.Method.pending_observation, std.testing.allocator, body);
            try std.testing.expectEqual(expected, response.ok.ui.?.events_forwarded);
        } else {
            try std.testing.expectEqual(agent_link.Kind.event, header.kind);
        }
    }
}

test "a restore source replays its bytes and then its last result" {
    var source: MemorySource = .{ .bytes = "abcdef", .end = .io_failed };
    var buffer: [4]u8 = undefined;
    const reader = source.source();
    try std.testing.expectEqual(checkpoint_restore.SourceReadResult{ .bytes = 4 }, reader.read_fn(reader.context, &buffer));
    try std.testing.expectEqualStrings("abcd", &buffer);
    try std.testing.expectEqual(checkpoint_restore.SourceReadResult{ .bytes = 2 }, reader.read_fn(reader.context, &buffer));
    try std.testing.expectEqual(checkpoint_restore.SourceReadResult.io_failed, reader.read_fn(reader.context, &buffer));
}
