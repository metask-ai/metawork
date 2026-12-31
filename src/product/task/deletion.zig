const std = @import("std");

/// Product Task runtime-only state of the destructive deletion use case.
/// Archive and deletion are independent; Agent Session lifecycle is a
/// separate participant and never becomes a Task product state.
pub const State = enum(u8) {
    idle,
    deleting,
    failed,
};

pub const Session = enum(u8) {
    detached,
    attached,
    closing,
    retryable_close_failure,
};

/// How far the deletion of what the Task shares with other products is.
pub const Shared = enum(u8) {
    /// Nothing is shared.
    none,
    /// The history does not say yet that the Task is being deleted.
    unmarked,
    /// The shared copy is still there, as far as is known.
    there,
    gone,
};

/// Read-only owner facts consumed by deletion policy. Each fact remains owned
/// by its original subsystem; this type grants no capability to mutate it.
pub const Facts = struct {
    checkpoint_pending: bool,
    close_operation_running: bool,
    unfinalized_terminal_events: bool,
    session: Session,
    has_live_workers: bool,
    shared: Shared = .none,
};

pub const Decision = enum(u8) {
    wait,
    cancel_checkpoint,
    release_session,
    /// Say in the history that the Task is being deleted.
    commit_deletion_mark,
    commit_record_deletion,
};

/// Returns the single next effect for a Task deletion. The priority order is
/// the invariant: checkpoint ownership settles before Session release; event
/// publication settles before attachment teardown is observed; durable record
/// deletion happens only after every live reference is gone. A shared copy goes
/// after the history says so and before the record: whatever ends in between,
/// the next start knows what is left to do, and no copy is without a Task.
pub fn decide(state: State, facts: Facts) Decision {
    if (state != .deleting) return .wait;
    if (facts.checkpoint_pending) return .cancel_checkpoint;
    if (facts.close_operation_running or facts.unfinalized_terminal_events)
        return .wait;
    switch (facts.session) {
        .attached, .retryable_close_failure => return .release_session,
        .closing => return .wait,
        .detached => {},
    }
    if (facts.has_live_workers) return .wait;
    return switch (facts.shared) {
        .none, .gone => .commit_record_deletion,
        .unmarked => .commit_deletion_mark,
        .there => .wait,
    };
}

test "Task deletion policy advances resources in owner order" {
    const base: Facts = .{
        .checkpoint_pending = false,
        .close_operation_running = false,
        .unfinalized_terminal_events = false,
        .session = .detached,
        .has_live_workers = false,
    };
    try std.testing.expectEqual(Decision.wait, decide(.idle, base));
    try std.testing.expectEqual(Decision.wait, decide(.failed, base));
    try std.testing.expectEqual(Decision.commit_record_deletion, decide(.deleting, base));

    var facts = base;
    facts.has_live_workers = true;
    try std.testing.expectEqual(Decision.wait, decide(.deleting, facts));
    facts.session = .attached;
    try std.testing.expectEqual(Decision.release_session, decide(.deleting, facts));
    facts.checkpoint_pending = true;
    try std.testing.expectEqual(Decision.cancel_checkpoint, decide(.deleting, facts));
}

test "Task deletion policy makes failed Session release explicitly retryable" {
    const facts: Facts = .{
        .checkpoint_pending = false,
        .close_operation_running = false,
        .unfinalized_terminal_events = false,
        .session = .retryable_close_failure,
        .has_live_workers = false,
    };
    try std.testing.expectEqual(Decision.wait, decide(.failed, facts));
    try std.testing.expectEqual(Decision.release_session, decide(.deleting, facts));
}

test "a shared copy goes between the mark in the history and the record" {
    var facts: Facts = .{
        .checkpoint_pending = false,
        .close_operation_running = false,
        .unfinalized_terminal_events = false,
        .session = .detached,
        .has_live_workers = false,
        .shared = .unmarked,
    };
    try std.testing.expectEqual(Decision.commit_deletion_mark, decide(.deleting, facts));
    facts.shared = .there;
    try std.testing.expectEqual(Decision.wait, decide(.deleting, facts));
    facts.shared = .gone;
    try std.testing.expectEqual(Decision.commit_record_deletion, decide(.deleting, facts));
    // Nothing is marked while MetaWork still has the session itself.
    facts.shared = .unmarked;
    facts.session = .attached;
    try std.testing.expectEqual(Decision.release_session, decide(.deleting, facts));
    facts.session = .detached;
    facts.has_live_workers = true;
    try std.testing.expectEqual(Decision.wait, decide(.deleting, facts));
}
