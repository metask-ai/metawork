//! The ManageMcp ingress: a Run's callback adds, removes or lists without
//! ever waiting for main. Each of add and remove has one nonblocking slot;
//! canonical pending data stays on main. Main publishes a directory of the
//! current servers, which callbacks answer `list` from and check names
//! against; main checks again when it takes a request.
const std = @import("std");
const agent = @import("metawork_agent_contract");
const ports = @import("product_mcp_ports");
const configuration = @import("product_mcp_configuration");

const mcp_manage = agent.mcp_manage;

pub const AddPayload = struct {
    id: u64,
    task_id: u64,
    run_id: u64,
    run_generation: u64,
    /// The add arguments as the model sent them.
    draft: mcp_manage.OwnedBytes,
    pub fn deinit(self: *AddPayload) void {
        self.draft.deinit();
        self.* = undefined;
    }
};

pub const RemovePayload = struct {
    task_id: u64,
    run_id: u64,
    run_generation: u64,
    /// Owned in the name's allocator.
    server_id: []u8,
    name: mcp_manage.OwnedBytes,
    pub fn deinit(self: *RemovePayload) void {
        self.name.allocator.free(self.server_id);
        self.name.deinit();
        self.* = undefined;
    }
};

pub const Transport = enum { http, stdio };

/// What an add of a server's name does to it.
pub const Class = enum {
    /// Works, or was added by hand: an add of its name is refused.
    settled,
    /// An installation of it is under way.
    installing,
    /// Its installation failed, was cancelled or found no tools, and the
    /// user has not since enabled it with tools: an add of its name with
    /// the same transport repairs it.
    repairable,
};

pub const Entry = struct {
    id: []u8,
    /// The exact display name, compared byte for byte.
    name: []u8,
    transport: Transport,
    class: Class,
    /// Signing in or being tested: a remove waits for that to finish.
    busy: bool,
};

/// The servers and the model's list, as main last published them.
pub const Directory = struct {
    entries: []Entry = &.{},
    list: []u8 = &.{},

    pub fn deinit(self: *Directory, allocator: std.mem.Allocator) void {
        for (self.entries) |entry| {
            allocator.free(entry.id);
            allocator.free(entry.name);
        }
        allocator.free(self.entries);
        allocator.free(self.list);
        self.* = .{};
    }
};

/// How a name matches the published servers.
pub const Match = union(enum) {
    none,
    one: Entry,
    several,
};

pub fn match(entries: []const Entry, name: []const u8) Match {
    var found: ?Entry = null;
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.name, name)) continue;
        if (found != null) return .several;
        found = entry;
    }
    return if (found) |entry| .{ .one = entry } else .none;
}

/// What an add of `name` with `transport` comes to against `entries`: a new
/// server, the repair of a failed one, or a refusal.
pub fn addTarget(entries: []const Entry, name: []const u8, transport: Transport) union(enum) { new, repair, refused: mcp_manage.Refusal } {
    return switch (match(entries, name)) {
        .none => .new,
        .several => .{ .refused = .ambiguous },
        .one => |entry| switch (entry.class) {
            .installing => .{ .refused = .busy },
            .settled => .{ .refused = .exists },
            .repairable => if (entry.transport == transport) .repair else .{ .refused = .exists },
        },
    };
}

