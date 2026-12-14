//! The Office requests Runs raised, carried from LoadOfficeDependencies'
//! callback thread to the main thread, where Control hands each to its Task.
//! A callback never waits for the main thread's work: the main thread holds
//! the lock only to copy what is queued, so a callback that finds it taken
//! waits that long and no longer. Only a full box drops a request; the model
//! still has its status, and only the card is missing, until the user asks
//! again.
const std = @import("std");

/// The Run that found the component not ready while someone could answer.
pub const Request = struct { task_id: u64, run_id: u64 };

pub const capacity = 16;

/// What a Run's call learns of its request.
pub const Ask = enum {
    /// Handed over; the main thread takes it on its next pass.
    kept,
    /// The user declined this Run's request: tell the model so.
    declined,
    /// Not kept: the box is full or closed.
    dropped,
};

pub const Mailbox = struct {
    mutex: std.Io.Mutex = .init,
    items: [capacity]Request = undefined,
    len: usize = 0,
    closed: bool = false,
    /// The Runs whose request the user declined, newest last; the oldest
    /// goes first when it is full. A declined Run is still running only
    /// briefly, so a few are enough.
    declines: [capacity]Request = undefined,
    declines_len: usize = 0,
    declines_next: usize = 0,

    /// Any thread.
    pub fn ask(self: *Mailbox, io: std.Io, request: Request) Ask {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed) return .dropped;
        for (self.declines[0..self.declines_len]) |item| if (std.meta.eql(item, request)) return .declined;
        // A Run that asks again raises the same request.
        for (self.items[0..self.len]) |item| if (std.meta.eql(item, request)) return .kept;
        if (self.len == capacity) return .dropped;
        self.items[self.len] = request;
        self.len += 1;
        return .kept;
    }

    /// Main thread: the user declined this Run's request.
    pub fn decline(self: *Mailbox, io: std.Io, request: Request) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.declines[self.declines_next] = request;
        self.declines_next = (self.declines_next + 1) % capacity;
        self.declines_len = @min(self.declines_len + 1, capacity);
    }

    /// Main thread: what arrived since the last call, oldest first.
    pub fn take(self: *Mailbox, io: std.Io, out: *[capacity]Request) []Request {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const count = self.len;
        @memcpy(out[0..count], self.items[0..count]);
        self.len = 0;
        return out[0..count];
    }

    /// Nothing is kept from now on.
    pub fn close(self: *Mailbox, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
        self.len = 0;
    }
};

test "the Office handoff keeps each Run's request once, in order, until it is full or closed" {
    const io = std.testing.io;
    var box: Mailbox = .{};
    var out: [capacity]Request = undefined;
    try std.testing.expectEqual(Ask.kept, box.ask(io, .{ .task_id = 1, .run_id = 2 }));
    try std.testing.expectEqual(Ask.kept, box.ask(io, .{ .task_id = 3, .run_id = 4 }));
    try std.testing.expectEqual(Ask.kept, box.ask(io, .{ .task_id = 1, .run_id = 2 }));
    const taken = box.take(io, &out);
    try std.testing.expectEqual(@as(usize, 2), taken.len);
    try std.testing.expectEqual(Request{ .task_id = 1, .run_id = 2 }, taken[0]);
    try std.testing.expectEqual(Request{ .task_id = 3, .run_id = 4 }, taken[1]);
    try std.testing.expectEqual(@as(usize, 0), box.take(io, &out).len);
    for (0..capacity) |index| try std.testing.expectEqual(Ask.kept, box.ask(io, .{ .task_id = 9, .run_id = index + 1 }));
    try std.testing.expectEqual(Ask.dropped, box.ask(io, .{ .task_id = 9, .run_id = capacity + 1 }));
    box.close(io);
    try std.testing.expectEqual(@as(usize, 0), box.take(io, &out).len);
    try std.testing.expectEqual(Ask.dropped, box.ask(io, .{ .task_id = 1, .run_id = 2 }));
}

test "a Run whose request the user declined is told so, and raises nothing" {
    const io = std.testing.io;
    var box: Mailbox = .{};
    var out: [capacity]Request = undefined;
    box.decline(io, .{ .task_id = 1, .run_id = 2 });
    try std.testing.expectEqual(Ask.declined, box.ask(io, .{ .task_id = 1, .run_id = 2 }));
    try std.testing.expectEqual(@as(usize, 0), box.take(io, &out).len);
    try std.testing.expectEqual(Ask.kept, box.ask(io, .{ .task_id = 1, .run_id = 3 }));
    // The oldest decline goes first once the record is full.
    for (0..capacity) |index| box.decline(io, .{ .task_id = 5, .run_id = index + 1 });
    try std.testing.expectEqual(Ask.kept, box.ask(io, .{ .task_id = 1, .run_id = 2 }));
    try std.testing.expectEqual(Ask.declined, box.ask(io, .{ .task_id = 5, .run_id = capacity }));
}

test "the Office handoff keeps every request callbacks put while the main thread takes" {
    const io = std.testing.io;
    var box: Mailbox = .{};
    const Callback = struct {
        fn run(target: *Mailbox, task_id: u64) void {
            for (0..2) |run_id| std.debug.assert(target.ask(std.testing.io, .{ .task_id = task_id, .run_id = run_id + 1 }) == .kept);
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*thread, index| thread.* = try std.Thread.spawn(.{}, Callback.run, .{ &box, index + 1 });
    var seen: [8][2]bool = @splat(@splat(false));
    var out: [capacity]Request = undefined;
    var total: usize = 0;
    while (total < 16) {
        for (box.take(io, &out)) |request| {
            seen[request.task_id - 1][request.run_id - 1] = true;
            total += 1;
        }
        try std.Thread.yield();
    }
    for (threads) |thread| thread.join();
    for (seen) |runs| for (runs) |kept| try std.testing.expect(kept);
    try std.testing.expectEqual(@as(usize, 0), box.take(io, &out).len);
}
