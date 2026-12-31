//! What of a shared conversation the user is told: one value, made from the
//! state and the clock, that says everything a view shows. It holds no text,
//! so two of them can be compared to see whether anything changed.

const std = @import("std");
const facts = @import("facts.zig");
const machine = @import("machine.zig");

/// The other application. A name MetaWork does not know is never shown.
pub const Product = enum {
    metacodes,
    metawork,
    other,

    pub fn of(name: ?facts.ProductName) Product {
        const text = if (name) |*value| value.slice() else return .other;
        return std.meta.stringToEnum(Product, text) orelse .other;
    }
};

/// Messages of the shared copy that can be read page by page. The text stays
/// where it is.
pub const Content = struct {
    /// Another number, another content: what was read before is read again.
    version: u64,
    /// Messages in the conversation, and where what others wrote begins.
    total: u64,
    begins: u64,
    /// Somebody went back in it: MetaWork's own Runs are not all in it.
    rewritten: bool,
    compact_boundary: u64,
    writer: Product,
    /// The Run it follows; null before the first one. MetaWork's later Runs
    /// come after it.
    after_run: ?u64,
};

/// The most places of what others wrote a view names: the latest ones.
pub const max_segments: usize = 64;

/// What was written elsewhere and is part of the Task's history: the history
/// names where it is, and Control reads it back while the Task is open.
pub const Adopted = struct {
    state: enum { loading, ready, failed } = .loading,
    /// What can be read page by page, as in `Content`. Null: nothing yet.
    version: ?u64 = null,
};

/// Behind another application MetaWork looks every ten seconds. What it saw
/// stands on screen until the next look is overdue as well.
pub const behind_fresh_ms: i64 = 15_000;

pub const Takeover = enum { none, confirming, asking, requesting, refused };

pub const Shown = struct {
    state: machine.Code,
    product: Product = .other,
    pid: ?u32 = null,
    /// Null unless the holder is busy.
    reason: ?facts.BusyReason = null,
    /// Since when, by the wall clock.
    since_ms: ?i64 = null,
    wakeups: u32 = 0,
    previous_execution: bool = false,
    /// The last look is too old to be believed.
    checking: bool = false,
    /// Nobody has it, and what is new is not on screen yet.
    loading: bool = false,
    load_failed: bool = false,
    newer_format: bool = false,
    root: ?facts.RootProblem = null,
    takeover: Takeover = .none,
    refusal: ?facts.Refusal = null,
    notice: machine.Notice = .none,
    /// How many messages the last reading brought.
    loaded: u64 = 0,
    controls: machine.Controls = .{},
    content: ?Content = null,
    adopted: Adopted = .{},
};

pub fn of(state: machine.State, now_ms: i64, content: ?Content, loaded: u64) Shown {
    var shown: Shown = .{
        .state = machine.codeOf(state),
        .controls = machine.controlsOf(state, now_ms),
        .content = content,
        .loaded = loaded,
    };
    const viewer = switch (state) {
        .viewer => |*viewer| viewer,
        .closed, .writer => return shown,
    };
    addRemote(&shown, viewer.remote);
    // AgentCore only refused to open it: who has it, and whether anybody still
    // does, the look that follows says.
    if (viewer.remote == .held and viewer.observed_at_ms == null) shown.state = .unavailable;
    shown.checking = machine.isStale(viewer, now_ms);
    shown.load_failed = viewer.read_failed;
    shown.loading = viewer.remote == .free and !viewer.read_failed and !machine.isCurrent(viewer);
    shown.notice = viewer.notice;
    switch (viewer.takeover) {
        .none => {},
        .confirming => |wakeups| {
            shown.takeover = .confirming;
            shown.wakeups = wakeups;
        },
        .asking => shown.takeover = .asking,
        .requesting => shown.takeover = .requesting,
        .refused => |reason| {
            shown.takeover = .refused;
            shown.refusal = reason;
        },
    }
    return shown;
}

/// `of` while MetaWork is behind another application. Only "checking" waits
/// longer there: what the user may do still goes by a look that is fresh.
pub fn behind(state: machine.State, now_ms: i64, content: ?Content, loaded: u64) Shown {
    var shown = of(state, now_ms, content, loaded);
    switch (state) {
        .viewer => |*viewer| shown.checking = machine.isOlderThan(viewer, now_ms, behind_fresh_ms),
        .closed, .writer => {},
    }
    return shown;
}

/// A row of the list whose Task is not open.
pub fn ofRow(remote: machine.Remote) Shown {
    var shown: Shown = .{ .state = machine.codeOfRemote(remote) };
    addRemote(&shown, remote);
    return shown;
}

