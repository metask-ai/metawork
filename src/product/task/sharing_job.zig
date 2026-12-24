//! One blocking call on the Session of a shared conversation, off the main
//! thread: confirming what is on screen, or reading where its turns begin.
//! Whether the Session may change anything is `sharing`'s to say; this only
//! asks and brings the answer back.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const task_agent_session = @import("product_task_agent_session");
const worker_lease = @import("product_task_worker_lease");
const sharing = @import("product_task_sharing");

pub const Work = union(enum) {
    confirm: sharing.ContentId,
    turns: struct {
        session_id: [24]u8,
        /// What MetaWork confirmed last: how many messages, and the digest of
        /// the last one.
        from: u64,
        tail_digest: ?[32]u8,
        way: sharing.opening.Way,
        /// The version AgentCore found on disk under the lock.
        confirmed: sharing.ContentId,
    },
};

pub const Result = union(enum) {
    confirmed: sharing.machine.Confirmation,
    /// Null: they could not be read.
    turns: ?agent.SavedTurns,
};

pub const Job = struct {
    allocator: std.mem.Allocator,
    agent_runtime: agent.RuntimePort,
    access: task_agent_session.Access,
    /// Keeps the Session from being closed under the call.
    lease: worker_lease.WorkerLease,
    work: Work,
    result: Result = undefined,
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    pub fn run(self: *Job) void {
        self.result = switch (self.work) {
            .confirm => |content_id| .{ .confirmed = confirm(&self.access, content_id.slice()) },
            .turns => .{ .turns = self.read() catch null },
        };
        self.done.store(true, .release);
        _ = self.agent_runtime.notifyEventConsumer();
    }

    fn read(self: *Job) !?agent.SavedTurns {
        const wanted = &self.work.turns;
        // A new session is on disk once its first Run has ended. Until then
        // there is nothing to read, and AgentCore finds no such session.
        if (wanted.confirmed.eql(sharing.facts.never_saved)) return agent.SavedTurns.none;
        var turns = try self.access.savedTurns(self.allocator, &wanted.session_id, wanted.from) orelse return null;
        if (wanted.from == 0) return turns;
        if (wanted.tail_digest) |expected| if (turns.before_digest) |found|
            if (std.mem.eql(u8, &expected, &found)) return turns;
        // What came before may have changed too: all of it is needed.
        turns.deinit(self.allocator);
        return self.access.savedTurns(self.allocator, &wanted.session_id, 0);
    }

    /// Waits for the call, which cannot be interrupted, and frees everything
    /// but the result, which is the caller's.
    pub fn finish(self: *Job) Result {
        self.thread.join();
        const result = self.result;
        self.access.deinit();
        self.lease.deinit();
        const allocator = self.allocator;
        allocator.destroy(self);
        return result;
    }
};

fn confirm(access: *task_agent_session.Access, content_id: []const u8) sharing.machine.Confirmation {
    const answer = access.confirmSynced(content_id) catch |err| return .{ .failed = sharing.facts.answerOf(err) };
    return switch (answer) {
        .changed_elsewhere => .changed_elsewhere,
        .synced => |synced| .{ .synced = .{
            .content_id = sharing.ContentId.of(synced.content_id.slice()) orelse return .{ .failed = .failed },
            .wrote = switch (synced.wrote) {
                inline else => |wrote| @field(sharing.machine.Wrote, @tagName(wrote)),
            },
        } },
    };
}