pub const Mailbox = struct {
    allocator: std.mem.Allocator,
    notifier: ports.Notifier,
    io: ?std.Io = null,
    mutex: std.Io.Mutex = .init,
    closed: bool = false,
    next_id: u64 = 0,
    /// The add held by main until its installation settles.
    reserved_id: u64 = 0,
    queued: ?AddPayload = null,
    removal: ?RemovePayload = null,
    published: bool = false,
    directory: Directory = .{},

    pub fn input(self: *Mailbox, io: std.Io) agent.McpManageInput {
        if (self.io == null) self.io = io;
        return .{ .context = self, .allocator = self.allocator, .submit_fn = submit, .list_fn = list, .wake_fn = wake };
    }

    fn submit(raw: *anyopaque, run: agent.McpManageRunIdentity, submission: agent.McpManageSubmission) agent.McpManageAnswer {
        const self: *Mailbox = @ptrCast(@alignCast(raw));
        if (run.task_id == 0 or run.run_id == 0 or run.generation == 0) return .{ .refused = .cancelled };
        return switch (submission) {
            .add => |draft| self.submitAdd(run, draft),
            .remove => |name| self.submitRemove(run, name),
        };
    }

    fn submitAdd(self: *Mailbox, run: agent.McpManageRunIdentity, draft: mcp_manage.OwnedBytes) agent.McpManageAnswer {
        // Decode outside the lock; main decodes the owned copy again.
        var problem: mcp_manage.Problem = .malformed;
        var parsed = mcp_manage.parse(self.allocator, draft.bytes, &problem) catch return .{ .refused = .unavailable };
        defer parsed.deinit();
        const add = switch (parsed.request) {
            .add => |value| value,
            else => return .{ .refused = .unavailable },
        };
        const transport: Transport = switch (add.transport) {
            .http => .http,
            .stdio => .stdio,
        };
        self.mutex.lockUncancelable(self.io.?);
        defer self.mutex.unlock(self.io.?);
        if (self.closed or !self.published) return .{ .refused = .unavailable };
        if (self.reserved_id != 0) return .{ .refused = .busy };
        switch (addTarget(self.directory.entries, add.name, transport)) {
            .refused => |refusal| return .{ .refused = refusal },
            .new, .repair => {},
        }
        if (self.next_id == std.math.maxInt(u64)) return .{ .refused = .unavailable };
        self.next_id += 1;
        self.reserved_id = self.next_id;
        self.queued = .{ .id = self.next_id, .task_id = run.task_id, .run_id = run.run_id, .run_generation = run.generation, .draft = draft };
        return .accepted;
    }

    fn submitRemove(self: *Mailbox, run: agent.McpManageRunIdentity, name: mcp_manage.OwnedBytes) agent.McpManageAnswer {
        self.mutex.lockUncancelable(self.io.?);
        defer self.mutex.unlock(self.io.?);
        if (self.closed or !self.published) return .{ .refused = .unavailable };
        const entry = switch (match(self.directory.entries, name.bytes)) {
            .none => return .{ .refused = .not_found },
            .several => return .{ .refused = .ambiguous },
            .one => |value| value,
        };
        if (entry.busy or self.removal != null) return .{ .refused = .busy };
        const server_id = name.allocator.dupe(u8, entry.id) catch return .{ .refused = .unavailable };
        self.removal = .{ .task_id = run.task_id, .run_id = run.run_id, .run_generation = run.generation, .server_id = server_id, .name = name };
        return .accepted;
    }

    fn list(raw: *anyopaque, allocator: std.mem.Allocator) ?[]u8 {
        const self: *Mailbox = @ptrCast(@alignCast(raw));
        self.mutex.lockUncancelable(self.io.?);
        defer self.mutex.unlock(self.io.?);
        if (self.closed or !self.published) return null;
        return allocator.dupe(u8, self.directory.list) catch null;
    }

    fn wake(raw: *anyopaque) void {
        const self: *Mailbox = @ptrCast(@alignCast(raw));
        _ = self.notifier.notify();
    }

    /// Installs `next` as the published directory, taking it over, and
    /// releases the one it replaces outside the lock.
    pub fn publish(self: *Mailbox, io: std.Io, next: Directory) void {
        self.mutex.lockUncancelable(io);
        var previous = self.directory;
        if (self.closed) {
            self.mutex.unlock(io);
            var discarded = next;
            discarded.deinit(self.allocator);
            return;
        }
        self.directory = next;
        self.published = true;
        self.mutex.unlock(io);
        previous.deinit(self.allocator);
    }

    pub fn take(self: *Mailbox, io: std.Io) ?AddPayload {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const payload = self.queued;
        self.queued = null;
        // A main-held installation retains the single reservation.
        return payload;
    }

    /// Takes the pending removal; the slot is free again at once.
    pub fn takeRemoval(self: *Mailbox, io: std.Io) ?RemovePayload {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const payload = self.removal;
        self.removal = null;
        return payload;
    }

    pub fn release(self: *Mailbox, io: std.Io, id: u64) bool {
        self.mutex.lockUncancelable(io);
        const matches = id != 0 and self.reserved_id == id;
        const discarded = if (matches) self.queued else null;
        if (matches) {
            self.queued = null;
            self.reserved_id = 0;
        }
        self.mutex.unlock(io);
        if (discarded) |value| {
            var owned = value;
            owned.deinit();
        }
        return matches;
    }

    pub fn close(self: *Mailbox, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        self.closed = true;
        self.reserved_id = 0;
        const discarded = self.queued;
        self.queued = null;
        const removal = self.removal;
        self.removal = null;
        var directory = self.directory;
        self.directory = .{};
        self.published = false;
        self.mutex.unlock(io);
        if (discarded) |value| {
            var owned = value;
            owned.deinit();
        }
        if (removal) |value| {
            var owned = value;
            owned.deinit();
        }
        directory.deinit(self.allocator);
    }

    /// Caller has joined all Run/callback owners. No concurrent access remains.
    pub fn deinit(self: *Mailbox) void {
        if (self.queued) |*value| value.deinit();
        self.queued = null;
        if (self.removal) |*value| value.deinit();
        self.removal = null;
        self.directory.deinit(self.allocator);
        self.closed = true;
    }
};

