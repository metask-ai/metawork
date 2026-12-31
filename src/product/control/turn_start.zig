//! A bounded reader for the local files needed before one Task turn.
const std = @import("std");
const agent = @import("metawork_agent_contract");
const instructions = @import("metawork_product_instructions").source;
const sources = @import("metawork_product_skill").sources;
const skill_ports = @import("metawork_product_skill").ports;
const file_target = @import("product_control_file_target");
const files = @import("files.zig");
const protocol = @import("metawork_product_task").protocol;

pub const max_readers: usize = 4;
pub const notice_after_ms: u64 = 1_000;
pub const deadline_ms: u64 = 10_000;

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

pub const Stage = enum(u8) { global, project, references, discovery, query_wait, query, done };
const QueryState = enum { empty, pending, executing, cancelled };
pub const StartError = error{ Full, Blocked, OutOfMemory, ThreadUnavailable };

pub const Wake = struct {
    context: ?*anyopaque,
    notify_fn: *const fn (?*anyopaque) bool,
};

pub const Ops = struct {
    context: ?*anyopaque = null,
    read_fn: *const fn (?*anyopaque, std.Io, std.mem.Allocator, []const u8, ?[]const u8) anyerror!instructions.SourceResult = read,
    project_fn: *const fn (?*anyopaque, std.Io, std.mem.Allocator, []const u8, []const u8, ?instructions.Observation, ?instructions.Fingerprint, bool) anyerror!instructions.SourceResult = project,
    probe_fn: *const fn (?*anyopaque, std.Io, []const u8) anyerror!void = probe,
    discover_fn: *const fn (?*anyopaque, std.Io, std.mem.Allocator, []const u8, ?[]const u8) anyerror!sources.Discovery = discover,

    fn read(_: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, path: []const u8, root: ?[]const u8) anyerror!instructions.SourceResult {
        return instructions.readOne(io, allocator, path, root);
    }

    fn project(_: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, path: []const u8, root: []const u8, global: ?instructions.Observation, installed: ?instructions.Fingerprint, unattended: bool) anyerror!instructions.SourceResult {
        return instructions.readProjectForTurn(io, allocator, path, root, global, installed, unattended);
    }

    fn probe(_: ?*anyopaque, io: std.Io, root: []const u8) anyerror!void {
        const workspace = try std.Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
        workspace.close(io);
    }

    fn discover(_: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, home: []const u8, root: ?[]const u8) anyerror!sources.Discovery {
        return sources.discover(io, allocator, home, root);
    }
};

const WakeState = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    callback: ?Wake,

    fn notify(self: *WakeState) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.callback) |callback| _ = callback.notify_fn(callback.context);
    }

    fn notifyQuery(context: ?*anyopaque) bool {
        const self: *WakeState = @ptrCast(@alignCast(context.?));
        self.notify();
        return true;
    }

    fn close(self: *WakeState) void {
        self.mutex.lockUncancelable(self.io);
        self.callback = null;
        self.mutex.unlock(self.io);
    }
};

pub const Config = struct {
    home: ?[]const u8,
    root: []const u8,
    task_id: u64 = 0,
    workspace_id: u64 = 0,
    workspace_epoch: u64 = 0,
    binding_epoch: u64 = 0,
    identity: protocol.TurnStartIdentity = .command,
    manual: bool = false,
    unattended: bool = false,
    trusted: bool = false,
    references: []const file_target.Location = &.{},
    builtin_root: ?[]const u8 = null,
    builtin_lifetime: ?agent.CatalogSourceLifetime = null,
    discover_fn: ?*const fn (?*anyopaque, std.Io, std.mem.Allocator, []const u8, ?[]const u8) anyerror!sources.Discovery = null,
    discover_context: ?*anyopaque = null,
    installed: ?instructions.Fingerprint = null,
    now_ms: u64 = 0,
};

pub fn identityEql(left: protocol.TurnStartIdentity, right: protocol.TurnStartIdentity) bool {
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .queued => |value| value.len == right.queued.len and std.mem.eql(u8, value.bytes[0..value.len], right.queued.bytes[0..right.queued.len]),
        .continuation => |value| value == right.continuation,
        .command => true,
    };
}

