//! One automatic title request, run beside its first Run. No Task/Run
//! references and no Task worker lease.
const std = @import("std");
const agent = @import("metawork_agent_contract");
const task = @import("metawork_product_task");

/// Each Task asks for one title at most, so this only bounds a burst of new
/// Tasks; a title that finds the lane full waits for the next free place.
pub const capacity = 8;

/// What one title job owns and brings back. Its thread runs `run` only.
pub const Work = struct {
    io: std.Io,
    prepared: task.PreparedAutomaticTitle,
    owner: *agent.Completion,
    /// What the Run's model declares on the Task's execution.
    can_disable_reasoning: bool,
    generated: task.GeneratedAutomaticTitle = .failed,

    pub fn run(self: *Work, cancellation: *agent.CompletionCancellation) void {
        self.generated = task.generateAutomaticTitle(&self.prepared, .{
            .completion = self.owner,
            .can_disable_reasoning = self.can_disable_reasoning,
        }, self.io, cancellation);
    }

    /// Only after the thread has returned: the transport and the prepared
    /// request are borrowed until then.
    pub fn deinit(self: *Work) void {
        self.owner.deinit();
        self.prepared.deinit();
        std.crypto.secureZero(u8, std.mem.asBytes(&self.generated));
    }
};

pub const Jobs = agent.auxiliary.Jobs(Work, capacity);
