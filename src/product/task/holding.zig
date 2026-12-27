//! A shared conversation from the side that has its Session: what keeps it,
//! who wants it let go, and closing it once AgentCore says it may go
//! (docs/agentcore-integration.md, "持有和让出共享会话"). `sharing` decides; Control asks
//! AgentCore. A Task that shares nothing is never touched here.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const task_state = @import("product_task_state");
const task_policy = @import("product_task_policy");
const task_execution = @import("product_task_execution");
const task_agent_session = @import("product_task_agent_session");
const worker_lease = @import("product_task_worker_lease");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const sharing = task_state.sharing;
const shared_session = task_state.shared_session;

/// A Session AgentCore can be asked about off the main thread. The lease keeps
/// the Task from closing it meanwhile; it ends on the main thread.
pub const Borrowed = struct {
    lease: worker_lease.WorkerLease,
    access: task_agent_session.Access,
    /// Where the shared copy is. The Task's own bytes, for the main thread.
    workspace_root: []const u8,
    session_id: ?shared_session.SessionId,

    pub fn deinit(self: *Borrowed) void {
        self.access.deinit();
        self.lease.deinit();
        self.* = undefined;
    }
};

pub fn borrow(self: *Runtime, task_id: u64) ?Borrowed {
    const task = runtime.findTask(self, task_id) orelse return null;
    if (task.sharing != .writer) return null;
    var lease = task.runtime.worker_leases.acquire() catch return null;
    const access = task.runtime.acquireAccess() catch {
        lease.deinit();
        return null;
    };
    return .{
        .lease = lease,
        .access = access,
        .workspace_root = task.durable.workspace_root,
        .session_id = if (task.durable.shared.bindingConst()) |binding| binding.session_id else null,
    };
}

/// Whether the Task has its shared Session and must ask before letting go.
pub fn holds(task: *const task_state.Task) bool {
    if (task.sharing != .writer) return false;
    const attached = task.runtime.attachedConst() orelse return false;
    return attached.health == .available and task.sharing.writer != .syncing;
}

/// The Task is about to give its Session up, or was asked to: it admits
/// nothing new.
pub fn lettingGo(task: *const task_state.Task) bool {
    if (task.sharing != .writer) return false;
    return task.runtime.let_go != null or task.sharing.writer == .yielding;
}

/// A close was asked for. True while the Session is let go first; then nobody
/// else starts the close. AgentCore is asked once: refused, the close goes on,
/// and AgentCore tries to save the shared copy once more as it ends.
pub fn yieldsFirst(task: *task_state.Task) bool {
    if (!holds(task) or task.runtime.let_go_refused) return false;
    if (task.runtime.let_go == null and task.sharing.writer != .yielding) task.runtime.let_go = .archive;
    return true;
}

/// Asks for the Session of an idle Task that keeps it, for `cause`. Its close
/// starts on a later pass.
pub fn requestLetGo(task: *task_state.Task, cause: sharing.machine.LetGo, notifier: task_execution.Notifier) void {
    std.debug.assert(holds(task));
    task.runtime.let_go_refused = false;
    task.runtime.let_go = cause;
    notifier.notify();
}

/// The shared copy is too large to be gone on with, and the checkpoint the
/// history has just taken holds all of that version. The Session saves
/// there for as long as it is open, so it is let go before the next message.
/// Whoever wants it let go for something else goes first, and so does one that
/// is not at rest: the next turn asks again.
pub fn outgrow(task: *task_state.Task) void {
    if (task.large_copy == null) return;
    if (!holds(task) or lettingGo(task) or task.runtime.close_requested or
        task.approval_change != null or task.model_intent_prepared or task.deletion != .idle)
    {
        task.large_copy = null;
        return;
    }
    task.runtime.let_go_refused = false;
    task.runtime.let_go = .large_copy;
}

/// Whether AgentCore kept the Session it was asked to let go of. Said once:
/// whoever asks next has it asked again.
pub fn takeRefusal(task: *task_state.Task) bool {
    if (!holds(task) or !task.runtime.let_go_refused) return false;
    task.runtime.let_go_refused = false;
    return true;
}

