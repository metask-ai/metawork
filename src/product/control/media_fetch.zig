//! Fetching the video and audio files Runs' calls ended without
//! (docs/product-architecture.md, "已提交的生成"). Task keeps the jobs and says
//! which is due; each look at one is an auxiliary job here that only reads:
//! it asks the gateway once and downloads a finished file once, or checks the
//! file the Run had saved. A one-shot timer runs only while Task has a job that
//! waits.
const std = @import("std");
const builtin = @import("builtin");
const agent = @import("metawork_agent_contract");
const task = @import("metawork_product_task");
const log = @import("metawork_log_contract");
const ports = @import("metawork_product_control_ports");
const Runtime = @import("runtime.zig").Runtime;
const ChangeNotifier = @import("runtime.zig").ChangeNotifier;

pub const Timer = @import("history_writer.zig").ReadbackTimer;
/// How long one job is left alone after a look, and the timer's delay.
const interval_ms: u64 = 30 * std.time.ms_per_s;
/// A saved file can wait indefinitely for its root after the gateway deadline.
const saved_missing_interval_ms: u64 = 10 * std.time.ms_per_min;
/// Foreground and Task-opening attention cannot turn a missing disk into a loop.
const attention_interval_ms: u64 = 5 * std.time.ms_per_s;
/// Files downloaded side by side; the other due jobs wait for a place.
const capacity = 4;
/// Even abandoned checks keep their root reservation until their OS call
/// returns. This is shared by all Control instances in the process.
var probe_registry: struct { mutex: std.Io.Mutex = .init, slots: [capacity]?*Probe = @splat(null) } = .{};

fn sameRoot(left: []const u8, right: []const u8) bool {
    return if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(left, right) else std.mem.eql(u8, left, right);
}

/// What one look owns and brings back. Its thread runs `run` only.
pub const Work = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    due: task.MediaJobDue,
    /// On the run clock.
    started_ms: u64,
    /// Null when the Run had saved the file.
    fetch: ?ports.MediaFetch,
    delivery: task.OwnedFileDelivery,
    found: Found = .pending,
    /// What the look's last request got.
    evidence: agent.MediaJobEvidence = .{},

    const Found = union(enum) { saved: agent.OutputReceipt, inspect_failed: agent.MediaJobReceipt, lost: agent.MediaJobFailure, unknown_job, unanswered, pending };

    pub fn run(self: *Work, cancellation: *agent.http_transport.Cancellation) void {
        self.found = if (self.due.saved) |*file| self.inspect(file) else switch (agent.fetchMediaJob(self.due.kind, self.allocator, self.io, self.fetch.?.input, &self.due.id, cancellation, &self.evidence)) {
            .saved => |receipt| self.inspect(&receipt),
            .lost => |failure| .{ .lost = failure },
            .unknown_job => .unknown_job,
            .unanswered => .unanswered,
            .pending => .pending,
        };
    }

    /// The file is in the Workspace now. A stop no longer cuts this short: the
    /// next look would save it again.
    fn inspect(self: *Work, receipt: *const agent.MediaJobReceipt) Found {
        const unread: Found = .{ .lost = .{ .output_failed = .filesystem } };
        const never: std.atomic.Value(bool) = .init(false);
        const facts = switch (self.delivery.input.inspect_fn(self.delivery.input.context, receipt.pathView(), &never)) {
            .verified => |facts| facts,
            .failed => return .{ .inspect_failed = receipt.* },
        };
        var id: [16]u8 = undefined;
        std.Io.randomSecure(self.io, &id) catch return unread;
        return .{ .saved = agent.OutputReceipt.init(id, receipt.pathView(), facts) catch return unread };
    }

    pub fn deinit(self: *Work) void {
        if (self.fetch) |*fetch| fetch.deinit();
        self.delivery.deinit();
    }
};

pub const Jobs = agent.auxiliary.Jobs(Work, capacity);

