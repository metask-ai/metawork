//! The jobs of the gateway's whose files a Run was not given. The gateway
//! finishes and charges a video or an audio file it took whatever becomes of
//! the Run, so each job is kept with its Run until its file is one of the
//! Run's outputs or nothing will come of it (docs/product-architecture.md,
//! "已提交的生成"). Its own call follows the job first; once the call left it,
//! or the Run ended, Product Control fetches it.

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
    inspect_failure_after: ?u64,
};

pub const Cursor = struct { task_index: usize = 0, run_index: usize = 0, job_index: usize = 0 };

/// What looking at a job came to.
pub const Found = union(enum) {
    saved: *const agent.OutputReceipt,
    lost,
    /// Under the credential of this generation.
    unknown_job: u64,
    /// The gateway is still making the file.
    making,
    /// The look learned nothing.
    unanswered,
    /// Nothing new.
    later,
};

pub const Sync = struct {
    /// What is kept of a job changed: history and the Run's view do too.
    changed: bool,
    /// A job waits to be fetched, now or later.
    waiting: bool,
    /// Only saved files awaiting an absent root remain after their deadline.
    long_wait_only: bool,
};

fn indexOf(run: *const task_state.RunRecord, id: *const agent.MediaJobId) ?usize {
    for (run.media_jobs.items, 0..) |*job, index| if (std.mem.eql(u8, job.id.view(), id.view())) return index;
    return null;
}

