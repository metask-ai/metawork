//! The jobs of the gateway's whose files a Run was not given. The gateway
//! finishes and charges a video or an audio file it took whatever becomes of
//! the Run, so each job is kept with its Run until its file is one of the
//! Run's outputs or nothing will come of it (docs/product-architecture.md,
//! "已提交的生成"). While the Run goes on its own call follows the job; from
//! its end on Product Control fetches it.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const task_state = @import("product_task_state");
const task_policy = @import("product_task_policy");
const task_events = @import("events.zig");
const runtime_module = @import("runtime.zig");
const Runtime = runtime_module.Runtime;

/// How long after its submission a job is still asked about.
const asked_about_ms: u64 = 24 * std.time.ms_per_hour;

/// One job to look at. Transferable: it names its Task and Run by number.
pub const Due = struct {
    task_id: u64,
    run_id: u64,
    kind: agent.MediaJobKind,
    id: agent.MediaJobId,
    /// The file the Run saved: only that is looked at, and nothing is asked.
    saved: ?agent.MediaJobReceipt,
    workspace_id: u64,
    workspace_epoch: u64,
    /// The credential the gateway did not know the job under.
    refused_generation: ?u64,
};

/// What looking at a job came to.
pub const Found = union(enum) {
    saved: *const agent.OutputReceipt,
    lost,
    /// Under the credential of this generation.
    unknown_job: u64,
    later,
};

pub const Sync = struct {
    /// What is kept of a job changed: history and the Run's view do too.
    changed: bool,
    /// A job waits to be fetched, now or later.
    waiting: bool,
};

fn indexOf(run: *const task_state.RunRecord, id: *const agent.MediaJobId) ?usize {
    for (run.media_jobs.items, 0..) |*job, index| if (std.mem.eql(u8, job.id.view(), id.view())) return index;
    return null;
}

/// Takes what the Run's callbacks noted of its jobs. Nothing is noted any more
/// once its event stream is finalized.
pub fn takeNotes(self: *Runtime, run: *task_state.RunRecord) void {
    for ([_]*?task_state.OwnedMediaJobExecution{ &run.video_execution, &run.audio_execution }) |slot| if (slot.*) |*execution| {
        while (execution.takeNote()) |note| {
            switch (note) {
                .submitted => |*job| {
                    // What history would refuse is not kept.
                    if (run.media_jobs.items.len >= agent.max_outputs_per_run or indexOf(run, &job.id) != null) continue;
                    run.media_jobs.append(self.allocator, job.*) catch continue;
                },
                .saved => |*saved| {
                    run.media_jobs.items[indexOf(run, &saved.id) orelse continue].saved = saved.file;
                    // Neither history nor the Run's view says so.
                    continue;
                },
                .ended => |*id| _ = run.media_jobs.orderedRemove(indexOf(run, id) orelse continue),
            }
            changed(self, run);
        }
    };
}

/// A file became an output of its Run: the job that made it leaves the record
/// in the same step, so one commit holds both. A file is noted before its
/// receipt is made, so with the notes taken first the order in which this
/// thread meets the two does not matter.
pub fn delivered(self: *Runtime, run: *task_state.RunRecord, path: []const u8) void {
    takeNotes(self, run);
    for (run.media_jobs.items, 0..) |*job, index| if (job.saved) |*file| if (std.mem.eql(u8, file.pathView(), path)) {
        _ = run.media_jobs.orderedRemove(index);
        return changed(self, run);
    };
}

fn changed(self: *Runtime, run: *task_state.RunRecord) void {
    self.media_jobs_changed = true;
    run.noteProjectionChange();
}

/// The Run is over and still shown, and its Task stays.
fn fetchable(task: *const task_state.Task, run: *const task_state.RunRecord) bool {
    return run.leftMediaJobs().len != 0 and task.deletion == .idle and task_policy.runProjected(task, run);
}

/// Settles what is kept of every job as of now.
pub fn sync(self: *Runtime, now_unix_ms: ?u64) Sync {
    var waiting = false;
    for (self.tasks) |entry| if (entry) |task| for (task.durable.runs) |*slot| if (slot.*) |*run| {
        takeNotes(self, run);
        if (!fetchable(task, run)) continue;
        for (run.media_jobs.items) |*job| if (!job.lost) {
            if (!job.fetching and job.saved == null and (now_unix_ms orelse 0) -| job.submitted_at_unix_ms >= asked_about_ms) {
                job.lost = true;
                changed(self, run);
            } else waiting = true;
        };
    };
    defer self.media_jobs_changed = false;
    return .{ .changed = self.media_jobs_changed, .waiting = waiting };
}

/// The next job not looked at for `interval_ms`. `settle` follows for every
/// one handed out.
pub fn next(self: *Runtime, now_ms: u64, interval_ms: u64) ?Due {
    for (self.tasks) |entry| if (entry) |task| for (task.durable.runs) |*slot| if (slot.*) |*run| {
        if (!fetchable(task, run)) continue;
        for (run.media_jobs.items) |*job| {
            if (job.lost or job.fetching) continue;
            if (job.looked_at_ms) |at| if (now_ms -| at < interval_ms) continue;
            job.looked_at_ms = now_ms;
            job.fetching = true;
            return .{
                .task_id = task.durable.id,
                .run_id = run.id,
                .kind = job.kind,
                .id = job.id,
                .saved = job.saved,
                .workspace_id = task.durable.workspace_id,
                .workspace_epoch = task.durable.workspace_epoch,
                .refused_generation = job.refused_generation,
            };
        }
    };
    return null;
}

/// Whether the file of a job handed out is still wanted.
pub fn wanted(self: *const Runtime, due: *const Due) bool {
    const task = runtime_module.findTaskConst(self, due.task_id) orelse return false;
    const run = task_state.findRunConst(task.durable.runs, due.run_id) orelse return false;
    return fetchable(task, run) and indexOf(run, &due.id) != null;
}

/// A file joins the end of its Run's reply as its job leaves the record.
pub fn settle(self: *Runtime, due: *const Due, found: Found, effects: runtime_module.EventEffects) void {
    const task = runtime_module.findTask(self, due.task_id) orelse return;
    const run = task_state.findRun(task.durable.runs, due.run_id) orelse return;
    const job = &run.media_jobs.items[indexOf(run, &due.id) orelse return];
    job.fetching = false;
    switch (found) {
        .later => return,
        .unknown_job => |generation| {
            job.refused_generation = generation;
            return;
        },
        .lost => job.lost = true,
        .saved => |receipt| {
            var context: runtime_module.EventContext = .{ .runtime = self, .effects = effects, .credential_views = run.redactionSecrets() };
            const admitted = task_events.admitOutput(&context, task, run, receipt);
            // The record of a file the Run had saved went with its output.
            if (indexOf(run, &due.id)) |left| if (admitted) |_| {
                _ = run.media_jobs.orderedRemove(left);
            } else |_| {
                run.media_jobs.items[left].lost = true;
            };
        },
    }
    changed(self, run);
}