/// One bounded, detached filesystem check. A disconnected volume may hold the
/// OS call forever. Neither the main thread nor shutdown joins this thread;
/// both sides release their reference when they are done. The frozen check
/// owns everything it touches and never calls back into Runtime.
pub const Probe = struct {
    due: task.MediaJobDue,
    serial: u64,
    root: []u8,
    check: ports.MediaWorkspaceProbe,
    refs: std.atomic.Value(u8) = .init(2),
    state: std.atomic.Value(State) = .init(.checking),
    mutex: std.Io.Mutex = .init,
    wake: ?ChangeNotifier = null,

    const State = enum(u8) { checking, ready, missing, unwritable, unknown };

    fn run(self: *Probe) void {
        var threaded: std.Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        const io = threaded.io();
        const result = self.check.check();
        self.state.store(switch (result) {
            .ready => .ready,
            .missing => .missing,
            .unwritable => .unwritable,
            .unknown => .unknown,
        }, .release);
        probe_registry.mutex.lockUncancelable(io);
        for (&probe_registry.slots) |*entry| {
            if (entry.*) |active| {
                if (active == self) {
                    entry.* = null;
                    break;
                }
            }
        }
        probe_registry.mutex.unlock(io);
        self.mutex.lockUncancelable(io);
        if (self.wake) |wake| _ = wake.notify();
        self.mutex.unlock(io);
        self.release();
    }

    fn abandon(self: *Probe, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        self.wake = null;
        self.mutex.unlock(io);
        self.release();
    }

    fn release(self: *Probe) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.check.deinit();
        std.heap.page_allocator.free(self.root);
        std.heap.page_allocator.destroy(self);
    }
};

pub const Lane = struct {
    timer: Timer = .{},
    armed: bool = false,
    timer_delay_ms: u64 = 0,
    jobs: Jobs = .{},
    probes: [capacity]?*Probe = @splat(null),
    probe_serial: u64 = 0,
    /// A completed check serves every due file of its root, even if four
    /// downloads temporarily occupy all places.
    ready_roots: std.ArrayList(struct { id: u64, epoch: u64, serial: u64, pending: bool = false }) = .empty,
    in_front: bool = false,
    /// Roots proved absent or undecidable recently. One check covers all
    /// pending media of that Workspace during the same 30-second interval.
    uncertain_roots: std.ArrayList(struct { id: u64, epoch: u64, last_ms: u64, until_ms: u64, missing: bool }) = .empty,
};

fn rootReady(lane: *const Lane, due: *const task.MediaJobDue) bool {
    for (lane.ready_roots.items) |entry| if (entry.id == due.workspace_id and entry.epoch == due.workspace_epoch) return true;
    return false;
}

fn rememberReady(self: *Runtime, due: *const task.MediaJobDue, serial: u64) void {
    if (rootReady(&self.media_fetch, due)) return;
    self.media_fetch.ready_roots.append(self.allocator, .{ .id = due.workspace_id, .epoch = due.workspace_epoch, .serial = serial }) catch {};
}

fn readySerial(lane: *const Lane, due: *const task.MediaJobDue) ?u64 {
    for (lane.ready_roots.items) |entry| if (entry.id == due.workspace_id and entry.epoch == due.workspace_epoch) return entry.serial;
    return null;
}

fn dropReady(lane: *Lane, due: *const task.MediaJobDue) void {
    for (lane.ready_roots.items, 0..) |entry, index| if (entry.id == due.workspace_id and entry.epoch == due.workspace_epoch) {
        _ = lane.ready_roots.swapRemove(index);
        return;
    };
}

fn keepReady(lane: *Lane, due: *const task.MediaJobDue) void {
    for (lane.ready_roots.items) |*entry| if (entry.id == due.workspace_id and entry.epoch == due.workspace_epoch) {
        entry.pending = true;
        return;
    };
}

fn markDueOfRootLooked(self: *Runtime, root_due: *const task.MediaJobDue, now_ms: u64) void {
    var cursor: task.MediaJobCursor = .{};
    while (self.task_runtime.nextMediaJob(&cursor, now_ms, self.run_clock.nowUnixMs(), interval_ms, saved_missing_interval_ms)) |due| {
        if (due.workspace_id == root_due.workspace_id and due.workspace_epoch == root_due.workspace_epoch) self.task_runtime.markMediaJobLooked(&due, now_ms);
    }
}

