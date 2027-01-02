//! The questions whether a Task's goal is reached (docs/product-architecture.md
//! §2.2), each asked of a model beside its Task as a job of its own. Task says
//! what is asked, whether the answer is still wanted and what follows from it;
//! a job holds no Task or Run and no Task worker lease.
const std = @import("std");
const agent = @import("metawork_agent_contract");
const models_contract = @import("metawork_product_models_contract");
const task = @import("metawork_product_task");
const Control = @import("runtime.zig").Runtime;
const GoalCheck = task.Runtime.GoalCheck;

/// Each Task asks one at a time. One that finds the lane full waits for the
/// next free place.
pub const capacity = 8;

/// What one question owns and brings back. Its thread runs `run` only.
pub const Work = struct {
    io: std.Io,
    identity: task.Runtime.GoalIdentity,
    prepared: GoalCheck.Prepared,
    owner: *agent.Completion,
    can_disable_reasoning: bool,
    outcome: GoalCheck.Outcome = .{ .failed = .cancelled },

    pub fn run(self: *Work, cancellation: *agent.CompletionCancellation) void {
        self.outcome = GoalCheck.check(&self.prepared, .{
            .completion = self.owner,
            .can_disable_reasoning = self.can_disable_reasoning,
        }, self.io, cancellation);
    }

    /// Only after the thread has returned: the transport and the question are
    /// borrowed until then.
    pub fn deinit(self: *Work) void {
        self.owner.deinit();
        self.prepared.deinit();
        std.crypto.secureZero(u8, std.mem.asBytes(&self.outcome));
    }
};

pub const Jobs = agent.auxiliary.Jobs(Work, capacity);

/// Takes the answers that came, moves every goal on, and asks what is to be
/// asked now. A question the user or the Task has voided is stopped. Whether
/// anything shown changed.
pub fn sync(control: *Control) bool {
    const tasks = &control.task_runtime;
    for (control.goal_jobs.jobs) |entry| if (entry) |job| {
        if (control.shutting_down or !tasks.goalQuestionCurrent(job.work.identity)) job.cancel();
    };
    var changed = false;
    while (control.goal_jobs.reap()) |job| {
        defer Jobs.destroy(job);
        tasks.settleGoalQuestion(job.work.identity, job.work.outcome, control.run_clock.nowUnixMs());
        changed = true;
    }
    if (control.shutting_down) return changed;
    changed = tasks.advanceGoals() or changed;
    while (!control.goal_jobs.full()) {
        var question = tasks.nextGoalQuestion() orelse break;
        const identity = question.identity;
        ask(control, identity, &question) catch {
            // Nobody can be asked with the Task's model now, as after signing
            // out.
            question.deinit();
            tasks.settleGoalQuestion(identity, .{ .failed = .refused }, null);
            changed = true;
        };
    }
    return changed;
}

/// Asked of the model the Task uses, with the login of now. The Task's Session
/// may be closed by then: a file took longer.
fn ask(control: *Control, identity: task.Runtime.GoalIdentity, question: *const task.Runtime.GoalQuestion) !void {
    var candidate = try control.resolveQuestionCandidate(identity.task_id);
    defer candidate.deinit();
    const source = candidate.input();
    const route: models_contract.ConfigInput = .{ .target = source.target, .api_key = source.api_key, .execution_generation = 1 };
    _ = control.redactWithKnownCredentialsNoFail(question.message);
    const owner = try control.auxiliaryCompletion(route);
    errdefer owner.deinit();
    // The question is the job's once that has started.
    _ = try control.goal_jobs.start(control.allocator, .{
        .io = control.io,
        .identity = identity,
        .prepared = .{ .allocator = question.allocator, .message = question.message, .key_is_secret = source.projectedKey().len != 0 },
        .owner = owner,
        .can_disable_reasoning = route.target.declared().can_disable_reasoning,
    }, owner.newCancellation(), control.auxiliaryWake());
}

pub fn shutdown(control: *Control) void {
    while (control.goal_jobs.stop()) |job| Jobs.destroy(job);
}
