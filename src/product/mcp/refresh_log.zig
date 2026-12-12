//! Main-thread observations of MCP catalog refreshes. Logging never owns an
//! activation or selection and cannot change admission or retry scheduling.
const std = @import("std");
const agent = @import("metawork_agent_contract");
const log = @import("metawork_log_contract");
const mcp = @import("product_mcp_state");
const Failure = @import("product_mcp_refresh_job").Failure;
const Observations = @This();

const Health = agent.mcp.catalog.ActivationServerState;
pub const ChangeCause = enum { refresh, apply };

pub fn failureOrigin(failure: Failure) log.Origin {
    return switch (failure) {
        .activation => |reason| switch (reason) {
            // Core also returns this for an unclassified refresh/describe failure.
            .refresh_failed => .unknown,
            .refresh_rejected, .resource_limit, .invalid_catalog, .generation_mismatch, .binding_mismatch, .invalid_selection => .internal,
        },
        .catalog_error => |err| switch (err) {
            error.OutOfMemory, error.McpRefreshRejected, error.McpCatalogResourceLimit, error.InvalidMcpCatalogDescriptor, error.McpCatalogBindingMismatch, error.McpCatalogGenerationMismatch, error.InvalidMcpSelection, error.StaleMcpSelection, error.McpRefreshInProgress => .internal,
            else => .unknown,
        },
    };
}

const ServerHistory = struct {
    changes: u8 = 0,
    // No Activation remains after an entire refresh fails. Remember only
    // which IDs were unavailable so the next publication can report recovery.
    unavailable: bool = false,
};

allocator: std.mem.Allocator,
since_ms: ?u64,
counts: struct {
    starts: std.EnumArray(mcp.RefreshCause, u64) = .initFill(0),
    coalesced: u64 = 0,
    deferred: u64 = 0,
    succeeded: u64 = 0,
    retained: u64 = 0,
    failed: u64 = 0,
    suppressed: u64 = 0,
} = .{},
servers: std.StringArrayHashMapUnmanaged(ServerHistory) = .empty,

pub fn deinit(self: *Observations) void {
    for (self.servers.keys()) |id| self.allocator.free(id);
    self.servers.deinit(self.allocator);
}

fn history(self: *Observations, id: []const u8) ?*ServerHistory {
    if (self.servers.getPtr(id)) |existing| return existing;
    self.servers.ensureUnusedCapacity(self.allocator, 1) catch return null;
    const owned = self.allocator.dupe(u8, id) catch return null;
    self.servers.putAssumeCapacityNoClobber(owned, .{});
    return self.servers.getPtr(owned).?;
}

pub fn activationFailed(self: *Observations, sink: log.Sink, old: *const agent.McpActivation, origin: log.Origin) void {
    for (old.serverHealth()) |previous| {
        const entry = self.history(previous.id);
        if (entry) |value| value.unavailable = true;
        if (previous.state != .unavailable)
            self.change(sink, entry, previous.id, previous.state, .unavailable, .refresh, origin, 0, 0);
    }
}

fn previousState(self: *const Observations, old: ?*const agent.McpActivation, id: []const u8) ?Health {
    if (old) |activation| {
        for (activation.serverHealth()) |server| {
            if (std.mem.eql(u8, server.id, id)) return server.state;
        }
    } else if (self.servers.get(id)) |entry| {
        if (entry.unavailable) return .unavailable;
    }
    return null;
}

pub fn compare(self: *Observations, sink: log.Sink, old: ?*const agent.McpActivation, next: *const agent.McpActivation, cause: ChangeCause) void {
    for (next.serverHealth()) |current| {
        const previous = self.previousState(old, current.id) orelse continue;
        if (previous != current.state)
            self.change(sink, self.history(current.id), current.id, previous, current.state, cause, .unknown, current.selected_tool_count, current.issue_count);
    }
}

pub fn clearFailedServers(self: *Observations) void {
    for (self.servers.values()) |*entry| entry.unavailable = false;
}

fn change(self: *Observations, sink: log.Sink, entry: ?*ServerHistory, id: []const u8, from: Health, to: Health, cause: ChangeCause, origin: log.Origin, selected: u32, issues: u32) void {
    if (entry == null or entry.?.changes >= 10) {
        self.counts.suppressed +|= 1;
        return;
    }
    entry.?.changes += 1;
    sink.record(if (to == .ready) .info else .warn, .@"mcp.server_state_changed", .{
        .mcp_server_id = log.OpaqueId.mcpServer(id),
        .from = from,
        .to = to,
        .cause = cause,
        .origin = origin,
        .selected_tool_count = selected,
        .issue_count = issues,
    });
}

fn serverCount(self: *const Observations, state: *const mcp.McpProductState) usize {
    // Core can accept membership before the first catalog is available.
    if (state.management) |*management| if (management.runtime_manifest) |manifest| {
        var count: usize = 0;
        for (manifest.entries) |entry| count += @intFromBool(entry.state == .loaded);
        return count;
    };
    if (state.activation) |activation| return activation.serverHealth().len;
    var count: usize = 0;
    for (self.servers.values()) |entry| count += @intFromBool(entry.unavailable);
    return count;
}

pub fn report(self: *Observations, sink: ?log.Sink, now_ms: ?u64, state: *const mcp.McpProductState, shutdown: bool) void {
    if (self.since_ms == null) self.since_ms = now_ms;
    const elapsed = if (now_ms) |now| now -| self.since_ms.? else null;
    if (!shutdown and (elapsed orelse 0) < std.time.ms_per_hour) return;
    const c = &self.counts;
    for (c.starts.values) |n| {
        if (n != 0) break;
    } else return;

    if (sink) |output| {
        var min_ttl: ?u64 = null;
        var zero_ttl: usize = 0;
        if (state.activation) |current| {
            for (current.catalogServers()) |server| {
                if (server.ttl_remaining_ms == 0) {
                    zero_ttl += 1;
                } else min_ttl = @min(min_ttl orelse server.ttl_remaining_ms, server.ttl_remaining_ms);
            }
        }
        output.record(.info, .@"mcp.refresh_stats", .{
            .period_s = if (elapsed) |ms| ms / std.time.ms_per_s else null,
            .by_user = c.starts.get(.user),
            .by_ttl_expired = c.starts.get(.ttl_expired),
            .by_catalog_blocked = c.starts.get(.catalog_blocked),
            .by_apply = c.starts.get(.after_apply),
            .by_retry = c.starts.get(.retry),
            .by_connection_lost = c.starts.get(.connection_lost),
            .coalesced = c.coalesced,
            .deferred = c.deferred,
            .succeeded = c.succeeded,
            .retained = c.retained,
            .failed = c.failed,
            .server_count = self.serverCount(state),
            .min_ttl_ms = min_ttl,
            .zero_ttl_servers = zero_ttl,
            .state_changes_suppressed = c.suppressed,
        });
    }
    self.counts = .{};
    self.since_ms = now_ms;
    var i = self.servers.count();
    while (i > 0) {
        i -= 1;
        if (self.servers.values()[i].unavailable) {
            self.servers.values()[i].changes = 0;
        } else {
            const id = self.servers.keys()[i];
            self.servers.swapRemoveAt(i);
            self.allocator.free(id);
        }
    }
}
