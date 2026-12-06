//! Product Control's lane for the calls on AgentCore's saved-session store
//! that read files: listing a Workspace's sessions, importing another agent's
//! session, and reading messages of a Task's session.
//!
//! Each is one AgentCore call that may take as long as the file is large, so
//! it runs on a worker. The main thread admits a request with everything the
//! worker needs copied in, and takes the answer back on the main thread,
//! where it is judged against Product state as it is by then. The lane holds
//! no Task or Workspace: a completion carries only the identities to look
//! them up again.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const executor_impl = @import("product_control_executor");

/// Requests admitted and not yet released.
pub const max_in_flight: usize = 8;
pub const worker_count: usize = 2;

pub const Request = union(enum) {
    list: List,
    import: Import,
    read: Read,

    pub const List = struct {
        workspace_id: u64,
        workspace_epoch: u64,
        workspace_root: []const u8,
    };

    pub const Import = struct {
        workspace_id: u64,
        workspace_epoch: u64,
        workspace_root: []const u8,
        source: agent.SavedSessionSource,
        /// Absolute; the file is only read.
        path: []const u8,
    };

    /// The newest messages of `[from, to)` that lie below `before`, at most
    /// `limit` of them. `to` null is the end of the session, which only the
    /// read finds out.
    pub const Read = struct {
        task_id: u64,
        workspace_root: []const u8,
        session_id: agent.SavedSessionId,
        from: u64,
        to: ?u64,
        before: ?u64,
        limit: u32,
    };
};

pub const Failure = enum {
    /// No saved session has this id in the Workspace.
    not_found,
    /// AgentCore has no state root to keep saved sessions under.
    store_unavailable,
    /// The file holds no session AgentCore can save.
    source_rejected,
    /// AgentCore could not read the file.
    source_unreadable,
    /// No execution process answered, or it is shutting down.
    unavailable,
    failed,
};

pub const Outcome = union(enum) {
    list: agent.SavedSessionList,
    import: agent.SavedSessionEntry,
    read: Window,
    failure: Failure,
};

/// The messages a read found, which begin at index `offset`.
pub const Window = struct {
    offset: u64,
    page: agent.SavedSessionPage,
};

/// One answered request. Everything it points at lives until `release`.
pub const Completion = struct {
    completion_id: u64,
    request: Request,
    outcome: Outcome,
};

pub const Notifier = struct {
    context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) bool,
};

pub const Lane = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    runtime: *agent.RuntimePort,
    executor: *executor_impl.Executor,
    notifier: Notifier,
    mutex: std.Io.Mutex = .init,
    jobs: [max_in_flight]?*Job = @splat(null),
    admitting: bool = true,

    const Job = struct {
        lane: *Lane,
        arena: std.heap.ArenaAllocator,
        completion: Completion,
        state: enum { queued, done, taken },
    };

    pub const BeginError = error{ Capacity, OutOfMemory, ExecutorShuttingDown };

    pub fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        runtime: *agent.RuntimePort,
        executor: *executor_impl.Executor,
        notifier: Notifier,
    ) std.mem.Allocator.Error!*Lane {
        const self = try allocator.create(Lane);
        self.* = .{ .allocator = allocator, .io = io, .runtime = runtime, .executor = executor, .notifier = notifier };
        return self;
    }

    /// The executor has been joined, so no job is running or will run.
    pub fn deinit(self: *Lane) void {
        for (&self.jobs) |*slot| if (slot.*) |job| {
            job.arena.deinit();
            self.allocator.destroy(job);
            slot.* = null;
        };
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    pub fn stopAdmission(self: *Lane) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.admitting = false;
    }

    /// Copies `request` and queues it. Main thread.
    pub fn begin(self: *Lane, completion_id: u64, request: Request) BeginError!void {
        const job = try self.allocator.create(Job);
        errdefer self.allocator.destroy(job);
        job.* = .{
            .lane = self,
            .arena = .init(self.allocator),
            .completion = .{ .completion_id = completion_id, .request = undefined, .outcome = .{ .failure = .failed } },
            .state = .queued,
        };
        errdefer job.arena.deinit();
        job.completion.request = try copyRequest(job.arena.allocator(), request);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.admitting) return error.ExecutorShuttingDown;
            const slot = for (&self.jobs) |*slot| {
                if (slot.* == null) break slot;
            } else return error.Capacity;
            slot.* = job;
        }
        self.executor.enqueue(.{
            .identity = job,
            .context = job,
            .execute_fn = execute,
            .cancel_fn = cancel,
        }) catch |err| {
            self.forget(job);
            return switch (err) {
                error.ExecutorShuttingDown => error.ExecutorShuttingDown,
                error.QueueFull => error.Capacity,
            };
        };
    }

    /// The next answered request, until `release`. Main thread.
    pub fn take(self: *Lane) ?*const Completion {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.jobs) |slot| {
            const job = slot orelse continue;
            if (job.state != .done) continue;
            job.state = .taken;
            return &job.completion;
        }
        return null;
    }

    pub fn release(self: *Lane, completion: *const Completion) void {
        const job: *Job = @constCast(@fieldParentPtr("completion", completion));
        std.debug.assert(job.state == .taken);
        self.forget(job);
        job.arena.deinit();
        self.allocator.destroy(job);
    }

    pub fn hasActive(self: *Lane) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.jobs) |slot| if (slot != null) return true;
        return false;
    }

    fn forget(self: *Lane, job: *Job) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.jobs) |*slot| if (slot.* == job) {
            slot.* = null;
            return;
        };
        unreachable;
    }

    fn execute(context: *anyopaque) void {
        const job: *Job = @ptrCast(@alignCast(context));
        const self = job.lane;
        const outcome = answer(self.runtime.*, job.arena.allocator(), job.completion.request);
        self.finish(job, outcome);
    }

    /// The executor dropped the job unrun, at shutdown.
    fn cancel(context: *anyopaque) void {
        const job: *Job = @ptrCast(@alignCast(context));
        job.lane.finish(job, .{ .failure = .unavailable });
    }

    fn finish(self: *Lane, job: *Job, outcome: Outcome) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            job.completion.outcome = outcome;
            job.state = .done;
        }
        _ = self.notifier.wake_fn(self.notifier.context);
    }
};