fn testDirectory(allocator: std.mem.Allocator, entries: []const struct { []const u8, Class, Transport, bool }) !Directory {
    const owned = try allocator.alloc(Entry, entries.len);
    for (entries, owned, 0..) |source, *entry, index| {
        const id = try allocator.dupe(u8, "server-a");
        id[id.len - 1] = @intCast('a' + index);
        entry.* = .{ .id = id, .name = try allocator.dupe(u8, source[0]), .class = source[1], .transport = source[2], .busy = source[3] };
    }
    return .{ .entries = owned, .list = try allocator.dupe(u8, "{\"servers\":[],\"truncated\":false}") };
}

fn ownedCopy(allocator: std.mem.Allocator, bytes: []const u8) mcp_manage.OwnedBytes {
    return .{ .allocator = allocator, .bytes = allocator.dupe(u8, bytes) catch unreachable };
}

const NoWake = struct {
    fn notify(_: ?*anyopaque) bool {
        return true;
    }
};

test "the ingress answers before main publishes nothing and lists what main published" {
    var mailbox: Mailbox = .{ .allocator = std.testing.allocator, .notifier = .{ .context = null, .notify_fn = NoWake.notify } };
    defer mailbox.deinit();
    const capability = mailbox.input(std.testing.io);
    try std.testing.expect(capability.list_fn(capability.context, std.testing.allocator) == null);
    var draft = ownedCopy(std.testing.allocator, "{\"action\":\"add\",\"name\":\"A\",\"command\":\"node\"}");
    try std.testing.expectEqual(agent.McpManageAnswer{ .refused = .unavailable }, capability.submit_fn(capability.context, .{ .task_id = 1, .run_id = 2, .generation = 3 }, .{ .add = draft }));
    draft.deinit();
    mailbox.publish(std.testing.io, try testDirectory(std.testing.allocator, &.{}));
    const listed = capability.list_fn(capability.context, std.testing.allocator).?;
    defer std.testing.allocator.free(listed);
    try std.testing.expectEqualStrings("{\"servers\":[],\"truncated\":false}", listed);
}

test "an add is checked against the published names and keeps its reservation after take" {
    var mailbox: Mailbox = .{ .allocator = std.testing.allocator, .notifier = .{ .context = null, .notify_fn = NoWake.notify } };
    defer mailbox.deinit();
    const capability = mailbox.input(std.testing.io);
    mailbox.publish(std.testing.io, try testDirectory(std.testing.allocator, &.{
        .{ "Works", .settled, .http, false },
        .{ "Twice", .settled, .http, false },
        .{ "Twice", .repairable, .http, false },
        .{ "Busy", .installing, .stdio, false },
        .{ "Broken", .repairable, .stdio, false },
    }));
    const run: agent.McpManageRunIdentity = .{ .task_id = 1, .run_id = 2, .generation = 3 };
    const cases = [_]struct { []const u8, agent.McpManageAnswer }{
        .{ "{\"action\":\"add\",\"name\":\"Works\",\"url\":\"https://a.test\"}", .{ .refused = .exists } },
        .{ "{\"action\":\"add\",\"name\":\"Twice\",\"url\":\"https://a.test\"}", .{ .refused = .ambiguous } },
        .{ "{\"action\":\"add\",\"name\":\"Busy\",\"command\":\"node\"}", .{ .refused = .busy } },
        .{ "{\"action\":\"add\",\"name\":\"Broken\",\"url\":\"https://a.test\"}", .{ .refused = .exists } },
    };
    for (cases) |case| {
        var draft = ownedCopy(std.testing.allocator, case[0]);
        try std.testing.expectEqual(case[1], capability.submit_fn(capability.context, run, .{ .add = draft }));
        draft.deinit();
    }
    const repair = ownedCopy(std.testing.allocator, "{\"action\":\"add\",\"name\":\"Broken\",\"command\":\"node\"}");
    try std.testing.expectEqual(agent.McpManageAnswer.accepted, capability.submit_fn(capability.context, run, .{ .add = repair }));
    const second = ownedCopy(std.testing.allocator, "{\"action\":\"add\",\"name\":\"New\",\"command\":\"node\"}");
    try std.testing.expectEqual(agent.McpManageAnswer{ .refused = .busy }, capability.submit_fn(capability.context, run, .{ .add = second }));
    var taken = mailbox.take(std.testing.io).?;
    const id = taken.id;
    taken.deinit();
    try std.testing.expectEqual(agent.McpManageAnswer{ .refused = .busy }, capability.submit_fn(capability.context, run, .{ .add = second }));
    try std.testing.expect(mailbox.release(std.testing.io, id));
    try std.testing.expectEqual(agent.McpManageAnswer.accepted, capability.submit_fn(capability.context, run, .{ .add = second }));
    mailbox.close(std.testing.io);
}

