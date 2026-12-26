//! One change AgentCore is asked for on what a Task shares with other
//! products: a title, an archive mark or a deletion. It blocks on the disk and
//! on AgentCore's locks, so never on the main thread. No Task reference and no
//! Task worker lease.
const std = @import("std");
const agent = @import("metawork_agent_contract");
const task = @import("metawork_product_task");

/// Each Task has one at most, so this only bounds many Tasks at once; one that
/// finds the lane full waits for the next free place.
pub const capacity = 4;

/// An answer that never came is asked for again this often: every change can
/// be repeated, and a session that is not there then counts as deleted.
const attempts = 3;

/// What one job owns and brings back. Its thread runs `run` only.
pub const Work = struct {
    io: std.Io,
    prepared: task.PreparedSharedChange,
    agent_runtime: agent.port.RuntimePort,
    outcome: agent.saved_change.Outcome = .unknown,

    pub fn run(self: *Work, cancellation: *agent.CompletionCancellation) void {
        for (0..attempts) |attempt| {
            if (attempt != 0) cancellation.event.waitTimeout(self.io, .{ .duration = .{
                .raw = .fromMilliseconds(task.sharing.manage.unknown_retry_ms),
                .clock = .awake,
            } }) catch {};
            if (cancellation.isRequested()) return;
            self.outcome = self.agent_runtime.changeSaved(self.prepared.target, self.prepared.change);
            if (self.outcome != .unknown) return;
        }
    }

    pub fn deinit(self: *Work) void {
        self.prepared.deinit();
    }
};

pub const Jobs = agent.auxiliary.Jobs(Work, capacity);

const testing = std.testing;

/// Answers with `answers` in turn.
const FakeRuntime = struct {
    answers: []const agent.saved_change.Outcome,
    asked: usize = 0,
    vtable: agent.port.RuntimePort.VTable = undefined,

    fn port(self: *FakeRuntime) agent.port.RuntimePort {
        self.vtable = agent.port.RuntimePort.quiet.vtable.*;
        self.vtable.change_saved = changeSaved;
        return .{ .context = self, .vtable = &self.vtable };
    }

    fn changeSaved(context: ?*anyopaque, _: agent.saved_change.Target, _: agent.saved_change.Change) agent.saved_change.Outcome {
        const self: *FakeRuntime = @ptrCast(@alignCast(context.?));
        defer self.asked += 1;
        return self.answers[self.asked];
    }
};

fn testWork(fake: *FakeRuntime) Work {
    const arena: std.heap.ArenaAllocator = .init(testing.allocator);
    return .{ .io = testing.io, .agent_runtime = fake.port(), .prepared = .{
        .arena = arena.state,
        .allocator = testing.allocator,
        .task_id = 1,
        .serial = 1,
        .published = true,
        .target = .{ .place = .{ .cwd = "/work", .id = "0123456789abcdef01234567".* }, .root = "/shared" },
        .change = .{ .delete = agent.saved_change.Version.of("none").? },
    } };
}

test "an answer is taken at once, and a missing one asked for again" {
    var once: FakeRuntime = .{ .answers = &.{.in_use} };
    var cancellation: agent.CompletionCancellation = .{};
    var work = testWork(&once);
    defer work.deinit();
    work.run(&cancellation);
    try testing.expectEqual(1, once.asked);
    try testing.expect(work.outcome == .in_use);
    // Quitting asks nothing more, and claims nothing.
    var none: FakeRuntime = .{ .answers = &.{} };
    cancellation.request();
    var stopped = testWork(&none);
    defer stopped.deinit();
    stopped.run(&cancellation);
    try testing.expectEqual(0, none.asked);
    try testing.expect(stopped.outcome == .unknown);
}