pub const Job = struct {
    io: std.Io,
    wake: *WakeState,
    ops: Ops,
    discover_fn: *const fn (?*anyopaque, std.Io, std.mem.Allocator, []const u8, ?[]const u8) anyerror!sources.Discovery,
    discover_context: ?*anyopaque,
    home: []u8,
    root: []u8,
    task_id: u64,
    workspace_id: u64,
    workspace_epoch: u64,
    binding_epoch: u64,
    manual: bool,
    unattended: bool,
    installed: ?instructions.Fingerprint,
    identity: protocol.TurnStartIdentity,
    paths: instructions.Paths,
    references: []file_target.Location,
    builtin_root: ?[]u8 = null,
    builtin_lifetime: ?agent.CatalogSourceLifetime = null,
    started_ms: u64,
    query_started_ms: ?u64 = null,
    skip_global: bool = false,
    global_only: bool = false,
    stage: std.atomic.Value(Stage) = .init(.global),
    abandoned: std.atomic.Value(bool) = .init(false),
    local_ready: std.Io.Event = .unset,
    finished: std.Io.Event = .unset,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    query: ?skill_ports.Job = null,
    query_state: QueryState = .empty,
    skip_query: bool = false,
    retired: bool = false,
    thread: ?std.Thread = null,
    global_result: ?instructions.SourceResult = null,
    global_observation: ?instructions.Observation = null,
    project_result: ?instructions.SourceResult = null,
    reference_result: files.ReferenceCheck = .present,
    discovery_ok: bool = false,
    discovery: ?sources.Discovery = null,
    discovery_failure: ?struct { stage: enum { discover, builtin, sources }, err: anyerror } = null,

    fn create(io: std.Io, wake: *WakeState, ops: Ops, config: Config, skip_global: bool, global_only: bool) !*Job {
        const allocator = std.heap.c_allocator;
        const home = try allocator.dupe(u8, config.home orelse "");
        errdefer allocator.free(home);
        const root = try allocator.dupe(u8, config.root);
        errdefer allocator.free(root);
        var paths = try instructions.resolveTaskPaths(allocator, if (config.home != null) home else null, .{
            .root = root,
            .manual = !global_only and config.manual,
            .explicitly_trusted = !global_only and config.trusted,
        });
        errdefer paths.deinit(allocator);
        if (skip_global) {
            if (paths.global) |path| allocator.free(path);
            paths.global = null;
        }
        const source_refs = if (global_only) &[_]file_target.Location{} else config.references;
        const references = try allocator.alloc(file_target.Location, source_refs.len);
        var copied: usize = 0;
        errdefer {
            for (references[0..copied]) |location| location.free(allocator);
            allocator.free(references);
        }
        for (source_refs, 0..) |location, index| {
            references[index] = try location.clone(allocator);
            copied += 1;
        }
        const builtin_root = if (!global_only) (if (config.builtin_root) |path| try allocator.dupe(u8, path) else null) else null;
        errdefer if (builtin_root) |path| allocator.free(path);
        const builtin_lifetime = if (!global_only) config.builtin_lifetime else null;
        if (builtin_lifetime) |lifetime| try lifetime.retain();
        errdefer if (builtin_lifetime) |lifetime| lifetime.release();
        const job = try allocator.create(Job);
        job.* = .{
            .io = io,
            .wake = wake,
            .ops = ops,
            .discover_fn = config.discover_fn orelse ops.discover_fn,
            .discover_context = if (config.discover_fn != null) config.discover_context else ops.context,
            .home = home,
            .root = root,
            .task_id = config.task_id,
            .workspace_id = config.workspace_id,
            .workspace_epoch = config.workspace_epoch,
            .binding_epoch = config.binding_epoch,
            .manual = config.manual,
            .unattended = config.unattended,
            .installed = config.installed,
            .identity = config.identity,
            .paths = paths,
            .references = references,
            .builtin_root = builtin_root,
            .builtin_lifetime = builtin_lifetime,
            .started_ms = config.now_ms,
            .skip_global = skip_global,
            .global_only = global_only,
        };
        return job;
    }

    fn destroy(self: *Job) void {
        const allocator = std.heap.c_allocator;
        if (self.global_result) |*value| value.deinit(allocator);
        if (self.project_result) |*value| value.deinit(allocator);
        if (self.discovery) |*value| value.deinit();
        if (self.builtin_lifetime) |lifetime| lifetime.release();
        if (self.builtin_root) |root| allocator.free(root);
        for (self.references) |location| location.free(allocator);
        allocator.free(self.references);
        self.paths.deinit(allocator);
        allocator.free(self.root);
        allocator.free(self.home);
        allocator.destroy(self);
    }

    fn publish(self: *Job, next: Stage) void {
        self.stage.store(next, .release);
        self.wake.notify();
    }

    fn run(self: *Job) void {
        defer {
            self.stage.store(.done, .release);
            self.finished.set(self.io);
            self.wake.notify();
        }
        const allocator = std.heap.c_allocator;
        if (self.paths.global) |path| {
            self.global_result = self.ops.read_fn(self.ops.context, self.io, allocator, path, null) catch instructions.SourceResult.unavailable();
            self.global_observation = self.global_result.?.observation;
        }
        if (self.global_only) return;
        self.publish(.project);
        if (self.abandoned.load(.acquire)) return;
        if (self.paths.project) |entry| {
            self.project_result = self.ops.project_fn(
                self.ops.context,
                self.io,
                allocator,
                entry.path,
                entry.root,
                self.global_observation,
                self.installed,
                self.unattended,
            ) catch instructions.SourceResult.unavailable();
        }
        self.publish(.references);
        if (self.abandoned.load(.acquire)) return;
        for (self.references) |location| {
            const result = files.checkReferencedFile(self.io, location);
            if (result == .missing) self.reference_result = .missing else if (result == .unresolved and self.reference_result != .missing) self.reference_result = .unresolved;
            if (self.abandoned.load(.acquire)) return;
        }
        self.publish(.discovery);
        if (self.abandoned.load(.acquire)) return;
        discovery: {
            // Every turn probes its working directory before an AgentCore
            // catalog request. Automatic Workspaces still discover personal
            // Skills only; a missing home still needs this local probe.
            self.ops.probe_fn(self.ops.context, self.io, self.root) catch |err| {
                self.discovery_failure = .{ .stage = .discover, .err = err };
                break :discovery;
            };
            if (self.home.len == 0) break :discovery;
            var found = self.discover_fn(self.discover_context, self.io, allocator, self.home, if (self.manual) self.root else null) catch |err| {
                self.discovery_failure = .{ .stage = .discover, .err = err };
                break :discovery;
            };
            if (self.builtin_root) |root| found.appendBuiltin(self.io, root) catch |err| {
                self.discovery_failure = .{ .stage = .builtin, .err = err };
                found.deinit();
                break :discovery;
            };
            _ = found.additionalSources() catch |err| {
                self.discovery_failure = .{ .stage = .sources, .err = err };
                found.deinit();
                break :discovery;
            };
            self.discovery = found;
            self.discovery_ok = true;
        }
        self.publish(.query_wait);
        self.local_ready.set(self.io);
        if (self.abandoned.load(.acquire) or !self.discovery_ok) return;
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.query_state == .empty and !self.skip_query and !self.abandoned.load(.acquire))
                self.condition.waitUncancelable(self.io, &self.mutex);
            const query = self.claimQueryLocked();
            if (query != null) self.stage.store(.query, .release);
            self.mutex.unlock(self.io);
            const value = query orelse return;
            self.wake.notify();
            value.execute_fn(value.context);
            self.mutex.lockUncancelable(self.io);
            self.query_state = .empty;
            const again = !self.skip_query and !self.abandoned.load(.acquire);
            if (again) self.stage.store(.query_wait, .release);
            self.mutex.unlock(self.io);
            if (!again) return;
            self.wake.notify();
        }
    }

    pub fn assignQuery(self: *Job, job: skill_ports.Job, now_ms: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stage.load(.acquire) != .query_wait or self.abandoned.load(.acquire) or self.skip_query or self.query_state != .empty) return false;
        self.query = job;
        self.query_state = .pending;
        self.query_started_ms = now_ms;
        self.condition.signal(self.io);
        return true;
    }

    /// Under the same lock as cancellation, ownership moves once to the
    /// worker. A cancellation that wins first leaves no callable query.
    fn claimQueryLocked(self: *Job) ?skill_ports.Job {
        if (self.query_state != .pending or self.skip_query or self.abandoned.load(.acquire)) return null;
        const job = self.query.?;
        self.query = null;
        self.query_state = .executing;
        return job;
    }

    fn cancelPendingLocked(self: *Job) ?skill_ports.Job {
        if (self.query_state != .pending) return null;
        const job = self.query.?;
        self.query = null;
        self.query_state = .cancelled;
        return job;
    }

    pub fn skipQuery(self: *Job) void {
        self.mutex.lockUncancelable(self.io);
        self.skip_query = true;
        const cancelled = self.cancelPendingLocked();
        self.condition.signal(self.io);
        self.mutex.unlock(self.io);
        if (cancelled) |job| job.cancel_fn(job.context);
    }

    pub fn abandon(self: *Job) void {
        self.abandoned.store(true, .release);
        self.skipQuery();
    }

    pub const TakenSources = struct {
        stage: Stage,
        global: ?instructions.SourceResult,
        project: ?instructions.SourceResult,
    };

    /// Called only by the owner thread after a published stage. The worker
    /// never touches an earlier stage's value after publishing the next one.
    /// Returns the single `stage` observation used to take the sources so
    /// callers never act on a newer stage than the one they harvested from.
    pub fn takeSources(self: *Job) TakenSources {
        const stage = self.stage.load(.acquire);
        const global = if (@intFromEnum(stage) >= @intFromEnum(Stage.project)) self.global_result else null;
        const project = if (@intFromEnum(stage) >= @intFromEnum(Stage.references)) self.project_result else null;
        if (@intFromEnum(stage) >= @intFromEnum(Stage.project)) self.global_result = null;
        if (@intFromEnum(stage) >= @intFromEnum(Stage.references)) self.project_result = null;
        return .{ .stage = stage, .global = global, .project = project };
    }

    pub fn cloneDiscovery(self: *const Job) std.mem.Allocator.Error!?sources.Discovery {
        if (@intFromEnum(self.stage.load(.acquire)) < @intFromEnum(Stage.query_wait)) return null;
        return if (self.discovery) |*found| try found.clone(std.heap.c_allocator) else null;
    }
};