fn staleInspectionFailure(self: *Runtime, root_due: *const task.MediaJobDue, serial: u64, now_ms: u64) bool {
    var cursor: task.MediaJobCursor = .{};
    while (self.task_runtime.nextMediaJob(&cursor, now_ms, self.run_clock.nowUnixMs(), interval_ms, saved_missing_interval_ms)) |due| {
        if (due.workspace_id == root_due.workspace_id and due.workspace_epoch == root_due.workspace_epoch) {
            if (due.inspect_failure_after) |after| if (serial <= after) return true;
        }
    }
    return false;
}

fn resolveInspectionFailures(self: *Runtime, root_due: *const task.MediaJobDue, serial: u64, root_present: bool, now_ms: u64) void {
    var cursor: task.MediaJobCursor = .{};
    while (self.task_runtime.nextMediaJob(&cursor, now_ms, self.run_clock.nowUnixMs(), interval_ms, saved_missing_interval_ms)) |due| {
        if (due.workspace_id != root_due.workspace_id or due.workspace_epoch != root_due.workspace_epoch) continue;
        if (self.task_runtime.resolveMediaInspectionFailure(&due, serial, root_present)) logLost(self, &due, .{ .output_failed = .filesystem }, .{});
    }
}

fn rootCooling(lane: *const Lane, due: *const task.MediaJobDue, now_ms: u64) bool {
    for (lane.uncertain_roots.items) |entry| if (entry.id == due.workspace_id and entry.epoch == due.workspace_epoch and now_ms < entry.until_ms) return true;
    return false;
}

fn rememberRoot(self: *Runtime, due: *const task.MediaJobDue, missing: bool) void {
    const lane = &self.media_fetch;
    const now_ms = self.run_clock.now() orelse 0;
    const until_ms = now_ms +| interval_ms;
    for (lane.uncertain_roots.items) |*entry| if (entry.id == due.workspace_id and entry.epoch == due.workspace_epoch) {
        entry.last_ms = now_ms;
        entry.until_ms = until_ms;
        entry.missing = missing;
        return;
    };
    lane.uncertain_roots.append(self.allocator, .{ .id = due.workspace_id, .epoch = due.workspace_epoch, .last_ms = now_ms, .until_ms = until_ms, .missing = missing }) catch {};
}

fn clearRoot(lane: *Lane, due: *const task.MediaJobDue) void {
    for (lane.uncertain_roots.items, 0..) |entry, index| {
        if (entry.id == due.workspace_id and entry.epoch == due.workspace_epoch) {
            _ = lane.uncertain_roots.swapRemove(index);
            return;
        }
    }
}

fn probingRoot(lane: *const Lane, due: *const task.MediaJobDue) bool {
    for (lane.probes) |entry| if (entry) |probe| {
        if (probe.due.workspace_id == due.workspace_id and probe.due.workspace_epoch == due.workspace_epoch) return true;
    };
    return false;
}

fn freeProbeSlot(lane: *const Lane) ?usize {
    for (lane.probes, 0..) |entry, index| if (entry == null) return index;
    return null;
}

/// Whether the file of a look under way may still become an output: its Run
/// still shows, its Task stays and its Workspace is the one it started in.
fn wanted(self: *Runtime, due: *const task.MediaJobDue) bool {
    if (!self.task_runtime.mediaJobWanted(due)) return false;
    _ = self.workspace.taskRunAuthority(due.workspace_id, due.workspace_epoch) catch return false;
    return true;
}

/// Right after a command that may have made a file unwanted.
pub fn cancelUnwanted(self: *Runtime) void {
    for (self.media_fetch.jobs.jobs) |entry| if (entry) |job| if (!wanted(self, &job.work.due)) job.cancel();
}

pub const Sync = struct { durable_changed: bool, projection_changed: bool };

