//! Fetching the video and audio files ended Runs were not given
//! (docs/product-architecture.md, "已提交的生成"). Task keeps the jobs and says
//! which is due; each look at one is an auxiliary job here that only reads:
//! it asks the gateway once and downloads a finished file, or checks the file
//! the Run had saved. A one-shot timer runs only while Task has a job that
//! waits.
const std = @import("std");
const agent = @import("metawork_agent_contract");
const task = @import("metawork_product_task");
const log = @import("metawork_log_contract");
const ports = @import("metawork_product_control_ports");
const Runtime = @import("runtime.zig").Runtime;

pub const Timer = @import("history_writer.zig").ReadbackTimer;
/// How long one job is left alone after a look, and the timer's delay.
const interval_ms: u64 = 30 * std.time.ms_per_s;
/// Files downloaded side by side; the other due jobs wait for a place.
const capacity = 4;

/// What one look owns and brings back. Its thread runs `run` only.
pub const Work = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    due: task.MediaJobDue,
    /// Null when the Run had saved the file.
    fetch: ?ports.MediaFetch,
    delivery: task.OwnedFileDelivery,
    found: Found = .later,

    const Found = union(enum) { saved: agent.OutputReceipt, lost: agent.MediaJobFailure, unknown_job, later };

    pub fn run(self: *Work, cancellation: *agent.http_transport.Cancellation) void {
        self.found = if (self.due.saved) |*file| self.inspect(file.pathView()) else switch (agent.fetchMediaJob(self.due.kind, self.allocator, self.fetch.?.input, &self.due.id, cancellation)) {
            .saved => |receipt| self.inspect(receipt.pathView()),
            .lost => |failure| .{ .lost = failure },
            .unknown_job => .unknown_job,
            .later => .later,
        };
    }

    /// The file is in the Workspace now. A stop no longer cuts this short: the
    /// next look would save it again.
    fn inspect(self: *Work, path: []const u8) Found {
        const unread: Found = .{ .lost = .{ .output_failed = .filesystem } };
        const never: std.atomic.Value(bool) = .init(false);
        const facts = switch (self.delivery.input.inspect_fn(self.delivery.input.context, path, &never)) {
            .verified => |facts| facts,
            .failed => return unread,
        };
        var id: [16]u8 = undefined;
        std.Io.randomSecure(self.io, &id) catch return unread;
        return .{ .saved = agent.OutputReceipt.init(id, path, facts) catch return unread };
    }

    pub fn deinit(self: *Work) void {
        if (self.fetch) |*fetch| fetch.deinit();
        self.delivery.deinit();
    }
};

pub const Jobs = agent.auxiliary.Jobs(Work, capacity);

pub const Lane = struct {
    timer: Timer = .{},
    armed: bool = false,
    jobs: Jobs = .{},
};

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

/// One step of the lifecycle pass. True when history has to be written.
pub fn sync(self: *Runtime) bool {
    const lane = &self.media_fetch;
    cancelUnwanted(self);
    while (lane.jobs.reap()) |job| settle(self, job);
    const state = self.task_runtime.syncMediaJobs(self.run_clock.nowUnixMs());
    if (self.shutting_down or !state.waiting) return state.changed;
    const now_ms = self.run_clock.now() orelse 0;
    while (!lane.jobs.full()) {
        const due = self.task_runtime.nextMediaJob(now_ms, interval_ms) orelse break;
        start(self, due) catch self.task_runtime.settleMediaJob(&due, .later, self.taskEventEffects());
    }
    if (!lane.armed and lane.timer.enabled) lane.armed = lane.timer.arm_after(lane.timer.context, interval_ms);
    return state.changed;
}

fn start(self: *Runtime, due: task.MediaJobDue) !void {
    const authority = try self.workspace.taskRunAuthority(due.workspace_id, due.workspace_epoch);
    var fetch: ?ports.MediaFetch = if (due.saved != null) null else (self.media_fetch_preparation orelse return error.Unavailable).prepare(due.kind, authority) orelse return error.SignedOut;
    errdefer if (fetch) |*owned| owned.deinit();
    // Asked under the same credential, the gateway would answer the same.
    if (fetch) |*owned| if (due.refused_generation == owned.credential_generation) return error.UnknownJob;
    var delivery = (self.file_delivery_preparation orelse return error.Unavailable).prepare(authority) orelse return error.Unavailable;
    errdefer delivery.deinit();
    _ = try self.media_fetch.jobs.start(self.allocator, .{
        .io = self.io,
        .allocator = self.allocator,
        .due = due,
        .fetch = fetch,
        .delivery = delivery,
    }, if (fetch) |*owned| .init(owned.input.transport) else .{}, .{ .context = self.change_notifier.context, .wake_fn = self.change_notifier.wake });
}

fn settle(self: *Runtime, job: *Jobs.Job) void {
    defer Jobs.destroy(job);
    const work = &job.work;
    const due = &work.due;
    const found = if (wanted(self, due)) work.found else .later;
    self.task_runtime.settleMediaJob(due, switch (found) {
        .saved => |*receipt| .{ .saved = receipt },
        .lost => .lost,
        .unknown_job => .{ .unknown_job = work.fetch.?.credential_generation },
        .later => .later,
    }, self.taskEventEffects());
    if (found == .lost) if (self.log_sink) |sink| switch (due.kind) {
        inline else => |kind| sink.record(.@"error", .@"host_tool.failed", .{
            .task_id = due.task_id,
            .run_id = due.run_id,
            .tool = log.literal(kind.tool().name),
            .reason = std.meta.activeTag(found.lost),
            .origin = found.lost.origin(),
        }),
    };
}

pub fn onTimer(self: *Runtime) void {
    self.media_fetch.armed = false;
    if (!self.shutting_down) self.syncLifecycle();
}

/// Cuts every look short and keeps what it brought back. What it did not
/// finish waits in history for the next start.
pub fn shutdown(self: *Runtime) void {
    const lane = &self.media_fetch;
    lane.timer.cancel(lane.timer.context);
    for (lane.jobs.jobs) |entry| if (entry) |job| job.cancel();
    while (lane.jobs.stop()) |job| settle(self, job);
}