/// A Session that has to be made anew for another model is let go, and the
/// conversation opened again: with that model, and through the same gate as
/// ever. Whoever asked waits for it, or is told that it was not let go.
pub fn reopenForModel(task: *task_state.Task, notifier: task_execution.Notifier) error{ RestoreBusy, SessionReleaseFailed } {
    std.debug.assert(holds(task));
    if (takeRefusal(task)) return error.SessionReleaseFailed;
    if (!lettingGo(task)) requestLetGo(task, .model_change, notifier);
    task.sharing_open_wanted = true;
    return error.RestoreBusy;
}

/// What keeps the Session busy; null when nothing does. AgentCore knows of
/// background work and of a copy it could not save; it says so when asked.
pub fn activityOf(task: *const task_state.Task) ?sharing.machine.Busy {
    switch (task.runtime.active_operation) {
        .run => return if (task.runtime.pending_ui_request_id != 0) .awaiting_user else .run,
        .compact => return .compact,
        .restore => return .host_busy,
        .none => {},
    }
    if (runtime.hasWaitingInputs(task)) return .host_queue;
    return if (runtime.idleSessionReleasable(task)) null else .host_busy;
}

/// The next thing the shared conversation has to be told about its Session, or
/// null when it knows. Called again after each until then.
pub fn news(self: *Runtime, task_id: u64) ?sharing.Event {
    const task = runtime.findTask(self, task_id) orelse return null;
    if (task.sharing != .writer) return null;
    // Whoever closed it.
    if (task.runtime.liveConst() == null) {
        task.runtime.let_go = null;
        task.runtime.let_go_refused = false;
        return .released;
    }
    const busy: ?sharing.machine.Busy = switch (task.sharing.writer) {
        // One that was to be destroyed and could not be. Said once for each
        // try.
        .syncing => |syncing| {
            if ((syncing.stage != .leaving and syncing.stage != .leaving_to_quit) or syncing.retry_at_ms != null or
                !task.runtime.close_failed or task.runtime.close_thread != null) return null;
            return .{ .release_failed = .{ .usable = false } };
        },
        .yielding => |yielding| {
            if (yielding.stage != .closing or !task.runtime.close_failed or task.runtime.close_thread != null) return null;
            const attached = task.runtime.attachedConst();
            const usable = attached != null and attached.?.health == .available;
            // The Session goes on, and so does the Task.
            if (usable) task.runtime.close_failed = false;
            return .{ .release_failed = .{ .usable = usable } };
        },
        .idle => null,
        .busy => |reason| reason,
    };
    if (task.runtime.let_go) |cause| {
        if (task.runtime.let_go_sent) {
            // It went through the state and came back: refused.
            task.runtime.let_go = null;
            task.runtime.let_go_sent = false;
            // Nobody waits for one that only got too large.
            task.runtime.let_go_refused = cause != .large_copy;
            task.large_copy = null;
        } else if (cause == .model_change or runtime.closeReady(task)) {
            if (busy != null) return .{ .activity = null };
            task.runtime.let_go_sent = true;
            return .{ .let_go = cause };
        } else return null;
    }
    const activity = activityOf(task);
    // Only new work changes what AgentCore answered.
    if (activity) |reason| if (reason == .run or reason == .compact) {
        task.runtime.let_go_refused = false;
    };
    if (std.meta.eql(activity, busy)) return null;
    return .{ .activity = activity };
}

pub const Close = struct {
    /// Known at once; null when `news` will tell.
    event: ?sharing.Event = null,
    durable_changed: bool = false,
};