fn addRemote(shown: *Shown, remote: machine.Remote) void {
    switch (remote) {
        .held => |holder| {
            shown.product = .of(holder.product);
            shown.pid = holder.pid;
            shown.since_ms = holder.phase_since_ms;
            shown.wakeups = holder.wakeups;
            shown.previous_execution = holder.previous_execution;
            if (holder.phase == .busy) shown.reason = holder.phase.busy;
        },
        .handing_over => |product| shown.product = .of(product),
        .root => |problem| shown.root = problem,
        .newer_format => shown.newer_format = true,
        .unobserved, .free, .deleted, .too_large => {},
    }
}

const testing = std.testing;
const sharing_opening = @import("opening.zig");

fn seen(holder: ?facts.Holder, messages: u64) facts.Observation {
    return .{ .present = .{ .holder = holder, .hint = .{ .messages = messages, .bytes = messages * 100 } } };
}

test "what is shown follows the conversation from one holder to the next" {
    const metacodes: facts.Holder = .{ .product = facts.ProductName.of("metacodes").?, .pid = 7, .phase = .{ .busy = .run }, .phase_since_ms = 50, .can_hand_over = true };
    var state: machine.State = .closed;
    _ = machine.step(&state, .viewed, 0);
    try testing.expect(of(state, 0, null, 0).checking);
    _ = machine.step(&state, .{ .observed = seen(metacodes, 2) }, 0);
    var shown = of(state, 0, null, 0);
    try testing.expectEqual(machine.Code.held_busy, shown.state);
    try testing.expectEqual(Product.metacodes, shown.product);
    try testing.expectEqual(facts.BusyReason.run, shown.reason.?);
    try testing.expect(!shown.checking and !shown.controls.send);
    try testing.expectEqual(false, shown.controls.take_over.?);
    // Nothing was heard for a while: what was seen is not believed.
    try testing.expect(of(state, machine.observation_fresh_ms + 1, null, 0).checking);
    // It let go, and wrote before: first the new content, then sending.
    _ = machine.step(&state, .{ .observed = seen(null, 4) }, 10);
    shown = of(state, 10, null, 0);
    try testing.expect(shown.loading and !shown.controls.send);
    try testing.expectEqual(machine.Notice.now_free, shown.notice);
    _ = machine.step(&state, .{ .read = .{ .shown = facts.ContentId.of("4:a:b").?, .hint = .{ .messages = 4, .bytes = 400 }, .unseen = true } }, 20);
    shown = of(state, 20, null, 2);
    try testing.expect(!shown.loading and shown.controls.send);
    try testing.expectEqual(2, shown.loaded);
}

test "behind another application a look stands on screen for longer, and nothing may be done by it for longer" {
    const metacodes: facts.Holder = .{ .product = facts.ProductName.of("metacodes").?, .pid = 7, .phase = .idle, .can_hand_over = true };
    for ([_]?facts.Holder{ null, metacodes }) |holder| {
        var state: machine.State = .closed;
        _ = machine.step(&state, .viewed, 0);
        try testing.expect(behind(state, 0, null, 0).checking);
        _ = machine.step(&state, .{ .observed = seen(holder, 0) }, 0);
        for ([_]struct { now_ms: i64, in_front: bool, behind: bool }{
            .{ .now_ms = machine.observation_fresh_ms, .in_front = false, .behind = false },
            .{ .now_ms = machine.observation_fresh_ms + 1, .in_front = true, .behind = false },
            .{ .now_ms = behind_fresh_ms, .in_front = true, .behind = false },
            .{ .now_ms = behind_fresh_ms + 1, .in_front = true, .behind = true },
        }) |case| {
            errdefer std.debug.print("after {d} ms\n", .{case.now_ms});
            const front = of(state, case.now_ms, null, 0);
            const back = behind(state, case.now_ms, null, 0);
            try testing.expectEqual(case.in_front, front.checking);
            try testing.expectEqual(case.behind, back.checking);
            try testing.expectEqual(front.controls, back.controls);
            const fresh = !case.in_front;
            if (holder == null) try testing.expectEqual(fresh, back.controls.send) else try testing.expectEqual(fresh, back.controls.take_over.?);
        }
    }
}