fn copyRequest(arena: std.mem.Allocator, request: Request) std.mem.Allocator.Error!Request {
    return switch (request) {
        .list => |value| .{ .list = .{
            .workspace_id = value.workspace_id,
            .workspace_epoch = value.workspace_epoch,
            .workspace_root = try arena.dupe(u8, value.workspace_root),
        } },
        .import => |value| .{ .import = .{
            .workspace_id = value.workspace_id,
            .workspace_epoch = value.workspace_epoch,
            .workspace_root = try arena.dupe(u8, value.workspace_root),
            .source = value.source,
            .path = try arena.dupe(u8, value.path),
        } },
        .read => |value| read: {
            var copy = value;
            copy.workspace_root = try arena.dupe(u8, value.workspace_root);
            break :read .{ .read = copy };
        },
    };
}

fn answer(runtime: agent.RuntimePort, arena: std.mem.Allocator, request: Request) Outcome {
    return switch (request) {
        .list => |value| if (runtime.listSavedSessions(arena, value.workspace_root)) |list|
            .{ .list = list }
        else |err|
            .{ .failure = failure(err) },
        .import => |value| if (runtime.importSavedSession(arena, value.workspace_root, value.source, value.path)) |entry|
            .{ .import = entry }
        else |err|
            .{ .failure = failure(err) },
        .read => |value| if (readWindow(runtime, arena, value)) |page|
            .{ .read = page }
        else |err|
            .{ .failure = failure(err) },
    };
}

/// AgentCore reads forward from an offset, and how long the session is comes
/// back with the read. So a window that ends at the session's end is read
/// from its start first; when that did not reach the end, the read is
/// repeated where the window turns out to begin.
fn readWindow(
    runtime: agent.RuntimePort,
    arena: std.mem.Allocator,
    request: Request.Read,
) (agent.Error || std.mem.Allocator.Error)!Window {
    const limit = @min(@max(request.limit, 1), agent.max_saved_page_messages);
    const known_end: ?u64 = if (request.to) |to|
        if (request.before) |before| @min(to, before) else to
    else
        request.before;
    const first_offset = if (known_end) |end| @max(request.from, end -| limit) else request.from;
    const first_limit: u32 = if (known_end) |end| @intCast(@min(limit, end -| first_offset)) else limit;
    if (first_limit == 0) {
        // An empty window still says how long the session is.
        const probe = try runtime.readSavedSession(arena, request.workspace_root, request.session_id, request.from, 1);
        return .{ .offset = first_offset, .page = .{ .total = probe.total, .compact_boundary = probe.compact_boundary, .messages = &.{} } };
    }
    const first = try runtime.readSavedSession(arena, request.workspace_root, request.session_id, first_offset, first_limit);
    if (known_end != null or first.total <= first_offset + first.messages.len)
        return .{ .offset = first_offset, .page = first };
    const offset = @max(request.from, first.total -| limit);
    return .{ .offset = offset, .page = try runtime.readSavedSession(arena, request.workspace_root, request.session_id, offset, limit) };
}

fn failure(err: (agent.Error || std.mem.Allocator.Error)) Failure {
    return switch (err) {
        error.SavedSessionNotFound => .not_found,
        error.SavedSessionStoreUnavailable => .store_unavailable,
        error.SavedSessionSourceRejected => .source_rejected,
        error.SavedSessionSourceUnreadable => .source_unreadable,
        error.DependencyUnreachable, error.RuntimeShuttingDown => .unavailable,
        else => .failed,
    };
}