pub const Manager = struct {
    io: std.Io,
    wake: *WakeState,
    ops: Ops,
    jobs: std.ArrayList(*Job) = .empty,
    waits: std.ArrayList(Wait) = .empty,
    bypass_tasks: std.ArrayList(u64) = .empty,
    query_blocked: bool = false,

    pub const Wait = struct {
        task_id: u64,
        identity: protocol.TurnStartIdentity,
        workspace_id: u64 = 0,
        workspace_epoch: u64 = 0,
        binding_epoch: u64 = 0,
        started_ms: u64,
        active: bool = true,
        question: bool = false,
        unreadable_project: bool = false,
        global_unreadable: bool = false,
        unresolved_references: bool = false,
        missing_reference: bool = false,
        returned_to_draft: bool = false,
        send_anyway: bool = false,
        skill_skipped: bool = false,
        sections_key_set: bool = false,
        sections_key: ?[32]u8 = null,
        global_result: ?instructions.SourceResult = null,
        project_result: ?instructions.SourceResult = null,
        previous_unreturned: bool = false,
        capacity_waiting: bool = false,
        capacity_logged: bool = false,
        notice_shown: bool = false,
        revision: u64 = 1,

        pub fn deadlineReached(self: *const Wait, now_ms: u64) bool {
            return now_ms -| self.started_ms >= deadline_ms;
        }

        fn deinit(self: *Wait) void {
            if (self.global_result) |*value| value.deinit(std.heap.c_allocator);
            if (self.project_result) |*value| value.deinit(std.heap.c_allocator);
        }
    };

    pub fn waitFor(self: *Manager, task_id: u64, identity: protocol.TurnStartIdentity, now_ms: u64) !*Wait {
        var index: usize = 0;
        while (index < self.waits.items.len) {
            const wait = &self.waits.items[index];
            if (wait.task_id == task_id and wait.active and identityEql(wait.identity, identity)) return wait;
            // A direct command or continuation has ended if this Task starts
            // a different turn. Its old reader cannot prepare the new one.
            if (wait.task_id == task_id and wait.identity != .queued and !identityEql(wait.identity, identity)) {
                if (self.find(task_id, wait.identity)) |job| self.retire(job);
                wait.deinit();
                _ = self.waits.swapRemove(index);
                continue;
            }
            // A definite missing reference must stay visible until the
            // Renderer has returned that exact stopped message to its draft.
            // The next queued message may start in the meantime.
            if (wait.task_id == task_id and !wait.active and !wait.missing_reference) {
                wait.deinit();
                _ = self.waits.swapRemove(index);
            } else index += 1;
        }
        try self.waits.append(std.heap.c_allocator, .{ .task_id = task_id, .identity = identity, .started_ms = now_ms });
        return &self.waits.items[self.waits.items.len - 1];
    }

    pub fn currentWait(self: *Manager, task_id: u64) ?*Wait {
        var index = self.waits.items.len;
        while (index > 0) {
            index -= 1;
            if (self.waits.items[index].task_id == task_id and self.waits.items[index].active)
                return &self.waits.items[index];
        }
        return null;
    }

    pub fn hasActiveWorkspaceWait(self: *const Manager, workspace_id: u64, now_ms: u64) bool {
        for (self.waits.items) |wait|
            if (wait.active and wait.workspace_id == workspace_id and !wait.deadlineReached(now_ms)) return true;
        return false;
    }

    pub fn dropWait(self: *Manager, task_id: u64, identity: protocol.TurnStartIdentity) void {
        for (self.waits.items, 0..) |wait, index| if (wait.task_id == task_id and identityEql(wait.identity, identity)) {
            self.waits.items[index].deinit();
            _ = self.waits.swapRemove(index);
            return;
        };
    }

    /// Clears retained missing-reference notices for a task (either for the
    /// named queued operation, or for every operation when `operation_id` is
    /// null). Called when that message is retried and accepted, or when the
    /// user sends a new accepted message in the same task.
    pub fn clearMissingReference(self: *Manager, task_id: u64, operation_id: ?[]const u8) void {
        var index: usize = 0;
        while (index < self.waits.items.len) {
            const wait = &self.waits.items[index];
            if (wait.task_id != task_id or !wait.missing_reference) {
                index += 1;
                continue;
            }
            if (operation_id) |target| {
                if (wait.identity != .queued) {
                    index += 1;
                    continue;
                }
                const queued = wait.identity.queued;
                if (!std.mem.eql(u8, queued.bytes[0..queued.len], target)) {
                    index += 1;
                    continue;
                }
            }
            wait.deinit();
            _ = self.waits.swapRemove(index);
        }
    }

    pub fn cancelInput(self: *Manager, task_id: u64, operation_id: []const u8) void {
        for (self.waits.items) |wait| {
            if (wait.task_id != task_id or wait.identity != .queued) continue;
            const queued = wait.identity.queued;
            if (!std.mem.eql(u8, queued.bytes[0..queued.len], operation_id)) continue;
            self.cancelIdentity(task_id, wait.identity);
            return;
        }
    }

    /// Keeps a missing-reference return notice once the Renderer has restored
    /// its stopped message into the draft, dropping any older already-restored
    /// notice for the same task so later returns are never shadowed.
    pub fn markReturnedToDraft(self: *Manager, task_id: u64, operation_id: []const u8) void {
        var matched: ?usize = null;
        for (self.waits.items, 0..) |*wait, index| {
            if (wait.task_id != task_id or wait.identity != .queued) continue;
            const queued = wait.identity.queued;
            if (!std.mem.eql(u8, queued.bytes[0..queued.len], operation_id)) continue;
            if (wait.missing_reference and !wait.active) {
                wait.returned_to_draft = true;
                matched = index;
                break;
            }
            const identity = wait.identity;
            self.cancelIdentity(task_id, identity);
            return;
        }
        const kept = matched orelse return;
        const kept_identity = self.waits.items[kept].identity;
        var index: usize = 0;
        while (index < self.waits.items.len) {
            const wait = &self.waits.items[index];
            if (wait.task_id == task_id and wait.missing_reference and wait.returned_to_draft and !identityEql(wait.identity, kept_identity)) {
                wait.deinit();
                _ = self.waits.swapRemove(index);
                continue;
            }
            index += 1;
        }
    }

    pub fn cancelIdentity(self: *Manager, task_id: u64, identity: protocol.TurnStartIdentity) void {
        if (self.find(task_id, identity)) |job| self.retire(job);
        self.dropWait(task_id, identity);
    }

    pub fn cancelTask(self: *Manager, task_id: u64) void {
        // A worker can outlive the Wait that created it, especially after its
        // catalog query was delivered. Cancel the task's workers as well.
        var job_index: usize = 0;
        while (job_index < self.jobs.items.len) {
            const job = self.jobs.items[job_index];
            if (job.task_id == task_id and !job.retired) {
                self.retire(job);
                if (job_index < self.jobs.items.len and self.jobs.items[job_index] == job)
                    job_index += 1;
            } else job_index += 1;
        }
        var index: usize = 0;
        while (index < self.waits.items.len) {
            const wait = self.waits.items[index];
            if (wait.task_id != task_id) {
                index += 1;
                continue;
            }
            if (self.find(task_id, wait.identity)) |job| self.retire(job);
            self.waits.items[index].deinit();
            _ = self.waits.swapRemove(index);
        }
        self.clearBypass(task_id);
    }

    pub fn hasBypass(self: *const Manager, task_id: u64) bool {
        for (self.bypass_tasks.items) |id| if (id == task_id) return true;
        return false;
    }

    pub fn markBypass(self: *Manager, task_id: u64) !void {
        if (!self.hasBypass(task_id)) try self.bypass_tasks.append(std.heap.c_allocator, task_id);
    }

    pub fn clearBypass(self: *Manager, task_id: u64) void {
        for (self.bypass_tasks.items, 0..) |id, index| if (id == task_id) {
            _ = self.bypass_tasks.swapRemove(index);
            return;
        };
    }

    pub fn find(self: *Manager, task_id: u64, identity: protocol.TurnStartIdentity) ?*Job {
        for (self.jobs.items) |job| if (job.task_id == task_id and identityEql(job.identity, identity) and !job.retired) return job;
        return null;
    }

    pub fn init(io: std.Io, ops: Ops) std.mem.Allocator.Error!Manager {
        const wake = try std.heap.c_allocator.create(WakeState);
        wake.* = .{ .io = io, .callback = null };
        return .{ .io = io, .wake = wake, .ops = ops };
    }

    pub fn setWake(self: *Manager, callback: Wake) void {
        self.wake.mutex.lockUncancelable(self.io);
        self.wake.callback = callback;
        self.wake.mutex.unlock(self.io);
    }

    /// Revoked before the platform relay stops. The lock waits for any
    /// notification already in progress and excludes every later one.
    pub fn revokeWake(self: *Manager) void {
        self.wake.close();
    }

    pub fn queryNotifier(self: *Manager) skill_ports.Notifier {
        return .{ .context = self.wake, .notify_fn = WakeState.notifyQuery };
    }

    fn spawnJob(self: *Manager, config: Config, skip_global: bool, global_only: bool) StartError!*Job {
        const job = Job.create(self.io, self.wake, self.ops, config, skip_global, global_only) catch return error.OutOfMemory;
        self.jobs.append(std.heap.c_allocator, job) catch {
            job.destroy();
            return error.OutOfMemory;
        };
        job.thread = std.Thread.spawn(.{}, Job.run, .{job}) catch {
            _ = self.jobs.pop();
            job.destroy();
            return error.ThreadUnavailable;
        };
        return job;
    }

    pub fn start(self: *Manager, config: Config) StartError!*Job {
        self.reap();
        var active: usize = 0;
        var skip_global = false;
        for (self.jobs.items) |job| {
            if (job.thread == null) continue;
            active += 1;
            const stage = job.stage.load(.acquire);
            if (!job.global_only and
                @intFromEnum(stage) >= @intFromEnum(Stage.project) and
                @intFromEnum(stage) <= @intFromEnum(Stage.discovery) and
                std.mem.eql(u8, job.root, config.root))
            {
                if (config.now_ms -| job.started_ms >= deadline_ms) return error.Blocked;
            }
            if (stage == .global and config.home != null and std.mem.eql(u8, job.home, config.home.?)) {
                if (config.now_ms -| job.started_ms >= deadline_ms)
                    skip_global = true;
            }
        }
        if (active >= max_readers) return error.Full;
        return self.spawnJob(config, skip_global, false);
    }

    /// Starts a reader that only reads the global instructions file when the
    /// workspace itself is blocked by an earlier unreturned reader. Returns
    /// `null` when the home file is already known to be stuck (`skip_global`).
    pub fn startGlobalOnly(self: *Manager, config: Config) StartError!?*Job {
        self.reap();
        var active: usize = 0;
        var skip_global = false;
        for (self.jobs.items) |job| {
            if (job.thread == null) continue;
            active += 1;
            const stage = job.stage.load(.acquire);
            if (stage == .global and config.home != null and std.mem.eql(u8, job.home, config.home.?)) {
                if (config.now_ms -| job.started_ms >= deadline_ms)
                    skip_global = true;
            }
        }
        if (skip_global) return null;
        if (active >= max_readers) return error.Full;
        return try self.spawnJob(config, false, true);
    }

    /// Finished queries no longer block new queries. Every worker also holds
    /// its place in the four-reader accounting until this join reaps it.
    pub fn reap(self: *Manager) void {
        var has_query = false;
        var index: usize = 0;
        while (index < self.jobs.items.len) {
            const job = self.jobs.items[index];
            if (job.thread) |thread| {
                if (job.finished.isSet()) {
                    thread.join();
                    job.thread = null;
                } else if (job.stage.load(.acquire) == .query) has_query = true;
            }
            if (job.thread == null and job.retired) {
                _ = self.jobs.swapRemove(index);
                job.destroy();
            } else index += 1;
        }
        if (!has_query) self.query_blocked = false;
    }

    pub fn noteDeadline(self: *Manager, now_ms: u64) void {
        for (self.jobs.items) |job| {
            if (job.stage.load(.acquire) != .query) continue;
            const since = job.query_started_ms orelse continue;
            if (now_ms -| since >= deadline_ms) self.query_blocked = true;
        }
    }

    pub const GlobalOnlyPoll = struct {
        done: bool,
        global: ?instructions.SourceResult,
    };

    /// Harvests a `global_only` reader using one `stage` observation and
    /// retires it only if that same observation already shows completion,
    /// preventing a stage transition between taking sources and retiring from
    /// discarding a newly written `global_result`.
    pub fn pollGlobalOnly(self: *Manager, job: *Job) GlobalOnlyPoll {
        return self.pollGlobalOnlyWithStageHook(job, null, null);
    }

    fn pollGlobalOnlyWithStageHook(
        self: *Manager,
        job: *Job,
        after_take: ?*const fn (?*anyopaque) void,
        hook_ctx: ?*anyopaque,
    ) GlobalOnlyPoll {
        const taken = job.takeSources();
        if (after_take) |hook| hook(hook_ctx);
        const done = @intFromEnum(taken.stage) >= @intFromEnum(Stage.project);
        if (done) self.retire(job);
        return .{ .done = done, .global = taken.global };
    }

    pub fn retire(self: *Manager, job: *Job) void {
        _ = self.retireInner(job, false);
    }

    /// Retires `job`, harvesting any sources available once any finished thread
    /// has been joined so a just-completed read is never destroyed uncollected.
    pub fn retireTakingSources(self: *Manager, job: *Job) Job.TakenSources {
        return self.retireInner(job, true);
    }

    fn retireInner(self: *Manager, job: *Job, take_sources: bool) Job.TakenSources {
        job.abandon();
        job.retired = true;
        // A query_wait or done worker has no disk or link call left.
        // Cancellation wakes query_wait, so reclaim its slot before the next
        // Task asks for one; a query already executing remains asynchronous.
        if (job.thread) |thread| {
            const stage = job.stage.load(.acquire);
            if (stage == .query_wait or stage == .done or job.finished.isSet()) {
                thread.join();
                job.thread = null;
            }
        }
        const taken = if (take_sources) job.takeSources() else Job.TakenSources{
            .stage = job.stage.load(.acquire),
            .global = null,
            .project = null,
        };
        for (self.jobs.items, 0..) |candidate, index| if (candidate == job) {
            if (job.thread != null) return taken;
            _ = self.jobs.swapRemove(index);
            job.destroy();
            return taken;
        };
        return taken;
    }

    /// Call after the execution owner closed its link. Query callers have
    /// received `link_closed`; local disk calls can still be stuck forever.
    /// The caller uses the existing process-exit path if any were detached.
    pub fn deinitAfterLink(self: *Manager) bool {
        self.revokeWake();
        var detached = false;
        for (self.jobs.items) |job| {
            job.abandon();
            if (job.thread) |thread| {
                const stage = job.stage.load(.acquire);
                if (stage == .query or stage == .query_wait or stage == .done or job.finished.isSet()) {
                    thread.join();
                    job.thread = null;
                } else {
                    thread.detach();
                    detached = true;
                }
            }
            if (job.thread == null) job.destroy();
        }
        self.jobs.deinit(std.heap.c_allocator);
        for (self.waits.items) |*wait| wait.deinit();
        self.waits.deinit(std.heap.c_allocator);
        self.bypass_tasks.deinit(std.heap.c_allocator);
        if (!detached) std.heap.c_allocator.destroy(self.wake);
        self.* = undefined;
        return detached;
    }
};

