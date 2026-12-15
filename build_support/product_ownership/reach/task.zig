//! The Task aggregate of the G4 synthetic Control. Its public methods with a
//! mutable receiver change Task's state.

pub const Runtime = struct {
    next_task_id: u64 = 1,

    pub fn facts(self: *const Runtime, id: u64) u64 {
        return self.next_task_id + id;
    }

    pub fn scrub(self: *Runtime, id: u64) void {
        self.next_task_id +%= id;
    }

    pub fn renew(self: *Runtime, id: u64) void {
        self.next_task_id = id;
    }

    fn internal(self: *Runtime) void {
        self.next_task_id = 0;
    }
};

/// Task's own function another owner may be lent: it changes Task's state
/// through the context it is given.
pub fn scrubRetained(context: ?*anyopaque, id: u64) bool {
    const self: *Runtime = @ptrCast(@alignCast(context.?));
    self.scrub(id);
    return true;
}