/// One step of the lifecycle pass. A missing-root observation changes only
/// the view; the job itself and its persisted format stay as they were.
pub fn sync(self: *Runtime) Sync {
    const lane = &self.media_fetch;
    // Check the submission deadline before accepting any late worker result.
    const before_probe = self.task_runtime.syncMediaJobs(self.run_clock.nowUnixMs());
    var projection_changed = false;
    cancelUnwanted(self);
    while (lane.jobs.reap()) |job| settle(self, job);
    const before_ms = self.run_clock.now() orelse 0;
    var i: usize = lane.uncertain_roots.items.len;
    while (i > 0) {
        i -= 1;
        if (before_ms -| lane.uncertain_roots.items[i].last_ms >= saved_missing_interval_ms) _ = lane.uncertain_roots.swapRemove(i);
    }
    for (&lane.probes) |*entry| if (entry.*) |probe| {
        const probe_state = probe.state.load(.acquire);
        if (probe_state == .checking) continue;
        entry.* = null;
        defer probe.abandon(self.io);
        const due = probe.due;
        if (staleInspectionFailure(self, &due, probe.serial, before_ms)) {
            clearRoot(lane, &due);
            dropReady(lane, &due);
            continue;
        }
        switch (probe_state) {
            .ready, .unwritable => {
                resolveInspectionFailures(self, &due, probe.serial, true, before_ms);
                clearRoot(lane, &due);
                projection_changed = self.task_runtime.mediaWorkspaceMissing(due.workspace_id, due.workspace_epoch, false) or projection_changed;
                rememberReady(self, &due, probe.serial);
            },
            .missing, .unknown => {
                const missing = probe_state == .missing;
                resolveInspectionFailures(self, &due, probe.serial, false, before_ms);
                markDueOfRootLooked(self, &due, before_ms);
                projection_changed = self.task_runtime.mediaWorkspaceMissing(due.workspace_id, due.workspace_epoch, missing) or projection_changed;
                rememberRoot(self, &due, missing);
            },
            .checking => unreachable,
        }
    };
    const state = self.task_runtime.syncMediaJobs(self.run_clock.nowUnixMs());
    if (self.shutting_down or !state.waiting) {
        if (lane.armed) lane.timer.cancel(lane.timer.context);
        lane.armed = false;
        lane.timer_delay_ms = 0;
        lane.uncertain_roots.deinit(self.allocator);
        lane.uncertain_roots = .empty;
        lane.ready_roots.deinit(self.allocator);
        lane.ready_roots = .empty;
        return .{ .durable_changed = before_probe.changed or state.changed, .projection_changed = projection_changed };
    }
    const now_ms = self.run_clock.now() orelse 0;
    for (lane.ready_roots.items) |*entry| entry.pending = false;
    var cursor: task.MediaJobCursor = .{};
    while (self.task_runtime.nextMediaJob(&cursor, now_ms, self.run_clock.nowUnixMs(), interval_ms, saved_missing_interval_ms)) |due| {
        if (rootCooling(lane, &due, now_ms) or probingRoot(lane, &due)) continue;
        if (lane.jobs.full()) {
            keepReady(lane, &due);
            continue;
        }
        if (due.inspect_failure_after) |after| {
            if (readySerial(lane, &due)) |serial| if (serial <= after) dropReady(lane, &due);
        }
        if (rootReady(lane, &due)) {
            start(self, due) catch {
                self.task_runtime.settleMediaJob(&due, .unanswered, self.taskEventEffects());
                self.task_runtime.markMediaJobLooked(&due, now_ms);
            };
        } else if (freeProbeSlot(lane) != null) {
            startProbe(self, due) catch |err| switch (err) {
                error.ProbeCapacity, error.ProbeAlreadyInFlight => {},
                else => self.task_runtime.markMediaJobLooked(&due, now_ms),
            };
        }
    }
    var ready_index: usize = lane.ready_roots.items.len;
    while (ready_index > 0) {
        ready_index -= 1;
        if (!lane.ready_roots.items[ready_index].pending) _ = lane.ready_roots.swapRemove(ready_index);
    }
    if (lane.ready_roots.items.len == 0) {
        lane.ready_roots.deinit(self.allocator);
        lane.ready_roots = .empty;
    }
    const delay_ms = if (state.long_wait_only) saved_missing_interval_ms else interval_ms;
    if (lane.armed and lane.timer_delay_ms != delay_ms) {
        lane.timer.cancel(lane.timer.context);
        lane.armed = false;
    }
    if (!lane.armed and lane.timer.enabled) {
        lane.armed = lane.timer.arm_after(lane.timer.context, delay_ms);
        if (lane.armed) lane.timer_delay_ms = delay_ms;
    }
    return .{ .durable_changed = before_probe.changed or state.changed, .projection_changed = projection_changed };
}