const FakeProbe = struct {
    fn succeeds(_: ?*anyopaque, _: std.Io, _: []const u8) anyerror!void {}
};

fn waitEventWithin(event: *std.Io.Event, io: std.Io) !void {
    const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(30), .clock = .boot } }).toDeadline(io);
    while (!event.isSet()) {
        event.waitTimeout(io, deadline) catch |err| {
            if (err != error.Timeout) return err;
            if (std.Io.Timestamp.now(io, .boot).nanoseconds >= deadline.deadline.raw.nanoseconds)
                return error.Timeout;
        };
    }
}

test "four active readers bound blocked work and completion returns a slot" {
    const Harness = struct {
        fn discover(_: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, _: []const u8, _: ?[]const u8) anyerror!sources.Discovery {
            return .{ .allocator = allocator, .default_user = .missing, .default_workspace = .missing };
        }
    };
    var manager = try Manager.init(std.testing.io, .{ .discover_fn = Harness.discover, .probe_fn = FakeProbe.succeeds });
    defer _ = manager.deinitAfterLink();
    var jobs: [max_readers]*Job = undefined;
    for (&jobs, 0..) |*job, index| {
        var root: [32]u8 = undefined;
        var home: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&root, "/workspace-{d}", .{index});
        const personal = try std.fmt.bufPrint(&home, "/home-{d}", .{index});
        job.* = try manager.start(.{ .home = personal, .root = name, .manual = true });
    }
    try std.testing.expectError(error.Full, manager.start(.{ .home = "/home-5", .root = "/fifth", .manual = true }));
    jobs[0].local_ready.waitUncancelable(std.testing.io);
    jobs[0].skipQuery();
    jobs[0].finished.waitUncancelable(std.testing.io);
    manager.reap();
    const fifth = try manager.start(.{ .home = "/home-5", .root = "/fifth", .manual = true });
    fifth.local_ready.waitUncancelable(std.testing.io);
    for (jobs[1..]) |job| {
        job.local_ready.waitUncancelable(std.testing.io);
        job.skipQuery();
    }
    fifth.skipQuery();
    for (jobs[1..]) |job| job.finished.waitUncancelable(std.testing.io);
    fifth.finished.waitUncancelable(std.testing.io);
    manager.reap();
}

