//! Application-owned fact that AgentCore retired a serving member's MCP
//! connection. The connector reports it once per connection; Product reads it
//! as one loss of that member's connection and decides what to do.
const std = @import("std");
const agent = @import("metawork_agent");
const contract = @import("metawork_product_mcp").contract;

pub const Notifier = struct {
    context: *anyopaque,
    notify_fn: *const fn (*anyopaque) void,
};

pub const Observation = struct {
    server_id: []const u8,
    source: [32]u8,
};

pub const Slot = struct {
    allocator: std.mem.Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    server_id: []u8,
    source: [32]u8,
    lost: std.atomic.Value(bool) = .init(false),
    notifier: Notifier,
    notifications: std.atomic.Value(bool) = .init(true),

    pub fn init(allocator: std.mem.Allocator, server: contract.ServerWire, notifier: Notifier) !*Slot {
        const slot = try allocator.create(Slot);
        errdefer allocator.destroy(slot);
        slot.* = .{ .allocator = allocator, .server_id = try allocator.dupe(u8, server.id), .source = contract.runtimeDescriptorFingerprint(server), .notifier = notifier };
        return slot;
    }

    pub fn retain(self: *Slot) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Slot) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const allocator = self.allocator;
        allocator.free(self.server_id);
        allocator.destroy(self);
    }

    /// The connector's notifier for this member's transport.
    pub fn connectionLost(self: *Slot) agent.McpConnectionLost {
        return .{ .context = self, .notify_fn = record };
    }

    fn record(context: *anyopaque) void {
        const self: *Slot = @ptrCast(@alignCast(context));
        if (!self.lost.swap(true, .acq_rel) and self.notifications.load(.acquire))
            self.notifier.notify_fn(self.notifier.context);
    }

    /// One loss since the last take; further losses before it coalesce.
    pub fn take(self: *Slot) ?Observation {
        if (!self.lost.swap(false, .acq_rel)) return null;
        return .{ .server_id = self.server_id, .source = self.source };
    }
};

pub const Collection = struct {
    allocator: std.mem.Allocator,
    slots: []*Slot = &.{},

    pub fn deinit(self: *Collection) void {
        for (self.slots) |slot| slot.release();
        if (self.slots.len != 0) self.allocator.free(self.slots);
        self.slots = &.{};
    }

    pub fn stopNotifications(self: *Collection) void {
        for (self.slots) |slot| slot.notifications.store(false, .release);
    }

    /// Keep exactly the candidate membership, sharing retained owners by identity.
    pub fn compose(self: Collection, replacement: Collection, members: []const []const u8, candidate_id: ?[]const u8) !Collection {
        var slots: std.ArrayList(*Slot) = .empty;
        defer slots.deinit(self.allocator);
        errdefer for (slots.items) |slot| slot.release();
        for (members) |id| {
            const candidate = if (candidate_id) |candidate| std.mem.eql(u8, id, candidate) else false;
            const source = if (candidate) replacement.slots else self.slots;
            for (source) |slot| {
                if (!std.mem.eql(u8, id, slot.server_id)) continue;
                try slots.append(self.allocator, slot);
                slot.retain();
                break;
            }
        }
        return .{ .allocator = self.allocator, .slots = try slots.toOwnedSlice(self.allocator) };
    }
};

test "a lost connection is one fact per take and wakes its owner once" {
    const Host = struct {
        wakes: usize = 0,
        fn notify(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.wakes += 1;
        }
    };
    var host: Host = .{};
    const server: contract.ServerWire = .{ .id = "remote", .namespace = "remote", .display_name = "Remote", .enabled = true, .negotiation = "automatic", .timeout_ms = 1000, .transport = .{ .kind = "streamable_http", .url = "https://example.test/mcp" }, .auth = .{ .kind = "none", .oauth = null }, .connection_approval = null, .tools = &.{} };
    const slot = try Slot.init(std.testing.allocator, server, .{ .context = &host, .notify_fn = Host.notify });
    defer slot.release();
    try std.testing.expectEqual(@as(?Observation, null), slot.take());
    const lost = slot.connectionLost();
    lost.notify();
    lost.notify();
    try std.testing.expectEqual(@as(usize, 1), host.wakes);
    const observed = slot.take().?;
    try std.testing.expectEqualStrings("remote", observed.server_id);
    try std.testing.expectEqualSlices(u8, &contract.runtimeDescriptorFingerprint(server), &observed.source);
    try std.testing.expectEqual(@as(?Observation, null), slot.take());
    lost.notify();
    try std.testing.expectEqual(@as(usize, 2), host.wakes);
    slot.notifications.store(false, .release);
    _ = slot.take();
    lost.notify();
    try std.testing.expectEqual(@as(usize, 2), host.wakes);
    try std.testing.expect(slot.take() != null);
}
