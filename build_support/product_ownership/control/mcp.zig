//! An aggregate facade for the G5 and G8 synthetic Control: `inner` and
//! `pending` are its own fields, `applying` and `apply` its answers.

pub const Runtime = struct {
    inner: struct { state: struct { management: ?u8 = null } = .{} } = .{},
    pending: ?u64 = null,

    pub fn applying(self: *const Runtime) bool {
        return self.pending != null;
    }

    pub fn apply(self: *Runtime) void {
        self.pending = null;
    }
};
