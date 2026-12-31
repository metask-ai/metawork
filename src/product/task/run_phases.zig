//! What a Run spends its time on, for the log only. A Run is in one phase at a
//! time, so tools running side by side count once and the phases add up to the
//! Run. Main thread only.

const std = @import("std");
const ToolKind = @import("state.zig").ToolKind;

pub const Phase = enum {
    /// The model answers, from the request on.
    model,
    tools,
    /// A step waits for the automatic review, or for a person.
    review,
    user,
    /// A failed model request is asked again, until the model answers.
    retry,
    compact,
    /// Starting, finishing, handing a request over, and what nobody can tell.
    other,
};

/// One unbroken time in a phase.
pub const Stay = struct {
    phase: Phase,
    elapsed_ms: u64,
    /// Of several tools running, the one that started first.
    tool: ?ToolKind = null,
};

pub const Meter = struct {
    /// Zero while no Run is timed.
    run_id: u64 = 0,
    phase: Phase = .other,
    since_ms: u64 = 0,
    tool: ?ToolKind = null,
    spent_ms: std.EnumArray(Phase, u64) = .initFill(0),

    /// Times nothing when there is no clock.
    pub fn begin(run_id: u64, now_ms: ?u64) Meter {
        return .{ .run_id = if (now_ms == null) 0 else run_id, .since_ms = now_ms orelse 0 };
    }

    pub fn current(self: *const Meter, run_id: u64, now_ms: ?u64) ?Stay {
        if (self.run_id == 0 or self.run_id != run_id) return null;
        return .{ .phase = self.phase, .elapsed_ms = (now_ms orelse return null) -| self.since_ms, .tool = self.tool };
    }

    /// The Run goes on in `phase`; null when it ended. Returns the stay that
    /// this ends.
    pub fn enter(self: *Meter, run_id: u64, phase: ?Phase, now_ms: ?u64) ?Stay {
        if (self.phase == phase) return null;
        const ended = self.current(run_id, now_ms) orelse return null;
        self.spent_ms.getPtr(ended.phase).* += ended.elapsed_ms;
        self.since_ms += ended.elapsed_ms;
        self.phase = phase orelse .other;
        self.tool = null;
        return ended;
    }
};