test "four completed queries release their reader slots on task cancellation without a clock tick" {
    const Query = struct {
        done: std.atomic.Value(bool) = .init(false),
        fn execute(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.done.store(true, .release);
        }
        fn cancel(_: *anyopaque) void {}
        fn port(self: *@This()) skill_ports.Job {
            return .{ .identity = self, .context = self, .execute_fn = execute, .cancel_fn = cancel };
        }
    };
    const Harness = struct {
        jobs: [max_readers]?*Job = @splat(null),
        queries: [max_readers]?*Query = @splat(null),
        watch: std.atomic.Value(bool) = .init(false),
        all_ready: std.Io.Event = .unset,
        fn discover(_: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, _: []const u8, _: ?[]const u8) anyerror!sources.Discovery {
            return .{ .allocator = allocator, .default_user = .missing, .default_workspace = .missing };
        }
        fn notify(context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (!self.watch.load(.acquire)) return true;
            for (self.jobs, self.queries) |job, query| {
                if (job == null or query == null or !query.?.done.load(.acquire) or job.?.stage.load(.acquire) != .query_wait) return true;
            }
            self.all_ready.set(std.testing.io);
            return true;
        }
    };
    var harness: Harness = .{};
    var manager = try Manager.init(std.testing.io, .{ .discover_fn = Harness.discover, .probe_fn = FakeProbe.succeeds });
    defer _ = manager.deinitAfterLink();
    manager.setWake(.{ .context = &harness, .notify_fn = Harness.notify });
    var queries: [max_readers]Query = @splat(.{});
    for (0..max_readers) |index| {
        const task_id: u64 = @intCast(index + 1);
        _ = try manager.waitFor(task_id, .command, 100);
        const job = try manager.start(.{ .home = "/home", .root = "/workspace", .task_id = task_id, .now_ms = 100 });
        try waitEventWithin(&job.local_ready, std.testing.io);
        harness.jobs[index] = job;
        harness.queries[index] = &queries[index];
    }
    harness.watch.store(true, .release);
    for (harness.jobs, 0..) |job, index| try std.testing.expect(job.?.assignQuery(queries[index].port(), 100));
    try waitEventWithin(&harness.all_ready, std.testing.io);
    manager.revokeWake();
    try std.testing.expectError(error.Full, manager.start(.{ .home = "/home", .root = "/fifth", .task_id = 5, .now_ms = 100 }));
    for (1..max_readers + 1) |task_id| manager.cancelTask(@intCast(task_id));
    const fifth = try manager.start(.{ .home = "/home", .root = "/fifth", .task_id = 5, .now_ms = 100 });
    fifth.skipQuery();
    try waitEventWithin(&fifth.finished, std.testing.io);
}

test "a disconnected directory is isolated before catalog discovery" {
    const Harness = struct {
        blocked: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        scans: std.atomic.Value(u32) = .init(0),

        fn read(context: ?*anyopaque, io: std.Io, _: std.mem.Allocator, _: []const u8, root: ?[]const u8) anyerror!instructions.SourceResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (root != null and std.mem.eql(u8, root.?, "/unreachable")) {
                self.blocked.set(io);
                self.release.waitUncancelable(io);
            }
            return .{ .observation = .absent, .outcome = .absent };
        }

        fn project(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, path: []const u8, root: []const u8, _: ?instructions.Observation, _: ?instructions.Fingerprint, _: bool) anyerror!instructions.SourceResult {
            return read(context, io, allocator, path, root);
        }

        fn discover(context: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, _: []const u8, _: ?[]const u8) anyerror!sources.Discovery {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.scans.fetchAdd(1, .acq_rel);
            return .{ .allocator = allocator, .default_user = .missing, .default_workspace = .missing };
        }
    };
    var harness: Harness = .{};
    var manager = try Manager.init(std.testing.io, .{ .context = &harness, .read_fn = Harness.read, .project_fn = Harness.project, .discover_fn = Harness.discover, .probe_fn = FakeProbe.succeeds });
    defer _ = manager.deinitAfterLink();
    defer harness.release.set(std.testing.io);
    const broken = try manager.start(.{ .home = "/home", .root = "/unreachable", .manual = true, .trusted = true });
    errdefer {
        harness.release.set(std.testing.io);
        broken.skipQuery();
        broken.finished.waitUncancelable(std.testing.io);
    }
    try waitEventWithin(&harness.blocked, std.testing.io);
    const other = try manager.start(.{ .home = "/home", .root = "/healthy", .manual = true, .trusted = true });
    try waitEventWithin(&other.local_ready, std.testing.io);
    try std.testing.expectEqual(@as(u32, 1), harness.scans.load(.acquire));
    try std.testing.expectError(error.Blocked, manager.start(.{ .home = "/home", .root = "/unreachable", .now_ms = deadline_ms }));
    other.skipQuery();
    harness.release.set(std.testing.io);
    try waitEventWithin(&broken.local_ready, std.testing.io);
    broken.skipQuery();
    try waitEventWithin(&broken.finished, std.testing.io);
    try waitEventWithin(&other.finished, std.testing.io);
    manager.reap();
}