fn startProbe(self: *Runtime, due: task.MediaJobDue) !void {
    const authority = try self.workspace.taskRunAuthority(due.workspace_id, due.workspace_epoch);
    const preparation = self.media_workspace_probe_preparation orelse return error.Unavailable;
    var check = preparation.prepare(authority) orelse return error.Unavailable;
    errdefer check.deinit();
    const probe = try std.heap.page_allocator.create(Probe);
    errdefer std.heap.page_allocator.destroy(probe);
    const root = try std.heap.page_allocator.dupe(u8, authority.canonical_root);
    errdefer std.heap.page_allocator.free(root);
    self.media_fetch.probe_serial +|= 1;
    probe.* = .{ .due = due, .serial = self.media_fetch.probe_serial, .root = root, .check = check, .wake = self.media_probe_notifier };
    probe_registry.mutex.lockUncancelable(self.io);
    var free_slot: ?usize = null;
    for (probe_registry.slots, 0..) |entry, index| {
        if (entry) |active| {
            if (sameRoot(active.root, root)) {
                probe_registry.mutex.unlock(self.io);
                return error.ProbeAlreadyInFlight;
            }
        } else if (free_slot == null) free_slot = index;
    }
    const slot = free_slot orelse {
        probe_registry.mutex.unlock(self.io);
        return error.ProbeCapacity;
    };
    probe_registry.slots[slot] = probe;
    probe_registry.mutex.unlock(self.io);
    errdefer {
        probe_registry.mutex.lockUncancelable(self.io);
        probe_registry.slots[slot] = null;
        probe_registry.mutex.unlock(self.io);
    }
    const thread = try std.Thread.spawn(.{}, Probe.run, .{probe});
    thread.detach();
    self.media_fetch.probes[freeProbeSlot(&self.media_fetch).?] = probe;
}

fn start(self: *Runtime, due: task.MediaJobDue) !void {
    const authority = try self.workspace.taskRunAuthority(due.workspace_id, due.workspace_epoch);
    var fetch: ?ports.MediaFetch = if (due.saved != null) null else (self.media_fetch_preparation orelse return error.Unavailable).prepare(due.kind, authority) orelse return error.SignedOut;
    errdefer if (fetch) |*owned| owned.deinit();
    // Asked under the same credential, the gateway would answer the same.
    if (fetch) |*owned| if (due.refused_generation == owned.credential_generation) return error.UnknownJob;
    var delivery = (self.file_delivery_preparation orelse return error.Unavailable).prepare(authority) orelse return error.Unavailable;
    errdefer delivery.deinit();
    const now_ms = self.run_clock.now() orelse 0;
    if (!self.task_runtime.beginMediaJobFetch(&due, now_ms, self.run_clock.nowUnixMs())) return error.Expired;
    _ = try self.media_fetch.jobs.start(self.allocator, .{
        .io = self.io,
        .allocator = self.allocator,
        .due = due,
        .started_ms = now_ms,
        .fetch = fetch,
        .delivery = delivery,
    }, if (fetch) |*owned| .init(owned.input.transport) else .{}, .{ .context = self.change_notifier.context, .wake_fn = self.change_notifier.wake });
}

