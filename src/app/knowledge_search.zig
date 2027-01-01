//! Runs' SearchKnowledge calls in the window process. A call comes on a
//! callback's thread and stays there until it is answered; the coordinator
//! serves it on the main thread, as it serves the page, since only that thread
//! may lend the account's token and knows which keys to hide.
//!
//! A callback otherwise never waits for the main thread. This one may because
//! it only reads, ends within `limit`, and leaves by itself when it is
//! cancelled: neither needs the main thread, so the main thread may wait for
//! the call's Run or process to end.
const std = @import("std");
const agent = @import("metawork_agent");
const control_ports = @import("metawork_product_control_ports");
const Query = @import("metawork_product_knowledge").search.Query;

const Outcome = agent.search_knowledge.Outcome;
const unavailable: Outcome = .{ .failed = .unavailable };

/// The whole call, its wait for a turn and for Account included.
const limit: std.Io.Duration = .fromSeconds(30);

/// One call, on its own thread's stack for as long as it is in the list.
const Call = struct {
    node: std.DoublyLinkedList.Node = .{},
    id: u64,
    allocator: std.mem.Allocator,
    account: []const u8,
    query: Query,
    deadline: std.Io.Clock.Timestamp,
    /// Its event also tells the call's thread of an answer.
    cancellation: *agent.CompletionCancellation,
    taken: bool = false,
    outcome: ?Outcome = null,
};

pub const Taken = struct { id: u64, account: []const u8, query: Query, deadline: std.Io.Clock.Timestamp };

pub const Calls = struct {
    io: std.Io,
    wake_context: ?*anyopaque,
    wake_fn: *const fn (?*anyopaque) anyerror!void,
    limit: std.Io.Duration = limit,
    /// Held for memory only, never while anything is waited for.
    mutex: std.Io.Mutex = .init,
    list: std.DoublyLinkedList = .{},
    last_id: u64 = 0,
    closed: bool = false,

    pub fn port(self: *Calls) control_ports.KnowledgeSearch {
        return .{ .context = self, .search_fn = search };
    }

    fn search(context: *anyopaque, allocator: std.mem.Allocator, account: []const u8, query: Query, cancellation: *agent.CompletionCancellation) Outcome {
        const self: *Calls = @ptrCast(@alignCast(context));
        var call: Call = .{
            .id = undefined,
            .allocator = allocator,
            .account = account,
            .query = query,
            .deadline = .fromNow(self.io, .{ .raw = self.limit, .clock = .boot }),
            .cancellation = cancellation,
        };
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.closed) return unavailable;
            self.last_id += 1;
            call.id = self.last_id;
            self.list.append(&call.node);
        }
        self.wake_fn(self.wake_context) catch {};
        // A wait may end early: then the clock is only looked at again.
        while (!cancellation.event.isSet() and call.deadline.durationFromNow(self.io).raw.nanoseconds > 0)
            cancellation.event.waitTimeout(self.io, .{ .deadline = call.deadline }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => break,
            };
        self.mutex.lockUncancelable(self.io);
        self.list.remove(&call.node);
        self.mutex.unlock(self.io);
        if (call.outcome) |outcome| return outcome;
        // Its request is no longer wanted.
        self.wake_fn(self.wake_context) catch {};
        return if (cancellation.isRequested()) .{ .failed = .cancelled } else unavailable;
    }

    /// The next call nobody serves, copied to `arena`.
    pub fn take(self: *Calls, arena: std.mem.Allocator) std.mem.Allocator.Error!?Taken {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var next = self.list.first;
        while (next) |node| : (next = node.next) {
            const call = callOf(node);
            if (call.taken) continue;
            const taken: Taken = .{ .id = call.id, .account = try arena.dupe(u8, call.account), .query = try call.query.clone(arena), .deadline = call.deadline };
            call.taken = true;
            return taken;
        }
        return null;
    }

    /// Whether the call still waits for its answer.
    pub fn stands(self: *Calls, id: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.find(id) != null;
    }

    /// Null when nothing could be searched. A call that left takes nothing.
    pub fn answer(self: *Calls, id: u64, found: ?[]const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.settle(self.find(id) orelse return, found);
    }

    /// Every call ends now, and none begins any more.
    pub fn close(self: *Calls) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closed = true;
        var next = self.list.first;
        while (next) |node| : (next = node.next) self.settle(callOf(node), null);
    }

    fn settle(self: *Calls, call: *Call, found: ?[]const u8) void {
        if (call.outcome != null) return;
        call.outcome = if (found) |text| if (call.allocator.dupe(u8, text)) |copy| .{ .found = copy } else |_| unavailable else unavailable;
        call.cancellation.event.set(self.io);
    }

    fn callOf(node: *std.DoublyLinkedList.Node) *Call {
        return @alignCast(@fieldParentPtr("node", node));
    }

    fn find(self: *Calls, id: u64) ?*Call {
        var next = self.list.first;
        while (next) |node| : (next = node.next) {
            const call = callOf(node);
            if (call.id == id) return call;
        }
        return null;
    }
};