test "global-only reader reads home without touching a blocked workspace and returns its slot" {
    const Harness = struct {
        project_blocked: std.Io.Event = .unset,
        project_release: std.Io.Event = .unset,
        global_blocked: std.Io.Event = .unset,
        global_release: std.Io.Event = .unset,
        block_global: std.atomic.Value(bool) = .init(false),
        project_calls: std.atomic.Value(u32) = .init(0),
        probe_calls: std.atomic.Value(u32) = .init(0),
        discover_calls: std.atomic.Value(u32) = .init(0),

        fn read(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, path: []const u8, root: ?[]const u8) anyerror!instructions.SourceResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (root == null) {
                if (self.block_global.load(.acquire)) {
                    self.global_blocked.set(io);
                    self.global_release.waitUncancelable(io);
                }
                const file_path = try allocator.dupe(u8, path);
                errdefer allocator.free(file_path);
                const body = try allocator.dupe(u8, "Global rule.");
                return .{
                    .observation = .{ .file = .{ .size = body.len, .mtime_ns = 1 } },
                    .outcome = .{ .document = .{ .path = file_path, .text = body, .truncated = false } },
                };
            }
            return .{ .observation = .absent, .outcome = .absent };
        }

        fn project(context: ?*anyopaque, io: std.Io, _: std.mem.Allocator, _: []const u8, _: []const u8, _: ?instructions.Observation, _: ?instructions.Fingerprint, _: bool) anyerror!instructions.SourceResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.project_calls.fetchAdd(1, .acq_rel);
            self.project_blocked.set(io);
            self.project_release.waitUncancelable(io);
            return .{ .observation = .absent, .outcome = .absent };
        }

        fn probe(context: ?*anyopaque, _: std.Io, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.probe_calls.fetchAdd(1, .acq_rel);
        }

        fn discover(context: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, _: []const u8, _: ?[]const u8) anyerror!sources.Discovery {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.discover_calls.fetchAdd(1, .acq_rel);
            return .{ .allocator = allocator, .default_user = .missing, .default_workspace = .missing };
        }
    };
    var harness: Harness = .{};
    var manager = try Manager.init(std.testing.io, .{
        .context = &harness,
        .read_fn = Harness.read,
        .project_fn = Harness.project,
        .probe_fn = Harness.probe,
        .discover_fn = Harness.discover,
    });
    defer _ = manager.deinitAfterLink();
    defer {
        harness.project_release.set(std.testing.io);
        harness.global_release.set(std.testing.io);
    }

    const stuck = try manager.start(.{ .home = "/home", .root = "/stuck", .manual = true, .trusted = true, .now_ms = 0 });
    try waitEventWithin(&harness.project_blocked, std.testing.io);
    try std.testing.expectError(error.Blocked, manager.start(.{ .home = "/home", .root = "/stuck", .manual = true, .trusted = true, .now_ms = deadline_ms }));

    const global_only = (try manager.startGlobalOnly(.{ .home = "/home", .root = "/stuck", .manual = true, .trusted = true, .now_ms = deadline_ms })).?;
    try waitEventWithin(&global_only.finished, std.testing.io);
    const taken = global_only.takeSources();
    try std.testing.expect(taken.global != null);
    var g = taken.global.?;
    defer g.deinit(std.heap.c_allocator);
    try std.testing.expectEqualStrings("Global rule.", g.outcome.document.text);
    try std.testing.expect(taken.project == null);
    try std.testing.expectEqual(@as(u32, 1), harness.project_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), harness.probe_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), harness.discover_calls.load(.acquire));
    manager.retire(global_only);
    try std.testing.expectEqual(@as(usize, 1), manager.jobs.items.len);

    // When home itself is also stuck past deadline, startGlobalOnly skips without spawning.
    harness.block_global.store(true, .release);
    const stuck_global = (try manager.startGlobalOnly(.{ .home = "/home", .root = "/stuck", .now_ms = deadline_ms })).?;
    try waitEventWithin(&harness.global_blocked, std.testing.io);
    try std.testing.expectEqual(@as(?*Job, null), try manager.startGlobalOnly(.{ .home = "/home", .root = "/stuck", .now_ms = deadline_ms * 2 }));
    harness.global_release.set(std.testing.io);
    harness.project_release.set(std.testing.io);
    try waitEventWithin(&stuck_global.finished, std.testing.io);
    try waitEventWithin(&stuck.local_ready, std.testing.io);
    stuck.skipQuery();
    try waitEventWithin(&stuck.finished, std.testing.io);
    manager.retire(stuck_global);
    manager.retire(stuck);
    manager.reap();
    try std.testing.expectEqual(@as(usize, 0), manager.jobs.items.len);
}

test "global-only poll uses one stage observation and retireTakingSources keeps finished global" {
    const Harness = struct {
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        job: ?*Job = null,

        fn read(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, path: []const u8, root: ?[]const u8) anyerror!instructions.SourceResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (root == null) {
                self.entered.set(io);
                self.release.waitUncancelable(io);
                const file_path = try allocator.dupe(u8, path);
                errdefer allocator.free(file_path);
                const body = try allocator.dupe(u8, "Global rule.");
                return .{
                    .observation = .{ .file = .{ .size = body.len, .mtime_ns = 1 } },
                    .outcome = .{ .document = .{ .path = file_path, .text = body, .truncated = false } },
                };
            }
            return .{ .observation = .absent, .outcome = .absent };
        }

        fn releaseAndWaitDone(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.release.set(std.testing.io);
            waitEventWithin(&self.job.?.finished, std.testing.io) catch unreachable;
        }
    };
    var harness: Harness = .{};
    var manager = try Manager.init(std.testing.io, .{
        .context = &harness,
        .read_fn = Harness.read,
        .probe_fn = FakeProbe.succeeds,
    });
    defer _ = manager.deinitAfterLink();
    defer harness.release.set(std.testing.io);

    // 1. Deterministically force stage to transition .global -> .done right
    //    between takeSources() and the completion check: pollGlobalOnly must
    //    not retire the job based on the newer stage and discard global_result.
    const job1 = (try manager.startGlobalOnly(.{ .home = "/home", .root = "/stuck", .now_ms = 0 })).?;
    harness.job = job1;
    try waitEventWithin(&harness.entered, std.testing.io);
    const first = manager.pollGlobalOnlyWithStageHook(job1, Harness.releaseAndWaitDone, &harness);
    try std.testing.expect(!first.done);
    try std.testing.expect(first.global == null);
    try std.testing.expectEqual(@as(usize, 1), manager.jobs.items.len);

    const second = manager.pollGlobalOnly(job1);
    try std.testing.expect(second.done);
    try std.testing.expect(second.global != null);
    var g1 = second.global.?;
    defer g1.deinit(std.heap.c_allocator);
    try std.testing.expectEqualStrings("Global rule.", g1.outcome.document.text);
    try std.testing.expectEqual(@as(usize, 0), manager.jobs.items.len);

    // 2. retireTakingSources harvests a finished global_only result before
    //    destroying the job.
    harness.entered = .unset;
    harness.release = .unset;
    const job2 = (try manager.startGlobalOnly(.{ .home = "/home", .root = "/stuck", .now_ms = 0 })).?;
    try waitEventWithin(&harness.entered, std.testing.io);
    harness.release.set(std.testing.io);
    try waitEventWithin(&job2.finished, std.testing.io);
    const retired = manager.retireTakingSources(job2);
    try std.testing.expect(retired.global != null);
    var g2 = retired.global.?;
    defer g2.deinit(std.heap.c_allocator);
    try std.testing.expectEqualStrings("Global rule.", g2.outcome.document.text);
    try std.testing.expectEqual(@as(usize, 0), manager.jobs.items.len);
}

test "a stuck home file does not mark the working directory as stuck" {
    const Harness = struct {
        blocked: std.Io.Event = .unset,
        release: std.Io.Event = .unset,

        fn read(context: ?*anyopaque, io: std.Io, _: std.mem.Allocator, path: []const u8, root: ?[]const u8) anyerror!instructions.SourceResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (root == null and std.mem.eql(u8, std.fs.path.basename(std.fs.path.dirname(path) orelse ""), ".metawork")) {
                self.blocked.set(io);
                self.release.waitUncancelable(io);
            }
            return .{ .observation = .absent, .outcome = .absent };
        }

        fn project(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, path: []const u8, root: []const u8, _: ?instructions.Observation, _: ?instructions.Fingerprint, _: bool) anyerror!instructions.SourceResult {
            return read(context, io, allocator, path, root);
        }

        fn discover(_: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, _: []const u8, _: ?[]const u8) anyerror!sources.Discovery {
            return .{ .allocator = allocator, .default_user = .missing, .default_workspace = .missing };
        }
    };
    var harness: Harness = .{};
    var manager = try Manager.init(std.testing.io, .{ .context = &harness, .read_fn = Harness.read, .project_fn = Harness.project, .discover_fn = Harness.discover, .probe_fn = FakeProbe.succeeds });
    defer _ = manager.deinitAfterLink();
    defer harness.release.set(std.testing.io);
    const first = try manager.start(.{ .home = "/home", .root = "/workspace", .manual = true, .trusted = true });
    try waitEventWithin(&harness.blocked, std.testing.io);
    const second = try manager.start(.{ .home = "/home", .root = "/workspace", .manual = true, .trusted = true, .now_ms = deadline_ms });
    try waitEventWithin(&second.local_ready, std.testing.io);
    try std.testing.expect(second.skip_global);
    try std.testing.expect(second.project_result != null);
    second.skipQuery();
    harness.release.set(std.testing.io);
    try waitEventWithin(&first.local_ready, std.testing.io);
    first.skipQuery();
    try waitEventWithin(&first.finished, std.testing.io);
    try waitEventWithin(&second.finished, std.testing.io);
}

