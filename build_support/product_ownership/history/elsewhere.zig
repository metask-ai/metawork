//! Synthetic violations: code outside the writer that writes or reads back
//! history through the store port, written the ways a name pattern misses.

const product_task = @import("metawork_product_task");
const task_persistence = product_task.history;
const store = @import("persistence.zig");
const Persistence = task_persistence.Capability;

/// Not the port: a checkpoint blob writer that also has `commit`.
const Checkpoints = struct {
    pub fn commit(_: *Checkpoints) void {}
};

pub const Owner = struct {
    history: task_persistence.Capability,
    maybe_history: ?Persistence = null,
    checkpoints: Checkpoints = .{},

    pub fn direct(self: *Owner, candidate: *store.Candidate) void {
        _ = self.history.commit(candidate); // writer violation
    }

    pub fn throughParameter(held: *const store.Capability, candidate: *store.Candidate) void {
        _ = held.commitConfirmed(candidate); // writer violation
    }

    pub fn throughAlias(self: *Owner, token: store.Token) void {
        const port = self.history;
        _ = port.resolveCommit(token); // writer violation
    }

    pub fn throughCapture(self: *Owner, candidate: *store.Candidate) void {
        if (self.maybe_history) |*held| _ = held.commit(candidate); // writer violation
    }

    pub fn throughType(self: *Owner, candidate: *store.Candidate) void {
        _ = store.Capability.commitConfirmed(self.history, candidate); // writer violation
    }

    pub fn throughFunctionField(self: *Owner, candidate: *store.Candidate) void {
        _ = self.history.commit_fn(self.history.context, candidate); // writer violation
    }

    /// Compliant: another type's `commit`, and reading the port's state.
    pub fn compliant(self: *Owner) bool {
        self.checkpoints.commit();
        return self.history.enabled;
    }
};

test "test code may drive the port" {
    var owner: Owner = undefined;
    _ = owner.history.commit(undefined);
}
