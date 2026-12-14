//! The Office requests Runs raised, carried from LoadOfficeDependencies'
//! callback thread to the main thread, where Control hands each to its Task.
//! A callback never waits for the main thread: when the lock is taken or
//! the box is full, the request is dropped. The model still has its status;
//! only the card is missing, until the user asks again.
const std = @import("std");

/// The Run that found the component not ready while someone could answer.
pub const Request = struct { task_id: u64, run_id: u64 };

pub const capacity = 16;

pub const Mailbox = struct {
    mutex: std.Io.Mutex = .init,
    items: [capacity]Request = undefined,
    len: usize = 0,
    closed: bool = false,

    /// Any thread. False when the request was not kept.
    pub fn tryPut(self: *Mailbox, io: std.Io, request: Request) bool {
        if (!self.mutex.tryLock()) return false;
        defer self.mutex.unlock(io);
        if (self.closed) return false;
        // A Run that asks again raises the same request.
        for (self.items[0..self.len]) |item| if (std.meta.eql(item, request)) return true;
        if (self.len == capacity) return false;
        self.items[self.len] = request;
        self.len += 1;
        return true;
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
    try std.testing.expect(box.tryPut(io, .{ .task_id = 1, .run_id = 2 }));
    try std.testing.expect(box.tryPut(io, .{ .task_id = 3, .run_id = 4 }));
    try std.testing.expect(box.tryPut(io, .{ .task_id = 1, .run_id = 2 }));
    const taken = box.take(io, &out);
    try std.testing.expectEqual(@as(usize, 2), taken.len);
    try std.testing.expectEqual(Request{ .task_id = 1, .run_id = 2 }, taken[0]);
    try std.testing.expectEqual(Request{ .task_id = 3, .run_id = 4 }, taken[1]);
    try std.testing.expectEqual(@as(usize, 0), box.take(io, &out).len);
    for (0..capacity) |index| try std.testing.expect(box.tryPut(io, .{ .task_id = 9, .run_id = index + 1 }));
    try std.testing.expect(!box.tryPut(io, .{ .task_id = 9, .run_id = capacity + 1 }));
    box.close(io);
    try std.testing.expectEqual(@as(usize, 0), box.take(io, &out).len);
    try std.testing.expect(!box.tryPut(io, .{ .task_id = 1, .run_id = 2 }));
}

test "the Office handoff never waits for a holder of its lock" {
    const io = std.testing.io;
    var box: Mailbox = .{};
    box.mutex.lockUncancelable(io);
    try std.testing.expect(!box.tryPut(io, .{ .task_id = 1, .run_id = 2 }));
    box.mutex.unlock(io);
    try std.testing.expect(box.tryPut(io, .{ .task_id = 1, .run_id = 2 }));
}