test "concurrent turns in one healthy directory may read independently" {
    const Harness = struct {
        fn discover(_: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, _: []const u8, _: ?[]const u8) anyerror!sources.Discovery {
            return .{ .allocator = allocator, .default_user = .missing, .default_workspace = .missing };
        }
    };
    var manager = try Manager.init(std.testing.io, .{ .discover_fn = Harness.discover, .probe_fn = FakeProbe.succeeds });
    defer _ = manager.deinitAfterLink();
    const first = try manager.start(.{ .home = "/home-one", .root = "/workspace", .manual = true });
    const second = try manager.start(.{ .home = "/home-two", .root = "/workspace", .manual = true });
    first.local_ready.waitUncancelable(std.testing.io);
    second.local_ready.waitUncancelable(std.testing.io);
    first.skipQuery();
    second.skipQuery();
    first.finished.waitUncancelable(std.testing.io);
    second.finished.waitUncancelable(std.testing.io);
}

test "an automatic turn checks its root but discovers only personal Skills" {
    const Harness = struct {
        saw_personal_only: std.atomic.Value(bool) = .init(false),

        fn discover(context: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, _: []const u8, root: ?[]const u8) anyerror!sources.Discovery {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.saw_personal_only.store(root == null, .release);
            return .{ .allocator = allocator, .default_user = .missing, .default_workspace = .disabled };
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var harness: Harness = .{};
    var manager = try Manager.init(std.testing.io, .{ .context = &harness, .discover_fn = Harness.discover });
    defer _ = manager.deinitAfterLink();
    const job = try manager.start(.{ .home = root, .root = root });
    job.local_ready.waitUncancelable(std.testing.io);
    try std.testing.expect(harness.saw_personal_only.load(.acquire));
    job.skipQuery();
    job.finished.waitUncancelable(std.testing.io);
}

test "a turn without a home still probes its working directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "gone", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, "gone", std.testing.allocator);
    defer std.testing.allocator.free(root);
    try tmp.dir.deleteDir(std.testing.io, "gone");
    var manager = try Manager.init(std.testing.io, .{});
    defer _ = manager.deinitAfterLink();
    const job = try manager.start(.{ .home = null, .root = root, .manual = false });
    job.local_ready.waitUncancelable(std.testing.io);
    try std.testing.expect(job.discovery_failure != null);
    try std.testing.expectEqual(.discover, job.discovery_failure.?.stage);
    job.skipQuery();
    job.finished.waitUncancelable(std.testing.io);
}

test "a missing reference stays returnable while the next message waits" {
    var manager = try Manager.init(std.testing.io, .{});
    defer _ = manager.deinitAfterLink();
    var first_bytes: [64]u8 = @splat(0);
    @memcpy(first_bytes[0..5], "first");
    var second_bytes: [64]u8 = @splat(0);
    @memcpy(second_bytes[0..6], "second");
    const first: protocol.TurnStartIdentity = .{ .queued = .{ .bytes = first_bytes, .len = 5 } };
    const second: protocol.TurnStartIdentity = .{ .queued = .{ .bytes = second_bytes, .len = 6 } };
    const returned = try manager.waitFor(7, first, 1);
    returned.active = false;
    returned.missing_reference = true;
    _ = try manager.waitFor(7, second, 2);
    try std.testing.expectEqual(@as(usize, 2), manager.waits.items.len);
    manager.cancelInput(7, "first");
    try std.testing.expectEqual(@as(usize, 1), manager.waits.items.len);
    try std.testing.expect(identityEql(manager.waits.items[0].identity, second));
}

test "an ended direct turn cannot keep an old wait or reader slot" {
    var manager = try Manager.init(std.testing.io, .{});
    defer _ = manager.deinitAfterLink();
    _ = try manager.waitFor(7, .command, 1);
    manager.cancelIdentity(7, .command);
    try std.testing.expect(manager.currentWait(7) == null);
    _ = try manager.waitFor(7, .{ .continuation = 10 }, 2);
    _ = try manager.waitFor(7, .{ .continuation = 11 }, 3);
    try std.testing.expectEqual(@as(usize, 1), manager.waits.items.len);
    try std.testing.expect(identityEql(manager.waits.items[0].identity, .{ .continuation = 11 }));
}

test "a late catalog query blocks new queries until it returns" {
    const Harness = struct {
        started: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        returned: std.Io.Event = .unset,

        fn discover(_: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, _: []const u8, _: ?[]const u8) anyerror!sources.Discovery {
            return .{ .allocator = allocator, .default_user = .missing, .default_workspace = .missing };
        }
        fn query(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.started.set(std.testing.io);
            self.release.waitUncancelable(std.testing.io);
            self.returned.set(std.testing.io);
        }
        fn cancel(_: *anyopaque) void {}
    };
    var harness: Harness = .{};
    var manager = try Manager.init(std.testing.io, .{ .discover_fn = Harness.discover, .probe_fn = FakeProbe.succeeds });
    defer _ = manager.deinitAfterLink();
    const job = try manager.start(.{ .home = "/home", .root = "/workspace", .manual = true, .now_ms = 1 });
    errdefer {
        harness.release.set(std.testing.io);
        job.skipQuery();
        job.finished.waitUncancelable(std.testing.io);
    }
    try waitEventWithin(&job.local_ready, std.testing.io);
    try std.testing.expect(job.assignQuery(.{ .identity = &harness, .context = &harness, .execute_fn = Harness.query, .cancel_fn = Harness.cancel }, 1));
    try waitEventWithin(&harness.started, std.testing.io);
    manager.noteDeadline(deadline_ms + 1);
    try std.testing.expect(manager.query_blocked);
    harness.release.set(std.testing.io);
    try waitEventWithin(&harness.returned, std.testing.io);
    job.skipQuery();
    try waitEventWithin(&job.finished, std.testing.io);
    manager.reap();
    try std.testing.expect(!manager.query_blocked);
}

test "a pending catalog query is either cancelled or claimed exactly once" {
    const Harness = struct {
        cancelled: usize = 0,
        executed: usize = 0,

        fn execute(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.executed += 1;
        }
        fn cancel(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.cancelled += 1;
        }
        fn port(self: *@This()) skill_ports.Job {
            return .{ .identity = self, .context = self, .execute_fn = execute, .cancel_fn = cancel };
        }
    };
    var manager = try Manager.init(std.testing.io, .{});
    defer _ = manager.deinitAfterLink();
    var harness: Harness = .{};
    const cancelled = try Job.create(std.testing.io, manager.wake, .{}, .{ .home = "/home", .root = "/workspace" }, false, false);
    defer cancelled.destroy();
    cancelled.stage.store(.query_wait, .release);
    try std.testing.expect(cancelled.assignQuery(harness.port(), 1));
    cancelled.abandon();
    cancelled.mutex.lockUncancelable(std.testing.io);
    const no_query = cancelled.claimQueryLocked();
    cancelled.mutex.unlock(std.testing.io);
    try std.testing.expect(no_query == null);
    try std.testing.expectEqual(@as(usize, 1), harness.cancelled);
    try std.testing.expectEqual(@as(usize, 0), harness.executed);

    const claimed = try Job.create(std.testing.io, manager.wake, .{}, .{ .home = "/home", .root = "/workspace" }, false, false);
    defer claimed.destroy();
    claimed.stage.store(.query_wait, .release);
    try std.testing.expect(claimed.assignQuery(harness.port(), 2));
    claimed.mutex.lockUncancelable(std.testing.io);
    const query = claimed.claimQueryLocked().?;
    claimed.mutex.unlock(std.testing.io);
    claimed.abandon();
    query.execute_fn(query.context);
    try std.testing.expectEqual(@as(usize, 1), harness.cancelled);
    try std.testing.expectEqual(@as(usize, 1), harness.executed);
}

test "reader revocation does not wait for a host wake" {
    const Harness = struct {
        host_lock: std.Io.Mutex = .init,
        posted: std.Io.Event = .unset,
        delivered: std.Io.Event = .unset,
        revoked: std.Io.Event = .unset,

        fn request(context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.posted.set(std.testing.io);
            return true;
        }
        fn relay(self: *@This()) void {
            self.posted.waitUncancelable(std.testing.io);
            self.host_lock.lockUncancelable(std.testing.io);
            self.host_lock.unlock(std.testing.io);
            self.delivered.set(std.testing.io);
        }
        fn reader(state: *WakeState) void {
            state.notify();
        }
        fn revoke(self: *@This(), state: *WakeState) void {
            state.close();
            self.revoked.set(std.testing.io);
        }
    };
    var harness: Harness = .{};
    var wake: WakeState = .{ .io = std.testing.io, .callback = .{ .context = &harness, .notify_fn = Harness.request } };
    harness.host_lock.lockUncancelable(std.testing.io);
    const relay = try std.Thread.spawn(.{}, Harness.relay, .{&harness});
    const reader = try std.Thread.spawn(.{}, Harness.reader, .{&wake});
    // A real Host wake remains behind host_lock. The revocation must finish
    // first. With a direct Host callback the reader holds the revocation
    // lock while waiting on host_lock; the timed event fails the test.
    harness.posted.waitUncancelable(std.testing.io);
    const revoker = try std.Thread.spawn(.{}, Harness.revoke, .{ &harness, &wake });
    const revoked = waitEventWithin(&harness.revoked, std.testing.io);
    harness.host_lock.unlock(std.testing.io);
    reader.join();
    revoker.join();
    relay.join();
    try revoked;
    try std.testing.expect(harness.delivered.isSet());
}

test "a disk read returning after wake revocation never calls the stopped relay" {
    const Harness = struct {
        started: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        calls: std.atomic.Value(u32) = .init(0),

        fn read(context: ?*anyopaque, io: std.Io, _: std.mem.Allocator, _: []const u8, _: ?[]const u8) anyerror!instructions.SourceResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.started.set(io);
            self.release.waitUncancelable(io);
            return instructions.SourceResult.unavailable();
        }

        fn discover(_: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, _: []const u8, _: ?[]const u8) anyerror!sources.Discovery {
            return .{ .allocator = allocator, .default_user = .missing, .default_workspace = .missing };
        }

        fn notify(context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.calls.fetchAdd(1, .monotonic);
            return true;
        }
    };
    var harness: Harness = .{};
    var manager = try Manager.init(std.testing.io, .{ .context = &harness, .read_fn = Harness.read, .discover_fn = Harness.discover, .probe_fn = FakeProbe.succeeds });
    defer _ = manager.deinitAfterLink();
    defer harness.release.set(std.testing.io);
    manager.setWake(.{ .context = &harness, .notify_fn = Harness.notify });
    const job = try manager.start(.{ .home = "/home", .root = "/workspace" });
    try waitEventWithin(&harness.started, std.testing.io);
    manager.revokeWake();
    job.skipQuery();
    harness.release.set(std.testing.io);
    try waitEventWithin(&job.finished, std.testing.io);
    manager.reap();
    try std.testing.expectEqual(@as(u32, 0), harness.calls.load(.acquire));
}

