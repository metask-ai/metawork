//! A conversation that another application can open and continue, as Task
//! policy. Pure: it holds no Session, store, clock or thread. What is stored of
//! it is `shared_session`'s.
//!
//! - `facts`: what is stored and observed.
//! - `opening`: which way a conversation is opened, and what a missing one means.
//! - `machine`: what the Task may do now, and what follows an event.
//! - `shown`: what of it a view tells.
//! - `adoption`: what was written elsewhere, where it is shown, and which
//!   messages can still be edited.
//! - `manage`: renaming, archiving and deleting what both sides show.

pub const facts = @import("sharing/facts.zig");
pub const opening = @import("sharing/opening.zig");
pub const machine = @import("sharing/machine.zig");
pub const adoption = @import("sharing/adoption.zig");
pub const manage = @import("sharing/manage.zig");
pub const shown = @import("sharing/shown.zig");

pub const ContentId = facts.ContentId;
pub const Observation = facts.Observation;
pub const Answer = facts.Answer;
pub const State = machine.State;
pub const Event = machine.Event;
pub const Action = machine.Action;
pub const step = machine.step;
pub const codeOf = machine.codeOf;
pub const controlsOf = machine.controlsOf;

test "a message comes back into the input as the Renderer puts it there" {
    // scripts/returned-messages.test.mjs holds the Renderer to the same cases.
    const std = @import("std");
    const Case = struct { returned: []const []const u8, draft: []const u8, expected: []const u8 };
    const cases = try std.json.parseFromSlice([]const Case, std.testing.allocator, @embedFile("sharing/restored_draft_cases.json"), .{});
    defer cases.deinit();
    try std.testing.expect(cases.value.len > 0);
    for (cases.value) |case| {
        const text = try machine.restoredDraft(std.testing.allocator, case.returned, case.draft);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(case.expected, text);
    }
}

test {
    _ = facts;
    _ = opening;
    _ = machine;
    _ = adoption;
    _ = @import("sharing/crash_points.zig");
    _ = shown;
    _ = manage;
}