/// Takes what the Run's callbacks noted of its jobs. Nothing is noted any more
/// once its event stream is finalized.
pub fn takeNotes(self: *Runtime, run: *task_state.RunRecord) void {
    for ([_]*?task_state.OwnedMediaJobExecution{ &run.video_execution, &run.audio_execution }) |slot| if (slot.*) |*execution| {
        while (true) {
            // A note waits for the room its job may need.
            run.media_jobs.ensureUnusedCapacity(self.allocator, 1) catch break;
            switch (execution.takeNote() orelse break) {
                .submitted => |*job| {
                    // What history would refuse is not kept.
                    if (run.media_jobs.items.len >= agent.max_outputs_per_run or indexOf(run, &job.id) != null) continue;
                    run.media_jobs.appendAssumeCapacity(job.*);
                },
                .saved => |*saved| {
                    run.media_jobs.items[indexOf(run, &saved.id) orelse continue].saved = saved.file;
                    // Neither history nor the Run's view says so.
                    continue;
                },
                .ended => |*id| _ = run.media_jobs.orderedRemove(indexOf(run, id) orelse continue),
                .left => |*left| {
                    const job = &run.media_jobs.items[indexOf(run, &left.id) orelse continue];
                    job.left = true;
                    job.unanswered = left.unanswered;
                },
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

/// No call follows the job any more, its Run is still shown, and its Task
/// stays.
fn fetchable(task: *const task_state.Task, run: *const task_state.RunRecord, job: *const task_state.MediaJob) bool {
    return run.leftMediaJob(job) and task.deletion == .idle and task_policy.runProjected(task, run);
}

/// Settles what is kept of every job as of now.
pub fn sync(self: *Runtime, now_unix_ms: ?u64) Sync {
    var waiting = false;
    var long_wait_only = true;
    for (self.tasks) |entry| if (entry) |task| for (task.durable.runs) |*slot| if (slot.*) |*run| {
        takeNotes(self, run);
        for (run.media_jobs.items) |*job| if (!job.lost and fetchable(task, run, job)) {
            const expired = (now_unix_ms orelse 0) -| job.submitted_at_unix_ms >= asked_about_ms;
            if (expired and job.saved == null and !job.fetching) {
                job.lost = true;
                job.workspace_missing = false;
                changed(self, run);
            } else {
                waiting = true;
                if (!expired or job.saved == null or !job.workspace_missing) long_wait_only = false;
            }
        };
    };
    defer self.media_jobs_changed = false;
    return .{ .changed = self.media_jobs_changed, .waiting = waiting, .long_wait_only = waiting and long_wait_only };
}

fn dueNow(job: *const task_state.MediaJob, now_ms: u64, now_unix_ms: ?u64, interval_ms: u64, saved_missing_interval_ms: u64) bool {
    const delay = if (job.saved != null and job.workspace_missing and (now_unix_ms orelse 0) -| job.submitted_at_unix_ms >= asked_about_ms) saved_missing_interval_ms else interval_ms;
    if (job.looked_at_ms) |at| return now_ms -| at >= delay;
    return true;
}

/// Peek without consuming a turn. A directory probe and a full download lane
/// cannot move looked_at: every due job behind them keeps its place.
pub fn next(self: *Runtime, cursor: *Cursor, now_ms: u64, now_unix_ms: ?u64, interval_ms: u64, saved_missing_interval_ms: u64) ?Due {
    for (self.tasks[cursor.task_index..], cursor.task_index..) |entry, task_index| {
        const task = entry orelse continue;
        const run_start = if (task_index == cursor.task_index) cursor.run_index else 0;
        for (task.durable.runs[run_start..], run_start..) |*slot, run_index| {
            const run = if (slot.*) |*value| value else continue;
            const job_start = if (task_index == cursor.task_index and run_index == cursor.run_index) cursor.job_index else 0;
            for (run.media_jobs.items[job_start..], job_start..) |*job, job_index| {
                cursor.* = .{ .task_index = task_index, .run_index = run_index, .job_index = job_index + 1 };
                if (job.lost or job.fetching or !fetchable(task, run, job)) continue;
                if (!dueNow(job, now_ms, now_unix_ms, interval_ms, saved_missing_interval_ms)) continue;
                return .{
                    .task_id = task.durable.id,
                    .run_id = run.id,
                    .kind = job.kind,
                    .id = job.id,
                    .saved = job.saved,
                    .workspace_id = task.durable.workspace_id,
                    .workspace_epoch = task.durable.workspace_epoch,
                    .refused_generation = job.refused_generation,
                    .inspect_failure_after = job.inspect_failure_after,
                };
            }
        }
    }
    return null;
}

/// A completed absent or undecidable root check covers every due job of the
/// root, including jobs after the first one in scan order.
pub fn markLooked(self: *Runtime, due: *const Due, now_ms: u64) void {
    const task = runtime_module.findTask(self, due.task_id) orelse return;
    const run = task_state.findRun(task.durable.runs, due.run_id) orelse return;
    const job = &run.media_jobs.items[indexOf(run, &due.id) orelse return];
    if (!job.lost and !job.fetching) job.looked_at_ms = now_ms;
}

/// Notes what a look failed on. False when the one recorded before it failed
/// on the same: a gateway out of reach is not recorded every 30 seconds.
pub fn noteTrouble(self: *Runtime, due: *const Due, trouble: agent.MediaJobEvidence) bool {
    const task = runtime_module.findTask(self, due.task_id) orelse return false;
    const run = task_state.findRun(task.durable.runs, due.run_id) orelse return false;
    const job = &run.media_jobs.items[indexOf(run, &due.id) orelse return false];
    if (job.trouble) |known| if (std.meta.eql(known, trouble)) return false;
    job.trouble = trouble;
    return true;
}

/// A probe is not a download. The deadline can settle it, while an already
/// running fetch may finish and register its file.
pub fn beginFetch(self: *Runtime, due: *const Due, now_ms: u64, now_unix_ms: ?u64) bool {
    const task = runtime_module.findTask(self, due.task_id) orelse return false;
    const run = task_state.findRun(task.durable.runs, due.run_id) orelse return false;
    const job = &run.media_jobs.items[indexOf(run, &due.id) orelse return false];
    if (job.lost or job.fetching or job.inspect_failure_after != null or (job.saved == null and (now_unix_ms orelse 0) -| job.submitted_at_unix_ms >= asked_about_ms)) return false;
    job.fetching = true;
    job.looked_at_ms = now_ms;
    return true;
}

/// A downloaded file stays in memory while an independent root check decides
/// why inspection failed. It must not be downloaded a second time.
pub fn inspectionFailed(self: *Runtime, due: *const Due, receipt: agent.MediaJobReceipt, probe_serial: u64) void {
    const task = runtime_module.findTask(self, due.task_id) orelse return;
    const run = task_state.findRun(task.durable.runs, due.run_id) orelse return;
    const job = &run.media_jobs.items[indexOf(run, &due.id) orelse return];
    if (job.lost) return;
    job.saved = receipt;
    job.fetching = false;
    job.looked_at_ms = null;
    job.inspect_failure_after = probe_serial;
}

/// Only a root check started after the failed inspection can classify it.
/// A missing or unknown root leaves the saved path for a later inspection.
pub fn resolveInspectionFailure(self: *Runtime, due: *const Due, probe_serial: u64, root_present: bool) bool {
    const task = runtime_module.findTask(self, due.task_id) orelse return false;
    const run = task_state.findRun(task.durable.runs, due.run_id) orelse return false;
    const job = &run.media_jobs.items[indexOf(run, &due.id) orelse return false];
    const after = job.inspect_failure_after orelse return false;
    if (job.lost or probe_serial <= after) return false;
    job.inspect_failure_after = null;
    if (!root_present) return false;
    job.lost = true;
    changed(self, run);
    return true;
}

/// This is a memory-only observation, recomputed after restart. Only a
/// definite missing root changes the words shown for its pending files.
pub fn workspaceMissing(self: *Runtime, workspace_id: u64, workspace_epoch: u64, missing: bool) bool {
    var changed_view = false;
    for (self.tasks) |entry| if (entry) |task| {
        if (task.durable.workspace_id != workspace_id or task.durable.workspace_epoch != workspace_epoch) continue;
        for (task.durable.runs) |*slot| if (slot.*) |*run| for (run.media_jobs.items) |*job| {
            if (job.lost or job.workspace_missing == missing) continue;
            job.workspace_missing = missing;
            run.noteProjectionChange();
            changed_view = true;
        };
    };
    return changed_view;
}

pub fn taskWaitsForWorkspace(self: *const Runtime, task_id: u64, workspace_id: u64, workspace_epoch: u64) bool {
    const task = runtime_module.findTaskConst(self, task_id) orelse return false;
    if (task.durable.workspace_id != workspace_id or task.durable.workspace_epoch != workspace_epoch) return false;
    for (task.durable.runs) |*slot| if (slot.*) |*run| {
        for (run.media_jobs.items) |*job| if (!job.lost and job.workspace_missing and fetchable(task, run, job)) return true;
    };
    return false;
}

pub fn retryMissingWorkspace(self: *Runtime, workspace_id: u64, workspace_epoch: u64) void {
    for (self.tasks) |entry| if (entry) |task| {
        if (task.durable.workspace_id != workspace_id or task.durable.workspace_epoch != workspace_epoch) continue;
        for (task.durable.runs) |*slot| if (slot.*) |*run| {
            for (run.media_jobs.items) |*job| {
                if (!job.lost and job.workspace_missing and !job.fetching and fetchable(task, run, job)) job.looked_at_ms = null;
            }
        };
    };
}

/// Whether the file of a job handed out is still wanted.
pub fn wanted(self: *const Runtime, due: *const Due) bool {
    const task = runtime_module.findTaskConst(self, due.task_id) orelse return false;
    const run = task_state.findRunConst(task.durable.runs, due.run_id) orelse return false;
    const job = &run.media_jobs.items[indexOf(run, &due.id) orelse return false];
    return fetchable(task, run, job) and !job.lost;
}

/// A file joins the end of its Run's reply as its job leaves the record. The
/// Run may still go on.
pub fn settle(self: *Runtime, due: *const Due, found: Found, effects: runtime_module.EventEffects) void {
    const task = runtime_module.findTask(self, due.task_id) orelse return;
    const run = task_state.findRun(task.durable.runs, due.run_id) orelse return;
    const job = &run.media_jobs.items[indexOf(run, &due.id) orelse return];
    job.fetching = false;
    if (found == .unknown_job) job.refused_generation = found.unknown_job;
    switch (found) {
        .later => return,
        .making, .unanswered, .unknown_job => {
            const unanswered = found != .making;
            if (job.unanswered == unanswered) return;
            job.unanswered = unanswered;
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
