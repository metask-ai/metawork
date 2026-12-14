//! A Task's retired credential, let go through the protocol
//! (docs/plans/product-owner-architecture.md §1.2, S8): scrubbed first,
//! released last. While Task holds it the value stays known, so every
//! projection keeps masking it; Control has Schedule prepare to let it go and
//! scrubs what lies outside Task (`retire_credential`); in `settle` Task
//! scrubs its own projections and preserved history and only then releases
//! it, which takes Control's report that the outside is scrubbed.

const std = @import("std");
const protocol = @import("protocol.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Leaves = runtime.Leaves;

/// One retired credential of the Task, once nothing can borrow it any more
/// and no permission review of the Task is in Control's job pool.
pub fn step(self: *Runtime, task_id: u64, facts: *const protocol.TaskFacts) protocol.Step {
    if (facts.permission_review_pending) return .idle;
    const value = self.retiredCredential(task_id) orelse return .idle;
    const epoch = self.taskBindingEpoch(task_id) orelse return .idle;
    self.retirement_serial += 1;
    return .{ .need = .{
        .ticket = .{ .task_id = task_id, .unit = .credential_retirement, .binding_epoch = epoch, .serial = self.retirement_serial },
        .work = .{ .retire_credential = .{ .value = value } },
    } };
}

/// Schedule letting the credential go or not, and the outside scrubbed.
/// Deferred: Task keeps it, scrubbed of nothing, and its pass is done.
pub fn settle(self: *Runtime, ticket: protocol.Ticket, outcome: protocol.Outcome, leaves: Leaves) protocol.Settled {
    std.debug.assert(ticket.serial == self.retirement_serial);
    switch (outcome.retirement) {
        .deferred => return .{ .pass_done = true },
        .scrubbed_outside_task => |outside| {
            const value = self.retiredCredential(ticket.task_id).?;
            const scrubbed: protocol.CredentialsScrubbed = if (value.len == 0)
                .{}
            else
                self.noteCredentialsLearned(.{ .values = &.{value} }, leaves.redaction);
            // Unfinished history maintenance owns its own secret copy.
            self.releaseRetiredCredential(ticket.task_id, outside);
            if (value.len == 0) return .{};
            self.settled_effects[0] = .{ .credential_retired = .{
                .rewrote = outside.rewrote or scrubbed.rewrote,
                .history_write_failed = scrubbed.history_write_failed,
            } };
            return .{ .effects = self.settled_effects[0..1] };
        },
    }
}