test "a remove resolves one name and frees its slot when main takes it" {
    var mailbox: Mailbox = .{ .allocator = std.testing.allocator, .notifier = .{ .context = null, .notify_fn = NoWake.notify } };
    defer mailbox.deinit();
    const capability = mailbox.input(std.testing.io);
    mailbox.publish(std.testing.io, try testDirectory(std.testing.allocator, &.{
        .{ "Works", .settled, .http, false },
        .{ "Twice", .settled, .http, false },
        .{ "Twice", .settled, .stdio, false },
        .{ "Signing", .settled, .http, true },
    }));
    const run: agent.McpManageRunIdentity = .{ .task_id = 1, .run_id = 2, .generation = 3 };
    for ([_]struct { []const u8, agent.McpManageAnswer }{
        .{ "Missing", .{ .refused = .not_found } },
        .{ "Twice", .{ .refused = .ambiguous } },
        .{ "Signing", .{ .refused = .busy } },
    }) |case| {
        var name = ownedCopy(std.testing.allocator, case[0]);
        try std.testing.expectEqual(case[1], capability.submit_fn(capability.context, run, .{ .remove = name }));
        name.deinit();
    }
    const name = ownedCopy(std.testing.allocator, "Works");
    try std.testing.expectEqual(agent.McpManageAnswer.accepted, capability.submit_fn(capability.context, run, .{ .remove = name }));
    const again = ownedCopy(std.testing.allocator, "Works");
    try std.testing.expectEqual(agent.McpManageAnswer{ .refused = .busy }, capability.submit_fn(capability.context, run, .{ .remove = again }));
    var taken = mailbox.takeRemoval(std.testing.io).?;
    try std.testing.expectEqualStrings("server-a", taken.server_id);
    taken.deinit();
    try std.testing.expectEqual(agent.McpManageAnswer.accepted, capability.submit_fn(capability.context, run, .{ .remove = again }));
    mailbox.close(std.testing.io);
    try std.testing.expect(capability.list_fn(capability.context, std.testing.allocator) == null);
}

test "concurrent add callbacks transfer exactly one owner" {
    const Worker = struct {
        input: agent.McpManageInput,
        accepted: *std.atomic.Value(usize),
        fn run(self: @This()) void {
            var draft = ownedCopy(std.testing.allocator, "{\"action\":\"add\",\"name\":\"A\",\"command\":\"node\"}");
            const answer = self.input.submit_fn(self.input.context, .{ .task_id = 1, .run_id = 2, .generation = 3 }, .{ .add = draft });
            if (answer == .accepted) {
                _ = self.accepted.fetchAdd(1, .acq_rel);
            } else draft.deinit();
        }
    };
    var mailbox: Mailbox = .{ .allocator = std.testing.allocator, .notifier = .{ .context = null, .notify_fn = NoWake.notify } };
    defer mailbox.deinit();
    mailbox.publish(std.testing.io, try testDirectory(std.testing.allocator, &.{}));
    var accepted: std.atomic.Value(usize) = .init(0);
    const worker: Worker = .{ .input = mailbox.input(std.testing.io), .accepted = &accepted };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
    for (threads) |thread| thread.join();
    try std.testing.expectEqual(@as(usize, 1), accepted.load(.acquire));
    mailbox.close(std.testing.io);
}