/// Closes the Session AgentCore let go of, on the Task's own close worker.
/// `content_id` is the shared copy as it was let go.
pub fn close(self: *Runtime, task_id: u64, content_id: ?[]const u8, notifier: task_execution.Notifier) Close {
    const task = runtime.findTask(self, task_id) orelse return .{};
    task.runtime.let_go = null;
    task.runtime.let_go_sent = false;
    var result: Close = .{ .durable_changed = if (content_id) |id| keepVersion(self.allocator, task, id) else false };
    if (task.runtime.liveConst() == null) {
        result.event = .released;
        return result;
    }
    if (task.runtime.close_thread != null) return result;
    // A call that does not end in time still has the Session. The close is
    // asked for, and starts once the call is back.
    if (content_id == null and task.runtime.worker_leases.hasLive()) {
        task.runtime.close_requested = true;
        return result;
    }
    const failed: sharing.Event = .{ .release_failed = .{ .usable = true } };
    const retrying = task.runtime.hasClosingSession();
    const rebinding = if (task.runtime.restore_job) |job| job.rebind != null else false;
    // A Task that stays open keeps what its next Session starts with, as when
    // an idle one is released under pressure. A rebind has taken it already.
    // Nor has one that failed anything to keep.
    const healthy = if (task.runtime.attachedConst()) |attached| attached.health == .available else false;
    const parks = healthy and !retrying and !rebinding and !task.runtime.close_requested and task.runtime.parked_capabilities == null;
    if (parks) {
        var access = task.runtime.acquireAccess() catch {
            result.event = failed;
            return result;
        };
        const capabilities = access.captureRestoreInputs() catch {
            access.deinit();
            result.event = failed;
            return result;
        };
        access.deinit();
        task.runtime.parked_capabilities = capabilities;
        const attached = task.runtime.attached().?;
        task.runtime.restore_catalog = attached.pinned_catalog;
        attached.pinned_catalog = null;
    }
    runtime.startCloseWorker(self.close_threads, task, notifier, retrying) catch {
        if (parks) {
            task.runtime.attached().?.pinned_catalog = task.runtime.restore_catalog;
            task.runtime.restore_catalog = null;
            task.runtime.parked_capabilities.?.release() catch {};
            task.runtime.parked_capabilities = null;
        }
        result.event = failed;
    };
    return result;
}

/// Records the shared copy as it is let go, so that the next open can tell
/// whether anybody wrote since. AgentCore lets go only once everything is
/// saved, so a turn it could not save before is there now. True when the
/// history changed.
pub fn keepVersion(allocator: std.mem.Allocator, task: *task_state.Task, content_id: []const u8) bool {
    const binding = task.durable.shared.binding() orelse return false;
    if (!shared_session.validContentId(content_id)) return false;
    const changed = task_policy.putUnsavedInCopy(task, binding);
    if (changed) binding.published = true;
    // How many messages that version has is known only with one confirmed
    // before.
    const own = binding.own orelse return changed;
    if (std.mem.eql(u8, own.content_id, content_id)) return changed;
    // Only saves a call that AgentCore would refuse; without memory for it the
    // call is made.
    binding.setOwn(allocator, content_id, own.count, own.tail_digest) catch return changed;
    return true;
}

/// Quitting left the last turn out of the shared copy.
pub fn markUnsaved(self: *Runtime, task_id: u64) bool {
    const task = runtime.findTask(self, task_id) orelse return false;
    var last: ?*task_state.RunRecord = null;
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        // Of a message AgentCore did not take in there is nothing to save.
        if (run.refusedInput() != null) continue;
        if (task_state.productTerminalFacts(run) != null and (last == null or run.id > last.?.id)) last = run;
    }
    const run = last orelse return false;
    if (run.shared_copy != .unknown and run.shared_copy != .saved) return false;
    run.shared_copy = .unsaved;
    run.noteProjectionChange();
    return true;
}

pub fn noteWakeupsEnded(self: *Runtime, task_id: u64, count: u32) void {
    const task = runtime.findTask(self, task_id) orelse return;
    task.shared_wakeups_ended = count;
}

/// `asked`: whether somebody waits for it. One that is busy or still being
/// opened is asked about as well, so that who waits is told why; one already
/// let go of is not.
pub const Held = struct { task_id: u64, route_id: u64, asked: bool };

/// Every Task that has its shared Session.
pub fn appendHeld(self: *const Runtime, allocator: std.mem.Allocator, out: *std.ArrayList(Held)) std.mem.Allocator.Error!void {
    for (self.tasks) |entry| if (entry) |task| {
        if (task.sharing != .writer) continue;
        try out.append(allocator, .{
            .task_id = task.durable.id,
            .route_id = task.runtime.routeId(),
            .asked = switch (task.sharing.writer) {
                .syncing, .idle, .busy => true,
                .yielding => false,
            },
        });
    };
}
