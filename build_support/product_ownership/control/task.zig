//! The Task aggregate of the G5 and G8 synthetic Control.

pub const Runtime = struct {
    next_task_id: u64 = 1,

    pub const InstalledBinding = struct { protocol: u8, target: ?struct { protocol: u8 } };
    pub const ModelFacts = struct { installed: ?InstalledBinding, intent: ?u64 };

    pub fn modelFacts(self: *const Runtime, id: u64) ?ModelFacts {
        _ = self;
        _ = id;
        return null;
    }

    pub fn sendInput(self: *Runtime, id: u64) void {
        _ = self;
        _ = id;
    }

    pub fn setApprovalMode(self: *Runtime, id: u64) void {
        _ = self;
        _ = id;
    }
};
