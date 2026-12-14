//! Stand-in for task/persistence.zig: the history store port. Its own methods
//! call its function fields; that is the port's code, not a write.

pub const Candidate = struct {};
pub const Token = u64;
pub const Commit = enum { committed, failed, outcome_unknown };

pub const Capability = struct {
    context: ?*anyopaque = null,
    enabled: bool = true,
    commit_fn: *const fn (?*anyopaque, *Candidate) Commit,
    confirmed_commit_fn: *const fn (?*anyopaque, *Candidate) Commit,
    resolve_commit_fn: *const fn (?*anyopaque, Token) Commit,

    pub fn commit(self: Capability, candidate: *Candidate) Commit {
        return self.commit_fn(self.context, candidate);
    }

    pub fn commitConfirmed(self: Capability, candidate: *Candidate) Commit {
        return self.confirmed_commit_fn(self.context, candidate);
    }

    pub fn resolveCommit(self: Capability, token: Token) Commit {
        return self.resolve_commit_fn(self.context, token);
    }
};
