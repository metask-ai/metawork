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
    confirm: struct {
        shown: sharing.ContentId,
        session_id: [24]u8,
        /// The Task's directory, the job's own copy.
        workspace: []const u8,
    },
    turns: struct {
        session_id: [24]u8,
        /// What MetaWork confirmed last: how many messages, and the digest of
        /// the last one.
        from: u64,
        tail_digest: ?[32]u8,
        /// The version it had last as far as MetaWork knows.
        version: ?sharing.ContentId,
        /// Its own last turn before that, when it can be compared.
        last_turn: ?sharing.facts.LastTurn,
        way: sharing.opening.Way,
        /// The version AgentCore found on disk under the lock.
        confirmed: sharing.ContentId,
    },
};

pub const Result = union(enum) {
    confirmed: struct {
        answer: sharing.machine.Confirmation,
        /// Who wrote the conversation last, before AgentCore repaired or added
        /// anything. Null when nobody could say.
        writer: ?sharing.adoption.Writer,
    },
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
            // In this order: confirming may write, and then it is MetaWork.
            .confirm => |*wanted| .{ .confirmed = .{
                .writer = self.lastWriter(wanted.workspace, &wanted.session_id),
                .answer = confirm(&self.access, wanted.shown.slice()),
            } },
            .turns => .{ .turns = self.read() catch null },
        };
        self.done.store(true, .release);
        _ = self.agent_runtime.notifyEventConsumer();
    }

    /// MetaWork has the conversation, so it stays whoever this names. Looks
    /// from before may have found a change of MetaWork's own, or nobody looked.
    /// Whatever goes wrong here, the conversation is confirmed all the same.
    fn lastWriter(self: *Job, workspace: []const u8, session_id: *const [24]u8) ?sharing.adoption.Writer {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const looked = (self.agent_runtime.lookAtShared(arena.allocator(), .{ .workspace = workspace, .session_ids = &.{session_id} }) catch return null) orelse return null;
        if (looked.len != 1 or looked[0] != .present) return null;
        return switch (looked[0].present.writer orelse return null) {
            .metacodes => .metacodes,
            .metawork => .metawork,
            .other => .other,
        };
    }

    fn read(self: *Job) !?agent.SavedTurns {
        const wanted = &self.work.turns;
        // A new session is on disk once its first Run has ended. Until then
        // there is nothing to read, and AgentCore finds no such session.
        if (wanted.confirmed.eql(sharing.facts.never_saved)) return agent.SavedTurns.none;
        var turns = try self.access.savedTurns(self.allocator, &wanted.session_id, wanted.from) orelse return null;
        if (wanted.from == 0) return turns;
        {
            errdefer turns.deinit(self.allocator);
            if (wanted.tail_digest) |expected| if (turns.before_digest) |found|
                if (std.mem.eql(u8, &expected, &found) and try self.lastTurnKept(&turns) and !changedBefore(wanted, &turns)) return turns;
        }
        // What came before may have changed too: all of it is needed.
        turns.deinit(self.allocator);
        return self.access.savedTurns(self.allocator, &wanted.session_id, 0);
    }

    /// Whether only what comes before the last turn can say what changed: nothing
    /// follows it, and this is another version all the same.
    fn changedBefore(wanted: *const @FieldType(Work, "turns"), turns: *const agent.SavedTurns) bool {
        const version = if (wanted.version) |*known| known else return false;
        return turns.count == wanted.from and !std.mem.eql(u8, version.slice(), turns.content_id.slice());
    }

    /// Whether MetaWork's last turn is still in the version `turns` is of. When
    /// that cannot be read nothing is known, and nothing is to be stored: what
    /// is said to be somebody else's stays so.
    fn lastTurnKept(self: *Job, turns: *const agent.SavedTurns) !bool {
        const wanted = &self.work.turns;
        const last = wanted.last_turn orelse return true;
        var found = try self.access.savedTurns(self.allocator, &wanted.session_id, last.at) orelse return error.NotRead;
        defer found.deinit(self.allocator);
        if (!std.mem.eql(u8, found.content_id.slice(), turns.content_id.slice())) return error.NotRead;
        return last.kept(for (found.turns) |turn| {
            if (turn.at == last.at) break turn.input;
        } else null, found.first_unclear);
    }

    /// Waits for the call, which cannot be interrupted, and frees everything
    /// but the result, which is the caller's.
    pub fn finish(self: *Job) Result {
        self.thread.join();
        const result = self.result;
        self.access.deinit();
        self.lease.deinit();
        const allocator = self.allocator;
        if (self.work == .confirm) allocator.free(self.work.confirm.workspace);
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