fn settle(self: *Runtime, job: *Jobs.Job) void {
    defer Jobs.destroy(job);
    const work = &job.work;
    const due = &work.due;
    const found: Work.Found = if (wanted(self, due)) work.found else .pending;
    self.task_runtime.settleMediaJob(due, switch (found) {
        .saved => |*receipt| .{ .saved = receipt },
        .inspect_failed => |receipt| inspected: {
            self.task_runtime.mediaInspectionFailed(due, receipt, self.media_fetch.probe_serial);
            dropReady(&self.media_fetch, due);
            break :inspected .later;
        },
        .lost => .lost,
        .unknown_job => .{ .unknown_job = work.fetch.?.credential_generation },
        .pending => .making,
        // Asked too often, and nothing else: how the job is stays as it was.
        .unanswered => if (work.evidence.http_status == 429) .later else .unanswered,
    }, self.taskEventEffects());
    switch (found) {
        .lost => |failure| logLost(self, due, failure, work.evidence),
        .unknown_job, .unanswered, .pending => {
            // A look slower than the interval is due again as it ends. Four
            // such ones would never leave a place to the others.
            const now_ms = self.run_clock.now() orelse 0;
            if (now_ms -| work.started_ms >= interval_ms) self.task_runtime.markMediaJobLooked(due, now_ms);
            if (found != .pending and self.task_runtime.noteMediaJobTrouble(due, work.evidence)) logTrouble(self, due, work.evidence);
        },
        else => {},
    }
}

/// A look the job outlives: which request it failed on, and what the gateway
/// answered or how the connection failed.
fn logTrouble(self: *Runtime, due: *const task.MediaJobDue, evidence: agent.MediaJobEvidence) void {
    if (self.log_sink) |sink| switch (due.kind) {
        inline else => |kind| sink.record(.warn, .@"host_tool.failed", .{
            .task_id = due.task_id,
            .run_id = due.run_id,
            .tool = log.literal(kind.tool().name),
            .reason = .not_fetched,
            .origin = if (evidence.http_status != null) log.Origin.external_service else .unknown,
            .stage = evidence.stage,
            .http_status = evidence.http_status,
            .transport_error = evidence.transport_error,
        }),
    };
}

fn logLost(self: *Runtime, due: *const task.MediaJobDue, failure: agent.MediaJobFailure, evidence: agent.MediaJobEvidence) void {
    if (self.log_sink) |sink| switch (due.kind) {
        inline else => |kind| sink.record(.@"error", .@"host_tool.failed", .{
            .task_id = due.task_id,
            .run_id = due.run_id,
            .tool = log.literal(kind.tool().name),
            .reason = std.meta.activeTag(failure),
            .origin = failure.origin(),
            .stage = evidence.stage,
            .http_status = evidence.http_status,
        }),
    };
}

pub fn onTimer(self: *Runtime) void {
    self.media_fetch.armed = false;
    self.media_fetch.timer_delay_ms = 0;
    if (!self.shutting_down) self.syncLifecycle();
}

/// Existing UI events ask again for a definitely missing root. The last
/// attempt is shared across Tasks of the root and throttles repeated focus.
pub fn onAttention(self: *Runtime, task_id: ?u64) void {
    const lane = &self.media_fetch;
    if (self.shutting_down or !lane.in_front) return;
    const now_ms = self.run_clock.now() orelse return;
    var retry = false;
    for (lane.uncertain_roots.items) |*entry| {
        if (!entry.missing or now_ms -| entry.last_ms < attention_interval_ms) continue;
        if (task_id) |id| if (!self.task_runtime.mediaTaskWaitsForWorkspace(id, entry.id, entry.epoch)) continue;
        entry.last_ms = now_ms;
        entry.until_ms = now_ms;
        self.task_runtime.retryMissingMediaWorkspace(entry.id, entry.epoch);
        retry = true;
    }
    if (retry) self.syncLifecycle();
}

/// Cuts every look short and keeps what it brought back. What it did not
/// finish waits in history for the next start.
pub fn shutdown(self: *Runtime) void {
    const lane = &self.media_fetch;
    lane.timer.cancel(lane.timer.context);
    lane.armed = false;
    lane.timer_delay_ms = 0;
    for (&lane.probes) |*entry| if (entry.*) |probe| {
        entry.* = null;
        // A blocked filesystem probe owns its frozen root and can finish after
        // Runtime has gone. Its result is ignored; history keeps the job.
        probe.abandon(self.io);
    };
    for (lane.jobs.jobs) |entry| if (entry) |job| job.cancel();
    while (lane.jobs.stop()) |job| settle(self, job);
    lane.uncertain_roots.deinit(self.allocator);
    lane.uncertain_roots = .empty;
    lane.ready_roots.deinit(self.allocator);
    lane.ready_roots = .empty;
}