test "a stale catalog query reuses this turn's discovery and deadline" {
    const Harness = struct {
        discovery_reads: std.atomic.Value(u32) = .init(0),
        query_calls: std.atomic.Value(u32) = .init(0),
        ready_again: std.Io.Event = .unset,
        second_done: std.Io.Event = .unset,

        fn discover(context: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, _: []const u8, _: ?[]const u8) anyerror!sources.Discovery {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.discovery_reads.fetchAdd(1, .monotonic);
            var found: sources.Discovery = .{ .allocator = allocator, .default_user = .missing, .default_workspace = .missing };
            found.owned_sources[0] = .{ .canonical_root = try allocator.dupe(u8, "/known-source"), .scope = .user, .source_instance_id = sources.builtin_source_instance_id, .priority = 0 };
            found.count = 1;
            return found;
        }

        fn notify(context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.query_calls.load(.acquire) == 1) self.ready_again.set(std.testing.io);
            return true;
        }

        fn query(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.query_calls.fetchAdd(1, .acq_rel) == 1) self.second_done.set(std.testing.io);
        }

        fn cancel(_: *anyopaque) void {}

        fn port(self: *@This()) skill_ports.Job {
            return .{ .identity = self, .context = self, .execute_fn = query, .cancel_fn = cancel };
        }
    };
    var harness: Harness = .{};
    var manager = try Manager.init(std.testing.io, .{ .context = &harness, .discover_fn = Harness.discover, .probe_fn = FakeProbe.succeeds });
    defer _ = manager.deinitAfterLink();
    manager.setWake(.{ .context = &harness, .notify_fn = Harness.notify });
    const wait = try manager.waitFor(7, .command, 1_234);
    const reader = try manager.start(.{ .home = "/home", .root = "/workspace", .task_id = 7, .now_ms = 1_234 });
    try waitEventWithin(&reader.local_ready, std.testing.io);
    var first = (try reader.cloneDiscovery()).?;
    defer first.deinit();
    try std.testing.expectEqualStrings("/known-source", (try first.additionalSources())[0].canonical_root);
    try std.testing.expect(reader.assignQuery(harness.port(), 1_500));
    try waitEventWithin(&harness.ready_again, std.testing.io);
    var restarted = (try reader.cloneDiscovery()).?;
    defer restarted.deinit();
    try std.testing.expectEqualStrings("/known-source", (try restarted.additionalSources())[0].canonical_root);
    try std.testing.expect(reader.assignQuery(harness.port(), 2_000));
    try waitEventWithin(&harness.second_done, std.testing.io);
    reader.skipQuery();
    try waitEventWithin(&reader.finished, std.testing.io);
    try std.testing.expectEqual(@as(u32, 1), harness.discovery_reads.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), harness.query_calls.load(.acquire));
    try std.testing.expectEqual(@as(u64, 1_234), wait.started_ms);
    try std.testing.expectEqual(@as(u64, 1_234), reader.started_ms);
    try std.testing.expect(!wait.deadlineReached(11_233));
    try std.testing.expect(wait.deadlineReached(11_234));
}

test "turn-start detached reader does not touch freed wake context after deinitAfterLink" {
    const WakeTarget = struct {
        calls: std.atomic.Value(usize) = .init(0),
        fn notify(context: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.calls.fetchAdd(1, .acq_rel);
            return true;
        }
    };
    const Blocker = struct {
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        exited: std.Io.Event = .unset,
        fn discover(
            context: ?*anyopaque,
            io: std.Io,
            _: std.mem.Allocator,
            _: []const u8,
            _: ?[]const u8,
        ) anyerror!sources.Discovery {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.entered.set(io);
            self.release.waitUncancelable(io);
            self.exited.set(io);
            return error.Unavailable;
        }
    };
    var blocker: Blocker = .{};
    const target = try std.testing.allocator.create(WakeTarget);
    defer std.testing.allocator.destroy(target);
    target.* = .{};
    var manager = try Manager.init(std.testing.io, .{ .probe_fn = FakeProbe.succeeds });
    manager.setWake(.{ .context = target, .notify_fn = WakeTarget.notify });
    const job = try manager.start(.{
        .home = "/tmp",
        .root = "/tmp",
        .task_id = 1,
        .workspace_id = 1,
        .workspace_epoch = 1,
        .binding_epoch = 1,
        .identity = .command,
        .discover_fn = Blocker.discover,
        .discover_context = &blocker,
    });
    blocker.entered.waitUncancelable(std.testing.io);
    const detached = manager.deinitAfterLink();
    try std.testing.expect(detached);
    const calls_after_deinit = target.calls.load(.acquire);
    blocker.release.set(std.testing.io);
    blocker.exited.waitUncancelable(std.testing.io);
    job.local_ready.waitUncancelable(std.testing.io);
    job.skipQuery();
    job.finished.waitUncancelable(std.testing.io);
    try std.testing.expectEqual(calls_after_deinit, target.calls.load(.acquire));
}
