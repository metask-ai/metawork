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

    /// The connector's notifier for this member's transport. Whoever hands
    /// it to a transport must keep a reference for as long as that transport
    /// lives; `observe` does.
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

/// Takes `owner` and returns one whose transport reports a lost connection to
/// `slot`. The returned owner holds its own reference to the slot and releases
/// it only when it is released itself: AgentCore, or a stand-in process on the
/// far side of the execution link, may still use the transport after the Host
/// has dropped the slot, as when an apply replaces the member while a Run keeps
/// it, or when the Host stops before the Agent.
pub fn observe(allocator: std.mem.Allocator, owner: *agent.McpTransportOwner, slot: *Slot) std.mem.Allocator.Error!agent.McpTransportOwner {
    const observed = try allocator.create(Observed);
    slot.retain();
    observed.* = .{ .allocator = allocator, .underlying = owner.take(), .slot = slot };
    var transport = observed.underlying.transport;
    // Only `open_fn` takes the transport context; every other callback takes
    // the connection the underlying transport opened.
    transport.context = observed;
    transport.open_fn = Observed.open;
    transport.connection_lost = slot.connectionLost();
    return .init(transport, Observed.deinit);
}

const Observed = struct {
    allocator: std.mem.Allocator,
    underlying: agent.McpTransportOwner,
    slot: *Slot,

    fn open(raw: *anyopaque, purpose: agent.McpPurpose, era: agent.McpEra, timeout_ms: u32) agent.McpOpenOutcome {
        const self: *Observed = @ptrCast(@alignCast(raw));
        return self.underlying.transport.open_fn(self.underlying.transport.context, purpose, era, timeout_ms);
    }

    fn deinit(raw: *anyopaque) void {
        const self: *Observed = @ptrCast(@alignCast(raw));
        self.underlying.deinit();
        self.slot.release();
        self.allocator.destroy(self);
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

test "an observed transport keeps its slot after the Host drops it and releases it with itself" {
    const Host = struct {
        wakes: usize = 0,
        fn notify(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.wakes += 1;
        }
    };
    const Inner = struct {
        opened: usize = 0,
        released: bool = false,
        fn open(raw: *anyopaque, purpose: agent.McpPurpose, _: agent.McpEra, _: u32) agent.McpOpenOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(purpose == .actual);
            self.opened += 1;
            return .{ .failure = .network };
        }
        fn request(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: u32, _: agent.McpCancellation) agent.McpExchangeOutcome {
            unreachable;
        }
        fn notify(_: *anyopaque, _: []const u8, _: u32, _: agent.McpCancellation) ?agent.McpTransportFailure {
            unreachable;
        }
        fn close(_: *anyopaque) void {
            unreachable;
        }
        fn deinit(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.released = true;
        }
    };
    var host: Host = .{};
    var inner: Inner = .{};
    const server: contract.ServerWire = .{ .id = "remote", .namespace = "remote", .display_name = "Remote", .enabled = true, .negotiation = "automatic", .timeout_ms = 1000, .transport = .{ .kind = "streamable_http", .url = "https://example.test/mcp" }, .auth = .{ .kind = "none", .oauth = null }, .connection_approval = null, .tools = &.{} };
    const slot = try Slot.init(std.testing.allocator, server, .{ .context = &host, .notify_fn = Host.notify });
    var underlying = agent.McpTransportOwner.init(.{ .context = &inner, .open_fn = Inner.open, .request_fn = Inner.request, .notify_fn = Inner.notify, .close_fn = Inner.close }, Inner.deinit);
    var owner = observe(std.testing.allocator, &underlying, slot) catch |err| {
        slot.release();
        return err;
    };
    // The Host's own reference goes, as when an apply replaces the member, an
    // apply ends unknown, or the Host stops before the Agent.
    slot.release();
    const transport = owner.transport;
    try std.testing.expectEqual(agent.McpOpenOutcome{ .failure = .network }, transport.open_fn(transport.context, .actual, .modern_2026_07_28, 1000));
    try std.testing.expectEqual(@as(usize, 1), inner.opened);
    // A connection the transport still serves is lost: the slot it reports to
    // is alive and wakes the Host. Were it freed, this would read freed memory.
    transport.connection_lost.?.notify();
    try std.testing.expectEqual(@as(usize, 1), host.wakes);
    try std.testing.expectEqual(@as(usize, 1), slot.refs.load(.acquire));
    // Releasing the transport releases the slot once: the testing allocator
    // reports a leak or a double free.
    owner.deinit();
    try std.testing.expect(inner.released);
}
