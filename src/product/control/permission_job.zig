//! One independently owned, bounded-lifetime review. No Task/Run references.
const std = @import("std");
const agent = @import("metawork_agent_contract");
const task = @import("metawork_product_task");
const reviewer = @import("product_permission_review");

pub const capacity = 8;
pub const timeout_ms = reviewer.timeout_ms;

/// What one review job owns and brings back. Its thread runs `run` only.
pub const Work = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    prepared: task.PreparedPermissionReview,
    arguments: []u8,
    owner: *agent.Completion,
    /// What the Run's model declares on the Task's execution.
    can_disable_reasoning: bool,
    lowest_effort: ?agent.CompletionEffort,
    deadline: std.Io.Clock.Timestamp,
    outcome: reviewer.Outcome = .{ .failure = .{ .cancelled = null } },

    pub fn run(self: *Work, cancellation: *agent.CompletionCancellation) void {
        self.outcome = reviewer.review(self.allocator, self.io, .{
            .completion = self.owner,
            .can_disable_reasoning = self.can_disable_reasoning,
            .lowest_effort = self.lowest_effort,
        }, self.prepared.input, cancellation, self.deadline);
    }

    /// Only after the thread has returned: the transport and the prepared
    /// input are borrowed until then.
    pub fn deinit(self: *Work) void {
        self.owner.deinit();
        self.prepared.deinit();
        std.crypto.secureZero(u8, self.arguments);
        self.allocator.free(self.arguments);
        std.crypto.secureZero(u8, std.mem.asBytes(&self.outcome));
    }
};

pub const Jobs = agent.auxiliary.Jobs(Work, capacity);
pub const Job = Jobs.Job;
