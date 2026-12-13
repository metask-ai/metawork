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

    pub fn throughFieldBuiltin(self: *Owner, candidate: *store.Candidate) void {
        _ = @field(self, "history").commit(candidate); // writer violation
    }

    pub fn throughFieldOfType(self: *Owner, candidate: *store.Candidate) void {
        _ = @field(store.Capability, "commitConfirmed")(self.history, candidate); // writer violation
    }

    pub fn throughHelper(self: *Owner, candidate: *store.Candidate) void {
        _ = self.port().commit(candidate); // writer violation
    }

    pub fn throughAnytype(self: *Owner, candidate: *store.Candidate) void {
        sneak(self.history, candidate); // writer violation
    }

    pub fn throughAnonymousCopy(self: *Owner, candidate: *store.Candidate) void {
        const box = .{ .inner = self.history }; // writer violation
        _ = box.inner.commit(candidate);
    }

    pub fn throughTuple(self: *Owner, candidate: *store.Candidate) void {
        inline for (.{self.history}) |held| _ = held.commit(candidate); // writer violation
    }

    pub fn throughAssignment(self: *Owner, loose: *Loose) void {
        loose.anything = self.history; // writer violation
    }

    pub fn throughTypeOf(self: *Owner, candidate: *store.Candidate) void {
        const Port = @TypeOf(self.history); // writer violation
        _ = Port.commit(self.history, candidate);
    }

    /// Compliant: another type's `commit`, reading the port's state, and
    /// handing it on as its own type.
    pub fn compliant(self: *Owner) bool {
        self.checkpoints.commit();
        keep(self.history);
        const copy: Owner = .{ .history = self.history };
        _ = copy;
        return self.history.enabled;
    }

    fn port(self: *Owner) task_persistence.Capability {
        return self.history;
    }
};

/// The port type under a name the guard cannot follow.
const Disguised = @TypeOf(@as(Persistence, undefined));
const Loose = struct { anything: Disguised };

fn sneak(port: anytype, candidate: *store.Candidate) void {
    _ = port.commit(candidate);
}

fn keep(held: Persistence) void {
    _ = held.enabled;
}

test "test code may drive the port" {
    var owner: Owner = undefined;
    _ = owner.history.commit(undefined);
}