test "who has a conversation is not told before anybody looked" {
    const metacodes: facts.Holder = .{ .product = facts.ProductName.of("metacodes").?, .pid = 7, .phase = .idle, .can_hand_over = true };
    const way: sharing_opening.Attempt = .init(.checkpoint, true);
    for ([_][]const machine.Event{
        &.{.{ .open_planned = .in_use }},
        &.{ .{ .open_planned = .{ .open = way } }, .{ .open_answered = .in_use } },
    }) |refused| for ([_]?facts.Holder{ metacodes, .{}, null }) |holder| {
        var state: machine.State = .closed;
        _ = machine.step(&state, .viewed, 0);
        _ = machine.step(&state, .{ .observed = seen(null, 0) }, 0);
        _ = machine.step(&state, .{ .open = 7 }, 10);
        for (refused) |event| _ = machine.step(&state, event, 20);
        try testing.expect(state.viewer.opening == null);
        var shown = of(state, 20, null, 0);
        try testing.expect(shown.checking and !shown.controls.send);
        // The list goes by the state alone, and marks what somebody has.
        try testing.expectEqual(machine.Code.unavailable, shown.state);
        try testing.expectEqual(null, shown.root);

        // A look tells the rest, also of an application too old to say much.
        _ = machine.step(&state, .{ .observed = seen(holder, 0) }, 30);
        shown = of(state, 30, null, 0);
        try testing.expect(!shown.checking);
        // Nobody is said to have let go of what nobody was seen to have.
        if (holder == null) try testing.expectEqual(machine.Notice.none, shown.notice);
        try testing.expectEqual(@as(machine.Code, if (holder) |value| (if (value.product == null) .held_unsupported else .held_idle) else .free), shown.state);
        // Whoever was seen to have it is, once they have.
        if (holder == null) continue;
        _ = machine.step(&state, .{ .observed = seen(null, 0) }, 40);
        try testing.expectEqual(machine.Notice.now_free, of(state, 40, null, 0).notice);
    };
}

test "whoever the look an opening waited for has found goes on being named" {
    const metacodes: facts.Holder = .{ .product = facts.ProductName.of("metacodes").?, .pid = 7, .phase = .idle, .can_hand_over = true };
    for ([_]facts.Holder{ metacodes, .{ .pid = 7 } }) |holder| {
        var state: machine.State = .closed;
        _ = machine.step(&state, .viewed, 0);
        _ = machine.step(&state, .{ .observed = seen(null, 0) }, 0);
        _ = machine.step(&state, .{ .open = 7 }, 10);
        _ = machine.step(&state, .{ .observed = seen(holder, 0) }, 20);
        _ = machine.step(&state, .{ .open_planned = .in_use }, 20);
        try testing.expect(state.viewer.opening == null);
        const shown = of(state, 20, null, 0);
        try testing.expect(!shown.checking and !shown.controls.send);
        try testing.expectEqual(7, shown.pid.?);
        try testing.expectEqual(Product.of(holder.product), shown.product);
        try testing.expectEqual(@as(machine.Code, if (holder.product == null) .held_unsupported else .held_idle), shown.state);
        // And so are they when they let go.
        _ = machine.step(&state, .{ .observed = seen(null, 0) }, 30);
        try testing.expectEqual(machine.Notice.now_free, of(state, 30, null, 0).notice);
    }
    // What a look finds while AgentCore opens it may be that opening itself.
    var state: machine.State = .closed;
    _ = machine.step(&state, .viewed, 0);
    _ = machine.step(&state, .{ .observed = seen(null, 0) }, 0);
    _ = machine.step(&state, .{ .open = 7 }, 10);
    _ = machine.step(&state, .{ .open_planned = .{ .open = .init(.checkpoint, true) } }, 10);
    _ = machine.step(&state, .{ .observed = seen(metacodes, 0) }, 20);
    _ = machine.step(&state, .{ .open_answered = .in_use }, 20);
    try testing.expect(of(state, 20, null, 0).checking);
}

test "a name nobody knows is another application" {
    try testing.expectEqual(Product.other, Product.of(null));
    try testing.expectEqual(Product.other, Product.of(facts.ProductName.of("evil\n\x1b[31m").?));
    try testing.expectEqual(Product.metawork, Product.of(facts.ProductName.of("metawork").?));
}

test "a row tells who has it, and a broken folder is never a deleted conversation" {
    try testing.expectEqual(machine.Code.free, ofRow(.free).state);
    try testing.expectEqual(machine.Code.deleted, ofRow(.deleted).state);
    const root = ofRow(.{ .root = .emptied });
    try testing.expectEqual(machine.Code.unavailable, root.state);
    try testing.expectEqual(facts.RootProblem.emptied, root.root.?);
}
