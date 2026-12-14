//! The registered writer: its calls are reported as writes, not violations.

const store = @import("persistence.zig");

pub const Writer = struct {
    port: store.Capability,

    pub fn commit(self: *Writer, candidate: *store.Candidate) store.Commit {
        return self.port.commit(candidate);
    }

    pub fn readBack(self: *Writer, token: store.Token) store.Commit {
        return self.port.resolveCommit(token);
    }
};
